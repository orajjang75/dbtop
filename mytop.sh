#!/usr/bin/env bash
# =============================================================================
# mytop.sh - top-style MySQL monitoring tool for the shell (sibling of mytop.sh)
#
# Requires: bash 4.3+, mysql client, df, tput, less / MySQL 8.0+ / runs locally on the DB server
# Privileges: read-only session. The monitoring account needs PROCESS, REPLICATION CLIENT and
#             SELECT on performance_schema.*. Nothing here modifies the database.
# Password:   never prompted. Use MYSQL_PWD, ~/.my.cnf or a login path (mysql_config_editor).
#
# Usage:
#   mytop.sh [-d schema] [-u user] [-P port] [-h localhost] [-S socket]
#            [-i interval] [-l log_file] [-V view] [-b -n count] [--help]
#
#   e.g. mytop.sh -u root -S /var/run/mysqld/mysqld.sock -i 5
# Keys: 1-6 view (Sessions/Locks/Tables/Repl-Binlog/TopSQL/Size-Disk) | s/S cycle/reverse sort | f filter
#       v full statement of a session (less) | i toggle idle sessions | +/- refresh interval | p pause
#       t compact mode | h help | q quit
# =============================================================================
MYTOP_VERSION="0.1.0"

set -u
export LC_NUMERIC=C

if (( BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 3) )); then
  printf 'mytop: bash 4.3 or newer is required (found %s)\n' "$BASH_VERSION" >&2
  exit 1
fi

# -----------------------------------------------------------------------------
# Defaults (precedence: command line > environment (MYSQL_*) > ~/.mytoprc > defaults)
# -----------------------------------------------------------------------------
DB_NAME=""                 # schema filter for later views (empty = all user schemas)
DB_USER=root
DB_PORT=3306
DB_HOST=""                 # empty = unix socket
DB_SOCKET=""               # empty = the client's default socket
INTERVAL=5
LOG_FILE="${HOME:-.}/.mytop/mytop.log"
BATCH=0
BATCH_COUNT=1

# Thresholds. Units: FS_ETA_* = hours, XACT_AGE_* / REPL_LAG_* = seconds
FS_WARN=70;        FS_CRIT=85
FS_ETA_WARN=24;    FS_ETA_CRIT=3
CPU_WARN=80;       CPU_CRIT=95
IOWAIT_WARN=20;    IOWAIT_CRIT=40
MEM_WARN=85;       MEM_CRIT=90
CONN_WARN=80;      CONN_CRIT=90
IDLETX_WARN=5
XACT_AGE_WARN=300; XACT_AGE_CRIT=1800
REPL_LAG_WARN=30;  REPL_LAG_CRIT=300
HLL_WARN=100000;   HLL_CRIT=1000000      # InnoDB history list length
FRAG_WARN=30;      FRAG_CRIT=60          # Tables view: DATA_FREE share of tables >= 100 MB

# Internal constants
QUERY_TIMEOUT=20      # max wait for one SQL batch response (s)
SLOW_PERIOD=30        # period for heavier queries such as SHOW BINARY LOGS (s)
RING_WINDOW=300       # window for growth rate / increase calculations (s)

# -----------------------------------------------------------------------------
# Global state
# -----------------------------------------------------------------------------
declare -A PREV CUR RATE DELTA      # for delta calculation (cumulative counters)
declare -A SEC SECERR               # raw query results per section / errors per section
declare -A RING                     # ring buffer: key -> "t:v t:v ..."
declare -A ALV ALBL ALVAL MK        # alert level / label / value / ! mark for the screen
declare -A FSF FSM FSU FSA FSP FSPATH FSOK FSSAME   # filesystem info
declare -A VAR                      # SHOW GLOBAL VARIABLES (startup)
declare -A SORT_IDX=([1]=0 [3]=0 [5]=0)
declare -A SORT_DESC=([1]=1 [3]=1 [5]=1)
declare -A QTEXT=() TBS_LOC=() TBS_PCT=() TBS_USED=() TBS_TOT=() TBS_MARK=()
TBS_NAMES=(); SNAMES=(); FILTER=""; SIZE_LAST=-1000000
TS_PREV=""; TS_PREV_T=""; TS_DELTA=""; TS_TOP=""; TS_READY=0; TS_SPAN=0
MASTER_STMT=""; TCOND=""
AKEYS=()
LVN=(OK WARN CRIT)
FSKEYS=(data binlog tmp)

PREV_T=""; CUR_T=""
CONNECTED=0; DB_IN=""; DB_OUT=""; DB_PID=""; DB_ERR=""; DB_LASTMSG=""
LOG_ERR=0; CLEANED=0; TERM_ACTIVE=0; STTY_SAVE=""
PAUSED=0; COMPACT=0; SHOW_IDLE=0; VIEW=1
RESIZED=0; NEED_DRAW=0; NEED_VIEW=0; FORCE_CYCLE=0
STATUS_MSG=""; STATUS_EXP=0
NOW_MS=0; NOW_S=0; LAST_MS=0; LAST_SLOW=-1000000
ROWS=24; COLS=80; RW=79
FRAME=""; R=""; LV=0; M=""
SRV_VER=""; MYSQL_VER=0; DATA_DIR=""; CORES=1; MAX_CONN=""
HAS_BINLOG=0; IN_REPLICA=0; UPTIME=""
S_TOT=""; S_ACT=""; S_SLEEP=""; S_ITX=""; S_WAIT=""; S_OLD=""
THR_CONN=""; THR_RUN=""; BP_DIRTY=""; BP_TOTAL=""; HLL=""
BINLOG_N=""; BINLOG_B=""
REPL_TXT=""
H_CPU=""; H_USR=""; H_SYS=""; H_IOW=""; H_LOAD=""; H_MEM=""; H_MAV=""; H_MTOT=""; H_SWAP=""
CPU_PREV=()
NET_RX=""; NET_TX=""; NET_IFS=""; NET_PREV_RX=""; NET_PREV_TX=""; NET_PREV_IFS=""; NET_PREV_MS=0
H_NET_IN=""; H_NET_OUT=""
CPU_RAW=""; LOADAVG=""; MEM_TOTAL=""; MEM_AVAIL=""; SW_TOTAL=""; SW_FREE=""
VIEW_SQL=""; REPL_STMT=""
GOT_SLOW=0; REPLY_LINE=""; LEFT=0; LINE=""; LINE_ITEM=""
CW=(); CA=(); CV=()
STARTUP_WARNS=()
DB_BASE=()
DB_ARGS=()
RP_IO=""; RP_SQL=""; RP_LAG=""; RP_HOST=""; RP_N=0; RP_BAD=0; RP_WORST=-1; RP_TXT=""; RP_SHOWN=0

# status counter name -> delta key
declare -A STMAP=(
  [Questions]=questions [Slow_queries]=slow [Com_commit]=commit [Com_rollback]=rollback
  [Innodb_rows_read]=rows_read [Innodb_rows_inserted]=rows_ins
  [Innodb_rows_updated]=rows_upd [Innodb_rows_deleted]=rows_del
  [Innodb_buffer_pool_read_requests]=bp_req [Innodb_buffer_pool_reads]=bp_reads
  [Innodb_data_read]=data_read [Innodb_data_written]=data_written
  [Innodb_os_log_written]=redo_written [Innodb_data_fsyncs]=fsyncs
  [Created_tmp_disk_tables]=tmp_disk [Aborted_connects]=aborted_conn
)
DELTA_KEYS=(questions slow commit rollback rows_read rows_ins rows_upd rows_del
  bp_req bp_reads data_read data_written redo_written fsyncs tmp_disk aborted_conn deadlocks)

# Terminal control sequences (filled in by init_term)
T_SMCUP=""; T_RMCUP=""; T_CIVIS=""; T_CNORM=""; T_EL=""; T_ED=""; T_HOME=""
C_RST=""; C_BOLD=""; C_RED=""; C_YEL=""; C_GRN=""; C_REV=""

# -----------------------------------------------------------------------------
# Common utilities
# -----------------------------------------------------------------------------
die() { printf 'mytop: %s\n' "$*" >&2; exit 1; }

is_uint() { [[ ${1:-} =~ ^[0-9]+$ ]]; }
is_num()  { [[ ${1:-} =~ ^-?[0-9]+(\.[0-9]+)?$ ]]; }

# Current time: NOW_MS (ms), NOW_S (s). Falls back to SECONDS when EPOCHREALTIME (bash 5+) is missing
now_ms() {
  if [[ -n ${EPOCHREALTIME:-} ]]; then
    local t=${EPOCHREALTIME/[.,]/}
    NOW_MS=$(( 10#$t / 1000 ))
  else
    NOW_MS=$(( SECONDS * 1000 ))
  fi
  NOW_S=$(( NOW_MS / 1000 ))
}


usage() {
  cat <<EOF
mytop ${MYTOP_VERSION} - top-style MySQL monitor (MySQL 8.0+, local only, read-only)

Usage: mytop.sh [-d schema] [-u user] [-P port] [-h localhost] [-S socket]
                [-i interval] [-l log_file] [-V view] [-b -n count] [--help]

  -d schema      schema to focus on in later views (default: all user schemas)
  -u user        connection user (default: root)
  -P port        port (default: \$MYSQL_TCP_PORT or 3306)
  -h host        localhost / 127.0.0.1 / ::1 only; connects over TCP (default: unix socket)
  -S socket      unix socket file (default: \$MYSQL_UNIX_PORT or the client default)
  -i sec         refresh interval, 1-60 seconds (default: 5)
  -l file        alert log file (default: ~/.mytop/mytop.log)
  -V view        first view, 1-6 (default 1); batch mode prints this view
  -b             batch mode (plain text, no colors or cursor control)
  -n count       number of batch-mode outputs (default: 1)
  --help         show this help

The password is never asked for: use MYSQL_PWD, ~/.my.cnf or a login path.
Required privileges: PROCESS, REPLICATION CLIENT, SELECT on performance_schema.*
EOF
}

log_msg() {
  [[ -n $LOG_FILE ]] || return 0
  local ts
  printf -v ts '%(%Y-%m-%d %H:%M:%S)T' -1
  if ! printf '%s %s\n' "$ts" "$1" 2>/dev/null >> "$LOG_FILE"; then
    LOG_ERR=1
  fi
}

init_log() {
  local dir=${LOG_FILE%/*}
  [[ $LOG_FILE == */* ]] || dir=.
  if ! mkdir -p -- "$dir" 2>/dev/null; then LOG_ERR=1; return 0; fi
  log_msg "[INFO] mytop ${MYTOP_VERSION} started (db=${DB_NAME} port=${DB_PORT})"
}

# Set an alert: set_alert <key> <level 0|1|2> <screen label> <value>
# - Logs only when the level changes. MK[key] is the ! / !! mark shown in the summary lines.
set_alert() {
  local key=$1 lvl=$2 label=$3 val=$4 prev
  if [[ -z ${ALV[$key]+x} ]]; then
    AKEYS+=("$key"); prev=0
  else
    prev=${ALV[$key]}
  fi
  ALV[$key]=$lvl; ALBL[$key]=$label; ALVAL[$key]=$val
  case $lvl in
    0) MK[$key]="" ;;
    1) MK[$key]="!" ;;
    *) MK[$key]="!!" ;;
  esac
  if (( lvl > prev )); then
    log_msg "[RAISE] ${LVN[$lvl]} $key $val"
  elif (( lvl == 0 && prev > 0 )); then
    log_msg "[CLEAR] $key $val"
  elif (( lvl < prev )); then
    log_msg "[LOWER] ${LVN[$lvl]} $key $val"
  fi
}

# level_of <integer> <warn> <crit>  -> LV (an empty threshold is disabled)
level_of() {
  local v=${1:-} w=${2:-} c=${3:-}
  LV=0
  is_uint "$v" || return 0
  if [[ -n $c ]] && (( 10#$v >= c )); then LV=2; return 0; fi
  if [[ -n $w ]] && (( 10#$v >= w )); then LV=1; fi
  return 0
}

# -----------------------------------------------------------------------------
# Number formatting (result in global R)
# -----------------------------------------------------------------------------
# 1,234 / 12.3k / 182k / 1.2M ...  (argument: integer or decimal string)
fmt_cnt() {
  local s=${1:-} i f1=""
  if ! is_num "$s"; then R="--"; return 0; fi
  i=${s%%.*}; i=${i#-}; i=$(( 10#${i:-0} ))
  [[ $s == *.* ]] && f1=${s#*.} && f1=${f1:0:1}
  if (( i < 10 )); then
    if [[ -n $f1 && $f1 != 0 ]]; then R="$i.$f1"; else R="$i"; fi
  elif (( i < 10000 )); then
    local out="" v=$i
    while (( ${#v} > 3 )); do out=",${v: -3}$out"; v=${v:0:${#v}-3}; done
    R="$v$out"
  elif (( i < 100000 )); then R="$(( i / 1000 )).$(( (i % 1000) / 100 ))k"
  elif (( i < 1000000 )); then R="$(( i / 1000 ))k"
  elif (( i < 100000000 )); then R="$(( i / 1000000 )).$(( (i % 1000000) / 100000 ))M"
  else R="$(( i / 1000000 ))M"
  fi
}

# bytes -> B/K/M/G/T with automatic unit
fmt_bytes() {
  local s=${1:-} v d=1 u=0 x
  local units=BKMGTP
  if ! is_num "$s"; then R="--"; return 0; fi
  v=${s%%.*}; v=${v#-}; v=$(( 10#${v:-0} ))
  if (( v < 1024 )); then R="${v}B"; return 0; fi
  while (( v * 10 / d >= 10240 && u < 5 )); do d=$(( d * 1024 )); u=$(( u + 1 )); done
  x=$(( v * 10 / d ))
  if (( x >= 1000 )); then R="$(( x / 10 ))${units:u:1}"; else R="$(( x / 10 )).$(( x % 10 ))${units:u:1}"; fi
}

# seconds -> MM:SS / H:MM:SS / NdHHh  (XACT and QRY columns of the lists)
fmt_dur() {
  local s=${1:-}
  if ! is_uint "$s"; then R="-"; return 0; fi
  s=$(( 10#$s ))
  if (( s < 3600 )); then printf -v R '%02d:%02d' $(( s / 60 )) $(( s % 60 ))
  elif (( s < 86400 )); then printf -v R '%d:%02d:%02d' $(( s / 3600 )) $(( s % 3600 / 60 )) $(( s % 60 ))
  else printf -v R '%dd%02dh' $(( s / 86400 )) $(( s % 86400 / 3600 ))
  fi
}

# seconds -> HH:MM:SS
fmt_hms() {
  local s=${1:-}
  if ! is_uint "$s"; then R="--"; return 0; fi
  s=$(( 10#$s ))
  printf -v R '%02d:%02d:%02d' $(( s / 3600 )) $(( s % 3600 / 60 )) $(( s % 60 ))
}

# lag (seconds, may be fractional) -> 0.3s / 41s / 12m / 3h
fmt_lag() {
  local s=${1:-} i f
  if ! is_num "$s" || [[ $s == -* ]]; then R="-"; return 0; fi
  i=${s%%.*}; i=$(( 10#${i:-0} ))
  f=""; [[ $s == *.* ]] && f=${s#*.}
  if (( i < 10 )); then R="$i.${f:0:1}s"; [[ -n $f ]] || R="${i}.0s"
  elif (( i < 120 )); then R="${i}s"
  elif (( i < 7200 )); then R="$(( i / 60 ))m"
  else R="$(( i / 3600 ))h"
  fi
}

# elapsed seconds -> 12s / 5m / 3h / 2d (empty value = never)
fmt_ago() {
  local s=${1:-}
  if ! is_uint "$s"; then R="never"; return 0; fi
  s=$(( 10#$s ))
  if (( s < 60 )); then R="${s}s"
  elif (( s < 3600 )); then R="$(( s / 60 ))m"
  elif (( s < 86400 )); then R="$(( s / 3600 ))h"
  else R="$(( s / 86400 ))d"
  fi
}

# -----------------------------------------------------------------------------
# Ring buffer ((time, value) samples of the last RING_WINDOW seconds)
# -----------------------------------------------------------------------------
ring_push() {
  local key=$1 val=$2 tv out="" arr=()
  read -r -a arr <<< "${RING[$key]:-}"
  for tv in "${arr[@]+"${arr[@]}"}"; do
    (( NOW_S - ${tv%%:*} <= RING_WINDOW )) && out+="$tv "
  done
  RING[$key]="$out$NOW_S:$val"
}

# ring_span <key> -> RS_DT (elapsed seconds), RS_DV (value change). RS_DT=0 when there are fewer than 2 samples
RS_DT=0; RS_DV=0
ring_span() {
  local arr=() first last
  RS_DT=0; RS_DV=0
  read -r -a arr <<< "${RING[$1]:-}"
  (( ${#arr[@]} >= 2 )) || return 0
  first=${arr[0]}; last=${arr[${#arr[@]}-1]}
  RS_DT=$(( ${last%%:*} - ${first%%:*} ))
  RS_DV=$(( ${last#*:} - ${first#*:} ))
}

# -----------------------------------------------------------------------------

# Config file ~/.mytoprc (KEY=VALUE). It is never sourced: it is parsed line by line and only allowed keys are applied.
RC_NUM_KEYS=" INTERVAL DB_PORT FS_WARN FS_CRIT FS_ETA_WARN FS_ETA_CRIT CPU_WARN CPU_CRIT IOWAIT_WARN IOWAIT_CRIT MEM_WARN MEM_CRIT CONN_WARN CONN_CRIT IDLETX_WARN XACT_AGE_WARN XACT_AGE_CRIT REPL_LAG_WARN REPL_LAG_CRIT HLL_WARN HLL_CRIT FRAG_WARN FRAG_CRIT "
RC_STR_KEYS=" DB_NAME DB_USER DB_HOST DB_SOCKET LOG_FILE "

load_rc() {
  local f="${HOME:-}/.mytoprc" line key val n=0
  [[ -n ${HOME:-} && -r $f ]] || return 0
  while IFS= read -r line || [[ -n $line ]]; do
    n=$(( n + 1 ))
    line=${line#"${line%%[![:space:]]*}"}
    line=${line%"${line##*[![:space:]]}"}
    [[ -z $line || $line == \#* ]] && continue
    if [[ $line != *=* ]]; then
      STARTUP_WARNS+=(".mytoprc:$n: not in KEY=VALUE form, ignored"); continue
    fi
    key=${line%%=*}; val=${line#*=}
    key=${key%"${key##*[![:space:]]}"}
    val=${val#"${val%%[![:space:]]*}"}
    case $val in
      \"*\") val=${val#\"}; val=${val%\"} ;;
      \'*\') val=${val#\'}; val=${val%\'} ;;
    esac
    if [[ ! $key =~ ^[A-Z_]+$ ]]; then
      STARTUP_WARNS+=(".mytoprc:$n: key not allowed, ignored"); continue
    fi
    if [[ $RC_NUM_KEYS == *" $key "* ]]; then
      if is_uint "$val"; then printf -v "$key" '%s' "$(( 10#$val ))"
      else STARTUP_WARNS+=(".mytoprc:$n: $key must be a number (ignored)"); fi
    elif [[ $RC_STR_KEYS == *" $key "* ]]; then
      printf -v "$key" '%s' "$val"
    else
      STARTUP_WARNS+=(".mytoprc:$n: unknown key $key (ignored)")
    fi
  done < "$f"
}


# Environment variables (MYSQL_*) take precedence over the config file
apply_env() {
  [[ -n ${MYSQL_TCP_PORT:-} ]] && DB_PORT=$MYSQL_TCP_PORT
  [[ -n ${MYSQL_HOST:-} ]] && DB_HOST=$MYSQL_HOST
  [[ -n ${MYSQL_UNIX_PORT:-} ]] && DB_SOCKET=$MYSQL_UNIX_PORT
  return 0
}

parse_args() {
  local opt a
  for a in "$@"; do
    case $a in --help) usage; exit 0 ;; esac
  done
  while getopts ':d:u:P:h:S:i:l:bn:V:' opt; do
    case $opt in
      d) DB_NAME=$OPTARG ;;
      u) DB_USER=$OPTARG ;;
      P) DB_PORT=$OPTARG ;;
      h) DB_HOST=$OPTARG ;;
      S) DB_SOCKET=$OPTARG ;;
      i) INTERVAL=$OPTARG ;;
      l) LOG_FILE=$OPTARG ;;
      b) BATCH=1 ;;
      n) BATCH_COUNT=$OPTARG ;;
      V) VIEW=$OPTARG ;;
      :) die "option -$OPTARG requires a value (see --help)" ;;
      *) die "unknown option: -$OPTARG (see --help)" ;;
    esac
  done
  if ! is_uint "$DB_PORT" || (( 10#$DB_PORT < 1 || 10#$DB_PORT > 65535 )); then die "invalid port: $DB_PORT"; fi
  DB_PORT=$(( 10#$DB_PORT ))
  if ! is_uint "$INTERVAL" || (( 10#$INTERVAL < 1 || 10#$INTERVAL > 60 )); then die "-i must be between 1 and 60: $INTERVAL"; fi
  INTERVAL=$(( 10#$INTERVAL ))
  if [[ ! $VIEW =~ ^[1-6]$ ]]; then die "-V must be 1-6: $VIEW"; fi
  if ! is_uint "$BATCH_COUNT" || (( 10#$BATCH_COUNT < 1 )); then die "-n must be an integer >= 1: $BATCH_COUNT"; fi
  BATCH_COUNT=$(( 10#$BATCH_COUNT ))
  if [[ -n $DB_HOST ]]; then
    case $DB_HOST in
      localhost|127.0.0.1|::1) ;;
      *) die "-h accepts only localhost (remote hosts are not supported; use -S for a unix socket): $DB_HOST" ;;
    esac
  fi
  if [[ -n $DB_SOCKET && $DB_SOCKET != /* ]]; then die "-S needs an absolute socket file path: $DB_SOCKET"; fi
}

# Session settings: read-only, short timeouts. The init command is re-applied on every (re)connect.
setup_session() {
  DB_BASE=(--no-auto-rehash --batch -N --unbuffered --force --connect-timeout=5
    --default-character-set=utf8mb4 -u "$DB_USER"
    "--init-command=SET SESSION transaction_read_only=ON, SESSION max_execution_time=5000, SESSION lock_wait_timeout=1")
  if [[ -n $DB_HOST ]]; then
    DB_BASE+=(--protocol=TCP -h "$DB_HOST" -P "$DB_PORT")
  elif [[ -n $DB_SOCKET ]]; then
    DB_BASE+=(--protocol=SOCKET -S "$DB_SOCKET")
  fi
  DB_ARGS=("${DB_BASE[@]}")
}

# One-shot mysql (for startup checks). Output = result (tabs -> 0x1f) or error message
mysql_once() {
  local out rc
  out=$(mysql "${DB_BASE[@]}" -e "$1" 2>&1); rc=$?
  printf '%s' "${out//$'\t'/$'\x1f'}"
  return "$rc"
}

startup_checks() {
  local out k v major minor patch pid grants
  command -v mysql >/dev/null 2>&1 || die "mysql client not found"
  command -v df >/dev/null 2>&1 || die "df not found"

  out=$(mysql_once "SHOW GLOBAL VARIABLES WHERE Variable_name IN ('version','version_comment','datadir','port','pid_file','log_bin','log_bin_basename','tmpdir','max_connections','performance_schema','read_only','information_schema_stats_expiry')") \
    || die "cannot connect to the database: ${out//$'\n'/ }"
  while IFS=$'\x1f' read -r k v; do
    [[ -n $k ]] && VAR[$k]=$v
  done <<< "$out"
  [[ -n ${VAR[version]:-} ]] || die "cannot read server version: ${out//$'\n'/ }"
  if [[ ${VAR[version]} == *MariaDB* || ${VAR[version_comment]:-} == *MariaDB* ]]; then
    die "MariaDB is not supported (MySQL 8.0 or newer only): ${VAR[version]}"
  fi
  IFS=. read -r major minor patch <<< "${VAR[version]}"
  patch=${patch%%[!0-9]*}
  if ! is_uint "$major" || ! is_uint "$minor" || ! is_uint "$patch"; then die "cannot parse the server version: ${VAR[version]}"; fi
  MYSQL_VER=$(( 10#$major * 10000 + 10#$minor * 100 + 10#$patch ))
  (( MYSQL_VER >= 80000 )) || die "only MySQL 8.0 or newer is supported (version=${VAR[version]})"
  SRV_VER=${VAR[version]%%-*}
  MAX_CONN=${VAR[max_connections]:-}
  set_version_sql

  # Local DB check: the data directory must exist here and the server process must be alive on this host
  DATA_DIR=${VAR[datadir]:-}
  DATA_DIR=${DATA_DIR%/}
  [[ -n $DATA_DIR && -d $DATA_DIR ]] || die "not a local database (datadir does not exist here: ${DATA_DIR:-?})"
  if [[ -n ${VAR[pid_file]:-} && -r ${VAR[pid_file]} ]]; then
    read -r pid < "${VAR[pid_file]}"
    if is_uint "$pid" && [[ ! -d /proc/$pid ]]; then
      die "not a local database (pid_file ${VAR[pid_file]} points to a process that does not exist here: $pid)"
    fi
  fi

  # Warnings only (does not exit)
  [[ ${VAR[performance_schema]:-} == ON ]] || STARTUP_WARNS+=("performance_schema is off: the Sessions view needs it")
  grants=$(mysql_once "SHOW GRANTS FOR CURRENT_USER()") || grants=""
  if [[ $grants != *"ALL PRIVILEGES"* && $grants != *PROCESS* ]]; then
    STARTUP_WARNS+=("the account may lack the PROCESS privilege: other sessions can be hidden")
  fi
  if [[ $grants != *"ALL PRIVILEGES"* && $grants != *"REPLICATION CLIENT"* && $grants != *"BINLOG ADMIN"* && $grants != *SUPER* ]]; then
    STARTUP_WARNS+=("the account may lack REPLICATION CLIENT: replication status and binary log sizes can be unavailable")
  fi

  HAS_BINLOG=0
  [[ ${VAR[log_bin]:-} == ON || ${VAR[log_bin]:-} == 1 ]] && HAS_BINLOG=1
  FSPATH[data]=$DATA_DIR; FSPATH[binlog]=""; FSPATH[tmp]=${VAR[tmpdir]:-}
  if (( HAS_BINLOG )) && [[ -n ${VAR[log_bin_basename]:-} ]]; then
    FSPATH[binlog]=${VAR[log_bin_basename]%/*}
    [[ ${VAR[log_bin_basename]} == */* ]] || FSPATH[binlog]=$DATA_DIR
  fi
  if [[ -n ${FSPATH[binlog]} && ! -d ${FSPATH[binlog]} ]]; then
    STARTUP_WARNS+=("cannot read the binary log directory: ${FSPATH[binlog]}")
  fi
  CORES=$(nproc 2>/dev/null) || CORES=1
  is_uint "$CORES" || CORES=1
}

# -----------------------------------------------------------------------------
# Resident mysql connection (coproc)
# -----------------------------------------------------------------------------
db_disconnect() {
  if [[ -n $DB_PID ]]; then
    kill "$DB_PID" 2>/dev/null
    wait "$DB_PID" 2>/dev/null
  fi
  DB_IN=""; DB_OUT=""; DB_PID=""; CONNECTED=0
}

# Send a batch of SQL. Each section starts with "SELECT '__MYTOP_S_<name>';".
# Reads until the __MYTOP_END__ marker and stores results in SEC[name] / SECERR[name]. Tabs become 0x1f.
db_exec() {
  local sql=$1 tmo=${2:-$QUERY_TIMEOUT} line cur="" deadline rem rc t
  DB_ERR=""; DB_LASTMSG=""
  [[ -n $DB_IN && -n $DB_OUT ]] || { DB_ERR="not connected"; return 1; }
  if ! printf '%s\nSELECT %s;\n' "$sql" "'__MYTOP_END__'" 2>/dev/null 1>&"$DB_IN"; then
    DB_ERR="write failed"; return 1
  fi
  now_ms; deadline=$(( NOW_MS + tmo * 1000 ))
  while :; do
    now_ms; rem=$(( deadline - NOW_MS ))
    if (( rem <= 0 )); then DB_ERR="timeout"; return 1; fi
    printf -v t '%d.%03d' $(( rem / 1000 )) $(( rem % 1000 ))
    if IFS= read -r -t "$t" -u "$DB_OUT" line; then
      case $line in
        __MYTOP_END__) return 0 ;;
        __MYTOP_S_*) cur=${line#__MYTOP_S_}; SEC[$cur]=""; SECERR[$cur]=""; continue ;;
      esac
      # connection lost / server gone: the client stays alive but every following statement fails -> give up right away
      case $line in ERROR\ 2006*|ERROR\ 2013*|ERROR\ 2055*) DB_ERR=${line:0:80}; return 1 ;; esac
      if [[ -z $cur ]]; then DB_ERR+="${DB_ERR:+ }$line"; continue; fi
      case $line in
        ERROR\ [0-9]*) SECERR[$cur]=$line; DB_LASTMSG=$line; continue ;;
        mysql:*|Warning*|Note*) continue ;;
      esac
      SEC[$cur]+="${SEC[$cur]:+$'\n'}${line//$'\t'/$'\x1f'}"
    else
      rc=$?
      (( rc > 128 )) && continue          # timeout: the remaining time is recomputed above
      DB_ERR=${DB_ERR:-${DB_LASTMSG:-"connection closed"}}
      return 1
    fi
  done
}

db_connect() {
  db_disconnect
  coproc DBC { exec mysql "${DB_ARGS[@]}" 2>&1; }
  DB_IN=${DBC[1]:-}; DB_OUT=${DBC[0]:-}; DB_PID=${DBC_PID:-}
  if db_exec "SELECT '__MYTOP_S_ping';
SELECT 1;" 10; then
    CONNECTED=1
    PREV=(); PREV_T=""
    set_alert db_conn 0 "db" "connected"
    return 0
  fi
  local why=$DB_ERR
  db_disconnect
  DB_ERR=$why
  set_alert db_conn 2 "db DISCONNECTED" "${why:0:60}"
  return 1
}


# -----------------------------------------------------------------------------
# SQL (instance wide; mytop's own connection is excluded)
# -----------------------------------------------------------------------------
IFS= read -r -d '' SQL_STATUS <<'EOF' || true
SELECT '__MYTOP_S_now';
SELECT UNIX_TIMESTAMP(NOW(3));
SELECT '__MYTOP_S_st';
SHOW GLOBAL STATUS WHERE Variable_name IN ('Uptime', 'Threads_connected', 'Threads_running',
  'Questions', 'Slow_queries', 'Com_commit', 'Com_rollback',
  'Innodb_rows_read', 'Innodb_rows_inserted', 'Innodb_rows_updated', 'Innodb_rows_deleted',
  'Innodb_buffer_pool_read_requests', 'Innodb_buffer_pool_reads',
  'Innodb_data_read', 'Innodb_data_written', 'Innodb_os_log_written', 'Innodb_data_fsyncs',
  'Innodb_buffer_pool_pages_dirty', 'Innodb_buffer_pool_pages_total',
  'Created_tmp_disk_tables', 'Aborted_connects');
SELECT '__MYTOP_S_im';
SELECT NAME, COUNT FROM information_schema.INNODB_METRICS
WHERE NAME IN ('trx_rseg_history_len', 'lock_deadlocks');
EOF

IFS= read -r -d '' SQL_SESS <<'EOF' || true
SELECT '__MYTOP_S_sess';
SELECT
  (SELECT COUNT(*) FROM performance_schema.threads t
    WHERE t.NAME = 'thread/sql/one_connection' AND t.PROCESSLIST_ID <> CONNECTION_ID()),
  (SELECT COUNT(*) FROM performance_schema.threads t
    WHERE t.NAME = 'thread/sql/one_connection' AND t.PROCESSLIST_ID <> CONNECTION_ID()
      AND t.PROCESSLIST_COMMAND NOT IN ('Sleep', 'Binlog Dump', 'Binlog Dump GTID')),
  (SELECT COUNT(*) FROM performance_schema.threads t
    WHERE t.NAME = 'thread/sql/one_connection' AND t.PROCESSLIST_ID <> CONNECTION_ID()
      AND t.PROCESSLIST_COMMAND = 'Sleep'),
  (SELECT COUNT(*) FROM information_schema.INNODB_TRX x
    JOIN performance_schema.threads t ON t.PROCESSLIST_ID = x.trx_mysql_thread_id
    WHERE t.PROCESSLIST_COMMAND = 'Sleep' AND x.trx_mysql_thread_id <> CONNECTION_ID()),
  (SELECT COUNT(*) FROM information_schema.INNODB_TRX WHERE trx_state = 'LOCK WAIT'),
  (SELECT IFNULL(MAX(TIMESTAMPDIFF(SECOND, trx_started, NOW())), 0) FROM information_schema.INNODB_TRX
    WHERE trx_mysql_thread_id <> CONNECTION_ID());
EOF

IFS= read -r -d '' SQL_REPLICAS <<'EOF' || true
SELECT '__MYTOP_S_replicas';
SELECT IFNULL(PROCESSLIST_HOST, '') FROM performance_schema.threads
WHERE PROCESSLIST_COMMAND LIKE 'Binlog Dump%' ORDER BY PROCESSLIST_ID;
EOF

# InnoDB tablespace files outside the data directory (their filesystems are watched too); queried every SLOW_PERIOD
IFS= read -r -d '' SQL_TBS <<'EOF' || true
SELECT '__MYTOP_S_tbs';
SELECT ts.NAME, df.PATH FROM information_schema.INNODB_TABLESPACES ts
JOIN information_schema.INNODB_DATAFILES df ON df.SPACE = ts.SPACE
WHERE df.PATH LIKE '/%' ORDER BY ts.NAME;
EOF

# Digest text flattened to one line
SQL_DTXT="REGEXP_REPLACE(LEFT(REGEXP_REPLACE(IFNULL(DIGEST_TEXT, ''), '[[:space:][:cntrl:]]+', ' '), 500), '[^ -~]', '?')"

# Query text flattened to one line (whitespace/control chars -> space, non-ASCII -> ?)
SQL_QTXT="REGEXP_REPLACE(LEFT(REGEXP_REPLACE(IFNULL(COALESCE(t.PROCESSLIST_INFO, e.SQL_TEXT), ''), '[[:space:][:cntrl:]]+', ' '), 500), '[^ -~]', '?')"

# Everything that differs between MySQL releases is decided here.
#  - 8.0.22 renamed SHOW SLAVE STATUS to SHOW REPLICA STATUS; 8.4 removed the old statement.
#    The columns keep their positions (the client runs with -N, so they are read by position):
#    2 Source_Host, 11 Replica_IO_Running, 12 Replica_SQL_Running, 33 Seconds_Behind_Source
set_version_sql() {
  if (( MYSQL_VER >= 80022 )); then REPL_STMT="SHOW REPLICA STATUS"; else REPL_STMT="SHOW SLAVE STATUS"; fi
  #  - SHOW MASTER STATUS was replaced by SHOW BINARY LOG STATUS in 8.2 (and removed in 8.4)
  if (( MYSQL_VER >= 80200 )); then MASTER_STMT="SHOW BINARY LOG STATUS"; else MASTER_STMT="SHOW MASTER STATUS"; fi
}


# Sort column names per view -> SNAMES
sort_names() {
  case $1 in
    1) SNAMES=(xact_age qry_age id state user host) ;;
    3) SNAMES=(data_len free_pct rows reads writes name) ;;
    5) SNAMES=(total_time calls avg_time) ;;
    *) SNAMES=() ;;
  esac
}

# Quote a value for a SQL string literal (without the surrounding quotes)
sql_esc() { R=${1//\\/\\\\}; R=${R//\'/\'\'}; }

# Schema condition for information_schema.TABLES: -d schema, otherwise every user schema
tables_cond() {
  TCOND="t.TABLE_TYPE = 'BASE TABLE' AND t.TABLE_SCHEMA NOT IN ('mysql', 'sys', 'information_schema', 'performance_schema')"
  if [[ -n $DB_NAME ]]; then sql_esc "$DB_NAME"; TCOND+=" AND t.TABLE_SCHEMA = '$R'"; fi
}

# Sessions: foreground threads (performance_schema) + open InnoDB transaction + first blocker (data_lock_waits).
# Idle sessions without a transaction are hidden unless SHOW_IDLE.
sql_sessions() {
  local idle_cond="AND NOT (t.PROCESSLIST_COMMAND = 'Sleep' AND x.trx_id IS NULL)" flt="" f col name dir="DESC"
  (( SHOW_IDLE )) && idle_cond=""
  sort_names 1; name=${SNAMES[${SORT_IDX[1]:-0}]}
  (( ${SORT_DESC[1]:-1} )) || dir="ASC"
  case $name in
    xact_age) col="s.xact" ;;
    qry_age) col="s.qry" ;;
    id) col="s.id" ;;
    state) col="s.lbl" ;;
    user) col="s.usr" ;;
    *) col="s.host" ;;
  esac
  if [[ -n $FILTER ]]; then
    sql_esc "$FILTER"; f=$R
    flt="WHERE LOCATE(LOWER('$f'), LOWER(s.usr)) > 0 OR LOCATE(LOWER('$f'), LOWER(s.host)) > 0
         OR LOCATE(LOWER('$f'), LOWER(s.lbl)) > 0 OR LOCATE(LOWER('$f'), LOWER(s.db)) > 0"
  fi
  VIEW_SQL="SELECT '__MYTOP_S_vsess';
WITH blk AS (
  SELECT CAST(w.REQUESTING_ENGINE_TRANSACTION_ID AS CHAR) AS rtrx,
         MIN(b.trx_mysql_thread_id) AS first_blocker,
         COUNT(DISTINCT b.trx_mysql_thread_id) AS n_blockers
  FROM performance_schema.data_lock_waits w
  JOIN information_schema.INNODB_TRX b ON b.trx_id = CAST(w.BLOCKING_ENGINE_TRANSACTION_ID AS CHAR)
  GROUP BY 1
)
SELECT s.id, s.usr, s.db, s.host, s.lbl, s.wt, IFNULL(s.xact, ''), IFNULL(s.qry, ''), s.blk, s.qtxt
FROM (
  SELECT t.PROCESSLIST_ID AS id,
         REGEXP_REPLACE(IFNULL(t.PROCESSLIST_USER, ''), '[^ -~]', '?') AS usr,
         IFNULL(t.PROCESSLIST_DB, '') AS db,
         IFNULL(t.PROCESSLIST_HOST, 'local') AS host,
         CASE WHEN t.PROCESSLIST_COMMAND = 'Sleep' THEN IF(x.trx_id IS NULL, 'sleep', 'idle-tx')
              WHEN t.PROCESSLIST_COMMAND LIKE 'Binlog Dump%' THEN 'binlog'
              ELSE 'active' END AS lbl,
         CASE WHEN x.trx_state = 'LOCK WAIT' THEN 'Lock:row' ELSE IFNULL(t.PROCESSLIST_STATE, '') END AS wt,
         TIMESTAMPDIFF(SECOND, x.trx_started, NOW()) AS xact,
         t.PROCESSLIST_TIME AS qry,
         IFNULL(CONCAT(blk.first_blocker, IF(blk.n_blockers > 1, CONCAT('+', blk.n_blockers - 1), '')), '') AS blk,
         $SQL_QTXT AS qtxt
  FROM performance_schema.threads t
  LEFT JOIN information_schema.INNODB_TRX x ON x.trx_mysql_thread_id = t.PROCESSLIST_ID
  LEFT JOIN blk ON blk.rtrx = x.trx_id
  LEFT JOIN performance_schema.events_statements_current e ON e.THREAD_ID = t.THREAD_ID
  WHERE t.NAME = 'thread/sql/one_connection'
    AND t.PROCESSLIST_ID <> CONNECTION_ID()
    $idle_cond
) s
$flt
ORDER BY ($col IS NULL), $col $dir, s.id
LIMIT $(( ROWS + 5 ));
"
}

# Blocking tree: starts from the top-level blockers (sessions that block others but are not blocked) and follows the waiters.
# Second part: metadata lock waits (sys.schema_table_lock_waits; needs SELECT on sys.*).
sql_locks() {
  VIEW_SQL="SELECT '__MYTOP_S_vlock';
WITH RECURSIVE edges AS (
  SELECT DISTINCT b.trx_mysql_thread_id AS blocker, r.trx_mysql_thread_id AS waiter
  FROM performance_schema.data_lock_waits w
  JOIN information_schema.INNODB_TRX r ON r.trx_id = CAST(w.REQUESTING_ENGINE_TRANSACTION_ID AS CHAR)
  JOIN information_schema.INNODB_TRX b ON b.trx_id = CAST(w.BLOCKING_ENGINE_TRANSACTION_ID AS CHAR)
), roots AS (
  SELECT DISTINCT blocker AS id FROM edges WHERE blocker NOT IN (SELECT waiter FROM edges)
), tree AS (
  SELECT id, 0 AS depth, CAST(LPAD(id, 12, '0') AS CHAR(1000)) AS path FROM roots
  UNION ALL
  SELECT e.waiter, tr.depth + 1, CONCAT(tr.path, '.', LPAD(e.waiter, 12, '0'))
  FROM tree tr JOIN edges e ON e.blocker = tr.id
  WHERE LOCATE(LPAD(e.waiter, 12, '0'), tr.path) = 0 AND tr.depth < 20
)
SELECT tr.depth, tr.id,
       CASE WHEN x.trx_state = 'LOCK WAIT' THEN 'lock-wait'
            WHEN t.PROCESSLIST_COMMAND = 'Sleep' THEN IF(x.trx_id IS NULL, 'sleep', 'idle-tx')
            ELSE 'active' END,
       IFNULL(TIMESTAMPDIFF(SECOND, x.trx_started, NOW()), ''),
       IFNULL((SELECT CONCAT(dl.LOCK_TYPE, ':', dl.LOCK_MODE) FROM performance_schema.data_locks dl
               WHERE dl.ENGINE_LOCK_ID = x.trx_requested_lock_id LIMIT 1), ''),
       IFNULL((SELECT CONCAT(dl.OBJECT_SCHEMA, '.', dl.OBJECT_NAME) FROM performance_schema.data_locks dl
               WHERE dl.ENGINE_LOCK_ID = x.trx_requested_lock_id LIMIT 1), ''),
       $SQL_QTXT
FROM tree tr
LEFT JOIN performance_schema.threads t ON t.PROCESSLIST_ID = tr.id
LEFT JOIN information_schema.INNODB_TRX x ON x.trx_mysql_thread_id = tr.id
LEFT JOIN performance_schema.events_statements_current e ON e.THREAD_ID = t.THREAD_ID
ORDER BY tr.path
LIMIT $(( ROWS + 5 ));
SELECT '__MYTOP_S_vmdl';
SELECT waiting_pid, blocking_pid, CONCAT(object_schema, '.', object_name),
       CONCAT(waiting_lock_type, ' <- ', blocking_lock_type),
       REGEXP_REPLACE(LEFT(REGEXP_REPLACE(IFNULL(waiting_query, ''), '[[:space:][:cntrl:]]+', ' '), 500), '[^ -~]', '?')
FROM sys.schema_table_lock_waits ORDER BY waiting_pid LIMIT 10;
"
}

# Tables: size, fragmentation (DATA_FREE) and cumulative row operations of every user table
sql_tables() {
  local flt="" f col name dir="DESC"
  sort_names 3; name=${SNAMES[${SORT_IDX[3]:-0}]}
  (( ${SORT_DESC[3]:-1} )) || dir="ASC"
  tables_cond
  if [[ -n $FILTER ]]; then
    sql_esc "$FILTER"; f=$R
    flt="WHERE LOCATE(LOWER('$f'), LOWER(s.nm)) > 0"
  fi
  case $name in
    data_len) col="(s.data_ + s.idx_)" ;;
    free_pct) col="s.pct_" ;;
    rows) col="s.rws" ;;
    reads) col="s.rd" ;;
    writes) col="s.wr" ;;
    *) col="s.nm" ;;
  esac
  VIEW_SQL="SELECT '__MYTOP_S_vtab';
SELECT s.nm, s.rws, s.data_, s.idx_, s.free_, IFNULL(s.pct_, 0), s.rd, s.wr
FROM (
  SELECT CONCAT(t.TABLE_SCHEMA, '.', t.TABLE_NAME) AS nm,
         IFNULL(t.TABLE_ROWS, 0) AS rws, IFNULL(t.DATA_LENGTH, 0) AS data_, IFNULL(t.INDEX_LENGTH, 0) AS idx_,
         IFNULL(t.DATA_FREE, 0) AS free_,
         ROUND(100 * IFNULL(t.DATA_FREE, 0) / NULLIF(IFNULL(t.DATA_LENGTH, 0) + IFNULL(t.INDEX_LENGTH, 0) + IFNULL(t.DATA_FREE, 0), 0), 1) AS pct_,
         IFNULL(io.COUNT_READ, 0) AS rd, IFNULL(io.COUNT_WRITE, 0) AS wr
  FROM information_schema.TABLES t
  LEFT JOIN performance_schema.table_io_waits_summary_by_table io
         ON io.OBJECT_SCHEMA = t.TABLE_SCHEMA AND io.OBJECT_NAME = t.TABLE_NAME
  WHERE $TCOND
) s
$flt
ORDER BY ($col IS NULL), $col $dir, s.nm
LIMIT $(( ROWS + 5 ));
"
}

# Repl/Binlog: the replica channels come from the SHOW REPLICA STATUS of every cycle (SEC[replst])
sql_repl() {
  VIEW_SQL=""
  VIEW_SQL+="SELECT '__MYTOP_S_vdump';
SELECT PROCESSLIST_ID, IFNULL(PROCESSLIST_USER, ''), IFNULL(PROCESSLIST_HOST, ''), IFNULL(PROCESSLIST_TIME, ''),
       IFNULL(PROCESSLIST_STATE, '')
FROM performance_schema.threads WHERE PROCESSLIST_COMMAND LIKE 'Binlog Dump%' ORDER BY PROCESSLIST_ID;
SELECT '__MYTOP_S_vgtid';
SELECT @@gtid_mode, @@binlog_format, @@sync_binlog, @@innodb_flush_log_at_trx_commit, @@binlog_expire_logs_seconds;
"
  if (( HAS_BINLOG )); then
    VIEW_SQL+="SELECT '__MYTOP_S_vmst';
$MASTER_STMT;
SELECT '__MYTOP_S_vbl';
SHOW BINARY LOGS;
"
  fi
}

# TopSQL: snapshot of the cumulative statement digests. Query text is fetched separately, only for the top rows.
# mytop's own statements are left out (no default schema and they read the monitoring tables / SHOW / SELECT ?).
sql_topsql() {
  VIEW_SQL="SELECT '__MYTOP_S_vtst';
SELECT UNIX_TIMESTAMP(NOW(3));
SELECT '__MYTOP_S_vts';
SELECT IFNULL(SCHEMA_NAME, '-'), DIGEST, COUNT_STAR, ROUND(SUM_TIMER_WAIT / 1000000000, 3),
       SUM_ROWS_EXAMINED, SUM_ROWS_SENT
FROM performance_schema.events_statements_summary_by_digest
WHERE DIGEST IS NOT NULL
  AND NOT (SCHEMA_NAME IS NULL AND (DIGEST_TEXT LIKE 'SHOW %' OR DIGEST_TEXT = 'SELECT ?'
           OR DIGEST_TEXT LIKE '%performance\\\\_schema%' OR DIGEST_TEXT LIKE '%information\\\\_schema%'
           OR DIGEST_TEXT LIKE '%UNIX\\\\_TIMESTAMP%' OR DIGEST_TEXT LIKE 'SET %'))
ORDER BY SUM_TIMER_WAIT DESC LIMIT 5000;
"
}

# Size/Disk: involves scans of information_schema, so it is queried at most once every 30 seconds
sql_size() {
  VIEW_SQL=""
  if (( NOW_S - SIZE_LAST < SLOW_PERIOD )) && [[ -n ${SEC[vsz1]:-} ]]; then return 0; fi
  tables_cond
  VIEW_SQL="SELECT '__MYTOP_S_vsz1';
SELECT IFNULL(SUM(t.DATA_LENGTH + t.INDEX_LENGTH), 0), IFNULL(SUM(t.DATA_FREE), 0), COUNT(*)
FROM information_schema.TABLES t WHERE $TCOND;
SELECT '__MYTOP_S_vsz2';
SELECT t.TABLE_SCHEMA, COUNT(*), SUM(t.DATA_LENGTH), SUM(t.INDEX_LENGTH), SUM(t.DATA_FREE)
FROM information_schema.TABLES t WHERE $TCOND
GROUP BY t.TABLE_SCHEMA ORDER BY SUM(t.DATA_LENGTH + t.INDEX_LENGTH) DESC, 1 LIMIT 10;
SELECT '__MYTOP_S_vsz3';
SELECT CONCAT(t.TABLE_SCHEMA, '.', t.TABLE_NAME), IFNULL(t.DATA_LENGTH, 0) + IFNULL(t.INDEX_LENGTH, 0),
       IFNULL(t.DATA_LENGTH, 0), IFNULL(t.INDEX_LENGTH, 0), IFNULL(t.DATA_FREE, 0)
FROM information_schema.TABLES t WHERE $TCOND
ORDER BY 2 DESC, 1 LIMIT 10;
"
}

# SQL of the current view -> VIEW_SQL
build_view_sql() {
  VIEW_SQL=""
  case $VIEW in
    1) sql_sessions ;;
    2) sql_locks ;;
    3) sql_tables ;;
    4) sql_repl ;;
    5) sql_topsql ;;
    6) sql_size ;;
    *) ;;
  esac
}

# -----------------------------------------------------------------------------
# collect_* : collection
# -----------------------------------------------------------------------------
collect_os() {
  local k v _x u n s i w q sq st
  CPU_RAW=""
  if [[ -r /proc/stat ]]; then
    read -r _x u n s i w q sq st _x < /proc/stat
    CPU_RAW="$u $n $s $i $w $q $sq ${st:-0}"
  fi
  LOADAVG=""
  if [[ -r /proc/loadavg ]]; then
    local l1 l5 l15
    read -r l1 l5 l15 _x < /proc/loadavg
    LOADAVG="$l1 $l5 $l15"
  fi
  MEM_TOTAL=""; MEM_AVAIL=""; SW_TOTAL=""; SW_FREE=""
  if [[ -r /proc/meminfo ]]; then
    while read -r k v _x; do
      case $k in
        MemTotal:) MEM_TOTAL=$v ;;
        MemAvailable:) MEM_AVAIL=$v ;;
        SwapTotal:) SW_TOTAL=$v ;;
        SwapFree:) SW_FREE=$v ;;
      esac
    done < /proc/meminfo
  fi
  collect_net
}

# Network: cumulative rx/tx bytes summed over physical-like interfaces (/proc/net/dev).
# Skipped to avoid double counting: lo, container/VM virtual links, VLAN sub-interfaces (name has a dot),
# and bond/bridge members (they have a "master"; the bond/bridge itself is counted).
collect_net() {
  local line ifn rxb txb rx=0 tx=0 names=""
  NET_RX=""; NET_TX=""; NET_IFS=""
  [[ -r /proc/net/dev ]] || return 0
  while read -r line; do
    line=${line/:/ }
    read -r ifn rxb _ _ _ _ _ _ _ txb _ <<< "$line"
    is_uint "$rxb" || continue
    is_uint "$txb" || continue
    case $ifn in
      lo|veth*|docker*|br-*|virbr*|*.*) continue ;;
    esac
    [[ -e /sys/class/net/$ifn/master ]] && continue
    rx=$(( rx + rxb )); tx=$(( tx + txb )); names+="${names:+,}$ifn"
  done < /proc/net/dev
  [[ -n $names ]] || return 0
  NET_RX=$rx; NET_TX=$tx; NET_IFS=$names
}

# Collect usage of data / binlog / tmp with df -P -B1 (called per path so the output order cannot get mixed up)
collect_disk_fs() {
  local k p fs tot used avail pct mnt _h
  FSOK=(); FSSAME=()
  for k in "${FSKEYS[@]}"; do
    p=${FSPATH[$k]:-}
    [[ -n $p ]] || continue
    if [[ ! -d $p ]]; then FSOK[$k]="err"; continue; fi
    fs=""
    { read -r _h; read -r fs tot used avail pct mnt; } < <(df -P -B1 -- "$p" 2>/dev/null)
    if [[ -n $fs ]] && is_uint "$tot" && is_uint "$used" && is_uint "$avail"; then
      FSF[$k]=$fs; FSM[$k]=$mnt; FSU[$k]=$used; FSA[$k]=$avail
      FSOK[$k]="ok"
    else
      FSOK[$k]="err"
    fi
  done
}


collect_db() {
  local sql
  sql=$SQL_STATUS$SQL_SESS$SQL_REPLICAS"SELECT '__MYTOP_S_replst';
$REPL_STMT;
"
  now_ms
  GOT_SLOW=0
  if (( NOW_S - LAST_SLOW >= SLOW_PERIOD )); then
    if (( HAS_BINLOG )); then sql+="SELECT '__MYTOP_S_binlog';
SHOW BINARY LOGS;
"; fi
    sql+=$SQL_TBS
    LAST_SLOW=$NOW_S
    GOT_SLOW=1
  fi
  build_view_sql
  sql+=$VIEW_SQL
  db_exec "$sql"
}

refresh_view() {
  (( CONNECTED )) || return 0
  now_ms
  build_view_sql
  [[ -n $VIEW_SQL ]] || return 0
  if db_exec "$VIEW_SQL"; then
    post_view
  else
    on_db_failure
  fi
}

on_db_failure() {
  local why=$DB_ERR
  db_disconnect
  PREV=(); PREV_T=""
  ts_reset
  set_alert db_conn 2 "db DISCONNECTED" "${why:0:60}"
}

# -----------------------------------------------------------------------------
# calc_* : delta calculation and evaluation
# -----------------------------------------------------------------------------
sec_ok() { [[ -z ${SECERR[$1]:-} && -n ${SEC[$1]:-} ]]; }

# Host line (spec 6.1)
calc_os() {
  local u n s i w q sq st tot d_tot d_idl d_iow d_usr d_sys
  H_CPU=""; H_USR=""; H_SYS=""; H_IOW=""
  if [[ -n $CPU_RAW ]]; then
    read -r u n s i w q sq st <<< "$CPU_RAW"
    tot=$(( u + n + s + i + w + q + sq + st ))
    if (( ${#CPU_PREV[@]} == 9 )); then
      d_tot=$(( tot - CPU_PREV[8] ))
      if (( d_tot > 0 )); then
        d_idl=$(( i + w - CPU_PREV[3] - CPU_PREV[4] ))
        d_iow=$(( w - CPU_PREV[4] ))
        d_usr=$(( u + n - CPU_PREV[0] - CPU_PREV[1] ))
        d_sys=$(( s + q + sq - CPU_PREV[2] - CPU_PREV[5] - CPU_PREV[6] ))
        H_CPU=$(( 100 - 100 * d_idl / d_tot ))
        H_IOW=$(( 100 * d_iow / d_tot ))
        H_USR=$(( 100 * d_usr / d_tot ))
        H_SYS=$(( 100 * d_sys / d_tot ))
        (( H_CPU < 0 )) && H_CPU=0
      fi
    fi
    CPU_PREV=("$u" "$n" "$s" "$i" "$w" "$q" "$sq" "$st" "$tot")
  fi
  if [[ -n $H_CPU ]]; then
    level_of "$H_CPU" "$CPU_WARN" "$CPU_CRIT"; set_alert cpu "$LV" "cpu" "${H_CPU}%"
    level_of "$H_IOW" "$IOWAIT_WARN" "$IOWAIT_CRIT"; set_alert iowait "$LV" "iowait" "${H_IOW}%"
  fi

  # load: 1-minute load > core count -> WARN (decimals are compared as x100 integers)
  H_LOAD=""
  if [[ -n $LOADAVG ]]; then
    local l1 l5 l15 l1c
    read -r l1 l5 l15 <<< "$LOADAVG"
    H_LOAD="$l1/$l5/$l15"
    if [[ $l1 =~ ^([0-9]+)\.([0-9]+)$ ]]; then
      l1c=$(( 10#${BASH_REMATCH[1]} * 100 + 10#${BASH_REMATCH[2]:0:2} ))
      if (( l1c > CORES * 100 )); then LV=1; else LV=0; fi
      set_alert load "$LV" "load" "$l1/${CORES}c"
    fi
  fi

  # mem: 1 - MemAvailable/MemTotal
  H_MEM=""; H_MAV=""; H_MTOT=""
  if is_uint "$MEM_TOTAL" && is_uint "$MEM_AVAIL" && (( MEM_TOTAL > 0 )); then
    H_MEM=$(( 100 - 100 * MEM_AVAIL / MEM_TOTAL ))
    H_MAV=$(( MEM_AVAIL * 1024 )); H_MTOT=$(( MEM_TOTAL * 1024 ))
    level_of "$H_MEM" "$MEM_WARN" "$MEM_CRIT"; set_alert mem "$LV" "mem" "${H_MEM}%"
  fi

  # network: bytes/s since the previous cycle (no alert threshold). The interface set must be unchanged and counters must not go backwards
  H_NET_IN=""; H_NET_OUT=""
  if [[ -n $NET_IFS ]]; then
    local dt_ms=$(( NOW_MS - NET_PREV_MS ))
    if [[ $NET_IFS == "$NET_PREV_IFS" ]] && is_uint "$NET_PREV_RX" && (( dt_ms > 0 && NET_RX >= NET_PREV_RX && NET_TX >= NET_PREV_TX )); then
      H_NET_IN=$(( (NET_RX - NET_PREV_RX) * 1000 / dt_ms ))
      H_NET_OUT=$(( (NET_TX - NET_PREV_TX) * 1000 / dt_ms ))
    fi
    NET_PREV_RX=$NET_RX; NET_PREV_TX=$NET_TX; NET_PREV_IFS=$NET_IFS; NET_PREV_MS=$NOW_MS
  fi

  # swap: WARN if usage increased within the last 5 minutes
  H_SWAP=""
  if is_uint "$SW_TOTAL" && is_uint "$SW_FREE"; then
    if (( SW_TOTAL == 0 )); then
      H_SWAP="-"
    else
      local sw_used=$(( SW_TOTAL - SW_FREE ))
      H_SWAP="$(( 100 * sw_used / SW_TOTAL ))%"
      ring_push swap_used "$sw_used"
      ring_span swap_used
      if (( RS_DV > 0 )); then LV=1; else LV=0; fi
      set_alert swap "$LV" "swap" "$H_SWAP"
    fi
  fi
}


# awk: cumulative values -> per-interval delta / per-second rate. Input "key prev cur"; prev "-" means no baseline
# shellcheck disable=SC2016
AWK_DELTA='
NF < 3 { next }
{
  k = $1; p = $2; c = $3; dt = tc - tp
  if (p == "-" || dt <= 0 || c + 0 < p + 0) { print k, "--", "--"; ok[k] = 0; next }
  d = c - p; D[k] = d; ok[k] = 1
  printf "%s %.0f %.2f\n", k, d, d / dt
}
END {
  if (ok["bp_req"] && ok["bp_reads"] && D["bp_req"] > 0)
  {
    v = 100 * (D["bp_req"] - D["bp_reads"]) / D["bp_req"]
    if (v < 0) v = 0
    printf "hit_pct %.2f %.2f\n", v, v
  }
  else print "hit_pct -- --"
}'

calc_db() {
  local k val d r input="" name cnt line
  CUR=(); CUR_T=""
  UPTIME=""; THR_CONN=""; THR_RUN=""; BP_DIRTY=""; BP_TOTAL=""; HLL=""

  if sec_ok now && is_num "${SEC[now]}"; then CUR_T=${SEC[now]}; fi
  if sec_ok st; then
    while IFS=$'\x1f' read -r k val; do
      [[ -n $k ]] || continue
      is_uint "$val" || continue
      case $k in
        Uptime) UPTIME=$val ;;
        Threads_connected) THR_CONN=$val ;;
        Threads_running) THR_RUN=$val ;;
        Innodb_buffer_pool_pages_dirty) BP_DIRTY=$val ;;
        Innodb_buffer_pool_pages_total) BP_TOTAL=$val ;;
      esac
      [[ -n ${STMAP[$k]:-} ]] && CUR[${STMAP[$k]}]=$val
    done <<< "${SEC[st]}"
  fi
  if sec_ok im; then
    while IFS=$'\x1f' read -r name cnt; do
      case $name in
        trx_rseg_history_len) is_uint "$cnt" && HLL=$cnt ;;
        lock_deadlocks) is_uint "$cnt" && CUR[deadlocks]=$cnt ;;
      esac
    done <<< "${SEC[im]}"
  fi

  S_TOT=""; S_ACT=""; S_SLEEP=""; S_ITX=""; S_WAIT=""; S_OLD=""
  if sec_ok sess; then
    IFS=$'\x1f' read -r S_TOT S_ACT S_SLEEP S_ITX S_WAIT S_OLD <<< "${SEC[sess]}"
  fi

  # Interval delta (reference time is the DB clock). Keys without a value are skipped.
  RATE=(); DELTA=()
  if [[ -n $CUR_T ]]; then
    for k in "${DELTA_KEYS[@]}"; do
      [[ -n ${CUR[$k]:-} ]] || continue
      input+="$k ${PREV[$k]:--} ${CUR[$k]}"$'\n'
    done
    while read -r k d r; do
      DELTA[$k]=$d; RATE[$k]=$r
    done < <(LC_ALL=C awk -v tp="${PREV_T:-0}" -v tc="$CUR_T" "$AWK_DELTA" <<< "$input")
    PREV=()
    for k in "${!CUR[@]}"; do PREV[$k]=${CUR[$k]}; done
    PREV_T=$CUR_T
  fi

  if (( GOT_SLOW )) && (( HAS_BINLOG )); then
    BINLOG_N=""; BINLOG_B=""
    if sec_ok binlog; then
      local n=0 sum=0 f sz _e
      while IFS=$'\x1f' read -r f sz _e; do
        [[ -n $f ]] || continue
        is_uint "$sz" || continue
        n=$(( n + 1 )); sum=$(( sum + sz ))
      done <<< "${SEC[binlog]}"
      BINLOG_N=$n; BINLOG_B=$sum
      ring_push binlogdir "$sum"
    fi
  fi

  (( GOT_SLOW )) && calc_tablespaces
  calc_db_alerts
  calc_repl
}

calc_db_alerts() {
  local pct
  # connections / max_connections (Threads_connected includes mytop's own connection)
  if is_uint "$THR_CONN" && is_uint "$MAX_CONN" && (( MAX_CONN > 0 )); then
    pct=$(( 100 * (THR_CONN > 0 ? THR_CONN - 1 : 0) / MAX_CONN ))
    level_of "$pct" "$CONN_WARN" "$CONN_CRIT"; set_alert conn "$LV" "conn" "${pct}%"
  fi
  if is_uint "$S_ITX"; then
    level_of "$S_ITX" "$IDLETX_WARN" ""; set_alert idle_tx "$LV" "idle-in-tx" "$S_ITX"
  fi
  if is_uint "$S_OLD"; then
    level_of "$S_OLD" "$XACT_AGE_WARN" "$XACT_AGE_CRIT"; fmt_hms "$S_OLD"
    set_alert xact_age "$LV" "oldest xact" "$R"
  fi
  if is_uint "$S_WAIT"; then
    level_of "$S_WAIT" 1 ""; set_alert blocked "$LV" "lock wait" "$S_WAIT"
  fi
  if is_uint "$HLL"; then
    level_of "$HLL" "$HLL_WARN" "$HLL_CRIT"; fmt_cnt "$HLL"; set_alert hll "$LV" "history list" "$R"
  fi
}

# Replication parsing: one SHOW REPLICA STATUS row per channel (columns by position, see set_version_sql)
repl_rec_done() {
  local lagtxt lvl=0 txt
  (( RP_N += 1 ))
  if [[ $RP_IO != Yes || $RP_SQL != Yes ]]; then RP_BAD=$(( RP_BAD + 1 )); fi
  if is_uint "$RP_LAG"; then
    (( RP_LAG > RP_WORST )) && RP_WORST=$RP_LAG
    fmt_lag "$RP_LAG"; lagtxt=$R
  else
    lagtxt="n/a"
  fi
  level_of "$RP_LAG" "$REPL_LAG_WARN" "$REPL_LAG_CRIT"; lvl=$LV
  if [[ $RP_IO != Yes || $RP_SQL != Yes ]]; then lvl=2; fi
  case $lvl in 1) M="!" ;; 2) M="!!" ;; *) M="" ;; esac
  if (( RP_SHOWN < 2 )); then
    txt="${RP_HOST:-?} io:${RP_IO:-?} sql:${RP_SQL:-?} lag ${lagtxt}${M}"
    RP_TXT+="${RP_TXT:+   }$txt"
    RP_SHOWN=$(( RP_SHOWN + 1 ))
  fi
  RP_IO=""; RP_SQL=""; RP_LAG=""; RP_HOST=""
}

# Repl line: replica side from SHOW REPLICA STATUS, source side from the Binlog Dump threads
calc_repl() {
  local nrep=0 hosts="" h
  REPL_TXT="none"; IN_REPLICA=0
  RP_IO=""; RP_SQL=""; RP_LAG=""; RP_HOST=""; RP_N=0; RP_BAD=0; RP_WORST=-1; RP_TXT=""; RP_SHOWN=0
  if [[ -n ${SECERR[replst]:-} ]]; then
    REPL_TXT="n/a (${SECERR[replst]:0:60})"
  elif [[ -n ${SEC[replst]:-} ]]; then
    local -a f
    while IFS=$'\x1f' read -r -a f; do
      (( ${#f[@]} >= 12 )) || continue
      RP_HOST=${f[1]}; RP_IO=${f[10]}; RP_SQL=${f[11]}; RP_LAG=${f[32]:-}
      repl_rec_done
    done <<< "${SEC[replst]}"
    if (( RP_N > 0 )); then
      IN_REPLICA=1
      REPL_TXT="replica of $RP_TXT"
      (( RP_N > RP_SHOWN )) && REPL_TXT+=" +$(( RP_N - RP_SHOWN )) more"
      if (( RP_BAD > 0 )); then
        set_alert repl_run 2 "replication stopped" "$RP_BAD"
      else
        set_alert repl_run 0 "replication" "ok"
      fi
      if (( RP_WORST >= 0 )); then
        level_of "$RP_WORST" "$REPL_LAG_WARN" "$REPL_LAG_CRIT"
        fmt_lag "$RP_WORST"; set_alert repl_lag "$LV" "replica lag" "$R"
      fi
    fi
  fi
  if sec_ok replicas; then
    while IFS= read -r h; do
      [[ -n $h ]] || continue
      nrep=$(( nrep + 1 ))
      (( nrep <= 3 )) && hosts+="${hosts:+,}$h"
    done <<< "${SEC[replicas]}"
    if (( nrep > 0 )); then
      local src="source: $nrep replica(s) ($hosts)"
      if (( IN_REPLICA )); then REPL_TXT+="   $src"; else REPL_TXT=$src; fi
    fi
  fi
}

# Disk line: usage, growth rate, time until full
calc_disk() {
  local k pct tot rate_h eta_h lvl lvl2 other
  local -a prior=()
  for k in "${FSKEYS[@]}"; do
    [[ ${FSOK[$k]:-} == ok ]] || continue
    # when a filesystem is shared, only the first item is shown/evaluated
    FSSAME[$k]=""
    for other in "${prior[@]+"${prior[@]}"}"; do
      if [[ ${FSF[$other]} == "${FSF[$k]}" && ${FSM[$other]} == "${FSM[$k]}" ]]; then
        FSSAME[$k]=$other; break
      fi
    done
    prior+=("$k")
    tot=$(( FSU[$k] + FSA[$k] ))
    if (( tot > 0 )); then pct=$(( (FSU[$k] * 100 + tot - 1) / tot )); else pct=0; fi
    FSP[$k]=$pct
    [[ -n ${FSSAME[$k]} ]] && continue
    ring_push "fs_$k" "${FSU[$k]}"
    level_of "$pct" "$FS_WARN" "$FS_CRIT"; lvl=$LV
    set_alert "${k}_fs" "$lvl" "$k fs" "${pct}%"
    # growth rate -> time until full
    FS_RATE_H[$k]=""; FS_ETA_H[$k]=""
    ring_span "fs_$k"
    if (( RS_DT >= 30 && RS_DV > 0 )); then
      rate_h=$(( RS_DV * 3600 / RS_DT ))
      if (( rate_h > 0 )); then
        FS_RATE_H[$k]=$rate_h
        eta_h=$(( FSA[$k] / rate_h ))
        FS_ETA_H[$k]=$eta_h
        lvl2=0
        (( eta_h < FS_ETA_WARN )) && lvl2=1
        (( eta_h < FS_ETA_CRIT )) && lvl2=2
        if (( eta_h < 1 )); then ETA_TXT="<1h"; else ETA_TXT="~${eta_h}h"; fi
        FS_ETA_T[$k]=$ETA_TXT
        set_alert "${k}_eta" "$lvl2" "$k fs full in" "$ETA_TXT"
        continue
      fi
    fi
    set_alert "${k}_eta" 0 "$k fs full in" "-"
  done
  # binlog on the same filesystem as data: growth rate of the binary log size
  if [[ -n ${FSSAME[binlog]:-} ]]; then
    ring_span binlogdir
    FS_RATE_H[binlog]=""
    if (( RS_DT >= SLOW_PERIOD && RS_DV > 0 )); then FS_RATE_H[binlog]=$(( RS_DV * 3600 / RS_DT )); fi
  fi
}
declare -A FS_RATE_H FS_ETA_H FS_ETA_T
ETA_TXT=""



# Processing right after a view query (TopSQL delta, Size query time)
post_view() {
  case $VIEW in
    5) ts_calc; ts_prepare ;;
    6) [[ -n $VIEW_SQL ]] && SIZE_LAST=$NOW_S ;;
  esac
  return 0
}

# Pick the top N rows for the sort key and fetch only the query texts we do not know yet
ts_prepare() {
  local US=$'\x1f' name ord="-gr" n k u q rest list="" sql
  TS_TOP=""
  [[ -n $TS_DELTA ]] || return 0
  sort_names 5; name=${SNAMES[${SORT_IDX[5]:-0}]}
  (( ${SORT_DESC[5]:-1} )) || ord="-g"
  n=$(( ROWS > 60 ? 60 : ROWS ))
  (( ${#QTEXT[@]} > 3000 )) && QTEXT=()
  TS_TOP=$(LC_ALL=C awk -F"$US" -v mode="$name" -v own="" "$AWK_TSKEY" <<< "$TS_DELTA" \
    | LC_ALL=C sort -t "$US" "$ord" -k1,1 | head -n "$n" | cut -d "$US" -f2-)
  while IFS=$US read -r u q rest; do
    [[ $q =~ ^[0-9a-f]{64}$ ]] || continue
    [[ -n ${QTEXT["$u:$q"]+x} ]] && continue
    list+="${list:+,}'$q'"
  done <<< "$TS_TOP"
  [[ -n $list ]] || return 0
  sql="SELECT '__MYTOP_S_vtq';
SELECT IFNULL(SCHEMA_NAME, '-'), DIGEST, $SQL_DTXT FROM performance_schema.events_statements_summary_by_digest
WHERE DIGEST IN ($list);
"
  if ! db_exec "$sql"; then on_db_failure; return 0; fi
  while IFS=$US read -r u q rest; do
    [[ -n $u ]] && QTEXT["$u:$q"]=$rest
  done <<< "${SEC[vtq]:-}"
  # mark keys whose text was never found so they are not queried again and again
  while IFS=$US read -r u q rest; do
    [[ $q =~ ^[0-9a-f]{64}$ ]] || continue
    [[ -n ${QTEXT["$u:$q"]+x} ]] || QTEXT["$u:$q"]="(text unavailable)"
  done <<< "$TS_TOP"
}

# Filesystem usage of InnoDB tablespace files that live outside the data directory (every 30 s).
# Alerts only for filesystems not already covered by data / binlog / tmp.
calc_tablespaces() {
  local name path loc fs tot used avail pct mnt _h k dup tot2 san
  local -A seen=()
  TBS_NAMES=()
  sec_ok tbs || return 0
  for k in "${FSKEYS[@]}"; do
    [[ ${FSOK[$k]:-} == ok ]] && seen["${FSF[$k]}|${FSM[$k]}"]=1
  done
  while IFS=$'\x1f' read -r name path; do
    [[ -n $name ]] || continue
    loc=${path%/*}
    TBS_NAMES+=("$name"); TBS_LOC[$name]=$loc; TBS_PCT[$name]=""; TBS_USED[$name]=""; TBS_TOT[$name]=""; TBS_MARK[$name]=""
    [[ -d $loc ]] || continue
    fs=""
    { read -r _h; read -r fs tot used avail pct mnt; } < <(df -P -B1 -- "$loc" 2>/dev/null)
    if ! is_uint "$tot" || ! is_uint "$used" || ! is_uint "$avail"; then continue; fi
    tot2=$(( used + avail ))
    if (( tot2 > 0 )); then pct=$(( (used * 100 + tot2 - 1) / tot2 )); else pct=0; fi
    TBS_PCT[$name]=$pct; TBS_USED[$name]=$used; TBS_TOT[$name]=$tot2
    level_of "$pct" "$FS_WARN" "$FS_CRIT"
    case $LV in 1) TBS_MARK[$name]="!" ;; 2) TBS_MARK[$name]="!!" ;; esac
    dup=0; [[ -n ${seen["$fs|$mnt"]:-} ]] && dup=1
    seen["$fs|$mnt"]=1
    if (( ! dup )); then
      san=${name//[^A-Za-z0-9_]/_}
      set_alert "ts_${san}_fs" "$LV" "ts $name fs" "${pct}%"
    fi
  done <<< "${SEC[tbs]}"
}

ts_reset() { TS_PREV=""; TS_PREV_T=""; TS_DELTA=""; TS_TOP=""; TS_READY=0; TS_SPAN=0; }

# awk: previous/current snapshot -> interval delta (only statements whose calls or time changed). Statistics resets (decreases) are skipped.
# shellcheck disable=SC2016
AWK_TSDELTA='
NR == FNR { if ($1 == "#" || $1 == "") next; k = $1 SUBSEP $2; pc[k] = $3; pt[k] = $4; pr[k] = $5; pb[k] = $6; next }
$1 == "" { next }
{
  k = $1 SUBSEP $2
  if (k in pc) { dc = $3 - pc[k]; dt = $4 - pt[k]; dr = $5 - pr[k]; db = $6 - pb[k] }
  else { dc = $3; dt = $4; dr = $5; db = $6 }
  if (dc < 0 || dt < 0) next
  if (dc == 0 && dt == 0) next
  printf "%s\037%s\037%.0f\037%.3f\037%.0f\037%.0f\n", $1, $2, dc, dt, dr, db
}'
# shellcheck disable=SC2016
AWK_TSKEY='{ if (index(own, " " $1 ":" $2 " ")) next; if (mode == "calls") v = $3; else if (mode == "avg_time") v = ($3 > 0 ? $4 / $3 : 0); else v = $4; printf "%.6f\037%s\n", v, $0 }'

ts_calc() {
  local cur=${SEC[vts]:-} t=${SEC[vtst]:-}
  TS_DELTA=""
  if [[ -n ${SECERR[vts]:-} || -n ${SECERR[vtst]:-} ]]; then return 0; fi
  is_num "$t" || return 0
  if [[ -n $TS_PREV_T ]]; then
    TS_DELTA=$(LC_ALL=C awk -F'\037' "$AWK_TSDELTA" <(printf '#\n%s\n' "$TS_PREV") <(printf '%s\n' "$cur"))
    TS_READY=1
    TS_SPAN=$(( ${t%%.*} - ${TS_PREV_T%%.*} ))
  fi
  TS_PREV=$cur; TS_PREV_T=$t
}

# -----------------------------------------------------------------------------
# Screen: frame assembly (truncate to width first, then apply colors)
# -----------------------------------------------------------------------------
init_term() {
  [[ -t 0 && -t 1 ]] || die "a terminal is required (use -b when piping or redirecting)"
  command -v tput >/dev/null 2>&1 || die "tput not found"
  T_SMCUP=$(tput smcup 2>/dev/null); T_RMCUP=$(tput rmcup 2>/dev/null)
  T_CIVIS=$(tput civis 2>/dev/null); T_CNORM=$(tput cnorm 2>/dev/null)
  T_EL=$(tput el 2>/dev/null);       T_ED=$(tput ed 2>/dev/null)
  T_HOME=$(tput cup 0 0 2>/dev/null)
  C_RST=$'\e[0m'; C_BOLD=$'\e[1m'; C_RED=$'\e[31m'; C_YEL=$'\e[33m'; C_GRN=$'\e[32m'; C_REV=$'\e[7m'
  STTY_SAVE=$(stty -g 2>/dev/null) || STTY_SAVE=""
  stty -echo 2>/dev/null
  printf '%s%s' "$T_SMCUP" "$T_CIVIS"
  TERM_ACTIVE=1
  term_size
}

term_size() {
  local r c
  if (( BATCH )); then ROWS=1000; COLS=${COLUMNS:-200}; RW=$(( COLS - 1 )); return 0; fi
  if read -r r c < <(stty size 2>/dev/null) && is_uint "$r" && is_uint "$c" && (( r > 0 && c > 0 )); then
    ROWS=$r; COLS=$c
  else
    ROWS=$(tput lines 2>/dev/null) || ROWS=24
    COLS=$(tput cols 2>/dev/null) || COLS=80
  fi
  RW=$(( COLS - 1 ))      # keep the last column empty (avoids auto-wrap)
}

# Add one line: fl <text> [color prefix]
fl() {
  local t=${1:0:RW}
  if (( BATCH )); then FRAME+="$t"$'\n'; return 0; fi
  if [[ -n ${2:-} ]]; then FRAME+="$2$t$C_RST$T_EL"$'\n'; else FRAME+="$t$T_EL"$'\n'; fi
}

# Summary line: only the ! / !! marks are colored (color is applied after truncation)
fl_marks() {
  local t=${1:0:RW}
  if (( BATCH )); then FRAME+="$t"$'\n'; return 0; fi
  t=${t//!!/$'\x02'}
  t=${t//!/${C_YEL}!${C_RST}}
  t=${t//$'\x02'/${C_RED}!!${C_RST}}
  FRAME+="$t$T_EL"$'\n'
}


render_header() {
  local up="" d h m s now flags="" host=${HOSTNAME:-localhost} where
  host=${host%%.*}
  if is_uint "$UPTIME"; then
    d=$(( UPTIME / 86400 )); h=$(( UPTIME % 86400 / 3600 )); m=$(( UPTIME % 3600 / 60 )); s=$(( UPTIME % 60 ))
    if (( d > 0 )); then printf -v up 'up %dd %02d:%02d' "$d" "$h" "$m"; else printf -v up 'up %02d:%02d:%02d' "$h" "$m" "$s"; fi
  fi
  printf -v now '%(%H:%M:%S)T' -1
  local role="source"; (( IN_REPLICA )) && role="replica"
  (( CONNECTED )) || flags+="  DISCONNECTED"
  (( PAUSED )) && flags+="  PAUSED"
  (( LOG_ERR )) && flags+="  LOG ERR"
  where="${host}:${DB_PORT}"
  [[ -n $DB_NAME ]] && where+="/${DB_NAME}"
  # status flags go before READ-ONLY so they stay visible on narrow terminals
  fl "mytop  ${where}  MySQL ${SRV_VER:-?} (${role})  ${up}   ${now}   [${INTERVAL}s]${flags}  READ-ONLY" "$C_BOLD"
}

fmt_rate_cnt() { fmt_cnt "${RATE[$1]:---}"; [[ $R == "--" ]] || R="$R/s"; }
fmt_rate_bytes() { fmt_bytes "${RATE[$1]:---}"; [[ $R == "--" ]] || R="$R/s"; }

line_host() {
  local s="Host : " a b
  if [[ -n $H_CPU ]]; then
    s+="cpu ${H_CPU}%${MK[cpu]:-} (usr $H_USR sys $H_SYS iow ${H_IOW}%${MK[iowait]:-})"
  else
    s+="cpu --"
  fi
  if [[ -n $H_LOAD ]]; then s+="  load $H_LOAD (${CORES}c)${MK[load]:-}"; fi
  if [[ -n $H_MEM ]]; then
    fmt_bytes "$H_MAV"; a=$R; fmt_bytes "$H_MTOT"; b=$R
    s+="  mem ${H_MEM}%${MK[mem]:-} (avail $a/$b)"
  fi
  if [[ -n $H_SWAP ]]; then
    if [[ $H_SWAP == "-" ]]; then s+="  swap -"; else s+="  swap ${H_SWAP}${MK[swap]:-}"; fi
  fi
  LINE=$s
}

line_net() {
  local s="Net  : " a
  if [[ -z $NET_IFS ]]; then LINE="${s}n/a"; return 0; fi
  if [[ -n $H_NET_IN ]]; then
    fmt_bytes "$H_NET_IN"; a=$R; s+="in $a/s"
    fmt_bytes "$H_NET_OUT"; s+="  out $R/s"
  else
    s+="in --  out --"
  fi
  LINE="$s  ($NET_IFS)"
}


# One disk item: disk_item <key> <display name>
disk_item() {
  local k=$1 name=$2 a b s
  case ${FSOK[$k]:-} in
    "")  LINE_ITEM="$name n/a"; return 0 ;;
    err) LINE_ITEM="$name ERR"; return 0 ;;
  esac
  if [[ -n ${FSSAME[$k]:-} ]]; then
    s="$name (=${FSSAME[$k]})"
    if [[ $k == binlog && -n $BINLOG_B ]]; then
      fmt_bytes "$BINLOG_B"; s+=" dir $R"
      if [[ -n ${FS_RATE_H[binlog]:-} ]]; then fmt_bytes "${FS_RATE_H[binlog]}"; s+=" +$R/h"; fi
    fi
    LINE_ITEM=$s; return 0
  fi
  s="$name ${FSM[$k]} ${FSP[$k]}%${MK[${k}_fs]:-}"
  fmt_bytes "${FSU[$k]}"; a=$R; fmt_bytes "$(( FSU[$k] + FSA[$k] ))"; b=$R
  [[ ${a: -1} == "${b: -1}" ]] && a=${a%?}
  s+=" $a/$b"
  if [[ -n ${FS_RATE_H[$k]:-} ]]; then
    local soon=0
    [[ -n ${FS_ETA_H[$k]:-} ]] && (( FS_ETA_H[$k] < FS_ETA_WARN )) && soon=1
    # growth rate is always shown for binlog, for the others only when full within 24h (saves width)
    if [[ $k == binlog ]] || (( soon )); then fmt_bytes "${FS_RATE_H[$k]}"; s+=" +$R/h"; fi
    (( soon )) && s+=" full ${FS_ETA_T[$k]}${MK[${k}_eta]:-}"
  fi
  LINE_ITEM=$s
}

line_disk() {
  local s="Disk : "
  disk_item data data; s+="$LINE_ITEM"
  if (( HAS_BINLOG )); then
    disk_item binlog binlog; s+="   $LINE_ITEM"
    [[ -n $BINLOG_N ]] && s+=" files $BINLOG_N"
  else
    s+="   binlog off"
  fi
  disk_item tmp tmp; s+="   $LINE_ITEM"
  LINE=$s
}

line_sess() {
  local s="Sess : " pct="" RUN_N="--"
  is_uint "$THR_RUN" && RUN_N=$(( THR_RUN > 0 ? THR_RUN - 1 : 0 ))      # minus mytop's own query
  if is_uint "$THR_CONN" && is_uint "$MAX_CONN" && (( MAX_CONN > 0 )); then
    local c=$(( THR_CONN > 0 ? THR_CONN - 1 : 0 ))
    pct=$(( 100 * c / MAX_CONN ))
    s+="conn $c/$MAX_CONN ${pct}%${MK[conn]:-}"
  else
    s+="conn --"
  fi
  if is_uint "$S_TOT"; then
    s+="  run ${RUN_N}  act $S_ACT  sleep $S_SLEEP  idle-tx ${S_ITX}${MK[idle_tx]:-}  wait ${S_WAIT}${MK[blocked]:-}"
    fmt_hms "$S_OLD"; s+="  oldest xact ${R}${MK[xact_age]:-}"
  else
    s+="  --"
  fi
  LINE=$s
}

line_xact() {
  local s="Xact : "
  fmt_rate_cnt questions; s+="qps $R"
  fmt_rate_cnt slow; s+="  slow $R"
  fmt_rate_cnt commit; s+="  commit $R"
  fmt_rate_cnt rollback; s+="  rollback $R"
  fmt_cnt "${DELTA[deadlocks]:---}"; s+="  deadlock $R"
  fmt_rate_cnt tmp_disk; s+="  tmp-disk $R"
  if is_uint "$HLL"; then fmt_cnt "$HLL"; s+="  hll ${R}${MK[hll]:-}"; fi
  LINE=$s
}

line_rows() {
  local s="Rows : "
  fmt_rate_cnt rows_read; s+="read $R"
  fmt_rate_cnt rows_ins; s+="  ins $R"
  fmt_rate_cnt rows_upd; s+="  upd $R"
  fmt_rate_cnt rows_del; s+="  del $R"
  LINE=$s
}

line_io() {
  local s="I/O  : " hit=${RATE[hit_pct]:---} dirty="--"
  [[ $hit == "--" ]] || hit="${hit}%"
  s+="hit $hit"
  fmt_rate_bytes data_read; s+="  read $R"
  fmt_rate_bytes data_written; s+="  write $R"
  fmt_rate_bytes redo_written; s+="  redo $R"
  fmt_rate_cnt fsyncs; s+="  fsync $R"
  if is_uint "$BP_DIRTY" && is_uint "$BP_TOTAL" && (( BP_TOTAL > 0 )); then dirty="$(( 100 * BP_DIRTY / BP_TOTAL ))%"; fi
  s+="  dirty $dirty"
  LINE=$s
}

line_repl() {
  LINE="Repl : $REPL_TXT"
}

render_summary() {
  if (( COMPACT )); then
    line_host; fl_marks "$LINE"
    line_disk; fl_marks "$LINE"
    line_sess; local a=$LINE
    fmt_rate_cnt commit
    local hit=${RATE[hit_pct]:---}; [[ $hit == "--" ]] || hit="${hit}%"
    fl_marks "$a  commit $R  hit $hit"
    return 0
  fi
  line_host; fl_marks "$LINE"
  line_net; fl_marks "$LINE"
  line_disk; fl_marks "$LINE"
  line_sess; fl_marks "$LINE"
  line_xact; fl_marks "$LINE"
  line_rows; fl_marks "$LINE"
  line_io; fl_marks "$LINE"
  line_repl; fl_marks "$LINE"
}

render_tabbar() {
  local names=("Sessions" "Locks" "Tables" "Repl/Binlog" "TopSQL" "Size/Disk") i s="--" tail pad
  for i in "${!names[@]}"; do
    if (( i + 1 == VIEW )); then s+="[$(( i + 1 )):${names[i]}] "; else s+="$(( i + 1 )):${names[i]} "; fi
  done
  sort_label
  tail="---- $R ----"
  pad=$(( RW - ${#s} - ${#tail} ))
  (( pad < 1 )) && pad=1
  printf -v pad '%*s' "$pad" ''
  fl "$s${pad// /-}$tail" "$C_REV"
}

# Alert line: only items over a threshold are colored; OK (green) when there are none
render_alert() {
  local k out="ALERT: " plain="ALERT: " seg lvl used=7 room first=1 n=0
  if (( ${#AKEYS[@]} )); then
    for k in "${AKEYS[@]}"; do
      lvl=${ALV[$k]}
      (( lvl > 0 )) || continue
      n=$(( n + 1 ))
      seg="${ALBL[$k]} ${ALVAL[$k]}"
      (( first )) || { seg=" | $seg"; }
      room=$(( RW - used ))
      (( room > 0 )) || break
      seg=${seg:0:room}
      used=$(( used + ${#seg} ))
      plain+=$seg
      if (( ! BATCH )); then
        if (( lvl >= 2 )); then out+="${C_RED}${seg}${C_RST}"; else out+="${C_YEL}${seg}${C_RST}"; fi
      fi
      first=0
    done
  fi
  if (( n == 0 )); then
    if (( BATCH )); then FRAME+="ALERT: OK"$'\n'; else FRAME+="ALERT: ${C_GRN}OK${C_RST}${T_EL}"$'\n'; fi
  elif (( BATCH )); then
    FRAME+="$plain"$'\n'
  else
    FRAME+="$out$T_EL"$'\n'
  fi
}

# Sort/filter label text
sort_label() {
  local name d
  sort_names "$VIEW"
  if (( ${#SNAMES[@]} )); then
    name=${SNAMES[${SORT_IDX[$VIEW]:-0}]}
    if (( ${SORT_DESC[$VIEW]:-1} )); then d=desc; else d=asc; fi
    R="sort: $name $d"
  elif [[ $VIEW == 2 ]]; then R="sort: tree"
  else R="sort: -"
  fi
  if [[ -n $FILTER && ( $VIEW == 1 || $VIEW == 3 ) ]]; then R+=" filter: $FILTER"; fi
}

# Build one table row: globals CW (widths) CA (l/r) CV (values) -> R (the caller appends the last column)
fmt_cells() {
  local i cell
  R=""
  for i in "${!CV[@]}"; do
    if [[ ${CA[i]} == r ]]; then
      printf -v cell '%*.*s ' "${CW[i]}" "${CW[i]}" "${CV[i]}"
    else
      printf -v cell '%-*.*s ' "${CW[i]}" "${CW[i]}" "${CV[i]}"
    fi
    R+=$cell
  done
}

# Print while counting the remaining lines (LEFT): fln <text> [color] / flm <text> (colors the marks)
fln() { (( LEFT > 0 )) || return 1; fl "$1" "${2:-}"; LEFT=$(( LEFT - 1 )); }
flm() { (( LEFT > 0 )) || return 1; fl_marks "$1"; LEFT=$(( LEFT - 1 )); }

# Error / empty-result notice for lists. Returns 1 when there is data
view_empty() {   # <section> <empty-result text>
  if [[ -n ${SECERR[$1]:-} ]]; then fln "  ${SECERR[$1]}"; return 0; fi
  if [[ -z ${SEC[$1]:-} ]]; then
    if (( CONNECTED )); then fln "  $2"; fi
    return 0
  fi
  return 1
}

# decimal ms -> 12.34 / 1,234 ; centi (integer, x100) -> 12.34
fmt_centi() {
  local cv=${1:-0}
  if (( cv >= 1000000 )); then fmt_cnt "$(( cv / 100 ))"; else printf -v R '%d.%02d' $(( cv / 100 )) $(( cv % 100 )); fi
}
fmt_ms() {
  local s=${1:-} i f
  if ! is_num "$s"; then R="--"; return 0; fi
  i=${s%%.*}; f=""; [[ $s == *.* ]] && f=${s#*.}
  f="${f}00"; f=${f:0:2}
  fmt_centi $(( 10#${i:-0} * 100 + 10#$f ))
}


# Locks: tree ordered blocker -> waiter, then metadata lock waits
render_locks() {
  LEFT=$1
  local depth pid st xs lock rel qry ind pidtxt xf qw fixed=0 i
  CW=(16 10 8 22 24); CA=(l l r l l)
  for i in "${CW[@]}"; do fixed=$(( fixed + i + 1 )); done
  qw=$(( RW - fixed )); (( qw < 10 )) && qw=10
  CV=(ID STATE XACT "WAITING FOR" RELATION); fmt_cells; fln "${R}QUERY" "$C_BOLD"
  if ! view_empty vlock "(no row-lock waits)"; then
    while IFS=$'\x1f' read -r depth pid st xs lock rel qry; do
      [[ -n $pid ]] || continue
      is_uint "$depth" || continue
      ind=""
      if (( depth > 0 )); then printf -v ind '%*s' $(( (depth - 1) * 2 )) ''; ind+="+- "; fi
      pidtxt="$ind$pid"
      fmt_dur "$xs"; xf=$R
      CV=("$pidtxt" "$st" "$xf" "$lock" "$rel"); fmt_cells
      fln "${R}${qry:0:qw}" || return 0
    done <<< "${SEC[vlock]}"
  fi
  fln "Metadata lock waits (sys.schema_table_lock_waits)" "$C_BOLD" || return 0
  if [[ -n ${SECERR[vmdl]:-} ]]; then
    fln "  n/a: ${SECERR[vmdl]:0:$(( RW - 10 ))}"
  elif [[ -z ${SEC[vmdl]:-} ]]; then
    fln "  (none)"
  else
    local wp bp obj lk q
    CW=(8 8 28 28); CA=(r r l l)
    CV=(WAITER BLOCKER OBJECT LOCKS); fmt_cells; fln "${R}WAITING QUERY" "$C_BOLD" || return 0
    while IFS=$'\x1f' read -r wp bp obj lk q; do
      [[ -n $wp ]] || continue
      CV=("$wp" "$bp" "$obj" "$lk"); fmt_cells
      fln "${R}${q:0:$(( RW - 80 > 10 ? RW - 80 : 10 ))}" || return 0
    done <<< "${SEC[vmdl]}"
  fi
}

# Tables: size, fragmentation (free space inside the tablespace file) and cumulative row operations
render_tables() {
  LEFT=$1
  local name rws data idx free pct rd wr mk exp
  exp=${VAR[information_schema_stats_expiry]:-?}
  CW=(34 11 9 9 9 8 11 11); CA=(l r r r r r r r)
  CV=(TABLE ROWS~ DATA INDEX FREE "FREE%" READS WRITES); fmt_cells; fln "$R" "$C_BOLD"
  view_empty vtab "(no tables visible: information_schema only lists tables the account has a privilege on, e.g. SELECT)" && return 0
  while IFS=$'\x1f' read -r name rws data idx free pct rd wr; do
    [[ -n $name ]] || continue
    mk=""
    if is_uint "$data" && is_uint "$idx" && is_uint "$free" && is_num "$pct" && (( data + idx + free >= 104857600 )); then
      level_of "${pct%%.*}" "$FRAG_WARN" "$FRAG_CRIT"
      case $LV in 1) mk="!" ;; 2) mk="!!" ;; esac
    fi
    fmt_cnt "$rws"; local c1=$R
    fmt_bytes "$data"; local c2=$R
    fmt_bytes "$idx"; local c3=$R
    fmt_bytes "$free"; local c4=$R
    fmt_cnt "$rd"; local c5=$R
    fmt_cnt "$wr"; local c6=$R
    CV=("$name" "$c1" "$c2" "$c3" "$c4" "${pct}%${mk}" "$c5" "$c6"); fmt_cells
    flm "$R" || break
  done <<< "${SEC[vtab]}"
  fln "  (ROWS and sizes come from information_schema, cached for information_schema_stats_expiry=${exp}s; READS/WRITES count row operations since the server started)" || true
}

# Repl/Binlog: replica channels, connected replicas, binary logs
render_repl() {
  LEFT=$1
  local -a f
  local ch st host port io sql lag spos epos err mk lagt
  fln "Replica channels (this server replicates from a source)" "$C_BOLD"
  CW=(12 10 22 5 5 8 24 12); CA=(l l l l l r l r)
  CV=(CHANNEL STATE SOURCE IO SQL LAG "SOURCE LOG" "EXEC POS"); fmt_cells; fln "${R}LAST ERROR" "$C_BOLD"
  if [[ -n ${SECERR[replst]:-} ]]; then
    fln "  n/a: ${SECERR[replst]:0:$(( RW - 10 ))}"
  elif [[ -z ${SEC[replst]:-} ]]; then
    fln "  (not a replica)"
  else
    while IFS=$'\x1f' read -r -a f; do
      (( ${#f[@]} >= 12 )) || continue
      st=${f[0]:-}; host=${f[1]}; port=${f[3]:-}; io=${f[10]}; sql=${f[11]}; lag=${f[32]:-}
      spos="${f[5]:-}:${f[6]:-}"; epos=${f[21]:-}; ch=${f[55]:-}
      err=${f[37]:-}; [[ -n $err ]] || err=${f[35]:-}
      mk=""
      if [[ $io != Yes || $sql != Yes ]]; then mk="!!"
      elif is_uint "$lag"; then level_of "$lag" "$REPL_LAG_WARN" "$REPL_LAG_CRIT"; case $LV in 1) mk="!" ;; 2) mk="!!" ;; esac
      fi
      if is_uint "$lag"; then fmt_lag "$lag"; lagt="$R"; else lagt="n/a"; fi
      CV=("${ch:--}" "${st:0:10}" "${host}:${port}" "$io" "$sql" "${lagt}${mk}" "$spos" "$epos"); fmt_cells
      flm "${R}${err}" || break
    done <<< "${SEC[replst]}"
  fi
  fln "Connected replicas (this server is a source)" "$C_BOLD"
  CW=(8 12 22 8); CA=(r l l r)
  CV=(ID USER HOST "TIME(s)"); fmt_cells; fln "${R}STATE" "$C_BOLD"
  if ! view_empty vdump "(none)"; then
    local id usr hst tm stt
    while IFS=$'\x1f' read -r id usr hst tm stt; do
      [[ -n $id ]] || continue
      CV=("$id" "$usr" "$hst" "$tm"); fmt_cells
      fln "${R}${stt}" || break
    done <<< "${SEC[vdump]}"
  fi
  fln "Binary log" "$C_BOLD"
  if (( ! HAS_BINLOG )); then
    fln "  binary logging is off (log_bin = OFF)"
  else
    if [[ -n ${SECERR[vmst]:-} ]]; then
      fln "  n/a: ${SECERR[vmst]:0:$(( RW - 10 ))}"
    elif [[ -n ${SEC[vmst]:-} ]]; then
      local file pos _d1 _d2 gtid
      IFS=$'\x1f' read -r file pos _d1 _d2 gtid <<< "${SEC[vmst]}"
      gtid=${gtid//\\n/ }
      fln "  current ${file}:${pos}   executed GTIDs: ${gtid:-(none)}"
    fi
    if sec_ok vgtid; then
      local gm bf sb fx ex
      IFS=$'\x1f' read -r gm bf sb fx ex <<< "${SEC[vgtid]}"
      fln "  gtid_mode=$gm  binlog_format=$bf  sync_binlog=$sb  innodb_flush_log_at_trx_commit=$fx  expire=${ex}s"
    fi
    if sec_ok vbl; then
      local bn bs n=0 tot=0 shown=0 lines=""
      while IFS=$'\x1f' read -r bn bs _d1; do
        [[ -n $bn ]] || continue
        is_uint "$bs" || continue
        n=$(( n + 1 )); tot=$(( tot + bs ))
        lines="$bn $bs"$'\n'"$lines"
      done <<< "${SEC[vbl]}"
      fmt_bytes "$tot"
      fln "  $n files, $R in total (newest first)"
      while IFS=' ' read -r bn bs; do
        [[ -n $bn ]] || continue
        (( shown >= 8 )) && break
        fmt_bytes "$bs"
        fln "    $bn  $R" || break
        shown=$(( shown + 1 ))
      done <<< "$lines"
    fi
  fi
}


# TopSQL: interval delta of the statement digests (performance_schema.events_statements_summary_by_digest)
render_topsql() {
  LEFT=$1
  local u q dc dt dr db f dtc avgc k txt qw e
  CW=(8 11 9 10 9); CA=(r r r r r)
  qw=$(( RW - 47 - ${#CW[@]} )); (( qw < 10 )) && qw=10
  CV=(CALLS "TIME(ms)" "AVG(ms)" "ROWS_EXAM" "ROWS_SENT"); fmt_cells
  if (( TS_READY )); then fln "${R}QUERY (delta over last ${TS_SPAN}s)" "$C_BOLD"; else fln "${R}QUERY" "$C_BOLD"; fi
  e=${SECERR[vts]:-${SECERR[vtst]:-}}
  if [[ -n $e ]]; then
    fln "  The statement digest table is not available."
    fln "  It needs performance_schema = ON and SELECT on performance_schema.*"
    fln "  Server said: ${e:0:$(( RW - 16 ))}"
    return 0
  fi
  (( CONNECTED )) || return 0
  if (( ! TS_READY )); then
    fln "  collecting baseline... the first delta appears after the next refresh"
    return 0
  fi
  if [[ -z $TS_TOP ]]; then
    fln "  (no statements ran in the last ${TS_SPAN}s)"
    return 0
  fi
  while IFS=$'\x1f' read -r u q dc dt dr db; do
    [[ -n $u ]] || continue
    f=${dt#*.}
    dtc=$(( 10#${dt%%.*} * 100 + 10#${f:0:2} ))
    if (( dc > 0 )); then avgc=$(( dtc / dc )); else avgc=0; fi
    fmt_cnt "$dc"; local c1=$R
    fmt_centi "$dtc"; local c2=$R
    fmt_centi "$avgc"; local c3=$R
    fmt_cnt "$dr"; local c4=$R
    fmt_cnt "$db"; local c5=$R
    k="$u:$q"; txt=${QTEXT[$k]:-"(loading...)"}
    CV=("$c1" "$c2" "$c3" "$c4" "$c5"); fmt_cells
    [[ $u == - ]] && u=""
    fln "${R}${u:+[$u] }${txt:0:qw}" || break
  done <<< "$TS_TOP"
}


# Size/Disk: sizes of the schemas / tables, filesystems of data / binlog / tmp and external tablespaces
render_size() {
  LEFT=$1
  local name a b c d e k tot free n pct ut mk
  if [[ -n ${SECERR[vsz1]:-} ]]; then fln "  ${SECERR[vsz1]}"; return 0; fi
  if [[ -z ${SEC[vsz1]:-} ]]; then
    (( CONNECTED )) && fln "  collecting..."
    return 0
  fi
  now_ms
  IFS=$'\x1f' read -r tot free n <<< "${SEC[vsz1]}"
  fmt_bytes "$tot"; a=$R; fmt_bytes "$free"; b=$R
  fln "${DB_NAME:-All user schemas}: $a in $n tables, free space inside tablespaces $b   (refreshed $(( NOW_S - SIZE_LAST ))s ago, every ${SLOW_PERIOD}s)" "$C_BOLD"

  CW=(14 30 9 8 20); CA=(l l r r r)
  CV=(NAME LOCATION SIZE "USE%" "FS USED/TOTAL"); fmt_cells; fln "$R" "$C_BOLD"
  for k in "${FSKEYS[@]}"; do
    [[ -n ${FSPATH[$k]:-} ]] || continue
    case ${FSOK[$k]:-} in
      ok)
        if [[ -n ${FSSAME[$k]:-} ]]; then pct="(=${FSSAME[$k]})"; ut="-"
        else
          pct="${FSP[$k]}%${MK[${k}_fs]:-}"
          fmt_bytes "${FSU[$k]}"; c=$R; fmt_bytes "$(( FSU[$k] + FSA[$k] ))"; d=$R
          ut="$c/$d"
        fi ;;
      *) pct="ERR"; ut="-" ;;
    esac
    CV=("$k" "${FSPATH[$k]}" "" "$pct" "$ut"); fmt_cells
    flm "$R" || break
  done
  for name in "${TBS_NAMES[@]+"${TBS_NAMES[@]}"}"; do
    if [[ -n ${TBS_PCT[$name]:-} ]]; then
      pct="${TBS_PCT[$name]}%${TBS_MARK[$name]:-}"
      fmt_bytes "${TBS_USED[$name]}"; c=$R; fmt_bytes "${TBS_TOT[$name]}"; d=$R
      ut="$c/$d"
    else
      pct="ERR"; ut="-"
    fi
    CV=("ts:$name" "${TBS_LOC[$name]:--}" "" "$pct" "$ut"); fmt_cells
    flm "$R" || break
  done

  CW=(24 8 11 11 11); CA=(l r r r r)
  CV=(SCHEMA TABLES DATA INDEXES FREE); fmt_cells; fln "$R" "$C_BOLD"
  while IFS=$'\x1f' read -r name a b c d; do
    [[ -n $name ]] || continue
    fmt_bytes "$b"; local s1=$R
    fmt_bytes "$c"; local s2=$R
    fmt_bytes "$d"; local s3=$R
    CV=("$name" "$a" "$s1" "$s2" "$s3"); fmt_cells
    fln "$R" || break
  done <<< "${SEC[vsz2]:-}"

  CW=(40 11 11 11 11); CA=(l r r r r)
  CV=("TOP TABLES" TOTAL DATA INDEXES FREE); fmt_cells; fln "$R" "$C_BOLD"
  while IFS=$'\x1f' read -r name a b c d; do
    [[ -n $name ]] || continue
    fmt_bytes "$a"; local t1=$R
    fmt_bytes "$b"; local t2=$R
    fmt_bytes "$c"; local t3=$R
    fmt_bytes "$d"; local t4=$R
    CV=("$name" "$t1" "$t2" "$t3" "$t4"); fmt_cells
    fln "$R" || break
  done <<< "${SEC[vsz3]:-}"
}

# Sort / filter / full query
cycle_sort() {
  local name
  sort_names "$VIEW"
  if (( ${#SNAMES[@]} == 0 )); then set_status "this view has no sortable columns"; NEED_DRAW=1; return 0; fi
  SORT_IDX[$VIEW]=$(( (${SORT_IDX[$VIEW]:-0} + 1) % ${#SNAMES[@]} ))
  name=${SNAMES[${SORT_IDX[$VIEW]}]}
  case $name in
    id|state|user|host|name) SORT_DESC[$VIEW]=0 ;;
    *) SORT_DESC[$VIEW]=1 ;;
  esac
  resort_or_refresh
}

# TopSQL only re-sorts the delta it already has; the other views are queried again
resort_or_refresh() {
  if [[ $VIEW == 5 ]]; then ts_prepare; NEED_DRAW=1; else NEED_VIEW=1; fi
}

reverse_sort() {
  sort_names "$VIEW"
  if (( ${#SNAMES[@]} == 0 )); then set_status "this view has no sortable columns"; NEED_DRAW=1; return 0; fi
  SORT_DESC[$VIEW]=$(( 1 - ${SORT_DESC[$VIEW]:-1} ))
  resort_or_refresh
}

prompt_filter() {
  case $VIEW in
    1|3) ;;
    *) set_status "filter applies to the Sessions and Tables views"; NEED_DRAW=1; return 0 ;;
  esac
  prompt_line "filter (empty = clear): "
  FILTER=$REPLY_LINE
  NEED_VIEW=1
}

# v: enter a session ID -> show its full statement in less (performance_schema keeps at most
# performance_schema_max_sql_text_length bytes, 1024 by default); the screen is restored when it is closed
show_query() {
  local id sql text meta=""
  prompt_line "ID: "
  id=$REPLY_LINE
  NEED_DRAW=1
  if ! is_uint "$id"; then set_status "invalid ID"; return 0; fi
  if (( ! CONNECTED )); then set_status "not connected"; return 0; fi
  id=$(( 10#$id ))
  sql="SELECT '__MYTOP_S_vqm';
SELECT t.PROCESSLIST_ID, IFNULL(t.PROCESSLIST_USER, ''), IFNULL(t.PROCESSLIST_DB, ''), IFNULL(t.PROCESSLIST_HOST, ''),
       IFNULL(t.PROCESSLIST_COMMAND, ''), IFNULL(t.PROCESSLIST_STATE, ''), IFNULL(t.PROCESSLIST_TIME, ''),
       IFNULL(CAST(x.trx_started AS CHAR), '-')
FROM performance_schema.threads t
LEFT JOIN information_schema.INNODB_TRX x ON x.trx_mysql_thread_id = t.PROCESSLIST_ID
WHERE t.PROCESSLIST_ID = $id;
SELECT '__MYTOP_S_vq';
SELECT REPLACE(REPLACE(REPLACE(IFNULL(COALESCE(t.PROCESSLIST_INFO, e.SQL_TEXT), ''), CHAR(13), ''), CHAR(10), CHAR(1)), CHAR(9), '    ')
FROM performance_schema.threads t
LEFT JOIN performance_schema.events_statements_current e ON e.THREAD_ID = t.THREAD_ID
WHERE t.PROCESSLIST_ID = $id;
"
  if ! db_exec "$sql"; then on_db_failure; return 0; fi
  if [[ -z ${SEC[vqm]:-} ]]; then set_status "no such session: $id"; return 0; fi
  local mid musr mdb mhost mcmd mst mtm mtrx
  IFS=$'\x1f' read -r mid musr mdb mhost mcmd mst mtm mtrx <<< "${SEC[vqm]}"
  meta="ID $mid  user $musr  db ${mdb:--}  host $mhost
command $mcmd  state ${mst:--}  time ${mtm}s
trx_started $mtrx
------------------------------------------------------------------------"
  text=${SEC[vq]:-}
  text=${text//\\\\/\\}
  text=${text//$'\x01'/$'\n'}
  if command -v less >/dev/null 2>&1; then
    printf '%s\e[2J' "$T_HOME"          # less -X does not clear the screen, so clear it first
    printf '%s\n%s\n' "$meta" "$text" | less -X
    printf '%s' "$T_CIVIS"
  else
    set_status "less not found"
  fi
}


render_sessions() {
  LEFT=$1
  local i fixed=0 qw
  local -a names
  if (( COLS >= 140 )); then
    names=(ID USER DB HOST STATE WAIT XACT QRY BLKBY); CW=(8 12 12 18 8 24 9 9 8)
  elif (( COLS >= 120 )); then
    names=(ID USER DB HOST STATE WAIT XACT QRY BLKBY); CW=(7 9 9 14 8 20 8 8 7)
  else
    names=(ID USER DB HOST STATE WAIT XACT QRY BLKBY); CW=(6 8 7 10 7 14 7 7 6)
  fi
  CA=()
  for i in "${!names[@]}"; do
    case ${names[i]} in ID|XACT|QRY) CA+=(r) ;; *) CA+=(l) ;; esac
    fixed=$(( fixed + CW[i] ))
  done
  qw=$(( RW - fixed - ${#CW[@]} )); (( qw < 10 )) && qw=10

  CV=("${names[@]}"); fmt_cells; fln "${R}QUERY" "$C_BOLD"
  view_empty vsess "(no sessions)" && return 0

  local id usr db host st wt xs qs blk qry xf qf
  while IFS=$'\x1f' read -r id usr db host st wt xs qs blk qry; do
    [[ -n $id ]] || continue
    fmt_dur "$xs"; xf=$R
    fmt_dur "$qs"; qf=$R
    CV=("$id" "$usr" "${db:--}" "$host" "$st" "$wt" "$xf" "$qf" "${blk:--}")
    fmt_cells
    fln "${R}${qry:0:qw}" || break
  done <<< "${SEC[vsess]}"
}

render_list() {
  local n=$1
  case $VIEW in
    1) render_sessions "$n" ;;
    2) render_locks "$n" ;;
    3) render_tables "$n" ;;
    4) render_repl "$n" ;;
    5) render_topsql "$n" ;;
    6) render_size "$n" ;;
    *) fl "  (unknown view $VIEW)" ;;
  esac
}

render_keys() {
  local s idle="off"
  (( SHOW_IDLE )) && idle="on"
  s="q:quit 1-6:view s/S:sort f:filter v:query i:idle($idle) +/-:intv p:pause t:compact h:help"
  if [[ -n $STATUS_MSG ]]; then s=$STATUS_MSG
  elif (( ! CONNECTED )) && [[ -n $DB_ERR ]]; then s="MySQL: ${DB_ERR}"
  fi
  if (( BATCH )); then FRAME+="$s"$'\n'; else FRAME+="${C_REV}${s:0:RW}${C_RST}${T_EL}"; fi
}

build_frame() {
  local fixed list_rows
  FRAME=""
  if (( BATCH )); then
    render_header; render_summary; render_alert; render_tabbar
    render_list 21
    return 0
  fi
  fixed=12; (( COMPACT )) && fixed=7
  if (( ROWS < fixed + 2 || COLS < 60 )); then
    fl "mytop: terminal too small (need >= 60x$(( fixed + 2 )), have ${COLS}x${ROWS})"
    FRAME=${FRAME%$'\n'}
    return 0
  fi
  list_rows=$(( ROWS - fixed ))
  render_header
  render_summary
  render_alert
  render_tabbar
  render_list "$list_rows"
  # pad the rest of the list area with blank lines so the key line is always at the bottom
  local nl=${FRAME//[!$'\n']/} pad
  pad=$(( ROWS - 1 - ${#nl} ))
  while (( pad > 0 )); do fl ""; pad=$(( pad - 1 )); done
  render_keys
}

draw() {
  build_frame
  if (( BATCH )); then
    printf '%s\n' "$FRAME"
  else
    printf '%s%s%s' "$T_HOME" "$FRAME" "$T_ED"
  fi
}

show_help() {
  local lines=(
    "mytop ${MYTOP_VERSION} - help"
    ""
    "  q        quit"
    "  1-6      switch view: 1 Sessions, 2 Locks, 3 Tables, 4 Repl/Binlog, 5 TopSQL, 6 Size/Disk"
    "  s / S    cycle sort column / reverse direction (Sessions, Tables, TopSQL)"
    "  f        filter (Sessions: user/host/state/db, Tables: name substring); empty input clears it"
    "  v        enter a session ID -> show its statement in less"
    "  p        pause / resume"
    "  + / -    increase / decrease the refresh interval (1-60 s)"
    "  i        toggle idle sessions (Sessions view)"
    "  t        toggle compact mode (3-line summary)"
    "  h        this help"
    ""
    "  A ! on the screen means WARN (yellow), !! means CRIT (red)."
    "  Alerts are logged only when their state changes: ${LOG_FILE}"
    "  Read-only tool: there is no session kill feature."
    ""
    "  Press any key to go back."
  )
  local l
  FRAME=""
  for l in "${lines[@]}"; do fl "$l"; done
  FRAME=${FRAME%$'\n'}
  printf '%s%s%s' "$T_HOME" "$FRAME" "$T_ED"
  IFS= read -rsn1 _ || true
}

# -----------------------------------------------------------------------------
# Input
# -----------------------------------------------------------------------------
# Status messages are kept for 3 seconds
set_status() { STATUS_MSG=$1; now_ms; STATUS_EXP=$(( NOW_S + 3 )); }

# Read one line on the bottom row (refreshing pauses while typing) -> REPLY_LINE
prompt_line() {
  REPLY_LINE=""
  printf '\e[%d;1H\e[K%s' "$ROWS" "$T_CNORM"
  stty echo 2>/dev/null
  IFS= read -r -p "$1" REPLY_LINE || REPLY_LINE=""
  stty -echo 2>/dev/null
  printf '%s' "$T_CIVIS"
  REPLY_LINE=${REPLY_LINE//[[:cntrl:]]/}
  REPLY_LINE=${REPLY_LINE//\\/}
}


on_key() {
  local k=$1
  case $k in
    q|Q) exit 0 ;;
    p|P)
      if (( PAUSED )); then PAUSED=0; FORCE_CYCLE=1; else PAUSED=1; fi
      NEED_DRAW=1 ;;
    +|=)
      (( INTERVAL < 60 )) && INTERVAL=$(( INTERVAL + 1 ))
      NEED_DRAW=1 ;;
    -|_)
      (( INTERVAL > 1 )) && INTERVAL=$(( INTERVAL - 1 ))
      NEED_DRAW=1 ;;
    i|I) SHOW_IDLE=$(( 1 - SHOW_IDLE )); if [[ $VIEW == 1 ]]; then NEED_VIEW=1; else NEED_DRAW=1; fi ;;
    s) cycle_sort ;;
    S) reverse_sort ;;
    f|F) prompt_filter ;;
    v|V) show_query ;;
    t|T) COMPACT=$(( 1 - COMPACT )); NEED_DRAW=1 ;;
    h|H) show_help; NEED_DRAW=1 ;;
    [1-6]) VIEW=$k; [[ $k == 5 ]] && ts_reset; NEED_VIEW=1 ;;
    $'\e') IFS= read -rsn2 -t 0.01 _ || true ;;      # ignore escape sequences such as arrow keys
  esac
}

on_winch() { RESIZED=1; }

# Wait for keys until the next refresh time. Pressing a key does not re-run the queries.
wait_keys() {
  local rem t key rc
  while :; do
    now_ms
    if (( FORCE_CYCLE )); then FORCE_CYCLE=0; return 0; fi
    rem=$(( LAST_MS + INTERVAL * 1000 - NOW_MS ))
    if (( PAUSED )); then rem=1000; elif (( rem <= 0 )); then return 0; fi
    (( rem > 1000 )) && rem=1000       # wake up at least once per second to stay responsive to SIGWINCH
    printf -v t '%d.%03d' $(( rem / 1000 )) $(( rem % 1000 ))
    key=""
    if IFS= read -rsn1 -t "$t" key; then
      on_key "$key"
    else
      rc=$?
      (( rc <= 128 )) && exit 0           # stdin EOF
    fi
    if (( RESIZED )); then RESIZED=0; term_size; NEED_DRAW=1; fi
    if (( NEED_VIEW )); then NEED_VIEW=0; STATUS_MSG=""; refresh_view; NEED_DRAW=1; fi
    if (( NEED_DRAW )); then NEED_DRAW=0; draw; fi
  done
}


# -----------------------------------------------------------------------------
# Cycle handling / main
# -----------------------------------------------------------------------------
do_cycle() {
  now_ms; LAST_MS=$NOW_MS
  if (( NOW_S >= STATUS_EXP )); then STATUS_MSG=""; fi
  collect_os
  calc_os
  collect_disk_fs
  if (( ! CONNECTED )); then db_connect; fi
  if (( CONNECTED )); then
    if collect_db; then
      set_alert db_conn 0 "db" "connected"
      calc_db
      post_view
    else
      on_db_failure
    fi
  fi
  calc_disk
}

cleanup() {
  (( CLEANED )) && return 0
  CLEANED=1
  trap '' INT TERM HUP        # do not let further signals interrupt the cleanup
  log_msg "[INFO] mytop stopped"
  db_disconnect
  if (( TERM_ACTIVE )); then printf '%s%s' "$T_CNORM" "$T_RMCUP" 2>/dev/null; fi
  [[ -n $STTY_SAVE ]] && stty "$STTY_SAVE" 2>/dev/null
  return 0
}

run_interactive() {
  init_term
  trap on_winch WINCH
  while :; do
    if (( ! PAUSED )); then do_cycle; else now_ms; LAST_MS=$NOW_MS; fi
    draw
    wait_keys
  done
}

run_batch() {
  local i
  term_size
  do_cycle                                   # collect the delta baseline (nothing is printed)
  for (( i = 0; i < BATCH_COUNT; i++ )); do
    sleep "$INTERVAL"
    do_cycle
    draw
  done
}

main() {
  load_rc
  apply_env
  parse_args "$@"
  if (( ! BATCH )) && [[ ! -t 0 || ! -t 1 ]]; then die "a terminal is required (use -b when piping or redirecting)"; fi
  setup_session
  startup_checks
  init_log
  trap '' PIPE
  trap cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP        # clean up mysql and exit even if the terminal is closed
  if (( ${#STARTUP_WARNS[@]} )); then
    local w
    for w in "${STARTUP_WARNS[@]}"; do
      printf 'mytop: warning: %s\n' "$w" >&2
      log_msg "[INFO] startup: $w"
    done
    if (( ! BATCH )) && [[ -t 0 ]]; then
      printf 'mytop: starting in 3 seconds (press any key to start now)\n' >&2
      IFS= read -rsn1 -t 3 _ || true
    fi
  fi
  if (( BATCH )); then run_batch; else run_interactive; fi
}

main "$@"
