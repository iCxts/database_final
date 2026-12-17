-- Undo security/access.sql (run as the table owner / superuser).
--   psql -X -v ON_ERROR_STOP=1 -d rideloop -f security/drop_access.sql
-- Roles are server-wide: if another database still has objects or grants
-- for them, DROP ROLE fails and tells you where.
BEGIN;

DO $$
DECLARE p record;
BEGIN
    FOR p IN SELECT policyname, tablename FROM pg_policies
             WHERE schemaname = 'public' AND policyname LIKE 'rl\_%' LOOP
        EXECUTE format('DROP POLICY %I ON %I', p.policyname, p.tablename);
    END LOOP;
END $$;

ALTER TABLE riders               DISABLE ROW LEVEL SECURITY;
ALTER TABLE drivers              DISABLE ROW LEVEL SECURITY;
ALTER TABLE vehicles             DISABLE ROW LEVEL SECURITY;
ALTER TABLE ride_requests        DISABLE ROW LEVEL SECURITY;
ALTER TABLE trips                DISABLE ROW LEVEL SECURITY;
ALTER TABLE trip_ratings         DISABLE ROW LEVEL SECURITY;
ALTER TABLE driver_last_location DISABLE ROW LEVEL SECURITY;

DROP FUNCTION IF EXISTS accept_ride(bigint, int);
DROP FUNCTION IF EXISTS rl_my_cities();
DROP FUNCTION IF EXISTS rl_rider_id();
DROP FUNCTION IF EXISTS rl_driver_id();
DROP TABLE IF EXISTS staff_city;

-- Remove every grant these roles hold in THIS database, then the roles.
DO $$
DECLARE r text;
BEGIN
    FOREACH r IN ARRAY ARRAY['rideloop_rider_app', 'rideloop_driver_app', 'rideloop_ops_bcn',
                             'rideloop_ops_sg', 'rideloop_ops', 'rideloop_analyst'] LOOP
        IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r) THEN
            EXECUTE format('DROP OWNED BY %I', r);
            EXECUTE format('DROP ROLE %I', r);
        END IF;
    END LOOP;
END $$;

-- Give back the PG14 defaults that access.sql closed.
GRANT CREATE ON SCHEMA public TO PUBLIC;
DO $$ BEGIN
    EXECUTE format('GRANT CONNECT, TEMPORARY ON DATABASE %I TO PUBLIC', current_database());
END $$;

COMMIT;
