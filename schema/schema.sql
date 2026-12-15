-- =====================================================================
-- RideLoop: scooter & car ride sharing (Barcelona, Singapore)
-- D2 schema. Target: an EMPTY PostgreSQL 14+ database, no extensions.
--   psql -v ON_ERROR_STOP=1 -d rideloop -f schema/schema.sql
--
-- Contains tables, keys, NOT NULL / UNIQUE / CHECK / FK constraints and
-- the indexes that ENFORCE rules (unique, partial unique).
-- Performance indexes live in queries/indexes.sql (D3), so that the
-- "before" EXPLAIN plans are honest.
-- =====================================================================

BEGIN;

-- ---------------------------------------------------------------------
-- Reference data
-- ---------------------------------------------------------------------

CREATE TABLE currencies (
    code        char(3)  PRIMARY KEY CHECK (code ~ '^[A-Z]{3}$'),
    name        text     NOT NULL
);

CREATE TABLE cities (
    city_id      smallint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    name         text     NOT NULL UNIQUE,
    country_code char(2)  NOT NULL CHECK (country_code ~ '^[A-Z]{2}$'),
    currency     char(3)  NOT NULL REFERENCES currencies (code),
    -- IANA zone; the cast fails for an unknown zone name, so the CHECK rejects it.
    timezone     text     NOT NULL
                 CHECK ((timestamp '2000-01-01 00:00' AT TIME ZONE timezone) IS NOT NULL)
);

CREATE TABLE districts (
    district_id  int      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    city_id      smallint NOT NULL REFERENCES cities (city_id),
    name         text     NOT NULL,
    center_lat   double precision NOT NULL CHECK (center_lat BETWEEN -90 AND 90),
    center_lng   double precision NOT NULL CHECK (center_lng BETWEEN -180 AND 180),
    UNIQUE (city_id, name),
    UNIQUE (district_id, city_id)          -- target of composite FK from ride_requests
);

-- One rate per currency per day: how many EUR one unit of the currency buys.
CREATE TABLE fx_rates (
    rate_date     date          NOT NULL,
    currency      char(3)       NOT NULL REFERENCES currencies (code),
    eur_per_unit  numeric(12,6) NOT NULL CHECK (eur_per_unit > 0),
    PRIMARY KEY (rate_date, currency),
    CHECK (currency <> 'EUR' OR eur_per_unit = 1)
);

CREATE TABLE cancel_reasons (
    code          text PRIMARY KEY CHECK (code ~ '^[a-z_]+$'),
    description   text NOT NULL,
    cancelled_by  text NOT NULL CHECK (cancelled_by IN ('rider', 'driver', 'system'))
);

-- ---------------------------------------------------------------------
-- People and vehicles
-- ---------------------------------------------------------------------

CREATE TABLE riders (
    rider_id      bigint   GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    full_name     text     NOT NULL CHECK (length(btrim(full_name)) > 0),
    email         text     NOT NULL CHECK (email ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$'),
    phone         text     NOT NULL UNIQUE CHECK (phone ~ '^\+[0-9]{8,15}$'),
    home_city_id  smallint NOT NULL REFERENCES cities (city_id),
    created_at    timestamptz NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX riders_email_uq ON riders (lower(email));

CREATE TABLE drivers (
    driver_id     int      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    full_name     text     NOT NULL CHECK (length(btrim(full_name)) > 0),
    email         text     NOT NULL CHECK (email ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$'),
    phone         text     NOT NULL UNIQUE CHECK (phone ~ '^\+[0-9]{8,15}$'),
    license_no    text     NOT NULL UNIQUE,
    city_id       smallint NOT NULL REFERENCES cities (city_id),
    status        text     NOT NULL DEFAULT 'pending'
                  CHECK (status IN ('pending', 'active', 'suspended', 'offboarded')),
    created_at    timestamptz NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX drivers_email_uq ON drivers (lower(email));

CREATE TABLE vehicles (
    vehicle_id    int      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    driver_id     int      NOT NULL REFERENCES drivers (driver_id),
    vehicle_type  text     NOT NULL CHECK (vehicle_type IN ('scooter', 'car')),
    plate         text     NOT NULL UNIQUE,
    model         text     NOT NULL,
    seats         smallint NOT NULL,
    is_active     boolean  NOT NULL DEFAULT true,
    CHECK (   (vehicle_type = 'scooter' AND seats = 1)
           OR (vehicle_type = 'car'     AND seats BETWEEN 2 AND 8)),
    -- target of composite FK from trips: vehicle belongs to that driver
    -- and is of the requested type
    UNIQUE (vehicle_id, driver_id, vehicle_type)
);

-- ---------------------------------------------------------------------
-- Ride requests (rider asks for a ride)
-- ---------------------------------------------------------------------

CREATE TABLE ride_requests (
    request_id          bigint   GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    rider_id            bigint   NOT NULL REFERENCES riders (rider_id),
    city_id             smallint NOT NULL REFERENCES cities (city_id),
    -- Stored, not derived from coordinates: no PostGIS polygons (see D2 note).
    pickup_district_id  int      NOT NULL,
    pickup_lat          double precision NOT NULL CHECK (pickup_lat  BETWEEN -90  AND 90),
    pickup_lng          double precision NOT NULL CHECK (pickup_lng  BETWEEN -180 AND 180),
    dropoff_lat         double precision NOT NULL CHECK (dropoff_lat BETWEEN -90  AND 90),
    dropoff_lng         double precision NOT NULL CHECK (dropoff_lng BETWEEN -180 AND 180),
    vehicle_type        text     NOT NULL CHECK (vehicle_type IN ('scooter', 'car')),
    requested_at        timestamptz NOT NULL DEFAULT now(),
    status              text     NOT NULL DEFAULT 'open'
                        CHECK (status IN ('open', 'accepted', 'cancelled', 'expired')),
    closed_at           timestamptz,            -- when cancelled / expired
    CONSTRAINT ride_requests_closed_iff_final
        CHECK ((status IN ('cancelled', 'expired')) = (closed_at IS NOT NULL)),
    CONSTRAINT ride_requests_close_after_request CHECK (closed_at >= requested_at),
    CONSTRAINT ride_requests_pickup_ne_dropoff
        CHECK (pickup_lat <> dropoff_lat OR pickup_lng <> dropoff_lng),
    FOREIGN KEY (pickup_district_id, city_id) REFERENCES districts (district_id, city_id),
    UNIQUE (request_id, vehicle_type)       -- target of composite FK from trips
);

-- ---------------------------------------------------------------------
-- Trips (main event table): exists only for an accepted request
-- ---------------------------------------------------------------------

CREATE TABLE trips (
    trip_id             bigint   GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    request_id          bigint   NOT NULL UNIQUE,   -- one trip per request (D4 backstop)
    driver_id           int      NOT NULL REFERENCES drivers (driver_id),
    vehicle_id          int      NOT NULL,
    -- Copied from the request so the two composite FKs below can prove that
    -- the vehicle type matches the request. Deliberate denormalisation.
    vehicle_type        text     NOT NULL,
    status              text     NOT NULL DEFAULT 'accepted'
                        CHECK (status IN ('accepted', 'in_progress', 'completed', 'cancelled')),
    accepted_at         timestamptz NOT NULL DEFAULT now(),
    picked_up_at        timestamptz,
    completed_at        timestamptz,
    cancelled_at        timestamptz,
    cancel_reason_code  text     REFERENCES cancel_reasons (code),
    distance_m          int      CHECK (distance_m >= 0),
    fare_local          numeric(10,2) CHECK (fare_local >= 0),  -- in the city's currency
    route               jsonb    CHECK (route IS NULL OR jsonb_typeof(route) = 'array'),

    FOREIGN KEY (request_id, vehicle_type)
        REFERENCES ride_requests (request_id, vehicle_type),
    FOREIGN KEY (vehicle_id, driver_id, vehicle_type)
        REFERENCES vehicles (vehicle_id, driver_id, vehicle_type),

    -- timestamps in order
    CONSTRAINT trips_pickup_after_accept    CHECK (picked_up_at >= accepted_at),
    CONSTRAINT trips_complete_after_pickup  CHECK (completed_at >= picked_up_at),
    CONSTRAINT trips_cancel_after_accept    CHECK (cancelled_at >= accepted_at),

    -- status <-> columns that must / must not be set
    CONSTRAINT trips_status_fields CHECK (CASE status
        WHEN 'accepted'    THEN picked_up_at IS NULL  AND completed_at IS NULL
                            AND cancelled_at IS NULL
        WHEN 'in_progress' THEN picked_up_at IS NOT NULL AND completed_at IS NULL
                            AND cancelled_at IS NULL
        WHEN 'completed'   THEN picked_up_at IS NOT NULL AND completed_at IS NOT NULL
                            AND cancelled_at IS NULL
                            AND fare_local IS NOT NULL AND distance_m IS NOT NULL
        WHEN 'cancelled'   THEN completed_at IS NULL AND cancelled_at IS NOT NULL
    END),
    -- a reason exactly when cancelled
    CONSTRAINT trips_reason_iff_cancelled
        CHECK ((status = 'cancelled') = (cancel_reason_code IS NOT NULL))
);

-- A driver can hold at most one active trip at a time.
CREATE UNIQUE INDEX trips_one_active_per_driver
    ON trips (driver_id) WHERE status IN ('accepted', 'in_progress');

-- ---------------------------------------------------------------------
-- Ratings: the trip's rider rates the driver, once, after completion.
-- No rater column: the rater is always the trip's rider, so "rated by
-- someone not on the trip" cannot be stored.
-- ---------------------------------------------------------------------

CREATE TABLE trip_ratings (
    trip_id    bigint   PRIMARY KEY REFERENCES trips (trip_id),
    score      smallint NOT NULL CHECK (score BETWEEN 1 AND 5),
    comment    text     CHECK (length(comment) <= 500),
    rated_at   timestamptz NOT NULL DEFAULT now()
);

-- ---------------------------------------------------------------------
-- Driver last known location: a snapshot of Redis, flushed every ~30 s.
-- Redis GEO is the live source (D5); this table answers Q1 in SQL and is
-- the fallback if Redis is down. pos = point(lng, lat).
-- UNLOGGED (D5 ADR-1): a cache, so no WAL (measured 520 -> 39 bytes per
-- upsert), not replicated, emptied after a crash and refilled within 30 s.
-- ---------------------------------------------------------------------

CREATE UNLOGGED TABLE driver_last_location (
    driver_id     int     PRIMARY KEY REFERENCES drivers (driver_id),
    pos           point   NOT NULL
                  CHECK (pos[0] BETWEEN -180 AND 180 AND pos[1] BETWEEN -90 AND 90),
    is_online     boolean NOT NULL,
    is_available  boolean NOT NULL,
    updated_at    timestamptz NOT NULL,
    CHECK (is_online OR NOT is_available)   -- offline drivers are never available
);

-- ---------------------------------------------------------------------
-- Lifecycle rules that a CHECK cannot express (they need the OLD row or
-- another table): enforced with triggers.
-- ---------------------------------------------------------------------

-- ride_requests: open -> accepted | cancelled | expired; nothing else.
CREATE FUNCTION ride_requests_status_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.status IS DISTINCT FROM OLD.status
       AND NOT (OLD.status = 'open' AND NEW.status IN ('accepted', 'cancelled', 'expired')) THEN
        RAISE EXCEPTION 'ride_request %: illegal status change % -> %',
              OLD.request_id, OLD.status, NEW.status
              USING ERRCODE = 'check_violation';
    END IF;
    RETURN NEW;
END $$;

CREATE TRIGGER ride_requests_status_guard
    BEFORE UPDATE OF status ON ride_requests
    FOR EACH ROW EXECUTE FUNCTION ride_requests_status_guard();

-- trips: accepted -> in_progress | cancelled; in_progress -> completed | cancelled.
CREATE FUNCTION trips_status_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.status IS DISTINCT FROM OLD.status
       AND NOT (   (OLD.status = 'accepted'    AND NEW.status IN ('in_progress', 'cancelled'))
                OR (OLD.status = 'in_progress' AND NEW.status IN ('completed',   'cancelled'))) THEN
        RAISE EXCEPTION 'trip %: illegal status change % -> %',
              OLD.trip_id, OLD.status, NEW.status
              USING ERRCODE = 'check_violation';
    END IF;
    RETURN NEW;
END $$;

CREATE TRIGGER trips_status_guard
    BEFORE UPDATE OF status ON trips
    FOR EACH ROW EXECUTE FUNCTION trips_status_guard();

-- A trip row may only exist for a request that is in status 'accepted'.
CREATE FUNCTION trips_request_must_be_accepted() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM ride_requests
                   WHERE request_id = NEW.request_id AND status = 'accepted') THEN
        RAISE EXCEPTION 'trip for request %: request is not accepted', NEW.request_id
              USING ERRCODE = 'check_violation';
    END IF;
    RETURN NEW;
END $$;

CREATE TRIGGER trips_request_must_be_accepted
    BEFORE INSERT ON trips
    FOR EACH ROW EXECUTE FUNCTION trips_request_must_be_accepted();

-- A rating needs a completed trip and cannot predate completion.
-- Completed is a terminal status (trips_status_guard), so this cannot be
-- invalidated later.
CREATE FUNCTION trip_ratings_need_completed_trip() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM trips
                   WHERE trip_id = NEW.trip_id
                     AND status = 'completed'
                     AND completed_at <= NEW.rated_at) THEN
        RAISE EXCEPTION 'trip %: can only rate a completed trip, after completion', NEW.trip_id
              USING ERRCODE = 'check_violation';
    END IF;
    RETURN NEW;
END $$;

CREATE TRIGGER trip_ratings_need_completed_trip
    BEFORE INSERT OR UPDATE ON trip_ratings
    FOR EACH ROW EXECUTE FUNCTION trip_ratings_need_completed_trip();

-- ---------------------------------------------------------------------
-- Fixed reference rows (part of the schema, not of the seed)
-- ---------------------------------------------------------------------

INSERT INTO currencies (code, name) VALUES
    ('EUR', 'Euro'),
    ('SGD', 'Singapore dollar');

INSERT INTO cities (name, country_code, currency, timezone) VALUES
    ('Barcelona', 'ES', 'EUR', 'Europe/Madrid'),
    ('Singapore', 'SG', 'SGD', 'Asia/Singapore');

INSERT INTO cancel_reasons (code, description, cancelled_by) VALUES
    ('rider_changed_mind',  'Rider no longer needs the ride',        'rider'),
    ('rider_wait_too_long', 'Driver ETA too long for rider',         'rider'),
    ('rider_no_show',       'Rider did not come to pickup point',    'driver'),
    ('driver_vehicle_issue','Driver reported a vehicle problem',     'driver'),
    ('driver_unsafe_area',  'Driver declined pickup location',       'driver'),
    ('system_payment_fail', 'Payment authorisation failed',          'system'),
    ('system_driver_offline','Driver went offline before pickup',    'system');

COMMIT;
