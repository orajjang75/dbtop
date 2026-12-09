#!/usr/bin/env bash
# Common setup for the scenarios. A separate test database, pgtop_test, is used.
# Usage: run on the DB server as the postgres OS user (same host as pgtop.sh)
#   The target can be changed with the PGPORT / PGUSER / PGHOST environment variables.
export PGDATABASE=${TEST_DB:-pgtop_test}

ensure_db() {
  psql -X -Atq -d postgres -c "SELECT 1 FROM pg_database WHERE datname = '$PGDATABASE'" | grep -q 1 \
    || createdb "$PGDATABASE"
}
