#!/bin/bash
# Store the research agent's long-lived Claude token (made by Mark with
# `claude setup-token` in his own account) in the root-owned file the
# research daemon's start step reads. Run as an administrator:
#
#   sudo bash enter-claude-token.sh
#
# The token is read with a hidden prompt: never echoed, never on argv, never
# logged. Only "stored" and the file's mode and owner are printed.
# The research daemon reads the token only at start: restart it afterwards
# (README "Token revocation playbook").
set -euo pipefail
set +x

[[ $EUID -eq 0 ]] || { echo 'run with sudo' >&2; exit 1; }
[[ -t 0 ]] || { echo 'run from a terminal: the token is read by hidden prompt' >&2; exit 1; }

G=multica-research
ETC=/usr/local/multica-research/etc
TOKEN_FILE=$ETC/claude-token
dscl . -read /Groups/$G >/dev/null 2>&1 || { echo "group $G missing; run setup-research-account.sh first" >&2; exit 1; }

umask 077
install -d -o root -g wheel -m 0755 /usr/local/multica-research
install -d -o root -g $G -m 0750 "$ETC"
chown root:$G "$ETC"; chmod 0750 "$ETC"

TOKEN=''
IFS= read -s -r -p 'Claude token (hidden): ' TOKEN || true
printf '\n'
# Loose shape check: one non-empty line with no whitespace.
if [[ -z $TOKEN || $TOKEN =~ [[:space:]] ]]; then
  TOKEN=''
  echo 'not stored: empty, or contains spaces' >&2
  exit 1
fi

TMP=$(mktemp "$ETC/.claude-token.XXXXXX")
trap 'rm -f "$TMP"' EXIT
# printf is a bash builtin: the token is never an argument of a new process.
printf '%s\n' "$TOKEN" > "$TMP"
TOKEN=''
chown root:$G "$TMP"
chmod 0440 "$TMP"
mv -f "$TMP" "$TOKEN_FILE"
trap - EXIT

echo stored
stat -f '%N %Sp %Su:%Sg' "$TOKEN_FILE"
