#!/usr/bin/env bash
# Scenario 1 - load: check that commit/s, tuple/s and I/O figures move
#   pgbench -i -s 10, then pgbench -c 10 -T 120
# Usage: tests/scenario1_load.sh [duration_sec=120]   (run pgtop.sh in another terminal)
cd "$(dirname "$0")" || exit 1
# shellcheck source=common.sh
. ./common.sh
ensure_db
dur=${1:-120}
echo "[scenario1] pgbench init (scale 10) on $PGDATABASE"
pgbench -i -s 10 -q "$PGDATABASE" || exit 1
echo "[scenario1] pgbench -c 10 -T $dur"
pgbench -c 10 -T "$dur" "$PGDATABASE"
