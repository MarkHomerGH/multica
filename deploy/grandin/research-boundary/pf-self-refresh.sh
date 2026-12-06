#!/bin/bash
# The pf boot job's refresh loop: com.markhomer.pf-multica-research runs it as
# root (exec, after it enabled pf and loaded the multica-research anchor).
# Installed root:wheel 0755 at /usr/local/multica-research/bin/pf-self-refresh.sh
# by install.sh. Once right away, then every 60 seconds:
#   1. reads this machine's interface addresses (ifconfig), keeps numeric
#      addresses only, drops the scope suffix (fe80::1%lo0 -> fe80::1) and
#      always adds the loopback pair;
#   2. writes them to /usr/local/multica-research-proxy/run/self-addrs.txt:
#      first line "# written <unix epoch>" (taken before the addresses are
#      read), then one address per line. It writes a temp file in the same
#      root-owned directory, makes it root:wheel 0644 and renames it over the
#      old one, so a reader sees the old file or the new one, never part of
#      one. The proxy reads this file (--self-addrs) and refuses every lookup
#      while it is missing, a symlink, malformed, empty or older than 300 s;
#   3. only then refills the anchor's research_proxy_self table from that same
#      file, so pf and the proxy block exactly the same addresses.
# If the file cannot be written (run directory missing, a symlink, not root's
# or writable by others; ifconfig failing) or the table cannot be loaded from
# it, the table is refilled from pf's own `self` instead: pf stays current,
# while the proxy, whose file goes stale, refuses every lookup (fails closed).
# Each change of outcome is logged once to the job's log
# (/Library/Logs/multica-research/pf-boot.log).
set -uo pipefail
umask 022

# Fixed paths and owner; selftest.sh reassigns them after sourcing to run
# against fakes in a temporary directory.
SELF_IFCONFIG=/sbin/ifconfig
SELF_PFCTL=/sbin/pfctl
SELF_RUN_DIR=/usr/local/multica-research-proxy/run
SELF_FILE=$SELF_RUN_DIR/self-addrs.txt
SELF_OWNER=root
SELF_GROUP=wheel
SELF_ANCHOR=multica-research
SELF_TABLE=research_proxy_self
SELF_INTERVAL=60
SELF_WHY=''

log() { printf '%s pf-self-refresh: %s\n' "$(/bin/date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >&2; }

# self_addrs: this machine's interface addresses, one per line, sorted:
# numeric IPv4 or IPv6 only (pfctl would resolve a name in a table file), the
# scope suffix dropped, 127.0.0.1 and ::1 always present.
self_addrs() {
  local out
  out=$("$SELF_IFCONFIG" 2>/dev/null) || return 1
  {
    printf '127.0.0.1\n::1\n'
    /usr/bin/awk '$1 == "inet" || $1 == "inet6" { a = $2; sub(/%.*/, "", a); print tolower(a) }' <<< "$out"
  } | /usr/bin/grep -E '^([0-9]{1,3}(\.[0-9]{1,3}){3}|[0-9a-f.]*:[0-9a-f:.]*)$' | /usr/bin/sort -u
}

# write_self_file: write SELF_FILE atomically as described above. On failure
# returns 1 with the reason in SELF_WHY and leaves no temp file.
write_self_file() {
  local dir=$SELF_RUN_DIR meta owner mode written addrs tmp
  SELF_WHY=''
  if [[ -L $dir || ! -d $dir ]]; then SELF_WHY="$dir is missing or a symlink"; return 1; fi
  meta=$(/usr/bin/stat -f '%Su %Lp' "$dir") || { SELF_WHY="cannot stat $dir"; return 1; }
  read -r owner mode <<< "$meta"
  if [[ $owner != "$SELF_OWNER" ]] || (( (8#$mode & 8#022) != 0 )); then
    SELF_WHY="$dir is owned by $owner, mode $mode; it must be $SELF_OWNER's and not group/other-writable"
    return 1
  fi
  if [[ -d $SELF_FILE && ! -L $SELF_FILE ]]; then SELF_WHY="$SELF_FILE is a directory"; return 1; fi
  written=$(/bin/date +%s) || { SELF_WHY='date failed'; return 1; }
  addrs=$(self_addrs) || { SELF_WHY='ifconfig failed'; return 1; }
  tmp=$(/usr/bin/mktemp "$dir/.self-addrs.XXXXXX") || { SELF_WHY="cannot create a temp file in $dir"; return 1; }
  # mv -h: never follow a symlink at the destination; rename replaces it.
  if printf '# written %s\n%s\n' "$written" "$addrs" > "$tmp" \
     && /usr/sbin/chown "$SELF_OWNER:$SELF_GROUP" "$tmp" \
     && /bin/chmod 0644 "$tmp" \
     && /bin/mv -fh "$tmp" "$SELF_FILE"; then
    return 0
  fi
  /bin/rm -f "$tmp"
  SELF_WHY="could not write $SELF_FILE"
  return 1
}

# refresh_once: write the file, then load the table from it; on any failure
# load the table from pf's `self` and return 1 (reason in SELF_WHY).
refresh_once() {
  local err why
  if write_self_file; then
    if err=$("$SELF_PFCTL" -q -a "$SELF_ANCHOR" -t "$SELF_TABLE" -T replace -f "$SELF_FILE" 2>&1); then
      SELF_WHY=''
      return 0
    fi
    why="loading table <$SELF_TABLE> from $SELF_FILE failed: ${err##*$'\n'}"
  else
    why=$SELF_WHY
  fi
  if err=$("$SELF_PFCTL" -q -a "$SELF_ANCHOR" -t "$SELF_TABLE" -T replace self 2>&1); then
    SELF_WHY="$why; table <$SELF_TABLE> refilled from pf's self instead"
  else
    SELF_WHY="$why; refilling table <$SELF_TABLE> from self failed too: ${err##*$'\n'}"
  fi
  return 1
}

main() {
  local last='' msg
  while :; do
    if refresh_once; then
      msg="writing $SELF_FILE and loading table <$SELF_TABLE> from it every ${SELF_INTERVAL}s"
    else
      msg="FAILED: $SELF_WHY"
    fi
    [[ $msg == "$last" ]] || log "$msg"
    last=$msg
    /bin/sleep "$SELF_INTERVAL"
  done
}

if [[ ${BASH_SOURCE[0]:-} == "$0" ]]; then main; fi
