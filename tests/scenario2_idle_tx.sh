#!/usr/bin/env bash
# Scenario 2 - idle in transaction: 6 psql sessions run BEGIN; SELECT 1; and wait
#   Expected: idle-tx alert RAISE (IDLETX_WARN=5), CLEAR after the sessions end
# Usage: tests/scenario2_idle_tx.sh [hold_sec=60] [sessions=6]
cd "$(dirname "$0")" || exit 1
# shellcheck source=common.sh
. ./common.sh
ensure_db
hold=${1:-60}; n=${2:-6}
pids=()
# Clean up only on INT/TERM. On a normal finish psql exits by itself on stdin EOF, so we just wait.
trap 'kill "${pids[@]}" 2>/dev/null; exit 130' INT TERM
for ((i = 1; i <= n; i++)); do
  # pipe a sleep into psql so stdin stays open and the transaction is kept
  { printf 'BEGIN;\nSELECT 1;\n'; sleep "$hold"; } | psql -X -q -At -d "$PGDATABASE" >/dev/null &
  pids+=($!)
done
echo "[scenario2] $n idle-in-transaction sessions for ${hold}s"
sleep "$hold"
echo "[scenario2] closing sessions"
wait "${pids[@]}" 2>/dev/null
