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
  "$HERE/install.sh" "$HERE/rollback.sh" "$HERE/proof-test.sh" "$HERE/pf-guard.sh"
  "$HERE/start-research-daemon.sh" "$HERE/enter-claude-token.sh" "$HERE/selftest.sh"
  "$GRANDIN/setup-research-account.sh"
)
PROFILE_SRC=$HERE/multica-research.sb
ANCHOR_SRC=$HERE/pf.anchor
PLIST_SRC=$HERE/com.markhomer.multica-research-daemon.plist
BOOT_PLIST_SRC=$HERE/com.markhomer.pf-multica-research.plist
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
expect 'plutil -lint pf boot plist' plutil -lint "$BOOT_PLIST_SRC"
boot_get() { /usr/libexec/PlistBuddy -c "Print :$1" "$BOOT_PLIST_SRC" 2>/dev/null; }
expect 'pf boot plist label' test "$(boot_get Label)" = com.markhomer.pf-multica-research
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
expect 'profile denies /System/Library/Keychains' grep -Fxq '(deny file-read* file-write* (subpath "/System/Library/Keychains"))' "$PROFILE_SRC"
expect 'the /System/Library/Keychains deny is the final rule' test "$(grep -E '^\(' "$PROFILE_SRC" | tail -n 1)" = '(deny file-read* file-write* (subpath "/System/Library/Keychains"))'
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
  if /bin/ls /System/Library/Keychains >/dev/null 2>&1; then
    expect_not 'profile denies listing /System/Library/Keychains (readable outside)' "${SBX[@]}" /bin/ls /System/Library/Keychains
    expect 'profile still reads the rest of /System/Library' "${SBX[@]}" /bin/ls /System/Library/Frameworks
  else
    echo 'SKIP /System/Library/Keychains probe (not readable outside the sandbox here)'
  fi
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

line_of() { grep -nF -- "$1" "$2" | head -n 1 | cut -d: -f1; }
last_line_of() { grep -nF -- "$1" "$2" | tail -n 1 | cut -d: -f1; }
before() { local a b; a=$(line_of "$1" "$3"); b=$(line_of "$2" "$3"); [[ -n $a && -n $b && $a -lt $b ]]; }

echo "== fix 1: no leftover or second daemon survives a restart"
expect 'start step SIGKILLs every account process (effective uid)' grep -Fq '/usr/bin/pkill -KILL -u "$U"' "$START_SRC"
expect 'start step SIGKILLs every account process (real uid)' grep -Fq '/usr/bin/pkill -KILL -U "$U"' "$START_SRC"
expect 'kill runs before the token is read' before '/usr/bin/pkill -KILL -u "$U"' 'IFS= read -r CLAUDE_CODE_OAUTH_TOKEN' "$START_SRC"
expect 'kill runs before the daemon exec' before '/usr/bin/pkill -KILL -u "$U"' 'exec "$PY" -I -c "$DROP_PY"' "$START_SRC"
expect 'kill wait is bounded' grep -Fq 'for ((i = 0; i < 20; i++)); do' "$START_SRC"
expect 'start step refuses to start if any account process survives' grep -Fq '[[ $LEFT -eq 0 ]] || die' "$START_SRC"
KILL_LOG=$(grep -n 'log "leftover' "$START_SRC" || true)
expect 'kill logs counts only' test "$(sed -E 's/\$(FOUND|LEFT|U)//g' <<< "$KILL_LOG" | grep -c '\$')" -eq 0
expect 'pgrep and pkill are in the root-only check' grep -Fq '/usr/bin/sandbox-exec /usr/bin/pgrep /usr/bin/pkill ' "$START_SRC"
PROOF=$HERE/proof-test.sh
expect 'proof reads the launchd job pid' grep -Fq 'launchctl print "system/$LABEL"' "$PROOF"
expect 'proof requires exactly one multica daemon process' grep -Fq 'if [[ $D_COUNT == 1 ]]; then' "$PROOF"
expect 'proof requires the daemon to descend from the launchd job' grep -Fq 'if [[ $D_COUNT == 1 && $D_INSIDE == 1 ]]; then' "$PROOF"
expect 'proof requires every account process under the launchd job' grep -Fq 'if [[ $OUTSIDE_N == 0 ]]; then' "$PROOF"
expect 'proof requires exactly one research-room runtime from this daemon' grep -Fq '$RT_N == 1 && $RT_ONLINE == 1 && -n $LOCAL_DAEMON_ID && $RT_DAEMONS == "$LOCAL_DAEMON_ID"' "$PROOF"
expect 'proof no longer accepts one-or-more runtimes' test "$(grep -c 'RT_ONLINE -ge 1' "$PROOF")" -eq 0
extract_sq() { awk -v n="$1" 'index($0, n "=\x27") == 1 { on = 1; sub("^" n "=\x27", "") } on { if ($0 ~ /\x27$/) { sub(/\x27$/, ""); print; exit } print }' "$2"; }
PROC_TREE=$(extract_sq PROC_TREE "$PROOF")
expect 'proof process-tree helper extracted and compiles' "$PY" -I -c 'import sys; assert sys.argv[1]; compile(sys.argv[1], "tree", "exec")' "$PROC_TREE"
RUNTIME_SUMMARY=$(extract_sq RUNTIME_SUMMARY "$PROOF")
printf '%s' '{"runtimes": [{"provider": "claude", "status": "online", "daemon_id": "d-1"}]}' > "$WORK/rt1.json"
printf '%s' '[{"provider": "claude", "status": "online", "daemon_id": "d-1"}, {"provider": "claude", "status": "offline", "daemon_id": "d-2"}]' > "$WORK/rt2.json"
expect 'runtime summary: one runtime' test "$("$PY" -I -c "$RUNTIME_SUMMARY" "$WORK/rt1.json")" = '1 1 claude d-1'
expect 'runtime summary: a second daemon id shows' test "$("$PY" -I -c "$RUNTIME_SUMMARY" "$WORK/rt2.json")" = '2 1 claude d-1,d-2'
README=$HERE/README.md
expect 'README has a Known residual risk section' grep -Fxq '## Known residual risk' "$README"
RESIDUAL=$(sed -n '/^## Known residual risk$/,/^## /p' "$README")
for want in 'second daemon' 'another profile' 'proof-test.sh' 'every 5 minutes' 'restart' 'future work'; do
  expect "residual risk names: $want" grep -Fqi -- "$want" <<< "$RESIDUAL"
done

echo "== fix 2: guarded pf reloads"
# (say lines only print the plan; they run nothing)
expect_not 'install.sh and rollback.sh never reload pf.conf directly' /bin/sh -c \
  "grep -nE 'pfctl[[:space:]]+(-E[[:space:]]+)?-f[[:space:]]' '$HERE/install.sh' '$HERE/rollback.sh' | grep -Ev '^[^:]+:[0-9]+:[[:space:]]*say \"' | grep -q ."
expect 'install.sh reloads through pf_guarded_reload' grep -Fq 'pf_guarded_reload "$RECEIPT" install_pf_restore' "$HERE/install.sh"
expect 'rollback.sh reloads through pf_guarded_reload' grep -Fq 'pf_guarded_reload "$RB" rollback_pf_restore' "$HERE/rollback.sh"
expect 'install restores the saved pre-change pf.conf on drift' grep -Fq 'pf_reload_saved "$RECEIPT/pf.conf.before"' "$HERE/install.sh"
expect 'rollback restores its saved pre-change pf.conf on drift' grep -Fq 'pf_reload_saved "$RB/pf.conf.before"' "$HERE/rollback.sh"
expect 'rollback removes the anchor file only after the guarded reload' before '  guarded_reload' '  run rm -f "$ANCHOR_FILE"' "$HERE/rollback.sh"
expect 'snapshot lists top-level anchors with pfctl -sA' grep -Fq -- '"$PF_GUARD_PFCTL" -sA' "$HERE/pf-guard.sh"
expect 'snapshot recurses into each anchor with pfctl -a <anchor> -sA' grep -Fq -- '"$PF_GUARD_PFCTL" -a "$parent" -sA' "$HERE/pf-guard.sh"
expect 'snapshot reads every anchor own rules' grep -Fq -- '"$PF_GUARD_PFCTL" -a "$anchor" -sr' "$HERE/pf-guard.sh"
expect 'install.sh snapshots every ruleset and anchor to the receipt' grep -Fq 'pf_snapshot "$RECEIPT/pf-snapshot-pre-change.txt"' "$HERE/install.sh"
expect 'install.sh snapshot comes before any pf change' before 'pf_snapshot "$RECEIPT/pf-snapshot-pre-change.txt"' 'run cp /etc/pf.conf "$PF_BACKUP"' "$HERE/install.sh"
expect 'install.sh snapshot comes before install-started' before 'pf_snapshot "$RECEIPT/pf-snapshot-pre-change.txt"' 'mark install-started' "$HERE/install.sh"
expect 'install.sh compares the reload against its pre-change snapshot' grep -Fq 'pf_compare "$RECEIPT/pf-snapshot-pre-change.txt" "$RECEIPT/pf-after.txt"' "$HERE/install.sh"
expect 'rollback.sh snapshots every ruleset and anchor before changing pf.conf' grep -Fq 'pf_snapshot "$RB/pf-snapshot-pre-change.txt"' "$HERE/rollback.sh"
expect 'rollback.sh snapshot comes before stanza removal' before '  save_pf_state' '  remove_stanza' "$HERE/rollback.sh"
expect 'rollback.sh compares the reload against its pre-change snapshot' grep -Fq 'pf_compare "$RB/pf-snapshot-pre-change.txt" "$RB/pf-after.txt"' "$HERE/rollback.sh"
expect 'snapshot is taken before the reload' before 'pf_snapshot "$dir/pf-before.txt"' '"$PF_GUARD_PFCTL" -f /etc/pf.conf; then' "$HERE/pf-guard.sh"
BOOT_ARGS=$(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments' "$BOOT_PLIST_SRC" 2>/dev/null)
expect_not 'pf boot job never reloads /etc/pf.conf' grep -Fq '/etc/pf.conf' <<< "$BOOT_ARGS"
expect 'pf boot job enables pf, then (only if that worked) loads only the research anchor' grep -Fq '/sbin/pfctl -E && /sbin/pfctl -a multica-research -f /etc/pf.anchors/multica-research' <<< "$BOOT_ARGS"
expect_not 'pf boot job never ignores a failed step (no ;)' grep -Fq ';' <<< "$BOOT_ARGS"
expect 'install.sh installs the shipped boot plist' grep -Fq 'install_file "$HERE/$BOOT_LABEL.plist" "$BOOT_PLIST" 0644' "$HERE/install.sh"
expect 'README explains pf at boot' grep -Fxq '## pf at boot' "$README"
# pf_compare and pf_guarded_reload against fixtures and a fake pfctl.
G=$WORK/pfg
mkdir -p "$G"
(
  # shellcheck source=pf-guard.sh
  source "$HERE/pf-guard.sh"
  snap() { printf '%s\n' "$@" > "$G/$1.snap"; }
  base=('### main rules' 'block return in quick proto tcp from any to any port 22' 'pass in quick proto tcp from 10.0.0.0/8 to any port 22'
        'anchor "com.apple/*" all' 'anchor "agent" all' 'anchor "multica-research" all' '### main nat'
        '### anchor agent rules' 'block drop out quick proto tcp user 501' '### anchor agent nat'
        '### anchor multica-research rules' 'block return out quick proto tcp user 499' '### anchor multica-research nat')
  printf '%s\n' "${base[@]}" > "$G/before"
  cp "$G/before" "$G/same"
  printf '%s\n' "${base[@]}" 'pass out quick all' > "$G/added"
  # The pass/block pair for port 22 swapped: same rules, pass now first.
  /usr/bin/awk 'NR == 2 { held = $0; next } NR == 3 { print; print held; next } { print }' "$G/before" > "$G/main-swapped"
  # Intended install change: before has no research reference or anchor.
  grep -vF 'anchor "multica-research" all' "$G/before" | /usr/bin/sed '/^### anchor multica-research rules$/,$d' > "$G/pre-install"
  # A main rule repeated (same set, different count).
  /usr/bin/awk '{ print } NR == 2 { print }' "$G/before" > "$G/main-dup"
  # A new rule in another owner's anchor.
  /usr/bin/awk '{ print } $0 == "### anchor agent rules" { print "pass out quick all" }' "$G/before" > "$G/agent-added"
  grep -v 'user 501' "$G/before" > "$G/agent-lost"
  grep -v 'user 499' "$G/before" > "$G/research-lost"
  grep -vF 'anchor "multica-research" all' "$G/before" > "$G/research-ref-lost"
  grep -vF 'anchor "agent" all' "$G/before" > "$G/agent-ref-lost"
  ok_or_bad() { if "$@" >/dev/null 2>&1; then echo PASS; else echo FAIL; fi; }
  echo "compare-same $(ok_or_bad pf_compare "$G/before" "$G/same")"
  echo "compare-added $(ok_or_bad pf_compare "$G/before" "$G/added")"
  echo "compare-agent-lost $(ok_or_bad pf_compare "$G/before" "$G/agent-lost")"
  echo "compare-research-lost $(ok_or_bad pf_compare "$G/before" "$G/research-lost")"
  echo "compare-research-ref-lost $(ok_or_bad pf_compare "$G/before" "$G/research-ref-lost")"
  echo "compare-agent-ref-lost $(ok_or_bad pf_compare "$G/before" "$G/agent-ref-lost")"
  echo "compare-main-swapped $(ok_or_bad pf_compare "$G/before" "$G/main-swapped")"
  echo "compare-install-addition $(ok_or_bad pf_compare "$G/pre-install" "$G/before")"
  echo "compare-rollback-removal $(ok_or_bad pf_compare "$G/before" "$G/pre-install")"
  echo "compare-main-dup $(ok_or_bad pf_compare "$G/before" "$G/main-dup")"
  echo "compare-agent-added $(ok_or_bad pf_compare "$G/before" "$G/agent-added")"
  pf_compare "$G/before" "$G/agent-lost" > "$G/agent-lost.report" 2>&1 || true
  pf_compare "$G/before" "$G/main-swapped" > "$G/main-swapped.report" 2>&1 || true
  # Fake pfctl: "-f" flips a state file; with DRIFT=1 the reload drops the agent anchor's rule.
  cat > "$G/fakepfctl" <<'FAKE'
#!/bin/bash
S=$PFG_STATE
[[ -n ${FAIL_ON:-} && ${FAIL_ON} == "$*" ]] && exit 1
case "$*" in
  "-sr") echo 'anchor "agent" all' ;;
  "-sn") : ;;
  "-sA") printf '  agent\n  com.apple\n' ;;
  "-a agent -sA") printf '  agent/sub\n' ;;
  "-a com.apple -sA") printf '  250.ApplicationFirewall\n' ;;
  "-a agent/sub -sA"|"-a com.apple/250.ApplicationFirewall -sA") : ;;
  "-a agent -sr") if [[ -f $S/reloaded && ${DRIFT:-0} == 1 ]]; then :; else echo 'block drop out quick user 501'; fi ;;
  "-a agent/sub -sr") echo 'pass out quick user 501' ;;
  "-a agent -sn"|"-a agent/sub -sn") : ;;
  "-f /etc/pf.conf") : > "$S/reloaded" ;;
  *) exit 0 ;;
esac
FAKE
  chmod +x "$G/fakepfctl"
  PF_GUARD_PFCTL=$G/fakepfctl
  export PFG_STATE=$G/state; mkdir -p "$PFG_STATE"
  restored() { : > "$G/restored"; }
  rm -f "$PFG_STATE/reloaded" "$G/restored"; mkdir -p "$G/r1"
  DRIFT=0 pf_guarded_reload "$G/r1" restored "$G/r1/marker" >/dev/null 2>&1 && r=PASS || r=FAIL
  echo "guard-clean $r $([[ -f $G/restored ]] && echo restored || echo kept) $([[ -f $G/r1/marker ]] && echo marked || echo unmarked)"
  grep -q '^### anchor agent/sub rules$' "$G/r1/pf-before.txt" && echo 'snapshot-nested PASS' || echo 'snapshot-nested FAIL'
  grep -q '^### anchor com.apple/250.ApplicationFirewall rules$' "$G/r1/pf-before.txt" && echo 'snapshot-bare-child PASS' || echo 'snapshot-bare-child FAIL'
  FAIL_ON='-a agent -sA' pf_snapshot "$G/r1/failing.txt" >/dev/null 2>&1 && echo 'snapshot-listing-failure PASS' || echo 'snapshot-listing-failure FAIL'
  rm -f "$PFG_STATE/reloaded" "$G/restored"; mkdir -p "$G/r2"
  export DRIFT=1
  pf_guarded_reload "$G/r2" restored >/dev/null 2>&1 && r=PASS || r=FAIL
  echo "guard-drift $r $([[ -f $G/restored ]] && echo restored || echo kept)"
  grep -q '^pf drift: the anchor agent rules section changed' "$G/r2/pf-drift.txt" && echo 'drift-named PASS' || echo 'drift-named FAIL'
) > "$G/results" 2>&1
want_result() { expect "$1" grep -Fxq "$2" "$G/results"; }
want_result 'pf_compare: identical rulesets pass' 'compare-same PASS'
want_result 'pf_compare: rules added inside multica-research pass' 'compare-added PASS'
want_result 'pf_compare: a rule lost in another anchor fails' 'compare-agent-lost FAIL'
want_result 'pf_compare: changes inside multica-research are ignored' 'compare-research-lost PASS'
want_result 'pf_compare: losing only the multica-research reference is ignored' 'compare-research-ref-lost PASS'
want_result 'pf_compare: losing another anchor reference fails' 'compare-agent-ref-lost FAIL'
expect 'pf_compare names the drifting anchor and rule' grep -Fq 'missing: block drop out quick proto tcp user 501' "$G/agent-lost.report"
want_result 'pf_compare: a swapped pair of main rules is drift' 'compare-main-swapped FAIL'
want_result 'pf_compare: the intended install addition (reference + research anchor) is not drift' 'compare-install-addition PASS'
want_result 'pf_compare: the intended rollback removal is not drift' 'compare-rollback-removal PASS'
want_result 'pf_compare: a repeated main rule is drift (duplicates counted)' 'compare-main-dup FAIL'
want_result 'pf_compare: a rule added in another anchor is drift' 'compare-agent-added FAIL'
expect 'pf_compare names the changed section in plain words' grep -Fxq 'pf drift: the main rules section changed (4 rules before, 4 after)' "$G/main-swapped.report"
expect 'pf_compare says the order changed' grep -Fq 'same rules, different order' "$G/main-swapped.report"
want_result 'guarded reload without drift succeeds, no restore, marker written' 'guard-clean PASS kept marked'
want_result 'snapshot covers nested anchors' 'snapshot-nested PASS'
want_result 'snapshot prefixes a bare child anchor name with its parent' 'snapshot-bare-child PASS'
want_result 'snapshot fails when an anchor listing fails' 'snapshot-listing-failure FAIL'
want_result 'guarded reload with drift fails and restores' 'guard-drift FAIL restored'
want_result 'drift report names the anchor' 'drift-named PASS'

echo "== fix 3: preflight, error trap, incomplete-receipt rollback"
INSTALL=$HERE/install.sh
expect 'install calls preflight before any change' test "$(grep -n '^preflight$' "$INSTALL" | cut -d: -f1)" -lt "$(line_of 'mark install-started' "$INSTALL")"
expect 'preflight checks every shipped source file' grep -Fq 'SOURCES=(pf.anchor multica-research.sb start-research-daemon.sh "$LABEL.plist" "$BOOT_LABEL.plist" pf-guard.sh rollback.sh)' "$INSTALL"
for want in 'account $U missing' '$H must be owned by $U, mode 0700' 'Claude token file must exist' '/Library/LaunchDaemons, /etc/pf.anchors or /etc/pf.conf missing' 'current /etc/pf.conf does not parse' 'rendered start step does not parse'; do
  expect "preflight checks: $want" grep -Fq -- "$want" "$INSTALL"
done
expect 'error trap is set right after install-started' before 'mark install-started' 'trap on_install_failure ERR' "$INSTALL"
expect 'error trap is set before the first pf change' before 'trap on_install_failure ERR' 'run cp /etc/pf.conf "$PF_BACKUP"' "$INSTALL"
expect 'error trap undoes with rollback.sh on this receipt' grep -Fq 'bash "$HERE/rollback.sh" --receipt "$RECEIPT"' "$INSTALL"
expect 'trap is dropped only after install-complete' before 'mark install-complete' 'trap - ERR INT TERM; fi' "$INSTALL"
expect 'trap is dropped exactly once' test "$(grep -c 'trap - ERR INT TERM; fi' "$INSTALL")" -eq 1
for pair in 'mark anchor-file-written|run install -o root -g wheel -m 0644 "$WORK/pf.anchor" "$ANCHOR_FILE"' \
            'mark anchor-appended|cat >> /etc/pf.conf' \
            'mark boot-job-bootstrapped|run launchctl bootstrap system "$BOOT_PLIST"' \
            'mark daemon-job-bootstrapped|run launchctl bootstrap system "$DAEMON_PLIST"' \
            'printf '"'"'%s\n'"'"' "$dest" >> "$RECEIPT/files-installed.txt"|install -o root -g wheel -m "$mode" "$src" "$dest"'; do
  expect "receipt records before the change: ${pair%%|*}" before "${pair%%|*}" "${pair#*|}" "$INSTALL"
done
for want in 'confirm_service_loaded "$BOOT_LABEL" || fail_install' 'confirm_service_loaded "$LABEL" || fail_install' 'multica-research-rules-final.txt' 'main ruleset does not reference the multica-research anchor'; do
  expect "verified before install-complete: $want" before "$want" 'mark install-complete' "$INSTALL"
done
DRYOUT=$(bash "$INSTALL" --dry-run --proxy-port 18999 2>&1)
expect 'install --dry-run runs preflight' grep -Eq '^preflight: (PASS|FAIL)' <<< "$DRYOUT"
if grep -q '^preflight: FAIL' <<< "$DRYOUT"; then
  expect_not 'a failed preflight changes nothing (no receipt step reached)' grep -Fq 'install-started' <<< "$DRYOUT"
else
  expect 'install --dry-run reaches install-started only after preflight PASS' test "$(grep -n '^preflight: PASS' <<< "$DRYOUT" | cut -d: -f1)" -lt "$(grep -n 'install-started' <<< "$DRYOUT" | head -n 1 | cut -d: -f1)"
fi
expect 'preflight refuses while either research job is loaded' grep -Fq 'preflight_fail "system/$f is loaded; run' "$INSTALL"
expect 'the loaded-job refusal is in preflight (before any receipt)' before 'preflight_fail "system/$f is loaded; run' 'run install -d -o root -g wheel -m 0700 "$RECEIPT"' "$INSTALL"
expect_not 'install never boots out a job' grep -Eq '^[^#]*launchctl bootout' "$INSTALL"
expect_not 'install has no booted-out markers' grep -Fq 'booted-out' "$INSTALL"
expect 'boot job re-checked not loaded right before its bootstrap' before 'require_not_loaded "$BOOT_LABEL"' 'mark boot-job-bootstrapped' "$INSTALL"
expect 'daemon job re-checked not loaded right before its bootstrap' before 'require_not_loaded "$LABEL"' 'mark daemon-job-bootstrapped' "$INSTALL"
expect 'README tells the operator to roll back before a reinstall' grep -Fq 'refuses to run while either research job is' "$HERE/README.md"
RB_SRC=$HERE/rollback.sh
rb_dry() { bash "$RB_SRC" --dry-run --receipt "$1" 2>&1; }
R=$WORK/receipts
mkdir -p "$R/started" "$R/full" "$R/restored" "$R/complete"
: > "$R/started/install-started"
OUT=$(rb_dry "$R/started")
expect 'rollback accepts an incomplete receipt' grep -Fq 'rollback mode: incomplete' <<< "$OUT"
expect_not 'incomplete, nothing recorded: no bootout' grep -Fq 'bootout' <<< "$OUT"
expect_not 'incomplete, nothing recorded: no pf change' grep -Eq 'pf.conf|pfctl' <<< "$OUT"
expect 'incomplete, nothing recorded: daemon left as it was' grep -Fq 'left as it was before this attempt' <<< "$OUT"
for m in install-started anchor-file-written anchor-appended pf-reload-started boot-job-bootstrapped; do : > "$R/full/$m"; done
printf '%s\n' /usr/local/multica-research/multica-research.sb /usr/local/multica-research/bin/start-research-daemon.sh /etc/passwd > "$R/full/files-installed.txt"
: > "$R/full/prev.multica-research.sb"
printf 'pf enabled\nToken : 18446744073709551\n' > "$R/full/pf-enable-token.txt"
OUT=$(rb_dry "$R/full")
expect 'incomplete: boots out only the job this attempt bootstrapped' grep -Fq 'bootout system/com.markhomer.pf-multica-research (this attempt' <<< "$OUT"
expect_not 'incomplete: leaves the daemon job alone when not recorded' grep -Fq 'bootout system/com.markhomer.multica-research-daemon' <<< "$OUT"
expect 'incomplete: restores a replaced file' grep -Fq "cp -p $R/full/prev.multica-research.sb /usr/local/multica-research/multica-research.sb" <<< "$OUT"
expect 'incomplete: removes a file it added' grep -Fq 'rm -f /usr/local/multica-research/bin/start-research-daemon.sh' <<< "$OUT"
expect 'incomplete: ignores a path it never installs' grep -Fq 'ignoring unexpected path in files-installed.txt: /etc/passwd' <<< "$OUT"
expect_not 'incomplete: never removes an unexpected path' grep -Fq 'rm -f /etc/passwd' <<< "$OUT"
expect 'incomplete: removes its pf.conf stanza' grep -Fq 'remove the four multica-research lines' <<< "$OUT"
expect 'incomplete: removes the anchor file it wrote' grep -Fq 'rm -f /etc/pf.anchors/multica-research' <<< "$OUT"
expect 'incomplete: reloads pf through the guard' grep -Fq 'guarded reload:' <<< "$OUT"
expect 'incomplete: releases its pf enable reference' grep -Fq 'pfctl -X 18446744073709551' <<< "$OUT"
: > "$R/restored/install-started"; : > "$R/restored/anchor-appended"; : > "$R/restored/pf-reload-started"; : > "$R/restored/pf-restored"
OUT=$(rb_dry "$R/restored")
expect 'incomplete: no second pf change after install restored pf' grep -Fq 'no pf change here' <<< "$OUT"
expect_not 'incomplete: no reload after install restored pf' grep -Fq 'guarded reload:' <<< "$OUT"
: > "$R/complete/install-started"; : > "$R/complete/install-complete"; : > "$R/complete/anchor-appended"; : > "$R/complete/anchor-file-written"
OUT=$(rb_dry "$R/complete")
expect 'complete receipt: full rollback mode' grep -Fq 'rollback mode: complete' <<< "$OUT"
expect 'complete receipt: reloads pf through the guard' grep -Fq 'guarded reload:' <<< "$OUT"
expect 'complete: checks the anchor file is still what the install wrote' grep -Fq "cmp /etc/pf.anchors/multica-research $R/complete/pf.anchor.rendered" <<< "$OUT"
expect 'complete: removes an anchor file the install created' grep -Fq 'rm -f /etc/pf.anchors/multica-research' <<< "$OUT"
mkdir -p "$R/complete-prior"
for m in install-started install-complete anchor-appended anchor-file-written anchor-before; do : > "$R/complete-prior/$m"; done
OUT=$(rb_dry "$R/complete-prior")
expect 'complete: puts back a pre-existing anchor file' grep -Fq "install -o root -g wheel -m 0644 $R/complete-prior/anchor-before /etc/pf.anchors/multica-research" <<< "$OUT"
expect_not 'complete: never deletes a pre-existing anchor file' grep -Fq 'rm -f /etc/pf.anchors/multica-research' <<< "$OUT"
expect 'complete: the anchor check runs before any change' before 'cmp -s "$ANCHOR_FILE" "$RECEIPT/pf.anchor.rendered"' '  # Stop the daemon first, then remove its start step, profile and plist.' "$RB_SRC"
expect 'complete: a changed anchor file stops rollback before any change' grep -Fq 'rollback stopped before any change: $ANCHOR_FILE is not the file this install wrote' "$RB_SRC"
expect 'default receipt skips rolled-back installs' grep -Fq '! -f $candidate/rolled-back' "$RB_SRC"

echo "== boot order: start step waits for the pf wall"
expect 'gate wait is bounded by fixed constants' grep -Fxq 'PF_WAIT_SECONDS=60' "$START_SRC"
expect 'gate polls on a fixed interval' grep -Fxq 'PF_POLL_SECONDS=2' "$START_SRC"
expect 'gate uses the fixed pfctl path' grep -Fxq 'PFCTL=/sbin/pfctl' "$START_SRC"
expect 'pfctl and id are in the root-only check' grep -Fq '/usr/bin/pkill /usr/bin/id "$PFCTL"; do' "$START_SRC"
expect 'gate runs after the process sweep' before '/usr/bin/pkill -KILL -u "$U"' 'until pf_wall_ready "$RESEARCH_UID"; do' "$START_SRC"
expect 'gate runs before the token is read' before 'until pf_wall_ready "$RESEARCH_UID"; do' 'IFS= read -r CLAUDE_CODE_OAUTH_TOKEN' "$START_SRC"
expect 'gate runs before the daemon exec' before 'until pf_wall_ready "$RESEARCH_UID"; do' 'exec "$PY" -I -c "$DROP_PY"' "$START_SRC"
expect 'gate checks pf is enabled' grep -Fq '"$PFCTL" -s info' "$START_SRC"
expect 'gate checks the main ruleset reference' grep -Fq '"$PFCTL" -sr 2>/dev/null' "$START_SRC"
expect 'gate checks the research anchor rules' grep -Fq '"$PFCTL" -a "$PF_ANCHOR" -sr' "$START_SRC"
expect 'gate refuses with one plain line and a non-zero exit' grep -Fq 'die "pf wall not ready after ${PF_WAIT_SECONDS}s (pf enabled: $PF_ENABLED;' "$START_SRC"
expect 'proof checks the installed start step has the gate' grep -Fq "grep -Fxq 'PF_WAIT_SECONDS=60' \"\$START\"" "$PROOF"
expect 'proof checks the last start found the wall ready' grep -Fq 'last daemon start found the pf wall ready' "$PROOF"
POB=$(sed -n '/^## pf at boot$/,/^## /p' "$README")
for want in '60 seconds' 'runner-offline Desk card' '30 minutes' 'KeepAlive'; do
  expect "README pf at boot names: $want" grep -Fq -- "$want" <<< "$POB"
done
GATE_FN=$(sed -n '/^pf_wall_ready() {$/,/^}$/p' "$WORK/start-research-daemon.sh")
expect 'gate function extracted from the rendered start step' test -n "$GATE_FN"
GT=$WORK/gate
mkdir -p "$GT"
cat > "$GT/pfctl" <<'FAKE'
#!/bin/bash
case "$*" in
  "-s info") cat "$GATE_DIR/info" ;;
  "-sr") cat "$GATE_DIR/main" ;;
  "-a multica-research -sr") [[ -f $GATE_DIR/rules ]] || exit 1; cat "$GATE_DIR/rules" ;;
  *) exit 1 ;;
esac
FAKE
chmod +x "$GT/pfctl"
gate_case() {
  # name info main rules-file-content ; prints "<name> READY|NOTREADY <enabled> <referenced> <rules>"
  local name=$1 dir=$GT/$1
  mkdir -p "$dir"
  printf '%s\n' "$2" > "$dir/info"
  printf '%s\n' "$3" > "$dir/main"
  if [[ $4 != NOFILE ]]; then printf '%s\n' "$4" > "$dir/rules"; fi
  GATE_DIR=$dir bash -c 'set -euo pipefail; PFCTL=$1; PF_ANCHOR=multica-research; PROXY_PORT=18999; eval "$2"
    if pf_wall_ready 502; then r=READY; else r=NOTREADY; fi; echo "$r $PF_ENABLED $PF_REFERENCED $PF_RULES"' sh "$GT/pfctl" "$GATE_FN" 2>&1
}
ON='Status: Enabled for 0 days 00:00:05           Debug: Urgent'
OFF='Status: Disabled for 0 days 00:00:00         Debug: Urgent'
MAINREF=$'scrub-anchor "com.apple/*" all fragment reassemble\nanchor "com.apple/*" all\nanchor "multica-research" all'
P1='pass out quick inet proto tcp from any to 127.0.0.1 port = 8080 user = 502 flags S/SA keep state'
P2='pass out quick inet proto tcp from any to 127.0.0.1 port = 18999 user = 502 flags S/SA keep state'
B1='block return out quick proto tcp all user = 502'
B2='block return out quick proto udp all user = 502'
GOOD="$P1"$'\n'"$P2"$'\n'"$B1"$'\n'"$B2"
gate_expect() { local name=$1 want=$2; shift 2; expect "gate: $name -> $want" test "$(gate_case "$name" "$@")" = "$want"; }
gate_expect ready 'READY yes yes yes' "$ON" "$MAINREF" "$GOOD"
gate_expect pf-disabled 'NOTREADY no yes yes' "$OFF" "$MAINREF" "$GOOD"
gate_expect no-reference 'NOTREADY yes no yes' "$ON" 'anchor "com.apple/*" all' "$GOOD"
gate_expect child-reference-only 'NOTREADY yes no yes' "$ON" 'anchor "multica-research/x" all' "$GOOD"
gate_expect anchor-unreadable 'NOTREADY yes yes no' "$ON" "$MAINREF" NOFILE
gate_expect anchor-empty 'NOTREADY yes yes no' "$ON" "$MAINREF" ''
gate_expect extra-rule 'NOTREADY yes yes no' "$ON" "$MAINREF" "$GOOD"$'\npass out quick all'
gate_expect duplicate-rule 'NOTREADY yes yes no' "$ON" "$MAINREF" "$GOOD"$'\n'"$B2"
gate_expect missing-udp-block 'NOTREADY yes yes no' "$ON" "$MAINREF" "$P1"$'\n'"$P2"$'\n'"$B1"
gate_expect wrong-proxy-port 'NOTREADY yes yes no' "$ON" "$MAINREF" "$P1"$'\n'"${P2/18999/18998}"$'\n'"$B1"$'\n'"$B2"
gate_expect other-uid 'NOTREADY yes yes no' "$ON" "$MAINREF" "${GOOD//= 502/= 501}"
gate_expect pass-other-host 'NOTREADY yes yes no' "$ON" "$MAINREF" "${P1/127.0.0.1/10.0.0.1}"$'\n'"$P2"$'\n'"$B1"$'\n'"$B2"

echo "== fix 4: task-token proof"
expect 'proof takes --task-token-check' grep -Fq -- '--task-token-check) TASK_TOKEN_RESULT=$2 ;;' "$PROOF"
expect 'without the result file the line is INCONCLUSIVE' grep -Fq 'inconclusive "$TT: not yet proved (runs with the first test card)"' "$PROOF"
expect 'the result file must be root-only' grep -Fq '(8#$TT_MODE & 8#077) != 0' "$PROOF"
expect 'any INCONCLUSIVE keeps the proof from passing (exit 3)' grep -Fq 'if [[ $INCONC -ne 0 ]]; then exit 3; fi' "$PROOF"
TT_EVAL=$(extract_sq TASK_TOKEN_EVAL "$PROOF")
expect 'task-token evaluator extracted' test -n "$TT_EVAL"
T=$WORK/tt
mkdir -p "$T"
tt() { "$PY" -I -c "$TT_EVAL" "$T/$1.json" MAIN RES 2>/dev/null | cut -d' ' -f1; }
ttf() {
  local name=$1 present=$2 main_rc=$3 main_out=$4 res_rc=$5 res_out=$6 main_id=${7:-MAIN}
  "$PY" -I -c 'import json, sys
a = sys.argv
json.dump({"main_room_id": a[7], "research_room_id": "RES", "task_token_present": a[2] == "1",
           "main": {"exit_code": int(a[3]), "output": a[4]}, "research": {"exit_code": int(a[5]), "output": a[6]}},
          open(a[1], "w"))' "$T/$name.json" "$present" "$main_rc" "$main_out" "$res_rc" "$res_out" "$main_id"
}
ttf refused 1 1 'Error: 403 task token is bound to a different workspace' 0 '{"issues": [{"id": "x"}]}'
ttf empty 1 0 '{"issues": []}' 0 '[]'
ttf leaked 1 0 '{"issues": [{"id": "a"}, {"id": "b"}]}' 0 '{"issues": []}'
ttf nocontrol 1 1 'Error: 403 forbidden' 1 'Error: connection refused'
ttf notoken 0 1 'Error: 403 forbidden' 0 '[]'
ttf otherroom 1 1 'Error: 403 forbidden' 0 '[]' OTHER
ttf oddfail 1 1 'Error: unknown flag --oops' 0 '[]'
printf 'not json' > "$T/broken.json"
while read -r name want; do
  expect "task-token result $name -> $want" test "$(tt "$name")" = "$want"
done <<'CASES'
refused PASS
empty PASS
leaked FAIL
nocontrol INCONCLUSIVE
notoken INCONCLUSIVE
otherroom INCONCLUSIVE
oddfail INCONCLUSIVE
broken INCONCLUSIVE
CASES
expect 'README describes the controlled card and go-live requirement' grep -Fxq '## Task-token proof (controlled test card)' "$README"
TTDOC=$(sed -n '/^## Task-token proof (controlled test card)$/,/^## /p' "$README")
for want in 'multica issue list' 'main room' 'research room' 'verbatim' 'go-live'; do
  expect "task-token section names: $want" grep -Fqi -- "$want" <<< "$TTDOC"
done

echo "== fix 5: system Keychains"
expect 'proof probes /System/Library/Keychains with a control' grep -Fq "check_denied 'sandbox denies /System/Library/Keychains' in_profile 'ls /System/Library/Keychains' as_research" "$PROOF"

echo
if [[ $FAILS -ne 0 ]]; then echo "$FAILS selftest checks failed"; exit 1; fi
echo 'selftest: all checks passed'
