#!/bin/bash
# Grandin: create the dedicated, unprivileged macOS account that runs the
# research agent's Multica daemon (homer-workspace spec v0.8
# board-work-market.md section 7, layer 2). Sibling of setup-agent-account.sh.
# Run ONCE as an administrator:
#
#   sudo bash setup-research-account.sh /Users/mark/.local/share/multica-research-stage
#
# The stage dir (prepared by the operator session, mode 700) must hold:
#   multica        daemon CLI, built from the pinned fork commit
#   claude         Claude Code CLI binary (native, standalone)
#   daemon-token   Multica personal access token of the research-runner
#                  board user (a plain member of the research room only)
#
# The Claude token is NOT staged: it is entered later by hidden prompt with
# research-boundary/enter-claude-token.sh. The LaunchDaemon is installed by
# research-boundary/install.sh, not here.
#
# Idempotent: re-running repairs ownership, binaries and CLI config.
set -euo pipefail

STAGE="${1:?usage: sudo bash setup-research-account.sh <stage-dir>}"
U=multica-research
G=multica-research
H=/Users/$U
ROOT=/usr/local/multica-research
BIN=$ROOT/bin
ETC=$ROOT/etc

[[ $EUID -eq 0 ]] || { echo "run with sudo"; exit 1; }
for f in multica claude daemon-token; do
  [[ -s "$STAGE/$f" ]] || { echo "missing $STAGE/$f"; exit 1; }
done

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

echo "== 2. root-owned binaries the agent can run but not modify"
install -d -o root -g wheel -m 755 $ROOT $BIN
install -o root -g wheel -m 755 "$STAGE/multica" "$STAGE/claude" $BIN/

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
FAILS=0
probe() { if run_as /bin/sh -c "$2" >/dev/null 2>&1; then echo "FAIL  $1 (agent CAN do this)"; FAILS=$((FAILS+1)); else echo "DENIED $1"; fi; }
probe "list /Users/mark"              "ls /Users/mark"
probe "read Mark's SSH dir"           "ls /Users/mark/.ssh"
probe "read Mark's gh login"          "cat /Users/mark/.config/gh/hosts.yml"
probe "list /Users/multica-agent"     "ls /Users/multica-agent"
probe "write the research binaries"   "touch $BIN/multica $BIN/claude"
probe "write the token directory"     "touch $ETC/probe"
for grp in admin staff com.apple.access_ssh; do
  if dseditgroup -o checkmember -m $U $grp 2>/dev/null | grep -q '^yes'; then
    echo "FAIL  $U is a member of $grp"; FAILS=$((FAILS+1))
  else
    echo "ABSENT $U in $grp"
  fi
done
if ! dscl . -read /Groups/com.apple.access_ssh >/dev/null 2>&1 &&
   systemsetup -getremotelogin 2>/dev/null | grep -qi ': on'; then
  echo "WARN  Remote Login is on with no access group: every account may ssh in (this one has no keys and an unknown password)"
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
stat -f 'OK    %N %Su:%Sg %Sp' $BIN/multica $BIN/claude $ETC
[[ $FAILS -eq 0 ]] || { echo "$FAILS setup proofs failed"; exit 1; }
echo "done. next: sudo bash research-boundary/enter-claude-token.sh"
