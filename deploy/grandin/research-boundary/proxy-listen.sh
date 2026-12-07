#!/bin/bash
# Sourced by install.sh and proof-test.sh: who listens on the research proxy
# port (run as root, lsof sees every process's sockets), and whether the
# self-address file the proxy reads (--self-addrs) is in order.

# Fixed path; selftest.sh reassigns it after sourcing to run against a fake.
PROXY_LSOF=/usr/sbin/lsof
# Owner and mode the pf boot job gives the self-address file, and the age at
# which the proxy refuses it; selftest.sh reassigns the owner.
PROXY_SELF_OWNER=root:wheel
PROXY_SELF_MAX_AGE=300

# proxy_listeners PORT: one line per listening TCP socket on PORT,
# "<uid> <address:port>" (lsof -F: u is the owner's uid, n the socket name).
# No listener prints nothing (lsof exits 1 then).
proxy_listeners() {
  local port=$1 out error_file status=0 error
  error_file=$(mktemp) || return 1
  out=$("$PROXY_LSOF" -nP -iTCP:"$port" -sTCP:LISTEN -Fun 2>"$error_file") || status=$?
  error=$(cat "$error_file") || { rm -f "$error_file"; return 1; }
  rm -f "$error_file" || return 1
  # lsof returns 1 with no matches; any diagnostic or other status is an error.
  [[ -z $error && ( $status -eq 0 || ( $status -eq 1 && -z $out ) ) ]] || return 1
  /usr/bin/awk '/^u/ { uid = substr($0, 2) } /^n/ { print uid, substr($0, 2) }' <<< "$out" || return 1
}

# proxy_listen_state PORT UID: prints "ok" (and returns 0) only when at least
# one socket listens on PORT and every one of them is 127.0.0.1:PORT owned by
# UID. Otherwise prints "none" or "wrong: <uid> <address>; ..." and returns 1.
proxy_listen_state() {
  local port=$1 uid=$2 lines bad
  lines=$(proxy_listeners "$port") || { echo error; return 1; }
  if [[ -z $lines ]]; then echo none; return 1; fi
  bad=$(/usr/bin/awk -v u="$uid" -v a="127.0.0.1:$port" 'NF && ($1 != u || $2 != a)' <<< "$lines") \
    || { echo error; return 1; }
  if [[ -n $bad ]]; then echo "wrong: $(tr '\n' ';' <<< "$bad")"; return 1; fi
  echo ok
}

# proxy_wait_listening PORT UID SECONDS: poll once a second until
# proxy_listen_state is ok; prints the last state.
proxy_wait_listening() {
  local port=$1 uid=$2 limit=$3 waited=0 state
  while :; do
    state=$(proxy_listen_state "$port" "$uid") && { echo "$state"; return 0; }
    if (( waited >= limit )); then echo "$state"; return 1; fi
    sleep 1 || { echo 'poll interrupted'; return 1; }
    waited=$((waited + 1))
  done
}

# self_addrs_state FILE [NOT_BEFORE]: prints "ok <age seconds> <addresses>
# <non-loopback addresses>" and returns 0 only when FILE is a regular file
# (not a symlink) owned by PROXY_SELF_OWNER, mode 0644; its first line is
# "# written <unix epoch>", that epoch no older than PROXY_SELF_MAX_AGE
# seconds, not in the future and not before NOT_BEFORE; and every other line
# is one numeric IPv4 or IPv6 address, 127.0.0.1 and ::1 among them.
# Otherwise prints what is wrong and returns 1.
self_addrs_state() {
  local file=$1 not_before=${2:-0} meta now
  if [[ -L $file ]]; then echo 'a symlink'; return 1; fi
  if [[ ! -e $file ]]; then echo missing; return 1; fi
  if [[ ! -f $file ]]; then echo 'not a regular file'; return 1; fi
  meta=$(/usr/bin/stat -f '%Su:%Sg %Lp' "$file" 2>/dev/null) || { echo unreadable; return 1; }
  if [[ $meta != "$PROXY_SELF_OWNER 644" ]]; then echo "owner and mode are $meta, not $PROXY_SELF_OWNER 644"; return 1; fi
  now=$(/bin/date +%s) || { echo 'cannot read clock'; return 1; }
  [[ $now =~ ^[0-9]+$ ]] || { echo 'invalid clock'; return 1; }
  /usr/bin/awk -v now="$now" -v min="$not_before" -v maxage="$PROXY_SELF_MAX_AGE" '
    NR == 1 {
      if ($0 !~ /^# written [0-9]+$/) { why = "first line is not \"# written <unix epoch>\""; exit }
      w = $3 + 0
      next
    }
    /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ || /^[0-9A-Fa-f.]*:[0-9A-Fa-f:.]*$/ {
      n++
      if ($0 == "127.0.0.1") v4 = 1
      else if ($0 == "::1") v6 = 1
      else ext++
      next
    }
    { why = "line " NR " is not one IP address"; exit }
    END {
      if (why == "" && NR == 0) why = "empty"
      if (why == "" && w > now + 5) why = "written in the future (" w ", now " now ")"
      if (why == "" && w < min) why = "written before " min " (left over from before the pf boot job started)"
      if (why == "" && now - w > maxage) why = "stale: written " (now - w) " s ago (limit " maxage " s)"
      if (why == "" && !(v4 && v6)) why = "lacks 127.0.0.1 or ::1"
      if (why != "") { print why; exit 1 }
      printf "ok %d %d %d\n", now - w, n, ext
    }' "$file"
}

# self_addrs_wait FILE NOT_BEFORE SECONDS: poll once a second until
# self_addrs_state is ok; prints the last state.
self_addrs_wait() {
  local file=$1 not_before=$2 limit=$3 waited=0 state
  while :; do
    state=$(self_addrs_state "$file" "$not_before") && { echo "$state"; return 0; }
    if (( waited >= limit )); then echo "$state"; return 1; fi
    sleep 1 || { echo 'poll interrupted'; return 1; }
    waited=$((waited + 1))
  done
}
