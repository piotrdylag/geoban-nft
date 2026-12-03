#!/usr/bin/env bash
# geoban - block whole countries (all traffic or chosen TCP ports) with nftables.
#
# Design: country lists go into nftables interval sets, so the kernel matches a
# packet with a tree lookup. Blocked clients are dropped before Apache/PHP ever
# see the connection. No proxy, no per-request cost, no log files.
#
# Usage: sudo geoban <command>
#
# Commands:
#   apply      download lists, validate, load rules now, save them for boot
#   print      build the ruleset and print it (nothing is changed)
#   status     per-country counters: new connections dropped (or counted)
#   remove     delete the rules and disable the boot/update units (pause;
#              'apply' loads the rules and enables the units again)
#   countries [name]
#              list country codes, or search them: geoban countries korea
#
# Options:
#   -h, --help     show this help
#   --version      show the geoban version
#
# Config:  /etc/geoban/geoban.conf  (shell syntax, owned by root), e.g.
#   COUNTRIES="xx yy zz"      # ISO 3166-1 alpha-2 codes
#   PROTECT="pl"              # codes that must never be blocked (your own country)
#   PORTS="all"               # all = every port/protocol, SSH included; or TCP list "80,443"
#   ALLOW="203.0.113.10 2001:db8::/32"   # never blocked: your IP, monitoring, payment callbacks
#   MODE="drop"               # drop = block now, count = only count matches (dry run)
#   IPV6="no"                 # yes = also block IPv6 ranges
#   URL4='https://www.ipdeny.com/ipblocks/data/countries/%s.zone'
#   URL6='https://www.ipdeny.com/ipv6/ipaddresses/blocks/%s.zone'
#   LOCAL_DIR=""              # offline: read $LOCAL_DIR/v4/<cc>.zone and v6/<cc>.zone
#
# Country data: ipdeny.com (free). Be considerate: refresh weekly, not every minute.
# No warranty. Test from outside your network before relying on it.
# License: MIT

set -euo pipefail
VERSION=0.1.0
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export LC_ALL=C

CONF="${GEOBAN_CONF:-/etc/geoban/geoban.conf}"
STATE_DIR="${GEOBAN_STATE_DIR:-/etc/geoban}"
RULES="$STATE_DIR/geoban.nft"
TABLE="geoban"
LOCK="${GEOBAN_LOCK:-/run/geoban.lock}"
# ISO 3166 code -> country name table shipped with tzdata (on nearly every system)
ISO_TAB="${GEOBAN_ISO_TAB:-/usr/share/zoneinfo/iso3166.tab}"

log()  { printf 'geoban: %s\n' "$*"; }
die()  { printf 'geoban: ERROR: %s\n' "$*" >&2; exit 1; }
need_root() { [[ $EUID -eq 0 ]] || die "run as root (use sudo)"; }
need() { command -v "$1" >/dev/null 2>&1 || die "missing command: $1"; }

usage() {
  sed -n '2,/^# License/p' "$0" | sed 's/^# \{0,1\}//' | head -n -1
}

# ------------------------------------------------------------- countries ----
iso_name() { # $1 = code -> prints the country name; 1 = unknown, 2 = no table
  [[ -r $ISO_TAB ]] || return 2
  awk -F'\t' -v c="${1^^}" '$1 == c { print $2; found = 1; exit } END { exit !found }' "$ISO_TAB"
}

check_code() { # $1 = lowercase code, $2 = setting name (for the message)
  local cc=$1 rc=0 hint=""
  [[ $cc =~ ^[a-z]{2}$ ]] || die "bad country code in $2: '$cc' (two letters, e.g. cn; search: geoban countries <name>)"
  iso_name "$cc" >/dev/null || rc=$?
  (( rc == 0 || rc == 2 )) && return 0          # rc 2: no table here, skip the name check
  case $cc in
    uk) hint=" (did you mean gb?)" ;;             # common mistakes: UK and Greece (EU uses EL)
    el) hint=" (did you mean gr?)" ;;
  esac
  die "unknown country code in $2: '$cc'$hint; search: geoban countries <name>"
}

cmd_countries() { # $1 = optional search text (part of the name, or a code)
  [[ -r $ISO_TAB ]] || die "$ISO_TAB not found (install tzdata); list: https://www.ipdeny.com/ipblocks/"
  local out
  out=$(awk -F'\t' -v q="${1:-}" '
    BEGIN { q = tolower(q) }
    /^#/ || NF < 2 { next }
    { c = tolower($1); if (q == "" || c == q || index(tolower($2), q)) printf "%s  %s\n", c, $2 }
  ' "$ISO_TAB" | sort)
  [[ -n $out ]] || die "no country matches '$1' (names are short, e.g. 'Britain (UK)', 'Korea (South)')"
  printf '%s\n' "$out"
}

# ---------------------------------------------------------------- config ----
load_config() {
  COUNTRIES=""; PROTECT=""; PORTS="all"; ALLOW=""; MODE="drop"; IPV6="no"
  URL4='https://www.ipdeny.com/ipblocks/data/countries/%s.zone'
  URL6='https://www.ipdeny.com/ipv6/ipaddresses/blocks/%s.zone'
  LOCAL_DIR=""

  [[ -r $CONF ]] || die "config not found or unreadable: $CONF"
  # the config is sourced as shell code, so it must not be writable by others
  if [[ -n $(find "$CONF" -maxdepth 0 \( \( ! -user root -a ! -user "$(id -un)" \) -o -perm /022 \) 2>/dev/null) ]]; then
    die "$CONF must be owned by root and not writable by group/others"
  fi
  # shellcheck disable=SC1090
  source "$CONF"

  COUNTRIES=${COUNTRIES,,}; COUNTRIES=${COUNTRIES//,/ }
  PROTECT=${PROTECT,,};     PROTECT=${PROTECT//,/ }
  # each code once: a repeated code would define the same set twice
  COUNTRIES=$(tr -s '[:space:]' '\n' <<<"$COUNTRIES" | awk 'NF && !seen[$0]++' | paste -sd ' ')
  [[ -n ${COUNTRIES// /} ]] || die "COUNTRIES is empty in $CONF"
  local cc p
  for p in $PROTECT; do check_code "$p" PROTECT; done
  for cc in $COUNTRIES; do
    check_code "$cc" COUNTRIES
    for p in $PROTECT; do
      [[ $cc == "$p" ]] && die "refusing to block protected country: $cc"
    done
  done

  PORTS=${PORTS// /}; PORTS=${PORTS,,}
  if [[ $PORTS == all ]]; then
    # whole-host block: SSH from blocked countries is dropped too, so keep your
    # admin IP in ALLOW. Already-open sessions survive (ct state rule).
    MATCH=""
  else
    [[ $PORTS =~ ^[0-9]+(,[0-9]+)*$ ]] || die "bad PORTS: '$PORTS' (use 'all' or a list like 80,443)"
    IFS=, read -ra PORT_ARR <<<"$PORTS"
    for p in "${PORT_ARR[@]}"; do
      (( p >= 1 && p <= 65535 )) || die "port out of range: $p"
    done
    # port mode: never lock yourself out of SSH by mistake
    if command -v ss >/dev/null 2>&1; then
      local sp
      for sp in $(ss -H -tlnp 2>/dev/null | awk '/"sshd"/ {n=split($4,a,":"); print a[n]}' | sort -u); do
        for p in "${PORT_ARR[@]}"; do
          [[ $p == "$sp" ]] && die "PORTS includes the sshd port ($sp); refusing (set PORTS=\"all\" to block everything on purpose)"
        done
      done
    fi
    MATCH="tcp dport { ${PORTS//,/, } } "
  fi

  case $MODE in
    drop)  ACTION=" drop" ;;
    count) ACTION="" ;;
    *) die "MODE must be 'drop' or 'count'" ;;
  esac
  case $IPV6 in yes|no) ;; *) die "IPV6 must be 'yes' or 'no'" ;; esac

  A4=(); A6=()
  local a
  for a in ${ALLOW//,/ }; do
    if [[ $a =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}(/[0-9]{1,2})?$ ]]; then
      A4+=("$a")
    elif [[ $a == *:* && $a =~ ^[0-9a-fA-F:]+(/[0-9]{1,3})?$ ]]; then
      A6+=("$a")
    else
      die "bad ALLOW entry: '$a'"
    fi
  done
}

# ----------------------------------------------------------------- lists ----
# Every list is downloaded completely and checked before anything is built. One
# bad list stops the whole run: a file cut in the middle of a line could turn
# 1.2.3.0/24 into 1.2.3.0/2 and block a large part of the Internet.
PARALLEL=4                # downloads at the same time
TRIES=3                   # attempts per list
WORK=""; PIDS=()

cleanup() { # EXIT trap; uses globals only, it runs outside any function
  local p
  for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null || true; done
  [[ -z $WORK ]] || rm -rf -- "$WORK"
}

make_work() { # temporary directory, always removed on exit (also on Ctrl-C)
  WORK=$(mktemp -d)
  trap cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
}

say() { printf 'geoban: %s\n' "$*" >&2; }   # progress: stderr, so 'print' output stays clean

zone_url() { # $1 = country code, $2 = 4|6
  # shellcheck disable=SC2059
  if [[ $2 == 4 ]]; then printf "$URL4" "$1"; else printf "$URL6" "$1"; fi
}

fetch_job() { # $1 = url, $2 = file base; background job: leaves $2.zone + $2.ok, or $2.err
  local url=$1 base=$2 try rc code cpid=""
  trap '[[ -z $cpid ]] || kill "$cpid" 2>/dev/null; exit 1' TERM
  for (( try = 1; try <= TRIES; try++ )); do
    (( try == 1 )) || sleep 2
    rm -f "$base.zone"                # never continue a partial file: start from zero
    # HTTP/1.1: the server cut some HTTP/2 transfers short (curl error 92)
    curl -fsS --http1.1 --connect-timeout 15 --speed-limit 100 --speed-time 30 --max-time 300 \
      -o "$base.zone" -w '%{http_code}' "$url" >"$base.code" 2>"$base.err.tmp" &
    cpid=$!
    rc=0; wait "$cpid" || rc=$?
    cpid=""
    if (( rc == 0 )); then : >"$base.ok"; return 0; fi
    code=$(cat "$base.code")
    [[ $code == 404 ]] && break       # no such list: trying again will not help
  done
  mv "$base.err.tmp" "$base.err"
}

download_all() { # arguments: "cc fam" pairs; files end up in $WORK/<cc>.<fam>.zone
  local -a queue=("$@") running=() next=()
  local total=$# done_n=0 i=0 job base start=$SECONDS t0 shown=-1 tty=0 names
  local -A pid_of=() began=()
  [[ -t 2 ]] && tty=1
  say "downloading $total country list(s), $PARALLEL at a time. This can take a few minutes, please wait."
  while (( done_n < total )); do
    while (( i < total && ${#running[@]} < PARALLEL )); do
      job=${queue[i]}; i=$(( i + 1 ))
      base="$WORK/${job% *}.${job#* }"
      # 9>&-: a download must never hold the lock
      fetch_job "$(zone_url "${job% *}" "${job#* }")" "$base" 9>&- &
      pid_of[$job]=$!; PIDS+=("$!"); began[$job]=$SECONDS
      running+=("$job")
    done
    next=()
    for job in "${running[@]}"; do
      if kill -0 "${pid_of[$job]}" 2>/dev/null; then next+=("$job"); continue; fi
      wait "${pid_of[$job]}" || true
      base="$WORK/${job% *}.${job#* }"
      (( tty )) && printf '\r\033[K' >&2
      if [[ ! -e $base.ok ]]; then
        die "download failed: ${job% *} IPv${job#* } ($(tail -n 1 "$base.err" 2>/dev/null || echo 'job was killed')); nothing was changed"
      fi
      done_n=$(( done_n + 1 )); t0=${began[$job]}
      say "[$done_n/$total] ${job% *} IPv${job#* } downloaded ($(wc -l <"$base.zone") ranges, $(( SECONDS - t0 )) s)"
    done
    running=("${next[@]}")
    (( done_n < total )) || break
    if (( tty && SECONDS != shown )); then   # terminal only: a live line, so it never looks stuck
      shown=$SECONDS; names=""
      for job in "${running[@]}"; do names+=" ${job/ /\/v}"; done
      printf '\r\033[Kgeoban: %s/%s done, %s s, downloading:%s' "$done_n" "$total" "$(( SECONDS - start ))" "$names" >&2
    fi
    sleep 0.2
  done
  PIDS=()
  say "all lists downloaded in $(( SECONDS - start )) s"
}

zone_list() { # $1 = country code, $2 = 4|6, $3 = file ; prints its sorted unique CIDRs
  local cc=$1 fam=$2 file=$3 re min bad
  local what="IPv$fam list for '$cc'"
  [[ -s $file ]] || die "$what is missing or empty; nothing was changed"
  # no newline at the end = the last line may be cut
  [[ -z $(tail -c 1 "$file") ]] || die "$what is incomplete (last line has no end); nothing was changed"
  if [[ $fam == 4 ]]; then
    re='^([0-9]{1,3}\.){3}[0-9]{1,3}/([0-9]|[12][0-9]|3[0-2])$'; min=8
  else
    re='^[0-9a-fA-F:]*:[0-9a-fA-F:]*/([0-9]|[1-9][0-9]|1[01][0-9]|12[0-8])$'; min=16
  fi
  # comments and empty lines are fine, anything else must be a network
  # no early exit in these pipes: with pipefail, SIGPIPE would look like "no bad line"
  # (grep for the pattern: mawk, the default awk on Ubuntu 24.04, has no {1,3})
  bad=$(tr -d '\r' <"$file" | { grep -vE "$re" || true; } | awk '!/^[ \t]*(#.*)?$/ && !n++ { print }')
  [[ -z $bad ]] || die "$what has an invalid line: '${bad:0:60}'; nothing was changed"
  bad=$(tr -d '\r' <"$file" | awk -F/ -v min="$min" '!/^[ \t]*(#.*)?$/ && $2 + 0 < min && !n++ { print }')
  [[ -z $bad ]] || die "$what has an implausibly large network: $bad; nothing was changed"
  tr -d '\r' <"$file" | grep -E "$re" | sort -u || die "$what has no networks; nothing was changed"
}

# --------------------------------------------------------------- ruleset ----
# One set pair and one rule per country (block4_cn, block6_cn, ...), so every
# country has its own counter. A few set lookups per NEW connection cost nothing
# measurable; established traffic is accepted before any of them.
emit_set() { # $1 name, $2 type, $3 elements (may contain newlines, may be empty)
  printf '  set %s {\n    type %s\n    flags interval\n    auto-merge\n' "$1" "$2"
  if [[ -n $3 ]]; then
    printf '    elements = {\n%s\n    }\n' "$3"
  fi
  printf '  }\n'
}

commas() { sed '$!s/$/,/'; } # comma after every line except the last

declare -A V4=() V6=() PREV=()

live_mode() { # $1 = rules of the live input chain -> drop | count
  if grep -Eq '@block[46]_[a-z]{2} counter.* drop' <<<"$1"; then echo drop; else echo count; fi
}

read_counters() { # PREV["4 cn"]="packets bytes" from the live ruleset, if any
  local rules fam cc pk by
  rules=$(nft list chain inet "$TABLE" input 2>/dev/null) || return 0
  # a new MODE starts from zero, so "dropped" never includes packets only counted
  if [[ $(live_mode "$rules") != "$MODE" ]]; then
    log "mode changed to $MODE: counters start from zero"
    return 0
  fi
  while read -r fam cc pk by; do
    PREV["$fam $cc"]="$pk $by"
  done < <(parse_counters <<<"$rules")
}

parse_counters() { # rule lines on stdin -> "fam cc packets bytes"
  sed -nE 's/.*@block([46])_([a-z]{2}) counter packets ([0-9]+) bytes ([0-9]+).*/\1 \2 \3 \4/p'
}

counter_for() { # $1 = "4 cn" -> nft counter statement, carrying over old values
  local v=${PREV[$1]:-}
  if [[ -n $v ]]; then printf 'counter packets %s bytes %s' "${v% *}" "${v#* }"; else printf 'counter'; fi
}

build() { # uses V4/V6 (per country) and PREV (old counter values, may be empty)
  local cc fam
  printf 'table inet %s\n' "$TABLE"
  printf 'delete table inet %s\n' "$TABLE"
  printf 'table inet %s {\n' "$TABLE"
  local e4="" e6=""
  if (( ${#A4[@]} )); then e4=$(printf '%s\n' "${A4[@]}" | commas); fi
  if (( ${#A6[@]} )); then e6=$(printf '%s\n' "${A6[@]}" | commas); fi
  emit_set allow4 ipv4_addr "$e4"
  emit_set allow6 ipv6_addr "$e6"
  for cc in $COUNTRIES; do
    emit_set "block4_$cc" ipv4_addr "$(printf '%s\n' "${V4[$cc]}" | commas)"
    if [[ $IPV6 == yes ]]; then
      emit_set "block6_$cc" ipv6_addr "$(printf '%s\n' "${V6[$cc]}" | commas)"
    fi
  done
  printf '  chain input {\n'
  printf '    type filter hook input priority -150; policy accept;\n'
  # replies to connections this host opened (APIs, mirrors, DNS) must pass,
  # and already-open sessions are not cut. Only new traffic is checked below.
  printf '    ct state established,related accept\n'
  printf '    %sip saddr @allow4 accept\n' "$MATCH"
  printf '    %sip6 saddr @allow6 accept\n' "$MATCH"
  for cc in $COUNTRIES; do
    printf '    %sip saddr @block4_%s %s%s\n' "$MATCH" "$cc" "$(counter_for "4 $cc")" "$ACTION"
    if [[ $IPV6 == yes ]]; then
      printf '    %sip6 saddr @block6_%s %s%s\n' "$MATCH" "$cc" "$(counter_for "6 $cc")" "$ACTION"
    fi
  done
  printf '  }\n}\n'
}

prepare() { # fills V4[cc], V6[cc]; call make_work first
  local cc fam job file
  local -a jobs=()
  for cc in $COUNTRIES; do
    jobs+=("$cc 4")
    [[ $IPV6 == yes ]] && jobs+=("$cc 6")
  done
  if [[ -z $LOCAL_DIR ]]; then
    need curl
    download_all "${jobs[@]}"
  fi
  say "checking lists..."
  for job in "${jobs[@]}"; do
    cc=${job% *}; fam=${job#* }
    if [[ -n $LOCAL_DIR ]]; then file="$LOCAL_DIR/v$fam/$cc.zone"; else file="$WORK/$cc.$fam.zone"; fi
    if [[ $fam == 4 ]]; then V4[$cc]=$(zone_list "$cc" 4 "$file"); else V6[$cc]=$(zone_list "$cc" 6 "$file"); fi
  done
}

# -------------------------------------------------------------- commands ----
cmd_print() {
  load_config
  make_work
  prepare
  build
}

cmd_apply() {
  need_root; need nft; need flock
  exec 9>"$LOCK"
  flock -n 9 || die "another geoban run is in progress"
  load_config
  make_work
  prepare

  local live="$WORK/live.nft" boot="$WORK/boot.nft"
  say "loading rules..."
  build > "$boot"              # boot copy: counters start at zero after a reboot
  read_counters
  build > "$live"              # live copy: keeps the per-country counts across refreshes

  nft -c -f "$live" || die "generated ruleset failed validation; nothing was changed"
  nft -f "$live"    || die "loading the ruleset failed"     # atomic: all or nothing
  mkdir -p "$STATE_DIR"
  install -m 600 "$boot" "$RULES"                           # reloaded at boot by geoban.service

  # after 'geoban remove' the units are disabled; apply turns them back on
  # (only when the installer created them, so test runs never touch systemd)
  if [[ -e /etc/systemd/system/geoban.service ]] && command -v systemctl >/dev/null 2>&1; then
    systemctl is-enabled -q geoban.service 2>/dev/null || systemctl enable -q geoban.service \
      || log "warning: could not enable geoban.service (rules will not survive a reboot)"
    systemctl is-enabled -q geoban-update.timer 2>/dev/null || systemctl enable -q --now geoban-update.timer \
      || log "warning: could not enable geoban-update.timer (no weekly refresh)"
  fi

  local cc n4=0 n6=0
  for cc in $COUNTRIES; do
    n4=$(( n4 + $(printf '%s\n' "${V4[$cc]}" | wc -l) ))
    [[ $IPV6 == yes ]] && n6=$(( n6 + $(printf '%s\n' "${V6[$cc]}" | wc -l) ))
  done
  log "active. countries: $COUNTRIES | IPv4 ranges: $n4 | IPv6 ranges: $n6 | ports: $PORTS | mode: $MODE"
  [[ $MODE == count ]] && log "count mode: nothing is blocked yet. Set MODE=\"drop\" and run apply again."
  return 0
}

human() { # bytes -> 1.2 MB
  awk -v b="$1" 'BEGIN { split("B KB MB GB TB", u); i = 1; while (b >= 1000 && i < 5) { b /= 1000; i++ }
                         printf (i == 1 ? "%d %s" : "%.1f %s"), b, u[i] }'
}

cmd_status() {
  need_root; need nft
  local rules mode="drop" what="were dropped" cc pk by name tp=0 tb=0
  if ! rules=$(nft list chain inet "$TABLE" input 2>/dev/null); then
    echo "geoban is not active (start: sudo geoban apply)"
    return 1
  fi
  [[ $(live_mode "$rules") == drop ]] || { mode="count"; what="would be dropped"; }
  printf 'geoban is active, mode: %s. New connections that %s:\n\n' "$mode" "$what"
  printf '  %-28s %12s %10s\n' "COUNTRY" "PACKETS" "BYTES"
  while read -r pk by cc; do
    name=$(iso_name "$cc" 2>/dev/null) || name=""
    printf '  %-28s %12s %10s\n' "$cc  ${name:0:24}" "$pk" "$(human "$by")"
    tp=$(( tp + pk )); tb=$(( tb + by ))
  done < <(parse_counters <<<"$rules" |
           awk '{ p[$2] += $3; b[$2] += $4 } END { for (c in p) print p[c], b[c], c }' | sort -k1,1nr -k3)
  printf '  %-28s %12s %10s\n\n' "total" "$tp" "$(human "$tb")"
  echo "IPv4 + IPv6 combined. Counters reset at reboot, 'geoban remove' or a MODE change, not at apply."
  echo "Raw rules: sudo nft list chain inet $TABLE input"
}

cmd_remove() {
  need_root
  if nft list table inet "$TABLE" >/dev/null 2>&1; then
    nft delete table inet "$TABLE"
    log "live rules removed"
  fi
  rm -f "$RULES"
  if command -v systemctl >/dev/null 2>&1; then
    systemctl disable --now geoban.service geoban-update.timer >/dev/null 2>&1 || true
  fi
  log "boot and update units disabled. Config kept at $CONF"
}

if [[ ${1:-} == countries ]]; then
  [[ $# -le 2 ]] || die "usage: geoban countries [name]  (quote names with spaces)"
  cmd_countries "${2:-}"; exit
fi
[[ $# -le 1 ]] || die "too many arguments (see geoban --help)"
case "${1:-}" in
  apply)         cmd_apply ;;
  print)         cmd_print ;;
  status)        cmd_status ;;
  remove)        cmd_remove ;;
  -h|--help)     usage ;;
  --version)     echo "geoban $VERSION" ;;
  "")            usage; exit 2 ;;
  *)             die "unknown command: $1 (see geoban --help)" ;;
esac
