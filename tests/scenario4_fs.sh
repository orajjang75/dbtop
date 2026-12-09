#!/usr/bin/env bash
# Scenario 4 - filesystem: pass a small filesystem (loop device or tmpfs) with -a
#   and fill it with fallocate to see the arch fs WARN (70%) / CRIT (85%).
#
# Prepare (root): mount -t tmpfs -o size=100m,uid=$(id -u postgres) tmpfs /pgarch
# Run:            pgtop.sh -a /pgarch
# Usage:          tests/scenario4_fs.sh <dir> <target_percent>   # e.g. /pgarch 75
#                 tests/scenario4_fs.sh <dir> clean              # remove the fill file
set -u
dir=${1:?usage: $0 <dir> <target_percent|clean>}
target=${2:?usage: $0 <dir> <target_percent|clean>}
f="$dir/pgtop_fill.bin"
if [[ $target == clean ]]; then rm -f -- "$f"; echo "[scenario4] removed $f"; exit 0; fi
# compute the size so that usage reaches the target without counting the existing fill file
rm -f -- "$f"
read -r _ total used _ < <(df -P -B1 -- "$dir" | tail -n 1)
want=$(( total * target / 100 - used ))
if (( want <= 0 )); then echo "[scenario4] already >= ${target}%"; exit 0; fi
fallocate -l "$want" "$f" && echo "[scenario4] filled $dir to ~${target}% ($(df -P -- "$dir" | tail -n 1))"
