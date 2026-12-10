#!/usr/bin/env bash
# Stage 3 acceptance check: batch mode (no colors, repeat count) and ~/.pgtoprc (thresholds, precedence, safe parsing)
# Usage: tests/test_batch_rc.sh   (on the DB server as the postgres OS user; set PGDATABASE to choose the database)
cd "$(dirname "$0")/.." || exit 1
export PGDATABASE=${PGDATABASE:-pgtop_test}
export PGPORT=${PGPORT:-5432}   # the environment beats the rc DB_PORT, so the bogus rc DB_PORT in [3] does not break the connection
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail=0
ok()  { echo "  PASS  $1"; }
bad() { echo "  FAIL  $1"; fail=1; }
# run [pgtop options...]: run in batch mode with a temporary HOME (stderr goes to err.txt)
run() { HOME=$tmp ./pgtop.sh -b -l "$tmp/pgtop.log" "$@" 2>"$tmp/err.txt"; }

echo "[1] batch: -b -n 3 > out.txt"
run -i 1 -n 3 > "$tmp/out.txt"
if grep -q $'\e' "$tmp/out.txt"; then bad "ANSI codes were printed"; else ok "no color / cursor control codes"; fi
frames=$(grep -c '^pgtop  ' "$tmp/out.txt")
echo "  INFO  number of outputs = $frames (CLAUDE.md 10.5: -n outputs after the baseline)"
if (( frames >= 1 )); then ok "frames were printed"; else bad "no frames"; fi

echo "[2] ~/.pgtoprc: is a changed threshold applied? (FS_WARN=1 -> data fs alert)"
printf 'FS_WARN=1\n' > "$tmp/.pgtoprc"
if run -i 1 -n 1 | grep -E '^ALERT:' | grep -q 'data fs'; then ok "FS_WARN=1 applied, data fs alert shown"; else bad "threshold was not applied"; fi
rm -f "$tmp/.pgtoprc"
if run -i 1 -n 1 | grep -E '^ALERT:' | grep -q 'data fs'; then bad "alert shown even without rc"; else ok "default thresholds without rc (no alert)"; fi

echo "[3] ~/.pgtoprc: precedence (command line > environment > config file > defaults)"
printf 'INTERVAL=2\nDB_PORT=1\n' > "$tmp/.pgtoprc"
if run -n 1 | grep -q '\[2s\]'; then ok "rc INTERVAL=2 beats the default (5)"; else bad "rc INTERVAL not applied"; fi
if run -i 1 -n 1 | grep -q '\[1s\]'; then ok "command line -i 1 beats rc INTERVAL"; else bad "-i precedence"; fi
if run -i 1 -n 1 | grep -q ":${PGPORT}/"; then ok "environment PGPORT beats rc DB_PORT (=1)"; else bad "PGPORT precedence"; fi

echo "[4] ~/.pgtoprc: not sourced, only allowed keys are applied"
cat > "$tmp/.pgtoprc" <<RC
FS_WARN=\$(touch $tmp/pwned)
UNKNOWN_KEY=1
not a valid line
CPU_WARN=abc
PATH=/nonexistent
# comment
RC
run -i 1 -n 1 >/dev/null
if [[ -e $tmp/pwned ]]; then bad "command substitution in rc was executed"; else ok "command substitution was not executed"; fi
if grep -q 'ignored' "$tmp/err.txt"; then ok "invalid lines are warned about and ignored"; else bad "no warning"; fi
echo
if (( fail == 0 )); then echo "ALL PASSED"; else echo "SOME FAILED"; fi
exit "$fail"
