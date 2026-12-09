#!/usr/bin/env bash
# Scenario 6 - lost connection: restart PostgreSQL while pgtop is running
#   Expected: DISCONNECTED in the header, automatic reconnect after the restart, deltas shown as -- for one cycle
#   Log: one [RAISE] CRIT pg_conn ... and one [CLEAR] pg_conn connected
# Usage: PGDATA=/var/lib/postgresql/18/main tests/scenario6_reconnect.sh   (with pgtop.sh running in another terminal)
: "${PGDATA:?set PGDATA}"
echo "[scenario6] pg_ctl restart -m fast"
pg_ctl restart -D "$PGDATA" -m fast -w
echo "[scenario6] restarted"
