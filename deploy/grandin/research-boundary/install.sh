#!/bin/bash
# Install the research agent's wall: Seatbelt profile, start step, LaunchDaemon,
# and its own pf anchor. Never touches the multica-agent or Hazmat anchors.
#
#   bash install.sh --dry-run --proxy-port N
#   sudo bash install.sh --proxy-port N
set -euo pipefail
set -o errtrace

usage() { echo "usage: bash install.sh [--dry-run] --proxy-port N" >&2; exit 2; }
DRY=0
PROXY_PORT=''
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY=1; shift ;;
    --proxy-port) [[ $# -ge 2 ]] || usage; PROXY_PORT=$2; shift 2 ;;
    *) usage ;;
  esac
done
[[ $PROXY_PORT =~ ^[0-9]+$ ]] && (( PROXY_PORT >= 1024 && PROXY_PORT <= 65535 )) || {
  echo '--proxy-port must be an integer 1024..65535' >&2; exit 2;
}
case $PROXY_PORT in
  8080|8760|8780|11434|5432|54322|19514) echo "--proxy-port $PROXY_PORT is a reserved service port" >&2; exit 2 ;;
esac
if [[ $DRY -eq 0 && $EUID -ne 0 ]]; then echo 'run with sudo' >&2; exit 1; fi

HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
TS=$(date -u +%Y%m%dT%H%M%SZ)
RECEIPT=/var/root/multica-research-boundary-receipts/$TS
PF_BACKUP=/etc/pf.conf.multica-research-backup.$TS
U=multica-research
H=/Users/$U
ROOT=/usr/local/multica-research
LABEL=com.markhomer.multica-research-daemon
DAEMON_PLIST=/Library/LaunchDaemons/$LABEL.plist
BOOT_LABEL=com.markhomer.pf-multica-research
BOOT_PLIST=/Library/LaunchDaemons/$BOOT_LABEL.plist
PROFILE=$ROOT/multica-research.sb
START=$ROOT/bin/start-research-daemon.sh
LOG_DIR=/Library/Logs/multica-research
ANCHOR=multica-research
ANCHOR_FILE=/etc/pf.anchors/$ANCHOR
RESEARCH_UID=$(id -u $U)

say() { printf '+ %s\n' "$*"; }
run() { say "$*"; if [[ $DRY -eq 0 ]]; then "$@"; fi; }
capture() {
  local file=$1; shift
  say "$* > $file"
  if [[ $DRY -eq 0 ]]; then "$@" > "$file" 2>&1; fi
}
wait_for_service_gone() {
  local label=$1 elapsed
  say "wait for launchctl print system/$label to report service gone (15s timeout)"
  [[ $DRY -eq 0 ]] || return 0
  for ((elapsed=0; elapsed<15; elapsed++)); do
    if ! launchctl print "system/$label" >/dev/null 2>&1; then return 0; fi
    sleep 1
  done
  echo "timed out waiting for system/$label to unload after bootout" >&2
  return 1
}
confirm_service_loaded() {
  local label=$1
  say "launchctl print system/$label (confirm loaded)"
  [[ $DRY -eq 0 ]] || return 0
  if ! launchctl print "system/$label" >/dev/null 2>&1; then
    echo "bootstrap returned but system/$label is not loaded" >&2
    return 1
  fi
}

# Render the shipped files with this install's values. The proxy port goes
# into the anchor, the profile and the start step; the account's Darwin temp
# dir goes into the start step only.
render() {
  local src=$1 dst=$2 tmpdir=${3:-}
  sed -e "s|__RESEARCH_PROXY_PORT__|$PROXY_PORT|g" \
      -e "s|__RESEARCH_TMP__|${tmpdir:-__RESEARCH_TMP__}|g" "$src" > "$dst"
  if grep -q '__RESEARCH_PROXY_PORT__' "$dst"; then echo "unsubstituted port in $dst" >&2; return 1; fi
  if [[ -n $tmpdir ]] && grep -q '__RESEARCH_TMP__' "$dst"; then echo "unsubstituted temp dir in $dst" >&2; return 1; fi
}

verify_pf_rules() {
  local rules=$1 normalized
  normalized=$(sed -E 's/[[:space:]]*=[[:space:]]*/ /g' "$rules") || return 1
  local port
  for port in 8080 "$PROXY_PORT"; do
    grep -Eq "pass out quick.*proto tcp.*127[.]0[.]0[.]1.*port[[:space:]]+$port([^[:digit:]]|$).*user[[:space:]]+$RESEARCH_UID([^[:digit:]]|$)" <<< "$normalized" || {
      echo "missing TCP $port pass rule" >&2; return 1;
    }
  done
  local protocol
  for protocol in tcp udp; do
    grep -Eq "block return out quick.*proto.*$protocol.*user[[:space:]]+$RESEARCH_UID([^[:digit:]]|$)" <<< "$normalized" || {
      echo "missing $protocol block rule" >&2; return 1;
    }
  done
  # Nothing in this anchor may name another user.
  if grep -E 'user' <<< "$normalized" | grep -Evq "user[[:space:]]+$RESEARCH_UID([^[:digit:]]|$)"; then
    echo 'anchor has a rule for another user' >&2; return 1
  fi
}

WORK=$(mktemp -d "${TMPDIR:-/tmp}/multica-research-install.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
render "$HERE/pf.anchor" "$WORK/pf.anchor"
render "$HERE/multica-research.sb" "$WORK/multica-research.sb"

# Dry run: parse the rendered anchor against a temporary main pf.conf and run
# the real verifier on pfctl's numeric-UID rendering. No machine state changes.
if [[ $DRY -eq 1 ]]; then
  cat > "$WORK/main.conf" <<PF_SELFTEST
anchor "$ANCHOR"
load anchor "$ANCHOR" from "$WORK/pf.anchor"
PF_SELFTEST
  if ! /sbin/pfctl -nvf "$WORK/main.conf" > "$WORK/rules.txt"; then
    echo 'pf self-test: FAIL (parse)' >&2; exit 1
  fi
  if ! verify_pf_rules "$WORK/rules.txt"; then
    echo 'pf self-test: FAIL (rules)' >&2; exit 1
  fi
  echo 'pf self-test: PASS'
fi

rollback_pf_after_verification_failure() {
  local pf_tmp
  echo "pf setup or verification failed; removing this install's pf changes" >&2
  if [[ ${PF_STANZA_APPENDED:-0} -eq 1 || -f $RECEIPT/anchor-appended ]]; then
    pf_tmp=$(mktemp /etc/pf.conf.multica-research-verify.XXXXXX) || return 1
    sed -e '/^# BEGIN multica-research anchor$/d' \
        -e '/^anchor "multica-research"$/d' \
        -e '/^load anchor "multica-research" from "\/etc\/pf.anchors\/multica-research"$/d' \
        -e '/^# END multica-research anchor$/d' \
        /etc/pf.conf > "$pf_tmp" || { rm -f "$pf_tmp"; return 1; }
    install -o root -g wheel -m 0644 "$pf_tmp" /etc/pf.conf || { rm -f "$pf_tmp"; return 1; }
    rm -f "$pf_tmp" || echo "could not remove temporary pf.conf file: $pf_tmp" >&2
  fi
  rm -f "$ANCHOR_FILE" || return 1
  if [[ -f $RECEIPT/anchor-before ]]; then
    install -o root -g wheel -m 0644 "$RECEIPT/anchor-before" "$ANCHOR_FILE" || return 1
  fi
  /sbin/pfctl -f /etc/pf.conf || return 1
  rm -f "$RECEIPT/anchor-appended" || return 1
  echo 'pf changes removed and pf.conf reloaded' >&2
}

fail_pf_install() {
  trap - ERR
  if ! rollback_pf_after_verification_failure; then
    echo 'pf cleanup failed; inspect /etc/pf.conf before retrying' >&2
  fi
  echo 'install failed; re-running install.sh is safe and idempotent' >&2
  exit 1
}

# (a) Snapshot effective state before the first machine write. Other owners'
# anchors are recorded read-only so a reviewer can see they did not change.
run install -d -o root -g wheel -m 0700 "$RECEIPT"
capture "$RECEIPT/pf-info.txt" pfctl -s info
capture "$RECEIPT/pf-rules.txt" pfctl -sr
capture "$RECEIPT/hazmat-agent-rules.txt" pfctl -a agent -sr
capture "$RECEIPT/multica-agent-rules-before.txt" pfctl -a multica-agent -sr
say "printf '%s\n' $PROXY_PORT > $RECEIPT/proxy-port.txt"
if [[ $DRY -eq 0 ]]; then printf '%s\n' "$PROXY_PORT" > "$RECEIPT/proxy-port.txt"; fi
say "launchctl print system/$LABEL > $RECEIPT/daemon-before.txt"
if [[ $DRY -eq 0 ]]; then
  launchctl print "system/$LABEL" > "$RECEIPT/daemon-before.txt" 2>&1 || true
  if [[ -f $DAEMON_PLIST ]]; then cp "$DAEMON_PLIST" "$RECEIPT/daemon-before.plist"; fi
fi

# (b)-(d) Preserve pf.conf, install only our anchor, append only our own lines.
run cp /etc/pf.conf "$PF_BACKUP"
if [[ $DRY -eq 0 && -f $ANCHOR_FILE ]]; then
  cp "$ANCHOR_FILE" "$RECEIPT/anchor-before"
fi
run cp "$WORK/pf.anchor" "$RECEIPT/pf.anchor.rendered"
run install -o root -g wheel -m 0644 "$WORK/pf.anchor" "$ANCHOR_FILE"
PF_STANZA_APPENDED=0
if [[ $DRY -eq 0 ]]; then trap 'fail_pf_install' ERR; fi
say "grep -q 'anchor \"$ANCHOR\"' /etc/pf.conf"
if [[ $DRY -eq 1 ]] || ! grep -q "anchor \"$ANCHOR\"" /etc/pf.conf; then
  say "cat >> /etc/pf.conf <<'PF_MULTICA_RESEARCH'"
  if [[ $DRY -eq 0 ]]; then
    PF_STANZA_APPENDED=1
    cat >> /etc/pf.conf <<'PF_MULTICA_RESEARCH'
# BEGIN multica-research anchor
anchor "multica-research"
load anchor "multica-research" from "/etc/pf.anchors/multica-research"
# END multica-research anchor
PF_MULTICA_RESEARCH
  fi
  run touch "$RECEIPT/anchor-appended"
else
  grep -Fxq 'load anchor "multica-research" from "/etc/pf.anchors/multica-research"' /etc/pf.conf || {
    echo 'multica-research anchor exists without its load line' >&2; exit 1;
  }
fi

# (e) Parse before loading.
say 'pfctl -nf /etc/pf.conf'
if [[ $DRY -eq 0 ]]; then pfctl -nf /etc/pf.conf; fi

# (f)-(h) Load, enable, record the enable token, verify the rules.
run pfctl -f /etc/pf.conf
capture "$RECEIPT/pf-enable-token.txt" pfctl -E
say "pfctl -a $ANCHOR -sr > $RECEIPT/multica-research-rules.txt"
if [[ $DRY -eq 0 ]]; then
  pfctl -a "$ANCHOR" -sr > "$RECEIPT/multica-research-rules.txt" 2>&1
  cat "$RECEIPT/multica-research-rules.txt"
  verify_pf_rules "$RECEIPT/multica-research-rules.txt"
  pfctl -a multica-agent -sr > "$RECEIPT/multica-agent-rules-after.txt" 2>&1 || true
  cmp -s "$RECEIPT/multica-agent-rules-before.txt" "$RECEIPT/multica-agent-rules-after.txt" || {
    echo 'multica-agent anchor rules changed during this install' >&2; false;
  }
  trap - ERR
fi

# (i) Profile (root-owned) and the account's named state directories.
run install -o root -g wheel -m 0644 "$WORK/multica-research.sb" "$PROFILE"
run install -d -o $U -g $U -m 0700 $H/multica_workspaces $H/.multica $H/.claude $H/.cache $H/.t
run install -d -o root -g wheel -m 0755 "$LOG_DIR"

# (j) Start step with the account's Darwin temp dir, the daemon plist, and a
# boot job that enables pf with this anchor even if another owner's job is
# rolled back.
say "sudo -u $U /usr/bin/getconf DARWIN_USER_TEMP_DIR"
if [[ $DRY -eq 0 ]]; then
  RESEARCH_TMP=$(sudo -u $U /usr/bin/getconf DARWIN_USER_TEMP_DIR)
  RESEARCH_TMP=$(cd "$RESEARCH_TMP" && pwd -P)
  [[ $RESEARCH_TMP =~ ^/private/var/folders/[A-Za-z0-9_./-]+$ ]] || { echo 'invalid research temp directory' >&2; exit 1; }
  printf '%s\n' "$RESEARCH_TMP" > "$RECEIPT/research-temp-dir.txt"
  render "$HERE/start-research-daemon.sh" "$RECEIPT/start-research-daemon.sh" "$RESEARCH_TMP"
fi
say "sed 's|__RESEARCH_PROXY_PORT__|$PROXY_PORT|g; s|__RESEARCH_TMP__|<account DARWIN_USER_TEMP_DIR>|g' $HERE/start-research-daemon.sh > $RECEIPT/start-research-daemon.sh"
run install -o root -g wheel -m 0755 "$RECEIPT/start-research-daemon.sh" "$START"
run install -o root -g wheel -m 0644 "$HERE/$LABEL.plist" "$DAEMON_PLIST"
say "cat > $RECEIPT/pf-boot.plist <<'PLIST'"
if [[ $DRY -eq 0 ]]; then
  cat > "$RECEIPT/pf-boot.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>com.markhomer.pf-multica-research</string>
  <key>ProgramArguments</key><array>
    <string>/sbin/pfctl</string><string>-E</string><string>-f</string><string>/etc/pf.conf</string>
  </array>
  <key>RunAtLoad</key><true/>
</dict></plist>
PLIST
fi
run install -o root -g wheel -m 0644 "$RECEIPT/pf-boot.plist" "$BOOT_PLIST"
say "launchctl bootout system/$BOOT_LABEL (not-loaded tolerated)"
if [[ $DRY -eq 0 ]]; then launchctl bootout "system/$BOOT_LABEL" 2>/dev/null || true; fi
wait_for_service_gone "$BOOT_LABEL"
run launchctl bootstrap system "$BOOT_PLIST"
confirm_service_loaded "$BOOT_LABEL"

# (k) Restart the research daemon. Record log positions first: the proof
# checks only bytes written after this point.
say "launchctl bootout system/$LABEL (not-loaded tolerated)"
if [[ $DRY -eq 0 ]]; then launchctl bootout "system/$LABEL" 2>/dev/null || true; fi
wait_for_service_gone "$LABEL"
say "record $RECEIPT/daemon-log-baseline.txt and daemon-stderr-baseline.txt"
if [[ $DRY -eq 0 ]]; then
  for pair in "$H/.multica/daemon.log:daemon-log-baseline.txt" "$H/.multica/research-daemon.err.log:daemon-stderr-baseline.txt"; do
    log_path=${pair%%:*}; baseline=${pair##*:}
    if [[ -f $log_path ]]; then stat -f '%i %z' "$log_path" > "$RECEIPT/$baseline"; else echo missing > "$RECEIPT/$baseline"; fi
  done
fi
run launchctl bootstrap system "$DAEMON_PLIST"
confirm_service_loaded "$LABEL"

# (l) Keep receipts for rollback and operator review.
run touch "$RECEIPT/install-complete"
echo "receipt: $RECEIPT"
echo "next: sudo bash $HERE/proof-test.sh --main-room <MAIN_ROOM_ID> --research-room <RESEARCH_ROOM_ID>"
