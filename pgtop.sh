#!/usr/bin/env bash
# =============================================================================
# pgtop.sh - top-style PostgreSQL monitoring tool for the shell
#
# Requires: bash 4.3+, psql, df, tput, less / PostgreSQL 17+ / runs locally on the DB server
# Privileges: read-only (member of pg_monitor, or superuser). Nothing here modifies the database.
#
# Usage:
#   pgtop.sh [-d db] [-U user] [-p port] [-h socket_dir]
#            [-i interval] [-a archive_dir] [-w wal_dir]
#            [-l log_file] [-b -n count] [--help]
#
#   e.g. pgtop.sh -d mydb -U postgres -p 5432 -i 5 -a /pgarch
# Keys: 1-6 switch view (Sessions/Locks/Tables/Repl-WAL/TopSQL/Size-Disk) | s/S cycle/reverse sort | f filter
#     v full query of a PID (less) | i toggle idle sessions | +/- refresh interval | p pause
#     t compact mode | h help | q quit
# =============================================================================
PGTOP_VERSION="0.1.0"

set -u
export LC_NUMERIC=C

if (( BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 3) )); then
  printf 'pgtop: bash 4.3 or newer is required (found %s)\n' "$BASH_VERSION" >&2
  exit 1
fi

# -----------------------------------------------------------------------------
# Defaults (precedence: command line > environment (PG*) > ~/.pgtoprc > defaults)
# -----------------------------------------------------------------------------
DB_NAME=postgres
DB_USER=postgres
DB_PORT=5432
DB_HOST=/tmp
INTERVAL=5
ARCHIVE_DIR=""
WAL_DIR=""
LOG_FILE="${HOME:-.}/.pgtop/pgtop.log"
BATCH=0
BATCH_COUNT=1

# Input password
read -rsp 'DB password: ' PGPASSWORD; echo      
export PGPASSWORD

# Thresholds (spec 9.1). Units: FS_ETA_* = hours, XACT_AGE_* / REPL_LAG_* = seconds
FS_WARN=70;        FS_CRIT=85
FS_ETA_WARN=24;    FS_ETA_CRIT=3
CPU_WARN=80;       CPU_CRIT=95
IOWAIT_WARN=20;    IOWAIT_CRIT=40
MEM_WARN=85;       MEM_CRIT=90
CONN_WARN=80;      CONN_CRIT=90
IDLETX_WARN=5
XACT_AGE_WARN=300; XACT_AGE_CRIT=1800
REPL_LAG_WARN=30;  REPL_LAG_CRIT=300
ARCH_READY_WARN=50
XID_AGE_WARN=50;   XID_AGE_CRIT=75
DEAD_RATIO_WARN=20; DEAD_RATIO_CRIT=50

# Internal constants
QUERY_TIMEOUT=20      # max wait for one SQL batch response (s)
SLOW_PERIOD=30        # period for directory-scanning queries such as pg_ls_waldir() (s)
RING_WINDOW=300       # window for growth rate / increase calculations (s)
XID_MAX=2147483648    # 2^31

# -----------------------------------------------------------------------------
# Global state
# -----------------------------------------------------------------------------
declare -A PREV CUR RATE DELTA      # for delta calculation (PG cumulative counters)
declare -A SEC SECERR               # raw query results per section / errors per section
declare -A RING                     # ring buffer: key -> "t:v t:v ..."
declare -A ALV ALBL ALVAL MK        # alert level / label / value / ! mark for the screen
declare -A FSF FSM FSU FSA FSP FSPATH FSOK FSSAME   # filesystem info
AKEYS=()
LVN=(OK WARN CRIT)

PREV_T=""; CUR_T=""
CONNECTED=0; PG_IN=""; PG_OUT=""; PG_PID=""; PG_ERR=""; PG_LASTMSG=""
LOG_ERR=0; CLEANED=0; TERM_ACTIVE=0; STTY_SAVE=""
PAUSED=0; COMPACT=0; SHOW_IDLE=0; VIEW=1
RESIZED=0; NEED_DRAW=0; NEED_VIEW=0; FORCE_CYCLE=0
STATUS_MSG=""; STATUS_EXP=0
NOW_MS=0; NOW_S=0; LAST_MS=0; LAST_SLOW=-1000000
ROWS=24; COLS=80; RW=79
FRAME=""; R=""; LV=0; M=""
IS_MON=""; HAS_PGSS=""; TRACK_IO=""; SRV_VER=""; DATA_DIR=""; CORES=1
IN_REC="f"; UPTIME=""
S_TOT=""; S_ACT=""; S_IDLE=""; S_ITX=""; S_WAIT=""; S_OLD=""; S_INST=""; S_IMAX=""
XID_AGE=""; READY_N=""; WALDIR_B=""
REPL_TXT=""; XID_TXT=""
H_CPU=""; H_USR=""; H_SYS=""; H_IOW=""; H_LOAD=""; H_MEM=""; H_MAV=""; H_MTOT=""; H_SWAP=""
CPU_PREV=()
NET_RX=""; NET_TX=""; NET_IFS=""; NET_PREV_RX=""; NET_PREV_TX=""; NET_PREV_IFS=""; NET_PREV_MS=0
H_NET_IN=""; H_NET_OUT=""
VIEW_SQL=""
PG_VER=0; SQL_IO=""; VAC_TIME_SQL=""     # version dependent, set by set_version_sql
FILTER=""; GOT_SLOW=0; SNAMES=(); REPLY_LINE=""; LEFT=0; LINE=""; LINE_ITEM=""
CW=(); CA=(); CV=()
declare -A SORT_IDX=([1]=0 [3]=0 [5]=0)
declare -A SORT_DESC=([1]=1 [3]=1 [5]=1)
TS_PREV=""; TS_PREV_T=""; TS_DELTA=""; TS_TOP=""; TS_READY=0; TS_SPAN=0; SIZE_LAST=-1000000
declare -A QTEXT=() TS_OWN=() TBS_LOC=() TBS_PCT=() TBS_USED=() TBS_TOT=() TBS_MARK=()
TBS_NAMES=()
STARTUP_WARNS=()
PSQL_BASE=()
PSQL_ARGS=()

PGCOUNT_KEYS=(xact_commit xact_rollback deadlocks temp_bytes conflicts
  tup_returned tup_fetched tup_inserted tup_updated tup_deleted blks_read blks_hit
  io_read_bytes io_read_time io_reads io_write_bytes wal_bytes
  ckpt_timed ckpt_req arch_failed)
DB_FIELDS=(xact_commit xact_rollback deadlocks temp_bytes conflicts
  tup_returned tup_fetched tup_inserted tup_updated tup_deleted blks_read blks_hit)

# Terminal control sequences (filled in by init_term)
T_SMCUP=""; T_RMCUP=""; T_CIVIS=""; T_CNORM=""; T_EL=""; T_ED=""; T_HOME=""
C_RST=""; C_BOLD=""; C_RED=""; C_YEL=""; C_GRN=""; C_REV=""

# -----------------------------------------------------------------------------
# Common utilities
# -----------------------------------------------------------------------------
die() { printf 'pgtop: %s\n' "$*" >&2; exit 1; }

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
pgtop ${PGTOP_VERSION} - top-style PostgreSQL monitor (PostgreSQL 17+, local only, read-only)

Usage: pgtop.sh [-d db] [-U user] [-p port] [-h socket_dir]
                [-i interval] [-a archive_dir] [-w wal_dir]
                [-l log_file] [-b -n count] [--help]

  -d db          target database (default: \$PGDATABASE or postgres)
  -U user        connection user (default: \$PGUSER or postgres)
  -p port        port (default: \$PGPORT or 5432)
  -h dir         unix socket directory or localhost (default: unix socket)
  -i sec         refresh interval, 1-60 seconds (default: 5)
  -a dir         archive directory (recommended; without it the arch filesystem shows n/a)
  -w dir         WAL directory (default: readlink -f of \$DATA_DIR/pg_wal)
                 set it explicitly when not running as the postgres OS user
  -l file        alert log file (default: ~/.pgtop/pgtop.log)
  -b             batch mode (plain text, no colors or cursor control)
  -n count       number of batch-mode outputs (default: 1)
  --help         show this help

Running as the postgres OS user is recommended; the DB role must be a member of pg_monitor or a superuser.
EOF
}

# -----------------------------------------------------------------------------
# Log (written only when a state changes)
# -----------------------------------------------------------------------------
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
  log_msg "[INFO] pgtop ${PGTOP_VERSION} started (db=${DB_NAME} port=${DB_PORT})"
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
# Argument handling and startup checks
# -----------------------------------------------------------------------------
# Config file ~/.pgtoprc (KEY=VALUE). It is never sourced: it is parsed line by line and only allowed keys are applied.
RC_NUM_KEYS=" INTERVAL DB_PORT FS_WARN FS_CRIT FS_ETA_WARN FS_ETA_CRIT CPU_WARN CPU_CRIT IOWAIT_WARN IOWAIT_CRIT MEM_WARN MEM_CRIT CONN_WARN CONN_CRIT IDLETX_WARN XACT_AGE_WARN XACT_AGE_CRIT REPL_LAG_WARN REPL_LAG_CRIT ARCH_READY_WARN DEAD_RATIO_WARN DEAD_RATIO_CRIT XID_AGE_WARN XID_AGE_CRIT "
RC_STR_KEYS=" DB_NAME DB_USER DB_HOST ARCHIVE_DIR WAL_DIR LOG_FILE "

load_rc() {
  local f="${HOME:-}/.pgtoprc" line key val n=0
  [[ -n ${HOME:-} && -r $f ]] || return 0
  while IFS= read -r line || [[ -n $line ]]; do
    n=$(( n + 1 ))
    line=${line#"${line%%[![:space:]]*}"}
    line=${line%"${line##*[![:space:]]}"}
    [[ -z $line || $line == \#* ]] && continue
    if [[ $line != *=* ]]; then
      STARTUP_WARNS+=(".pgtoprc:$n: not in KEY=VALUE form, ignored"); continue
    fi
    key=${line%%=*}; val=${line#*=}
    key=${key%"${key##*[![:space:]]}"}
    val=${val#"${val%%[![:space:]]*}"}
    case $val in
      \"*\") val=${val#\"}; val=${val%\"} ;;
      \'*\') val=${val#\'}; val=${val%\'} ;;
    esac
    if [[ ! $key =~ ^[A-Z_]+$ ]]; then
      STARTUP_WARNS+=(".pgtoprc:$n: key not allowed, ignored"); continue
    fi
    if [[ $RC_NUM_KEYS == *" $key "* ]]; then
      if is_uint "$val"; then printf -v "$key" '%s' "$(( 10#$val ))"
      else STARTUP_WARNS+=(".pgtoprc:$n: $key must be a number (ignored)"); fi
    elif [[ $RC_STR_KEYS == *" $key "* ]]; then
      printf -v "$key" '%s' "$val"
    else
      STARTUP_WARNS+=(".pgtoprc:$n: unknown key $key (ignored)")
    fi
  done < "$f"
}

# Environment variables (PG*) take precedence over the config file
apply_env() {
  [[ -n ${PGDATABASE:-} ]] && DB_NAME=$PGDATABASE
  [[ -n ${PGUSER:-} ]] && DB_USER=$PGUSER
  [[ -n ${PGPORT:-} ]] && DB_PORT=$PGPORT
  [[ -n ${PGHOST:-} ]] && DB_HOST=$PGHOST
  return 0
}

parse_args() {
  local opt a
  for a in "$@"; do
    case $a in --help) usage; exit 0 ;; esac
  done
  while getopts ':d:U:p:h:i:a:w:l:bn:' opt; do
    case $opt in
      d) DB_NAME=$OPTARG ;;
      U) DB_USER=$OPTARG ;;
      p) DB_PORT=$OPTARG ;;
      h) DB_HOST=$OPTARG ;;
      i) INTERVAL=$OPTARG ;;
      a) ARCHIVE_DIR=$OPTARG ;;
      w) WAL_DIR=$OPTARG ;;
      l) LOG_FILE=$OPTARG ;;
      b) BATCH=1 ;;
      n) BATCH_COUNT=$OPTARG ;;
      :) die "option -$OPTARG requires a value (see --help)" ;;
      *) die "unknown option: -$OPTARG (see --help)" ;;
    esac
  done
  if ! is_uint "$DB_PORT" || (( 10#$DB_PORT < 1 || 10#$DB_PORT > 65535 )); then die "invalid port: $DB_PORT"; fi
  DB_PORT=$(( 10#$DB_PORT ))
  if ! is_uint "$INTERVAL" || (( 10#$INTERVAL < 1 || 10#$INTERVAL > 60 )); then die "-i must be between 1 and 60: $INTERVAL"; fi
  INTERVAL=$(( 10#$INTERVAL ))
  if ! is_uint "$BATCH_COUNT" || (( 10#$BATCH_COUNT < 1 )); then die "-n must be an integer >= 1: $BATCH_COUNT"; fi
  BATCH_COUNT=$(( 10#$BATCH_COUNT ))
  if [[ -n $DB_HOST ]]; then
    case $DB_HOST in
      /*|localhost|127.0.0.1|::1) ;;
      *) die "-h accepts only a unix socket directory or localhost (remote hosts are not supported): $DB_HOST" ;;
    esac
  fi
}

# Session settings (spec 3.3): guarantee read-only access
setup_session() {
  export PGAPPNAME=pgtop
  export PGOPTIONS="-c default_transaction_read_only=on -c statement_timeout=5000 -c lock_timeout=1000"
  export PGCONNECT_TIMEOUT=5
  PSQL_BASE=(-X -q -A -t -w -F $'\x1f' -P null= -P pager=off -v ON_ERROR_STOP=0
    -p "$DB_PORT" -U "$DB_USER" -d "$DB_NAME")
  [[ -n $DB_HOST ]] && PSQL_BASE+=(-h "$DB_HOST")
  PSQL_ARGS=("${PSQL_BASE[@]}")
}

# One-shot psql (for startup checks). Output = result or error message
psql_once() { psql "${PSQL_BASE[@]}" -c "$1" 2>&1; }

startup_checks() {
  local out ver pidport
  command -v psql >/dev/null 2>&1 || die "psql not found"
  command -v df >/dev/null 2>&1 || die "df not found"

  out=$(psql_once "SHOW server_version_num") || die "cannot connect to the database: ${out//$'\n'/ }"
  ver=${out//[[:space:]]/}
  is_uint "$ver" || die "cannot read server_version_num: $out"
  (( ver >= 170000 )) || die "only PostgreSQL 17 or newer is supported (server_version_num=$ver)"
  PG_VER=$ver
  set_version_sql

  out=$(psql_once "SELECT current_setting('data_directory'), current_setting('port'),
      current_setting('track_io_timing'), pg_has_role(current_user, 'pg_monitor', 'member'),
      EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_stat_statements'),
      current_setting('server_version')") \
    || die "cannot read data_directory (membership in pg_monitor or superuser is required): ${out//$'\n'/ }"
  local show_port
  IFS=$'\x1f' read -r DATA_DIR show_port TRACK_IO IS_MON HAS_PGSS SRV_VER <<< "$out"
  SRV_VER=${SRV_VER%% *}

  # Local DB check
  [[ -d $DATA_DIR ]] || die "not a local database (data_directory does not exist here: $DATA_DIR)"
  if [[ -r $DATA_DIR/postmaster.pid ]]; then
    local pidl=()
    mapfile -t -n 4 pidl < "$DATA_DIR/postmaster.pid"
    pidport=${pidl[3]:-}
    [[ $pidport == "$show_port" ]] || die "not a local database (postmaster.pid port=${pidport:-?} / SHOW port=$show_port)"
  fi

  # Warnings only (does not exit)
  [[ $IS_MON == t ]] || STARTUP_WARNS+=("not a member of pg_monitor and not a superuser: queries of other sessions may be hidden")
  [[ -n $ARCHIVE_DIR ]] || STARTUP_WARNS+=("-a not given: the archive filesystem is shown as n/a")
  [[ $TRACK_IO == on ]] || STARTUP_WARNS+=("track_io_timing = off: average read time is shown as n/a")
  [[ $HAS_PGSS == t ]] || STARTUP_WARNS+=("pg_stat_statements is not installed in this database: the TopSQL view will only show guidance")

  if [[ -z $WAL_DIR ]]; then
    WAL_DIR=$(readlink -f -- "$DATA_DIR/pg_wal" 2>/dev/null) || WAL_DIR=""
  fi
  if [[ -z $WAL_DIR || ! -d $WAL_DIR ]]; then
    STARTUP_WARNS+=("WAL directory not found: pass it with -w (the wal filesystem is shown as n/a)")
    WAL_DIR=""
  fi
  if [[ -n $ARCHIVE_DIR && ! -d $ARCHIVE_DIR ]]; then
    STARTUP_WARNS+=("cannot read the archive directory: $ARCHIVE_DIR")
  fi

  FSPATH[data]=$DATA_DIR; FSPATH[wal]=$WAL_DIR; FSPATH[arch]=$ARCHIVE_DIR
  CORES=$(nproc 2>/dev/null) || CORES=1
  is_uint "$CORES" || CORES=1
}

# -----------------------------------------------------------------------------
# Resident psql connection (coproc)
# -----------------------------------------------------------------------------
pg_disconnect() {
  if [[ -n $PG_PID ]]; then
    kill "$PG_PID" 2>/dev/null
    wait "$PG_PID" 2>/dev/null
  fi
  PG_IN=""; PG_OUT=""; PG_PID=""; CONNECTED=0
}

# Send a batch of SQL. Each section must start with "\echo __PGTOP_S_<name>".
# Reads until the __PGTOP_END__ marker and stores results in SEC[name] / SECERR[name].
pg_exec() {
  local sql=$1 tmo=${2:-$QUERY_TIMEOUT} line cur="" deadline rem rc t
  PG_ERR=""; PG_LASTMSG=""
  [[ -n $PG_IN && -n $PG_OUT ]] || { PG_ERR="not connected"; return 1; }
  # Marker used to recognise pgtop's own statements in pg_stat_statements. The server drops comments in front of a statement,
  # so it goes right after the keyword (pgtop statements always start with SELECT/WITH at the beginning of a line)
  sql=${sql//$'\nSELECT '/$'\nSELECT /* pgtop */ '}
  sql=${sql//$'\nWITH '/$'\nWITH /* pgtop */ '}
  if ! printf '%s\n\\echo __PGTOP_END__\n' "$sql" 2>/dev/null 1>&"$PG_IN"; then
    PG_ERR="write failed"; return 1
  fi
  now_ms; deadline=$(( NOW_MS + tmo * 1000 ))
  while :; do
    now_ms; rem=$(( deadline - NOW_MS ))
    if (( rem <= 0 )); then PG_ERR="timeout"; return 1; fi
    printf -v t '%d.%03d' $(( rem / 1000 )) $(( rem % 1000 ))
    if IFS= read -r -t "$t" -u "$PG_OUT" line; then
      case $line in
        __PGTOP_END__) return 0 ;;
        __PGTOP_S_*) cur=${line#__PGTOP_S_}; SEC[$cur]=""; SECERR[$cur]=""; continue ;;
      esac
      if [[ -z $cur ]]; then PG_ERR+="${PG_ERR:+ }$line"; continue; fi
      case $line in
        ERROR:*|FATAL:*|psql:*) SECERR[$cur]=$line; PG_LASTMSG=$line; continue ;;
        WARNING:*|NOTICE:*|HINT:*|DETAIL:*|LINE\ *) continue ;;
      esac
      SEC[$cur]+="${SEC[$cur]:+$'\n'}$line"
    else
      rc=$?
      (( rc > 128 )) && continue          # timeout: the remaining time is recomputed above
      PG_ERR=${PG_ERR:-${PG_LASTMSG:-"connection closed"}}
      return 1
    fi
  done
}

pg_connect() {
  pg_disconnect
  coproc PSQL { exec psql "${PSQL_ARGS[@]}" 2>&1; }
  PG_IN=${PSQL[1]:-}; PG_OUT=${PSQL[0]:-}; PG_PID=${PSQL_PID:-}
  if pg_exec $'\\set VERBOSITY terse\nSET client_min_messages = error;\n\\echo __PGTOP_S_ping\nSELECT 1;' 10; then
    CONNECTED=1
    PREV=(); PREV_T=""
    set_alert pg_conn 0 "pg" "connected"
    return 0
  fi
  local why=$PG_ERR
  pg_disconnect
  PG_ERR=$why
  set_alert pg_conn 2 "pg DISCONNECTED" "${why:0:60}"
  return 1
}

# -----------------------------------------------------------------------------
# SQL (current database only; pgtop's own session is excluded)
# -----------------------------------------------------------------------------
IFS= read -r -d '' SQL_HDR <<'EOF' || true
\echo __PGTOP_S_hdr
SELECT pg_is_in_recovery(),
       extract(epoch FROM now() - pg_postmaster_start_time())::bigint,
       current_setting('track_io_timing'),
       current_setting('server_version');
EOF

IFS= read -r -d '' SQL_SESS <<'EOF' || true
\echo __PGTOP_S_sess
SELECT count(*) FILTER (WHERE datname = current_database()),
       count(*) FILTER (WHERE datname = current_database() AND state = 'active'),
       count(*) FILTER (WHERE datname = current_database() AND state = 'idle'),
       count(*) FILTER (WHERE datname = current_database()
                          AND state IN ('idle in transaction', 'idle in transaction (aborted)')),
       count(*) FILTER (WHERE datname = current_database() AND wait_event_type = 'Lock'),
       coalesce(extract(epoch FROM max(now() - xact_start)
                        FILTER (WHERE datname = current_database())), 0)::bigint,
       count(*),
       current_setting('max_connections')::int
         - current_setting('superuser_reserved_connections')::int
         - current_setting('reserved_connections')::int
FROM pg_stat_activity
WHERE backend_type = 'client backend' 
  AND pid <> pg_backend_pid();
EOF

IFS= read -r -d '' SQL_DB <<'EOF' || true
\echo __PGTOP_S_db
SELECT extract(epoch FROM clock_timestamp()),
       d.xact_commit, d.xact_rollback, d.deadlocks, d.temp_bytes, d.conflicts,
       d.tup_returned, d.tup_fetched, d.tup_inserted, d.tup_updated, d.tup_deleted,
       d.blks_read, d.blks_hit, age(p.datfrozenxid)
FROM pg_stat_database d JOIN pg_database p ON p.oid = d.datid
WHERE d.datname = current_database();
EOF

IFS= read -r -d '' SQL_INST <<'EOF' || true
\echo __PGTOP_S_wal
SELECT wal_bytes FROM pg_stat_wal;
\echo __PGTOP_S_ckpt
SELECT num_timed, num_requested FROM pg_stat_checkpointer;
\echo __PGTOP_S_arch
SELECT failed_count FROM pg_stat_archiver;
\echo __PGTOP_S_ready
SELECT count(*) FROM pg_ls_archive_statusdir() WHERE name LIKE '%.ready';
\echo __PGTOP_S_slots
SELECT count(*) FILTER (WHERE NOT active), count(*) FILTER (WHERE wal_status = 'lost')
FROM pg_replication_slots;
EOF

IFS= read -r -d '' SQL_REPL <<'EOF' || true
\echo __PGTOP_S_repl
SELECT application_name, state,
       coalesce(extract(epoch FROM replay_lag), -1),
       coalesce(pg_wal_lsn_diff(CASE WHEN pg_is_in_recovery()
                                     THEN pg_last_wal_replay_lsn()
                                     ELSE pg_current_wal_lsn() END, replay_lsn), 0)::bigint
FROM pg_stat_replication ORDER BY application_name;
\echo __PGTOP_S_stby
SELECT CASE WHEN pg_last_wal_receive_lsn() = pg_last_wal_replay_lsn() THEN 0
            ELSE coalesce(extract(epoch FROM now() - pg_last_xact_replay_timestamp()), -1) END,
       coalesce(pg_wal_lsn_diff(pg_last_wal_receive_lsn(), pg_last_wal_replay_lsn()), 0)::bigint,
       coalesce((SELECT status FROM pg_stat_wal_receiver LIMIT 1), 'none')
WHERE pg_is_in_recovery();
EOF

IFS= read -r -d '' SQL_WALDIR <<'EOF' || true
\echo __PGTOP_S_waldir
SELECT coalesce(sum(size), 0) FROM pg_ls_waldir();
EOF

IFS= read -r -d '' SQL_DEAD <<'EOF' || true
\echo __PGTOP_S_dead
SELECT CASE WHEN schemaname = 'public' THEN relname ELSE schemaname || '.' || relname END,
       n_live_tup, n_dead_tup,
       round(100.0 * n_dead_tup / (n_live_tup + n_dead_tup), 1)
FROM pg_stat_user_tables
WHERE n_live_tup + n_dead_tup > 1000000
ORDER BY n_dead_tup::float8 / (n_live_tup + n_dead_tup) DESC LIMIT 1;
EOF

IFS= read -r -d '' SQL_TBS <<'EOF' || true
\echo __PGTOP_S_tbs
SELECT spcname, coalesce(nullif(pg_tablespace_location(oid), ''), current_setting('data_directory'))
FROM pg_tablespace ORDER BY spcname;
EOF

# Query text flattened to one line (whitespace/control chars -> space, non-ASCII -> ?)
SQL_QTXT="regexp_replace(left(regexp_replace(coalesce(a.query, ''), '[[:space:][:cntrl:]]+', ' ', 'g'), 500), '[^ -~]', '?', 'g')"
SQL_CUR_LSN="CASE WHEN pg_is_in_recovery() THEN pg_last_wal_replay_lsn() ELSE pg_current_wal_lsn() END"

# Everything that differs between PostgreSQL 17 and 18+ is decided here.
#  - pg_stat_io: 18 has read_bytes / write_bytes; 17 has the block size in op_bytes
#  - pg_stat_user_tables: total_(auto)vacuum_time exists only in 18+ (17 shows "-")
set_version_sql() {
  local read_bytes write_bytes
  if (( PG_VER >= 180000 )); then
    read_bytes="sum(read_bytes)"; write_bytes="sum(write_bytes)"
    VAC_TIME_SQL="total_vacuum_time + total_autovacuum_time"
  else
    read_bytes="sum(reads * op_bytes)"; write_bytes="sum(writes * op_bytes)"
    VAC_TIME_SQL=""
  fi
  SQL_IO="\\echo __PGTOP_S_io
SELECT coalesce($read_bytes, 0), coalesce(sum(read_time), 0),
       coalesce(sum(reads), 0), coalesce($write_bytes, 0)
FROM pg_stat_io WHERE object = 'relation';
"
}

# Sort column names per view -> SNAMES
sort_names() {
  case $1 in
    1) SNAMES=(xact_age qry_age pid state user app) ;;
    3) if [[ -n $VAC_TIME_SQL ]]; then SNAMES=(n_dead_tup dead_pct n_live_tup last_vac vac_time name)
       else SNAMES=(n_dead_tup dead_pct n_live_tup last_vac name); fi ;;
    5) SNAMES=(total_time calls avg_time) ;;
    *) SNAMES=() ;;
  esac
}

# Sort direction SQL: sort_dir <desc 0|1> <flip 0|1> -> SDIR ("DESC"/"ASC"), SNULLS
SDIR="DESC"; SNULLS="NULLS LAST"
sort_dir() {
  local desc=$1 flip=$2
  if (( desc )); then SDIR="DESC"; else SDIR="ASC"; fi
  if (( flip )); then
    if [[ $SDIR == DESC ]]; then SDIR="ASC"; else SDIR="DESC"; fi
  fi
  SNULLS="NULLS LAST"
  (( flip )) && [[ $SDIR == ASC ]] && SNULLS="NULLS FIRST"
  return 0
}

sql_sessions() {
  local idle_cond="AND a.state IS DISTINCT FROM 'idle'" flt="" f col flip=0 name
  sort_names 1; name=${SNAMES[${SORT_IDX[1]:-0}]}
  (( SHOW_IDLE )) && idle_cond=""
  if [[ -n $FILTER ]]; then
    f=${FILTER//\'/\'\'}
    flt="WHERE strpos(lower(coalesce(s.usename, '')), lower('$f')) > 0
         OR strpos(lower(s.application_name), lower('$f')) > 0
         OR strpos(lower(coalesce(s.state, '')), lower('$f')) > 0
         OR strpos(lower(s.lbl), lower('$f')) > 0"
  fi
  case $name in
    xact_age) col="s.xact_start"; flip=1 ;;
    qry_age) col="CASE WHEN s.state = 'active' THEN s.query_start ELSE s.state_change END"; flip=1 ;;
    pid) col="s.pid" ;;
    state) col="s.state" ;;
    user) col="s.usename" ;;
    *) col="s.application_name" ;;
  esac
  sort_dir "${SORT_DESC[1]:-1}" "$flip"
  VIEW_SQL="\\echo __PGTOP_S_vsess
SELECT s.pid,
       regexp_replace(coalesce(s.usename, ''), '[^ -~]', '?', 'g'),
       coalesce(s.datname, ''),
       regexp_replace(s.application_name, '[^ -~]', '?', 'g'),
       coalesce(host(s.client_addr), 'local'),
       s.lbl,
       coalesce(s.wait_event_type || ':' || s.wait_event, ''),
       coalesce(extract(epoch FROM now() - s.xact_start)::bigint::text, ''),
       coalesce(extract(epoch FROM now() - CASE WHEN s.state = 'active'
                                                THEN s.query_start ELSE s.state_change END)::bigint::text, ''),
       CASE cardinality(s.b) WHEN 0 THEN '' WHEN 1 THEN s.b[1]::text
            ELSE s.b[1]::text || '+' || (cardinality(s.b) - 1)::text END,
       s.qtxt
FROM (SELECT a.*, pg_blocking_pids(a.pid) AS b, $SQL_QTXT AS qtxt,
             CASE a.state WHEN 'idle in transaction' THEN 'idle-tx'
                          WHEN 'idle in transaction (aborted)' THEN 'idle-txA'
                          WHEN 'fastpath function call' THEN 'fastpath'
                          ELSE coalesce(a.state, '') END AS lbl
      FROM pg_stat_activity a
      WHERE a.backend_type = 'client backend'
        AND a.datname = current_database()
        AND a.pid <> pg_backend_pid()
        $idle_cond) s
$flt
ORDER BY $col $SDIR $SNULLS, s.pid
LIMIT $(( ROWS + 5 ));
"
}

# Blocking tree: starts from the top-level blockers (sessions that block others but are not blocked) and follows the waiters recursively
sql_locks() {
  VIEW_SQL="\\echo __PGTOP_S_vlock
WITH RECURSIVE edges AS (
  SELECT unnest(pg_blocking_pids(x.pid)) AS blocker, x.pid AS waiter
  FROM pg_stat_activity x
  WHERE x.datname = current_database() AND x.pid <> pg_backend_pid()
), roots AS (
  SELECT DISTINCT blocker AS pid FROM edges WHERE blocker NOT IN (SELECT waiter FROM edges)
), tree AS (
  SELECT pid, 0 AS depth, ARRAY[pid] AS path FROM roots
  UNION ALL
  SELECT e.waiter, t.depth + 1, t.path || e.waiter
  FROM tree t JOIN edges e ON e.blocker = t.pid
  WHERE e.waiter <> ALL (t.path)
)
SELECT t.depth, t.pid,
       CASE a.state WHEN 'idle in transaction' THEN 'idle-tx'
                    WHEN 'idle in transaction (aborted)' THEN 'idle-txA'
                    ELSE coalesce(a.state, '') END,
       coalesce(extract(epoch FROM now() - a.xact_start)::bigint::text, ''),
       coalesce(w.locktype || ':' || w.mode, ''),
       coalesce(w.rel, ''),
       $SQL_QTXT
FROM tree t
LEFT JOIN pg_stat_activity a ON a.pid = t.pid
LEFT JOIN LATERAL (SELECT l.locktype, l.mode, l.relation::regclass::text AS rel
                   FROM pg_locks l WHERE l.pid = t.pid AND NOT l.granted LIMIT 1) w ON true
ORDER BY t.path
LIMIT $(( ROWS + 5 ));
"
}

sql_tables() {
  local flt="" f col flip=0 name vac_time_col="''"
  [[ -n $VAC_TIME_SQL ]] && vac_time_col="(($VAC_TIME_SQL) / 1000)::bigint"
  sort_names 3; name=${SNAMES[${SORT_IDX[3]:-0}]}
  if [[ -n $FILTER ]]; then
    f=${FILTER//\'/\'\'}
    flt="WHERE strpos(lower(schemaname || '.' || relname), lower('$f')) > 0"
  fi
  case $name in
    n_dead_tup) col="n_dead_tup" ;;
    dead_pct) col="n_dead_tup::float8 / nullif(n_live_tup + n_dead_tup, 0)" ;;
    n_live_tup) col="n_live_tup" ;;
    last_vac) col="greatest(last_vacuum, last_autovacuum)"; flip=1 ;;
    vac_time) col="$VAC_TIME_SQL" ;;
    *) col="schemaname || '.' || relname" ;;
  esac
  sort_dir "${SORT_DESC[3]:-1}" "$flip"
  VIEW_SQL="\\echo __PGTOP_S_vprog
SELECT p.pid, coalesce(p.relid::regclass::text, ''), coalesce(p.phase, ''),
       coalesce(round(100.0 * p.heap_blks_scanned / nullif(p.heap_blks_total, 0), 1)::text, ''),
       coalesce(a.backend_type, '')
FROM pg_stat_progress_vacuum p LEFT JOIN pg_stat_activity a ON a.pid = p.pid
WHERE p.datid = (SELECT oid FROM pg_database WHERE datname = current_database())
ORDER BY p.pid;
\\echo __PGTOP_S_vtab
SELECT CASE WHEN schemaname = 'public' THEN relname ELSE schemaname || '.' || relname END,
       n_live_tup, n_dead_tup,
       coalesce(round(100.0 * n_dead_tup / nullif(n_live_tup + n_dead_tup, 0), 1)::text, '0'),
       coalesce(extract(epoch FROM now() - greatest(last_vacuum, last_autovacuum))::bigint::text, ''),
       coalesce(extract(epoch FROM now() - greatest(last_analyze, last_autoanalyze))::bigint::text, ''),
       $vac_time_col
FROM pg_stat_user_tables
$flt
ORDER BY $col $SDIR $SNULLS, relname
LIMIT $(( ROWS + 5 ));
"
}

sql_repl() {
  VIEW_SQL="\\echo __PGTOP_S_vrepl
SELECT application_name, coalesce(state, ''), coalesce(sync_state, ''),
       coalesce(pg_wal_lsn_diff($SQL_CUR_LSN, replay_lsn), 0)::bigint,
       coalesce(extract(epoch FROM write_lag)::text, ''),
       coalesce(extract(epoch FROM flush_lag)::text, ''),
       coalesce(extract(epoch FROM replay_lag)::text, ''),
       coalesce(sent_lsn::text, ''), coalesce(write_lsn::text, ''),
       coalesce(flush_lsn::text, ''), coalesce(replay_lsn::text, '')
FROM pg_stat_replication ORDER BY application_name;
\\echo __PGTOP_S_vslot
SELECT slot_name, slot_type, CASE WHEN active THEN 't' ELSE 'f' END, coalesce(wal_status, ''),
       coalesce(pg_wal_lsn_diff($SQL_CUR_LSN, restart_lsn), 0)::bigint,
       coalesce(database, '')
FROM pg_replication_slots ORDER BY slot_name;
\\echo __PGTOP_S_vwal
SELECT wal_records, wal_fpi, wal_bytes, wal_buffers_full FROM pg_stat_wal;
\\echo __PGTOP_S_varch
SELECT archived_count, coalesce(last_archived_wal, ''),
       coalesce(extract(epoch FROM now() - last_archived_time)::bigint::text, ''),
       failed_count, coalesce(last_failed_wal, ''),
       coalesce(extract(epoch FROM now() - last_failed_time)::bigint::text, '')
FROM pg_stat_archiver;
"
}

# TopSQL: snapshot of cumulative values per (userid, queryid). Query text is fetched separately, only for the top rows.
sql_topsql() {
  VIEW_SQL="\\echo __PGTOP_S_vtst
SELECT extract(epoch FROM clock_timestamp());
\\echo __PGTOP_S_vts
SELECT userid, queryid, calls, total_exec_time, rows, shared_blks_read
FROM pg_stat_statements
WHERE dbid = (SELECT oid FROM pg_database WHERE datname = current_database())
  AND queryid IS NOT NULL;
"
}

# Size/Disk: involves directory scans, so it is queried at most once every 30 seconds
sql_size() {
  VIEW_SQL=""
  if (( NOW_S - SIZE_LAST < SLOW_PERIOD )) && [[ -n ${SEC[vsz1]:-} ]]; then return 0; fi
  VIEW_SQL="\\echo __PGTOP_S_vsz1
SELECT pg_database_size(current_database());
\\echo __PGTOP_S_vsz2
SELECT CASE WHEN n.nspname = 'public' THEN c.relname ELSE n.nspname || '.' || c.relname END,
       pg_table_size(c.oid), pg_indexes_size(c.oid), pg_total_relation_size(c.oid)
FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE c.relkind IN ('r', 'm') AND n.nspname NOT IN ('pg_catalog', 'information_schema')
ORDER BY 4 DESC, 1 LIMIT 10;
\\echo __PGTOP_S_vsz3
SELECT CASE WHEN n.nspname = 'public' THEN c.relname ELSE n.nspname || '.' || c.relname END,
       t.relname, pg_relation_size(c.oid)
FROM pg_class c JOIN pg_index i ON i.indexrelid = c.oid
     JOIN pg_class t ON t.oid = i.indrelid JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE c.relkind = 'i' AND n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname !~ '^pg_toast'
ORDER BY 3 DESC, 1 LIMIT 10;
\\echo __PGTOP_S_vsz4
SELECT spcname, pg_tablespace_size(oid) FROM pg_tablespace ORDER BY spcname;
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

# Collect usage of data / wal / arch with df -P -B1 (called per path so the output order cannot get mixed up)
collect_disk_fs() {
  local k p fs tot used avail pct mnt _h
  FSOK=(); FSSAME=()
  for k in data wal arch; do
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

collect_pg() {
  local sql
  sql=$SQL_HDR$SQL_SESS$SQL_DB$SQL_IO$SQL_INST$SQL_REPL
  now_ms
  GOT_SLOW=0
  if (( NOW_S - LAST_SLOW >= SLOW_PERIOD )); then
    sql+=$SQL_WALDIR$SQL_DEAD$SQL_TBS
    LAST_SLOW=$NOW_S
    GOT_SLOW=1
  fi
  build_view_sql
  sql+=$VIEW_SQL
  pg_exec "$sql"
}

refresh_view() {
  (( CONNECTED )) || return 0
  now_ms
  build_view_sql
  [[ -n $VIEW_SQL ]] || return 0
  if pg_exec "$VIEW_SQL"; then
    post_view
  else
    on_pg_failure
  fi
}

on_pg_failure() {
  local why=$PG_ERR
  pg_disconnect
  PREV=(); PREV_T=""
  ts_reset
  set_alert pg_conn 2 "pg DISCONNECTED" "${why:0:60}"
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
  if (ok["blks_hit"] && ok["blks_read"] && (D["blks_hit"] + D["blks_read"]) > 0)
  {
    v = 100 * D["blks_hit"] / (D["blks_hit"] + D["blks_read"])
    printf "hit_pct %.2f %.2f\n", v, v
  }
  else print "hit_pct -- --"
  if (ok["io_reads"] && ok["io_read_time"] && D["io_reads"] > 0)
  {
    v = D["io_read_time"] / D["io_reads"]
    printf "read_avg_ms %.2f %.2f\n", v, v
  }
  else print "read_avg_ms -- --"
}'

calc_pg() {
  local v=() i k f1 f2 f3 f4 input="" d r
  CUR=(); CUR_T=""

  if sec_ok hdr; then
    IFS=$'\x1f' read -r IN_REC UPTIME TRACK_IO SRV_VER _ <<< "${SEC[hdr]}"
    SRV_VER=${SRV_VER%% *}
  fi

  S_TOT=""; S_ACT=""; S_IDLE=""; S_ITX=""; S_WAIT=""; S_OLD=""; S_INST=""; S_IMAX=""
  if sec_ok sess; then
    IFS=$'\x1f' read -r S_TOT S_ACT S_IDLE S_ITX S_WAIT S_OLD S_INST S_IMAX <<< "${SEC[sess]}"
  fi

  XID_AGE=""
  if sec_ok db; then
    IFS=$'\x1f' read -r -a v <<< "${SEC[db]}"
    if is_num "${v[0]:-}"; then
      CUR_T=${v[0]}
      for i in "${!DB_FIELDS[@]}"; do
        is_num "${v[i+1]:-}" && CUR[${DB_FIELDS[i]}]=${v[i+1]}
      done
      XID_AGE=${v[13]:-}
    fi
  fi
  if sec_ok io; then
    IFS=$'\x1f' read -r f1 f2 f3 f4 <<< "${SEC[io]}"
    is_num "$f1" && CUR[io_read_bytes]=$f1
    is_num "$f2" && CUR[io_read_time]=$f2
    is_num "$f3" && CUR[io_reads]=$f3
    is_num "$f4" && CUR[io_write_bytes]=$f4
  fi
  if sec_ok wal; then is_num "${SEC[wal]}" && CUR[wal_bytes]=${SEC[wal]}; fi
  if sec_ok ckpt; then
    IFS=$'\x1f' read -r f1 f2 <<< "${SEC[ckpt]}"
    is_num "$f1" && CUR[ckpt_timed]=$f1
    is_num "$f2" && CUR[ckpt_req]=$f2
  fi
  if sec_ok arch; then is_num "${SEC[arch]}" && CUR[arch_failed]=${SEC[arch]}; fi
  READY_N=""
  if sec_ok ready; then is_uint "${SEC[ready]}" && READY_N=${SEC[ready]}; fi
  if (( GOT_SLOW )) && sec_ok waldir; then
    if is_uint "${SEC[waldir]}"; then
      WALDIR_B=${SEC[waldir]}
      ring_push waldir "$WALDIR_B"
    fi
  fi

  # Interval delta (reference time is the DB clock). Keys without a value are skipped.
  RATE=(); DELTA=()
  if [[ -n $CUR_T ]]; then
    for k in "${PGCOUNT_KEYS[@]}"; do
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

  calc_pg_alerts
  calc_repl
}

calc_pg_alerts() {
  local pct
  # connections / allowed
  if is_uint "$S_INST" && is_uint "$S_IMAX" && (( S_IMAX > 0 )); then
    pct=$(( 100 * S_INST / S_IMAX ))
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
    level_of "$S_WAIT" 1 ""; set_alert blocked "$LV" "blocked" "$S_WAIT"
  fi
  if is_uint "$READY_N"; then
    level_of "$READY_N" "$ARCH_READY_WARN" ""; set_alert arch_ready "$LV" "arch ready" "$READY_N"
  fi
  # Increase-based alerts use a 5-minute window (so RAISE/CLEAR does not repeat every cycle)
  if [[ -n ${CUR[arch_failed]:-} ]]; then
    ring_push arch_failed "${CUR[arch_failed]%%.*}"; ring_span arch_failed
    if (( RS_DV > 0 )); then LV=2; else LV=0; fi
    ARCH_FAIL_W=$(( RS_DV > 0 ? RS_DV : 0 ))
    set_alert arch_fail "$LV" "arch fail" "$ARCH_FAIL_W"
  fi
  if [[ -n ${CUR[ckpt_req]:-} ]]; then
    ring_push ckpt_req "${CUR[ckpt_req]%%.*}"; ring_span ckpt_req
    CKPT_REQ_W=$(( RS_DV > 0 ? RS_DV : 0 ))
    if (( RS_DV > 0 )); then LV=1; else LV=0; fi
    set_alert ckpt_req "$LV" "ckpt requested" "$CKPT_REQ_W"
  fi
  if [[ -n ${CUR[ckpt_timed]:-} ]]; then
    ring_push ckpt_timed "${CUR[ckpt_timed]%%.*}"; ring_span ckpt_timed
    CKPT_TIMED_W=$(( RS_DV > 0 ? RS_DV : 0 ))
  fi
  if sec_ok slots; then
    local inact lost
    IFS=$'\x1f' read -r inact lost <<< "${SEC[slots]}"
    if is_uint "$lost" && (( lost > 0 )); then
      set_alert slot 2 "slot lost" "$lost"
    elif is_uint "$inact" && (( inact > 0 )); then
      set_alert slot 1 "inactive slot" "$inact"
    else
      set_alert slot 0 "slot" "0"
    fi
  fi
  if (( GOT_SLOW )); then calc_tablespaces; fi
  # Table dead ratio (every 30 s, only the single worst table: n_live+n_dead > 1000)
  if (( GOT_SLOW )); then
    if sec_ok dead; then
      local dname dpct
      IFS=$'\x1f' read -r dname _ _ dpct <<< "${SEC[dead]}"
      level_of "${dpct%%.*}" "$DEAD_RATIO_WARN" "$DEAD_RATIO_CRIT"
      set_alert dead_ratio "$LV" "dead ratio" "$dname ${dpct}%"
    elif [[ -z ${SECERR[dead]:-} ]]; then
      set_alert dead_ratio 0 "dead ratio" "-"
    fi
  fi
  # xid age (% of 2^31)
  XID_TXT=""
  if is_uint "$XID_AGE"; then
    pct=$(( 100 * XID_AGE / XID_MAX ))
    level_of "$pct" "$XID_AGE_WARN" "$XID_AGE_CRIT"; set_alert xid_age "$LV" "xid age" "${pct}%"
    fmt_cnt "$XID_AGE"
    XID_TXT="xid age $R (${pct}%)${MK[xid_age]:-}"
  fi
}

# Repl line (spec 6.6)
calc_repl() {
  local name state lag diff txt="" n=0 shown=0 worst=-1 worst_name="" lagtxt lvl
  local lagfmt bfmt more
  REPL_TXT="none"
  if [[ $IN_REC == t ]]; then
    if sec_ok stby; then
      IFS=$'\x1f' read -r lag diff state <<< "${SEC[stby]}"
      fmt_lag "$lag"; lagfmt=$R; fmt_bytes "$diff"; bfmt=$R
      if is_num "$lag" && [[ $lag != -* ]]; then
        level_of "${lag%%.*}" "$REPL_LAG_WARN" "$REPL_LAG_CRIT"
      else
        LV=0
      fi
      set_alert repl_lag "$LV" "replay lag" "$lagfmt"
      REPL_TXT="standby ${state:-?} lag ${lagfmt}${MK[repl_lag]:-}/$bfmt"
    else
      REPL_TXT="standby n/a"
    fi
    return 0
  fi
  if sec_ok repl; then
    while IFS=$'\x1f' read -r name state lag diff; do
      [[ -n $state ]] || continue
      n=$(( n + 1 ))
      if is_num "$lag" && [[ $lag != -* ]]; then
        level_of "${lag%%.*}" "$REPL_LAG_WARN" "$REPL_LAG_CRIT"; lvl=$LV
        if (( ${lag%%.*} > worst )); then worst=${lag%%.*}; worst_name=$name; fi
      else
        lvl=0
      fi
      fmt_lag "$lag"; lagfmt=$R
      is_num "$lag" && [[ $lag == -* ]] && lagfmt="0s"
      fmt_bytes "$diff"; bfmt=$R
      case $lvl in 1) M="!" ;; 2) M="!!" ;; *) M="" ;; esac
      if (( shown < 3 )); then
        txt+="${name:-?} $state ${lagfmt}${M}/${bfmt}   "
        shown=$(( shown + 1 ))
      fi
    done <<< "${SEC[repl]}"
    if (( n > 0 )); then
      more=""; (( n > shown )) && more="+$(( n - shown )) more"
      REPL_TXT="${txt}${more}"
      REPL_TXT=${REPL_TXT%"${REPL_TXT##*[![:space:]]}"}
      if (( worst >= 0 )); then
        level_of "$worst" "$REPL_LAG_WARN" "$REPL_LAG_CRIT"
        lagtxt="${worst}s"
        set_alert repl_lag "$LV" "${worst_name:-standby} lag" "$lagtxt"
      else
        set_alert repl_lag 0 "replay lag" "0s"
      fi
    else
      set_alert repl_lag 0 "replay lag" "-"
    fi
  fi
}

# Disk line (spec 6.2): usage, growth rate, time until full
calc_disk() {
  local k pct tot rate_h eta_h lvl lvl2 other
  for k in data wal arch; do
    [[ ${FSOK[$k]:-} == ok ]] || continue
    # when a filesystem is shared, only the first item is shown/evaluated
    FSSAME[$k]=""
    for other in data wal; do
      [[ $other == "$k" ]] && break
      if [[ ${FSOK[$other]:-} == ok && ${FSF[$other]} == "${FSF[$k]}" && ${FSM[$other]} == "${FSM[$k]}" ]]; then
        FSSAME[$k]=$other; break
      fi
    done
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
  # wal on the same filesystem as data: growth rate of the waldir size
  if [[ -n ${FSSAME[wal]:-} ]]; then
    ring_span waldir
    FS_RATE_H[wal]=""
    if (( RS_DT >= SLOW_PERIOD && RS_DV > 0 )); then FS_RATE_H[wal]=$(( RS_DV * 3600 / RS_DT )); fi
  fi
  if [[ -n $ARCHIVE_DIR && ${FSOK[arch]:-} == err ]]; then
    set_alert arch_dir 1 "arch dir" "ERR"
  fi
}
declare -A FS_RATE_H FS_ETA_H FS_ETA_T
ETA_TXT=""
ARCH_FAIL_W=0; CKPT_REQ_W=0; CKPT_TIMED_W=0
CPU_RAW=""; LOADAVG=""; MEM_TOTAL=""; MEM_AVAIL=""; SW_TOTAL=""; SW_FREE=""

# Processing right after a view query (TopSQL delta, Size query time)
post_view() {
  case $VIEW in
    5) ts_calc; ts_prepare ;;
    6) [[ -n $VIEW_SQL ]] && SIZE_LAST=$NOW_S ;;
  esac
  return 0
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

# Pick the top N rows for the sort key and fetch only the query texts we do not know yet
ts_prepare() {
  local US=$'' name ord="-gr" n u q rest list k own newown
  TS_TOP=""
  [[ -n $TS_DELTA ]] || return 0
  sort_names 5; name=${SNAMES[${SORT_IDX[5]:-0}]}
  (( ${SORT_DESC[5]:-1} )) || ord="-g"
  n=$(( ROWS > 60 ? 60 : ROWS ))
  (( ${#QTEXT[@]} > 3000 )) && { QTEXT=(); TS_OWN=(); }
  # select top N -> fetch unknown texts -> if pgtop's own statements turn up, exclude them and select again (max 3 passes)
  for _ in 1 2 3; do
    own=" ${!TS_OWN[*]} "
    TS_TOP=$(LC_ALL=C awk -F"$US" -v mode="$name" -v own="$own" "$AWK_TSKEY" <<< "$TS_DELTA"       | LC_ALL=C sort -t "$US" "$ord" -k1,1 | head -n "$n" | cut -d "$US" -f2-)
    list=""
    while IFS=$'' read -r u q rest; do
      [[ $u =~ ^[0-9]+$ && $q =~ ^-?[0-9]+$ ]] || continue
      k="$u:$q"
      [[ -n ${QTEXT[$k]+x} ]] && continue
      list+="${list:+,}($u::oid,$q::bigint)"
    done <<< "$TS_TOP"
    [[ -n $list ]] || return 0
    local sql="\echo __PGTOP_S_vtq
SELECT DISTINCT ON (a.userid, a.queryid) a.userid, a.queryid, $SQL_QTXT
FROM pg_stat_statements a
WHERE a.dbid = (SELECT oid FROM pg_database WHERE datname = current_database())
  AND (a.userid, a.queryid) IN ($list);
"
    if ! pg_exec "$sql"; then on_pg_failure; return 0; fi
    newown=0
    while IFS=$'' read -r u q rest; do
      [[ -n $u ]] || continue
      QTEXT["$u:$q"]=$rest
      if [[ $rest == *"/* pgtop */"* ]]; then TS_OWN["$u:$q"]=1; newown=1; fi
    done <<< "${SEC[vtq]:-}"
    # mark keys whose text was never found so they are not queried again and again
    while IFS=$'' read -r u q rest; do
      [[ $u =~ ^[0-9]+$ ]] || continue
      [[ -n ${QTEXT["$u:$q"]+x} ]] || QTEXT["$u:$q"]="(text unavailable)"
    done <<< "$TS_TOP"
    (( newown )) || break
  done
}

# Location and filesystem usage per tablespace (every 30 s). Alerts only for filesystems not already covered.
calc_tablespaces() {
  local name loc fs tot used avail pct mnt _h k dup tot2 san
  local -A seen=()
  TBS_NAMES=()
  sec_ok tbs || return 0
  for k in data wal arch; do
    [[ ${FSOK[$k]:-} == ok ]] && seen["${FSF[$k]}|${FSM[$k]}"]=1
  done
  while IFS=$'\x1f' read -r name loc; do
    [[ -n $name ]] || continue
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
  local up="" d h m s now flags="" host=${HOSTNAME:-localhost}
  host=${host%%.*}
  if is_uint "$UPTIME"; then
    d=$(( UPTIME / 86400 )); h=$(( UPTIME % 86400 / 3600 )); m=$(( UPTIME % 3600 / 60 )); s=$(( UPTIME % 60 ))
    if (( d > 0 )); then printf -v up 'up %dd %02d:%02d' "$d" "$h" "$m"; else printf -v up 'up %02d:%02d:%02d' "$h" "$m" "$s"; fi
  fi
  printf -v now '%(%H:%M:%S)T' -1
  local role="primary"; [[ $IN_REC == t ]] && role="standby"
  (( CONNECTED )) || flags+="  DISCONNECTED"
  (( PAUSED )) && flags+="  PAUSED"
  (( LOG_ERR )) && flags+="  LOG ERR"
  # status flags go before READ-ONLY so they stay visible on narrow terminals
  fl "pgtop  ${host}:${DB_PORT}/${DB_NAME}  PG ${SRV_VER:-?} (${role})  ${up}   ${now}   [${INTERVAL}s]${flags}  READ-ONLY" "$C_BOLD"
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
    "")  if [[ $k == arch ]]; then LINE_ITEM="arch n/a"; else LINE_ITEM="$name n/a"; fi; return 0 ;;
    err) LINE_ITEM="$name ERR"; return 0 ;;
  esac
  if [[ -n ${FSSAME[$k]:-} ]]; then
    s="$name (=${FSSAME[$k]})"
    if [[ $k == wal && -n $WALDIR_B ]]; then
      fmt_bytes "$WALDIR_B"; s+=" dir $R"
      if [[ -n ${FS_RATE_H[wal]:-} ]]; then fmt_bytes "${FS_RATE_H[wal]}"; s+=" +$R/h"; fi
    fi
    LINE_ITEM=$s; return 0
  fi
  s="$name ${FSM[$k]} ${FSP[$k]}%${MK[${k}_fs]:-}"
  if [[ $k != arch ]]; then
    fmt_bytes "${FSU[$k]}"; a=$R; fmt_bytes "$(( FSU[$k] + FSA[$k] ))"; b=$R
    [[ ${a: -1} == "${b: -1}" ]] && a=${a%?}
    s+=" $a/$b"
  fi
  if [[ -n ${FS_RATE_H[$k]:-} ]]; then
    local soon=0
    [[ -n ${FS_ETA_H[$k]:-} ]] && (( FS_ETA_H[$k] < FS_ETA_WARN )) && soon=1
    # growth rate is always shown for wal, for the others only when full within 24h (saves width)
    if [[ $k == wal ]] || (( soon )); then fmt_bytes "${FS_RATE_H[$k]}"; s+=" +$R/h"; fi
    (( soon )) && s+=" full ${FS_ETA_T[$k]}${MK[${k}_eta]:-}"
  fi
  LINE_ITEM=$s
}

line_disk() {
  local s="Disk : "
  disk_item data data; s+="$LINE_ITEM"
  disk_item wal wal; s+="   $LINE_ITEM"
  disk_item arch arch; s+="   $LINE_ITEM"
  if [[ -n $ARCHIVE_DIR || -n $READY_N ]]; then
    local rd="--"; is_uint "$READY_N" && rd=$READY_N
    local fl_="--"; (( ${#CUR[@]} > 0 )) && [[ -n ${CUR[arch_failed]:-} ]] && fl_=$ARCH_FAIL_W
    s+=" ready ${rd}${MK[arch_ready]:-} fail ${fl_}${MK[arch_fail]:-}"
  fi
  LINE=$s
}

line_sess() {
  local s="Sess : " pct=""
  if is_uint "$S_TOT"; then
    s+="db $S_TOT"
    if is_uint "$S_INST" && is_uint "$S_IMAX" && (( S_IMAX > 0 )); then
      pct=$(( 100 * S_INST / S_IMAX ))
      s+=" (inst $S_INST/$S_IMAX ${pct}%${MK[conn]:-})"
    fi
    s+="  act $S_ACT  idle $S_IDLE  idle-tx ${S_ITX}${MK[idle_tx]:-}  wait ${S_WAIT}${MK[blocked]:-}"
    fmt_hms "$S_OLD"; s+="  oldest xact ${R}${MK[xact_age]:-}"
  else
    s+="--"
  fi
  LINE=$s
}

line_xact() {
  local s="Xact : " a
  fmt_rate_cnt xact_commit; s+="commit $R"
  fmt_rate_cnt xact_rollback; s+="  rollback $R"
  fmt_cnt "${DELTA[deadlocks]:---}"; s+="  deadlock $R"
  fmt_rate_bytes temp_bytes; s+="  temp $R"
  fmt_cnt "${DELTA[conflicts]:---}"; s+="  conflict $R"
  a=$s; LINE=$a
}

line_tuple() {
  local s="Tuple: "
  fmt_rate_cnt tup_returned; s+="ret $R"
  fmt_rate_cnt tup_fetched; s+="  fetch $R"
  fmt_rate_cnt tup_inserted; s+="  ins $R"
  fmt_rate_cnt tup_updated; s+="  upd $R"
  fmt_rate_cnt tup_deleted; s+="  del $R"
  LINE=$s
}

line_io() {
  local s="I/O  : " hit=${RATE[hit_pct]:---} avg=${RATE[read_avg_ms]:---}
  [[ $hit == "--" ]] || hit="${hit}%"
  s+="hit $hit"
  fmt_rate_bytes io_read_bytes; s+="  read $R"
  if [[ $TRACK_IO != on ]]; then s+=" avg n/a"
  elif [[ $avg == "--" ]]; then s+=" avg --"
  else s+=" avg ${avg}ms"; fi
  fmt_rate_bytes io_write_bytes; s+="  write $R"
  fmt_rate_bytes wal_bytes; s+="  WAL $R"
  local t="--" q="--"
  [[ -n ${CUR[ckpt_timed]:-} ]] && t=$CKPT_TIMED_W
  [[ -n ${CUR[ckpt_req]:-} ]] && q="${CKPT_REQ_W}${MK[ckpt_req]:-}"
  s+="  ckpt(5m) timed $t req $q"
  LINE=$s
}

line_repl() {
  local s="Repl : $REPL_TXT"
  [[ -n $XID_TXT ]] && s+="   $XID_TXT"
  LINE=$s
}

render_summary() {
  if (( COMPACT )); then
    line_host; fl_marks "$LINE"
    line_disk; fl_marks "$LINE"
    line_sess; local a=$LINE
    fmt_rate_cnt xact_commit
    local hit=${RATE[hit_pct]:---}; [[ $hit == "--" ]] || hit="${hit}%"
    fl_marks "$a  commit $R  hit $hit"
    return 0
  fi
  line_host; fl_marks "$LINE"
  line_net; fl_marks "$LINE"
  line_disk; fl_marks "$LINE"
  line_sess; fl_marks "$LINE"
  line_xact; fl_marks "$LINE"
  line_tuple; fl_marks "$LINE"
  line_io; fl_marks "$LINE"
  line_repl; fl_marks "$LINE"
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

render_tabbar() {
  local names=("Sessions" "Locks" "Tables" "Repl/WAL" "TopSQL" "Size/Disk") i s="--" tail pad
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

render_sessions() {
  LEFT=$1
  local i fixed=0 qw has_db=1
  local -a names
  if (( COLS >= 140 )); then
    names=(PID USER DB APP CLIENT STATE WAIT XACT QRY BLKBY); CW=(7 12 12 14 16 8 22 9 9 8)
  elif (( COLS >= 120 )); then
    names=(PID USER DB APP CLIENT STATE WAIT XACT QRY BLKBY); CW=(6 8 7 8 11 8 18 8 8 7)
  else
    # narrow terminal: drop the DB column, which always has the same value (only one target DB)
    has_db=0
    names=(PID USER APP CLIENT STATE WAIT XACT QRY BLKBY); CW=(6 8 8 11 8 16 8 8 6)
  fi
  CA=()
  for i in "${!names[@]}"; do
    case ${names[i]} in PID|XACT|QRY) CA+=(r) ;; *) CA+=(l) ;; esac
    fixed=$(( fixed + CW[i] ))
  done
  qw=$(( RW - fixed - ${#CW[@]} )); (( qw < 10 )) && qw=10

  CV=("${names[@]}"); fmt_cells; fln "${R}QUERY" "$C_BOLD"
  view_empty vsess "(no sessions)" && return 0

  local pid usr db app cli st wev xs qs blk qry xf qf wt wtype wevent
  while IFS=$'\x1f' read -r pid usr db app cli st wev xs qs blk qry; do
    [[ -n $pid ]] || continue
    fmt_dur "$xs"; xf=$R
    fmt_dur "$qs"; qf=$R
    # Client:ClientRead -> Client:Read (drop the repeated type name)
    wt=$wev
    if [[ $wev == *:* ]]; then
      wtype=${wev%%:*}; wevent=${wev#*:}
      wt="$wtype:${wevent#"$wtype"}"
    fi
    if (( has_db )); then CV=("$pid" "$usr" "$db" "$app" "$cli" "$st" "$wt" "$xf" "$qf" "${blk:--}")
    else CV=("$pid" "$usr" "$app" "$cli" "$st" "$wt" "$xf" "$qf" "${blk:--}"); fi
    fmt_cells
    fln "${R}${qry:0:qw}" || break
  done <<< "${SEC[vsess]}"
}

# Locks: tree ordered blocker -> waiter
render_locks() {
  LEFT=$1
  local depth pid st xs lock rel qry ind pidtxt xf qw fixed=0 i
  CW=(16 8 8 22 20); CA=(l l r l l)
  for i in "${CW[@]}"; do fixed=$(( fixed + i + 1 )); done
  qw=$(( RW - fixed )); (( qw < 10 )) && qw=10
  CV=(PID STATE XACT "WAITING FOR" RELATION); fmt_cells; fln "${R}QUERY" "$C_BOLD"
  view_empty vlock "(no blocking sessions)" && return 0
  while IFS=$'\x1f' read -r depth pid st xs lock rel qry; do
    [[ -n $pid ]] || continue
    is_uint "$depth" || continue
    ind=""
    if (( depth > 0 )); then printf -v ind '%*s' $(( (depth - 1) * 2 )) ''; ind+="+- "; fi
    pidtxt="$ind$pid"
    fmt_dur "$xs"; xf=$R
    CV=("$pidtxt" "$st" "$xf" "$lock" "$rel"); fmt_cells
    fln "${R}${qry:0:qw}" || break
  done <<< "${SEC[vlock]}"
}

# Tables: running vacuums on top, pg_stat_user_tables below
render_tables() {
  LEFT=$1
  local name live dead pct vac anl vt mk ratio_i
  CW=(28 11 11 9 9 9 9); CA=(l r r r r r r)
  CV=(TABLE LIVE DEAD "DEAD%" "LAST VAC" "LAST ANL" "VAC TIME"); fmt_cells; fln "$R" "$C_BOLD"
  if sec_ok vprog; then
    local pid rel phase prog by
    while IFS=$'\x1f' read -r pid rel phase prog by; do
      [[ -n $pid ]] || continue
      [[ $by == "autovacuum worker" ]] && by="auto" || by="manual"
      fln "  VACUUM pid $pid $rel: $phase ${prog:+${prog}% }($by)" "$C_GRN" || return 0
    done <<< "${SEC[vprog]}"
  fi
  view_empty vtab "(no user tables)" && return 0
  while IFS=$'\x1f' read -r name live dead pct vac anl vt; do
    [[ -n $name ]] || continue
    mk=""
    if is_uint "$live" && is_uint "$dead" && (( live + dead > 1000 )) && is_num "$pct"; then
      ratio_i=${pct%%.*}
      level_of "$ratio_i" "$DEAD_RATIO_WARN" "$DEAD_RATIO_CRIT"
      case $LV in 1) mk="!" ;; 2) mk="!!" ;; esac
    fi
    fmt_cnt "$live"; local lv=$R
    fmt_cnt "$dead"; local dd=$R
    fmt_ago "$vac"; local va=$R
    fmt_ago "$anl"; local an=$R
    fmt_dur "$vt"; local vtt=$R
    CV=("$name" "$lv" "$dd" "${pct}%${mk}" "$va" "$an" "$vtt"); fmt_cells
    flm "$R" || break
  done <<< "${SEC[vtab]}"
}

# Repl/WAL: LSN/lag per standby, slots, pg_stat_wal, pg_stat_archiver
render_repl() {
  LEFT=$1
  local app st sync behind wl fl_ rl sent wr fls rp
  fln "Standbys" "$C_BOLD"
  CW=(12 10 6 8 6 6 6 12 12 12 12); CA=(l l l r r r r l l l l)
  CV=(NAME STATE SYNC BEHIND W_LAG F_LAG R_LAG SENT WRITE FLUSH REPLAY); fmt_cells; fln "$R" "$C_BOLD"
  if ! view_empty vrepl "(no standbys)"; then
    while IFS=$'\x1f' read -r app st sync behind wl fl_ rl sent wr fls rp; do
      [[ -n $st ]] || continue
      fmt_bytes "$behind"; local b=$R
      fmt_lag "$wl"; local w=$R
      fmt_lag "$fl_"; local f=$R
      fmt_lag "$rl"; local r=$R
      if [[ -n $rl ]]; then
        level_of "${rl%%.*}" "$REPL_LAG_WARN" "$REPL_LAG_CRIT"
        case $LV in 1) r+="!" ;; 2) r+="!!" ;; esac
      fi
      CV=("${app:--}" "$st" "$sync" "$b" "$w" "$f" "$r" "$sent" "$wr" "$fls" "$rp"); fmt_cells
      flm "$R" || break
    done <<< "${SEC[vrepl]}"
  fi
  fln "Replication slots" "$C_BOLD"
  CW=(24 9 7 11 10 14); CA=(l l l l r l)
  CV=(SLOT TYPE ACTIVE WAL_STATUS RETAINED DB); fmt_cells; fln "$R" "$C_BOLD"
  if ! view_empty vslot "(no slots)"; then
    local slot typ act ws ret db mk
    while IFS=$'\x1f' read -r slot typ act ws ret db; do
      [[ -n $slot ]] || continue
      mk=""
      [[ $act == f ]] && mk="!"
      [[ $ws == lost ]] && mk="!!"
      fmt_bytes "$ret"
      local actt="yes"; [[ $act == f ]] && actt="no"
      CV=("$slot" "$typ" "${actt}${mk}" "$ws" "$R" "$db")
      fmt_cells
      flm "$R" || break
    done <<< "${SEC[vslot]}"
  fi
  fln "WAL / Archiver" "$C_BOLD"
  if sec_ok vwal; then
    local rec fpi bytes full
    IFS=$'\x1f' read -r rec fpi bytes full <<< "${SEC[vwal]}"
    fmt_cnt "$rec"; local t1=$R
    fmt_cnt "$fpi"; local t2=$R
    fmt_bytes "$bytes"; local t3=$R
    fmt_cnt "$full"; local t4=$R
    fmt_rate_bytes wal_bytes
    fln "  pg_stat_wal : records $t1  fpi $t2  bytes $t3 ($R)  buffers_full $t4"
  fi
  if sec_ok varch; then
    local cnt lastw lagt fcnt lastf lagf
    IFS=$'\x1f' read -r cnt lastw lagt fcnt lastf lagf <<< "${SEC[varch]}"
    fmt_cnt "$cnt"; local a1=$R
    local a2="never"
    if [[ -n $lagt ]]; then fmt_ago "$lagt"; a2="$R ago"; fi
    fln "  archiver    : archived $a1  last ${lastw:--} ($a2)"
    fmt_cnt "$fcnt"; local a3=$R
    if [[ -n $lastf ]]; then
      fmt_ago "$lagf"
      flm "  archiver    : failed $a3  last $lastf ($R ago)!"
    else
      fln "  archiver    : failed $a3"
    fi
  fi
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

# TopSQL: interval delta of pg_stat_statements
render_topsql() {
  LEFT=$1
  local u q dc dt dr db f dtc avgc k txt qw e
  CW=(8 11 9 10 9); CA=(r r r r r)
  qw=$(( RW - 47 - ${#CW[@]} )); (( qw < 10 )) && qw=10
  CV=(CALLS "TIME(ms)" "AVG(ms)" ROWS "BLK_READ"); fmt_cells
  if (( TS_READY )); then fln "${R}QUERY (delta over last ${TS_SPAN}s)" "$C_BOLD"; else fln "${R}QUERY" "$C_BOLD"; fi
  e=${SECERR[vts]:-${SECERR[vtst]:-}}
  if [[ -n $e ]]; then
    fln "  pg_stat_statements is not available in database \"$DB_NAME\"."
    fln "  Install it with: CREATE EXTENSION pg_stat_statements;  (needs shared_preload_libraries = 'pg_stat_statements')"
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
    fln "${R}${txt:0:qw}" || break
  done <<< "$TS_TOP"
}

# Size/Disk: DB size, tablespaces (+ filesystem usage), top N tables/indexes
render_size() {
  LEFT=$1
  local name tsz a b c d loc pct ut
  if [[ -n ${SECERR[vsz1]:-} ]]; then fln "  ${SECERR[vsz1]}"; return 0; fi
  if [[ -z ${SEC[vsz1]:-} ]]; then
    (( CONNECTED )) && fln "  collecting..."
    return 0
  fi
  now_ms
  fmt_bytes "${SEC[vsz1]}"
  fln "Database $DB_NAME: $R   (refreshed $(( NOW_S - SIZE_LAST ))s ago, every ${SLOW_PERIOD}s)" "$C_BOLD"

  CW=(14 34 9 8 20); CA=(l l r r r)
  CV=(TABLESPACE LOCATION SIZE "USE%" "FS USED/TOTAL"); fmt_cells; fln "$R" "$C_BOLD"
  while IFS=$'\x1f' read -r name tsz; do
    [[ -n $name ]] || continue
    fmt_bytes "$tsz"; a=$R
    loc=${TBS_LOC[$name]:--}
    if [[ -n ${TBS_PCT[$name]:-} ]]; then
      pct="${TBS_PCT[$name]}%${TBS_MARK[$name]:-}"
      fmt_bytes "${TBS_USED[$name]}"; b=$R; fmt_bytes "${TBS_TOT[$name]}"; c=$R
      ut="$b/$c"
    else
      pct="ERR"; ut="-"
    fi
    CV=("$name" "$loc" "$a" "$pct" "$ut"); fmt_cells
    flm "$R" || break
  done <<< "${SEC[vsz4]:-}"

  CW=(32 11 13 11); CA=(l r r r)
  CV=("TOP TABLES" TOTAL "TABLE+TOAST" INDEXES); fmt_cells; fln "$R" "$C_BOLD"
  while IFS=$'\x1f' read -r name a b c; do
    [[ -n $name ]] || continue
    fmt_bytes "$c"; d=$R; fmt_bytes "$a"; a=$R; fmt_bytes "$b"; b=$R
    CV=("$name" "$d" "$a" "$b"); fmt_cells
    fln "$R" || break
  done <<< "${SEC[vsz2]:-}"

  CW=(32 28 11); CA=(l l r)
  CV=("TOP INDEXES" TABLE SIZE); fmt_cells; fln "$R" "$C_BOLD"
  while IFS=$'\x1f' read -r name a b; do
    [[ -n $name ]] || continue
    fmt_bytes "$b"
    CV=("$name" "$a" "$R"); fmt_cells
    fln "$R" || break
  done <<< "${SEC[vsz3]:-}"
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
    *) fl "  (view $VIEW is not implemented yet)" ;;
  esac
}

render_keys() {
  local s idle="off"
  (( SHOW_IDLE )) && idle="on"
  s="q:quit 1-6:view s/S:sort f:filter v:query i:idle($idle) +/-:intv p:pause t:compact h:help"
  if [[ -n $STATUS_MSG ]]; then s=$STATUS_MSG
  elif (( ! CONNECTED )) && [[ -n $PG_ERR ]]; then s="PG: ${PG_ERR}"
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
    fl "pgtop: terminal too small (need >= 60x$(( fixed + 2 )), have ${COLS}x${ROWS})"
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
  local nl=${FRAME//[!$'
']/} pad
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
    "pgtop ${PGTOP_VERSION} - help"
    ""
    "  q        quit"
    "  1-6      switch view: 1 Sessions, 2 Locks, 3 Tables, 4 Repl/WAL, 5 TopSQL, 6 Size/Disk"
    "  s / S    cycle sort column / reverse direction (Sessions, Tables, TopSQL)"
    "  f        filter (Sessions: user/app/state, Tables: name substring); empty input clears it"
    "  v        enter a PID -> show the full query of that session in less"
    "  p        pause / resume"
    "  + / -    increase / decrease the refresh interval (1-60 s)"
    "  i        toggle idle sessions (Sessions view)"
    "  t        toggle compact mode (3-line summary)"
    "  h        this help"
    ""
    "  A ! on the screen means WARN (yellow), !! means CRIT (red)."
    "  Alerts are logged only when their state changes: ${LOG_FILE}"
    "  Read-only tool: there is no session cancel/terminate feature."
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

cycle_sort() {
  local name
  sort_names "$VIEW"
  if (( ${#SNAMES[@]} == 0 )); then set_status "this view has no sortable columns"; NEED_DRAW=1; return 0; fi
  SORT_IDX[$VIEW]=$(( (${SORT_IDX[$VIEW]:-0} + 1) % ${#SNAMES[@]} ))
  name=${SNAMES[${SORT_IDX[$VIEW]}]}
  case $name in
    pid|state|user|app|name) SORT_DESC[$VIEW]=0 ;;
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

# v: enter a PID -> show the full query in less; the screen is restored when it is closed
show_query() {
  local pid sql text="" line meta=""
  prompt_line "PID: "
  pid=$REPLY_LINE
  NEED_DRAW=1
  if ! is_uint "$pid"; then set_status "invalid PID"; return 0; fi
  if (( ! CONNECTED )); then set_status "not connected"; return 0; fi
  pid=$(( 10#$pid ))
  sql="\\echo __PGTOP_S_vqm
SELECT pid, coalesce(usename, ''), coalesce(datname, ''), application_name,
       coalesce(host(client_addr), 'local'), coalesce(state, ''),
       coalesce(xact_start::text, '-'), coalesce(query_start::text, '-'),
       coalesce(wait_event_type || ':' || wait_event, '-')
FROM pg_stat_activity WHERE pid = $pid;
\\echo __PGTOP_S_vq
SELECT 'Q' || t.l FROM pg_stat_activity a,
       regexp_split_to_table(a.query, E'\\n') WITH ORDINALITY AS t(l, n)
WHERE a.pid = $pid ORDER BY t.n;
"
  if ! pg_exec "$sql"; then on_pg_failure; return 0; fi
  if [[ -z ${SEC[vqm]:-} ]]; then set_status "no such session: $pid"; return 0; fi
  local mpid musr mdb mapp mcli mst mxs mqs mwt
  IFS=$'\x1f' read -r mpid musr mdb mapp mcli mst mxs mqs mwt <<< "${SEC[vqm]}"
  meta="PID $mpid  user $musr  db $mdb  app $mapp  client $mcli
state $mst  wait $mwt
xact_start $mxs  query_start $mqs
------------------------------------------------------------------------"
  while IFS= read -r line; do text+="${line#Q}"$'\n'; done <<< "${SEC[vq]:-}"
  if command -v less >/dev/null 2>&1; then
    printf '%s\e[2J' "$T_HOME"          # less -X does not clear the screen, so clear it first
    printf '%s\n%s' "$meta" "$text" | less -X
    printf '%s' "$T_CIVIS"
  else
    set_status "less not found"
  fi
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
  if (( ! CONNECTED )); then pg_connect; fi
  if (( CONNECTED )); then
    if collect_pg; then
      set_alert pg_conn 0 "pg" "connected"
      calc_pg
      post_view
    else
      on_pg_failure
    fi
  fi
  calc_disk
}

cleanup() {
  (( CLEANED )) && return 0
  CLEANED=1
  trap '' INT TERM HUP        # do not let further signals interrupt the cleanup
  log_msg "[INFO] pgtop stopped"
  pg_disconnect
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
  trap 'exit 129' HUP        # clean up psql and exit even if the terminal is closed
  if (( ${#STARTUP_WARNS[@]} )); then
    local w
    for w in "${STARTUP_WARNS[@]}"; do
      printf 'pgtop: warning: %s\n' "$w" >&2
      log_msg "[INFO] startup: $w"
    done
    if (( ! BATCH )) && [[ -t 0 ]]; then
      printf 'pgtop: starting in 3 seconds (press any key to start now)\n' >&2
      IFS= read -rsn1 -t 3 _ || true
    fi
  fi
  if (( BATCH )); then run_batch; else run_interactive; fi
}

main "$@"
