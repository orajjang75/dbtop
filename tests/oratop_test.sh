#!/usr/bin/env bash
# oratop.sh functional test against an Oracle Database 19c container (needs docker).
#   usage: tests/oratop_test.sh [container]
#     container  an already running Oracle 19c container (with a PDB named $PDB, default PDB1) to use instead of
#                starting a new one. A new throw-away container (image $ORACLE_IMAGE) needs 30+ minutes on first start.
# oratop.sh needs bash 4.3+, which the usual Oracle Linux 7 database image does not have. So the DB runs in its own
# container and oratop.sh runs in a Rocky Linux 8 client container (Instant Client sqlplus) that shares the DB
# container's network and PID namespaces and its hostname, which is what the "local database" check looks at.
# Checks: Sessions view with the top wait events, idle-in-transaction, a chain of row-lock waits (Locks view),
#         the other views, TopSQL without oratop's own statements, privileges, bad password, and the local DB check.
set -u
IMAGE=${ORACLE_IMAGE:-doctorkirk/oracle-19c}
PDB=${PDB:-PDB1}          # service name of the PDB; a non-CDB database is detected and its SID/service name is used
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
HERE_W=$(cygpath -m "$HERE" 2>/dev/null || printf %s "$HERE")      # Git Bash on Windows needs a native path for docker -v
export MSYS_NO_PATHCONV=1
FAIL=0
OWN=0
C=${1:-}

ok()   { printf '  ok   %s\n' "$1"; }
bad()  { printf '  FAIL %s\n' "$1"; FAIL=1; }
check() { # <description> <text> <fixed string>
  if grep -qF -- "$3" <<< "$2"; then ok "$1"; else bad "$1 (missing: $3)"; fi
}
absent() { # <description> <text> <fixed string>
  if grep -qF -- "$3" <<< "$2"; then bad "$1 (found: $3)"; else ok "$1"; fi
}

cleanup() {
  docker exec "$C" bash -c 'pkill -u oracle -f "sqlplus -S" 2>/dev/null; true' >/dev/null 2>&1
  (( OWN )) && docker rm -f -v "$C" >/dev/null 2>&1
}
trap cleanup EXIT

if [[ -z $C ]]; then
  C=oratop_test_$$; OWN=1
  echo "== starting $IMAGE as $C (this takes a long time)"
  docker run -d --name "$C" --hostname "$C" --shm-size=1g -e ORACLE_SID=ORCL -e ORACLE_PDB="$PDB" -e ORACLE_PWD=Oratop_test1 \
    -e ORACLE_CHARACTERSET=AL32UTF8 "$IMAGE" >/dev/null || exit 1
  for _ in $(seq 1 360); do
    docker logs "$C" 2>&1 | grep -q 'DATABASE IS READY TO USE' && break
    sleep 10
  done
fi
docker logs "$C" 2>&1 | grep -q 'DATABASE IS READY TO USE' || { echo "the database in $C is not ready"; exit 1; }
HOST=$(docker exec "$C" hostname)

if ! docker image inspect oratop-client >/dev/null 2>&1; then
  docker build -q -t oratop-client - >/dev/null <<'EOF'
FROM rockylinux:8
RUN dnf install -y unzip libaio libnsl tmux less ncurses procps-ng hostname findutils diffutils util-linux && dnf clean all
RUN curl -sSL -o /tmp/b.zip https://download.oracle.com/otn_software/linux/instantclient/instantclient-basic-linuxx64.zip \
 && curl -sSL -o /tmp/s.zip https://download.oracle.com/otn_software/linux/instantclient/instantclient-sqlplus-linuxx64.zip \
 && mkdir -p /opt/oracle && unzip -qo /tmp/b.zip -d /opt/oracle && unzip -qo /tmp/s.zip -d /opt/oracle && rm /tmp/*.zip \
 && ln -s /opt/oracle/instantclient_* /opt/oracle/ic && echo /opt/oracle/ic > /etc/ld.so.conf.d/oic.conf && ldconfig
ENV PATH=/opt/oracle/ic:$PATH
EOF
fi

# the client container: same network, PID namespace and hostname as the database container
client() { # <command...>
  docker run --rm --network "container:$C" --pid "container:$C" --cap-add SYS_ADMIN --volumes-from "$C" \
    -v "$HERE_W:/oratop:ro" -e ORACLE_PWD="${PW:-monpw}" oratop-client bash -c "hostname $HOST; $*"
}
sys() { docker exec -i "$C" sqlplus -S / as sysdba; }
if [[ $(sys <<< "SET HEADING OFF FEEDBACK OFF
SELECT cdb FROM v\$database;" | tr -d ' \r\n') == YES ]]; then
  SETC="ALTER SESSION SET CONTAINER = $PDB;"
else
  SETC=""; PDB=$(docker exec "$C" bash -c 'echo $ORACLE_SID')       # non-CDB: the service name equals the SID
fi
CONN="//127.0.0.1:1521/$PDB"

echo "== preparing test schema in $PDB"
sys >/dev/null <<EOF
$SETC
WHENEVER SQLERROR CONTINUE
DROP USER ot CASCADE;
DROP USER mon CASCADE;
DROP USER low CASCADE;
CREATE USER ot IDENTIFIED BY otpw QUOTA UNLIMITED ON USERS;
GRANT CREATE SESSION, CREATE TABLE TO ot;
CREATE USER mon IDENTIFIED BY monpw;
GRANT CREATE SESSION, SELECT_CATALOG_ROLE TO mon;
CREATE USER low IDENTIFIED BY lowpw;
GRANT CREATE SESSION TO low;
CREATE TABLE ot.t (id NUMBER PRIMARY KEY, v NUMBER, pad VARCHAR2(100)) TABLESPACE users;
INSERT INTO ot.t SELECT LEVEL, 0, RPAD('x', 100, 'x') FROM dual CONNECT BY LEVEL <= 20000;
COMMIT;
EXEC DBMS_STATS.GATHER_TABLE_STATS('OT', 'T')
UPDATE ot.t SET v = v + 1 WHERE id <= 6000;
COMMIT;
EXEC DBMS_STATS.FLUSH_DATABASE_MONITORING_INFO
EOF

echo "== 6 idle-in-transaction sessions, a blocker with a chain of two waiters, and a SELECT load"
OT="sqlplus -S ot/otpw@$CONN"
docker exec -d "$C" bash -c "
  for i in 11 12 13 14 15 16; do ( (echo \"UPDATE t SET v = v + 1 WHERE id = \$i;\"; sleep 70) | $OT >/dev/null 2>&1 & ); done
  ( (echo 'UPDATE t SET v = v + 1 WHERE id = 1;'; sleep 70) | $OT >/dev/null 2>&1 & )
  sleep 1
  ( (echo 'UPDATE t SET v = v + 10 WHERE id = 2;'; echo 'UPDATE t SET v = v + 10 WHERE id = 1;'; sleep 70) | $OT >/dev/null 2>&1 & )
  sleep 1
  ( (echo 'UPDATE t SET v = v + 100 WHERE id = 2;'; sleep 70) | $OT >/dev/null 2>&1 & )
  ( echo \"BEGIN FOR i IN 1..150 LOOP EXECUTE IMMEDIATE 'SELECT /* otload */ COUNT(*) FROM t t1 JOIN t t2 ON t1.id = t2.id WHERE t1.v >= :1' USING i; DBMS_SESSION.SLEEP(0.3); END LOOP; END;\"; echo '/' ) | $OT >/dev/null 2>&1 &
  sleep 60
" >/dev/null
sleep 8

echo "== Oracle $(docker exec "$C" bash -c 'echo $ORACLE_HOME' | sed 's|.*/||'): every view"
all=$(client "
  for v in 1 2 3 4 5 6; do
    echo \"##VIEW \$v\"
    bash /oratop/oratop.sh -u mon -c $CONN -V \$v -b -n 1 -i 2 2>&1
  done")
out=$(sed -n '/^##VIEW 1$/,/^##VIEW 2$/p' <<< "$all")
check "header names the version"          "$out" "Oracle 19."
check "header says READ-ONLY"             "$out" "READ-ONLY"
check "idle-tx counted (7: 6 + blocker)"  "$out" "idle-tx 7"
check "blocked sessions counted (2)"      "$out" "blocked 2"
check "alert line lists idle-in-tx"       "$out" "idle-in-tx 7"
check "Net line present"                  "$out" "Net  :"
check "Xact line shows aas"               "$out" "aas "
check "I/O line present"                  "$out" "I/O  :"
check "Disk line present"                 "$out" "Disk :"
check "top wait events panel"             "$out" "EVENT (C)"
check "top wait events include DB CPU"    "$out" "DB CPU"
check "session in lock wait is listed"    "$out" "enq: TX - row lock contention"
check "idle-tx session state ITX"         "$out" "ITX"
out=$(sed -n '/^##VIEW 2$/,/^##VIEW 3$/p' <<< "$all")
check "Locks: blocker -> waiter tree"     "$out" "+- "
check "Locks: second level (chain)"       "$out" "  +- "
check "Locks: lock object OT.T"           "$out" "OT.T"
check "Locks: open transactions"          "$out" "Open transactions"
out=$(sed -n '/^##VIEW 3$/,/^##VIEW 4$/p' <<< "$all")
check "Tables: OT.T listed"               "$out" "OT.T"
check "Tables: MOD% column"               "$out" "MOD%"
out=$(sed -n '/^##VIEW 4$/,/^##VIEW 5$/p' <<< "$all")
check "Redo/DG: redo groups"              "$out" "Redo log groups"
check "Redo/DG: archive destinations"     "$out" "Archive destinations"
out=$(sed -n '/^##VIEW 5$/,/^##VIEW 6$/p' <<< "$all")
check "TopSQL: the load statement"        "$out" "otload"
absent "TopSQL: no oratop statements"     "$out" "/*oratop*/"
out=$(sed -n '/^##VIEW 6$/,$p' <<< "$all")
check "Size: tablespaces"                 "$out" "TABLESPACE"
check "Size: SYSTEM tablespace"           "$out" "SYSTEM"

echo "== interval mode of the wait events, batch -n 2 without color codes"
out=$(client "bash /oratop/oratop.sh -u mon -c $CONN -b -n 2 -i 2 2>&1")
check "two outputs"                       "$(grep -c '^oratop ' <<< "$out")" "2"
absent "no color escape codes in batch"   "$out" $'\e['

echo "== restricted account, wrong password, remote host"
PW=lowpw; out=$(client "bash /oratop/oratop.sh -u low -c $CONN -b 2>&1")
check "account without catalog role is refused" "$out" "SELECT_CATALOG_ROLE"
PW=wrong; out=$(client "bash /oratop/oratop.sh -u mon -c $CONN -b 2>&1")
check "wrong password reported"           "$out" "ORA-01017"
PW=monpw
# same network but another host name (a container that joins a network gets the host name of that network's owner)
out=$(docker run --rm --network "container:$C" --cap-add SYS_ADMIN -v "$HERE_W:/oratop:ro" -e ORACLE_PWD=monpw oratop-client \
  bash -c "hostname some-other-host; bash /oratop/oratop.sh -u mon -c $CONN -b" 2>&1)
check "host name mismatch is not local"   "$out" "not a local database"

echo
if (( FAIL )); then echo "SOME CHECKS FAILED"; exit 1; fi
echo "ALL PASSED"
