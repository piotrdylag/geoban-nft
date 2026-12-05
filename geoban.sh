#!/usr/bin/env bash
# geoban - block whole countries (all traffic or chosen TCP ports) with nftables.
#
# Design: country lists go into nftables interval sets, so the kernel matches a
# packet with a tree lookup. Blocked clients are dropped before Apache/PHP ever
# see the connection. No proxy, no per-request cost, no per-packet logs.
#
# Usage: sudo geoban <command>
#
# Commands:
#   apply [--refresh]
#              load the rules now and save them for boot. Country lists are
#              stored and reused for 7 days; --refresh downloads them all again
#              (the weekly timer does that)
#   print      build the ruleset and print it (nothing is changed)
#   status     per-country counters: new connections dropped (or counted)
#   remove     delete the rules and the IP list, disable the units (pause;
#              'apply' loads the rules and enables the units again)
#   ips [cc] [--plain]
#              source addresses seen in the last TRACK_HOURS (needs TRACK_IPS="yes"),
#              most hits first; --plain prints only the addresses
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
#   TRACK_IPS="no"            # yes = keep a list of matched source IPs (personal data!)
#   TRACK_HOURS="24"          # forget an address this long after its last packet
#   TRACK_MAX="16384"         # most addresses to keep (limits RAM and file size)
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
# checked country lists, reused by 'apply' so a config change needs no download
CACHE_DIR="${GEOBAN_CACHE_DIR:-/var/lib/geoban/lists}"
CACHE_DAYS=7              # younger lists are used without downloading
STALE_DAYS=30             # if a download fails, a stored list up to this age is used instead
REFRESH=0                 # 1 = 'apply --refresh': download every list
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
  LOCAL_DIR=""; TRACK_IPS="no"; TRACK_HOURS="24"; TRACK_MAX="16384"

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
    drop)  ACTION=" drop"; TRACK_JUMP="goto"; TRACK_PREFIX="drop" ;;
    count) ACTION="";      TRACK_JUMP="jump"; TRACK_PREFIX="seen" ;;
    *) die "MODE must be 'drop' or 'count'" ;;
  esac
  case $IPV6 in yes|no) ;; *) die "IPV6 must be 'yes' or 'no'" ;; esac

  case $TRACK_IPS in yes|no) ;; *) die "TRACK_IPS must be 'yes' or 'no'" ;; esac
  [[ $TRACK_HOURS =~ ^[1-9][0-9]{0,2}$ ]] || die "TRACK_HOURS must be 1-720"
  (( TRACK_HOURS <= 720 )) || die "TRACK_HOURS must be 1-720"
  [[ $TRACK_MAX =~ ^[1-9][0-9]{0,6}$ ]] || die "TRACK_MAX must be 64-262144"
  (( TRACK_MAX >= 64 && TRACK_MAX <= 262144 )) || die "TRACK_MAX must be 64-262144"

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
# Every list is downloaded completely and checked before anything is built. A
# bad list is never used: a file cut in the middle of a line could turn
# 1.2.3.0/24 into 1.2.3.0/2 and block a large part of the Internet. If a download
# fails, the stored copy from an earlier run is used; without one, the run stops
# (exception: a country the source has no IPv6 list for, see prepare).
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
    (( try == 1 )) || sleep $(( try * try * 2 ))   # 8 s, then 18 s: give a busy server time
    rm -f "$base.zone"                # never continue a partial file: start from zero
    # HTTP/1.1: the server cut some HTTP/2 transfers short (curl error 92).
    # --connect-timeout includes the TLS handshake, which took 6-11 s at ipdeny.com
    curl -fsS --http1.1 --connect-timeout 60 --speed-limit 100 --speed-time 30 --max-time 300 \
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

download_all() { # arguments: "cc fam" pairs; leaves $WORK/<cc>.<fam>.zone + .ok, or .err + .code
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
      done_n=$(( done_n + 1 )); t0=${began[$job]}
      if [[ -e $base.ok ]]; then
        say "[$done_n/$total] ${job% *} IPv${job#* } downloaded ($(wc -l <"$base.zone") ranges, $(( SECONDS - t0 )) s)"
      else                          # prepare decides: stored copy, no IPv6 list, or stop
        [[ -e $base.err ]] || echo "job was killed" >"$base.err"
        say "[$done_n/$total] ${job% *} IPv${job#* } download FAILED: $(tail -n 1 "$base.err")"
      fi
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
  say "downloads finished in $(( SECONDS - start )) s"
}

cache_file() { echo "$CACHE_DIR/$1.$2.zone"; }       # $1 = country code, $2 = 4|6

cache_age() { # $1 = file -> age in whole days (fails if missing)
  local m
  m=$(stat -c %Y "$1" 2>/dev/null) || return 1
  echo $(( ( $(date +%s) - m ) / 86400 ))
}

save_cache() { # store the lists this run downloaded and used; drop countries no longer configured
  local job f keep=" "
  for job in "$@"; do keep+="${job/ /.}.zone "; done
  ( umask 022; mkdir -p "$CACHE_DIR" ) || { say "warning: cannot create $CACHE_DIR, lists not stored"; return 0; }
  for job in "$@"; do
    f="$WORK/${job/ /.}.zone"
    [[ -e ${f%.zone}.ok ]] || continue                 # not downloaded this time
    # copy, then rename: a crash never leaves a half-written list behind
    { install -m 644 "$f" "$CACHE_DIR/.new" && mv -f "$CACHE_DIR/.new" "$CACHE_DIR/${job/ /.}.zone"; } \
      || say "warning: could not store the ${job% *} IPv${job#* } list"
  done
  for f in "$CACHE_DIR"/*.zone; do
    [[ -e $f && $keep != *" ${f##*/} "* ]] && rm -f -- "$f"
  done
  return 0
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

# The update is its own rule: when the set is full it only ends that rule, and the
# drop in the next rule still happens.
emit_track() { # $1 = 4|6, $2 = maximum entries, $3 = key
  printf '  set track%s {\n    type ipv%s_addr\n    size %s\n    flags dynamic,timeout\n    timeout %sh\n    counter\n  }\n' \
    "$1" "$1" "$2" "$TRACK_HOURS"
  printf '  chain %s%s {\n    update @track%s { %s }\n' "$TRACK_PREFIX" "$1" "$1" "$3"
  [[ $TRACK_PREFIX == drop ]] && printf '    drop\n'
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
  local act4=$ACTION act6=$ACTION
  if [[ $TRACK_IPS == yes ]]; then
    # one entry per address (IPv6: per /64). TRACK_MAX is shared by both families.
    local max4=$TRACK_MAX max6=$(( TRACK_MAX / 4 ))
    if [[ $IPV6 == yes ]]; then max4=$(( TRACK_MAX - max6 )); fi
    emit_track 4 "$max4" 'ip saddr'
    act4=" $TRACK_JUMP ${TRACK_PREFIX}4"
    if [[ $IPV6 == yes ]]; then
      emit_track 6 "$max6" 'ip6 saddr and ffff:ffff:ffff:ffff::'
      act6=" $TRACK_JUMP ${TRACK_PREFIX}6"
    fi
  fi
  printf '  chain input {\n'
  printf '    type filter hook input priority -150; policy accept;\n'
  # replies to connections this host opened (APIs, mirrors, DNS) must pass,
  # and already-open sessions are not cut. Only new traffic is checked below.
  printf '    ct state established,related accept\n'
  printf '    %sip saddr @allow4 accept\n' "$MATCH"
  printf '    %sip6 saddr @allow6 accept\n' "$MATCH"
  for cc in $COUNTRIES; do
    printf '    %sip saddr @block4_%s %s%s\n' "$MATCH" "$cc" "$(counter_for "4 $cc")" "$act4"
    if [[ $IPV6 == yes ]]; then
      printf '    %sip6 saddr @block6_%s %s%s\n' "$MATCH" "$cc" "$(counter_for "6 $cc")" "$act6"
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
  JOBS=("${jobs[@]}")
  declare -gA SRC=()             # where each list comes from: dl, cache, none (no IPv6 list) or a path
  if [[ -n $LOCAL_DIR ]]; then
    for job in "${jobs[@]}"; do SRC[$job]="$LOCAL_DIR/v${job#* }/${job% *}.zone"; done
  else
    local -a get=()
    local age oldest=-1
    for job in "${jobs[@]}"; do
      age=$(cache_age "$(cache_file "${job% *}" "${job#* }")") || age=""
      if (( ! REFRESH )) && [[ -n $age ]] && (( age < CACHE_DAYS )); then
        SRC[$job]=cache; (( age > oldest )) && oldest=$age
      else
        get+=("$job")
      fi
    done
    if (( ${#get[@]} < ${#jobs[@]} )); then
      if (( oldest == 0 )); then age="downloaded today"; else age="up to $oldest day(s) old"; fi
      say "using $(( ${#jobs[@]} - ${#get[@]} )) stored list(s), $age (download again: sudo geoban apply --refresh)"
    fi
    if (( ${#get[@]} )); then
      need curl
      download_all "${get[@]}"
      for job in "${get[@]}"; do
        file="$WORK/${job/ /.}"
        if [[ -e $file.ok ]]; then SRC[$job]=dl; continue; fi
        cc=${job% *}; fam=${job#* }
        age=$(cache_age "$(cache_file "$cc" "$fam")") || age=""
        if [[ -n $age ]] && (( age <= STALE_DAYS )); then
          say "warning: using the stored $cc IPv$fam list from $age day(s) ago instead"
          SRC[$job]=cache
        elif [[ $fam == 6 && $(cat "$file.code" 2>/dev/null) == 404 ]]; then
          # the source has no IPv6 list for some countries (e.g. kp, er): nothing to block there
          say "warning: no IPv6 list for '$cc' at the source; IPv6 from $cc is not blocked"
          SRC[$job]=none
        else
          die "download failed: $cc IPv$fam ($(tail -n 1 "$file.err")) and no stored copy; nothing was changed"
        fi
      done
    fi
  fi
  say "checking lists..."
  for job in "${jobs[@]}"; do
    cc=${job% *}; fam=${job#* }
    case ${SRC[$job]} in
      dl)    file="$WORK/$cc.$fam.zone" ;;
      cache) file=$(cache_file "$cc" "$fam") ;;
      none)  V6[$cc]=""; continue ;;
      *)     file=${SRC[$job]} ;;
    esac
    if [[ $fam == 4 ]]; then V4[$cc]=$(zone_list "$cc" 4 "$file"); else V6[$cc]=$(zone_list "$cc" 6 "$file"); fi
  done
}

# --------------------------------------------------------------- IP list ----
# nftables cannot write files, so the kernel collects source addresses in small
# sets (one entry per address, hard size limit) and 'save-ips' (timer, every 10
# minutes) merges them into one text file that is replaced, never appended to.
IPS_DIR="${GEOBAN_LOG_DIR:-/var/log/geoban}"
IPS_FILE="$IPS_DIR/ips.txt"
MIN_FREE_KB=204800        # do not write below 200 MB of free disk space

iso_time() { date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ; }

live_ips() { # prints the live tracking sets; fails if tracking is not loaded
  local out
  out=$(nft list set inet "$TABLE" track4 2>/dev/null) || return 1
  printf '%s\n' "$out"
  nft list set inet "$TABLE" track6 2>/dev/null || true
}

# $1 = ranges (saved ruleset), $2 = live sets, $3 = saved list; any may be empty.
# Prints "ip country hits first_seen last_seen", newest first, without entries
# older than TRACK_HOURS and at most TRACK_MAX lines.
merge_ips() {
  local now cutoff
  now=$(date +%s); cutoff=$(iso_time $(( now - TRACK_HOURS * 3600 )))
  awk -v now="$now" -v cutoff="$cutoff" '
    function hex(s,  i, n) {
      n = 0; s = tolower(s)
      for (i = 1; i <= length(s); i++) n = n * 16 + index("0123456789abcdef", substr(s, i, 1)) - 1
      return n
    }
    function secs(s,  n, t) {                # 1d2h3m4s5ms -> seconds
      t = 0; sub(/[0-9]+ms$/, "", s)
      while (match(s, /^[0-9]+[dhms]/)) {
        n = substr(s, 1, RLENGTH - 1); u = substr(s, RLENGTH, 1)
        t += n * (u == "d" ? 86400 : u == "h" ? 3600 : u == "m" ? 60 : 1)
        s = substr(s, RLENGTH + 1)
      }
      return t
    }
    function iso(t,  d, s, z, e, doe, yoe, doy, mp, y, m) {   # epoch -> UTC (no strftime in every awk)
      d = int(t / 86400); s = t - d * 86400; z = d + 719468
      e = int(z / 146097); doe = z - e * 146097
      yoe = int((doe - int(doe / 1460) + int(doe / 36524) - int(doe / 146096)) / 365)
      doy = doe - (365 * yoe + int(yoe / 4) - int(yoe / 100)); mp = int((5 * doy + 2) / 153)
      d = doy - int((153 * mp + 2) / 5) + 1; m = mp < 10 ? mp + 3 : mp - 9
      y = yoe + e * 400 + (m <= 2)
      return sprintf("%04d-%02d-%02dT%02d:%02d:%02dZ", y, m, d, int(s / 3600), int(s % 3600 / 60), s % 60)
    }
    function parse(ip,  a, n, p, q, i, k, g) {   # sets HI, LO: first 64 bits (IPv4: HI only)
      LO = 0
      if (index(ip, ":") == 0) { split(ip, a, "."); HI = ((a[1] * 256 + a[2]) * 256 + a[3]) * 256 + a[4]; return 4 }
      for (i = 1; i <= 8; i++) g[i] = 0
      k = index(ip, "::")
      n = split(k ? substr(ip, 1, k - 1) : ip, p, ":")
      for (i = 1; i <= n; i++) g[i] = hex(p[i])
      if (k) { n = split(substr(ip, k + 2), q, ":"); for (i = 1; i <= n; i++) g[8 - n + i] = hex(q[i]) }
      HI = g[1] * 65536 + g[2]; LO = g[3] * 65536 + g[4]
      return 6
    }
    function key(f, len) {
      if (len > 32) return sprintf("%d/%d/%.0f/%.0f", f, len, HI, int(LO / 2 ^ (64 - len)))
      return sprintf("%d/%d/%.0f", f, len, int(HI / 2 ^ (32 - len)))
    }
    function country(ip,  f, l, k) {
      f = parse(ip)
      for (l = 1; l <= 64; l++) if ((f, l) in has) { k = key(f, l); if (k in range) return range[k] }
      return "--"
    }
    FNR == 1 { part++ }
    part == 1 {                              # country ranges
      if ($1 == "set") { cc = ($2 ~ /^block[46]_/) ? substr($2, 8) : ""; next }
      if (cc != "" && index($1, "/")) {
        sub(/,$/, "", $1); split($1, r, "/"); len = r[2] + 0; f = parse(r[1]); if (len > 64) len = 64
        has[f, len] = 1; range[key(f, len)] = cc
      }
      next
    }
    part == 2 {                              # live sets, one element per comma
      if ($1 == "timeout") { tmo = secs($2); next }
      line = $0; sub(/.*elements = \{/, "", line); n = split(line, el, ",")
      for (i = 1; i <= n; i++) {
        m = split(el[i], w, " "); pk = ex = ""
        for (j = 2; j < m; j++) { if (w[j] == "packets") pk = w[j + 1]; if (w[j] == "expires") ex = w[j + 1] }
        if (pk == "" || ex == "") continue
        ip = w[1]; pk += 0; if (pk < 1) pk = 1
        t = now - tmo + secs(ex); if (t > now) t = now
        c = country(ip); if (index(ip, ":")) ip = ip "/64"
        hits[ip] += pk; cty[ip] = c; last[ip] = iso(t); first[ip] = last[ip]
      }
      next
    }
    /^#/ || NF != 5 || $1 !~ /^[0-9a-f.:]+(\/64)?$/ || $3 !~ /^[0-9]+$/ { next }   # saved list
    $4 !~ /^[0-9]+-[0-9T:-]+Z$/ || $5 !~ /^[0-9]+-[0-9T:-]+Z$/ { next }
    {
      if (!($1 in hits) || cty[$1] == "--") cty[$1] = $2
      hits[$1] += $3
      if (!($1 in first) || $4 < first[$1]) first[$1] = $4
      if (!($1 in last)  || $5 > last[$1])  last[$1] = $5
    }
    END { for (ip in hits) if (last[ip] >= cutoff) printf "%s %s %.0f %s %s\n", ip, cty[ip], hits[ip], first[ip], last[ip] }
  ' <(awk '1; END { print "#" }' "$1") <(awk '1; END { print "#" }' "$2") <(awk '1; END { print "#" }' "$3") |
    sort -k5,5r -k1,1 | awk -v max="$TRACK_MAX" 'NR <= max'
}

lock_ips() { exec 8>"$LOCK.ips"; flock -w 60 8 || die "the IP list is in use by another geoban run"; }
unlock_ips() { exec 8>&-; }

old_ips() { if [[ -f $IPS_FILE ]]; then echo "$IPS_FILE"; else echo /dev/null; fi; }
old_rules() { if [[ -f $RULES ]]; then echo "$RULES"; else echo /dev/null; fi; }

save_ips() { # live sets -> file; needs make_work. Never fails because of a full disk.
  local free new="$IPS_DIR/.ips.new" have_live=0
  ( umask 077; mkdir -p "$IPS_DIR" )
  free=$(df -Pk "$IPS_DIR" | awk 'NR == 2 { print $4 }')
  if (( free < MIN_FREE_KB )); then
    say "warning: less than $(( MIN_FREE_KB / 1024 )) MB free, IP list not saved (blocking is not affected)"
    return 0
  fi
  lock_ips
  if live_ips >"$WORK/live_ips"; then have_live=1; else : >"$WORK/live_ips"; fi
  if ! { printf '# ip country hits first_seen last_seen (UTC; kept for %s hours, written by geoban)\n' "$TRACK_HOURS"
         merge_ips "$(old_rules)" "$WORK/live_ips" "$(old_ips)"; } >"$WORK/ips"; then
    unlock_ips; die "could not merge the IP list"
  fi
  if ! cmp -s "$WORK/ips" "$IPS_FILE"; then
    rm -f "$new"                                  # temp file next to the target: rename is atomic
    if ! ( umask 077; cat "$WORK/ips" >"$new" && mv -f "$new" "$IPS_FILE" ); then
      rm -f "$new"; unlock_ips
      say "warning: could not write $IPS_FILE"
      return 0
    fi
  fi
  # saved: empty the live sets, so the same packets are not added again next time
  if (( have_live )); then
    nft flush set inet "$TABLE" track4
    nft flush set inet "$TABLE" track6 2>/dev/null || true
  fi
  unlock_ips
}

cmd_save_ips() {
  need_root; need nft; need flock; load_config; make_work
  [[ $TRACK_IPS == yes || -e $IPS_FILE ]] || return 0
  save_ips
}

cmd_ips() { # $1 = country code or "", $2 = 1 for plain output
  need_root; need nft; need flock
  load_config; make_work
  [[ -z $1 ]] || check_code "$1" "the command"
  lock_ips
  if ! live_ips >"$WORK/live_ips"; then
    : >"$WORK/live_ips"
    [[ $TRACK_IPS == yes ]] || die "IP tracking is off: set TRACK_IPS=\"yes\" in $CONF and run: sudo geoban apply"
    say "warning: tracking rules are not loaded (run: sudo geoban apply)"
  fi
  merge_ips "$(old_rules)" "$WORK/live_ips" "$(old_ips)" >"$WORK/all"
  unlock_ips
  awk -v c="$1" 'c == "" || $2 == c' "$WORK/all" | sort -k3,3nr -k5,5r >"$WORK/show"
  if (( $2 )); then awk '{ print $1 }' "$WORK/show"; return 0; fi
  printf '  %-24s %-8s %10s  %-20s  %s\n' "IP" "COUNTRY" "HITS" "FIRST SEEN (UTC)" "LAST SEEN (UTC)"
  awk '{ f = substr($4, 1, 10) " " substr($4, 12, 8); l = substr($5, 1, 10) " " substr($5, 12, 8)
         printf "  %-24s %-8s %10s  %-20s  %s\n", $1, $2, $3, f, l }' "$WORK/show"
  printf '\n%s addresses seen in the last %s hours (blocked or counted).\n' "$(wc -l <"$WORK/show")" "$TRACK_HOURS"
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
  # the old sets disappear with the old table, so save them first
  # (subshell: a problem with the list must never stop the rules from loading)
  if [[ $TRACK_IPS == yes ]]; then ( save_ips ) || say "warning: IP list not saved"; fi
  nft -f "$live"    || die "loading the ruleset failed"     # atomic: all or nothing
  mkdir -p "$STATE_DIR"
  install -m 600 "$boot" "$RULES"                           # reloaded at boot by geoban.service
  [[ -n $LOCAL_DIR ]] || save_cache "${JOBS[@]}"            # only lists that were checked and loaded

  # after 'geoban remove' the units are disabled; apply turns them back on
  # (only when the installer created them, so test runs never touch systemd)
  if [[ -e /etc/systemd/system/geoban.service ]] && command -v systemctl >/dev/null 2>&1; then
    systemctl is-enabled -q geoban.service 2>/dev/null || systemctl enable -q geoban.service \
      || log "warning: could not enable geoban.service (rules will not survive a reboot)"
    systemctl is-enabled -q geoban-update.timer 2>/dev/null || systemctl enable -q --now geoban-update.timer \
      || log "warning: could not enable geoban-update.timer (no weekly refresh)"
  fi

  set_tracking

  local cc n4=0 n6=0
  for cc in $COUNTRIES; do
    n4=$(( n4 + $(grep -c . <<<"${V4[$cc]}" || true) ))
    [[ $IPV6 == yes ]] && n6=$(( n6 + $(grep -c . <<<"${V6[$cc]}" || true) ))
  done
  log "active. countries: $COUNTRIES | IPv4 ranges: $n4 | IPv6 ranges: $n6 | ports: $PORTS | mode: $MODE"
  [[ $MODE == count ]] && log "count mode: nothing is blocked yet. Set MODE=\"drop\" and run apply again."
  return 0
}

set_tracking() { # the save timer follows TRACK_IPS; switching it off deletes the stored addresses
  local unit
  if [[ -e /etc/systemd/system/geoban-ips.timer ]] && command -v systemctl >/dev/null 2>&1; then
    for unit in geoban-ips.timer geoban-ips-shutdown.service; do
      if [[ $TRACK_IPS == yes ]]; then
        systemctl enable -q --now "$unit" || log "warning: could not enable $unit (IP list is not saved)"
      else
        systemctl disable -q --now "$unit" 2>/dev/null || true
      fi
    done
  fi
  # last: stopping the shutdown unit saves the list once more
  if [[ $TRACK_IPS == no ]]; then drop_ips; fi
}

drop_ips() { # delete the stored addresses (tracking off, or remove)
  if [[ -e $IPS_FILE ]]; then rm -f -- "$IPS_FILE" "$IPS_DIR/.ips.new"; log "deleted the IP list $IPS_FILE"; fi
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
    systemctl disable --now geoban-ips.timer geoban-ips-shutdown.service >/dev/null 2>&1 || true
  fi
  drop_ips
  log "boot and update units disabled. Config kept at $CONF"
}

if [[ ${1:-} == countries ]]; then
  [[ $# -le 2 ]] || die "usage: geoban countries [name]  (quote names with spaces)"
  cmd_countries "${2:-}"; exit
fi
if [[ ${1:-} == ips ]]; then
  shift; cc=""; plain=0
  for a in "$@"; do
    if [[ $a == --plain ]]; then plain=1
    elif [[ -z $cc && $a != -* ]]; then cc=${a,,}
    else die "usage: geoban ips [country code] [--plain]"; fi
  done
  cmd_ips "$cc" "$plain"; exit
fi
if [[ ${1:-} == apply && $# -eq 2 ]]; then
  [[ $2 == --refresh ]] || die "usage: geoban apply [--refresh]"
  REFRESH=1; set -- apply
fi
[[ $# -le 1 ]] || die "too many arguments (see geoban --help)"
case "${1:-}" in
  apply)         cmd_apply ;;
  print)         cmd_print ;;
  status)        cmd_status ;;
  save-ips)      cmd_save_ips ;;         # used by the systemd units
  remove)        cmd_remove ;;
  -h|--help)     usage ;;
  --version)     echo "geoban $VERSION" ;;
  "")            usage; exit 2 ;;
  *)             die "unknown command: $1 (see geoban --help)" ;;
esac
