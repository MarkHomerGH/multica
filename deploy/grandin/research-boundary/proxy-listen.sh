#!/bin/bash
# Sourced by install.sh and proof-test.sh: who listens on the research proxy
# port. Run as root, lsof sees every process's sockets.

# Fixed path; selftest.sh reassigns it after sourcing to run against a fake.
PROXY_LSOF=/usr/sbin/lsof

# proxy_listeners PORT: one line per listening TCP socket on PORT,
# "<uid> <address:port>" (lsof -F: u is the owner's uid, n the socket name).
# No listener prints nothing (lsof exits 1 then).
proxy_listeners() {
  local port=$1 out
  out=$("$PROXY_LSOF" -nP -iTCP:"$port" -sTCP:LISTEN -Fun 2>/dev/null) || true
  /usr/bin/awk '/^u/ { uid = substr($0, 2) } /^n/ { print uid, substr($0, 2) }' <<< "$out"
}

# proxy_listen_state PORT UID: prints "ok" (and returns 0) only when at least
# one socket listens on PORT and every one of them is 127.0.0.1:PORT owned by
# UID. Otherwise prints "none" or "wrong: <uid> <address>; ..." and returns 1.
proxy_listen_state() {
  local port=$1 uid=$2 lines bad
  lines=$(proxy_listeners "$port")
  if [[ -z $lines ]]; then echo none; return 1; fi
  bad=$(/usr/bin/awk -v u="$uid" -v a="127.0.0.1:$port" 'NF && ($1 != u || $2 != a)' <<< "$lines")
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
    sleep 1
    waited=$((waited + 1))
  done
}
