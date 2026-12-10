#!/usr/bin/env bash
# =============================================================================
# pgparam.sh - compare the parameters of a running PostgreSQL server with the
#              recommended values and print the result as a table
#
# Requires: bash 4.3+, psql, awk / run locally on the DB server (RAM and CPU
#           count are read from this machine)
# Read-only: it only queries pg_settings. It never changes any parameter.
#
# Usage:
#   pgparam.sh [-d db] [-U user] [-p port] [-h socket_dir]
#              [-r reference.csv] [-m ram_gb] [-c cpu_cores]
#              [-f table|md|csv] [-x] [-v] [--help]
#
#   e.g. pgparam.sh                         # table on the terminal
#        pgparam.sh -x -v                   # only rows needing attention, with notes
#        pgparam.sh -f md > report.md       # Markdown report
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
ONLY_ATTENTION=0
SHOW_NOTES=0
MEM_TOLERANCE=0.10            # calculated memory values within +-10% count as OK

die() { printf 'pgparam: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<EOF
pgparam ${PGPARAM_VERSION} - compare PostgreSQL parameters with recommended values (read-only)

Usage: pgparam.sh [-d db] [-U user] [-p port] [-h socket_dir]
                  [-r reference.csv] [-m ram_gb] [-c cpu_cores]
                  [-f table|md|csv] [-x] [-v] [--help]

  -d db          database to connect to (default: \$PGDATABASE or postgres)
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
  N/A    the server has no such parameter (e.g. EPAS-only parameters on PostgreSQL)

APPLY shows what a change needs: restart, reload, or PENDING (already changed,
waiting for a restart). Set PSQL=/path/to/psql to use another client binary.
EOF
}

parse_args() {
  local opt a
  for a in "$@"; do
    case $a in --help) usage; exit 0 ;; esac
  done
  while getopts ':d:U:p:h:r:m:c:f:xv' opt; do
    case $opt in
      d) DB_NAME=$OPTARG ;;
      U) DB_USER=$OPTARG ;;
      p) DB_PORT=$OPTARG ;;
      h) DB_HOST=$OPTARG ;;
      r) REF_FILE=$OPTARG ;;
      m) RAM_GB=$OPTARG ;;
      c) CORES=$OPTARG ;;
      f) FORMAT=$OPTARG ;;
      x) ONLY_ATTENTION=1 ;;
      v) SHOW_NOTES=1 ;;
      :) die "option -$OPTARG requires a value (see --help)" ;;
      *) die "unknown option: -$OPTARG (see --help)" ;;
    esac
  done
  case $FORMAT in table|md|csv) ;; *) die "-f must be table, md or csv: $FORMAT" ;; esac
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
    [[ -r /proc/meminfo ]] || die "cannot read /proc/meminfo (give the RAM size with -m)"
    while read -r key val _rest; do
      if [[ $key == MemTotal: ]]; then kb=$val; break; fi
    done < /proc/meminfo
    [[ $kb =~ ^[0-9]+$ ]] || die "cannot read MemTotal (give the RAM size with -m)"
    RAM_BYTES=$(( kb * 1024 ))
  fi
  if [[ -z $CORES ]]; then
    CORES=$(nproc 2>/dev/null) || CORES=""
    [[ $CORES =~ ^[1-9][0-9]*$ ]] || die "cannot detect the CPU count (give it with -c)"
  fi
}

# The awk program reads two inputs: the pg_settings dump, then the reference CSV.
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
  summary = sprintf("%d parameters: OK %d, LOW %d, HIGH %d, DIFF %d, CHECK %d, N/A %d", total,
                    count["OK"], count["LOW"], count["HIGH"], count["DIFF"], count["CHECK"], count["N/A"])
  if (format == "table") print "\nSummary: " summary
  else if (format == "md") print "\n**Summary:** " summary
}
'

main() {
  parse_args "$@"
  [[ -r $REF_FILE ]] || die "cannot read the reference file: $REF_FILE"
  command -v "$PSQL" >/dev/null 2>&1 || die "psql not found: $PSQL (set PSQL=/path/to/psql)"
  detect_hardware

  export PGAPPNAME=pgparam
  export PGOPTIONS="-c default_transaction_read_only=on -c statement_timeout=10000"
  export PGCONNECT_TIMEOUT=5
  unset PGTZ PGDATESTYLE          # client environment must not hide the server values

  local args=(-X -q -A -t -w -F $'\x1f' -v ON_ERROR_STOP=1 -p "$DB_PORT" -U "$DB_USER" -d "$DB_NAME")
  [[ -n $DB_HOST ]] && args+=(-h "$DB_HOST")

  local info version can_read settings
  info=$("$PSQL" "${args[@]}" -c "SELECT current_setting('server_version'),
      pg_has_role(current_user, 'pg_read_all_settings', 'member')" 2>&1) \
    || die "cannot connect to the database: ${info//$'\n'/ }"
  IFS=$'\x1f' read -r version can_read <<< "$info"
  [[ $can_read == t ]] || printf 'pgparam: warning: the role is not a member of pg_monitor / pg_read_all_settings; some parameters will show N/A\n' >&2

  settings=$("$PSQL" "${args[@]}" -c "SELECT lower(name), setting, coalesce(unit, ''), vartype, context,
      pending_restart, regexp_replace(current_setting(name), '[[:cntrl:]]+', ' ', 'g')
    FROM pg_settings" 2>&1) || die "cannot read pg_settings: ${settings//$'\n'/ }"

  local color=0
  [[ -t 1 && $FORMAT == table ]] && color=1

  LC_ALL=C awk \
    -v server="PostgreSQL $version (port $DB_PORT)" \
    -v ram="$RAM_BYTES" -v cores="$CORES" -v tol="$MEM_TOLERANCE" \
    -v format="$FORMAT" -v only="$ONLY_ATTENTION" -v notes="$SHOW_NOTES" -v color="$color" \
    -v refname="${REF_FILE##*/}" \
    "$AWK_REPORT" <(printf '%s\n' "$settings") "$REF_FILE"
}

RAM_BYTES=0
main "$@"
