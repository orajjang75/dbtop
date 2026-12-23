#!/usr/bin/env bash
# =============================================================================
# oratop.sh - top-style Oracle Database monitoring tool for the shell (sibling of pgtop.sh and mytop.sh)
#
# Requires: bash 4.3+, sqlplus, df, tput, less / Oracle Database 19c+ / runs locally on the DB server
# Privileges: only SELECT statements are sent (sqlplus runs in restricted mode: no HOST, SPOOL or @script).
#             The monitoring account needs SELECT_CATALOG_ROLE (V$ and DBA_ views). Nothing here modifies the database.
# Licensing:  no Diagnostic/Tuning Pack objects are used (no ASH, AWR or DBA_HIST_*).
# Password:   $ORACLE_PWD or a silent prompt, never a command line argument. "-u /" uses OS authentication.
#
# Usage:
#   oratop.sh [-u user] [-r role] [-c connect_id] [-d schema]
#             [-i interval] [-l log_file] [-V view] [-b -n count] [--help]
#
#   e.g. oratop.sh                                   (OS authentication as SYSDBA; run as the oracle OS user)
#        oratop.sh -u mon -c //localhost:1521/pdb1   (password from $ORACLE_PWD or asked for)
# Keys: 1-6 view (Sessions/Locks/Tables/Redo-DG/TopSQL/Size-Disk) | s/S cycle/reverse sort | f filter
#       e wait events cumulative/interval | v full SQL of a session (less) | i idle sessions | b background sessions
#       +/- refresh interval | p pause | t compact mode | h help | q quit
# =============================================================================
ORATOP_VERSION="0.1.0"

set -u
export LC_NUMERIC=C

if (( BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 3) )); then
  printf 'oratop: bash 4.3 or newer is required (found %s)\n' "$BASH_VERSION" >&2
  exit 1
fi

# -----------------------------------------------------------------------------
# Defaults (precedence: command line > environment (ORACLE_PWD) > ~/.oratoprc > defaults)
# -----------------------------------------------------------------------------
DB_USER="/"                # "/" = OS authentication
DB_ROLE=""                 # sysdba / sysoper / ... (empty = none, or sysdba for "-u /" without -c)
DB_CONN=""                 # connect identifier (empty = the local instance of $ORACLE_SID)
DB_SCHEMA=""               # owner filter of the Tables and Size views (empty = all non-Oracle-maintained schemas)
DB_PWD=""
INTERVAL=5
LOG_FILE="${HOME:-.}/.oratop/oratop.log"
BATCH=0
BATCH_COUNT=1

# Thresholds. Units: FS_ETA_* = hours, XACT_AGE_* / REPL_LAG_* = seconds
FS_WARN=70;        FS_CRIT=85
FS_ETA_WARN=24;    FS_ETA_CRIT=3
CPU_WARN=80;       CPU_CRIT=95
IOWAIT_WARN=20;    IOWAIT_CRIT=40
MEM_WARN=85;       MEM_CRIT=90
CONN_WARN=80;      CONN_CRIT=90            # processes in use / PROCESSES parameter
IDLETX_WARN=5
XACT_AGE_WARN=300; XACT_AGE_CRIT=1800
REPL_LAG_WARN=30;  REPL_LAG_CRIT=300       # Data Guard apply lag
TBS_WARN=85;       TBS_CRIT=95             # tablespace used % (of its maximum size)
FRA_WARN=80;       FRA_CRIT=90             # fast recovery area quota used % (reclaimable space excluded)
ARCH_PEND_WARN=2;  ARCH_PEND_CRIT=4        # redo groups waiting to be archived
STALE_WARN=10;     STALE_CRIT=50           # Tables view: rows modified since the last statistics / num_rows %

# Internal constants
QUERY_TIMEOUT=20      # max wait for one SQL batch response (s)
SLOW_PERIOD=30        # period for heavier queries (tablespaces, Size view) (s)
RING_WINDOW=300       # window for growth rate / increase calculations (s)

# -----------------------------------------------------------------------------
# Global state
# -----------------------------------------------------------------------------
declare -A PREV CUR RATE DELTA      # for delta calculation (cumulative counters)
declare -A SEC SECERR               # raw query results per section / errors per section
declare -A RING                     # ring buffer: key -> "t:v t:v ..."
declare -A ALV ALBL ALVAL MK        # alert level / label / value / ! mark for the screen
declare -A FSF FSM FSU FSA FSP FSPATH FSOK FSSAME   # filesystem info
declare -A SORT_IDX=([1]=0 [3]=0 [5]=0)
declare -A SORT_DESC=([1]=1 [3]=1 [5]=1)
declare -A QTEXT=() TBS_USED=() TBS_TOT=() TBS_PCT=() TBS_TYPE=() TBS_MARK=()
TBS_NAMES=(); SNAMES=(); FILTER=""; SIZE_LAST=-1000000
TS_PREV=""; TS_PREV_T=""; TS_DELTA=""; TS_TOP=""; TS_READY=0; TS_SPAN=0
EV_MODE=C; EV_PREV=""; EV_PREV_T=""; EV_TOP=""; EV_READY=0; EV_SPAN=0; IN_CYCLE=0
AKEYS=()
LVN=(OK WARN CRIT)
FSKEYS=(data redo arch fra)

PREV_T=""; CUR_T=""
CONNECTED=0; DB_IN=""; DB_OUT=""; DB_PID=""; DB_ERR=""; DB_LASTMSG=""
LOG_ERR=0; LOG_STARTED=0; CLEANED=0; TERM_ACTIVE=0; STTY_SAVE=""
PAUSED=0; COMPACT=0; SHOW_IDLE=0; SHOW_BG=0; VIEW=1
RESIZED=0; NEED_DRAW=0; NEED_VIEW=0; FORCE_CYCLE=0
STATUS_MSG=""; STATUS_EXP=0
NOW_MS=0; NOW_S=0; LAST_MS=0; LAST_SLOW=-1000000
ROWS=24; COLS=80; RW=79
FRAME=""; R=""; LV=0; M=""
SRV_VER=""; SRV_MAJOR=0; INST_NAME=""; SRV_HOST=""; DBNAME=""; CON_NAME=""; SVC_NAME=""; IS_CDB=""
DB_ROLE_NOW=""; OPEN_MODE=""; LOG_MODE=""; CORES=1; UPTIME=""
ARCH_KIND=""; CONNECT_LINE=""; SESSION_INIT=""
S_TOT=""; S_ACT=""; S_INA=""; S_ITX=""; S_BLK=""; S_OLD=""
PROC_CUR=""; PROC_MAX=""
FRA_LIMIT=""; FRA_USED=""; FRA_RECL=""; FRA_PCT=""
ARCH_PEND=""
REPL_TXT=""; AAS=""; AAS_CPU=""
H_CPU=""; H_USR=""; H_SYS=""; H_IOW=""; H_LOAD=""; H_MEM=""; H_MAV=""; H_MTOT=""; H_SWAP=""
CPU_PREV=()
NET_RX=""; NET_TX=""; NET_IFS=""; NET_PREV_RX=""; NET_PREV_TX=""; NET_PREV_IFS=""; NET_PREV_MS=0
H_NET_IN=""; H_NET_OUT=""
CPU_RAW=""; LOADAVG=""; MEM_TOTAL=""; MEM_AVAIL=""; SW_TOTAL=""; SW_FREE=""
VIEW_SQL=""; OCOND=""
GOT_SLOW=0; REPLY_LINE=""; LEFT=0; LINE=""; LINE_ITEM=""
CW=(); CA=(); CV=()
STARTUP_WARNS=()
DB_ARGS=()
US=$'\x1f'

# v$sysstat / v$sys_time_model statistic -> delta key
declare -A STMAP=(
  ['user commits']=commit ['user rollbacks']=rollback ['execute count']=exec ['parse count (hard)']=hparse
  ['session logical reads']=bp_req ['physical reads cache']=bp_reads
  ['physical read total bytes']=rd_bytes ['physical write total bytes']=wr_bytes
  ['physical read total IO requests']=rd_iops ['physical write total IO requests']=wr_iops
  ['redo size']=redo ['enqueue deadlocks']=deadlocks ['sorts (disk)']=sort_disk
  ['table scan rows gotten']=scan_rows ['table fetch by rowid']=rowid_fetch ['db block changes']=blk_chg
  ['DB time']=dbtime ['DB CPU']=dbcpu
)
DELTA_KEYS=(commit rollback exec hparse bp_req bp_reads rd_bytes wr_bytes rd_iops wr_iops redo deadlocks sort_disk
  scan_rows rowid_fetch blk_chg dbtime dbcpu rd_w rd_t lfs_w lfs_t)

# Terminal control sequences (filled in by init_term)
T_SMCUP=""; T_RMCUP=""; T_CIVIS=""; T_CNORM=""; T_EL=""; T_ED=""; T_HOME=""
C_RST=""; C_BOLD=""; C_RED=""; C_YEL=""; C_GRN=""; C_REV=""

# -----------------------------------------------------------------------------
# Common utilities
# -----------------------------------------------------------------------------
die() { printf 'oratop: %s\n' "$*" >&2; exit 1; }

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
oratop ${ORATOP_VERSION} - top-style Oracle Database monitor (19c+, local only, SELECT only)

Usage: oratop.sh [-u user] [-r role] [-c connect_id] [-d schema]
                 [-i interval] [-l log_file] [-V view] [-b -n count] [--help]

  -u user        connection user (default: / = OS authentication)
  -r role        connect AS this role: sysdba, sysoper, sysbackup, sysdg, syskm
                 (default: sysdba for "-u /" without -c, otherwise none)
  -c connect_id  connect identifier, e.g. //localhost:1521/pdb1 or a tnsnames alias
                 (default: the local instance of \$ORACLE_SID; the database must run on this host)
  -d schema      owner to focus on in the Tables and Size views (default: all non-Oracle-maintained schemas)
  -i sec         refresh interval, 1-60 seconds (default: 5)
  -l file        alert log file (default: ~/.oratop/oratop.log)
  -V view        first view, 1-6 (default 1); batch mode prints this view
  -b             batch mode (plain text, no colors or cursor control)
  -n count       number of batch-mode outputs (default: 1)
  --help         show this help

The password of a named user is read from \$ORACLE_PWD, or asked for on the terminal. It is never put on a command line.
Required privilege: SELECT_CATALOG_ROLE (V\$ and DBA_ views). Only SELECT statements are sent to the database.
EOF
}

log_msg() {
  [[ -n $LOG_FILE ]] || return 0
  (( LOG_STARTED )) || return 0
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
  LOG_STARTED=1
  log_msg "[INFO] oratop ${ORATOP_VERSION} started (instance=${INST_NAME} db=${DBNAME} container=${CON_NAME} service=${SVC_NAME})"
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

# Config file ~/.oratoprc (KEY=VALUE). It is never sourced: it is parsed line by line and only allowed keys are applied.
# The password is deliberately not a config key.
RC_NUM_KEYS=" INTERVAL FS_WARN FS_CRIT FS_ETA_WARN FS_ETA_CRIT CPU_WARN CPU_CRIT IOWAIT_WARN IOWAIT_CRIT MEM_WARN MEM_CRIT CONN_WARN CONN_CRIT IDLETX_WARN XACT_AGE_WARN XACT_AGE_CRIT REPL_LAG_WARN REPL_LAG_CRIT TBS_WARN TBS_CRIT FRA_WARN FRA_CRIT ARCH_PEND_WARN ARCH_PEND_CRIT STALE_WARN STALE_CRIT "
RC_STR_KEYS=" DB_USER DB_ROLE DB_CONN DB_SCHEMA LOG_FILE "

load_rc() {
  local f="${HOME:-}/.oratoprc" line key val n=0
  [[ -n ${HOME:-} && -r $f ]] || return 0
  while IFS= read -r line || [[ -n $line ]]; do
    n=$(( n + 1 ))
    line=${line#"${line%%[![:space:]]*}"}
    line=${line%"${line##*[![:space:]]}"}
    [[ -z $line || $line == \#* ]] && continue
    if [[ $line != *=* ]]; then
      STARTUP_WARNS+=(".oratoprc:$n: not in KEY=VALUE form, ignored"); continue
    fi
    key=${line%%=*}; val=${line#*=}
    key=${key%"${key##*[![:space:]]}"}
    val=${val#"${val%%[![:space:]]*}"}
    case $val in
      \"*\") val=${val#\"}; val=${val%\"} ;;
      \'*\') val=${val#\'}; val=${val%\'} ;;
    esac
    if [[ ! $key =~ ^[A-Z_]+$ ]]; then
      STARTUP_WARNS+=(".oratoprc:$n: key not allowed, ignored"); continue
    fi
    if [[ $RC_NUM_KEYS == *" $key "* ]]; then
      if is_uint "$val"; then printf -v "$key" '%s' "$(( 10#$val ))"
      else STARTUP_WARNS+=(".oratoprc:$n: $key must be a number (ignored)"); fi
    elif [[ $RC_STR_KEYS == *" $key "* ]]; then
      printf -v "$key" '%s' "$val"
    else
      STARTUP_WARNS+=(".oratoprc:$n: unknown key $key (ignored)")
    fi
  done < "$f"
}


parse_args() {
  local opt a
  for a in "$@"; do
    case $a in --help) usage; exit 0 ;; esac
  done
  while getopts ':u:r:c:d:i:l:bn:V:' opt; do
    case $opt in
      u) DB_USER=$OPTARG ;;
      r) DB_ROLE=$OPTARG ;;
      c) DB_CONN=$OPTARG ;;
      d) DB_SCHEMA=$OPTARG ;;
      i) INTERVAL=$OPTARG ;;
      l) LOG_FILE=$OPTARG ;;
      b) BATCH=1 ;;
      n) BATCH_COUNT=$OPTARG ;;
      V) VIEW=$OPTARG ;;
      :) die "option -$OPTARG requires a value (see --help)" ;;
      *) die "unknown option: -$OPTARG (see --help)" ;;
    esac
  done
  if ! is_uint "$INTERVAL" || (( 10#$INTERVAL < 1 || 10#$INTERVAL > 60 )); then die "-i must be between 1 and 60: $INTERVAL"; fi
  INTERVAL=$(( 10#$INTERVAL ))
  if [[ ! $VIEW =~ ^[1-6]$ ]]; then die "-V must be 1-6: $VIEW"; fi
  if ! is_uint "$BATCH_COUNT" || (( 10#$BATCH_COUNT < 1 )); then die "-n must be an integer >= 1: $BATCH_COUNT"; fi
  BATCH_COUNT=$(( 10#$BATCH_COUNT ))
  [[ $DB_USER =~ ^(/|[A-Za-z][A-Za-z0-9_\$#.]*|\"[^\"[:space:]]+\")$ ]] || die "invalid user name: $DB_USER"
  if [[ -n $DB_ROLE ]]; then
    DB_ROLE=${DB_ROLE,,}
    [[ $DB_ROLE =~ ^(sysdba|sysoper|sysbackup|sysdg|syskm)$ ]] || die "invalid role (sysdba, sysoper, sysbackup, sysdg, syskm): $DB_ROLE"
  fi
  if [[ -n $DB_CONN && ( $DB_CONN == *[[:space:]\"\']* || ${#DB_CONN} -gt 400 ) ]]; then die "invalid connect identifier: $DB_CONN"; fi
  if [[ -n $DB_SCHEMA && ! $DB_SCHEMA =~ ^[A-Za-z0-9_\$#]+$ ]]; then die "invalid schema name: $DB_SCHEMA"; fi
}

# Password: $ORACLE_PWD, otherwise a silent prompt on a terminal. It is only ever written to the sqlplus pipe.
resolve_password() {
  [[ $DB_USER == / ]] && return 0
  DB_PWD=${ORACLE_PWD:-}
  if [[ -z $DB_PWD ]]; then
    if (( ! BATCH )) && [[ -t 0 && -t 2 ]]; then
      IFS= read -rsp "Password for ${DB_USER}: " DB_PWD
      printf '\n' >&2
    else
      die "no password: set ORACLE_PWD (or use -u / for OS authentication)"
    fi
  fi
  [[ -n $DB_PWD ]] || die "empty password"
  case $DB_PWD in *\"*|*$'\n'*) die "passwords containing a double quote or a newline are not supported" ;; esac
}

# Session settings. The connect line (with the password) is only sent through the pipe. Every statement we send is a SELECT;
# the few session settings below affect this session only. sqlplus runs in restricted mode (-R 3: no HOST, SPOOL, @script).
setup_session() {
  command -v sqlplus >/dev/null 2>&1 || die "sqlplus not found (set ORACLE_HOME and add \$ORACLE_HOME/bin to PATH)"
  export NLS_LANG=AMERICAN_AMERICA.AL32UTF8
  DB_ARGS=(-L -S -R 3 /nolog)
  local id=""
  [[ -n $DB_CONN ]] && id="@$DB_CONN"
  if [[ $DB_USER == / ]]; then
    if [[ -n $DB_CONN ]]; then
      CONNECT_LINE="CONNECT /${id}${DB_ROLE:+ AS $DB_ROLE}"
    else
      CONNECT_LINE="CONNECT / AS ${DB_ROLE:-sysdba}"
    fi
  else
    CONNECT_LINE="CONNECT ${DB_USER}/\"${DB_PWD}\"${id}${DB_ROLE:+ AS $DB_ROLE}"
  fi
  SESSION_INIT='SET DEFINE OFF
SET ECHO OFF
SET FEEDBACK OFF
SET HEADING OFF
SET PAGESIZE 0
SET LINESIZE 32767
SET TRIMOUT ON
SET TAB OFF
SET VERIFY OFF
SET SQLBLANKLINES ON
SET SQLPROMPT ""
SET SQLNUMBER OFF
SET TIMING OFF
SET TIME OFF
SET LONG 100000
SET SERVEROUTPUT OFF
WHENEVER SQLERROR CONTINUE
ALTER SESSION SET NLS_NUMERIC_CHARACTERS = '"'"'.,'"'"' NLS_LANGUAGE = '"'"'AMERICAN'"'"' NLS_TERRITORY = '"'"'AMERICA'"'"';
EXEC DBMS_APPLICATION_INFO.SET_MODULE('"'"'oratop'"'"', NULL)'
}

# Everything that differs between Oracle releases is decided here (19c and later share the views used).
set_version_sql() {
  :
}

# Startup queries: instance identity, parameters, locations of the data / redo / archive files
IFS= read -r -d '' SQL_START <<'EOF' || true
PROMPT __ORATOP_S_info
SELECT /*oratop*/ i.instance_name||CHR(31)||NVL(i.version_full, i.version)||CHR(31)||LOWER(i.host_name)||CHR(31)||d.name||CHR(31)||
       d.database_role||CHR(31)||d.log_mode||CHR(31)||d.cdb||CHR(31)||SYS_CONTEXT('USERENV', 'CON_NAME')||CHR(31)||
       SYS_CONTEXT('USERENV', 'SERVICE_NAME')||CHR(31)||SYS_CONTEXT('USERENV', 'SID')||CHR(31)||d.open_mode
FROM v$instance i, v$database d;
PROMPT __ORATOP_S_par
SELECT /*oratop*/ name||CHR(31)||value FROM v$parameter WHERE name IN ('processes', 'sessions', 'db_recovery_file_dest');
PROMPT __ORATOP_S_dfd
SELECT /*oratop*/ dir FROM (SELECT SUBSTR(name, 1, INSTR(name, '/', -1) - 1) dir FROM v$datafile
  GROUP BY SUBSTR(name, 1, INSTR(name, '/', -1) - 1) ORDER BY SUM(bytes) DESC) WHERE ROWNUM <= 1;
PROMPT __ORATOP_S_lfd
SELECT /*oratop*/ dir FROM (SELECT SUBSTR(member, 1, INSTR(member, '/', -1) - 1) dir FROM v$logfile ORDER BY group#, member) WHERE ROWNUM <= 1;
PROMPT __ORATOP_S_ad
SELECT /*oratop*/ destination||CHR(31)||status FROM v$archive_dest WHERE dest_id = 1;
PROMPT __ORATOP_S_chk
SELECT /*oratop*/ COUNT(*) FROM dba_tablespaces;
EOF

startup_checks() {
  local k v major lh h
  command -v df >/dev/null 2>&1 || die "df not found"
  db_connect || die "cannot connect to the database: ${DB_ERR:-unknown error}"
  db_exec "$SQL_START" || die "startup query failed: ${DB_ERR:-?}"
  if [[ -n ${SECERR[info]:-} || -z ${SEC[info]:-} ]]; then
    die "cannot read V\$INSTANCE / V\$DATABASE (grant SELECT_CATALOG_ROLE to the account): ${SECERR[info]:-no rows}"
  fi
  IFS=$'\x1f' read -r INST_NAME SRV_VER SRV_HOST DBNAME DB_ROLE_NOW LOG_MODE IS_CDB CON_NAME SVC_NAME _ OPEN_MODE <<< "${SEC[info]}"
  major=${SRV_VER%%.*}
  is_uint "$major" || die "cannot parse the server version: $SRV_VER"
  SRV_MAJOR=$(( 10#$major ))
  (( SRV_MAJOR >= 19 )) || die "only Oracle Database 19c or newer is supported (version=$SRV_VER)"
  set_version_sql

  # Local DB check: the instance host must be this machine
  if [[ -r /proc/sys/kernel/hostname ]]; then read -r lh < /proc/sys/kernel/hostname; else lh=${HOSTNAME:-}; fi
  lh=${lh,,}; h=${SRV_HOST,,}
  [[ -n $lh && ( $lh == "$h" || ${lh%%.*} == "${h%%.*}" ) ]] || die "not a local database (the instance runs on host '${SRV_HOST}', this host is '${lh}')"

  while IFS=$'\x1f' read -r k v; do
    case $k in
      processes) is_uint "$v" && PROC_MAX=$v ;;
      db_recovery_file_dest) FSPATH[fra]=$v ;;
    esac
  done <<< "${SEC[par]:-}"
  [[ ${SEC[dfd]:-} == /* ]] && FSPATH[data]=${SEC[dfd]%%$'\n'*}
  [[ ${SEC[lfd]:-} == /* ]] && FSPATH[redo]=${SEC[lfd]%%$'\n'*}
  [[ -n ${FSPATH[fra]:-} && ${FSPATH[fra]} != /* ]] && FSPATH[fra]=""
  FSPATH[arch]=""
  ARCH_KIND=""
  if [[ $LOG_MODE != ARCHIVELOG ]]; then
    ARCH_KIND="off"
  else
    local dest=${SEC[ad]:-}; dest=${dest%%$'\x1f'*}
    if [[ $dest == /* ]]; then FSPATH[arch]=${dest%/}; ARCH_KIND="dir"
    else ARCH_KIND="fra"; fi
  fi

  # Warnings only (does not exit)
  if [[ -n ${SECERR[chk]:-} ]]; then
    STARTUP_WARNS+=("no access to DBA_ views: the Tables and Size views and the tablespace alerts need SELECT_CATALOG_ROLE")
  fi
  for k in data redo arch fra; do
    if [[ -n ${FSPATH[$k]:-} && ! -d ${FSPATH[$k]} ]]; then
      STARTUP_WARNS+=("cannot read the $k directory: ${FSPATH[$k]} (are you running as the oracle OS user?)")
    fi
  done
  CORES=$(nproc 2>/dev/null) || CORES=1
  is_uint "$CORES" || CORES=1
}

# -----------------------------------------------------------------------------
# Resident sqlplus connection (coproc)
# -----------------------------------------------------------------------------
db_disconnect() {
  if [[ -n $DB_PID ]]; then
    kill "$DB_PID" 2>/dev/null
    wait "$DB_PID" 2>/dev/null
  fi
  DB_IN=""; DB_OUT=""; DB_PID=""; CONNECTED=0
}

# Send a batch of SQL. Each section starts with "PROMPT __ORATOP_S_<name>" followed by exactly one statement.
# Reads until the __ORATOP_END__ marker and stores results in SEC[name] / SECERR[name]. Rows are single lines (fields joined by 0x1f in SQL).
db_exec() {
  local sql=$1 tmo=${2:-$QUERY_TIMEOUT} line cur="" deadline rem rc t
  DB_ERR=""; DB_LASTMSG=""
  [[ -n $DB_IN && -n $DB_OUT ]] || { DB_ERR="not connected"; return 1; }
  if ! printf '%s\nPROMPT __ORATOP_END__\n' "$sql" 2>/dev/null 1>&"$DB_IN"; then
    DB_ERR="write failed"; return 1
  fi
  now_ms; deadline=$(( NOW_MS + tmo * 1000 ))
  while :; do
    now_ms; rem=$(( deadline - NOW_MS ))
    if (( rem <= 0 )); then DB_ERR="timeout"; return 1; fi
    printf -v t '%d.%03d' $(( rem / 1000 )) $(( rem % 1000 ))
    if IFS= read -r -t "$t" -u "$DB_OUT" line; then
      line=${line%$'\r'}
      case $line in
        __ORATOP_END__) return 0 ;;
        __ORATOP_S_*) cur=${line#__ORATOP_S_}; SEC[$cur]=""; SECERR[$cur]=""; continue ;;
      esac
      # connection lost / instance gone: the client stays alive but every following statement fails -> give up right away
      case $line in ORA-03113*|ORA-03114*|ORA-03135*|ORA-01012*|ORA-01033*|ORA-01034*|ORA-00028*|ORA-12537*) DB_ERR=${line:0:80}; return 1 ;; esac
      case $line in "ERROR at line"*|Help:*|Warning:*|"") continue ;; esac
      if [[ -z $cur ]]; then
        case $line in SP2-*) [[ -n $DB_ERR ]] && continue ;; esac
        DB_ERR+="${DB_ERR:+ }$line"; continue
      fi
      case $line in
        ORA-*|SP2-*)
          if [[ -z ${SECERR[$cur]} ]]; then SECERR[$cur]=$line; SEC[$cur]=""; DB_LASTMSG=$line; fi
          continue ;;
      esac
      [[ -n ${SECERR[$cur]} ]] && continue
      SEC[$cur]+="${SEC[$cur]:+$'\n'}$line"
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
  coproc DBC { exec sqlplus "${DB_ARGS[@]}" 2>&1; }
  DB_IN=${DBC[1]:-}; DB_OUT=${DBC[0]:-}; DB_PID=${DBC_PID:-}
  if db_exec "$CONNECT_LINE
$SESSION_INIT
PROMPT __ORATOP_S_ping
SELECT /*oratop*/ 'ok' FROM dual;" 20 && [[ ${SEC[ping]:-} == ok ]]; then
    CONNECTED=1
    PREV=(); PREV_T=""
    set_alert db_conn 0 "db" "connected"
    return 0
  fi
  local why=${DB_ERR:-${SECERR[ping]:-connect failed}}
  db_disconnect
  DB_ERR=$why
  set_alert db_conn 2 "db DISCONNECTED" "${why:0:60}"
  return 1
}

# -----------------------------------------------------------------------------
# SQL. Every statement carries the comment /*oratop*/ so that TopSQL can hide oratop's own statements.
# Rows are built as one string with CHR(31) between the fields (sqlplus would pad separate columns).
# -----------------------------------------------------------------------------

# Per-cycle summary queries (instance wide; oratop's own session is excluded)
IFS= read -r -d '' SQL_STATUS <<'EOF' || true
PROMPT __ORATOP_S_now
SELECT /*oratop*/ TO_CHAR((CAST(SYS_EXTRACT_UTC(SYSTIMESTAMP) AS DATE) - DATE '1970-01-01') * 86400
       + TO_NUMBER(TO_CHAR(SYSTIMESTAMP, 'FF3')) / 1000, 'FM99999999999990.000')||CHR(31)||
       ROUND((SYSDATE - startup_time) * 86400)
FROM v$instance;
PROMPT __ORATOP_S_st
SELECT /*oratop*/ name||CHR(31)||value FROM v$sysstat WHERE name IN (
  'user commits', 'user rollbacks', 'execute count', 'parse count (hard)', 'session logical reads', 'physical reads cache',
  'physical read total bytes', 'physical write total bytes', 'physical read total IO requests',
  'physical write total IO requests', 'redo size', 'enqueue deadlocks', 'sorts (disk)', 'table scan rows gotten',
  'table fetch by rowid', 'db block changes');
PROMPT __ORATOP_S_tm
SELECT /*oratop*/ stat_name||CHR(31)||value FROM v$sys_time_model WHERE stat_name IN ('DB time', 'DB CPU');
PROMPT __ORATOP_S_ev2
SELECT /*oratop*/ event||CHR(31)||total_waits||CHR(31)||time_waited_micro FROM v$system_event
WHERE event IN ('db file sequential read', 'db file scattered read', 'log file sync');
PROMPT __ORATOP_S_sess
SELECT /*oratop*/ COUNT(*)||CHR(31)||
       COUNT(CASE WHEN s.status = 'ACTIVE' THEN 1 END)||CHR(31)||
       COUNT(CASE WHEN s.status <> 'ACTIVE' THEN 1 END)||CHR(31)||
       COUNT(CASE WHEN s.status <> 'ACTIVE' AND s.taddr IS NOT NULL THEN 1 END)||CHR(31)||
       COUNT(CASE WHEN s.blocking_session IS NOT NULL THEN 1 END)||CHR(31)||
       MAX(o.old)
FROM v$session s
CROSS JOIN (SELECT NVL(ROUND(MAX((SYSDATE - t.start_date) * 86400)), 0) old FROM v$transaction t JOIN v$session x ON x.taddr = t.addr
            WHERE x.type = 'USER' AND x.sid <> TO_NUMBER(SYS_CONTEXT('USERENV', 'SID'))) o
WHERE s.type = 'USER' AND s.sid <> TO_NUMBER(SYS_CONTEXT('USERENV', 'SID'));
PROMPT __ORATOP_S_lim
SELECT /*oratop*/ resource_name||CHR(31)||current_utilization||CHR(31)||TRIM(limit_value) FROM v$resource_limit
WHERE resource_name IN ('processes', 'sessions');
PROMPT __ORATOP_S_role
SELECT /*oratop*/ database_role||CHR(31)||open_mode FROM v$database;
PROMPT __ORATOP_S_fra
SELECT /*oratop*/ space_limit||CHR(31)||space_used||CHR(31)||space_reclaimable FROM v$recovery_file_dest;
PROMPT __ORATOP_S_arch
SELECT /*oratop*/ COUNT(*)||CHR(31)||COUNT(CASE WHEN archived = 'NO' AND status <> 'CURRENT' THEN 1 END) FROM v$log;
PROMPT __ORATOP_S_dest
SELECT /*oratop*/ d.dest_id||CHR(31)||d.target||CHR(31)||d.status||CHR(31)||NVL(d.db_unique_name, '-')||CHR(31)||
       NVL(SUBSTR(d.error, 1, 80), '')
FROM v$archive_dest d WHERE d.status <> 'INACTIVE' AND (d.target = 'STANDBY' OR d.status = 'ERROR') ORDER BY d.dest_id;
PROMPT __ORATOP_S_dgs
SELECT /*oratop*/ name||CHR(31)||value FROM v$dataguard_stats WHERE name IN ('transport lag', 'apply lag');
EOF

# Tablespace usage against the maximum size (autoextend included); queried every SLOW_PERIOD
IFS= read -r -d '' SQL_TBS <<'EOF' || true
PROMPT __ORATOP_S_tbs
SELECT /*oratop*/ m.tablespace_name||CHR(31)||(m.used_space * t.block_size)||CHR(31)||(m.tablespace_size * t.block_size)||CHR(31)||
       TO_CHAR(m.used_percent, 'FM990.00')||CHR(31)||t.contents
FROM dba_tablespace_usage_metrics m JOIN dba_tablespaces t ON t.tablespace_name = m.tablespace_name
ORDER BY m.used_percent DESC, m.tablespace_name;
EOF

# Non-cumulative wait events + DB CPU (Sessions view); used for the top-5 panel
IFS= read -r -d '' SQL_EVENTS <<'EOF' || true
PROMPT __ORATOP_S_vev
SELECT /*oratop*/ event||CHR(31)||total_waits||CHR(31)||time_waited_micro||CHR(31)||wait_class FROM v$system_event
WHERE wait_class <> 'Idle' AND time_waited_micro > 0
UNION ALL
SELECT 'DB CPU'||CHR(31)||0||CHR(31)||value||CHR(31)||'CPU' FROM v$sys_time_model WHERE stat_name = 'DB CPU';
EOF

# SQL text flattened to one line (whitespace/control characters -> space, non-ASCII -> ?)
SQL_FLAT="REGEXP_REPLACE(REGEXP_REPLACE(SUBSTR(q.sql_text, 1, 500), '[[:space:][:cntrl:]]+', ' '), '[^ -~]', '?')"

# Sort column names per view -> SNAMES
sort_names() {
  case $1 in
    1) SNAMES=(elapsed wait_time xact_age sid pga user) ;;
    3) SNAMES=(size rows mod_pct analyzed name) ;;
    5) SNAMES=(elapsed execs avg_time cpu gets reads) ;;
    *) SNAMES=() ;;
  esac
}

# Quote a value for a SQL string literal (without the surrounding quotes)
sql_esc() { R=${1//\'/\'\'}; R=${R//[[:cntrl:]]/}; }

# Owner condition on a column: -d schema, otherwise every schema that is not Oracle-maintained
owner_cond() {
  if [[ -n $DB_SCHEMA ]]; then
    sql_esc "$DB_SCHEMA"; OCOND="$1 = UPPER('$R')"
  else
    OCOND="$1 NOT IN (SELECT username FROM dba_users WHERE oracle_maintained = 'Y')"
  fi
}

# Sessions: user sessions with process, transaction and wait information. Idle sessions without a transaction are
# hidden unless SHOW_IDLE; background sessions are shown only with SHOW_BG.
sql_sessions() {
  local idle="AND (s.status = 'ACTIVE' OR s.taddr IS NOT NULL OR s.type = 'BACKGROUND')" bg="" flt="" f col name dir="DESC"
  (( SHOW_IDLE )) && idle=""
  (( SHOW_BG )) && bg="OR s.type = 'BACKGROUND'"
  sort_names 1; name=${SNAMES[${SORT_IDX[1]:-0}]}
  (( ${SORT_DESC[1]:-1} )) || dir="ASC"
  case $name in
    elapsed) col="s.last_call_et" ;;
    wait_time) col="CASE WHEN s.state = 'WAITING' AND s.wait_class <> 'Idle' THEN s.wait_time_micro END" ;;
    xact_age) col="(SYSDATE - t.start_date)" ;;
    pga) col="p.pga_used_mem" ;;
    user) col="s.username" ;;
    *) col="s.sid" ;;
  esac
  if [[ -n $FILTER ]]; then
    sql_esc "$FILTER"; f=$R
    flt="AND (INSTR(LOWER(s.username), LOWER('$f')) > 0 OR INSTR(LOWER(s.program), LOWER('$f')) > 0
         OR INSTR(LOWER(s.machine), LOWER('$f')) > 0 OR INSTR(LOWER(s.service_name), LOWER('$f')) > 0
         OR INSTR(LOWER(s.sql_id), LOWER('$f')) > 0 OR INSTR(LOWER(s.status), LOWER('$f')) > 0)"
  fi
  VIEW_SQL="PROMPT __ORATOP_S_vsess
WITH r AS (
  SELECT /*oratop*/ ROW_NUMBER() OVER (ORDER BY $col $dir NULLS LAST, s.sid) rn,
         s.sid sid, p.spid spid, NVL(s.username, 'B/G') usr, NVL(p.pname, s.program) prog,
         DECODE(s.server, 'DEDICATED', 'DED', 'SHARED', 'SHA', 'NONE', 'NON', 'PSEUDO', 'PSE', s.server) srv,
         s.service_name svc, NVL(p.pga_used_mem, 0) pga, s.sql_id sql_id, s.blocking_session blk,
         CASE WHEN s.status = 'ACTIVE' THEN
           DECODE(s.command, 0, '', 3, 'SEL', 2, 'INS', 6, 'UPD', 7, 'DEL', 189, 'MRG', 47, 'PLS', SUBSTR(c.command_name, 1, 3)) END opn,
         s.last_call_et et, ROUND((SYSDATE - t.start_date) * 86400) xact,
         CASE WHEN s.status = 'ACTIVE' THEN 'ACT' WHEN s.status = 'INACTIVE' AND s.taddr IS NOT NULL THEN 'ITX'
              WHEN s.status = 'INACTIVE' THEN 'INA' ELSE SUBSTR(s.status, 1, 3) END sta,
         CASE WHEN s.state = 'WAITING' THEN 'WAI' WHEN s.status = 'ACTIVE' THEN 'CPU' END ste,
         CASE WHEN s.state = 'WAITING' THEN s.wait_class END wclass,
         CASE WHEN s.state = 'WAITING' THEN s.event END event,
         CASE WHEN s.state = 'WAITING' THEN ROUND(s.wait_time_micro / 1000) END wt
  FROM v\$session s
  LEFT JOIN v\$process p ON p.addr = s.paddr
  LEFT JOIN v\$transaction t ON t.addr = s.taddr
  LEFT JOIN v\$sqlcommand c ON c.command_type = s.command
  WHERE s.sid <> TO_NUMBER(SYS_CONTEXT('USERENV', 'SID'))
    AND (s.type = 'USER' $bg)
    $idle
    $flt
)
SELECT /*oratop*/ r.sid||CHR(31)||r.spid||CHR(31)||r.usr||CHR(31)||r.prog||CHR(31)||r.srv||CHR(31)||r.svc||CHR(31)||r.pga||CHR(31)||
       r.sql_id||CHR(31)||r.blk||CHR(31)||r.opn||CHR(31)||r.et||CHR(31)||r.xact||CHR(31)||r.sta||CHR(31)||r.ste||CHR(31)||
       r.wclass||CHR(31)||r.event||CHR(31)||r.wt||CHR(31)||
       (SELECT $SQL_FLAT FROM v\$sqlstats q WHERE q.sql_id = r.sql_id AND ROWNUM = 1)
FROM r WHERE r.rn <= $(( ROWS + 5 )) ORDER BY r.rn;
$SQL_EVENTS"
}

# Blocking tree: starts from the sessions that block others but are not blocked, and follows the waiters.
# Second part: open transactions (oldest first) with their undo usage.
sql_locks() {
  VIEW_SQL="PROMPT __ORATOP_S_vlock
SELECT /*oratop*/ h.depth||CHR(31)||h.sid||CHR(31)||h.stl||CHR(31)||h.xact||CHR(31)||h.wsec||CHR(31)||h.event||CHR(31)||
       (SELECT o.owner||'.'||o.object_name FROM dba_objects o WHERE o.object_id = h.obj AND ROWNUM = 1)||CHR(31)||
       (SELECT $SQL_FLAT FROM v\$sqlstats q WHERE q.sql_id = h.sql_id AND ROWNUM = 1)
FROM (
  SELECT LEVEL - 1 depth, s.sid sid,
         CASE WHEN s.blocking_session IS NOT NULL THEN 'lock-wait' WHEN s.status = 'ACTIVE' THEN 'active'
              WHEN s.taddr IS NOT NULL THEN 'idle-tx' ELSE 'inactive' END stl,
         ROUND((SYSDATE - t.start_date) * 86400) xact,
         CASE WHEN s.blocking_session IS NOT NULL THEN ROUND(s.wait_time_micro / 1000000) END wsec,
         CASE WHEN s.blocking_session IS NOT NULL THEN s.event END event,
         CASE WHEN s.blocking_session IS NOT NULL AND s.row_wait_obj# > 0 THEN s.row_wait_obj# END obj,
         NVL(s.sql_id, s.prev_sql_id) sql_id,
         SYS_CONNECT_BY_PATH(LPAD(s.sid, 10, '0'), '/') path
  FROM v\$session s LEFT JOIN v\$transaction t ON t.addr = s.taddr
  START WITH s.blocking_session IS NULL AND EXISTS (SELECT 1 FROM v\$session b WHERE b.blocking_session = s.sid)
  CONNECT BY NOCYCLE PRIOR s.sid = s.blocking_session
  ORDER SIBLINGS BY s.sid
  FETCH FIRST $(( ROWS + 5 )) ROWS ONLY
) h ORDER BY h.path;
PROMPT __ORATOP_S_vtx
SELECT /*oratop*/ s.sid||CHR(31)||NVL(s.username, '-')||CHR(31)||
       CASE WHEN s.blocking_session IS NOT NULL THEN 'lock-wait' WHEN s.status = 'ACTIVE' THEN 'active' ELSE 'idle-tx' END||CHR(31)||
       ROUND((SYSDATE - t.start_date) * 86400)||CHR(31)||t.used_ublk||CHR(31)||t.used_urec||CHR(31)||NVL(s.program, '')
FROM v\$transaction t JOIN v\$session s ON s.taddr = t.addr
WHERE s.sid <> TO_NUMBER(SYS_CONTEXT('USERENV', 'SID'))
ORDER BY t.start_date FETCH FIRST 10 ROWS ONLY;
"
}

# Tables: size, optimizer statistics and the modifications since the last statistics gathering
sql_tables() {
  local flt="" f col name dir="DESC"
  sort_names 3; name=${SNAMES[${SORT_IDX[3]:-0}]}
  (( ${SORT_DESC[3]:-1} )) || dir="ASC"
  owner_cond "owner"
  case $name in
    rows) col="r.num_rows" ;;
    mod_pct) col="r.pct" ;;
    analyzed) col="r.age" ;;
    name) col="r.nm" ;;
    *) col="r.bytes" ;;
  esac
  if [[ -n $FILTER ]]; then
    sql_esc "$FILTER"; f=$R
    flt="WHERE INSTR(LOWER(t.owner||'.'||t.table_name), LOWER('$f')) > 0"
  fi
  VIEW_SQL="PROMPT __ORATOP_S_vtab
WITH s AS (
  SELECT /*oratop*/ owner, segment_name, SUM(bytes) bytes FROM dba_segments
  WHERE segment_type IN ('TABLE', 'TABLE PARTITION', 'TABLE SUBPARTITION') AND $OCOND
  GROUP BY owner, segment_name
), r AS (
  SELECT t.owner||'.'||t.table_name nm, t.num_rows num_rows, s.bytes bytes,
         NVL(m.inserts + m.updates + m.deletes, 0) mods,
         ROUND(100 * NVL(m.inserts + m.updates + m.deletes, 0) / NULLIF(t.num_rows, 0), 1) pct,
         ROUND((SYSDATE - t.last_analyzed) * 86400) age
  FROM s JOIN dba_tables t ON t.owner = s.owner AND t.table_name = s.segment_name
  LEFT JOIN dba_tab_modifications m ON m.table_owner = t.owner AND m.table_name = t.table_name AND m.partition_name IS NULL
  $flt
), o AS (
  SELECT r.*, ROW_NUMBER() OVER (ORDER BY $col $dir NULLS LAST, r.nm) rn FROM r
)
SELECT /*oratop*/ o.nm||CHR(31)||o.num_rows||CHR(31)||o.bytes||CHR(31)||o.mods||CHR(31)||TO_CHAR(o.pct, 'FM999990.0')||CHR(31)||o.age
FROM o WHERE o.rn <= $(( ROWS + 5 )) ORDER BY o.rn;
"
}

# Redo / Data Guard: redo groups, switch rate, archive destinations, Data Guard stats, recovery area
sql_repl() {
  VIEW_SQL="PROMPT __ORATOP_S_vdb
SELECT /*oratop*/ database_role||CHR(31)||open_mode||CHR(31)||protection_mode||CHR(31)||switchover_status||CHR(31)||log_mode||CHR(31)||
       force_logging||CHR(31)||flashback_on FROM v\$database;
PROMPT __ORATOP_S_vlog
SELECT /*oratop*/ l.group#||CHR(31)||l.thread#||CHR(31)||l.sequence#||CHR(31)||l.bytes||CHR(31)||l.members||CHR(31)||l.status||CHR(31)||
       l.archived||CHR(31)||(SELECT MIN(f.member) FROM v\$logfile f WHERE f.group# = l.group#)
FROM v\$log l ORDER BY l.thread#, l.group#;
PROMPT __ORATOP_S_vsw
SELECT /*oratop*/ COUNT(CASE WHEN first_time > SYSDATE - 1 / 24 THEN 1 END)||CHR(31)||COUNT(*) FROM v\$log_history WHERE first_time > SYSDATE - 1;
PROMPT __ORATOP_S_vdest
SELECT /*oratop*/ d.dest_id||CHR(31)||d.target||CHR(31)||d.status||CHR(31)||NVL(d.db_unique_name, '-')||CHR(31)||
       NVL(d.destination, '-')||CHR(31)||NVL(SUBSTR(d.error, 1, 80), '')||CHR(31)||s.archived_seq#||CHR(31)||s.applied_seq#||CHR(31)||
       NVL(s.gap_status, '-')
FROM v\$archive_dest d JOIN v\$archive_dest_status s ON s.dest_id = d.dest_id
WHERE d.status <> 'INACTIVE' ORDER BY d.dest_id;
PROMPT __ORATOP_S_vdg
SELECT /*oratop*/ name||CHR(31)||value||CHR(31)||NVL(time_computed, '')||CHR(31)||NVL(datum_time, '') FROM v\$dataguard_stats ORDER BY name;
PROMPT __ORATOP_S_vdgp
SELECT /*oratop*/ name||CHR(31)||role||CHR(31)||action||CHR(31)||thread#||CHR(31)||sequence#||CHR(31)||block# FROM v\$dataguard_process
WHERE action <> 'IDLE' ORDER BY name;
PROMPT __ORATOP_S_vfra
SELECT /*oratop*/ file_type||CHR(31)||percent_space_used||CHR(31)||percent_space_reclaimable||CHR(31)||number_of_files
FROM v\$recovery_area_usage WHERE percent_space_used > 0 OR number_of_files > 0 ORDER BY percent_space_used DESC;
"
}

# TopSQL: snapshot of the cumulative SQL statistics (v\$sqlstats). Query text is fetched separately, only for the top rows.
sql_topsql() {
  VIEW_SQL="PROMPT __ORATOP_S_vtst
SELECT /*oratop*/ TO_CHAR((CAST(SYS_EXTRACT_UTC(SYSTIMESTAMP) AS DATE) - DATE '1970-01-01') * 86400
       + TO_NUMBER(TO_CHAR(SYSTIMESTAMP, 'FF3')) / 1000, 'FM99999999999990.000') FROM dual;
PROMPT __ORATOP_S_vts
SELECT /*oratop*/ sql_id||CHR(31)||executions||CHR(31)||TO_CHAR(elapsed_time / 1000, 'FM99999999999990.000')||CHR(31)||
       TO_CHAR(cpu_time / 1000, 'FM99999999999990.000')||CHR(31)||buffer_gets||CHR(31)||disk_reads||CHR(31)||rows_processed
FROM v\$sqlstats WHERE INSTR(sql_text, '/*oratop*/') = 0 ORDER BY elapsed_time DESC FETCH FIRST 5000 ROWS ONLY;
"
}

# Size/Disk: scans of the segment catalog, so it is queried at most once every SLOW_PERIOD seconds
sql_size() {
  VIEW_SQL=""
  if (( NOW_S - SIZE_LAST < SLOW_PERIOD )) && [[ -n ${SEC[vsz1]:-} ]]; then return 0; fi
  owner_cond "owner"
  VIEW_SQL="PROMPT __ORATOP_S_vsz1
SELECT /*oratop*/ (SELECT NVL(SUM(bytes), 0) FROM v\$datafile)||CHR(31)||(SELECT NVL(SUM(bytes), 0) FROM v\$tempfile)||CHR(31)||
       (SELECT NVL(SUM(bytes * members), 0) FROM v\$log) FROM dual;
PROMPT __ORATOP_S_vsz2
SELECT /*oratop*/ owner||CHR(31)||COUNT(*)||CHR(31)||SUM(bytes) FROM dba_segments WHERE $OCOND
GROUP BY owner ORDER BY SUM(bytes) DESC, owner FETCH FIRST 10 ROWS ONLY;
PROMPT __ORATOP_S_vsz3
SELECT /*oratop*/ owner||'.'||segment_name||CHR(31)||segment_type||CHR(31)||SUM(bytes) FROM dba_segments WHERE $OCOND
GROUP BY owner, segment_name, segment_type ORDER BY SUM(bytes) DESC, 1 FETCH FIRST 10 ROWS ONLY;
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
  local sql=$SQL_STATUS
  now_ms
  GOT_SLOW=0
  if (( NOW_S - LAST_SLOW >= SLOW_PERIOD )); then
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
  ts_reset; ev_reset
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
  local k val d r input="" a b rdw=0 rdt=0 lfw=0 lft=0 got_rd=0 got_lf=0 v
  CUR=(); CUR_T=""
  UPTIME=""; AAS=""; AAS_CPU=""

  if sec_ok now; then
    IFS=$'\x1f' read -r CUR_T UPTIME <<< "${SEC[now]}"
    is_num "$CUR_T" || CUR_T=""
    is_uint "$UPTIME" || UPTIME=""
  fi
  for k in st tm; do
    sec_ok "$k" || continue
    while IFS=$'\x1f' read -r a val; do
      [[ -n $a ]] || continue
      is_uint "$val" || continue
      [[ -n ${STMAP[$a]:-} ]] && CUR[${STMAP[$a]}]=$val
    done <<< "${SEC[$k]}"
  done
  if sec_ok ev2; then
    while IFS=$'\x1f' read -r k a b; do
      is_uint "$a" || continue
      is_uint "$b" || continue
      case $k in
        'db file sequential read'|'db file scattered read') rdw=$(( rdw + a )); rdt=$(( rdt + b )); got_rd=1 ;;
        'log file sync') lfw=$a; lft=$b; got_lf=1 ;;
      esac
    done <<< "${SEC[ev2]}"
    if (( got_rd )); then CUR[rd_w]=$rdw; CUR[rd_t]=$rdt; fi
    if (( got_lf )); then CUR[lfs_w]=$lfw; CUR[lfs_t]=$lft; fi
  fi

  S_TOT=""; S_ACT=""; S_INA=""; S_ITX=""; S_BLK=""; S_OLD=""
  if sec_ok sess; then
    IFS=$'\x1f' read -r S_TOT S_ACT S_INA S_ITX S_BLK S_OLD <<< "${SEC[sess]}"
  fi
  PROC_CUR=""
  if sec_ok lim; then
    while IFS=$'\x1f' read -r k a b; do
      case $k in
        processes) is_uint "$a" && PROC_CUR=$a; is_uint "$b" && PROC_MAX=$b ;;
      esac
    done <<< "${SEC[lim]}"
  fi
  if sec_ok role; then IFS=$'\x1f' read -r DB_ROLE_NOW OPEN_MODE <<< "${SEC[role]}"; fi
  FRA_LIMIT=""; FRA_USED=""; FRA_RECL=""; FRA_PCT=""
  if sec_ok fra; then
    IFS=$'\x1f' read -r FRA_LIMIT FRA_USED FRA_RECL <<< "${SEC[fra]}"
    if is_uint "$FRA_LIMIT" && is_uint "$FRA_USED" && is_uint "$FRA_RECL" && (( FRA_LIMIT > 0 )); then
      v=$(( FRA_USED - FRA_RECL )); (( v < 0 )) && v=0
      FRA_PCT=$(( 100 * v / FRA_LIMIT ))
    fi
  fi
  ARCH_PEND=""
  if [[ $LOG_MODE == ARCHIVELOG ]] && sec_ok arch; then IFS=$'\x1f' read -r _ ARCH_PEND <<< "${SEC[arch]}"; fi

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

  # Average active sessions = DB time per second (microseconds / 1e6), shown as x100
  if is_num "${RATE[dbtime]:-}"; then
    v=${RATE[dbtime]%%.*}; AAS=$(( v / 10000 ))
  fi
  if is_num "${RATE[dbcpu]:-}"; then
    v=${RATE[dbcpu]%%.*}; AAS_CPU=$(( v / 10000 ))
  fi

  (( GOT_SLOW )) && calc_tablespaces
  calc_db_alerts
  calc_repl
}

calc_db_alerts() {
  local pct
  # processes / PROCESSES parameter (includes background processes and oratop's own server process)
  if is_uint "$PROC_CUR" && is_uint "$PROC_MAX" && (( PROC_MAX > 0 )); then
    pct=$(( 100 * PROC_CUR / PROC_MAX ))
    level_of "$pct" "$CONN_WARN" "$CONN_CRIT"; set_alert conn "$LV" "processes" "${pct}%"
  fi
  if is_uint "$S_ITX"; then
    level_of "$S_ITX" "$IDLETX_WARN" ""; set_alert idle_tx "$LV" "idle-in-tx" "$S_ITX"
  fi
  if is_uint "$S_OLD"; then
    level_of "$S_OLD" "$XACT_AGE_WARN" "$XACT_AGE_CRIT"; fmt_hms "$S_OLD"
    set_alert xact_age "$LV" "oldest xact" "$R"
  fi
  if is_uint "$S_BLK"; then
    level_of "$S_BLK" 1 ""; set_alert blocked "$LV" "blocked sessions" "$S_BLK"
  fi
  if is_uint "$AAS"; then
    if (( AAS > CORES * 100 )); then LV=1; else LV=0; fi
    fmt_centi "$AAS"; set_alert aas "$LV" "active sessions" "$R/${CORES}c"
  fi
  if is_uint "$ARCH_PEND"; then
    level_of "$ARCH_PEND" "$ARCH_PEND_WARN" "$ARCH_PEND_CRIT"; set_alert arch_pend "$LV" "redo not archived" "$ARCH_PEND"
  fi
  if is_uint "$FRA_PCT"; then
    level_of "$FRA_PCT" "$FRA_WARN" "$FRA_CRIT"; set_alert fra_quota "$LV" "fra quota" "${FRA_PCT}%"
  fi
}

# Data Guard interval text "+DD HH:MM:SS" -> seconds in R (empty when not available)
dg_secs() {
  R=""
  if [[ ${1:-} =~ ^[+-]?([0-9]+)\ ([0-9]+):([0-9]+):([0-9]+) ]]; then
    R=$(( 10#${BASH_REMATCH[1]} * 86400 + 10#${BASH_REMATCH[2]} * 3600 + 10#${BASH_REMATCH[3]} * 60 + 10#${BASH_REMATCH[4]} ))
  fi
}

# Repl line: standby side from V$DATAGUARD_STATS, primary side from the archive destinations that target a standby
calc_repl() {
  local k v id st un txt="" n=0 shown=0 worst=0 lvl tl="" al="" a b
  REPL_TXT="none"
  if [[ $DB_ROLE_NOW == *STANDBY* ]]; then
    while IFS=$'\x1f' read -r k v; do
      case $k in 'transport lag') tl=$v ;; 'apply lag') al=$v ;; esac
    done <<< "${SEC[dgs]:-}"
    dg_secs "$al"; a=$R; dg_secs "$tl"; b=$R
    if [[ -n $a ]]; then fmt_lag "$a"; txt="apply lag $R"; else txt="apply lag n/a"; fi
    if [[ -n $b ]]; then fmt_lag "$b"; txt+="  transport lag $R"; fi
    if [[ -n $a ]]; then
      level_of "$a" "$REPL_LAG_WARN" "$REPL_LAG_CRIT"
      case $LV in 1) txt+="!" ;; 2) txt+="!!" ;; esac
      set_alert repl_lag "$LV" "apply lag" "$txt"
    fi
    REPL_TXT="standby (${OPEN_MODE,,})  $txt"
    return 0
  fi
  if sec_ok dest; then
    while IFS=$'\x1f' read -r id _ st un _; do
      [[ -n $id ]] || continue
      n=$(( n + 1 ))
      lvl=0
      case $st in VALID) ;; ERROR) lvl=2 ;; *) lvl=1 ;; esac
      (( lvl > worst )) && worst=$lvl
      if (( shown < 3 )); then
        case $lvl in 1) M="!" ;; 2) M="!!" ;; *) M="" ;; esac
        [[ $un == "-" || $un == NONE ]] && un="dest$id"
        txt+="${txt:+   }$un $st${M}"
        shown=$(( shown + 1 ))
      fi
    done <<< "${SEC[dest]}"
    if (( n > 0 )); then
      REPL_TXT="primary -> $txt"
      (( n > shown )) && REPL_TXT+=" +$(( n - shown )) more"
    fi
    set_alert dg_dest "$worst" "archive dest" "${txt:-ok}"
  elif [[ -n ${SECERR[dest]:-} ]]; then
    REPL_TXT="n/a (${SECERR[dest]:0:60})"
  else
    set_alert dg_dest 0 "archive dest" "ok"
  fi
}

# Tablespace usage (from SQL_TBS, every SLOW_PERIOD seconds). UNDO tablespaces are shown but not alerted (they stay full by design).
calc_tablespaces() {
  local name used tot pct ty ip san
  TBS_NAMES=()
  sec_ok tbs || return 0
  while IFS=$'\x1f' read -r name used tot pct ty; do
    [[ -n $name ]] || continue
    TBS_NAMES+=("$name"); TBS_USED[$name]=$used; TBS_TOT[$name]=$tot; TBS_PCT[$name]=$pct; TBS_TYPE[$name]=$ty; TBS_MARK[$name]=""
    ip=${pct%%.*}
    is_uint "$ip" || continue
    [[ $ty == UNDO ]] && continue
    level_of "$ip" "$TBS_WARN" "$TBS_CRIT"
    case $LV in 1) TBS_MARK[$name]="!" ;; 2) TBS_MARK[$name]="!!" ;; esac
    san=${name//[^A-Za-z0-9_]/_}
    set_alert "tbs_${san}" "$LV" "tablespace $name" "${pct}%"
  done <<< "${SEC[tbs]}"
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

}
declare -A FS_RATE_H FS_ETA_H FS_ETA_T
ETA_TXT=""

# Processing right after a view query (wait events, TopSQL delta, Size query time)
post_view() {
  case $VIEW in
    1) ev_calc ;;
    5) ts_calc; ts_prepare ;;
    6) [[ -n $VIEW_SQL ]] && SIZE_LAST=$NOW_S ;;
  esac
  return 0
}

ev_reset() { EV_PREV=""; EV_PREV_T=""; EV_TOP=""; EV_READY=0; EV_SPAN=0; }

# awk: wait event snapshots -> the top rows by time. Input fields: name waits time_us class. mode C = cumulative, I = interval
# (current - previous snapshot). Output: time_us name waits time_us pct class
# shellcheck disable=SC2016
AWK_EV='
BEGIN { FS = "\037" }
NR == FNR { if ($1 == "#" || $1 == "") next; pw[$1] = $2; pt[$1] = $3; next }
$1 == "" { next }
{
  n = $1; w = $2; t = $3
  if (mode == "I") {
    if (n in pw) { w -= pw[n]; t -= pt[n] }
    if (w < 0 || t < 0) next
  }
  if (t <= 0) next
  c++; nm[c] = n; W[c] = w; T[c] = t; CL[c] = $4; tot += t
}
END {
  for (i = 1; i <= c; i++) printf "%.0f\037%s\037%.0f\037%.0f\037%.1f\037%s\n", T[i], nm[i], W[i], T[i], 100 * T[i] / tot, CL[i]
}'

# Top 5 wait events (DB CPU included). The previous snapshot is only replaced during a refresh cycle.
ev_calc() {
  local cur=${SEC[vev]:-}
  EV_TOP=""
  if [[ -n ${SECERR[vev]:-} || -z $cur ]]; then return 0; fi
  if [[ $EV_MODE == I ]]; then
    if [[ -n $EV_PREV_T ]]; then
      EV_TOP=$(LC_ALL=C awk -v mode=I "$AWK_EV" <(printf '#\n%s\n' "$EV_PREV") <(printf '%s\n' "$cur") \
        | LC_ALL=C sort -t "$US" -k1,1nr | head -n 5 | cut -d "$US" -f2-)
      EV_SPAN=$(( NOW_S - EV_PREV_T )); EV_READY=1
    fi
  else
    EV_TOP=$(LC_ALL=C awk -v mode=C "$AWK_EV" <(printf '#\n') <(printf '%s\n' "$cur") \
      | LC_ALL=C sort -t "$US" -k1,1nr | head -n 5 | cut -d "$US" -f2-)
    EV_READY=1
  fi
  if (( IN_CYCLE )) || [[ -z $EV_PREV_T ]]; then EV_PREV=$cur; EV_PREV_T=$NOW_S; fi
}

# Pick the top N rows for the sort key and fetch only the query texts we do not know yet
ts_prepare() {
  local name ord="-gr" n q rest list="" sql
  TS_TOP=""
  [[ -n $TS_DELTA ]] || return 0
  sort_names 5; name=${SNAMES[${SORT_IDX[5]:-0}]}
  (( ${SORT_DESC[5]:-1} )) || ord="-g"
  n=$(( ROWS > 60 ? 60 : ROWS ))
  (( ${#QTEXT[@]} > 3000 )) && QTEXT=()
  TS_TOP=$(LC_ALL=C awk -F"$US" -v mode="$name" "$AWK_TSKEY" <<< "$TS_DELTA" \
    | LC_ALL=C sort -t "$US" "$ord" -k1,1 | head -n "$n" | cut -d "$US" -f2-)
  while IFS=$US read -r q rest; do
    [[ $q =~ ^[0-9a-z]{13}$ ]] || continue
    [[ -n ${QTEXT[$q]+x} ]] && continue
    list+="${list:+,}'$q'"
  done <<< "$TS_TOP"
  [[ -n $list ]] || return 0
  sql="PROMPT __ORATOP_S_vtq
SELECT /*oratop*/ q.sql_id||CHR(31)||$SQL_FLAT FROM v\$sqlstats q WHERE q.sql_id IN ($list);
"
  if ! db_exec "$sql"; then on_db_failure; return 0; fi
  while IFS=$US read -r q rest; do
    [[ -n $q ]] && QTEXT[$q]=$rest
  done <<< "${SEC[vtq]:-}"
  # mark keys whose text was never found so they are not queried again and again
  while IFS=$US read -r q rest; do
    [[ $q =~ ^[0-9a-z]{13}$ ]] || continue
    [[ -n ${QTEXT[$q]+x} ]] || QTEXT[$q]="(text unavailable)"
  done <<< "$TS_TOP"
}

ts_reset() { TS_PREV=""; TS_PREV_T=""; TS_DELTA=""; TS_TOP=""; TS_READY=0; TS_SPAN=0; }

# awk: previous/current snapshot -> interval delta per sql_id (statements whose executions or time changed).
# Fields: sql_id executions elapsed_ms cpu_ms buffer_gets disk_reads rows. Aged-out statements (decreases) are skipped.
# shellcheck disable=SC2016
AWK_TSDELTA='
NR == FNR { if ($1 == "#" || $1 == "") next; pe[$1] = $2; pt[$1] = $3; pc[$1] = $4; pg[$1] = $5; pr[$1] = $6; pw[$1] = $7; next }
$1 == "" { next }
{
  k = $1
  if (k in pe) { de = $2 - pe[k]; dt = $3 - pt[k]; dc = $4 - pc[k]; dg = $5 - pg[k]; dr = $6 - pr[k]; dw = $7 - pw[k] }
  else { de = $2; dt = $3; dc = $4; dg = $5; dr = $6; dw = $7 }
  if (de < 0 || dt < 0) next
  if (de == 0 && dt == 0 && dg == 0) next
  printf "%s\037%.0f\037%.3f\037%.3f\037%.0f\037%.0f\037%.0f\n", k, de, dt, dc, dg, dr, dw
}'
# shellcheck disable=SC2016
AWK_TSKEY='{
  if (mode == "execs") v = $2; else if (mode == "avg_time") v = ($2 > 0 ? $3 / $2 : 0)
  else if (mode == "cpu") v = $4; else if (mode == "gets") v = $5; else if (mode == "reads") v = $6; else v = $3
  printf "%.6f\037%s\n", v, $0
}'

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
  local up="" d h m s now flags="" host=${HOSTNAME:-localhost} where role="primary"
  host=${host%%.*}
  if is_uint "$UPTIME"; then
    d=$(( UPTIME / 86400 )); h=$(( UPTIME % 86400 / 3600 )); m=$(( UPTIME % 3600 / 60 )); s=$(( UPTIME % 60 ))
    if (( d > 0 )); then printf -v up 'up %dd %02d:%02d' "$d" "$h" "$m"; else printf -v up 'up %02d:%02d:%02d' "$h" "$m" "$s"; fi
  fi
  printf -v now '%(%H:%M:%S)T' -1
  [[ $DB_ROLE_NOW == *STANDBY* ]] && role="standby"
  (( CONNECTED )) || flags+="  DISCONNECTED"
  (( PAUSED )) && flags+="  PAUSED"
  (( LOG_ERR )) && flags+="  LOG ERR"
  where="${host}  ${INST_NAME}"
  [[ $IS_CDB == YES && -n $CON_NAME ]] && where+="/${CON_NAME}"
  [[ -n $DB_SCHEMA ]] && where+="  schema ${DB_SCHEMA^^}"
  # status flags go before READ-ONLY so they stay visible on narrow terminals
  fl "oratop  ${where}  Oracle ${SRV_VER:-?} (${role})  ${up}   ${now}   [${INTERVAL}s]${flags}  READ-ONLY" "$C_BOLD"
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
  if [[ -n ${FSSAME[$k]:-} ]]; then LINE_ITEM="$name (=${FSSAME[$k]})"; return 0; fi
  s="$name ${FSM[$k]} ${FSP[$k]}%${MK[${k}_fs]:-}"
  fmt_bytes "${FSU[$k]}"; a=$R; fmt_bytes "$(( FSU[$k] + FSA[$k] ))"; b=$R
  [[ ${a: -1} == "${b: -1}" ]] && a=${a%?}
  s+=" $a/$b"
  if [[ -n ${FS_RATE_H[$k]:-} ]]; then
    local soon=0
    [[ -n ${FS_ETA_H[$k]:-} ]] && (( FS_ETA_H[$k] < FS_ETA_WARN )) && soon=1
    # growth rate is only shown when the filesystem is full within 24h (saves width)
    if (( soon )); then fmt_bytes "${FS_RATE_H[$k]}"; s+=" +$R/h full ${FS_ETA_T[$k]}${MK[${k}_eta]:-}"; fi
  fi
  LINE_ITEM=$s
}

line_disk() {
  local s="Disk : "
  disk_item data data; s+="$LINE_ITEM"
  disk_item redo redo; s+="   $LINE_ITEM"
  case $ARCH_KIND in
    off) s+="   arch off (noarchivelog)" ;;
    fra) s+="   arch (in fra)" ;;
    *)   disk_item arch arch; s+="   $LINE_ITEM" ;;
  esac
  if is_uint "$ARCH_PEND"; then s+=" pending ${ARCH_PEND}${MK[arch_pend]:-}"; fi
  if [[ -n ${FSPATH[fra]:-} ]]; then
    disk_item fra fra; s+="   $LINE_ITEM"
    if is_uint "$FRA_PCT"; then s+=" quota ${FRA_PCT}%${MK[fra_quota]:-}"; fi
  elif is_uint "$FRA_PCT"; then
    s+="   fra quota ${FRA_PCT}%${MK[fra_quota]:-}"
  fi
  LINE=$s
}

line_sess() {
  local s="Sess : " pct=""
  if is_uint "$S_TOT"; then
    s+="user $S_TOT"
    if is_uint "$PROC_CUR" && is_uint "$PROC_MAX" && (( PROC_MAX > 0 )); then
      pct=$(( 100 * PROC_CUR / PROC_MAX ))
      s+="  proc $PROC_CUR/$PROC_MAX ${pct}%${MK[conn]:-}"
    fi
    s+="  act $S_ACT  inact $S_INA  idle-tx ${S_ITX}${MK[idle_tx]:-}  blocked ${S_BLK}${MK[blocked]:-}"
    fmt_hms "$S_OLD"; s+="  oldest xact ${R}${MK[xact_age]:-}"
  else
    s+="--"
  fi
  LINE=$s
}

line_xact() {
  local s="Xact : "
  if is_uint "$AAS"; then
    fmt_centi "$AAS"; s+="aas $R${MK[aas]:-}"
    if is_uint "$AAS_CPU"; then fmt_centi "$AAS_CPU"; s+=" (cpu $R)"; fi
  else
    s+="aas --"
  fi
  fmt_rate_cnt commit; s+="  commit $R"
  fmt_rate_cnt rollback; s+="  rollback $R"
  fmt_rate_cnt exec; s+="  exec $R"
  fmt_rate_cnt hparse; s+="  hard-parse $R"
  fmt_cnt "${DELTA[deadlocks]:---}"; s+="  deadlock $R"
  fmt_rate_cnt sort_disk; s+="  sort-disk $R"
  LINE=$s
}

line_rows() {
  local s="Rows : "
  fmt_rate_cnt bp_req; s+="logical-read $R"
  fmt_rate_cnt bp_reads; s+="  phys-read $R"
  fmt_rate_cnt scan_rows; s+="  scan $R"
  fmt_rate_cnt rowid_fetch; s+="  rowid $R"
  fmt_rate_cnt blk_chg; s+="  blk-chg $R"
  LINE=$s
}

line_io() {
  local s="I/O  : " hit=${RATE[hit_pct]:---} cv
  [[ $hit == "--" ]] || hit="${hit}%"
  s+="hit $hit"
  fmt_rate_bytes rd_bytes; s+="  read $R"
  fmt_rate_cnt rd_iops; s+=" ${R%/s} iops"
  if is_uint "${DELTA[rd_w]:-}" && is_uint "${DELTA[rd_t]:-}" && (( DELTA[rd_w] > 0 )); then
    cv=$(( DELTA[rd_t] / (DELTA[rd_w] * 10) )); fmt_centi "$cv"; s+=" avg ${R}ms"
  fi
  fmt_rate_bytes wr_bytes; s+="  write $R"
  fmt_rate_cnt wr_iops; s+=" ${R%/s} iops"
  fmt_rate_bytes redo; s+="  redo $R"
  if is_uint "${DELTA[lfs_w]:-}" && is_uint "${DELTA[lfs_t]:-}" && (( DELTA[lfs_w] > 0 )); then
    cv=$(( DELTA[lfs_t] / (DELTA[lfs_w] * 10) )); fmt_centi "$cv"; s+="  log-sync ${R}ms"
  fi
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
  local names=("Sessions" "Locks" "Tables" "Redo/DG" "TopSQL" "Size/Disk") i s="--" tail pad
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



# wait time in ms -> 394ms / 1.6s / 12s / 3m / 2h / 5d
fmt_wt() {
  local ms=${1:-}
  if ! is_uint "$ms"; then R=""; return 0; fi
  ms=$(( 10#$ms ))
  if (( ms < 1000 )); then R="${ms}ms"
  elif (( ms < 10000 )); then R="$(( ms / 1000 )).$(( ms % 1000 / 100 ))s"
  elif (( ms < 60000 )); then R="$(( ms / 1000 ))s"
  elif (( ms < 3600000 )); then R="$(( ms / 60000 ))m"
  elif (( ms < 86400000 )); then R="$(( ms / 3600000 ))h"
  else R="$(( ms / 86400000 ))d"
  fi
}

# centiseconds -> 12.34 up to 99.99, plain integer seconds from 100 s
fmt_secs_c() {
  local cv=${1:-0}
  if (( cv >= 10000 )); then R=$(( cv / 100 )); else fmt_centi "$cv"; fi
}

# Top 5 wait events panel (6 lines). (C) = cumulative since startup, (I) = interval since the last refresh cycle
render_events() {
  local name w us pct cls nw hdr rows=0 cv avgc
  hdr="EVENT (C)"; [[ $EV_MODE == I ]] && hdr="EVENT (I ${EV_SPAN}s)"
  nw=$(( RW - 56 )); (( nw < 24 )) && nw=24; (( nw > 48 )) && nw=48
  CW=("$nw" 12 10 9 5 14); CA=(l r r r r r)
  CV=("$hdr" "TOTAL WAITS" "TIME(s)" "AVG_MS" "PCT" "WAIT_CLASS"); fmt_cells
  fln "$R" "$C_REV" || return 0
  if [[ -n ${SECERR[vev]:-} ]]; then
    fln "  n/a: ${SECERR[vev]:0:$(( RW - 10 ))}"; rows=1
  elif (( CONNECTED )) && (( ! EV_READY )); then
    fln "  collecting baseline... the first interval appears after the next refresh"; rows=1
  elif [[ -n $EV_TOP ]]; then
    while IFS=$'\x1f' read -r name w us pct cls; do
      [[ -n $name ]] || continue
      cv=$(( us / 10000 )); fmt_secs_c "$cv"; local c2=$R c1="" c3=""
      if (( w > 0 )); then
        c1=$w
        avgc=$(( us / (w * 10) )); fmt_centi "$avgc"; c3=$R
      fi
      CV=("$name" "$c1" "$c2" "$c3" "${pct%.0}" "$cls"); fmt_cells
      fln "$R" || return 0
      rows=$(( rows + 1 ))
    done <<< "$EV_TOP"
  fi
  while (( rows < 5 )); do fln "" || return 0; rows=$(( rows + 1 )); done
}

# Sessions: the top wait events panel on top, then the session list. Columns that do not fit are dropped (lowest priority first)
render_sessions() {
  LEFT=$1
  (( LEFT >= 14 )) && render_events
  local -a nm=(SID SPID USERNAME PROGRAM SRV SERVICE PGA SQLID BLKBY OPN E/T XACT STA STE WAIT_CLASS EVENT W/T)
  local -a wd=(6 7 12 14 3 10 6 13 6 3 8 8 3 3 11 24 6)
  local -a al=(r r l l l l r l r l r r l l l l r)
  local -a on=(1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1)
  local -a drop=(4 5 13 6 1 14 3 9 11)
  local -a idx=()
  local i total di=0 qw ew
  while :; do
    total=0
    for i in "${!wd[@]}"; do (( on[i] )) && total=$(( total + wd[i] + 1 )); done
    (( total + 20 <= RW )) && break
    (( di < ${#drop[@]} )) || break
    on[drop[di]]=0; di=$(( di + 1 ))
  done
  if (( total + 40 < RW )); then ew=$(( RW - total - 30 )); (( ew > 16 )) && ew=16; wd[15]=$(( wd[15] + ew )); total=$(( total + ew )); fi
  if (( total > RW )); then ew=$(( wd[15] - (total - RW) )); (( ew < 8 )) && ew=8; wd[15]=$ew; total=$(( total - 24 + ew )); fi
  CW=(); CA=(); CV=()
  for i in "${!wd[@]}"; do
    (( on[i] )) || continue
    idx+=("$i"); CW+=("${wd[i]}"); CA+=("${al[i]}"); CV+=("${nm[i]}")
  done
  qw=$(( RW - total ))
  fmt_cells
  if (( qw >= 12 )); then fln "${R}QUERY" "$C_BOLD"; else fln "$R" "$C_BOLD"; fi
  view_empty vsess "(no sessions)" && return 0

  local line
  local -a f
  while IFS= read -r line; do
    [[ -n $line ]] || continue
    IFS=$'\x1f' read -r -a f <<< "$line"
    [[ -n ${f[0]:-} ]] || continue
    CV=()
    for i in "${idx[@]}"; do
      case $i in
        6) fmt_bytes "${f[6]:-}"; CV+=("$R") ;;
        8) CV+=("${f[8]:--}") ;;
        10|11) fmt_dur "${f[$i]:-}"; [[ $R == "-" && $i == 11 ]] && R=""; CV+=("$R") ;;
        16) fmt_wt "${f[16]:-}"; CV+=("$R") ;;
        *) CV+=("${f[$i]:-}") ;;
      esac
    done
    fmt_cells
    if (( qw >= 12 )); then fln "${R}${f[17]:-}" || break; else fln "$R" || break; fi
  done <<< "${SEC[vsess]}"
}

# Locks: tree ordered blocker -> waiter, then the open transactions
render_locks() {
  LEFT=$1
  local depth sid st xs ws ev obj qry ind pidtxt xf qw fixed=0 i
  CW=(14 10 8 7 30 26); CA=(l l r r l l)
  for i in "${CW[@]}"; do fixed=$(( fixed + i + 1 )); done
  qw=$(( RW - fixed )); (( qw < 10 )) && qw=10
  CV=(SID STATE XACT WAIT EVENT OBJECT); fmt_cells; fln "${R}QUERY" "$C_BOLD"
  if ! view_empty vlock "(no sessions are blocked)"; then
    while IFS=$'\x1f' read -r depth sid st xs ws ev obj qry; do
      [[ -n $sid ]] || continue
      is_uint "$depth" || continue
      ind=""
      if (( depth > 0 )); then printf -v ind '%*s' $(( (depth - 1) * 2 )) ''; ind+="+- "; fi
      pidtxt="$ind$sid"
      fmt_dur "$xs"; xf=$R; [[ $xf == "-" ]] && xf=""
      fmt_dur "$ws"; [[ $R == "-" ]] && R=""
      CV=("$pidtxt" "$st" "$xf" "$R" "$ev" "$obj"); fmt_cells
      fln "${R}${qry:0:qw}" || return 0
    done <<< "${SEC[vlock]}"
  fi
  fln "Open transactions (oldest first)" "$C_BOLD" || return 0
  if [[ -n ${SECERR[vtx]:-} ]]; then
    fln "  n/a: ${SECERR[vtx]:0:$(( RW - 10 ))}"
  elif [[ -z ${SEC[vtx]:-} ]]; then
    fln "  (none)"
  else
    local usr ag ub ur prog
    CW=(8 14 10 9 10 10); CA=(r l l r r r)
    CV=(SID USERNAME STATE AGE UNDO_BLK UNDO_REC); fmt_cells; fln "${R}PROGRAM" "$C_BOLD" || return 0
    while IFS=$'\x1f' read -r sid usr st ag ub ur prog; do
      [[ -n $sid ]] || continue
      fmt_dur "$ag"; ag=$R
      CV=("$sid" "$usr" "$st" "$ag" "$ub" "$ur"); fmt_cells
      fln "${R}${prog}" || return 0
    done <<< "${SEC[vtx]}"
  fi
}

# Tables: size, optimizer statistics and modifications since the last statistics gathering
render_tables() {
  LEFT=$1
  local name rows bytes mods pct age mk c1 c2 c3 c4
  CW=(44 11 10 10 8 10); CA=(l r r r r r)
  CV=(TABLE ROWS~ SIZE MODS MOD% ANALYZED); fmt_cells; fln "$R" "$C_BOLD"
  view_empty vtab "(no tables visible: DBA_SEGMENTS / DBA_TABLES need SELECT_CATALOG_ROLE, or the schema has no tables)" && return 0
  while IFS=$'\x1f' read -r name rows bytes mods pct age; do
    [[ -n $name ]] || continue
    mk=""
    if is_uint "$rows" && (( rows >= 1000 )) && is_num "$pct"; then
      level_of "${pct%%.*}" "$STALE_WARN" "$STALE_CRIT"
      case $LV in 1) mk="!" ;; 2) mk="!!" ;; esac
    fi
    if is_uint "$rows"; then fmt_cnt "$rows"; c1=$R; else c1="-"; fi
    fmt_bytes "$bytes"; c2=$R
    fmt_cnt "$mods"; c3=$R
    if is_uint "$age"; then fmt_ago "$age"; c4=$R; else c4="never"; fi
    if is_num "$pct"; then pct="${pct}%${mk}"; else pct="-"; fi
    CV=("$name" "$c1" "$c2" "$c3" "$pct" "$c4"); fmt_cells
    flm "$R" || break
  done <<< "${SEC[vtab]}"
  fln "  (ROWS~ and ANALYZED come from optimizer statistics; MODS = inserts+updates+deletes since then from DBA_TAB_MODIFICATIONS, flushed by the database about every 15 minutes)" || true
}

# Redo / Data Guard
render_repl() {
  LEFT=$1
  local g th sq by mem st ar mb
  local -a f
  if [[ -n ${SECERR[vdb]:-} ]]; then
    fln "  n/a: ${SECERR[vdb]:0:$(( RW - 10 ))}"
  elif [[ -n ${SEC[vdb]:-} ]]; then
    local role open prot sw lm fl2 fb
    IFS=$'\x1f' read -r role open prot sw lm fl2 fb <<< "${SEC[vdb]}"
    fln "Database: $role, $open, $lm   protection: $prot   switchover: $sw   force logging: $fl2   flashback: $fb" "$C_BOLD"
  fi
  local sw1="" sw24=""
  IFS=$'\x1f' read -r sw1 sw24 <<< "${SEC[vsw]:-}"
  fln "Redo log groups   (switches: ${sw1:--} in the last hour, ${sw24:--} in the last 24 hours)" "$C_BOLD"
  CW=(6 6 10 9 4 10 9); CA=(r r r r r l l)
  CV=(GROUP THREAD SEQ SIZE MEM STATUS ARCHIVED); fmt_cells; fln "${R}MEMBER" "$C_BOLD"
  if [[ -n ${SECERR[vlog]:-} ]]; then
    fln "  n/a: ${SECERR[vlog]:0:$(( RW - 10 ))}"
  elif [[ -z ${SEC[vlog]:-} ]]; then
    fln "  (no rows)"
  else
    while IFS=$'\x1f' read -r g th sq by mem st ar mb; do
      [[ -n $g ]] || continue
      fmt_bytes "$by"
      CV=("$g" "$th" "$sq" "$R" "$mem" "$st" "$ar"); fmt_cells
      fln "${R}${mb}" || break
    done <<< "${SEC[vlog]}"
  fi
  fln "Archive destinations" "$C_BOLD"
  CW=(4 9 10 14 9 11 9); CA=(r l l l r r l)
  CV=(ID TARGET STATUS DB_NAME ARCH_SEQ APPLIED_SEQ GAP); fmt_cells; fln "${R}DESTINATION / ERROR" "$C_BOLD"
  if [[ -n ${SECERR[vdest]:-} ]]; then
    fln "  n/a: ${SECERR[vdest]:0:$(( RW - 10 ))}"
  elif [[ -z ${SEC[vdest]:-} ]]; then
    fln "  (none)"
  else
    local id tgt un dst er as ap gap
    while IFS=$'\x1f' read -r id tgt st un dst er as ap gap; do
      [[ -n $id ]] || continue
      CV=("$id" "$tgt" "$st" "$un" "$as" "$ap" "$gap"); fmt_cells
      fln "${R}${dst}${er:+  ERROR: $er}" || break
    done <<< "${SEC[vdest]}"
  fi
  fln "Data Guard" "$C_BOLD"
  if [[ -n ${SECERR[vdg]:-} ]]; then
    fln "  n/a: ${SECERR[vdg]:0:$(( RW - 10 ))}"
  elif [[ -z ${SEC[vdg]:-} ]]; then
    fln "  (no Data Guard statistics: not a standby database)"
  else
    local nm val tc dt
    while IFS=$'\x1f' read -r nm val tc dt; do
      [[ -n $nm ]] || continue
      fln "  ${nm}: ${val:--}   (computed ${tc:--})" || break
    done <<< "${SEC[vdg]}"
  fi
  if [[ -n ${SEC[vdgp]:-} ]]; then
    local pn role2 act
    while IFS=$'\x1f' read -r pn role2 act th sq mb; do
      [[ -n $pn ]] || continue
      fln "  process $pn ($role2): $act  thread $th seq $sq block $mb" || break
    done <<< "${SEC[vdgp]}"
  fi
  fln "Recovery area usage by file type" "$C_BOLD"
  if [[ -n ${SECERR[vfra]:-} ]]; then
    fln "  n/a: ${SECERR[vfra]:0:$(( RW - 10 ))}"
  elif [[ -z ${SEC[vfra]:-} ]]; then
    fln "  (no recovery area in use)"
  else
    local ty pu pr nf
    CW=(24 8 12 7); CA=(l r r r)
    CV=(FILE_TYPE USED% RECLAIMABLE% FILES); fmt_cells; fln "$R" "$C_BOLD"
    while IFS=$'\x1f' read -r ty pu pr nf; do
      [[ -n $ty ]] || continue
      CV=("$ty" "$pu" "$pr" "$nf"); fmt_cells
      fln "$R" || break
    done <<< "${SEC[vfra]}"
  fi
}

# TopSQL: interval delta of the SQL statistics (V$SQLSTATS)
render_topsql() {
  LEFT=$1
  local q de dt dc dg dr dw f dtc avgc txt qw e
  CW=(8 11 9 10 10 9 9 13); CA=(r r r r r r r l)
  qw=$(( RW - 78 - ${#CW[@]} )); (( qw < 10 )) && qw=10
  CV=(EXECS "ELAPSED(ms)" "AVG(ms)" "CPU(ms)" GETS READS ROWS SQLID); fmt_cells
  if (( TS_READY )); then fln "${R}SQL (delta over last ${TS_SPAN}s)" "$C_BOLD"; else fln "${R}SQL" "$C_BOLD"; fi
  e=${SECERR[vts]:-${SECERR[vtst]:-}}
  if [[ -n $e ]]; then
    fln "  V\$SQLSTATS is not available."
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
  while IFS=$'\x1f' read -r q de dt dc dg dr dw; do
    [[ -n $q ]] || continue
    f=${dt#*.}
    dtc=$(( 10#${dt%%.*} * 100 + 10#${f:0:2} ))
    if (( de > 0 )); then avgc=$(( dtc / de )); else avgc=0; fi
    local cpc
    f=${dc#*.}; cpc=$(( 10#${dc%%.*} * 100 + 10#${f:0:2} ))
    fmt_cnt "$de"; local c1=$R
    fmt_centi "$dtc"; local c2=$R
    fmt_centi "$avgc"; local c3=$R
    fmt_centi "$cpc"; local c4=$R
    fmt_cnt "$dg"; local c5=$R
    fmt_cnt "$dr"; local c6=$R
    fmt_cnt "$dw"; local c7=$R
    txt=${QTEXT[$q]:-"(loading...)"}
    CV=("$c1" "$c2" "$c3" "$c4" "$c5" "$c6" "$c7" "$q"); fmt_cells
    fln "${R}${txt:0:qw}" || break
  done <<< "$TS_TOP"
}

# Size/Disk: database file sizes, filesystems of the data / redo / archive / recovery area directories, tablespaces, biggest segments
render_size() {
  LEFT=$1
  local name a b c d k pct ut
  if [[ -n ${SECERR[vsz1]:-} ]]; then fln "  ${SECERR[vsz1]}"; return 0; fi
  if [[ -z ${SEC[vsz1]:-} ]]; then
    (( CONNECTED )) && fln "  collecting..."
    return 0
  fi
  now_ms
  IFS=$'\x1f' read -r a b c <<< "${SEC[vsz1]}"
  fmt_bytes "$a"; local s1=$R
  fmt_bytes "$b"; local s2=$R
  fmt_bytes "$c"; local s3=$R
  fln "Datafiles $s1, tempfiles $s2, redo logs $s3   (refreshed $(( NOW_S - SIZE_LAST ))s ago, every ${SLOW_PERIOD}s)" "$C_BOLD"

  CW=(14 40 9 8 20); CA=(l l r r r)
  CV=(NAME LOCATION "" "USE%" "FS USED/TOTAL"); fmt_cells; fln "$R" "$C_BOLD"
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
  if is_uint "$FRA_LIMIT" && is_uint "$FRA_USED" && (( FRA_LIMIT > 0 )); then
    fmt_bytes "$FRA_USED"; c=$R; fmt_bytes "$FRA_LIMIT"; d=$R; fmt_bytes "$FRA_RECL"; a=$R
    CV=("fra quota" "(db_recovery_file_dest_size)" "" "${FRA_PCT:--}%${MK[fra_quota]:-}" "$c/$d"); fmt_cells
    flm "${R}reclaimable $a" || true
  fi

  CW=(26 12 9 9 8); CA=(l l r r r)
  CV=(TABLESPACE TYPE USED TOTAL "USED%"); fmt_cells; fln "${R}(total = maximum size incl. autoextend)" "$C_BOLD"
  if (( ${#TBS_NAMES[@]} == 0 )); then
    fln "  (no tablespace data: DBA_TABLESPACE_USAGE_METRICS needs SELECT_CATALOG_ROLE)"
  else
    for name in "${TBS_NAMES[@]}"; do
      fmt_bytes "${TBS_USED[$name]}"; c=$R; fmt_bytes "${TBS_TOT[$name]}"; d=$R
      CV=("$name" "${TBS_TYPE[$name]}" "$c" "$d" "${TBS_PCT[$name]}%${TBS_MARK[$name]:-}"); fmt_cells
      flm "$R" || break
    done
  fi

  CW=(30 10 11); CA=(l r r)
  CV=(OWNER SEGMENTS SIZE); fmt_cells; fln "$R" "$C_BOLD"
  while IFS=$'\x1f' read -r name a b; do
    [[ -n $name ]] || continue
    fmt_bytes "$b"
    CV=("$name" "$a" "$R"); fmt_cells
    fln "$R" || break
  done <<< "${SEC[vsz2]:-}"

  CW=(48 18 11); CA=(l l r)
  CV=("TOP SEGMENTS" TYPE SIZE); fmt_cells; fln "$R" "$C_BOLD"
  while IFS=$'\x1f' read -r name a b; do
    [[ -n $name ]] || continue
    fmt_bytes "$b"
    CV=("$name" "$a" "$R"); fmt_cells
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
    sid|user|name) SORT_DESC[$VIEW]=0 ;;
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

# v: enter a session ID (SID) -> show its full SQL text in less; the screen is restored when it is closed
show_query() {
  local id sql text meta=""
  prompt_line "SID: "
  id=$REPLY_LINE
  NEED_DRAW=1
  if ! is_uint "$id"; then set_status "invalid SID"; return 0; fi
  if (( ! CONNECTED )); then set_status "not connected"; return 0; fi
  id=$(( 10#$id ))
  sql="PROMPT __ORATOP_S_vqm
SELECT /*oratop*/ s.sid||CHR(31)||s.serial#||CHR(31)||NVL(s.username, '-')||CHR(31)||NVL(s.osuser, '')||CHR(31)||NVL(s.machine, '')||CHR(31)||
       NVL(s.program, '')||CHR(31)||NVL(s.module, '')||CHR(31)||s.status||CHR(31)||NVL(s.sql_id, '')||CHR(31)||NVL(s.prev_sql_id, '')||CHR(31)||
       NVL(s.event, '')||CHR(31)||s.last_call_et||CHR(31)||TO_CHAR(s.logon_time, 'YYYY-MM-DD HH24:MI:SS')||CHR(31)||
       NVL(TO_CHAR(s.blocking_session), '')||CHR(31)||NVL(TO_CHAR(s.final_blocking_session), '')||CHR(31)||
       NVL(TO_CHAR(t.start_date, 'YYYY-MM-DD HH24:MI:SS'), '-')
FROM v\$session s LEFT JOIN v\$transaction t ON t.addr = s.taddr WHERE s.sid = $id;
PROMPT __ORATOP_S_vq
SELECT /*oratop*/ REPLACE(REPLACE(DBMS_LOB.SUBSTR(a.sql_fulltext, 1000, (l.n - 1) * 1000 + 1), CHR(13), ''), CHR(10), CHR(1))||CHR(2)
FROM v\$sqlarea a, (SELECT LEVEL n FROM dual CONNECT BY LEVEL <= 8) l
WHERE a.sql_id = (SELECT NVL(x.sql_id, x.prev_sql_id) FROM v\$session x WHERE x.sid = $id)
  AND (l.n - 1) * 1000 < DBMS_LOB.GETLENGTH(a.sql_fulltext)
ORDER BY l.n;
"
  if ! db_exec "$sql"; then on_db_failure; return 0; fi
  if [[ -z ${SEC[vqm]:-} ]]; then set_status "no such session: $id"; return 0; fi
  local msid mser musr mos mmach mprog mmod mst msq mpsq mev met mlog mblk mfin mtrx
  IFS=$'\x1f' read -r msid mser musr mos mmach mprog mmod mst msq mpsq mev met mlog mblk mfin mtrx <<< "${SEC[vqm]}"
  meta="SID $msid,$mser  user $musr  os $mos@$mmach
program $mprog  module ${mmod:--}
status $mst  event ${mev:--}  last call ${met}s ago  logon $mlog
blocked by ${mblk:--} (final ${mfin:--})  transaction started $mtrx
sql_id ${msq:--}  prev_sql_id ${mpsq:--}   (the text shown is that of sql_id, or prev_sql_id for an idle session)
------------------------------------------------------------------------"
  text=${SEC[vq]:-}
  text=${text//$'\n'/}
  text=${text//$'\x02'/}
  text=${text//$'\x01'/$'\n'}
  if command -v less >/dev/null 2>&1; then
    printf '%s\e[2J' "$T_HOME"          # less -X does not clear the screen, so clear it first
    printf '%s\n%s\n' "$meta" "$text" | less -X
    printf '%s' "$T_CIVIS"
  else
    set_status "less not found"
  fi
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
  local s idle="off" bg="off"
  (( SHOW_IDLE )) && idle="on"
  (( SHOW_BG )) && bg="on"
  s="q:quit 1-6:view s/S:sort f:filter v:sql e:events($EV_MODE) i:idle($idle) b:bg($bg) +/-:intv p:pause t:compact h:help"
  if [[ -n $STATUS_MSG ]]; then s=$STATUS_MSG
  elif (( ! CONNECTED )) && [[ -n $DB_ERR ]]; then s="Oracle: ${DB_ERR}"
  fi
  if (( BATCH )); then FRAME+="$s"$'\n'; else FRAME+="${C_REV}${s:0:RW}${C_RST}${T_EL}"; fi
}

build_frame() {
  local fixed list_rows
  FRAME=""
  if (( BATCH )); then
    render_header; render_summary; render_alert; render_tabbar
    render_list 30
    return 0
  fi
  fixed=12; (( COMPACT )) && fixed=7
  if (( ROWS < fixed + 2 || COLS < 60 )); then
    fl "oratop: terminal too small (need >= 60x$(( fixed + 2 )), have ${COLS}x${ROWS})"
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
    "oratop ${ORATOP_VERSION} - help"
    ""
    "  q        quit"
    "  1-6      switch view: 1 Sessions, 2 Locks, 3 Tables, 4 Redo/DG, 5 TopSQL, 6 Size/Disk"
    "  s / S    cycle sort column / reverse direction (Sessions, Tables, TopSQL)"
    "  f        filter (Sessions: user/program/machine/service/sql_id/status, Tables: name substring); empty input clears it"
    "  v        enter a session ID (SID) -> show its SQL text in less"
    "  e        Sessions view: top wait events cumulative since startup (C) / over the last refresh interval (I)"
    "  i        toggle idle sessions (Sessions view)"
    "  b        toggle background sessions (Sessions view)"
    "  p        pause / resume"
    "  + / -    increase / decrease the refresh interval (1-60 s)"
    "  t        toggle compact mode (3-line summary)"
    "  h        this help"
    ""
    "  A ! on the screen means WARN (yellow), !! means CRIT (red)."
    "  Alerts are logged only when their state changes: ${LOG_FILE}"
    "  Read-only tool: only SELECT statements are sent; there is no session kill feature."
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
    b|B) SHOW_BG=$(( 1 - SHOW_BG )); if [[ $VIEW == 1 ]]; then NEED_VIEW=1; else NEED_DRAW=1; fi ;;
    e|E)
      if [[ $EV_MODE == C ]]; then EV_MODE=I; else EV_MODE=C; fi
      ev_reset
      if [[ $VIEW == 1 ]]; then NEED_VIEW=1; else NEED_DRAW=1; fi ;;
    s) cycle_sort ;;
    S) reverse_sort ;;
    f|F) prompt_filter ;;
    v|V) show_query ;;
    t|T) COMPACT=$(( 1 - COMPACT )); NEED_DRAW=1 ;;
    h|H) show_help; NEED_DRAW=1 ;;
    [1-6]) VIEW=$k; [[ $k == 5 ]] && ts_reset; [[ $k == 1 ]] && ev_reset; NEED_VIEW=1 ;;
    $'\e') IFS= read -rsn2 -t 0.01 _ || true ;;      # ignore escape sequences such as arrow keys
  esac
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
  IN_CYCLE=1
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
  IN_CYCLE=0
}

cleanup() {
  (( CLEANED )) && return 0
  CLEANED=1
  trap '' INT TERM HUP        # do not let further signals interrupt the cleanup
  (( LOG_STARTED )) && log_msg "[INFO] oratop stopped"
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
  parse_args "$@"
  if (( ! BATCH )) && [[ ! -t 0 || ! -t 1 ]]; then die "a terminal is required (use -b when piping or redirecting)"; fi
  resolve_password
  setup_session
  trap '' PIPE
  trap cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP        # clean up sqlplus and exit even if the terminal is closed
  startup_checks
  init_log
  if (( ${#STARTUP_WARNS[@]} )); then
    local w
    for w in "${STARTUP_WARNS[@]}"; do
      printf 'oratop: warning: %s\n' "$w" >&2
      log_msg "[INFO] startup: $w"
    done
    if (( ! BATCH )) && [[ -t 0 ]]; then
      printf 'oratop: starting in 3 seconds (press any key to start now)\n' >&2
      IFS= read -rsn1 -t 3 _ || true
    fi
  fi
  if (( BATCH )); then run_batch; else run_interactive; fi
}

main "$@"
