#!/bin/bash
# Install the research agent's wall: Seatbelt profile, start step, LaunchDaemon,
# and its own pf anchor. Never touches the multica-agent or Hazmat anchors.
#
#   bash install.sh --dry-run --proxy-port N
#   sudo bash install.sh --proxy-port N
#
# Order: (1) preflight every source file, the account, its paths and the
# launchd/pf prerequisites, changing nothing; it refuses to run while either
# research job is loaded (run rollback.sh first), so a failed attempt never
# stops a job it did not start; (2) open a receipt and an error
# trap; every change is recorded in the receipt BEFORE it is made; (3) pf,
# with a guarded reload (pf-guard.sh); (4) files and jobs; (5) verify both
# jobs and the effective anchor rules; (6) write install-complete and only
# then drop the trap. Any failure before (6) runs rollback.sh on this
# attempt's receipt, which undoes exactly what the receipt recorded.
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
BIN=$ROOT/bin
LABEL=com.markhomer.multica-research-daemon
DAEMON_PLIST=/Library/LaunchDaemons/$LABEL.plist
BOOT_LABEL=com.markhomer.pf-multica-research
BOOT_PLIST=/Library/LaunchDaemons/$BOOT_LABEL.plist
PROFILE=$ROOT/multica-research.sb
START=$BIN/start-research-daemon.sh
TOKEN_FILE=$ROOT/etc/claude-token
LOG_DIR=/Library/Logs/multica-research
ANCHOR=multica-research
ANCHOR_FILE=/etc/pf.anchors/$ANCHOR
SOURCES=(pf.anchor multica-research.sb start-research-daemon.sh "$LABEL.plist" "$BOOT_LABEL.plist" pf-guard.sh rollback.sh)

say() { printf '+ %s\n' "$*"; }
run() { say "$*"; if [[ $DRY -eq 0 ]]; then "$@"; fi; }
capture() {
  local file=$1; shift
  say "$* > $file"
  if [[ $DRY -eq 0 ]]; then "$@" > "$file" 2>&1 || true; fi
}
# A receipt marker is written BEFORE the change it names, so a killed run
# still leaves rollback.sh enough to undo it.
mark() { say "touch $RECEIPT/$1"; if [[ $DRY -eq 0 ]]; then : > "$RECEIPT/$1"; fi; }
service_loaded() { launchctl print "system/$1" >/dev/null 2>&1; }
# Re-checked just before each bootstrap: the job must still not be loaded, so
# the receipt never claims (and rollback never boots out) someone else's job.
require_not_loaded() {
  local label=$1
  say "launchctl print system/$label (must not be loaded)"
  [[ $DRY -eq 0 ]] || return 0
  if service_loaded "$label"; then
    echo "system/$label was loaded after preflight; this attempt leaves it alone" >&2
    return 1
  fi
}
confirm_service_loaded() {
  local label=$1
  say "launchctl print system/$label (confirm loaded)"
  [[ $DRY -eq 0 ]] || return 0
  if ! launchctl print "system/$label" >/dev/null 2>&1; then
    echo "system/$label is not loaded" >&2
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

# ---------------------------------------------------------------------------
# (1) Preflight. Nothing on the machine changes until every check passes.
# ---------------------------------------------------------------------------
preflight_fail() { echo "preflight: FAIL: $*" >&2; exit 1; }
root_owned_not_writable() {
  local path=$1 owner mode
  [[ -e $path && ! -L $path ]] || return 1
  read -r owner mode < <(stat -f '%Su %Lp' "$path") || return 1
  [[ $owner == root ]] && (( (8#$mode & 8#022) == 0 ))
}

WORK=$(mktemp -d "${TMPDIR:-/tmp}/multica-research-install.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

preflight() {
  local f
  for f in "${SOURCES[@]}"; do
    [[ -f $HERE/$f && -r $HERE/$f && ! -L $HERE/$f ]] || preflight_fail "source file missing or a symlink: $HERE/$f"
  done
  for f in "$LABEL.plist" "$BOOT_LABEL.plist"; do
    plutil -lint "$HERE/$f" >/dev/null || preflight_fail "plist does not lint: $f"
  done
  bash -n "$HERE/rollback.sh" || preflight_fail 'rollback.sh does not parse'
  bash -n "$HERE/pf-guard.sh" || preflight_fail 'pf-guard.sh does not parse'

  # Account and its paths (setup-research-account.sh ran).
  RESEARCH_UID=$(id -u $U 2>/dev/null) || preflight_fail "account $U missing; run setup-research-account.sh"
  [[ $RESEARCH_UID =~ ^[0-9]+$ && $RESEARCH_UID -ne 0 ]] || preflight_fail "account $U has an invalid uid"
  [[ -d $H && ! -L $H ]] || preflight_fail "$H missing or a symlink"
  [[ $(stat -f '%Su %Lp' "$H") == "$U 700" ]] || preflight_fail "$H must be owned by $U, mode 0700"
  for f in "$ROOT" "$BIN" "$BIN/multica" "$BIN/claude"; do
    root_owned_not_writable "$f" || preflight_fail "$f missing, a symlink, not root-owned or group/other-writable"
  done
  [[ $(stat -f '%Su:%Sg %Lp' "$ROOT/etc" 2>/dev/null) == "root:$U 750" ]] || preflight_fail "$ROOT/etc must be root:$U 0750"
  if [[ $DRY -eq 0 ]]; then
    [[ -f $TOKEN_FILE && ! -L $TOKEN_FILE && $(stat -f '%Su:%Sg %Lp' "$TOKEN_FILE") == "root:$U 440" ]] \
      || preflight_fail "Claude token file must exist as root:$U 0440 (run enter-claude-token.sh)"
  else
    say "skip: token file check needs root ($TOKEN_FILE root:$U 0440)"
  fi
  root_owned_not_writable /usr/bin/python3 || preflight_fail '/usr/bin/python3 missing or not root-owned'
  root_owned_not_writable /usr/bin/sandbox-exec || preflight_fail '/usr/bin/sandbox-exec missing'

  # launchd and pf prerequisites.
  [[ -x /bin/launchctl && -x /sbin/pfctl ]] || preflight_fail 'launchctl or pfctl missing'
  # No reinstall over loaded jobs: install never boots out a job it did not
  # bootstrap, so a failed attempt cannot leave a running wall stopped.
  for f in "$BOOT_LABEL" "$LABEL"; do
    if service_loaded "$f"; then
      preflight_fail "system/$f is loaded; run 'sudo bash $HERE/rollback.sh' first (stops the research wall), then install.sh again"
    fi
  done
  [[ -d /Library/LaunchDaemons && -d /etc/pf.anchors && -f /etc/pf.conf && ! -L /etc/pf.conf ]] \
    || preflight_fail '/Library/LaunchDaemons, /etc/pf.anchors or /etc/pf.conf missing'
  if grep -q "anchor \"$ANCHOR\"" /etc/pf.conf &&
     ! grep -Fxq 'load anchor "multica-research" from "/etc/pf.anchors/multica-research"' /etc/pf.conf; then
    preflight_fail 'multica-research anchor exists in /etc/pf.conf without its load line'
  fi

  # Render, then parse the rendered anchor against a temporary main pf.conf
  # and run the real verifier on pfctl's numeric-UID rendering.
  render "$HERE/pf.anchor" "$WORK/pf.anchor" || preflight_fail 'render pf.anchor'
  render "$HERE/multica-research.sb" "$WORK/multica-research.sb" || preflight_fail 'render profile'
  printf 'anchor "%s"\nload anchor "%s" from "%s"\n' "$ANCHOR" "$ANCHOR" "$WORK/pf.anchor" > "$WORK/main.conf"
  /sbin/pfctl -nvf "$WORK/main.conf" > "$WORK/rules.txt" || { echo 'pf self-test: FAIL (parse)' >&2; exit 1; }
  verify_pf_rules "$WORK/rules.txt" || { echo 'pf self-test: FAIL (rules)' >&2; exit 1; }
  echo 'pf self-test: PASS'

  if [[ $DRY -eq 0 ]]; then
    /sbin/pfctl -nf /etc/pf.conf >/dev/null || preflight_fail 'current /etc/pf.conf does not parse'
    RESEARCH_TMP=$(sudo -u $U /usr/bin/getconf DARWIN_USER_TEMP_DIR) || preflight_fail 'no Darwin temp dir for the account'
    RESEARCH_TMP=$(cd "$RESEARCH_TMP" && pwd -P) || preflight_fail 'account temp dir unreachable'
    [[ $RESEARCH_TMP =~ ^/private/var/folders/[A-Za-z0-9_./-]+$ ]] || preflight_fail 'invalid research temp directory'
    render "$HERE/start-research-daemon.sh" "$WORK/start-research-daemon.sh" "$RESEARCH_TMP" || preflight_fail 'render start step'
  else
    say "skip: account temp dir lookup needs root; start step rendered with a sample path for the syntax check"
    render "$HERE/start-research-daemon.sh" "$WORK/start-research-daemon.sh" /private/var/folders/xx/yy/T || preflight_fail 'render start step'
  fi
  bash -n "$WORK/start-research-daemon.sh" || preflight_fail 'rendered start step does not parse'
  echo 'preflight: PASS'
}
preflight

# ---------------------------------------------------------------------------
# (2) Receipt and error trap.
# ---------------------------------------------------------------------------
on_install_failure() {
  local rc=$?
  trap - ERR INT TERM
  [[ $rc -ne 0 ]] || rc=1
  if [[ $DRY -eq 1 ]]; then exit "$rc"; fi
  echo "install failed (exit $rc); undoing this attempt: rollback.sh --receipt $RECEIPT" >&2
  if bash "$HERE/rollback.sh" --receipt "$RECEIPT"; then
    echo 'this attempt was undone; fix the cause and re-run install.sh' >&2
  else
    echo "UNDO FAILED; finish it with: sudo bash $HERE/rollback.sh --receipt $RECEIPT" >&2
  fi
  exit "$rc"
}
fail_install() { echo "install: $*" >&2; false || on_install_failure; }

run install -d -o root -g wheel -m 0700 "$RECEIPT"
# Read-only state for review (other owners' anchors are recorded, never changed).
capture "$RECEIPT/pf-info.txt" pfctl -s info
capture "$RECEIPT/pf-rules.txt" pfctl -sr
capture "$RECEIPT/hazmat-agent-rules.txt" pfctl -a agent -sr
capture "$RECEIPT/multica-agent-rules-before.txt" pfctl -a multica-agent -sr
# Complete effective ruleset before any pf change: main rules and NAT, every
# anchor pfctl -sA lists (recursing with pfctl -a <anchor> -sA), and each
# anchor's own rules. The guarded reload compares against this too.
# shellcheck source=pf-guard.sh
source "$HERE/pf-guard.sh"
say "pfctl -sr; pfctl -sn; pfctl -sA, then pfctl -a <anchor> -sA recursively; pfctl -a <anchor> -sr and -sn for every anchor > $RECEIPT/pf-snapshot-pre-change.txt (anchor list: .anchors)"
if [[ $DRY -eq 0 ]]; then
  pf_snapshot "$RECEIPT/pf-snapshot-pre-change.txt" \
    || { echo 'install: could not snapshot the effective pf ruleset and anchors; nothing changed' >&2; exit 1; }
  echo "pf snapshot: $(grep -c '^### ' "$RECEIPT/pf-snapshot-pre-change.txt") sections, $(wc -l < "$RECEIPT/pf-snapshot-pre-change.txt.anchors" | tr -d ' ') anchors"
fi
say "printf '%s\n' $PROXY_PORT > $RECEIPT/proxy-port.txt"
if [[ $DRY -eq 0 ]]; then printf '%s\n' "$PROXY_PORT" > "$RECEIPT/proxy-port.txt"; fi
say "launchctl print system/$LABEL > $RECEIPT/daemon-before.txt"
if [[ $DRY -eq 0 ]]; then
  launchctl print "system/$LABEL" > "$RECEIPT/daemon-before.txt" 2>&1 || true
fi
mark install-started
if [[ $DRY -eq 0 ]]; then
  trap on_install_failure ERR
  trap 'fail_install "interrupted"' INT TERM
fi

# ---------------------------------------------------------------------------
# (3) pf: preserve pf.conf, install only our anchor, append only our lines,
# guarded reload.
# ---------------------------------------------------------------------------
run cp /etc/pf.conf "$PF_BACKUP"
run cp -p /etc/pf.conf "$RECEIPT/pf.conf.before"
if [[ $DRY -eq 0 && -f $ANCHOR_FILE ]]; then
  cp -p "$ANCHOR_FILE" "$RECEIPT/anchor-before"
fi
run cp "$WORK/pf.anchor" "$RECEIPT/pf.anchor.rendered"
mark anchor-file-written
run install -o root -g wheel -m 0644 "$WORK/pf.anchor" "$ANCHOR_FILE"
say "grep -q 'anchor \"$ANCHOR\"' /etc/pf.conf"
if [[ $DRY -eq 1 ]] || ! grep -q "anchor \"$ANCHOR\"" /etc/pf.conf; then
  mark anchor-appended
  say "cat >> /etc/pf.conf <<'PF_MULTICA_RESEARCH'"
  if [[ $DRY -eq 0 ]]; then
    cat >> /etc/pf.conf <<'PF_MULTICA_RESEARCH'
# BEGIN multica-research anchor
anchor "multica-research"
load anchor "multica-research" from "/etc/pf.anchors/multica-research"
# END multica-research anchor
PF_MULTICA_RESEARCH
  fi
fi

say 'pfctl -nf /etc/pf.conf'
if [[ $DRY -eq 0 ]]; then pfctl -nf /etc/pf.conf; fi

# Restore step for a failed or drifting reload: the anchor file as it was,
# then the saved pre-change pf.conf, re-loaded.
install_pf_restore() {
  if [[ -f $RECEIPT/anchor-before ]]; then
    install -o root -g wheel -m 0644 "$RECEIPT/anchor-before" "$ANCHOR_FILE" || return 1
  else
    rm -f "$ANCHOR_FILE" || return 1
  fi
  pf_reload_saved "$RECEIPT/pf.conf.before" || return 1
  : > "$RECEIPT/pf-restored"
}
say "guarded reload: snapshot every ruleset and anchor to $RECEIPT/pf-before.txt, pfctl -f /etc/pf.conf, snapshot to pf-after.txt, require every rule outside multica-research unchanged, else restore $RECEIPT/pf.conf.before and stop"
if [[ $DRY -eq 0 ]]; then
  pf_guarded_reload "$RECEIPT" install_pf_restore "$RECEIPT/pf-reload-started" \
    || fail_install 'guarded pf reload failed (see pf drift lines above)'
  # Also against the snapshot taken before this install changed anything.
  if ! pf_compare "$RECEIPT/pf-snapshot-pre-change.txt" "$RECEIPT/pf-after.txt" > "$RECEIPT/pf-drift-pre-change.txt"; then
    cat "$RECEIPT/pf-drift-pre-change.txt" >&2
    echo 'pf: rules outside multica-research differ from the pre-change snapshot; restoring the saved pre-change pf.conf' >&2
    install_pf_restore || echo 'pf: RESTORE FAILED; inspect /etc/pf.conf and pfctl -sr now' >&2
    fail_install 'pf drift against the pre-change snapshot'
  fi
fi
capture "$RECEIPT/pf-enable-token.txt" pfctl -E
say "pfctl -a $ANCHOR -sr > $RECEIPT/multica-research-rules.txt"
if [[ $DRY -eq 0 ]]; then
  pfctl -a "$ANCHOR" -sr > "$RECEIPT/multica-research-rules.txt" 2>&1
  cat "$RECEIPT/multica-research-rules.txt"
  verify_pf_rules "$RECEIPT/multica-research-rules.txt" || fail_install 'research anchor rules do not verify'
  pfctl -a multica-agent -sr > "$RECEIPT/multica-agent-rules-after.txt" 2>&1 || true
  cmp -s "$RECEIPT/multica-agent-rules-before.txt" "$RECEIPT/multica-agent-rules-after.txt" \
    || fail_install 'multica-agent anchor rules changed during this install'
fi

# ---------------------------------------------------------------------------
# (4) Files and jobs. install_file records the destination (and a copy of
# what it replaces) before installing, so rollback restores or removes it.
# ---------------------------------------------------------------------------
install_file() {
  local src=$1 dest=$2 mode=$3 name
  name=$(basename "$dest")
  say "install -o root -g wheel -m $mode $src $dest (recorded in $RECEIPT/files-installed.txt)"
  [[ $DRY -eq 0 ]] || return 0
  if [[ -e $dest ]]; then cp -p "$dest" "$RECEIPT/prev.$name"; fi
  printf '%s\n' "$dest" >> "$RECEIPT/files-installed.txt"
  install -o root -g wheel -m "$mode" "$src" "$dest"
}

# Profile (root-owned) and the account's named state directories.
install_file "$WORK/multica-research.sb" "$PROFILE" 0644
run install -d -o $U -g $U -m 0700 $H/multica_workspaces $H/.multica $H/.claude $H/.cache $H/.t
run install -d -o root -g wheel -m 0755 "$LOG_DIR"

# Start step, daemon plist and the pf boot job (enables pf and loads only
# this anchor at boot; see README "pf at boot").
if [[ $DRY -eq 0 ]]; then
  printf '%s\n' "$RESEARCH_TMP" > "$RECEIPT/research-temp-dir.txt"
  cp "$WORK/start-research-daemon.sh" "$RECEIPT/start-research-daemon.sh"
fi
install_file "$WORK/start-research-daemon.sh" "$START" 0755
install_file "$HERE/$LABEL.plist" "$DAEMON_PLIST" 0644
install_file "$HERE/$BOOT_LABEL.plist" "$BOOT_PLIST" 0644

require_not_loaded "$BOOT_LABEL" || fail_install "system/$BOOT_LABEL is loaded"
mark boot-job-bootstrapped
run launchctl bootstrap system "$BOOT_PLIST"
confirm_service_loaded "$BOOT_LABEL" || fail_install "system/$BOOT_LABEL not loaded"

# Start the research daemon. Record log positions first: the proof checks
# only bytes written after this point. The start step itself stops every
# leftover multica-research process and waits for the pf wall before the
# daemon starts.
require_not_loaded "$LABEL" || fail_install "system/$LABEL is loaded"
say "record $RECEIPT/daemon-log-baseline.txt and daemon-stderr-baseline.txt"
if [[ $DRY -eq 0 ]]; then
  for pair in "$H/.multica/daemon.log:daemon-log-baseline.txt" "$H/.multica/research-daemon.err.log:daemon-stderr-baseline.txt"; do
    log_path=${pair%%:*}; baseline=${pair##*:}
    if [[ -f $log_path ]]; then stat -f '%i %z' "$log_path" > "$RECEIPT/$baseline"; else echo missing > "$RECEIPT/$baseline"; fi
  done
fi
mark daemon-job-bootstrapped
run launchctl bootstrap system "$DAEMON_PLIST"

# ---------------------------------------------------------------------------
# (5) Verify the end state before calling the install complete.
# ---------------------------------------------------------------------------
confirm_service_loaded "$BOOT_LABEL" || fail_install "system/$BOOT_LABEL not loaded"
confirm_service_loaded "$LABEL" || fail_install "system/$LABEL not loaded"
say 'verify effective pf: enabled, main ruleset references the anchor, anchor rules verify'
if [[ $DRY -eq 0 ]]; then
  pfctl -s info 2>/dev/null | grep -q 'Status: Enabled' || fail_install 'pf is not enabled'
  pfctl -sr 2>/dev/null | grep -Fq "anchor \"$ANCHOR\"" || fail_install 'main ruleset does not reference the multica-research anchor'
  pfctl -a "$ANCHOR" -sr > "$RECEIPT/multica-research-rules-final.txt" 2>&1 || fail_install 'cannot read the research anchor'
  verify_pf_rules "$RECEIPT/multica-research-rules-final.txt" || fail_install 'effective research anchor rules do not verify'
fi

# ---------------------------------------------------------------------------
# (6) Done: mark complete, then (only then) drop the trap.
# ---------------------------------------------------------------------------
mark install-complete
if [[ $DRY -eq 0 ]]; then trap - ERR INT TERM; fi
echo "receipt: $RECEIPT"
echo "next: sudo bash $HERE/proof-test.sh --main-room <MAIN_ROOM_ID> --research-room <RESEARCH_ROOM_ID> [--task-token-check <RESULT_FILE>]"
