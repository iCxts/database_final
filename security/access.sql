-- =====================================================================
-- RideLoop: who can see what (Q12 from the defence prep)
--
-- Run AFTER schema/schema.sql (and the seed), as the table owner:
--   psql -X -v ON_ERROR_STOP=1 -d rideloop -f security/access.sql
-- Safe to run again. Undo: security/drop_access.sql
--
-- Not part of schema.sql on purpose: roles belong to the whole server,
-- so CREATE ROLE in schema.sql would fail on the 2nd run of test_schema.sh.
--
-- Four group roles (NOLOGIN: no passwords in the repo; a real login role
-- is made a member, password kept in a secret manager):
--
--   role                 | rows it sees                         | columns hidden
--   ---------------------+--------------------------------------+------------------------------
--   rideloop_rider_app   | only the rider's own requests/trips/ | driver email/phone/licence,
--                        | ratings; their driver while on trip  | other riders entirely
--   rideloop_driver_app  | own row, own vehicles, own trips,    | rider email/phone
--                        | OPEN requests in own city            |
--   rideloop_ops (city)  | everything in its own city only      | none (needs to call people)
--   rideloop_analyst     | all rows, both cities                | all PII: names, email, phone,
--                        |                                      | licence, plate, exact GPS,
--                        |                                      | routes, rating comments
--
-- Three tools, each doing one job:
--   1. GRANT / column GRANT  -> which TABLES and COLUMNS a role may touch
--                               (column grants are an allow-list)
--   2. Row-level security    -> which ROWS (default deny: no policy = 0 rows)
--   3. SECURITY DEFINER fn   -> the one write a driver may not do directly
--                               (accept a ride) goes through a function
--
-- Identity: the app backend sets  rideloop.rider_id / rideloop.driver_id
-- per request (SET LOCAL in the request's transaction). Limit, stated
-- honestly: whoever holds the role can change that setting, so this
-- guards against APP BUGS (a missing WHERE), not against someone with a
-- raw SQL shell on the app role. Production fix: a signed token checked
-- in the DB (e.g. Supabase auth.uid()) or one login role per user.
-- The table owner and superusers bypass RLS: never connect the app as owner.
-- =====================================================================

BEGIN;

-- ---------------------------------------------------------------------
-- 0. Roles (server-wide, created only if missing)
-- ---------------------------------------------------------------------
DO $$
DECLARE r text;
BEGIN
    FOREACH r IN ARRAY ARRAY['rideloop_rider_app', 'rideloop_driver_app',
                             'rideloop_ops', 'rideloop_ops_bcn', 'rideloop_ops_sg',
                             'rideloop_analyst'] LOOP
        IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r) THEN
            EXECUTE format('CREATE ROLE %I NOLOGIN', r);
        END IF;
    END LOOP;
END $$;

-- City managers: one role per city, both members of rideloop_ops.
GRANT rideloop_ops TO rideloop_ops_bcn, rideloop_ops_sg;

-- Analysts: read-only and short queries by DEFAULT. A session can override
-- these two settings; the real wall is that analysts have no write grants.
ALTER ROLE rideloop_analyst SET default_transaction_read_only = on;
ALTER ROLE rideloop_analyst SET statement_timeout = '30s';

-- ---------------------------------------------------------------------
-- 1. Database and schema doors
-- ---------------------------------------------------------------------
DO $$
BEGIN
    EXECUTE format('REVOKE CONNECT, TEMPORARY ON DATABASE %I FROM PUBLIC', current_database());
    EXECUTE format('GRANT CONNECT ON DATABASE %I TO rideloop_rider_app, rideloop_driver_app,
                    rideloop_ops, rideloop_analyst', current_database());
END $$;

-- PG14: every user may CREATE in public by default. Close it.
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
GRANT USAGE ON SCHEMA public TO rideloop_rider_app, rideloop_driver_app,
                                rideloop_ops, rideloop_analyst;

-- Start from zero on every table, then allow-list.
REVOKE ALL ON ALL TABLES IN SCHEMA public
    FROM PUBLIC, rideloop_rider_app, rideloop_driver_app, rideloop_ops, rideloop_analyst;

-- Reference data is not secret: everyone reads it, nobody but the owner writes it.
GRANT SELECT ON currencies, cities, districts, fx_rates, cancel_reasons
    TO rideloop_rider_app, rideloop_driver_app, rideloop_ops, rideloop_analyst;

-- ---------------------------------------------------------------------
-- 2. Who am I?  NULL when not set -> every policy compares to NULL -> 0 rows.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION rl_rider_id() RETURNS bigint
LANGUAGE sql STABLE AS $$ SELECT nullif(current_setting('rideloop.rider_id', true), '')::bigint $$;

CREATE OR REPLACE FUNCTION rl_driver_id() RETURNS int
LANGUAGE sql STABLE AS $$ SELECT nullif(current_setting('rideloop.driver_id', true), '')::int $$;

-- Which city each ops role manages (city manager -> city).
CREATE TABLE IF NOT EXISTS staff_city (
    role_name  name     NOT NULL,
    city_id    smallint NOT NULL REFERENCES cities (city_id),
    PRIMARY KEY (role_name, city_id)
);
INSERT INTO staff_city (role_name, city_id)
SELECT 'rideloop_ops_bcn', city_id FROM cities WHERE name = 'Barcelona'
UNION ALL
SELECT 'rideloop_ops_sg',  city_id FROM cities WHERE name = 'Singapore'
ON CONFLICT DO NOTHING;
GRANT SELECT ON staff_city TO rideloop_ops;

CREATE OR REPLACE FUNCTION rl_my_cities() RETURNS SETOF smallint
LANGUAGE sql STABLE AS $$ SELECT city_id FROM staff_city WHERE role_name = current_user $$;

-- ---------------------------------------------------------------------
-- 3. Table and column grants (allow-list)
-- ---------------------------------------------------------------------

-- Rider app: own data, plus a little about the driver on the rider's trip.
GRANT SELECT ON riders, ride_requests, trips, trip_ratings TO rideloop_rider_app;
GRANT UPDATE (full_name, email, phone) ON riders       TO rideloop_rider_app;
GRANT INSERT (rider_id, city_id, pickup_district_id, pickup_lat, pickup_lng,
              dropoff_lat, dropoff_lng, vehicle_type)
                                       ON ride_requests TO rideloop_rider_app;
GRANT UPDATE (status, closed_at)       ON ride_requests TO rideloop_rider_app;   -- cancel
GRANT INSERT (trip_id, score, comment) ON trip_ratings  TO rideloop_rider_app;
GRANT SELECT (driver_id, full_name)    ON drivers       TO rideloop_rider_app;   -- no phone/email/licence
GRANT SELECT (vehicle_id, vehicle_type, plate, model) ON vehicles TO rideloop_rider_app;
GRANT SELECT (driver_id, pos, updated_at) ON driver_last_location TO rideloop_rider_app;

-- Driver app: own row, own vehicles, location pings, trip progress.
-- No INSERT on trips and no UPDATE of request status: accepting a ride
-- goes only through accept_ride() below.
GRANT SELECT ON drivers, vehicles, driver_last_location, trips, ride_requests, trip_ratings
    TO rideloop_driver_app;
GRANT SELECT (rider_id, full_name)     ON riders        TO rideloop_driver_app;  -- no phone/email
GRANT UPDATE (is_active)               ON vehicles      TO rideloop_driver_app;
GRANT INSERT, UPDATE                   ON driver_last_location TO rideloop_driver_app;
GRANT UPDATE (status, picked_up_at, completed_at, cancelled_at, cancel_reason_code,
              distance_m, fare_local, route)
                                       ON trips         TO rideloop_driver_app;

-- City ops: read everything (incl. contact details) in their city; may
-- change a driver's status (suspend / reactivate) and nothing else.
GRANT SELECT ON riders, drivers, vehicles, ride_requests, trips, trip_ratings,
                driver_last_location TO rideloop_ops;
GRANT UPDATE (status) ON drivers TO rideloop_ops;

-- Analyst: all rows, no personal data. Exact GPS points and routes count
-- as personal data (they show where someone lives); district is enough.
GRANT SELECT (rider_id, home_city_id, created_at)          ON riders   TO rideloop_analyst;
GRANT SELECT (driver_id, city_id, status, created_at)      ON drivers  TO rideloop_analyst;
GRANT SELECT (vehicle_id, driver_id, vehicle_type, model, seats, is_active)
                                                           ON vehicles TO rideloop_analyst;
GRANT SELECT (request_id, rider_id, city_id, pickup_district_id, vehicle_type,
              requested_at, status, closed_at)             ON ride_requests TO rideloop_analyst;
GRANT SELECT (trip_id, request_id, driver_id, vehicle_id, vehicle_type, status,
              accepted_at, picked_up_at, completed_at, cancelled_at,
              cancel_reason_code, distance_m, fare_local)  ON trips    TO rideloop_analyst;
GRANT SELECT (trip_id, score, rated_at)                    ON trip_ratings TO rideloop_analyst;
-- driver_last_location: nothing (live positions are not analytics).

-- ---------------------------------------------------------------------
-- 4. Row-level security. Enabled on EVERY table with personal data, so
--    a child table cannot leak what its parent hides (the S13 lesson).
--    Owner/superuser bypass: existing scripts (seed, D3, D4 race test) run
--    as owner and are unaffected.
-- ---------------------------------------------------------------------
ALTER TABLE riders               ENABLE ROW LEVEL SECURITY;
ALTER TABLE drivers              ENABLE ROW LEVEL SECURITY;
ALTER TABLE vehicles             ENABLE ROW LEVEL SECURITY;
ALTER TABLE ride_requests        ENABLE ROW LEVEL SECURITY;
ALTER TABLE trips                ENABLE ROW LEVEL SECURITY;
ALTER TABLE trip_ratings         ENABLE ROW LEVEL SECURITY;
ALTER TABLE driver_last_location ENABLE ROW LEVEL SECURITY;

-- Drop + create so the file can be re-run.
DO $$
DECLARE p record;
BEGIN
    FOR p IN SELECT policyname, tablename FROM pg_policies
             WHERE schemaname = 'public' AND policyname LIKE 'rl\_%' LOOP
        EXECUTE format('DROP POLICY %I ON %I', p.policyname, p.tablename);
    END LOOP;
END $$;

-- 4a. Rider ------------------------------------------------------------
CREATE POLICY rl_rider_self ON riders TO rideloop_rider_app
    USING (rider_id = rl_rider_id());
CREATE POLICY rl_rider_requests ON ride_requests FOR SELECT TO rideloop_rider_app
    USING (rider_id = rl_rider_id());
CREATE POLICY rl_rider_requests_new ON ride_requests FOR INSERT TO rideloop_rider_app
    WITH CHECK (rider_id = rl_rider_id() AND status = 'open');  -- not in someone else's name
-- A rider may only CANCEL their own OPEN request (not mark it 'accepted').
CREATE POLICY rl_rider_requests_cancel ON ride_requests FOR UPDATE TO rideloop_rider_app
    USING (rider_id = rl_rider_id() AND status = 'open')
    WITH CHECK (rider_id = rl_rider_id() AND status = 'cancelled');
CREATE POLICY rl_rider_trips ON trips FOR SELECT TO rideloop_rider_app
    USING (request_id IN (SELECT request_id FROM ride_requests));   -- already filtered to own
CREATE POLICY rl_rider_ratings ON trip_ratings TO rideloop_rider_app
    USING (trip_id IN (SELECT trip_id FROM trips))
    WITH CHECK (trip_id IN (SELECT trip_id FROM trips));
CREATE POLICY rl_rider_drivers ON drivers FOR SELECT TO rideloop_rider_app
    USING (driver_id IN (SELECT driver_id FROM trips));
CREATE POLICY rl_rider_vehicles ON vehicles FOR SELECT TO rideloop_rider_app
    USING (vehicle_id IN (SELECT vehicle_id FROM trips));
-- Live position only while the driver is on the way / driving this rider.
CREATE POLICY rl_rider_location ON driver_last_location FOR SELECT TO rideloop_rider_app
    USING (driver_id IN (SELECT driver_id FROM trips
                         WHERE status IN ('accepted', 'in_progress')));

-- 4b. Driver -----------------------------------------------------------
CREATE POLICY rl_driver_self ON drivers FOR SELECT TO rideloop_driver_app
    USING (driver_id = rl_driver_id());
CREATE POLICY rl_driver_vehicles ON vehicles TO rideloop_driver_app
    USING (driver_id = rl_driver_id())
    WITH CHECK (driver_id = rl_driver_id());
CREATE POLICY rl_driver_location ON driver_last_location TO rideloop_driver_app
    USING (driver_id = rl_driver_id())
    WITH CHECK (driver_id = rl_driver_id());        -- cannot move another driver's pin
CREATE POLICY rl_driver_trips ON trips TO rideloop_driver_app
    USING (driver_id = rl_driver_id())
    WITH CHECK (driver_id = rl_driver_id());
-- Requests: the open ones in the driver's city (the job board) + own trips' ones.
CREATE POLICY rl_driver_requests ON ride_requests FOR SELECT TO rideloop_driver_app
    USING (   (status = 'open' AND city_id = (SELECT city_id FROM drivers))
           OR request_id IN (SELECT request_id FROM trips));
CREATE POLICY rl_driver_riders ON riders FOR SELECT TO rideloop_driver_app
    USING (rider_id IN (SELECT r.rider_id FROM ride_requests r
                        JOIN trips t USING (request_id)));
CREATE POLICY rl_driver_ratings ON trip_ratings FOR SELECT TO rideloop_driver_app
    USING (trip_id IN (SELECT trip_id FROM trips));

-- 4c. City ops: own city only -----------------------------------------
CREATE POLICY rl_ops_requests ON ride_requests FOR SELECT TO rideloop_ops
    USING (city_id IN (SELECT rl_my_cities()));
CREATE POLICY rl_ops_trips ON trips FOR SELECT TO rideloop_ops
    USING (request_id IN (SELECT request_id FROM ride_requests));
CREATE POLICY rl_ops_ratings ON trip_ratings FOR SELECT TO rideloop_ops
    USING (trip_id IN (SELECT trip_id FROM trips));
CREATE POLICY rl_ops_riders ON riders FOR SELECT TO rideloop_ops
    USING (home_city_id IN (SELECT rl_my_cities()));
CREATE POLICY rl_ops_drivers ON drivers TO rideloop_ops          -- SELECT + UPDATE(status)
    USING (city_id IN (SELECT rl_my_cities()))
    WITH CHECK (city_id IN (SELECT rl_my_cities()));
CREATE POLICY rl_ops_vehicles ON vehicles FOR SELECT TO rideloop_ops
    USING (driver_id IN (SELECT driver_id FROM drivers));
CREATE POLICY rl_ops_location ON driver_last_location FOR SELECT TO rideloop_ops
    USING (driver_id IN (SELECT driver_id FROM drivers));

-- 4d. Analyst: every row (the column grants above hide the personal data)
CREATE POLICY rl_analyst_all ON riders        FOR SELECT TO rideloop_analyst USING (true);
CREATE POLICY rl_analyst_all ON drivers       FOR SELECT TO rideloop_analyst USING (true);
CREATE POLICY rl_analyst_all ON vehicles      FOR SELECT TO rideloop_analyst USING (true);
CREATE POLICY rl_analyst_all ON ride_requests FOR SELECT TO rideloop_analyst USING (true);
CREATE POLICY rl_analyst_all ON trips         FOR SELECT TO rideloop_analyst USING (true);
CREATE POLICY rl_analyst_all ON trip_ratings  FOR SELECT TO rideloop_analyst USING (true);

-- ---------------------------------------------------------------------
-- 5. Accepting a ride: the D4 statement inside a SECURITY DEFINER function.
--    The driver role cannot INSERT trips or flip request status itself, so
--    it cannot skip the "open + same city + same type + active" checks.
--    The driver comes from the session, not a parameter: a driver cannot
--    accept in someone else's name.
--    Runs with the OWNER's rights, so: fixed search_path (no hijacking via
--    a fake table in another schema) and EXECUTE revoked from PUBLIC.
--    Returns the trip_id, or NULL = already taken / not eligible.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION accept_ride(p_request_id bigint, p_vehicle_id int)
RETURNS bigint
LANGUAGE sql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
    WITH eligible AS (
        SELECT d.driver_id, d.city_id, v.vehicle_id, v.vehicle_type
        FROM drivers d
        JOIN vehicles v ON v.driver_id = d.driver_id
        WHERE d.driver_id  = rl_driver_id()
          AND d.status     = 'active'
          AND v.vehicle_id = p_vehicle_id
          AND v.is_active
        FOR SHARE OF d, v
    ),
    claim AS (
        UPDATE ride_requests r
           SET status = 'accepted'
          FROM eligible e
         WHERE r.request_id   = p_request_id
           AND r.status       = 'open'
           AND r.city_id      = e.city_id
           AND r.vehicle_type = e.vehicle_type
        RETURNING r.request_id, r.vehicle_type, e.driver_id
    )
    INSERT INTO trips (request_id, driver_id, vehicle_id, vehicle_type)
    SELECT request_id, driver_id, p_vehicle_id, vehicle_type
    FROM claim
    RETURNING trip_id;
$$;
REVOKE ALL ON FUNCTION accept_ride(bigint, int) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION accept_ride(bigint, int) TO rideloop_driver_app;

COMMIT;
