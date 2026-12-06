#!/bin/bash
# Static and offline checks for the research boundary files. No root, no
# machine state changes: syntax checks, a sandbox-exec run of the rendered
# profile on harmless commands as the current user, rule-shape checks, token
# hygiene greps, placeholder checks, and the start step's limits reader and
# in-force writer exercised against temporary fixtures.
#
#   bash deploy/grandin/research-boundary/selftest.sh
set -uo pipefail

HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
GRANDIN=$(dirname -- "$HERE")
PY=/usr/bin/python3
FAILS=0
ok() { printf 'PASS %s\n' "$1"; }
bad() { printf 'FAIL %s\n' "$1"; FAILS=$((FAILS + 1)); }
expect() { local name=$1; shift; if "$@" >/dev/null 2>&1; then ok "$name"; else bad "$name"; fi; }
expect_not() { local name=$1; shift; if "$@" >/dev/null 2>&1; then bad "$name"; else ok "$name"; fi; }

WORK=$(mktemp -d "${TMPDIR:-/tmp}/research-selftest.XXXXXX")
WORK=$(cd "$WORK" && pwd -P)
trap 'rm -rf "$WORK"' EXIT

SCRIPTS=(
  "$HERE/install.sh" "$HERE/rollback.sh" "$HERE/proof-test.sh"
  "$HERE/start-research-daemon.sh" "$HERE/enter-claude-token.sh" "$HERE/selftest.sh"
  "$GRANDIN/setup-research-account.sh"
)
PROFILE_SRC=$HERE/multica-research.sb
ANCHOR_SRC=$HERE/pf.anchor
PLIST_SRC=$HERE/com.markhomer.multica-research-daemon.plist
START_SRC=$HERE/start-research-daemon.sh
PORT=18999
# Every script except this one (its own greps name the patterns they look for).
CHECKED=()
for s in "${SCRIPTS[@]}"; do [[ $s == "$HERE/selftest.sh" ]] || CHECKED+=("$s"); done

echo "== syntax"
for s in "${SCRIPTS[@]}"; do expect "bash -n ${s#"$GRANDIN"/}" bash -n "$s"; done
expect 'plutil -lint plist' plutil -lint "$PLIST_SRC"
plist_get() { /usr/libexec/PlistBuddy -c "Print :$1" "$PLIST_SRC" 2>/dev/null; }
expect 'plist label' test "$(plist_get Label)" = com.markhomer.multica-research-daemon
expect 'plist runs the start step' test "$(plist_get ProgramArguments:1)" = /usr/local/multica-research/bin/start-research-daemon.sh
expect 'plist KeepAlive false' test "$(plist_get KeepAlive)" = false
expect_not 'plist has no UserName (root start step drops privileges itself)' plist_get UserName
expect_not 'plist carries no environment (single source: the start step)' plist_get EnvironmentVariables
if command -v shellcheck >/dev/null 2>&1; then
  expect 'shellcheck -S error' shellcheck -S error "${SCRIPTS[@]}"
else
  echo 'SKIP shellcheck (not installed)'
fi

echo "== placeholders and rendering"
expect 'start step has the proxy port placeholder' grep -Fxq 'PROXY_PORT=__RESEARCH_PROXY_PORT__' "$START_SRC"
expect 'start step has the temp dir placeholder' grep -Fxq 'RESEARCH_TMP=__RESEARCH_TMP__' "$START_SRC"
expect 'profile has the proxy port placeholder' grep -Fq 'localhost:__RESEARCH_PROXY_PORT__' "$PROFILE_SRC"
expect 'pf.anchor has the proxy port placeholder' grep -Fq '__RESEARCH_PROXY_PORT__' "$ANCHOR_SRC"
for f in pf.anchor multica-research.sb start-research-daemon.sh; do
  expect "install.sh renders $f" grep -Fq "render \"\$HERE/$f\"" "$HERE/install.sh"
done
expect 'install.sh substitutes the port' grep -Fq 's|__RESEARCH_PROXY_PORT__|$PROXY_PORT|g' "$HERE/install.sh"
expect 'install.sh substitutes the temp dir' grep -Fq 's|__RESEARCH_TMP__|${tmpdir:-__RESEARCH_TMP__}|g' "$HERE/install.sh"
for f in pf.anchor multica-research.sb start-research-daemon.sh; do
  sed -e "s|__RESEARCH_PROXY_PORT__|$PORT|g" -e "s|__RESEARCH_TMP__|/private/var/folders/xx/yy/T|g" "$HERE/$f" > "$WORK/$f"
  expect_not "rendered $f has no placeholder left" grep -q '__RESEARCH_' "$WORK/$f"
done
expect 'rendered start step parses' bash -n "$WORK/start-research-daemon.sh"

echo "== pf.anchor"
RULES=()
while IFS= read -r line; do RULES+=("$line"); done < <(grep -Ev '^[[:space:]]*(#|$)' "$ANCHOR_SRC")
EXPECTED=(
  'pass out quick proto tcp from any to 127.0.0.1 port { 8080, __RESEARCH_PROXY_PORT__ } user multica-research'
  'block return out quick proto { tcp, udp } user multica-research'
)
expect 'pf.anchor has exactly two rules' test "${#RULES[@]}" -eq 2
expect 'pf.anchor rule 1 is the 8080 + proxy pass' test "${RULES[0]:-}" = "${EXPECTED[0]}"
expect 'pf.anchor rule 2 blocks tcp and udp' test "${RULES[1]:-}" = "${EXPECTED[1]}"
expect_not 'pf.anchor names no other user' /bin/sh -c "grep user '$ANCHOR_SRC' | grep -vq 'user multica-research\$'"
expect_not 'pf.anchor never mentions the multica-agent or Hazmat anchors' grep -Eq 'multica-agent|anchor' "$ANCHOR_SRC"

echo "== profile shape"
expect 'profile is default deny' grep -Fxq '(deny default)' "$PROFILE_SRC"
expect_not 'profile has no allow default' grep -Fq '(allow default' "$PROFILE_SRC"
expect 'profile denies /Users/mark' grep -Fxq '(deny file-read* file-write* (subpath "/Users/mark"))' "$PROFILE_SRC"
expect 'profile denies /Library/Keychains' grep -Fxq '(deny file-read* file-write* (subpath "/Library/Keychains"))' "$PROFILE_SRC"
expect 'profile denies its own Keychains' grep -Fxq '(deny file-read* file-write* (subpath (string-append (param "HOME") "/Library/Keychains")))' "$PROFILE_SRC"
expect 'profile denies other users homes' grep -Fxq '(deny file-read* file-write* (require-all (regex #"^/Users/[^/]+") (require-not (subpath (param "HOME")))))' "$PROFILE_SRC"
expect 'profile denies the token dir' grep -Fxq '(deny file-read* file-write* (subpath "/usr/local/multica-research/etc"))' "$PROFILE_SRC"
OUTBOUND=$(grep -E '^\(allow network-outbound' "$PROFILE_SRC" | sort | tr '\n' '|')
expect 'profile allows outbound only to 8080 and the proxy port' test "$OUTBOUND" = \
  '(allow network-outbound (remote ip "localhost:8080"))|(allow network-outbound (remote ip "localhost:__RESEARCH_PROXY_PORT__"))|'
expect_not 'profile allow rules never mention another port' /bin/sh -c \
  "grep -E '^\\(allow network' '$PROFILE_SRC' | grep -Ev 'localhost:(8080|__RESEARCH_PROXY_PORT__|\\*)\"\\)\\)\$' | grep -q ."
expect_not 'profile never allows Ollama 11434' /bin/sh -c "grep -E '^\\(allow' '$PROFILE_SRC' | grep -q 11434"
expect_not 'profile allows no Keychain or securityd service' /bin/sh -c "grep -E '^\\(allow' '$PROFILE_SRC' | grep -Eiq 'keychain|securityd|SecurityServer'"
LAST_ALLOW=$(grep -n '^(allow' "$PROFILE_SRC" | tail -n 1 | cut -d: -f1)
FIRST_HOME_DENY=$(grep -n '^(deny file-read\* file-write\* (require-all' "$PROFILE_SRC" | head -n 1 | cut -d: -f1)
expect 'credential and home denies come after every allow (last match wins)' test "${FIRST_HOME_DENY:-0}" -gt "${LAST_ALLOW:-0}"

echo "== profile under sandbox-exec (current user, harmless commands)"
RENDERED=$WORK/multica-research.sb
mkdir -p "$WORK/home/multica_workspaces" "$WORK/tmp"
SBX=(/usr/bin/sandbox-exec -f "$RENDERED" -D HOME="$WORK/home" -D WORKROOT="$WORK/home/multica_workspaces" -D TMP="$WORK/tmp")
rc=0; "${SBX[@]}" /usr/bin/true 2> "$WORK/sbx.err" || rc=$?
if [[ $rc -eq 0 ]]; then
  ok 'profile compiles and runs /usr/bin/true'
  expect_not 'profile denies listing /Users/mark' "${SBX[@]}" /bin/ls /Users/mark
  expect_not 'profile denies reading /Library/Keychains' "${SBX[@]}" /bin/ls /Library/Keychains
  expect_not 'profile denies listing /Users' "${SBX[@]}" /bin/ls /Users
  expect_not 'profile denies writing the home root' "${SBX[@]}" /usr/bin/touch "$WORK/home/x"
  expect 'profile permits writing the workroot' "${SBX[@]}" /usr/bin/touch "$WORK/home/multica_workspaces/x"
  expect 'profile permits writing TMP' "${SBX[@]}" /usr/bin/touch "$WORK/tmp/x"
elif grep -q 'sandbox_apply.*Operation not permitted' "$WORK/sbx.err"; then
  ok 'profile compiles (sandbox_apply refused by an enclosing sandbox; runtime probes are proof-test.sh)'
else
  bad "profile does not compile: $(head -c 300 "$WORK/sbx.err")"
fi

echo "== token hygiene"
expect_not 'no script turns on xtrace' grep -nE '^[[:space:]]*set[[:space:]]+-[a-zA-Z]*x' "${SCRIPTS[@]}"
expect 'enter-claude-token reads with a hidden prompt' grep -Fq "IFS= read -s -r -p 'Claude token (hidden): ' TOKEN" "$HERE/enter-claude-token.sh"
TOKEN_PRINTS=$(grep -nE '(echo|printf|logger|log|say|die|run)[[:space:]].*(\$TOKEN\b|\$\{TOKEN|CLAUDE_CODE_OAUTH_TOKEN)' "${CHECKED[@]}" \
  | grep -Fv "printf '%s\\n' \"\$TOKEN\" > \"\$TMP\"" || true)
if [[ -z $TOKEN_PRINTS ]]; then ok 'no script prints or logs the token'; else bad "token may be printed: $TOKEN_PRINTS"; fi
expect_not 'no token on an env/exec/sudo command line' grep -nE '(env|exec|sudo)[[:space:]].*(TOKEN|CLAUDE_CODE_OAUTH_TOKEN)=' "${CHECKED[@]}"
expect_not 'no --token=VALUE or --token "$..." on argv' grep -nE -- '--token[= ]+["$]' "${CHECKED[@]}"
expect 'setup logs in with the board token on stdin' grep -Fq 'multica login --token < "$TOKEN_TMP"' "$GRANDIN/setup-research-account.sh"
OAUTH_LINES=$(grep -n 'CLAUDE_CODE_OAUTH_TOKEN' "$START_SRC" | grep -Ev "CLAUDE_CODE_OAUTH_TOKEN=''|IFS= read -r CLAUDE_CODE_OAUTH_TOKEN < \"\\\$TOKEN_FILE\"|export CLAUDE_CODE_OAUTH_TOKEN\$|\\[\\[ -z \\\$CLAUDE_CODE_OAUTH_TOKEN|^[0-9]+:#" || true)
if [[ -z $OAUTH_LINES ]]; then ok 'start step only reads, validates and exports the token'; else bad "unexpected token use in start step: $OAUTH_LINES"; fi
EXEC_BLOCK=$(sed -n '/^exec "\$PY" -I -c "\$DROP_PY"/,$p' "$START_SRC")
expect 'start step has the exec line' test -n "$EXEC_BLOCK"
expect_not 'exec argv of the daemon never contains the token' grep -q TOKEN <<< "$EXEC_BLOCK"

echo "== start step: limits reader (interface 6 / 6a)"
extract() { sed -n "/^read -r -d '' $1 <<'$1'/,/^$1\$/p" "$START_SRC" | sed '1d;$d'; }
MINUTES_PY=$(extract MINUTES_PY)
IN_FORCE_PY=$(extract IN_FORCE_PY)
DROP_PY=$(extract DROP_PY)
expect 'limits reader extracted' test -n "$MINUTES_PY"
expect 'in-force writer extracted' test -n "$IN_FORCE_PY"
expect 'privilege-drop helper extracted' test -n "$DROP_PY"
expect 'privilege-drop helper compiles' "$PY" -I -c 'import sys; compile(sys.argv[1], "drop", "exec")' "$DROP_PY"
expect 'privilege-drop helper verifies setuid(0) fails' grep -Fq 'os.setuid(0)' <<< "$DROP_PY"
expect 'privilege-drop helper clears supplementary groups' grep -Fq 'os.setgroups([gr.gr_gid])' <<< "$DROP_PY"
minutes_for() { "$PY" -I -c "$MINUTES_PY" "$1" 2>/dev/null; }
L=$WORK/limits
mkdir -p "$L"
fixture() { printf '%s' "$2" > "$L/$1.json"; }
fixture valid25 '{"version": 1, "research_jobs_per_day": 20, "minutes_per_job": 25, "updated_at": "2026-12-06T00:00:00Z", "updated_by": "mark"}'
fixture min5 '{"version": 1, "minutes_per_job": 5}'
fixture max120 '{"version": 1, "minutes_per_job": 120}'
fixture low4 '{"version": 1, "minutes_per_job": 4}'
fixture high121 '{"version": 1, "minutes_per_job": 121}'
fixture float '{"version": 1, "minutes_per_job": 30.0}'
fixture bool '{"version": 1, "minutes_per_job": true}'
fixture string '{"version": 1, "minutes_per_job": "30"}'
fixture v2 '{"version": 2, "minutes_per_job": 30}'
fixture vbool '{"version": true, "minutes_per_job": 30}'
fixture nominutes '{"version": 1}'
fixture array '[1, 2]'
fixture broken '{"version": 1, "minutes_per_job": '
ln -s "$L/valid25.json" "$L/link.json"
mkdir "$L/dir.json"
mkfifo "$L/fifo.json"
while read -r name want; do
  expect "limits $name -> $want" test "$(minutes_for "$L/$name.json")" = "$want"
done <<'CASES'
valid25 25
min5 5
max120 120
low4 40
high121 40
float 40
bool 40
string 40
v2 40
vbool 40
nominutes 40
array 40
broken 40
missing 40
link 40
dir 40
fifo 40
CASES

echo "== start step: minutes-in-force writer"
ME=$(id -un)
B=$WORK/owner-home
mkdir -p "$B"
REL=.local/state/multica-ops/research-minutes-in-force.json
expect 'writer creates the file and missing dirs' "$PY" -I -c "$IN_FORCE_PY" "$B" "$REL" "$ME" 33
expect 'in-force file mode 0644' test "$(stat -f '%Lp' "$B/$REL")" = 644
expect 'in-force file owned by the named owner' test "$(stat -f '%Su' "$B/$REL")" = "$ME"
expect 'created dirs are 0700' test "$(stat -f '%Lp' "$B/.local/state/multica-ops")" = 700
expect 'in-force JSON is exactly {minutes, read_at}' "$PY" -I -c '
import json, re, sys
d = json.load(open(sys.argv[1]))
assert set(d) == {"minutes", "read_at"} and d["minutes"] == 33 and type(d["minutes"]) is int
assert re.fullmatch(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ", d["read_at"])' "$B/$REL"
expect 'writer replaces atomically on re-run' "$PY" -I -c "$IN_FORCE_PY" "$B" "$REL" "$ME" 41
expect 're-run value visible' grep -q '"minutes": 41' "$B/$REL"
expect_not 'writer leaves no temp file' /bin/sh -c "ls -A '$B/.local/state/multica-ops' | grep -q '\\.tmp\$'"
B2=$WORK/owner-home-link
mkdir -p "$B2/.local/state" "$WORK/elsewhere"
ln -s "$WORK/elsewhere" "$B2/.local/state/multica-ops"
expect_not 'writer refuses a symlinked directory' "$PY" -I -c "$IN_FORCE_PY" "$B2" "$REL" "$ME" 33
expect_not 'nothing written through the symlink' test -e "$WORK/elsewhere/research-minutes-in-force.json"

echo
if [[ $FAILS -ne 0 ]]; then echo "$FAILS selftest checks failed"; exit 1; fi
echo 'selftest: all checks passed'
