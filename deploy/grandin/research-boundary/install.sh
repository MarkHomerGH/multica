#!/bin/bash
# Install the research agent's wall: Seatbelt profile, start step, LaunchDaemon,
# the research wall proxy's LaunchDaemon, and its own pf anchor. Never touches
# the multica-agent or Hazmat anchors.
#
#   bash install.sh --dry-run --proxy-port N
#   sudo bash install.sh --proxy-port N
#
# Order: (1) preflight every source file, both accounts, their paths and the
# launchd/pf prerequisites, changing nothing; it refuses to run while any
# research job (pf boot job, proxy, daemon) is loaded (run rollback.sh first),
# so a failed attempt never stops a job it did not start; (2) open a receipt
# and an error trap; every change is recorded in the receipt BEFORE it is
# made; (3) pf, with a guarded reload (pf-guard.sh); (4) files and jobs: the
# pf boot job (verified writing a fresh self-address file), then the proxy
# (verified listening on 127.0.0.1 only, as its own account), then the
# research daemon; (5) verify all three jobs, the proxy listener, the
# self-address file and the effective anchor rules and tables; (6) write
# install-complete and only then drop the trap. Any failure before (6) runs
# rollback.sh on this attempt's receipt, which undoes exactly what the
# receipt recorded.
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
SELF_REFRESH=$BIN/pf-self-refresh.sh
PROFILE=$ROOT/multica-research.sb
START=$BIN/start-research-daemon.sh
TOKEN_FILE=$ROOT/etc/claude-token
LOG_DIR=/Library/Logs/multica-research
ANCHOR=multica-research
ANCHOR_FILE=/etc/pf.anchors/$ANCHOR
PU=multica-research-proxy
PROXY_ROOT=/usr/local/multica-research-proxy
PROXY_APP=$PROXY_ROOT/app
PROXY_PY=$PROXY_ROOT/venv/bin/python
PROXY_PROFILE=$PROXY_ROOT/multica-research-proxy.sb
# The self-address file: written by the pf boot job (pf-self-refresh.sh), read
# by the proxy (--self-addrs).
PROXY_RUN=$PROXY_ROOT/run
SELF_ADDRS=$PROXY_RUN/self-addrs.txt
SELF_ADDRS_WAIT=30
PROXY_LOG_DIR=/Library/Logs/multica-research-proxy
PROXY_LABEL=com.markhomer.multica-research-proxy
PROXY_PLIST=/Library/LaunchDaemons/$PROXY_LABEL.plist
PROXY_OUT_LOG=$LOG_DIR/proxy.out.log
PROXY_LISTEN_WAIT=20
PF_TABLE=research_proxy_private
PF_PRIVATE_NETS='127.0.0.0/8 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 100.64.0.0/10 169.254.0.0/16 ::1 fc00::/7 fe80::/10 64:ff9b::/96 64:ff9b:1::/48 ::/96 ::ffff:0.0.0.0/96 2002::/16 2001::/32'
# This machine's own addresses (pf's `self`, expanded when the anchor loads,
# then reloaded every 60 s by the pf boot job from the self-address file);
# always holds the loopback pair.
PF_SELF_TABLE=research_proxy_self
PF_SELF_REQUIRED='127.0.0.1 ::1'
SOURCES=(pf.anchor multica-research.sb multica-research-proxy.sb start-research-daemon.sh pf-self-refresh.sh "$LABEL.plist" "$BOOT_LABEL.plist" "$PROXY_LABEL.plist" pf-guard.sh proxy-listen.sh rollback.sh)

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
# into the anchor, both profiles, the start step and the proxy plist; the
# account's Darwin temp dir goes into the start step only.
render() {
  local src=$1 dst=$2 tmpdir=${3:-}
  sed -e "s|__RESEARCH_PROXY_PORT__|$PROXY_PORT|g" \
      -e "s|__RESEARCH_TMP__|${tmpdir:-__RESEARCH_TMP__}|g" "$src" > "$dst"
  if grep -q '__RESEARCH_PROXY_PORT__' "$dst"; then echo "unsubstituted port in $dst" >&2; return 1; fi
  if [[ -n $tmpdir ]] && grep -q '__RESEARCH_TMP__' "$dst"; then echo "unsubstituted temp dir in $dst" >&2; return 1; fi
}

# The anchor's exact rule set, in pfctl's numeric rendering, in order: the
# research account's two passes and two blocks, then the proxy account's
# loopback listener pass, its block to this machine's own addresses, its block
# to the private table, its two inbound blocks (every socket but the
# listener), its pass to 443 and its two outbound blocks. (The start step's
# readiness gate and proof-test.sh check the same set; selftest.sh runs them
# against the same fixtures.)
pf_expected_patterns() {
  local r=$RESEARCH_UID p=$PROXY_UID st='( flags [^ ]+)?( keep state)?'
  printf '%s\n' \
    "^pass out quick (inet )?proto tcp from any to 127[.]0[.]0[.]1 port 8080 user $r$st\$" \
    "^pass out quick (inet )?proto tcp from any to 127[.]0[.]0[.]1 port $PROXY_PORT user $r$st\$" \
    "^block return out quick proto tcp( all)? user $r\$" \
    "^block return out quick proto udp( all)? user $r\$" \
    "^pass in quick on lo0 (inet )?proto tcp from any to 127[.]0[.]0[.]1 port $PROXY_PORT user $p$st\$" \
    "^block return out quick proto tcp from any to <$PF_SELF_TABLE> user $p\$" \
    "^block return out quick proto tcp from any to <$PF_TABLE> user $p\$" \
    "^block return in quick proto tcp( all)? user $p\$" \
    "^block return in quick proto udp( all)? user $p\$" \
    "^pass out quick proto tcp from any to any port 443 user $p$st\$" \
    "^block return out quick proto tcp( all)? user $p\$" \
    "^block return out quick proto udp( all)? user $p\$"
}
# verify_pf_rules FILE [nv]: FILE holds `pfctl -a multica-research -sr`, or
# with "nv" the `pfctl -nvf` self-test output (its anchor reference and the
# two table definition lines are skipped). Every remaining line must match the expected
# rule at the same position, and there must be exactly as many.
verify_pf_rules() {
  local rules=$1 mode=${2:-} normalized want=() got=() i
  normalized=$(sed -E 's/[[:space:]]*=[[:space:]]*/ /g' "$rules") || return 1
  if [[ $mode == nv ]]; then
    normalized=$(grep -Ev "^anchor \"$ANCHOR\" all\$|^table <($PF_TABLE|$PF_SELF_TABLE)> " <<< "$normalized" || true)
  fi
  while IFS= read -r i; do want+=("$i"); done < <(pf_expected_patterns)
  while IFS= read -r i; do [[ -z ${i//[[:space:]]/} ]] || got+=("$i"); done <<< "$normalized"
  if [[ ${#got[@]} -ne ${#want[@]} ]]; then
    echo "anchor has ${#got[@]} rules; expected exactly ${#want[@]}" >&2; return 1
  fi
  for ((i = 0; i < ${#want[@]}; i++)); do
    grep -Eq -- "${want[$i]}" <<< "${got[$i]}" || { echo "anchor rule $((i + 1)) is not the expected one: ${got[$i]}" >&2; return 1; }
  done
}
# pf_without_notices INPUT OUTPUT: reject missing/empty captures and write a
# checked regular file with only pfctl's two exact ALTQ notices removed.
pf_without_notices() {
  [[ -f $1 && -r $1 && -s $1 ]] || return 1
  awk '$0 != "No ALTQ support in kernel" && $0 != "ALTQ related functions disabled"' "$1" > "$2" || return 1
  [[ -f $2 && -s $2 ]]
}
# verify_pf_table FILE: one table entry per line (`pfctl -t ... -T show`
# indents them); the set must be exactly PF_PRIVATE_NETS.
verify_pf_table() {
  local got want
  got=$(awk 'NF { print $1 }' "$1" | sort | tr '\n' ' ')
  want=$(tr ' ' '\n' <<< "$PF_PRIVATE_NETS" | sort | tr '\n' ' ')
  [[ -n $got && $got == "$want" ]] || { echo "table <$PF_TABLE> is not exactly: $PF_PRIVATE_NETS" >&2; return 1; }
}
# verify_pf_self_table FILE: `pfctl -t research_proxy_self -T show`; this
# machine's addresses vary, but `self` and every refresh always hold the
# loopback pair, so their presence proves the table exists and was filled.
verify_pf_self_table() {
  local want
  for want in $PF_SELF_REQUIRED; do
    awk -v w="$want" 'NF && $1 == w { found = 1 } END { exit !found }' "$1" \
      || { echo "table <$PF_SELF_TABLE> lacks $want (not loaded from self)" >&2; return 1; }
  done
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
  for f in "$LABEL.plist" "$BOOT_LABEL.plist" "$PROXY_LABEL.plist"; do
    plutil -lint "$HERE/$f" >/dev/null || preflight_fail "plist does not lint: $f"
  done
  bash -n "$HERE/rollback.sh" || preflight_fail 'rollback.sh does not parse'
  bash -n "$HERE/pf-guard.sh" || preflight_fail 'pf-guard.sh does not parse'
  bash -n "$HERE/proxy-listen.sh" || preflight_fail 'proxy-listen.sh does not parse'
  bash -n "$HERE/pf-self-refresh.sh" || preflight_fail 'pf-self-refresh.sh does not parse'
  # shellcheck source=proxy-listen.sh
  source "$HERE/proxy-listen.sh"
  # shellcheck source=pf-guard.sh
  source "$HERE/pf-guard.sh"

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

  # The proxy account and its root-owned program and interpreter
  # (setup-research-account.sh ran with the proxy/ folder staged).
  PROXY_UID=$(id -u $PU 2>/dev/null) || preflight_fail "account $PU missing; run setup-research-account.sh"
  [[ $PROXY_UID =~ ^[0-9]+$ && $PROXY_UID -ne 0 && $PROXY_UID -ne $RESEARCH_UID ]] || preflight_fail "account $PU has an invalid uid"
  [[ $(id -gn $PU 2>/dev/null) == "$PU" ]] || preflight_fail "account $PU must have its own primary group $PU"
  for f in "$PROXY_ROOT" "$PROXY_ROOT/venv" "$PROXY_ROOT/venv/bin" "$PROXY_PY" "$PROXY_APP" \
           "$PROXY_APP/research_proxy.py" "$PROXY_APP/open_web.py" "$PROXY_APP/egress_vendor" \
           "$PROXY_APP/egress_vendor/__init__.py" "$PROXY_APP/egress_vendor/tunnel_core.py"; do
    root_owned_not_writable "$f" || preflight_fail "$f missing, a symlink, not root-owned or group/other-writable (run setup-research-account.sh)"
  done
  [[ -x $PROXY_PY ]] || preflight_fail "$PROXY_PY is not executable"
  [[ -d $PROXY_LOG_DIR && ! -L $PROXY_LOG_DIR && $(stat -f '%Su:%Sg %Lp' "$PROXY_LOG_DIR") == "$PU:$PU 750" ]] \
    || preflight_fail "$PROXY_LOG_DIR must be a directory $PU:$PU 0750"
  # The self-address directory is (re)made root:wheel 0755 below; it must not
  # be a symlink or a file now.
  [[ ! -L $PROXY_RUN && ( ! -e $PROXY_RUN || -d $PROXY_RUN ) ]] \
    || preflight_fail "$PROXY_RUN is a symlink or not a directory"

  # launchd and pf prerequisites.
  [[ -x /bin/launchctl && -x /sbin/pfctl ]] || preflight_fail 'launchctl or pfctl missing'
  # No reinstall over loaded jobs: install never boots out a job it did not
  # bootstrap, so a failed attempt cannot leave a running wall stopped.
  for f in "$BOOT_LABEL" "$PROXY_LABEL" "$LABEL"; do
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
  # and run the real verifiers on pfctl's numeric-UID rendering.
  render "$HERE/pf.anchor" "$WORK/pf.anchor" || preflight_fail 'render pf.anchor'
  render "$HERE/multica-research.sb" "$WORK/multica-research.sb" || preflight_fail 'render profile'
  render "$HERE/multica-research-proxy.sb" "$WORK/multica-research-proxy.sb" || preflight_fail 'render proxy profile'
  # The proxy's own Seatbelt profile must compile and let the installed
  # interpreter load the installed program (--help imports every module).
  /usr/bin/sandbox-exec -f "$WORK/multica-research-proxy.sb" -D VENV="$PROXY_ROOT/venv" -D APP="$PROXY_APP" \
    -D LOG_DIR="$PROXY_LOG_DIR" "$PROXY_PY" -s -E "$PROXY_APP/research_proxy.py" --help >/dev/null 2>&1 \
    || preflight_fail "the proxy program does not start under multica-research-proxy.sb ($PROXY_PY $PROXY_APP/research_proxy.py --help)"
  render "$HERE/$PROXY_LABEL.plist" "$WORK/$PROXY_LABEL.plist" || preflight_fail 'render proxy plist'
  plutil -lint "$WORK/$PROXY_LABEL.plist" >/dev/null || preflight_fail 'rendered proxy plist does not lint'
  printf 'anchor "%s"\nload anchor "%s" from "%s"\n' "$ANCHOR" "$ANCHOR" "$WORK/pf.anchor" > "$WORK/main.conf"
  /sbin/pfctl -nvf "$WORK/main.conf" > "$WORK/rules.txt" || { echo 'pf self-test: FAIL (parse)' >&2; exit 1; }
  verify_pf_rules "$WORK/rules.txt" nv || { echo 'pf self-test: FAIL (rules)' >&2; exit 1; }
  sed -n "s/^table <$PF_TABLE> const { \(.*\) }\$/\1/p" "$WORK/rules.txt" | tr ' ' '\n' > "$WORK/table.txt"
  verify_pf_table "$WORK/table.txt" || { echo 'pf self-test: FAIL (table)' >&2; exit 1; }
  sed -n "s/^table <$PF_SELF_TABLE> { \(.*\) }\$/\1/p" "$WORK/rules.txt" | tr ' ' '\n' > "$WORK/self.txt"
  verify_pf_self_table "$WORK/self.txt" || { echo 'pf self-test: FAIL (self table)' >&2; exit 1; }
  echo 'pf self-test: PASS'

  if [[ $DRY -eq 0 ]]; then
    /sbin/pfctl -nf /etc/pf.conf >/dev/null || preflight_fail 'current /etc/pf.conf does not parse'
    # A whole reload follows; it must not be able to drop a live-only main rule.
    pf_main_matches_conf "$WORK" || preflight_fail 'the live main pf ruleset differs from what /etc/pf.conf loads (lines above)'
    PL=$(proxy_listeners "$PROXY_PORT") || preflight_fail 'cannot read TCP listeners'
    [[ -z $PL ]] \
      || preflight_fail "something already listens on TCP port $PROXY_PORT; choose another --proxy-port or stop it"
    RESEARCH_TMP=$(sudo -u $U /usr/bin/getconf DARWIN_USER_TEMP_DIR) || preflight_fail 'no Darwin temp dir for the account'
    RESEARCH_TMP=$(cd "$RESEARCH_TMP" && pwd -P) || preflight_fail 'account temp dir unreachable'
    [[ $RESEARCH_TMP =~ ^/private/var/folders/[A-Za-z0-9_./-]+$ ]] || preflight_fail 'invalid research temp directory'
    render "$HERE/start-research-daemon.sh" "$WORK/start-research-daemon.sh" "$RESEARCH_TMP" || preflight_fail 'render start step'
  else
    say "skip: proxy port and account temp dir lookups need root; start step rendered with a sample path for the syntax check"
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
say "pfctl -a multica-agent -sr > $RECEIPT/multica-agent-rules-before.txt"
if [[ $DRY -eq 0 ]]; then
  pfctl -a multica-agent -sr > "$RECEIPT/multica-agent-rules-before.txt" 2>&1 \
    || fail_install 'cannot read multica-agent anchor before pf reload'
  [[ -s $RECEIPT/multica-agent-rules-before.txt ]] \
    || fail_install 'multica-agent anchor capture before pf reload is empty'
fi
# Complete effective ruleset before any pf change: main rules and NAT, every
# anchor pfctl -sA lists (recursing with pfctl -a <anchor> -sA), and each
# anchor's own rules. The guarded reload compares against this too.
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
  # The proxy program's recorded interpreter version and file hashes (written
  # by setup-research-account.sh), for review.
  for f in python-version.txt app.sha256; do
    if [[ -f $PROXY_ROOT/$f ]]; then cp -p "$PROXY_ROOT/$f" "$RECEIPT/proxy-$f"; fi
  done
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
    echo 'pf: rules outside multica-research differ from the pre-change snapshot; restoring the saved pre-change pf.conf, then each changed anchor from its saved live rules' >&2
    pf_restore "$RECEIPT/pf-snapshot-pre-change.txt" "$RECEIPT" install_pf_restore || true
    fail_install 'pf drift against the pre-change snapshot'
  fi
fi
capture "$RECEIPT/pf-enable-token.txt" pfctl -E
say "pfctl -a $ANCHOR -sr > $RECEIPT/multica-research-rules.txt; pfctl -a $ANCHOR -t $PF_TABLE -T show > $RECEIPT/multica-research-table.txt"
if [[ $DRY -eq 0 ]]; then
  # stderr apart: once pf is enabled, pfctl adds "No ALTQ support in kernel" /
  # "ALTQ related functions disabled" notices, which are not rules.
  pfctl -a "$ANCHOR" -sr > "$RECEIPT/multica-research-rules.txt" 2> "$RECEIPT/multica-research-rules.stderr.txt"
  cat "$RECEIPT/multica-research-rules.txt"
  verify_pf_rules "$RECEIPT/multica-research-rules.txt" || fail_install 'research anchor rules do not verify'
  pfctl -a "$ANCHOR" -t "$PF_TABLE" -T show > "$RECEIPT/multica-research-table.txt" 2>/dev/null \
    || fail_install "cannot read table <$PF_TABLE> in the research anchor"
  verify_pf_table "$RECEIPT/multica-research-table.txt" || fail_install 'research anchor private table does not verify'
  pfctl -a "$ANCHOR" -t "$PF_SELF_TABLE" -T show > "$RECEIPT/multica-research-self.txt" 2>/dev/null \
    || fail_install "cannot read table <$PF_SELF_TABLE> in the research anchor"
  verify_pf_self_table "$RECEIPT/multica-research-self.txt" || fail_install 'research anchor self table does not verify'
  pfctl -a multica-agent -sr > "$RECEIPT/multica-agent-rules-after.txt" 2>&1 \
    || fail_install 'cannot read multica-agent anchor after pf reload'
  pf_without_notices "$RECEIPT/multica-agent-rules-before.txt" "$RECEIPT/multica-agent-rules-before.normalized.txt" \
    || fail_install 'cannot normalize pre-install multica-agent anchor rules'
  pf_without_notices "$RECEIPT/multica-agent-rules-after.txt" "$RECEIPT/multica-agent-rules-after.normalized.txt" \
    || fail_install 'cannot normalize post-install multica-agent anchor rules'
  cmp -s "$RECEIPT/multica-agent-rules-before.normalized.txt" "$RECEIPT/multica-agent-rules-after.normalized.txt" \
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

# Both profiles (root-owned) and the account's named state directories.
install_file "$WORK/multica-research.sb" "$PROFILE" 0644
install_file "$WORK/multica-research-proxy.sb" "$PROXY_PROFILE" 0644
run install -d -o $U -g $U -m 0700 $H/multica_workspaces $H/.multica $H/.claude $H/.cache $H/.t
run install -d -o root -g wheel -m 0755 "$LOG_DIR"
# The self-address directory: only root (the pf boot job) writes in it; the
# proxy reads the one file (its profile allows nothing else here).
run install -d -o root -g wheel -m 0755 "$PROXY_RUN"
# launchd's stdout/stderr for the proxy job: a proxy-owned file inside the
# root-owned log dir, so whichever identity launchd opens it as can append,
# and the proxy account can never swap it for a symlink.
say "create $PROXY_OUT_LOG as $PU:$PU 0640 if absent"
if [[ $DRY -eq 0 ]]; then
  [[ -e $PROXY_OUT_LOG ]] || install -o $PU -g $PU -m 0640 /dev/null "$PROXY_OUT_LOG"
  [[ -f $PROXY_OUT_LOG && ! -L $PROXY_OUT_LOG ]] || fail_install "$PROXY_OUT_LOG is not a regular file"
  chown $PU:$PU "$PROXY_OUT_LOG"
  chmod 0640 "$PROXY_OUT_LOG"
fi

# Start step, daemon plist, the pf boot job and its refresh loop (enables pf,
# loads only this anchor, then keeps the self-address file and table current;
# see README "pf at boot") and the proxy plist.
if [[ $DRY -eq 0 ]]; then
  printf '%s\n' "$RESEARCH_TMP" > "$RECEIPT/research-temp-dir.txt"
  cp "$WORK/start-research-daemon.sh" "$RECEIPT/start-research-daemon.sh"
  cp "$WORK/$PROXY_LABEL.plist" "$RECEIPT/$PROXY_LABEL.plist.rendered"
fi
install_file "$WORK/start-research-daemon.sh" "$START" 0755
install_file "$HERE/pf-self-refresh.sh" "$SELF_REFRESH" 0755
install_file "$HERE/$LABEL.plist" "$DAEMON_PLIST" 0644
install_file "$HERE/$BOOT_LABEL.plist" "$BOOT_PLIST" 0644
install_file "$WORK/$PROXY_LABEL.plist" "$PROXY_PLIST" 0644

require_not_loaded "$BOOT_LABEL" || fail_install "system/$BOOT_LABEL is loaded"
mark boot-job-bootstrapped
# The self-address file must be written by this boot job, so anything written
# before this second (a file left by an earlier install) does not count.
BOOT_STARTED=$(date +%s)
run launchctl bootstrap system "$BOOT_PLIST"
confirm_service_loaded "$BOOT_LABEL" || fail_install "system/$BOOT_LABEL not loaded"
say "wait up to ${SELF_ADDRS_WAIT}s: $SELF_ADDRS written by the pf boot job since it started, root:wheel 0644, not a symlink, lists 127.0.0.1 and ::1"
if [[ $DRY -eq 0 ]]; then
  SELF_STATE=$(trap - ERR; self_addrs_wait "$SELF_ADDRS" "$BOOT_STARTED" "$SELF_ADDRS_WAIT") \
    || fail_install "the pf boot job did not write a fresh $SELF_ADDRS ($SELF_STATE); see $LOG_DIR/pf-boot.log"
  cp -p "$SELF_ADDRS" "$RECEIPT/self-addrs.txt"
  echo "self-address file: $SELF_STATE (ok, age seconds, addresses, non-loopback)"
fi

# The proxy, before the research daemon: it must listen on 127.0.0.1 only,
# as its own account, before the agent can use it.
require_not_loaded "$PROXY_LABEL" || fail_install "system/$PROXY_LABEL is loaded"
mark proxy-job-bootstrapped
run launchctl bootstrap system "$PROXY_PLIST"
confirm_service_loaded "$PROXY_LABEL" || fail_install "system/$PROXY_LABEL not loaded"
say "wait up to ${PROXY_LISTEN_WAIT}s: every listener on TCP $PROXY_PORT is 127.0.0.1:$PROXY_PORT owned by $PU (lsof)"
if [[ $DRY -eq 0 ]]; then
  PROXY_STATE=$(trap - ERR; proxy_wait_listening "$PROXY_PORT" "$PROXY_UID" "$PROXY_LISTEN_WAIT") \
    || fail_install "proxy not listening on 127.0.0.1:$PROXY_PORT only as $PU ($PROXY_STATE); see $PROXY_OUT_LOG"
  echo "proxy: listening on 127.0.0.1:$PROXY_PORT only, as $PU"
fi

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
confirm_service_loaded "$PROXY_LABEL" || fail_install "system/$PROXY_LABEL not loaded"
confirm_service_loaded "$LABEL" || fail_install "system/$LABEL not loaded"
say 'verify the proxy: still listening on 127.0.0.1 only, and its job process runs as the proxy account'
if [[ $DRY -eq 0 ]]; then
  PROXY_STATE=$(trap - ERR; proxy_listen_state "$PROXY_PORT" "$PROXY_UID") \
    || fail_install "proxy listener changed: $PROXY_STATE"
  PROXY_PID=$(trap - ERR; launchctl print "system/$PROXY_LABEL" 2>/dev/null | awk '$1 == "pid" && $2 == "=" { print $3; exit }') \
    || fail_install 'cannot read proxy job pid'
  [[ $PROXY_PID =~ ^[0-9]+$ ]] || fail_install 'proxy job pid is invalid'
  PROXY_PID_UID=$(trap - ERR; ps -o uid= -p "$PROXY_PID" 2>/dev/null | tr -d ' ') \
    || fail_install 'cannot read proxy job process uid'
  [[ $PROXY_PID_UID == "$PROXY_UID" ]] \
    || fail_install "the proxy job's process does not run as $PU"
fi
say "verify the self-address file is still fresh ($SELF_ADDRS)"
if [[ $DRY -eq 0 ]]; then
  SELF_STATE=$(trap - ERR; self_addrs_state "$SELF_ADDRS" "$BOOT_STARTED") \
    || fail_install "self-address file not in order: $SELF_STATE"
fi
say 'verify effective pf: enabled, main ruleset references the anchor, anchor rules, private table and self table verify'
if [[ $DRY -eq 0 ]]; then
  pfctl -s info 2>/dev/null | grep -q 'Status: Enabled' || fail_install 'pf is not enabled'
  pfctl -sr 2>/dev/null | grep -Fq "anchor \"$ANCHOR\"" || fail_install 'main ruleset does not reference the multica-research anchor'
  pfctl -a "$ANCHOR" -sr > "$RECEIPT/multica-research-rules-final.txt" 2> "$RECEIPT/multica-research-rules-final.stderr.txt" || fail_install 'cannot read the research anchor'
  verify_pf_rules "$RECEIPT/multica-research-rules-final.txt" || fail_install 'effective research anchor rules do not verify'
  pfctl -a "$ANCHOR" -t "$PF_TABLE" -T show > "$RECEIPT/multica-research-table-final.txt" 2>/dev/null \
    || fail_install "cannot read table <$PF_TABLE> in the research anchor"
  verify_pf_table "$RECEIPT/multica-research-table-final.txt" || fail_install 'effective private table does not verify'
  pfctl -a "$ANCHOR" -t "$PF_SELF_TABLE" -T show > "$RECEIPT/multica-research-self-final.txt" 2>/dev/null \
    || fail_install "cannot read table <$PF_SELF_TABLE> in the research anchor"
  verify_pf_self_table "$RECEIPT/multica-research-self-final.txt" || fail_install 'effective self table does not verify'
fi

# ---------------------------------------------------------------------------
# (6) Done: mark complete, then (only then) drop the trap.
# ---------------------------------------------------------------------------
mark install-complete
if [[ $DRY -eq 0 ]]; then trap - ERR INT TERM; fi
echo "receipt: $RECEIPT"
echo "next: sudo bash $HERE/proof-test.sh --main-room <MAIN_ROOM_ID> --research-room <RESEARCH_ROOM_ID> [--task-token-check <RESULT_FILE>]"
