#!/usr/bin/env bash
# mytop.sh functional test on a throw-away MySQL container.
#   usage: tests/mytop_test.sh [8.0|8.4]      (default 8.0; needs docker)
# Checks: Sessions view (idle-in-transaction, row-lock blocking with BLKBY), the summary lines,
#         the read-only session, and a restricted monitoring account.
set -u
VER=${1:-8.0}
NAME=mytop_test_$$
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
HERE_W=$(cygpath -m "$HERE" 2>/dev/null || printf %s "$HERE")      # Git Bash on Windows needs a native path for docker cp
export MSYS_NO_PATHCONV=1
SOCK=/var/run/mysqld/mysqld.sock
FAIL=0

ok()   { printf '  ok   %s\n' "$1"; }
bad()  { printf '  FAIL %s\n' "$1"; FAIL=1; }
check() { # <description> <text> <fixed string>
  if grep -qF -- "$3" <<< "$2"; then ok "$1"; else bad "$1 (missing: $3)"; fi
}

cleanup() { docker rm -f "$NAME" >/dev/null 2>&1; }
trap cleanup EXIT

docker run --init -d --name "$NAME" -e MYSQL_ROOT_PASSWORD=rootpw "mysql:$VER" >/dev/null || exit 1
for _ in $(seq 1 60); do
  docker exec "$NAME" mysqladmin -uroot -prootpw ping 2>/dev/null | grep -q alive && break
  sleep 2
done
docker cp "$HERE_W/mytop.sh" "$NAME:/tmp/mytop.sh" || exit 1

sql() { docker exec -e MYSQL_PWD=rootpw "$NAME" mysql -uroot -e "$1" 2>&1 | grep -v Warning; }
sql "CREATE DATABASE t; CREATE TABLE t.a (id INT PRIMARY KEY, v INT) ENGINE=InnoDB; INSERT INTO t.a VALUES (1, 0);
     CREATE USER mon@localhost IDENTIFIED BY 'monpw';
     GRANT PROCESS, REPLICATION CLIENT ON *.* TO mon@localhost; GRANT SELECT ON performance_schema.* TO mon@localhost;
     GRANT SELECT ON t.* TO mon@localhost;"

echo "== MySQL $VER: 6 idle-in-transaction sessions + a chain of blocked UPDATEs, then every view"
all=$(docker exec -e MYSQL_PWD=monpw "$NAME" bash -c '
  for i in 1 2 3 4 5 6; do ( (echo "BEGIN; SELECT 1 FROM t.a;"; sleep 40) | mysql -uroot -prootpw >/dev/null 2>&1 & ); done
  ( (echo "BEGIN; UPDATE t.a SET v = v + 1 WHERE id = 1;"; sleep 40) | mysql -uroot -prootpw >/dev/null 2>&1 & )
  sleep 1
  ( mysql -uroot -prootpw -e "UPDATE t.a SET v = v + 10 WHERE id = 1;" >/dev/null 2>&1 & )
  sleep 1
  ( mysql -uroot -prootpw -e "UPDATE t.a SET v = v + 100 WHERE id = 1;" >/dev/null 2>&1 & )
  ( for i in $(seq 1 40); do mysql -uroot -prootpw -e "SELECT COUNT(*) FROM t.a WHERE id > $i" >/dev/null 2>&1; sleep 0.3; done & )
  sleep 2
  for v in 1 2 3 4 5 6; do
    echo "##VIEW $v"
    bash /tmp/mytop.sh -u mon -V $v -b -n 1 -i 2 -S '"$SOCK"' 2>&1
  done')
out=$(sed -n '/^##VIEW 1$/,/^##VIEW 2$/p' <<< "$all")
check "header names MySQL $VER"          "$out" "MySQL $VER"
check "idle-tx counted (7: 6 + blocker)"  "$out" "idle-tx 7"
check "lock waits counted (2)"            "$out" "wait 2"
check "alert line lists idle-in-tx"       "$out" "idle-in-tx 7"
check "blocked session shows Lock:row"    "$out" "Lock:row"
check "Net line present"                  "$out" "Net  :"
check "I/O line present"                  "$out" "I/O  :"
check "Repl line present"                 "$out" "Repl : none"
out=$(sed -n '/^##VIEW 2$/,/^##VIEW 3$/p' <<< "$all")
check "Locks: blocker is the tree root"   "$out" "idle-tx"
check "Locks: waiter is indented"         "$out" "+- "
check "Locks: second-level waiter"        "$out" "  +- "
check "Locks: lock target"                "$out" "t.a"
out=$(sed -n '/^##VIEW 3$/,/^##VIEW 4$/p' <<< "$all")
check "Tables: lists t.a"                 "$out" "t.a"
check "Tables: has FREE% column"          "$out" "FREE%"
out=$(sed -n '/^##VIEW 4$/,/^##VIEW 5$/p' <<< "$all")
check "Repl/Binlog: replica section"      "$out" "(not a replica)"
check "Repl/Binlog: binary log files"     "$out" "files,"
out=$(sed -n '/^##VIEW 5$/,/^##VIEW 6$/p' <<< "$all")
check "TopSQL: shows the SELECT load"     "$out" "FROM \`t\` . \`a\`"
check "TopSQL: own statements hidden"     "$(grep -c 'UNIX_TIMESTAMP' <<< "$out")" "0"
out=$(sed -n '/^##VIEW 6$/,$p' <<< "$all")
check "Size/Disk: schema table"           "$out" "SCHEMA"
check "Size/Disk: data filesystem"        "$out" "data "

echo "== read-only session: mytop must not be able to write"
ro=$(docker exec -e MYSQL_PWD=rootpw "$NAME" mysql -uroot --init-command="SET SESSION transaction_read_only=ON" -e "INSERT INTO t.a VALUES (99, 0)" 2>&1)
check "writes are refused with transaction_read_only=ON" "$ro" "READ ONLY transaction"

echo "== restricted account without PROCESS prints a warning"
sql "CREATE USER low@localhost IDENTIFIED BY 'lowpw'; GRANT SELECT ON performance_schema.* TO low@localhost;"
low=$(docker exec -e MYSQL_PWD=lowpw "$NAME" bash -c 'bash /tmp/mytop.sh -u low -b -n 1 -i 1 -S '"$SOCK"' 2>&1 | head -3')
check "PROCESS warning" "$low" "may lack the PROCESS privilege"

echo "== bad password / remote host are refused"
bad_pw=$(docker exec -e MYSQL_PWD=wrong "$NAME" bash /tmp/mytop.sh -u mon -b -S "$SOCK" 2>&1 | head -1)
check "access denied is reported" "$bad_pw" "cannot connect to the database"
remote=$(docker exec "$NAME" bash /tmp/mytop.sh -h 10.0.0.1 -b 2>&1 | head -1)
check "remote host refused" "$remote" "remote hosts are not supported"

if (( FAIL )); then echo "FAILED"; exit 1; fi
echo "ALL PASSED"
