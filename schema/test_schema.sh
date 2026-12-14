#!/bin/sh
# D2 check: schema.sql loads on an EMPTY database, then every rule is tested.
# Usage: sh schema/test_schema.sh   (from the repo root)
set -e
cd "$(dirname "$0")/.."
DB=rideloop_schema_test
dropdb --if-exists "$DB" 2>/dev/null
createdb "$DB"
psql -X -q -v ON_ERROR_STOP=1 -d "$DB" -f schema/schema.sql
echo "schema.sql loaded on empty database $DB: OK"
mkdir -p out
psql -X -q -v ON_ERROR_STOP=1 -d "$DB" -f schema/constraint_tests.sql | tee out/constraint_tests.txt
dropdb "$DB"
