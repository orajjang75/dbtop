#!/usr/bin/env bash
# Scenario 5 - dead tuples: mass UPDATE on a table with autovacuum disabled
#   Expected: ! (20%+) / !! (50%+) on DEAD% in the Tables view, dead ratio on the alert line (polled every 30 s)
# Usage: tests/scenario5_dead_tuple.sh [rows=200000] [updates=2]
#        tests/scenario5_dead_tuple.sh clean      # drop the table
cd "$(dirname "$0")" || exit 1
# shellcheck source=common.sh
. ./common.sh
ensure_db
if [[ ${1:-} == clean ]]; then psql -X -q -d "$PGDATABASE" -c "DROP TABLE IF EXISTS dead_t"; echo "[scenario5] dropped dead_t"; exit 0; fi
rows=${1:-200000}; updates=${2:-2}
psql -X -q -d "$PGDATABASE" <<SQL
DROP TABLE IF EXISTS dead_t;
CREATE TABLE dead_t (id int PRIMARY KEY, v int, pad text) WITH (autovacuum_enabled = false);
INSERT INTO dead_t SELECT g, 0, repeat('x', 50) FROM generate_series(1, $rows) g;
ANALYZE dead_t;
SQL
for ((i = 1; i <= updates; i++)); do
  psql -X -q -d "$PGDATABASE" -c "UPDATE dead_t SET v = v + 1"
  echo "[scenario5] update pass $i/$updates done"
done
psql -X -Atq -d "$PGDATABASE" -c "SELECT relname, n_live_tup, n_dead_tup FROM pg_stat_user_tables WHERE relname = 'dead_t'"
