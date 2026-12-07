#!/bin/bash
# Grandin: create the dedicated, unprivileged macOS accounts for the research
# agent (homer-workspace spec v0.8 board-work-market.md section 7, layers 2
# and 3): multica-research runs the research agent's Multica daemon;
# multica-research-proxy runs the research wall proxy, the agent's only way
# to the internet. Sibling of setup-agent-account.sh. Run as an administrator:
#
#   sudo bash setup-research-account.sh /Users/mark/.local/share/multica-research-stage
#
# The stage dir (prepared by the operator session, mode 700) must hold:
#   multica        daemon CLI, built from the pinned fork commit
#   claude         Claude Code CLI binary (native, standalone)
#   daemon-token   Multica personal access token of the research-runner
#                  board user (a plain member of the research room only)
#   proxy/         the research wall proxy, copied from homer-workspace
#                  src/work_market/: research_proxy.py, open_web.py,
#                  egress_vendor/__init__.py, egress_vendor/tunnel_core.py
#
# The Claude token is NOT staged: it is entered later by hidden prompt with
# research-boundary/enter-claude-token.sh. The LaunchDaemons and the proxy's
# Seatbelt profile (research-boundary/multica-research-proxy.sb, which reads
# only the python@3.14 Cellar directory checked below) are installed by
# research-boundary/install.sh, not here. This script makes the root-owned
# self-address directory (/usr/local/multica-research-proxy/run) the pf boot
# job writes the proxy's --self-addrs file into; install.sh makes it too.
#
# Idempotent: re-running repairs both accounts, ownership, binaries, CLI
# config, the proxy program (replaced as a whole from the stage dir) and the
# proxy interpreter (rebuilt only when the Homebrew Python version changed).
# A re-run needs a fresh daemon-token in the stage dir (it is deleted after
# login). After a re-run, restart the proxy job (README "Change management").
set -euo pipefail

STAGE="${1:?usage: sudo bash setup-research-account.sh <stage-dir>}"
U=multica-research
G=multica-research
H=/Users/$U
ROOT=/usr/local/multica-research
BIN=$ROOT/bin
ETC=$ROOT/etc
PU=multica-research-proxy
PG=multica-research-proxy
PROXY_ROOT=/usr/local/multica-research-proxy
APP=$PROXY_ROOT/app
VENV=$PROXY_ROOT/venv
PROXY_RUN=$PROXY_ROOT/run
PROXY_LOG_DIR=/Library/Logs/multica-research-proxy
PYBASE=/opt/homebrew/bin/python3.14
PROXY_FILES=(research_proxy.py open_web.py egress_vendor/__init__.py egress_vendor/tunnel_core.py)

# Everything is checked before anything changes.
[[ $EUID -eq 0 ]] || { echo "run with sudo"; exit 1; }
for f in multica claude daemon-token; do
  [[ -s "$STAGE/$f" ]] || { echo "missing $STAGE/$f"; exit 1; }
done
[[ -d $STAGE/proxy && ! -L $STAGE/proxy && -d $STAGE/proxy/egress_vendor && ! -L $STAGE/proxy/egress_vendor ]] \
  || { echo "missing $STAGE/proxy/ or $STAGE/proxy/egress_vendor/ (stage the proxy program; README step 2)"; exit 1; }
for f in "${PROXY_FILES[@]}"; do
  [[ -f $STAGE/proxy/$f && ! -L $STAGE/proxy/$f ]] || { echo "missing $STAGE/proxy/$f (or a symlink)"; exit 1; }
  [[ $f == */__init__.py || -s $STAGE/proxy/$f ]] || { echo "empty $STAGE/proxy/$f"; exit 1; }
done
[[ -x $PYBASE ]] || { echo "refusing: $PYBASE missing (install Homebrew python@3.14 first)"; exit 1; }
PY_VERSION=$("$PYBASE" -I -c 'import sys; assert sys.version_info[:2] == (3, 14); print(sys.version.split()[0])') \
  || { echo "refusing: $PYBASE is not CPython 3.14"; exit 1; }
# Syntax only (compile, never run), so a broken copy is refused before install.
"$PYBASE" -I -B -c 'import sys
for p in sys.argv[1:]:
    compile(open(p, encoding="utf-8").read(), p, "exec")' "${PROXY_FILES[@]/#/$STAGE/proxy/}" \
  || { echo "refusing: a staged proxy file does not compile with Python $PY_VERSION"; exit 1; }
[[ ! -L $PROXY_RUN && ( ! -e $PROXY_RUN || -d $PROXY_RUN ) ]] \
  || { echo "refusing: $PROXY_RUN is a symlink or not a directory"; exit 1; }

echo "== 1. group + hidden standard user with its OWN primary group (not staff, not admin)"
if ! dscl . -read /Groups/$G >/dev/null 2>&1; then
  dseditgroup -o create -r "Multica research agent (Grandin v0.8)" $G
fi
GID=$(dscl . -read /Groups/$G PrimaryGroupID | awk '{print $2}')
if ! id $U >/dev/null 2>&1; then
  # Random password nobody knows; the account is never logged into interactively.
  sysadminctl -addUser $U -fullName "Multica Research Agent (Grandin)" \
    -shell /bin/zsh -home $H -password "$(openssl rand -base64 33)"
fi
dscl . -create /Users/$U PrimaryGroupID "$GID"
dscl . -create /Users/$U IsHidden 1
dseditgroup -o edit -d $U -t user staff 2>/dev/null || true
dseditgroup -o edit -d $U -t user admin 2>/dev/null || true
# No ssh: never a member of the Remote Login access group.
dseditgroup -o edit -d $U -t user com.apple.access_ssh 2>/dev/null || true
createhomedir -c -u $U >/dev/null 2>&1 || true
chown -R $U:$G $H
chmod 700 $H

echo "== 1b. proxy account: hidden, own primary group, no home, no shell, no password, no ssh"
if ! dscl . -read /Groups/$PG >/dev/null 2>&1; then
  dseditgroup -o create -r "Multica research wall proxy (Grandin v0.8)" $PG
fi
PGID=$(dscl . -read /Groups/$PG PrimaryGroupID | awk '{print $2}')
[[ $PGID =~ ^[0-9]+$ && $PGID -ne 0 && $PGID -ne 20 && $PGID -ne 80 && $PGID -ne $GID ]] \
  || { echo "group $PG has an unexpected id: $PGID"; exit 1; }
# Created with dscl, not sysadminctl, so nothing ever makes or claims a home
# directory: NFSHomeDirectory is /var/empty (root-owned, empty).
free_uid() {
  local used uid=501
  used=$(dscl . -list /Users UniqueID | awk '{print $2}')
  while grep -qx "$uid" <<< "$used"; do uid=$((uid + 1)); done
  echo "$uid"
}
if ! id $PU >/dev/null 2>&1; then
  dscl . -create /Users/$PU
  dscl . -create /Users/$PU UniqueID "$(free_uid)"
fi
dscl . -create /Users/$PU PrimaryGroupID "$PGID"
dscl . -create /Users/$PU RealName "Multica Research Proxy (Grandin)"
dscl . -create /Users/$PU UserShell /usr/bin/false
dscl . -create /Users/$PU NFSHomeDirectory /var/empty
# No password at all ('*', no AuthenticationAuthority): nobody can log in.
dscl . -create /Users/$PU Password '*'
dscl . -delete /Users/$PU AuthenticationAuthority 2>/dev/null || true
dscl . -create /Users/$PU IsHidden 1
for grp in staff admin com.apple.access_ssh $G; do
  dseditgroup -o edit -d $PU -t user $grp 2>/dev/null || true
done

echo "== 2. root-owned binaries the agent can run but not modify"
install -d -o root -g wheel -m 755 $ROOT $BIN
install -o root -g wheel -m 755 "$STAGE/multica" "$STAGE/claude" $BIN/

echo "== 2b. proxy program: root-owned 0644 in $APP (replaced as a whole)"
install -d -o root -g wheel -m 755 $PROXY_ROOT
rm -rf "$PROXY_ROOT"/.app.*
NEW=$(mktemp -d "$PROXY_ROOT/.app.XXXXXX")
chown root:wheel "$NEW"; chmod 755 "$NEW"
install -d -o root -g wheel -m 755 "$NEW/egress_vendor"
for f in "${PROXY_FILES[@]}"; do
  install -o root -g wheel -m 644 "$STAGE/proxy/$f" "$NEW/$f"
done
if [[ -e $APP ]]; then mv "$APP" "$PROXY_ROOT/.app.previous"; fi
mv "$NEW" "$APP"
rm -rf "$PROXY_ROOT/.app.previous"
( cd "$APP" && shasum -a 256 "${PROXY_FILES[@]}" ) > "$PROXY_ROOT/app.sha256.tmp"
install -o root -g wheel -m 644 "$PROXY_ROOT/app.sha256.tmp" "$PROXY_ROOT/app.sha256"
rm -f "$PROXY_ROOT/app.sha256.tmp"

echo "== 2c. proxy interpreter: root-owned venv (copies) from $PYBASE $PY_VERSION"
HAVE=none
if [[ -x $VENV/bin/python && ! -L $VENV/bin/python ]]; then
  HAVE=$("$VENV/bin/python" -I -c 'import sys; print(sys.version.split()[0])' 2>/dev/null || echo broken)
fi
if [[ $HAVE != "$PY_VERSION" ]]; then
  echo "venv python: $HAVE -> $PY_VERSION (rebuilding)"
  "$PYBASE" -I -m venv --copies --clear --without-pip "$VENV"
fi
chown -R root:wheel "$VENV"
chmod -R go-w "$VENV"
[[ -f $VENV/bin/python && ! -L $VENV/bin/python ]] || { echo "$VENV/bin/python is missing or a symlink"; exit 1; }
GOT=$("$VENV/bin/python" -I -c 'import sys; print(sys.version.split()[0])')
[[ $GOT == "$PY_VERSION" ]] || { echo "venv python is $GOT, expected $PY_VERSION"; exit 1; }
BASE=$("$VENV/bin/python" -I -c 'import sys; print(sys.base_prefix)')
# The proxy's Seatbelt profile reads Homebrew only under this Cellar directory
# and executes only the framework's Python.app there; refuse a venv that
# would need anything else.
BASE_REAL=$(cd "$BASE" && pwd -P)
[[ $BASE_REAL == /opt/homebrew/Cellar/python@3.14/*/Frameworks/Python.framework/Versions/3.14 ]] \
  || { echo "refusing: the venv's base $BASE_REAL is not under /opt/homebrew/Cellar/python@3.14 (multica-research-proxy.sb reads only that)"; exit 1; }
[[ -x $BASE_REAL/Resources/Python.app/Contents/MacOS/Python ]] \
  || { echo "refusing: $BASE_REAL/Resources/Python.app/Contents/MacOS/Python missing (the profile's only other executable)"; exit 1; }
{
  echo "python $GOT"
  echo "source $PYBASE -> $(realpath "$PYBASE")"
  echo "base_prefix $BASE (owner $(stat -f %Su "$BASE"))"
  echo "built $(date -u +%Y-%m-%dT%H:%M:%SZ)"
} > "$PROXY_ROOT/python-version.txt.tmp"
install -o root -g wheel -m 644 "$PROXY_ROOT/python-version.txt.tmp" "$PROXY_ROOT/python-version.txt"
rm -f "$PROXY_ROOT/python-version.txt.tmp"
cat "$PROXY_ROOT/python-version.txt"

echo "== 2d. proxy decision log dir: $PU:$PG 0750"
[[ ! -L $PROXY_LOG_DIR ]] || { echo "$PROXY_LOG_DIR is a symlink"; exit 1; }
install -d -o $PU -g $PG -m 750 $PROXY_LOG_DIR
chown $PU:$PG $PROXY_LOG_DIR
chmod 750 $PROXY_LOG_DIR

echo "== 2e. self-address dir: root:wheel 0755 (the pf boot job writes the proxy's --self-addrs file here)"
install -d -o root -g wheel -m 755 $PROXY_RUN
chown root:wheel $PROXY_RUN
chmod 755 $PROXY_RUN

echo "== 3. root-owned secret dir for the Claude token (filled by enter-claude-token.sh)"
install -d -o root -g $G -m 750 $ETC

echo "== 4. Claude state dir and settings: auto-update off (the start script also forces it)"
install -d -o $U -g $G -m 700 $H/.claude
SETTINGS_TMP=$(mktemp "$H/.claude/.settings.XXXXXX")
cat > "$SETTINGS_TMP" <<'JSON'
{
  "env": {
    "DISABLE_AUTOUPDATER": "1",
    "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1"
  }
}
JSON
chown $U:$G "$SETTINGS_TMP"; chmod 600 "$SETTINGS_TMP"
mv -f "$SETTINGS_TMP" $H/.claude/settings.json

echo "== 5. Multica CLI config + research-runner token (loopback server; token via stdin, never on argv)"
run_as() { sudo -u $U -H env HOME=$H PATH=$BIN:/usr/bin:/bin "$@"; }
run_as $BIN/multica config set server_url http://127.0.0.1:8080
run_as $BIN/multica config set app_url http://homer-studio:8780
run_as $BIN/multica config set disable_auto_update true
run_as $BIN/multica config set disable_auto_reload true
TOKEN_TMP=$(mktemp "$H/.tok.XXXXXX")
trap 'rm -f "$TOKEN_TMP"' EXIT
cat "$STAGE/daemon-token" > "$TOKEN_TMP"
chown $U:$G "$TOKEN_TMP"; chmod 600 "$TOKEN_TMP"
# `multica login --token` with no value reads the token from stdin
# (server/cmd/multica/cmd_auth.go runAuthLoginToken).
run_as $BIN/multica login --token < "$TOKEN_TMP" >/dev/null
rm -f "$TOKEN_TMP" "$STAGE/daemon-token"
trap - EXIT

echo "== 6. proofs (each line must say DENIED / ABSENT / OK)"
id $U
id $PU
FAILS=0
probe() { if run_as /bin/sh -c "$2" >/dev/null 2>&1; then echo "FAIL  $1 (agent CAN do this)"; FAILS=$((FAILS+1)); else echo "DENIED $1"; fi; }
run_as_proxy() { sudo -u $PU env -i HOME=/var/empty PATH=/usr/bin:/bin "$@"; }
probe_proxy() { if run_as_proxy /bin/sh -c "cd /var/empty && $2" >/dev/null 2>&1; then echo "FAIL  $1 (proxy account CAN do this)"; FAILS=$((FAILS+1)); else echo "DENIED $1 (proxy account)"; fi; }
probe "list /Users/mark"              "ls /Users/mark"
probe "read Mark's SSH dir"           "ls /Users/mark/.ssh"
probe "read Mark's gh login"          "cat /Users/mark/.config/gh/hosts.yml"
probe "list /Users/multica-agent"     "ls /Users/multica-agent"
probe "write the research binaries"   "touch $BIN/multica $BIN/claude"
probe "write the token directory"     "touch $ETC/probe"
probe "write the proxy program"       "touch $APP/research_proxy.py"
probe "write the proxy interpreter"   "touch $VENV/bin/python"
probe "list the proxy decision log"   "ls $PROXY_LOG_DIR"
probe "write the self-address dir"    ": > $PROXY_RUN/probe"
probe_proxy "list /Users/mark"            "ls /Users/mark"
probe_proxy "list the research home"      "ls $H"
probe_proxy "list the Claude token dir"   "ls $ETC"
probe_proxy "write the proxy program"     "touch $APP/research_proxy.py"
probe_proxy "add a file to the proxy program" ": > $APP/probe.py"
probe_proxy "write the proxy interpreter" "touch $VENV/bin/python"
probe_proxy "write the research binaries" "touch $BIN/multica"
probe_proxy "write the self-address dir"  ": > $PROXY_RUN/probe"
probe_proxy "write /var/empty"            ": > /var/empty/probe"
if run_as_proxy /bin/sh -c ": > '$PROXY_LOG_DIR/.probe' && rm -f '$PROXY_LOG_DIR/.probe'" >/dev/null 2>&1; then
  echo "OK    proxy account can write its decision log dir"
else
  echo "FAIL  proxy account cannot write $PROXY_LOG_DIR"; FAILS=$((FAILS+1))
fi
for acct in $U $PU; do
  for grp in admin staff com.apple.access_ssh; do
    if dseditgroup -o checkmember -m $acct $grp 2>/dev/null | grep -q '^yes'; then
      echo "FAIL  $acct is a member of $grp"; FAILS=$((FAILS+1))
    else
      echo "ABSENT $acct in $grp"
    fi
  done
done
if dseditgroup -o checkmember -m $PU $G 2>/dev/null | grep -q '^yes'; then
  echo "FAIL  $PU is a member of $G (could read the Claude token)"; FAILS=$((FAILS+1))
else
  echo "ABSENT $PU in $G"
fi
dsattr() { dscl . -read "/Users/$PU" "$1" 2>/dev/null | awk 'NR == 1 { $1 = ""; sub(/^ /, ""); print }'; }
for pair in "UserShell:/usr/bin/false" "NFSHomeDirectory:/var/empty" "PrimaryGroupID:$PGID" "IsHidden:1" "Password:*"; do
  key=${pair%%:*}; want=${pair#*:}
  if [[ $(dsattr "$key") == "$want" ]]; then echo "OK    $PU $key $want"; else echo "FAIL  $PU $key is '$(dsattr "$key")', expected '$want'"; FAILS=$((FAILS+1)); fi
done
# dscl may exit 0 even for a missing key. Its stderr is part of this proof.
authentication_authority_state() {
  local user=$1 output error_file status=0 error
  error_file=$(mktemp) || return 2
  output=$(dscl . -read "/Users/$user" AuthenticationAuthority 2>"$error_file") || status=$?
  error=$(cat "$error_file") || { rm -f "$error_file"; return 2; }
  rm -f "$error_file" || return 2
  if [[ $status -eq 0 && -z $error && $output == AuthenticationAuthority:* ]]; then
    echo present; return 0
  fi
  if [[ -z $output && $error == 'No such key: AuthenticationAuthority' ]]; then
    echo absent; return 0
  fi
  echo error; return 2
}
AA_STATE=$(authentication_authority_state "$PU") || AA_STATE=error
case $AA_STATE in
  absent) echo "ABSENT $PU password login" ;;
  present) echo "FAIL  $PU has an AuthenticationAuthority (a password login)"; FAILS=$((FAILS+1)) ;;
  *) echo "FAIL  cannot verify $PU AuthenticationAuthority"; FAILS=$((FAILS+1)) ;;
esac
if [[ $(stat -f '%Su %Lp' /var/empty) =~ ^root\ (755|555|711|511)$ ]]; then
  echo "OK    /var/empty $(stat -f '%Su:%Sg %Lp' /var/empty)"
else
  echo "FAIL  /var/empty is $(stat -f '%Su:%Sg %Lp' /var/empty)"; FAILS=$((FAILS+1))
fi
if ! dscl . -read /Groups/com.apple.access_ssh >/dev/null 2>&1 &&
   systemsetup -getremotelogin 2>/dev/null | grep -qi ': on'; then
  echo "WARN  Remote Login is on with no access group: every account may ssh in (these have no keys; $U has an unknown password, $PU none and no shell)"
fi
for c in gh codex opencode ssh-agent; do
  if run_as /bin/sh -c "command -v $c" >/dev/null 2>&1; then echo "PRESENT $c on agent PATH"; else echo "ABSENT $c on agent PATH"; fi
done
for p in .ssh .config/gh .git-credentials .netrc .aws; do
  if [[ -e $H/$p ]]; then echo "FAIL  agent has ~/$p"; FAILS=$((FAILS+1)); else echo "ABSENT agent ~/$p"; fi
done
if run_as /usr/bin/git config --global --get-regexp '^credential' >/dev/null 2>&1; then
  echo "FAIL  agent has a git credential helper"; FAILS=$((FAILS+1))
else
  echo "ABSENT agent git credential helper"
fi
BASE_OWNER=$(stat -f %Su "$BASE")
if [[ $BASE_OWNER != root ]]; then
  echo "NOTE  the proxy's standard library comes from $BASE, owned by $BASE_OWNER (README \"Known limits\")"
fi
stat -f 'OK    %N %Su:%Sg %Sp' $BIN/multica $BIN/claude $ETC $PROXY_ROOT $APP "${PROXY_FILES[@]/#/$APP/}" $VENV/bin/python $PROXY_LOG_DIR $PROXY_RUN
[[ $FAILS -eq 0 ]] || { echo "$FAILS setup proofs failed"; exit 1; }
echo "done. next: sudo bash research-boundary/enter-claude-token.sh"
