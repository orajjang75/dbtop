#!/usr/bin/env bash
# =============================================================================
# pgparam.sh - compare the parameters of a running PostgreSQL server, and the
#              settings of its operating system, with the recommended values
#
# Requires: bash 4.3+, psql, awk / run locally on the DB server, preferably as
#           the postgres OS user
# Read-only: it only queries pg_settings and reads /proc, /sys and /etc.
#           It never changes any parameter or OS setting.
#
# Usage:
#   pgparam.sh [-d db] [-U user] [-p port] [-h socket_dir]
#              [-r reference.csv] [-m ram_gb] [-c cpu_cores]
#              [-s all|db|os] [-f table|md|csv] [-x] [-v] [--help]
#
#   e.g. pgparam.sh                         # parameters and OS, table on the terminal
#        pgparam.sh -s os -x -v             # OS items needing attention, with notes
#        pgparam.sh -f md > report.md       # Markdown report
#
# OS items: memory/swap, kernel parameters, huge pages, account and filesystems,
# resource limits of the server process, services/security, hostname/time/locale,
# CPU profile and packages.
#
# The recommended values come from postgres/postgresql_parameter_detail.csv
# (columns: category, parameter, recommended value, note). Values that depend on
# the hardware are calculated here instead:
#   shared_buffers        RAM / 4
#   effective_cache_size  RAM * 0.75
#   work_mem              (RAM - RAM/4) / (16 * CPU cores)
#   max_parallel_workers  CPU cores
# =============================================================================
PGPARAM_VERSION="0.1.0"

set -u
export LC_NUMERIC=C

if (( BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 3) )); then
  printf 'pgparam: bash 4.3 or newer is required (found %s)\n' "$BASH_VERSION" >&2
  exit 1
fi

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)

DB_NAME=${PGDATABASE:-postgres}
DB_USER=${PGUSER:-postgres}
DB_PORT=${PGPORT:-5432}
DB_HOST=${PGHOST:-}
PSQL=${PSQL:-psql}            # e.g. PSQL=/usr/edb/as17/bin/psql
REF_FILE="$SCRIPT_DIR/postgres/postgresql_parameter_detail.csv"
RAM_GB=""
CORES=""
FORMAT=table
SECTION=all
OS_ROOT=${PGPARAM_OS_ROOT:-}  # for testing: directory with fake /proc, /sys and /etc
ONLY_ATTENTION=0
SHOW_NOTES=0
MEM_TOLERANCE=0.10            # calculated memory values within +-10% count as OK

die() { printf 'pgparam: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<EOF
pgparam ${PGPARAM_VERSION} - compare PostgreSQL parameters with recommended values (read-only)

Usage: pgparam.sh [-d db] [-U user] [-p port] [-h socket_dir]
                  [-r reference.csv] [-m ram_gb] [-c cpu_cores]
                  [-s all|db|os] [-f table|md|csv] [-x] [-v] [--help]

  -s section     what to check: all (default), db (parameters), os (operating system)
  -d db         database to connect to (default: \$PGDATABASE or postgres)
  -U user        connection user (default: \$PGUSER or postgres)
  -p port        port (default: \$PGPORT or 5432; EPAS usually uses 5444)
  -h dir         unix socket directory or localhost (default: unix socket)
  -r file        reference CSV (default: postgres/postgresql_parameter_detail.csv)
  -m gb          size the recommendations for this much RAM instead of this machine's
  -c n           size the recommendations for this many CPU cores
  -f format      output format: table (default), md, csv
  -x             show only rows that need attention (everything except OK)
  -v             table format: print the note under every row that is not OK
  --help         show this help

Status:
  OK     matches the recommendation
  LOW    numeric value below the recommendation
  HIGH   numeric value above the recommendation
  DIFF   different setting
  CHECK  depends on the environment, check it by hand
  N/A    the server has no such parameter (e.g. EPAS-only parameters on PostgreSQL),
         or the OS item cannot be checked on this machine

APPLY shows what a change needs: restart, reload, PENDING (already changed,
waiting for a restart), sysctl, root (OS administration) or reboot.
Run as the postgres OS user so that the data directory and the server process
can be inspected. Set PSQL=/path/to/psql to use another client binary.
EOF
}

parse_args() {
  local opt a
  for a in "$@"; do
    case $a in --help) usage; exit 0 ;; esac
  done
  while getopts ':d:U:p:h:r:m:c:f:s:xv' opt; do
    case $opt in
      d) DB_NAME=$OPTARG ;;
      U) DB_USER=$OPTARG ;;
      p) DB_PORT=$OPTARG ;;
      h) DB_HOST=$OPTARG ;;
      r) REF_FILE=$OPTARG ;;
      m) RAM_GB=$OPTARG ;;
      c) CORES=$OPTARG ;;
      f) FORMAT=$OPTARG ;;
      s) SECTION=$OPTARG ;;
      x) ONLY_ATTENTION=1 ;;
      v) SHOW_NOTES=1 ;;
      :) die "option -$OPTARG requires a value (see --help)" ;;
      *) die "unknown option: -$OPTARG (see --help)" ;;
    esac
  done
  case $FORMAT in table|md|csv) ;; *) die "-f must be table, md or csv: $FORMAT" ;; esac
  case $SECTION in all|db|os) ;; *) die "-s must be all, db or os: $SECTION" ;; esac
  if [[ -n $RAM_GB ]] && ! [[ $RAM_GB =~ ^[0-9]+(\.[0-9]+)?$ && $RAM_GB =~ [1-9] ]]; then
    die "-m must be a positive number of gigabytes: $RAM_GB"
  fi
  if [[ -n $CORES ]] && ! [[ $CORES =~ ^[1-9][0-9]*$ ]]; then
    die "-c must be a positive integer: $CORES"
  fi
  if [[ -n $DB_HOST ]]; then
    case $DB_HOST in
      /*|localhost|127.0.0.1|::1) ;;
      *) die "-h accepts only a unix socket directory or localhost (remote hosts are not supported): $DB_HOST" ;;
    esac
  fi
}

# RAM in bytes -> RAM_BYTES, CPU cores -> CORES
detect_hardware() {
  local key val _rest kb=""
  if [[ -n $RAM_GB ]]; then
    RAM_BYTES=$(LC_ALL=C awk -v g="$RAM_GB" 'BEGIN { printf "%.0f", g * 1073741824 }')
  else
    [[ -r $OS_ROOT/proc/meminfo ]] || die "cannot read /proc/meminfo (give the RAM size with -m)"
    while read -r key val _rest; do
      if [[ $key == MemTotal: ]]; then kb=$val; break; fi
    done < "$OS_ROOT/proc/meminfo"
    [[ $kb =~ ^[0-9]+$ ]] || die "cannot read MemTotal (give the RAM size with -m)"
    RAM_BYTES=$(( kb * 1024 ))
  fi
  if [[ -z $CORES ]]; then
    CORES=$(nproc 2>/dev/null) || CORES=""
    [[ $CORES =~ ^[1-9][0-9]*$ ]] || die "cannot detect the CPU count (give it with -c)"
  fi
}

# The awk program reads three inputs: the pg_settings dump, the reference CSV and
# the rows produced by the OS checks.
# shellcheck disable=SC2016
AWK_REPORT='
function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
function abs(x) { return x < 0 ? -x : x }
function is_ascii(s) { return s !~ /[^ -~]/ }

# multiplier to a base unit (bytes or milliseconds); -1 if unknown
function suffix_mult(s) {
  s = tolower(s)
  if (s == "" || s == "b") return 1
  if (s == "kb") return 1024
  if (s == "mb") return 1048576
  if (s == "gb") return 1073741824
  if (s == "tb") return 1099511627776
  if (s == "us") return 0.001
  if (s == "ms") return 1
  if (s == "s") return 1000
  if (s == "min") return 60000
  if (s == "h") return 3600000
  if (s == "d") return 86400000
  return -1
}
# pg_settings.unit such as "8kB", "MB", "min"
function unit_mult(u,    n) {
  n = u; sub(/[A-Za-z]+$/, "", n)
  return (n == "" ? 1 : n) * suffix_mult(substr(u, length(n) + 1))
}
function fmt_bytes(b,    v) {
  if (b >= 1073741824) { v = b / 1073741824; return sprintf(v == int(v) ? "%dGB" : "%.1fGB", v) }
  if (b >= 1048576) return sprintf("%dMB", int(b / 1048576 + 0.5))
  return sprintf("%dkB", int(b / 1024 + 0.5))
}
# library list -> comma separated lower-case names without $libdir/
function libs(s) { gsub(/\$libdir\//, "", s); gsub(/[ "]/, "", s); return tolower(s) }
function cut(s, w) { return length(s) > w ? substr(s, 1, w - 1) "~" : s }
function csvq(s) { gsub(/"/, "\"\"", s); return "\"" s "\"" }
function mdq(s) { gsub(/\|/, "\\\\|", s); return s == "" ? " " : s }

function paint(st,    p, c) {
  p = sprintf("%-6s", st)
  if (!color) return p
  c = st == "OK" ? "32" : st == "CHECK" ? "36" : st == "N/A" ? "2" : "33"
  return "\033[" c "m" p "\033[0m"
}

function emit(p, cur, rec, st, apply, basis, note) {
  total++; count[st]++
  if (only && st == "OK") return
  if (format == "csv") {
    print csvq(category) "," csvq(p) "," csvq(cur) "," csvq(rec) "," csvq(st) "," csvq(apply) "," csvq(basis) "," csvq(note)
    return
  }
  if (category != printed_category) {
    printed_category = category
    if (format == "md") {
      print "\n## " category "\n"
      print "| Parameter | Current | Recommended | Status | Apply | Basis | Note |"
      print "|---|---|---|---|---|---|---|"
    } else {
      print "\n== " category " =="
      printf "%-36s %-22s %-22s %-6s %-7s %s\n", "PARAMETER", "CURRENT", "RECOMMENDED", "STATUS", "APPLY", "BASIS"
    }
  }
  if (format == "md") {
    print "| " mdq(p) " | " mdq(cur) " | " mdq(rec) " | " st " | " apply " | " mdq(basis) " | " mdq(note) " |"
  } else {
    printf "%-36s %-22s %-22s %s %-7s %s\n", p, cut(cur, 22), cut(rec, 22), paint(st), apply, basis
    if (notes && st != "OK") {
      if (length(cur) > 22) print "    current:     " cur
      if (length(rec) > 22) print "    recommended: " rec
      if (note != "") print "    note: " note
    }
  }
}

# fill in the APPLY column, then print
function finish(p, key, cur, rec, st, basis, note,    apply) {
  apply = "-"
  if (st != "OK") apply = context[key] == "postmaster" ? "restart" : context[key] == "internal" ? "-" : "reload"
  if (pending[key] == "t") apply = "PENDING"
  emit(p, cur == "" ? "(empty)" : cur, rec, st, apply, basis, note)
}

function evaluate(p, rec, note,    key, cur, c, mult, target, basis, st, pre, loaded, clean, num, sfx, sm, r, a, b, n, i, want, have, miss) {
  key = tolower(p)
  if (key in alias) { key = alias[key]; p = key }

  # "auto_explain.*": recommended to stay disabled
  if (index(key, "*")) {
    pre = key; sub(/\.\*$/, "", pre)
    loaded = index("," libs(shown["shared_preload_libraries"]) ",", "," pre ",") > 0
    emit(p, loaded ? "loaded" : "not loaded", "not loaded", loaded ? "CHECK" : "OK", loaded ? "restart" : "-", "doc", note)
    return
  }
  if (!(key in setting)) {
    emit(p, "-", is_ascii(rec) ? rec : "(see note)", "N/A", "-", "doc", note)
    return
  }
  cur = shown[key]
  mult = unit_mult(unit[key])
  c = setting[key] * mult

  # values that depend on the hardware
  basis = ""
  if (key == "shared_buffers") { target = ram / 4; basis = "RAM/4" }
  else if (key == "effective_cache_size") { target = ram * 0.75; basis = "RAM*0.75" }
  else if (key == "work_mem") { target = (ram - ram / 4) / (16 * cores); basis = "(RAM-RAM/4)/(16*cores)" }
  if (basis != "") {
    st = c < target * (1 - tol) ? "LOW" : c > target * (1 + tol) ? "HIGH" : "OK"
    finish(p, key, cur, fmt_bytes(target), st, basis, note)
    return
  }
  if (key == "max_parallel_workers") {
    st = c < cores ? "LOW" : c > cores ? "HIGH" : "OK"
    finish(p, key, cur, cores "", st, "CPU cores", note)
    return
  }

  # environment specific: nothing to compare against
  if (key in manual) {
    finish(p, key, cur, is_ascii(rec) ? rec : "(see note)", "CHECK", "environment", note)
    return
  }

  if (key == "shared_preload_libraries") {
    n = split(libs(rec), want, ",")
    have = "," libs(cur) ","
    miss = ""
    for (i = 1; i <= n; i++)
      if (want[i] != "" && !index(have, "," want[i] ",")) miss = miss (miss == "" ? "" : ",") want[i]
    finish(p, key, cur, rec, miss == "" ? "OK" : "DIFF", miss == "" ? "doc" : "missing: " miss, note)
    return
  }

  if (!is_ascii(rec)) {
    finish(p, key, cur, "(see note)", "CHECK", "doc", note)
    return
  }

  if (key == "log_file_mode") {
    a = cur; b = rec; sub(/^0+/, "", a); sub(/^0+/, "", b)
    finish(p, key, cur, rec, a == b ? "OK" : "DIFF", "doc", note)
    return
  }

  if (vartype[key] == "integer" || vartype[key] == "real") {
    clean = rec
    sub(/[ \t]*\([^()]*\)$/, "", clean)          # drop annotations such as "(ms)" or "(64KB)"
    clean = trim(clean)
    if (!match(clean, /^-?[0-9]+(\.[0-9]+)?/)) {
      finish(p, key, cur, rec, "CHECK", "doc", note)
      return
    }
    num = substr(clean, 1, RLENGTH)
    sfx = trim(substr(clean, RLENGTH + 1))
    sm = sfx == "" ? mult : suffix_mult(sfx)
    if (sm < 0) { finish(p, key, cur, clean, "CHECK", "doc", note); return }
    r = num * sm
    if (num + 0 == -1 || setting[key] + 0 == -1)  # -1 means "disabled / unlimited / auto"
      st = (num + 0 == setting[key] + 0) ? "OK" : "DIFF"
    else if (abs(c - r) <= 0.000001 * (abs(r) > 1 ? abs(r) : 1)) st = "OK"
    else if ((key in zero_special) && (c == 0 || r == 0)) st = "DIFF"
    else st = c < r ? "LOW" : "HIGH"
    finish(p, key, cur, clean, st, "doc", note)
    return
  }

  a = cur; b = rec
  if (key == "timezone" || key == "datestyle") { gsub(/ /, "", a); gsub(/ /, "", b) }
  if (vartype[key] != "string" || key == "timezone" || key == "datestyle") { a = tolower(a); b = tolower(b) }
  st = trim(a) == trim(b) ? "OK" : "DIFF"
  # wal_compression = on is reported by the server as the method name (pglz)
  if (key == "wal_compression" && b == "on" && a != "off") st = "OK"
  # PostgreSQL 18: log_connections is a list of events, where empty means off
  if (key == "log_connections" && tolower(b) == "off" && (a == "" || tolower(a) == "off")) st = "OK"
  finish(p, key, cur, rec, st, "doc", note)
}

function handle_record(    name, rec, note, n, i, part) {
  name = trim(col[2]); rec = trim(col[3]); note = trim(col[4])
  if (name !~ /^[A-Za-z_][A-Za-z0-9_.* \/]*$/) return      # header and blank rows
  if (trim(col[1]) != "") category = trim(col[1])
  n = split(name, part, "/")                               # "lc_monetary / lc_numeric / lc_time"
  for (i = 1; i <= n; i++) evaluate(trim(part[i]), rec, note)
}

BEGIN {
  FS = "\037"
  alias["temp_tablespace"] = "temp_tablespaces"
  split("synchronous_standby_names cluster_name primary_slot_name primary_conninfo oracle_home archive_command", m, " ")
  for (i in m) manual[m[i]] = 1
  # parameters where 0 means "disabled / automatic", so LOW / HIGH would be misleading
  split("idle_in_transaction_session_timeout archive_timeout huge_page_size log_rotation_size", z, " ")
  for (i in z) zero_special[z[i]] = 1
  if (format == "csv") {
    printf "\357\273\277"                                  # BOM so that Excel reads UTF-8
    print "category,parameter,current,recommended,status,apply,basis,note"
  } else if (format == "md") {
    print "# PostgreSQL parameter check\n"
    print "- Server: " server
    print "- Hardware used for sizing: RAM " fmt_bytes(ram) ", " cores " CPU cores"
    print "- Reference: " refname
  } else {
    print "pgparam: " server "   RAM " fmt_bytes(ram) "   CPU cores " cores
    print "reference: " refname
  }
}

# input 1: pg_settings
FILENAME == ARGV[1] {
  if ($1 != "") {
    setting[$1] = $2; unit[$1] = $3; vartype[$1] = $4
    context[$1] = $5; pending[$1] = $6; shown[$1] = $7
  }
  next
}

# input 3: results of the OS checks, already evaluated by the shell
FILENAME == ARGV[3] {
  if ($1 != "") { category = $1; emit($2, $3, $4, $5, $6, $7, $8) }
  next
}

# input 2: reference CSV (quoted fields may contain commas, "" and line breaks)
{
  line = $0
  sub(/\r$/, "", line)
  if (FNR == 1) sub(/^\357\273\277/, "", line)
  len = length(line)
  for (i = 1; i <= len; i++) {
    ch = substr(line, i, 1)
    if (inq) {
      if (ch != "\"") fld = fld ch
      else if (substr(line, i + 1, 1) == "\"") { fld = fld "\""; i++ }
      else inq = 0
    }
    else if (ch == "\"") inq = 1
    else if (ch == ",") { col[++nc] = fld; fld = "" }
    else fld = fld ch
  }
  if (inq) { fld = fld " "; next }
  col[++nc] = fld; fld = ""
  handle_record()
  nc = 0; split("", col)
}

END {
  if (total == 0) { print "pgparam: no parameters found in the reference file" > "/dev/stderr"; exit 1 }
  summary = sprintf("%d items: OK %d, LOW %d, HIGH %d, DIFF %d, CHECK %d, N/A %d", total,
                    count["OK"], count["LOW"], count["HIGH"], count["DIFF"], count["CHECK"], count["N/A"])
  if (format == "table") print "\nSummary: " summary
  else if (format == "md") print "\n**Summary:** " summary
}
'

# -----------------------------------------------------------------------------
# OS checks (operating system recommendations for a PostgreSQL server)
# Everything is read from /proc, /sys, /etc or from query-only commands; nothing
# is changed. A check that cannot be made on this machine shows N/A.
# -----------------------------------------------------------------------------
OS_ROWS=""
OS_CAT=""
M_SRC=""; M_DIR=""; M_TYPE=""; M_OPTS=""
declare -A DBV=()            # parameter name -> pg_settings.setting

# os_row <item> <current> <recommended> <status> <apply> <note> [basis]
os_row() {
  local item=$1 cur=$2 rec=$3 st=$4 apply=$5 note=$6 basis=${7:-os} f=$'\x1f'
  [[ $st == OK || $st == N/A ]] && apply="-"
  cur=${cur//$'\n'/ }; cur=${cur//$f/ }
  OS_ROWS+="$OS_CAT$f$item$f${cur:-(empty)}$f$rec$f$st$f$apply$f$basis$f$note"$'\n'
}

# first line of a file -> REPLY; fails if unreadable or empty
first_line() {
  REPLY=""
  [[ -r $1 ]] || return 1
  IFS= read -r REPLY < "$1"
  [[ -n $REPLY ]]
}

# bytes -> "12.3GB" in REPLY
to_gb() {
  local t=$(( $1 * 10 / 1073741824 ))
  printf -v REPLY '%d.%dGB' $(( t / 10 )) $(( t % 10 ))
}

# check_sysctl <key> <eq|min> <recommended> <note>
check_sysctl() {
  local key=$1 mode=$2 want=$3 note=$4 shown=$3 cur st a b
  [[ $mode == min ]] && shown=">= $want"
  if ! first_line "$OS_ROOT/proc/sys/${key//.//}"; then
    os_row "$key" "-" "$shown" N/A - "$note"; return 0
  fi
  read -r a b <<< "$REPLY"
  cur=$a${b:+ $b}
  if [[ $cur == "$want" ]]; then st=OK
  elif [[ $key == vm.dirty*_bytes && $cur == 0 ]]; then st=DIFF    # 0 = the ratio setting is in use
  elif [[ $cur =~ ^[0-9]+$ && $want =~ ^[0-9]+$ ]]; then
    if (( cur < want )); then st=LOW
    elif [[ $mode == min ]]; then st=OK
    else st=HIGH; fi
  else st=DIFF
  fi
  os_row "$key" "$cur" "$shown" "$st" sysctl "$note"
}

os_check_memory() {
  OS_CAT="OS: Memory and swap"
  local wm=${DBV[work_mem]:-} mc=${DBV[max_connections]:-} sb=${DBV[shared_buffers]:-}
  local need free st cur key val _rest swap_kb=""
  if [[ $wm =~ ^[0-9]+$ && $mc =~ ^[0-9]+$ && $sb =~ ^[0-9]+$ ]]; then
    need=$(( wm * 1024 * mc ))                 # work_mem is in kB
    free=$(( RAM_BYTES - sb * 8192 ))          # shared_buffers is in 8kB pages
    (( free < 0 )) && free=0
    st=OK; (( need > free )) && st=HIGH
    to_gb "$need"; cur=$REPLY
    to_gb "$free"
    os_row "work_mem x max_connections" "$cur" "<= $REPLY" "$st" reload \
      "memory needed if every connection runs one sort/hash at once; lower work_mem or use a pooler (pgBouncer)" "RAM-shared_buffers"
  fi
  if [[ -r $OS_ROOT/proc/meminfo ]]; then
    while read -r key val _rest; do
      [[ $key == SwapTotal: ]] && swap_kb=$val
    done < "$OS_ROOT/proc/meminfo"
  fi
  if [[ $swap_kb =~ ^[0-9]+$ ]]; then
    # 5% slack: an "8GB" swap area reports slightly less
    if (( swap_kb < 8 * 1048576 * 95 / 100 )); then st=LOW
    elif (( swap_kb > 16 * 1048576 * 105 / 100 )); then st=HIGH
    else st=OK; fi
    to_gb $(( swap_kb * 1024 ))
    os_row "swap size" "$REPLY" "8GB - 16GB" "$st" root "keep a small swap area"
  else
    os_row "swap size" "-" "8GB - 16GB" N/A - "keep a small swap area"
  fi
  check_sysctl vm.swappiness eq 1 "avoid swapping out database memory"
}

os_check_kernel() {
  OS_CAT="OS: Kernel parameters"
  local mode="" st
  local note="2 avoids the OOM killer (optional: if your standard is 0, keep 0 and protect the postmaster with OOMScoreAdjust)"
  if first_line "$OS_ROOT/proc/sys/vm/overcommit_memory"; then
    mode=$REPLY
    case $mode in 2) st=OK ;; 0) st=CHECK ;; *) st=DIFF ;; esac
    os_row vm.overcommit_memory "$mode" 2 "$st" sysctl "$note"
  else
    os_row vm.overcommit_memory "-" 2 N/A - "$note"
  fi
  if [[ $mode == 2 ]]; then
    check_sysctl vm.overcommit_ratio eq 90 "CommitLimit = swap + (RAM - huge pages) x ratio; load test before production"
  else
    os_row vm.overcommit_ratio "-" 90 N/A - "only used when vm.overcommit_memory = 2"
  fi
  check_sysctl vm.dirty_background_bytes eq 268435456 "256MB; set in bytes to avoid large flushes at checkpoints"
  check_sysctl vm.dirty_bytes eq 1073741824 "1GB; set in bytes to avoid large flushes at checkpoints"
  check_sysctl vm.zone_reclaim_mode eq 0 "avoid latency from reclaiming memory across NUMA nodes"
  check_sysctl kernel.numa_balancing eq 0 "disable automatic NUMA balancing"
  check_sysctl fs.file-max min 6815744 "system-wide open file limit"
  check_sysctl net.core.somaxconn min 4096 "connection backlog"
  check_sysctl net.ipv4.tcp_max_syn_backlog min 4096 "connection backlog"
  check_sysctl net.ipv4.ip_local_port_range eq "9000 65500" "local port range"
  check_sysctl net.ipv4.tcp_keepalive_time eq 240 "detect dead connections"
  check_sysctl net.ipv4.tcp_keepalive_intvl eq 10 "detect dead connections"
  check_sysctl net.ipv4.tcp_keepalive_probes eq 6 "detect dead connections"
}

os_check_hugepages() {
  OS_CAT="OS: Huge pages"
  local need=${DBV[shared_memory_size_in_huge_pages]:-} hp=${DBV[huge_pages]:-} cur st
  local note="pages needed by the server's shared memory (shared_memory_size_in_huge_pages)"
  if ! first_line "$OS_ROOT/proc/sys/vm/nr_hugepages"; then
    os_row vm.nr_hugepages "-" "${need:--}" N/A - "$note"
  elif [[ $need =~ ^[1-9][0-9]*$ ]]; then
    cur=$REPLY
    if (( cur < need )); then st=LOW
    elif (( cur > need + need / 10 + 16 )); then st=HIGH
    else st=OK; fi
    os_row vm.nr_hugepages "$cur" "$need" "$st" sysctl "$note" "server value"
  else
    os_row vm.nr_hugepages "$REPLY" "-" CHECK sysctl "the required number is not available from the server"
  fi
  if [[ -n $hp ]]; then
    st=OK; [[ $hp == on ]] || st=DIFF
    os_row "huge_pages (postgresql.conf)" "$hp" on "$st" restart "with 'try' the server silently falls back to normal pages"
  fi
  note="THP must be off; use explicit huge pages instead"
  if first_line "$OS_ROOT/sys/kernel/mm/transparent_hugepage/enabled" && [[ $REPLY =~ \[([a-z]+)\] ]]; then
    cur=${BASH_REMATCH[1]}
    st=OK; [[ $cur == never ]] || st=DIFF
    os_row transparent_hugepage "$cur" never "$st" reboot "$note"
  else
    os_row transparent_hugepage "-" never N/A - "$note"
  fi
}

# resolve the symlinks of a server path -> REPLY
real_path() {
  local p
  p=$(readlink -f -- "$OS_ROOT$1" 2>/dev/null) || p="$OS_ROOT$1"
  REPLY=${p#"$OS_ROOT"}
}

# find the filesystem holding a path -> M_SRC M_DIR M_TYPE M_OPTS
mount_of() {
  local path=$1 src dir type opts _rest
  M_SRC=""; M_DIR=""; M_TYPE=""; M_OPTS=""
  [[ -r $OS_ROOT/proc/mounts ]] || return 1
  while read -r src dir type opts _rest; do
    [[ $dir == / || $path == "$dir" || $path == "$dir"/* ]] || continue
    if (( ${#dir} >= ${#M_DIR} )); then M_SRC=$src; M_DIR=$dir; M_TYPE=$type; M_OPTS=$opts; fi
  done < "$OS_ROOT/proc/mounts"
  [[ -n $M_DIR ]]
}

# check_filesystem <label> <path>: filesystem type and mount options
check_filesystem() {
  local label=$1 path=$2 st=DIFF cur note="XFS mounted with noatime,nodiratime is recommended"
  if [[ ! -d $OS_ROOT$path ]]; then
    os_row "$label filesystem" "-" "xfs, noatime" N/A - "$note"; return 1
  fi
  real_path "$path"
  if ! mount_of "$REPLY"; then
    os_row "$label filesystem" "-" "xfs, noatime" N/A - "$note"; return 1
  fi
  if [[ ,$M_OPTS, == *,noatime,* ]]; then
    cur="$M_TYPE, noatime"
    [[ $M_TYPE == xfs ]] && st=OK
  else
    cur="$M_TYPE, atime"
  fi
  os_row "$label filesystem" "$cur ($M_DIR)" "xfs, noatime" "$st" root "$note"
}

# check_separate <label> <mount point of PGDATA> <mount point> <note>
check_separate() {
  local st=OK cur="own: $3"
  if [[ $3 == "$2" ]]; then st=DIFF; cur="same as PGDATA"; fi
  os_row "$1 separate from PGDATA" "$cur" "separate disk" "$st" root "$4"
}

# check_scheduler <label> <mount source device>
check_scheduler() {
  local label=$1 src=$2 dev sys sched rot=1 want st ra
  local note="SAN/HDD: mq-deadline; SSD/NVMe or cached storage: none"
  if [[ $src != /dev/* ]]; then
    os_row "$label I/O scheduler" "-" "none / mq-deadline" N/A - "$note"; return 0
  fi
  dev=$(readlink -f -- "$OS_ROOT$src" 2>/dev/null) || dev=$src
  dev=${dev##*/}
  sys=$OS_ROOT/sys/class/block/$dev
  # a partition has no queue of its own: use the whole disk
  [[ -r $sys/queue/scheduler ]] || sys=$(readlink -f -- "$sys/.." 2>/dev/null)
  if ! first_line "$sys/queue/scheduler"; then
    os_row "$label I/O scheduler" "-" "none / mq-deadline" N/A - "$note"; return 0
  fi
  sched=$REPLY
  [[ $sched =~ \[([a-z0-9_-]+)\] ]] && sched=${BASH_REMATCH[1]}
  first_line "$sys/queue/rotational" && rot=$REPLY
  if [[ $rot == 0 ]]; then want=none; else want=mq-deadline; fi
  if [[ $sched == "$want" ]]; then st=OK
  elif [[ $sched == none || $sched == mq-deadline ]]; then st=CHECK
  else st=DIFF; fi
  os_row "$label I/O scheduler ($dev)" "$sched" "$want" "$st" root "$note"
  if first_line "$sys/queue/read_ahead_kb"; then
    ra=$(( REPLY * 2 ))                        # in sectors, as "blockdev --getra" shows it
    st=OK; (( ra < 4096 || ra > 16384 )) && st=CHECK
    os_row "$label read-ahead (sectors)" "$ra" "4096 - 16384" "$st" root "raise it only if large sequential scans are common"
  fi
}

os_check_storage() {
  OS_CAT="OS: Account, disks and filesystems"
  local data=${DBV[data_directory]:-} owner uid mode st cur data_mnt="" data_src="" wal_src=""
  local wal log arch cmd size="" max_wal=${DBV[max_wal_size]:-} need _fs _rest
  if [[ -z $data || ! -d $OS_ROOT$data ]]; then
    os_row "data directory" "-" "-" N/A - "data_directory is unknown (needs a database connection as a pg_monitor member)"
    return 0
  fi
  owner=$(stat -c '%U:%G' -- "$OS_ROOT$data" 2>/dev/null)
  uid=$(stat -c '%u' -- "$OS_ROOT$data" 2>/dev/null)
  case $owner in postgres:postgres|enterprisedb:enterprisedb) st=OK ;; *) st=DIFF ;; esac
  os_row "PGDATA owner" "$owner (uid $uid)" "postgres:postgres" "$st" root \
    "EPAS uses enterprisedb:enterprisedb; use the same UID/GID on every node"
  mode=$(stat -c '%a' -- "$OS_ROOT$data" 2>/dev/null)
  case $mode in 700|750) st=OK ;; *) st=DIFF ;; esac
  os_row "PGDATA permission" "$mode" "700 or 750" "$st" root "the server does not start with other permissions"

  if check_filesystem PGDATA "$data"; then data_mnt=$M_DIR; data_src=$M_SRC; fi

  wal=$data/pg_wal
  if check_filesystem pg_wal "$wal"; then
    wal_src=$M_SRC
    [[ -n $data_mnt ]] && check_separate pg_wal "$data_mnt" "$M_DIR" "a slow WAL fsync delays every commit; use a separate LUN"
    if [[ $max_wal =~ ^[0-9]+$ ]]; then
      { read -r _rest; read -r _fs size _rest; } < <(df -P -B1 -- "$OS_ROOT$wal" 2>/dev/null)
      if [[ $size =~ ^[0-9]+$ ]]; then
        need=$(( max_wal * 1048576 * 2 ))      # max_wal_size is in MB
        st=OK; (( size < need )) && st=LOW
        to_gb "$size"; cur=$REPLY
        to_gb "$need"
        os_row "pg_wal filesystem size" "$cur" ">= $REPLY" "$st" root "at least max_wal_size x 2 plus headroom" "max_wal_size*2"
      fi
    fi
  fi

  log=${DBV[log_directory]:-}
  if [[ -n $log && -n $data_mnt ]]; then
    [[ $log == /* ]] || log=$data/$log
    if [[ -d $OS_ROOT$log ]]; then
      real_path "$log"
      mount_of "$REPLY" && check_separate log_directory "$data_mnt" "$M_DIR" "a burst of server logs must not fill the data disk"
    else
      os_row "log_directory separate from PGDATA" "-" "separate disk" N/A - "the log directory does not exist: $log"
    fi
  fi

  cmd=${DBV[archive_command]:-}
  local re='(/[^ ";|&<>]*)/%f'
  if [[ $cmd =~ $re && -n $data_mnt ]]; then
    arch=${BASH_REMATCH[1]}
    if [[ -d $OS_ROOT$arch ]]; then
      real_path "$arch"
      mount_of "$REPLY" && check_separate "WAL archive" "$data_mnt" "$M_DIR" "size it for daily WAL volume x days kept"
    else
      os_row "WAL archive separate from PGDATA" "-" "separate disk" N/A - "the archive directory does not exist: $arch"
    fi
  else
    os_row "WAL archive separate from PGDATA" "-" "separate disk" CHECK - "the archive directory cannot be told from archive_command"
  fi

  [[ -n $data_src ]] && check_scheduler PGDATA "$data_src"
  [[ -n $wal_src && $wal_src != "$data_src" ]] && check_scheduler pg_wal "$wal_src"
  return 0
}

# check_limit <label> <current> <minimum>
check_limit() {
  local st=OK
  if [[ $2 == unlimited ]]; then :
  elif [[ ! $2 =~ ^[0-9]+$ ]]; then st=N/A
  elif (( $2 < $3 )); then st=LOW
  fi
  os_row "$1" "${2:--}" ">= $3" "$st" restart "set it in the systemd unit (and /etc/security/limits.d for pg_ctl)"
}

os_check_limits() {
  OS_CAT="OS: Resource limits of the running server"
  local data=${DBV[data_directory]:-} pid="" proc line nofile="" nprocs="" core="" penv st cur
  if [[ -n $data ]] && first_line "$OS_ROOT$data/postmaster.pid"; then pid=${REPLY// /}; fi
  proc=$OS_ROOT/proc/$pid
  if [[ ! $pid =~ ^[0-9]+$ || ! -r $proc/limits ]]; then
    os_row "postmaster limits" "-" "-" N/A - "run as the postgres OS user so that postmaster.pid can be read"
    return 0
  fi
  while IFS= read -r line; do
    case $line in
      "Max open files"*) read -r _ _ _ nofile _ <<< "$line" ;;
      "Max processes"*) read -r _ _ nprocs _ <<< "$line" ;;
      "Max core file size"*) read -r _ _ _ _ core _ <<< "$line" ;;
    esac
  done < "$proc/limits"
  check_limit "open files (LimitNOFILE)" "$nofile" 524288
  check_limit "processes (LimitNPROC)" "$nprocs" 65535
  st=OK; [[ $core == unlimited ]] || st=DIFF
  os_row "core file size (LimitCORE)" "$core" unlimited "$st" restart "LimitCORE=infinity in the systemd unit"
  if first_line "$proc/oom_score_adj"; then
    st=OK; [[ $REPLY == -1000 ]] || st=DIFF
    os_row "postmaster oom_score_adj" "$REPLY" -1000 "$st" restart "OOMScoreAdjust=-1000 keeps the postmaster from being killed"
  fi
  local note="PG_OOM_ADJUST_FILE and PG_OOM_ADJUST_VALUE=0 let the OOM killer pick runaway backends"
  if [[ -r $proc/environ ]] && penv=$(tr '\0' '\n' < "$proc/environ" 2>/dev/null); then
    st=DIFF; cur="not set"
    if [[ $penv == *PG_OOM_ADJUST_FILE=* && $'\n'$penv$'\n' == *$'\n'PG_OOM_ADJUST_VALUE=0$'\n'* ]]; then st=OK; cur="set"; fi
    os_row "OOM adjust for backends" "$cur" set "$st" restart "$note"
  else
    os_row "OOM adjust for backends" "-" set N/A - "$note"
  fi
}

# service_state <unit> -> REPLY; fails when systemd cannot be asked
service_state() {
  REPLY=""
  command -v systemctl >/dev/null 2>&1 || return 1
  REPLY=$(systemctl is-active "$1" 2>/dev/null)
  case $REPLY in active|inactive|unknown|failed|activating|deactivating) return 0 ;; esac
  return 1
}

os_check_services() {
  OS_CAT="OS: Services and security"
  local f line cur st seen=0 found=0 note

  note="pam_limits applies the limits to login sessions"
  for f in "$OS_ROOT/etc/pam.d/login" "$OS_ROOT/etc/pam.d/system-auth"; do
    [[ -r $f ]] || continue
    seen=1
    grep -Eq '^[^#]*pam_limits\.so' "$f" && found=1
  done
  if (( ! seen )); then os_row "PAM pam_limits.so" "-" enabled N/A - "$note"
  elif (( found )); then os_row "PAM pam_limits.so" enabled enabled OK - "$note"
  else os_row "PAM pam_limits.so" "not found" enabled DIFF root "$note"; fi

  note="otherwise logging out can delete the server's shared memory and semaphores"
  seen=0; cur="(not set)"
  for f in "$OS_ROOT/etc/systemd/logind.conf" "$OS_ROOT"/etc/systemd/logind.conf.d/*.conf; do
    [[ -r $f ]] || continue
    seen=1
    while IFS= read -r line || [[ -n $line ]]; do
      [[ $line =~ ^[[:space:]]*RemoveIPC[[:space:]]*=[[:space:]]*([A-Za-z0-9]+) ]] && cur=${BASH_REMATCH[1],,}
    done < "$f"
  done
  if (( ! seen )); then os_row "RemoveIPC (logind)" "-" no N/A - "$note"
  else
    case $cur in no|false|off|0) st=OK ;; *) st=DIFF ;; esac
    os_row "RemoveIPC (logind)" "$cur" no "$st" root "$note"
  fi

  note="SELinux is normally disabled; if it must stay on, label the data/WAL paths and the port"
  cur=""
  if command -v getenforce >/dev/null 2>&1; then
    cur=$(getenforce 2>/dev/null)
  elif [[ -r $OS_ROOT/etc/selinux/config ]]; then
    while IFS= read -r line || [[ -n $line ]]; do
      [[ $line =~ ^SELINUX=([A-Za-z]+) ]] && cur=${BASH_REMATCH[1]}
    done < "$OS_ROOT/etc/selinux/config"
  fi
  case ${cur,,} in
    disabled) os_row SELinux "$cur" Disabled OK - "$note" ;;
    permissive) os_row SELinux "$cur" Disabled CHECK root "$note" ;;
    enforcing) os_row SELinux "$cur" Disabled DIFF reboot "$note" ;;
    *) os_row SELinux "-" Disabled N/A - "$note" ;;
  esac

  note="if firewalld stays on, open 5432 (PostgreSQL), 5444 (EPAS), 6432 (pgBouncer), 8008 (Patroni), 2379/2380 (etcd)"
  if ! service_state firewalld; then os_row firewalld "-" inactive N/A - "$note"
  elif [[ $REPLY == active ]]; then os_row firewalld active inactive CHECK root "$note"
  else os_row firewalld "$REPLY" inactive OK - "$note"; fi

  note="not needed on a database server"
  if ! service_state avahi-daemon; then os_row avahi-daemon "-" inactive N/A - "$note"
  elif [[ $REPLY == active ]]; then os_row avahi-daemon active inactive DIFF root "$note"
  else os_row avahi-daemon "$REPLY" inactive OK - "$note"; fi

  note="run without a graphical desktop"
  cur=""
  command -v systemctl >/dev/null 2>&1 && cur=$(systemctl get-default 2>/dev/null)
  if [[ $cur == multi-user.target ]]; then os_row "default target" "$cur" multi-user.target OK - "$note"
  elif [[ $cur == *.target ]]; then os_row "default target" "$cur" multi-user.target DIFF root "$note"
  else os_row "default target" "-" multi-user.target N/A - "$note"; fi

  note="NOZEROCONF=yes in /etc/sysconfig/network"
  f=$OS_ROOT/etc/sysconfig/network
  if [[ ! -r $f ]]; then os_row NOZEROCONF "-" yes N/A - "$note"
  elif grep -Eqi '^[[:space:]]*NOZEROCONF=["'\'']?yes' "$f"; then os_row NOZEROCONF yes yes OK - "$note"
  else os_row NOZEROCONF "(not set)" yes DIFF root "$note"; fi

  note="active-backup bonding is recommended"
  found=0
  for f in "$OS_ROOT"/proc/net/bonding/*; do
    [[ -r $f ]] || continue
    found=1; cur=""
    while IFS= read -r line; do
      [[ $line == "Bonding Mode:"* ]] && cur=${line#*: }
    done < "$f"
    st=DIFF; [[ $cur == *active-backup* ]] && st=OK
    os_row "bonding mode (${f##*/})" "$cur" active-backup "$st" root "$note"
  done
  (( found )) || os_row "bonding mode" "no bonding" active-backup N/A - "$note"
}

os_check_host() {
  OS_CAT="OS: Hostname, time and locale"
  local host="" f line st cur found=0 name
  local -a words
  if first_line "$OS_ROOT/proc/sys/kernel/hostname"; then
    host=$REPLY
    st=OK
    [[ $host == *_* || $host =~ [[:upper:]] ]] && st=DIFF
    os_row hostname "$host" "lower case, no _" "$st" root "do not use '_' or upper case letters in the hostname"
    f=$OS_ROOT/etc/hosts
    if [[ -r $f ]]; then
      while IFS= read -r line || [[ -n $line ]]; do
        line=${line%%#*}
        read -r -a words <<< "$line"
        for name in "${words[@]:1}"; do
          [[ $name == "$host" || $name == "${host%%.*}" ]] && found=1
        done
      done < "$f"
      if (( found )); then os_row "hostname in /etc/hosts" listed listed OK - "must match the hostname (also list every replication node)"
      else os_row "hostname in /etc/hosts" "not listed" listed DIFF root "must match the hostname (also list every replication node)"; fi
    fi
  fi

  cur=$(readlink -- "$OS_ROOT/etc/localtime" 2>/dev/null)
  if [[ $cur == *zoneinfo/* ]]; then
    cur=${cur##*zoneinfo/}
    st=OK; [[ $cur == Asia/Seoul ]] || st=DIFF
    os_row "OS time zone" "$cur" Asia/Seoul "$st" root "use the same time zone on every node"
  else
    os_row "OS time zone" "-" Asia/Seoul N/A - "use the same time zone on every node"
  fi

  local note="replication lag and Patroni/etcd leader election need synchronized clocks"
  if ! service_state chronyd; then os_row chronyd "-" active N/A - "$note"
  elif [[ $REPLY == active ]]; then os_row chronyd active active OK - "$note"
  else os_row chronyd "$REPLY" active DIFF root "$note"; fi
  f=$OS_ROOT/etc/chrony.conf
  note="slew the clock through a leap second instead of stepping it"
  if [[ ! -r $f ]]; then os_row "chrony leapsecmode" "-" slew N/A - "$note"
  elif grep -Eq '^[[:space:]]*leapsecmode[[:space:]]+slew' "$f"; then os_row "chrony leapsecmode" slew slew OK - "$note"
  else os_row "chrony leapsecmode" "(not set)" slew DIFF root "$note"; fi

  note="Korean locale package"
  if ! command -v rpm >/dev/null 2>&1; then os_row glibc-langpack-ko "-" installed N/A - "$note"
  elif rpm -q glibc-langpack-ko >/dev/null 2>&1; then os_row glibc-langpack-ko installed installed OK - "$note"
  else os_row glibc-langpack-ko "not installed" installed DIFF root "$note"; fi
  cur=$(getconf GNU_LIBC_VERSION 2>/dev/null)
  [[ -n $cur ]] && os_row "glibc version" "$cur" "same on all nodes" CHECK - \
    "primary and standby must use the same glibc, or text indexes can break (REINDEX after an OS upgrade)"
}

os_check_cpu_packages() {
  OS_CAT="OS: CPU profile and packages"
  local cur="" st p missing="" found=""
  local note="tuned-adm profile throughput-performance (or latency-performance); set the BIOS to maximum performance"
  if command -v tuned-adm >/dev/null 2>&1; then
    cur=$(tuned-adm active 2>/dev/null)
    if [[ $cur == *"active profile: "* ]]; then cur=${cur##*active profile: }; else cur=""; fi
  fi
  [[ -z $cur ]] && first_line "$OS_ROOT/etc/tuned/active_profile" && cur=$REPLY
  case $cur in
    throughput-performance|latency-performance) os_row "tuned profile" "$cur" throughput-performance OK - "$note" ;;
    "") os_row "tuned profile" "-" throughput-performance N/A - "$note" ;;
    *) os_row "tuned profile" "$cur" throughput-performance DIFF root "$note" ;;
  esac
  if first_line "$OS_ROOT/sys/devices/system/cpu/cpu0/cpufreq/scaling_governor"; then
    st=OK; [[ $REPLY == performance ]] || st=DIFF
    os_row "CPU frequency governor" "$REPLY" performance "$st" root "$note"
  fi

  note="libraries recommended for the server"
  if command -v rpm >/dev/null 2>&1; then
    for p in libicu lz4 libzstd readline zlib openssl perl python3 sysstat; do
      rpm -q "$p" >/dev/null 2>&1 || missing+="${missing:+,}$p"
    done
    if [[ -z $missing ]]; then os_row "required packages" "all installed" "all installed" OK - "$note"
    else os_row "required packages" "missing: $missing" "all installed" DIFF root "$note"; fi
  else
    os_row "required packages" "-" "all installed" N/A - "$note (checked with rpm)"
  fi
  for p in pgbackrest pgbouncer patroni etcd; do
    command -v "$p" >/dev/null 2>&1 && found+="${found:+,}$p"
  done
  st=CHECK
  [[ ,$found, == *,pgbackrest,* && ,$found, == *,pgbouncer,* ]] && st=OK
  os_row "operation tools" "${found:-none found}" "pgbackrest, pgbouncer" "$st" - "backup and pooling tools; patroni + etcd for HA"
}

collect_os_checks() {
  os_check_memory
  os_check_kernel
  os_check_hugepages
  os_check_storage
  os_check_limits
  os_check_services
  os_check_host
  os_check_cpu_packages
}

main() {
  parse_args "$@"
  local have_db=1
  if [[ $SECTION != os ]]; then
    [[ -r $REF_FILE ]] || die "cannot read the reference file: $REF_FILE"
    command -v "$PSQL" >/dev/null 2>&1 || die "psql not found: $PSQL (set PSQL=/path/to/psql)"
  fi
  detect_hardware

  export PGAPPNAME=pgparam
  export PGOPTIONS="-c default_transaction_read_only=on -c statement_timeout=10000"
  export PGCONNECT_TIMEOUT=5
  unset PGTZ PGDATESTYLE          # client environment must not hide the server values

  local args=(-X -q -A -t -w -F $'\x1f' -v ON_ERROR_STOP=1 -p "$DB_PORT" -U "$DB_USER" -d "$DB_NAME")
  [[ -n $DB_HOST ]] && args+=(-h "$DB_HOST")

  local info version="" can_read="" settings="" server
  if info=$("$PSQL" "${args[@]}" -c "SELECT current_setting('server_version'),
      pg_has_role(current_user, 'pg_read_all_settings', 'member')" 2>&1); then
    IFS=$'\x1f' read -r version can_read <<< "$info"
  elif [[ $SECTION == os ]]; then
    have_db=0
    printf 'pgparam: warning: cannot connect to the database; checks that need it show N/A\n' >&2
  else
    die "cannot connect to the database: ${info//$'\n'/ }"
  fi

  if (( have_db )); then
    [[ $can_read == t ]] || printf 'pgparam: warning: the role is not a member of pg_monitor / pg_read_all_settings; some parameters will show N/A\n' >&2
    settings=$("$PSQL" "${args[@]}" -c "SELECT lower(name), setting, coalesce(unit, ''), vartype, context,
        pending_restart, regexp_replace(current_setting(name), '[[:cntrl:]]+', ' ', 'g')
      FROM pg_settings" 2>&1) || die "cannot read pg_settings: ${settings//$'\n'/ }"
    server="PostgreSQL $version (port $DB_PORT)"
  else
    server="PostgreSQL not connected"
  fi

  if [[ $SECTION != db ]]; then
    local name value _rest
    while IFS=$'\x1f' read -r name value _rest; do
      [[ -n $name ]] && DBV[$name]=$value
    done <<< "$settings"
    collect_os_checks
  fi

  local color=0 reference=$REF_FILE refname=${REF_FILE##*/}
  [[ -t 1 && $FORMAT == table ]] && color=1
  if [[ $SECTION == os ]]; then reference=/dev/null; refname="OS recommendations"; fi

  LC_ALL=C awk \
    -v server="$server" \
    -v ram="$RAM_BYTES" -v cores="$CORES" -v tol="$MEM_TOLERANCE" \
    -v format="$FORMAT" -v only="$ONLY_ATTENTION" -v notes="$SHOW_NOTES" -v color="$color" \
    -v refname="$refname" \
    "$AWK_REPORT" <(printf '%s\n' "$settings") "$reference" <(printf '%s' "$OS_ROWS")
}

RAM_BYTES=0
main "$@"
