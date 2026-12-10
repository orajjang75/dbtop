#!/usr/bin/env bash
# Scenario 3 - blocking: session A holds a row lock, sessions B and C UPDATE the same row (A -> B -> C)
#   Expected: blocked alert RAISE, A's PID in BLKBY of the Sessions view, CLEAR after the sessions end
# Usage: tests/scenario3_blocking.sh [hold_sec=60]
cd "$(dirname "$0")" || exit 1
# shellcheck source=common.sh
. ./common.sh
ensure_db
hold=${1:-60}
psql -X -q -d "$PGDATABASE" -c "CREATE TABLE IF NOT EXISTS t (id int PRIMARY KEY, v int);
  INSERT INTO t VALUES (1, 0) ON CONFLICT DO NOTHING;"
pids=()
# Clean up only on INT/TERM. On a normal finish psql exits by itself on stdin EOF, so we just wait.
trap 'kill "${pids[@]}" 2>/dev/null; exit 130' INT TERM
{ printf 'BEGIN;\nUPDATE t SET v = v + 1 WHERE id = 1;\n'; sleep "$hold"; } | psql -X -q -At -d "$PGDATABASE" >/dev/null &
pids+=($!)
sleep 1
{ printf 'UPDATE t SET v = v + 100 WHERE id = 1;\n'; sleep "$hold"; } | psql -X -q -At -d "$PGDATABASE" >/dev/null &
pids+=($!)
sleep 1
# Session C: waits behind B (3-level tree A -> B -> C)
{ printf 'UPDATE t SET v = v + 1000 WHERE id = 1;
'; sleep "$hold"; } | psql -X -q -At -d "$PGDATABASE" >/dev/null &
pids+=($!)
echo "[scenario3] A holds the row lock, B waits for A, C waits for B (${hold}s)"
sleep "$hold"
echo "[scenario3] closing sessions"
wait "${pids[@]}" 2>/dev/null
