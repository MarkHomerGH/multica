#!/bin/bash
# Static and offline checks for the research boundary files. No root, no
# machine state changes: syntax checks, a sandbox-exec run of the rendered
# profile on harmless commands as the current user, rule-shape checks, a
# non-root `pfctl -nvf` parse of the rendered anchor (stand-in users) fed to
# all three rule checkers, token hygiene greps, placeholder checks, the
# start step's limits reader and in-force writer against temporary fixtures,
# the proxy listener check against a fake lsof, the self-address file check
# against fixtures, and the pf boot job's refresh script against a fake
# ifconfig and pfctl in a temporary directory.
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
  "$HERE/proxy-listen.sh" "$HERE/start-research-daemon.sh" "$HERE/enter-claude-token.sh"
  "$HERE/pf-self-refresh.sh" "$HERE/selftest.sh" "$GRANDIN/setup-research-account.sh"
)
PROFILE_SRC=$HERE/multica-research.sb
PROXY_PROFILE_SRC=$HERE/multica-research-proxy.sb
ANCHOR_SRC=$HERE/pf.anchor
PLIST_SRC=$HERE/com.markhomer.multica-research-daemon.plist
BOOT_PLIST_SRC=$HERE/com.markhomer.pf-multica-research.plist
PROXY_PLIST_SRC=$HERE/com.markhomer.multica-research-proxy.plist
START_SRC=$HERE/start-research-daemon.sh
REFRESH_SRC=$HERE/pf-self-refresh.sh
SETUP=$GRANDIN/setup-research-account.sh
PORT=18999
SELF_ADDRS_PATH=/usr/local/multica-research-proxy/run/self-addrs.txt
PRIVATE_NETS='127.0.0.0/8 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 100.64.0.0/10 169.254.0.0/16 ::1 fc00::/7 fe80::/10 64:ff9b::/96 64:ff9b:1::/48 ::/96 ::ffff:0.0.0.0/96 2002::/16 2001::/32'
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
for k in StandardOutPath StandardErrorPath; do
  expect "pf boot plist $k is pf-boot.log in the root-owned research log dir" \
    test "$(boot_get "$k")" = /Library/Logs/multica-research/pf-boot.log
done
if command -v shellcheck >/dev/null 2>&1; then
  expect 'shellcheck -S error' shellcheck -S error "${SCRIPTS[@]}"
else
  echo 'SKIP shellcheck (not installed)'
fi

echo "== proxy plist"
expect 'plutil -lint proxy plist' plutil -lint "$PROXY_PLIST_SRC"
proxy_get() { /usr/libexec/PlistBuddy -c "Print :$1" "$PROXY_PLIST_SRC" 2>/dev/null; }
expect 'proxy plist label' test "$(proxy_get Label)" = com.markhomer.multica-research-proxy
expect 'proxy plist UserName is the proxy account' test "$(proxy_get UserName)" = multica-research-proxy
expect 'proxy plist GroupName is the proxy group' test "$(proxy_get GroupName)" = multica-research-proxy
PROXY_ARGS=$(for i in $(seq 0 19); do proxy_get "ProgramArguments:$i" || echo '<end>'; done | tr '\n' '|')
expect 'proxy plist runs exactly sandbox-exec with the proxy profile, then the root-owned venv python -s -E on the app with --listen 127.0.0.1:<port> --log --self-addrs' test "$PROXY_ARGS" = \
  "/usr/bin/sandbox-exec|-f|/usr/local/multica-research-proxy/multica-research-proxy.sb|-D|VENV=/usr/local/multica-research-proxy/venv|-D|APP=/usr/local/multica-research-proxy/app|-D|LOG_DIR=/Library/Logs/multica-research-proxy|/usr/local/multica-research-proxy/venv/bin/python|-s|-E|/usr/local/multica-research-proxy/app/research_proxy.py|--listen|127.0.0.1:__RESEARCH_PROXY_PORT__|--log|/Library/Logs/multica-research-proxy/egress.jsonl|--self-addrs|$SELF_ADDRS_PATH|<end>|"
expect 'proxy plist KeepAlive true' test "$(proxy_get KeepAlive)" = true
expect 'proxy plist RunAtLoad true' test "$(proxy_get RunAtLoad)" = true
expect 'proxy plist throttles restarts (ThrottleInterval 10)' test "$(proxy_get ThrottleInterval)" = 10
expect 'proxy plist works in /var/empty' test "$(proxy_get WorkingDirectory)" = /var/empty
expect_not 'proxy plist carries no environment' proxy_get EnvironmentVariables
for k in StandardOutPath StandardErrorPath; do
  expect "proxy plist $k is in the root-owned research log dir, never the proxy-owned one" \
    test "$(proxy_get "$k")" = /Library/Logs/multica-research/proxy.out.log
done
expect 'proxy plist explains KeepAlive' grep -Fq 'KeepAlive is true' "$PROXY_PLIST_SRC"
expect 'install.sh installs the proxy profile where the plist reads it' grep -Fq 'install_file "$WORK/multica-research-proxy.sb" "$PROXY_PROFILE" 0644' "$HERE/install.sh"
expect 'install.sh proxy profile path matches the plist' grep -Fxq 'PROXY_PROFILE=$PROXY_ROOT/multica-research-proxy.sb' "$HERE/install.sh"
expect 'install.sh preflight starts the installed program under the rendered proxy profile' grep -Fq '"$PROXY_PY" -s -E "$PROXY_APP/research_proxy.py" --help' "$HERE/install.sh"
expect 'install.sh self-address file path matches the plist' grep -Fxq 'SELF_ADDRS=$PROXY_RUN/self-addrs.txt' "$HERE/install.sh"
expect 'install.sh self-address dir is under the proxy root' grep -Fxq 'PROXY_RUN=$PROXY_ROOT/run' "$HERE/install.sh"
expect 'refresh script writes the file the plist names' test \
  "$(grep -Fx 'SELF_RUN_DIR=/usr/local/multica-research-proxy/run' "$REFRESH_SRC" | cut -d= -f2)/$(grep -Fx 'SELF_FILE=$SELF_RUN_DIR/self-addrs.txt' "$REFRESH_SRC" | cut -d/ -f2)" = "$SELF_ADDRS_PATH"

echo "== placeholders and rendering"
expect 'start step has the proxy port placeholder' grep -Fxq 'PROXY_PORT=__RESEARCH_PROXY_PORT__' "$START_SRC"
expect 'start step has the temp dir placeholder' grep -Fxq 'RESEARCH_TMP=__RESEARCH_TMP__' "$START_SRC"
expect 'profile has the proxy port placeholder' grep -Fq 'localhost:__RESEARCH_PROXY_PORT__' "$PROFILE_SRC"
expect 'pf.anchor has the proxy port placeholder' grep -Fq '__RESEARCH_PROXY_PORT__' "$ANCHOR_SRC"
for f in pf.anchor multica-research.sb start-research-daemon.sh; do
  expect "install.sh renders $f" grep -Fq "render \"\$HERE/$f\"" "$HERE/install.sh"
done
expect 'install.sh renders the proxy plist' grep -Fq 'render "$HERE/$PROXY_LABEL.plist" "$WORK/$PROXY_LABEL.plist"' "$HERE/install.sh"
expect 'install.sh lints the rendered proxy plist' grep -Fq 'plutil -lint "$WORK/$PROXY_LABEL.plist"' "$HERE/install.sh"
expect 'install.sh installs the rendered proxy plist' grep -Fq 'install_file "$WORK/$PROXY_LABEL.plist" "$PROXY_PLIST" 0644' "$HERE/install.sh"
expect 'install.sh substitutes the port' grep -Fq 's|__RESEARCH_PROXY_PORT__|$PROXY_PORT|g' "$HERE/install.sh"
expect 'install.sh substitutes the temp dir' grep -Fq 's|__RESEARCH_TMP__|${tmpdir:-__RESEARCH_TMP__}|g' "$HERE/install.sh"
expect 'proxy profile has the proxy port placeholder' grep -Fq 'localhost:__RESEARCH_PROXY_PORT__' "$PROXY_PROFILE_SRC"
expect 'install.sh renders the proxy profile' grep -Fq 'render "$HERE/multica-research-proxy.sb"' "$HERE/install.sh"
for f in pf.anchor multica-research.sb multica-research-proxy.sb start-research-daemon.sh com.markhomer.multica-research-proxy.plist; do
  sed -e "s|__RESEARCH_PROXY_PORT__|$PORT|g" -e "s|__RESEARCH_TMP__|/private/var/folders/xx/yy/T|g" "$HERE/$f" > "$WORK/$f"
  expect_not "rendered $f has no placeholder left" grep -q '__RESEARCH_' "$WORK/$f"
done
expect 'rendered start step parses' bash -n "$WORK/start-research-daemon.sh"
expect 'rendered proxy plist lints' plutil -lint "$WORK/com.markhomer.multica-research-proxy.plist"
expect 'rendered proxy plist listens on the rendered port' test \
  "$(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments:14' "$WORK/com.markhomer.multica-research-proxy.plist" 2>/dev/null)" = "127.0.0.1:$PORT"
expect_not 'the refresh script has no placeholder (installed as shipped)' grep -q '__RESEARCH_' "$REFRESH_SRC"

echo "== pf.anchor"
RULES=()
while IFS= read -r line; do RULES+=("$line"); done < <(grep -Ev '^[[:space:]]*(#|$)' "$ANCHOR_SRC")
EXPECTED=(
  'table <research_proxy_private> const { 127.0.0.0/8, 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 100.64.0.0/10, 169.254.0.0/16, ::1, fc00::/7, fe80::/10, 64:ff9b::/96, 64:ff9b:1::/48, ::/96, ::ffff:0.0.0.0/96, 2002::/16, 2001::/32 }'
  'table <research_proxy_self> { self }'
  'pass out quick proto tcp from any to 127.0.0.1 port { 8080, __RESEARCH_PROXY_PORT__ } user multica-research'
  'block return out quick proto { tcp, udp } user multica-research'
  'pass in quick on lo0 proto tcp from any to 127.0.0.1 port __RESEARCH_PROXY_PORT__ user multica-research-proxy'
  'block return out quick proto tcp from any to <research_proxy_self> user multica-research-proxy'
  'block return out quick proto tcp from any to <research_proxy_private> user multica-research-proxy'
  'block return in quick proto { tcp, udp } user multica-research-proxy'
  'pass out quick proto tcp from any to any port 443 user multica-research-proxy'
  'block return out quick proto { tcp, udp } user multica-research-proxy'
)
expect 'pf.anchor has exactly the two tables and eight rules' test "${#RULES[@]}" -eq 10
expect 'pf.anchor line 1 is the private-address table (const)' test "${RULES[0]:-}" = "${EXPECTED[0]}"
expect 'pf.anchor line 2 is the self table (not const: the pf boot job refreshes it)' test "${RULES[1]:-}" = "${EXPECTED[1]}"
expect 'pf.anchor rule 1 is the 8080 + proxy pass' test "${RULES[2]:-}" = "${EXPECTED[2]}"
expect 'pf.anchor rule 2 blocks tcp and udp' test "${RULES[3]:-}" = "${EXPECTED[3]}"
expect 'pf.anchor rule 3 passes inbound loopback connections to the proxy listener' test "${RULES[4]:-}" = "${EXPECTED[4]}"
expect "pf.anchor rule 4 blocks the proxy account to this machine's own addresses" test "${RULES[5]:-}" = "${EXPECTED[5]}"
expect 'pf.anchor rule 5 blocks the proxy account to every private and IPv4-embedding network' test "${RULES[6]:-}" = "${EXPECTED[6]}"
expect 'pf.anchor rule 6 blocks every other inbound tcp and udp to a proxy-account socket' test "${RULES[7]:-}" = "${EXPECTED[7]}"
expect 'pf.anchor rule 7 passes the proxy account to port 443' test "${RULES[8]:-}" = "${EXPECTED[8]}"
expect 'pf.anchor rule 8 blocks every other proxy tcp and udp' test "${RULES[9]:-}" = "${EXPECTED[9]}"
TABLE_NETS=$(sed -n 's/^table <research_proxy_private> const { \(.*\) }$/\1/p' "$ANCHOR_SRC" | tr -d ',')
expect 'pf.anchor table holds exactly the specified networks' test "$TABLE_NETS" = "$PRIVATE_NETS"
for net in 64:ff9b::/96 64:ff9b:1::/48 ::/96 ::ffff:0.0.0.0/96 2002::/16 2001::/32; do
  expect "pf.anchor private table blocks the IPv4-embedding IPv6 range $net" grep -Fq " $net" <<< " $TABLE_NETS"
done
for f in "$START_SRC" "$HERE/install.sh" "$HERE/proof-test.sh"; do
  expect "${f##*/} names the same private networks" grep -Fxq "PF_PRIVATE_NETS='$PRIVATE_NETS'" "$f"
  expect "${f##*/} names the self table" grep -Fxq 'PF_SELF_TABLE=research_proxy_self' "$f"
done
expect 'refresh script names the same self table' grep -Fxq 'SELF_TABLE=research_proxy_self' "$REFRESH_SRC"
expect 'pf.anchor: the private block comes before the 443 pass' test \
  "$(grep -n 'to <research_proxy_private>' "$ANCHOR_SRC" | cut -d: -f1)" -lt "$(grep -n 'port 443' "$ANCHOR_SRC" | cut -d: -f1)"
expect 'pf.anchor: the self block comes before the 443 pass' test \
  "$(grep -n 'to <research_proxy_self>' "$ANCHOR_SRC" | cut -d: -f1)" -lt "$(grep -n 'port 443' "$ANCHOR_SRC" | cut -d: -f1)"
expect 'pf.anchor: the listener pass comes before the inbound block' test \
  "$(grep -n '^pass in quick on lo0' "$ANCHOR_SRC" | cut -d: -f1)" -lt "$(grep -n '^block return in quick' "$ANCHOR_SRC" | cut -d: -f1)"
expect 'pf.anchor: the inbound block is the only inbound block, for the proxy account only' test \
  "$(grep -c '^block return in' "$ANCHOR_SRC")" -eq 1
expect_not 'pf.anchor never passes the proxy account to anything but 443 or its own listener' /bin/sh -c \
  "grep '^pass' '$ANCHOR_SRC' | grep 'multica-research-proxy\$' | grep -Ev 'port (443|__RESEARCH_PROXY_PORT__) user' | grep -q ."
expect_not 'pf.anchor allows the proxy account no UDP or DNS' /bin/sh -c "grep '^pass' '$ANCHOR_SRC' | grep -Eq 'udp|port (53|domain)'"
expect_not 'pf.anchor names no other user' /bin/sh -c "grep user '$ANCHOR_SRC' | grep -Evq 'user multica-research(-proxy)?\$'"
expect_not 'pf.anchor never mentions the multica-agent or Hazmat anchors' grep -Eq 'multica-agent|anchor' "$ANCHOR_SRC"

echo "== pf rule set: install verifier, start-step gate and proof agree"
# The rendered anchor, with stand-in users (nobody, _www) so pfctl -nvf
# parses it without root and without the real accounts.
R_UID=$(id -u nobody 2>/dev/null); P_UID=$(id -u _www 2>/dev/null)
sed -e 's/user multica-research-proxy$/user _www/' -e 's/user multica-research$/user nobody/' "$WORK/pf.anchor" > "$WORK/standin.anchor"
printf 'anchor "multica-research"\nload anchor "multica-research" from "%s"\n' "$WORK/standin.anchor" > "$WORK/standin.main"
fn_from() { sed -n "/^$1() {\$/,/^}\$/p" "$2"; }
INSTALL_VERIFY="$(grep -E '^(ANCHOR|PF_TABLE|PF_PRIVATE_NETS|PF_SELF_TABLE|PF_SELF_REQUIRED)=' "$HERE/install.sh")
$(fn_from pf_expected_patterns "$HERE/install.sh")
$(fn_from verify_pf_rules "$HERE/install.sh")
$(fn_from verify_pf_table "$HERE/install.sh")
$(fn_from verify_pf_self_table "$HERE/install.sh")"
GATE_FN=$(sed -n '/^PF_SLOTS=/,/^RESEARCH_UID=/p' "$WORK/start-research-daemon.sh" | sed '$d')
PROOF_ORDER="$(sed -n '/^PF_ORDER=($/,/^)$/p' "$HERE/proof-test.sh")
$(fn_from pf_in_order "$HERE/proof-test.sh")"
expect 'install verifier extracted' grep -Fq 'verify_pf_self_table()' <<< "$INSTALL_VERIFY"
expect 'gate function extracted from the rendered start step' grep -Fq 'pf_wall_ready()' <<< "$GATE_FN"
expect 'proof order check extracted' grep -Fq 'pf_in_order()' <<< "$PROOF_ORDER"
GT=$WORK/gate
mkdir -p "$GT"
cat > "$GT/pfctl" <<'FAKE'
#!/bin/bash
case "$*" in
  "-s info") cat "$GATE_DIR/info" ;;
  "-sr") cat "$GATE_DIR/main" ;;
  "-a multica-research -sr") [[ -f $GATE_DIR/rules ]] || exit 1; cat "$GATE_DIR/rules" ;;
  "-a multica-research -t research_proxy_private -T show") [[ -f $GATE_DIR/table ]] || exit 1; cat "$GATE_DIR/table" ;;
  "-a multica-research -t research_proxy_self -T show") [[ -f $GATE_DIR/self ]] || exit 1; cat "$GATE_DIR/self" ;;
  *) exit 1 ;;
esac
FAKE
chmod +x "$GT/pfctl"
ON='Status: Enabled for 0 days 00:00:05           Debug: Urgent'
OFF='Status: Disabled for 0 days 00:00:00         Debug: Urgent'
MAINREF=$'scrub-anchor "com.apple/*" all fragment reassemble\nanchor "com.apple/*" all\nanchor "multica-research" all'
GOODTABLE=$(for n in $PRIVATE_NETS; do printf '   %s\n' "$n"; done)
GOODSELF=$'   127.0.0.1\n   ::1\n   fe80::1\n   192.168.5.10\n   203.0.113.7'
gate_case() {
  # name info main rules [table [self]] (NOFILE: pfctl fails); prints
  # "<READY|NOTREADY> <enabled> <referenced> <rules> <table> <self>" for uids $GATE_UIDS
  local name=$1 dir=$GT/$1 table=${5-$GOODTABLE} selft=${6-$GOODSELF}
  mkdir -p "$dir"
  printf '%s\n' "$2" > "$dir/info"
  printf '%s\n' "$3" > "$dir/main"
  if [[ $4 != NOFILE ]]; then printf '%s\n' "$4" > "$dir/rules"; fi
  if [[ $table != NOFILE ]]; then printf '%s\n' "$table" > "$dir/table"; fi
  if [[ $selft != NOFILE ]]; then printf '%s\n' "$selft" > "$dir/self"; fi
  GATE_DIR=$dir bash -c 'set -euo pipefail; PFCTL=$1; PF_ANCHOR=multica-research; PROXY_PORT=18999; eval "$2"
    if pf_wall_ready $3 $4; then r=READY; else r=NOTREADY; fi; echo "$r $PF_ENABLED $PF_REFERENCED $PF_RULES $PF_NETS $PF_SELF"' \
    sh "$GT/pfctl" "$GATE_FN" ${GATE_UIDS:-502 503} 2>&1
}
install_rules_ok() {
  # file [nv]: install.sh's verify_pf_rules with the stand-in uids
  bash -c 'set -euo pipefail; RESEARCH_UID=$1; PROXY_UID=$2; PROXY_PORT=18999; eval "$3"; verify_pf_rules "$4" ${5:-}' \
    sh "$R_UID" "$P_UID" "$INSTALL_VERIFY" "$@"
}
install_table_ok() {
  bash -c 'set -euo pipefail; eval "$1"; verify_pf_table "$2"' sh "$INSTALL_VERIFY" "$1"
}
install_self_ok() {
  bash -c 'set -euo pipefail; eval "$1"; verify_pf_self_table "$2"' sh "$INSTALL_VERIFY" "$1"
}
proof_rules_ok() {
  # file: proof-test.sh's in-order check on `pfctl -a ... -sr` text
  bash -c 'set -euo pipefail; RESEARCH_UID=$1; PROXY_UID=$2; PROXY_PORT=18999; PF_TABLE=research_proxy_private; PF_SELF_TABLE=research_proxy_self
    eval "$3"; PF_RULES=$(sed -E "s/[[:space:]]*=[[:space:]]*/ /g" "$4"); pf_in_order' sh "$R_UID" "$P_UID" "$PROOF_ORDER" "$1"
}
NV=$WORK/standin.nv
if /sbin/pfctl -nvf "$WORK/standin.main" > "$NV" 2>/dev/null; then
  ok 'pfctl -nvf parses the rendered anchor (stand-in users, no root)'
  expect 'install verifier accepts the pfctl rendering (nv mode)' install_rules_ok "$NV" nv
  sed -n 's/^table <research_proxy_private> const { \(.*\) }$/\1/p' "$NV" | tr ' ' '\n' > "$WORK/nv.table"
  expect 'install table verifier accepts the pfctl table rendering' install_table_ok "$WORK/nv.table"
  sed -n 's/^table <research_proxy_self> { \(.*\) }$/\1/p' "$NV" | tr ' ' '\n' > "$WORK/nv.self"
  expect 'pfctl expands self into this machine addresses (loopback pair included)' install_self_ok "$WORK/nv.self"
  expect 'pfctl -nvf renders the IPv4-mapped range as ::ffff:0.0.0.0/96' grep -Fxq '::ffff:0.0.0.0/96' "$WORK/nv.table"
  grep -Ev '^(127\.0\.0\.1|::1)$' "$WORK/nv.self" > "$WORK/s-noloop.self"
  : > "$WORK/s-empty.self"
  for t in noloop empty; do expect_not "install self-table verifier refuses: $t" install_self_ok "$WORK/s-$t.self"; done
  # What `pfctl -a multica-research -sr` shows once loaded: the rules only.
  grep -Ev '^anchor "multica-research" all$|^table <' "$NV" > "$WORK/live.rules"
  expect 'pfctl rendering has exactly twelve rules (no hidden automatic table, self kept in its table)' test "$(grep -c . "$WORK/live.rules")" -eq 12
  expect_not 'pfctl rendering created no automatic table' grep -q '__automatic' "$NV"
  expect 'pfctl keeps the inbound block where it is written (after the private block, before the 443 pass)' test \
    "$(grep -n '^block return in quick proto tcp' "$WORK/live.rules" | cut -d: -f1)" -eq \
    "$(( $(grep -n 'to <research_proxy_private>' "$WORK/live.rules" | cut -d: -f1) + 1 ))"
  expect 'install verifier accepts the loaded-rule form' install_rules_ok "$WORK/live.rules"
  expect 'proof in-order check accepts the loaded-rule form' proof_rules_ok "$WORK/live.rules"
  NVTABLE=$(sed 's/^/   /' "$WORK/nv.table")
  NVSELF=$(sed 's/^/   /' "$WORK/nv.self")
  expect 'gate: pfctl rendering -> READY' test \
    "$(GATE_UIDS="$R_UID $P_UID" gate_case standin "$ON" "$MAINREF" "$(cat "$WORK/live.rules")" "$NVTABLE" "$NVSELF")" = 'READY yes yes yes yes yes'
  # Mutations every checker must refuse.
  awk '/to <research_proxy_private>/ { held = $0; next } /port = 443/ { print; print held; next } { print }' "$WORK/live.rules" > "$WORK/m-443-first.rules"
  grep -v "udp all user = $P_UID" "$WORK/live.rules" > "$WORK/m-no-proxy-udp.rules"
  { cat "$WORK/live.rules"; echo 'pass out quick all'; } > "$WORK/m-extra.rules"
  sed "s/<research_proxy_private> user = $P_UID/<research_proxy_private> user = 1/" "$WORK/live.rules" > "$WORK/m-private-other-uid.rules"
  grep -v 'on lo0' "$WORK/live.rules" > "$WORK/m-no-listener.rules"
  sed "s/port = 443 user/port = 80 user/" "$WORK/live.rules" > "$WORK/m-port-80.rules"
  grep -v '<research_proxy_self>' "$WORK/live.rules" > "$WORK/m-no-self.rules"
  awk '/to <research_proxy_self>/ { held = $0; next } /port = 443/ { print; print held; next } { print }' "$WORK/live.rules" > "$WORK/m-self-after-443.rules"
  awk '/to <research_proxy_self>/ { s = $0; next } /to <research_proxy_private>/ { print; print s; next } { print }' "$WORK/live.rules" > "$WORK/m-self-after-private.rules"
  grep -v '^block return in quick' "$WORK/live.rules" > "$WORK/m-no-block-in.rules"
  grep -v '^block return in quick proto tcp' "$WORK/live.rules" > "$WORK/m-no-block-in-tcp.rules"
  awk 'NR == FNR { if (/^block return in quick/) h = h $0 "\n"; next } /^block return in quick/ { next } /on lo0/ { printf "%s", h } { print }' \
    "$WORK/live.rules" "$WORK/live.rules" > "$WORK/m-block-in-before-listener.rules"
  awk '/^block return in quick/ { h = h $0 "\n"; next } { print } /port = 443/ { printf "%s", h }' "$WORK/live.rules" > "$WORK/m-block-in-after-443.rules"
  sed "s/^block return in quick proto tcp all user = $P_UID\$/block return in quick proto tcp all user = 1/" "$WORK/live.rules" > "$WORK/m-block-in-other-uid.rules"
  for m in 443-first no-proxy-udp extra private-other-uid no-listener port-80 no-self self-after-443 self-after-private \
           no-block-in no-block-in-tcp block-in-before-listener block-in-after-443 block-in-other-uid; do
    expect "mutation $m changed the rules" test -n "$(cmp -s "$WORK/live.rules" "$WORK/m-$m.rules" || echo changed)"
    expect_not "install verifier refuses mutation: $m" install_rules_ok "$WORK/m-$m.rules"
    expect_not "proof in-order check refuses mutation: $m" proof_rules_ok "$WORK/m-$m.rules"
    expect "gate refuses mutation: $m" test \
      "$(GATE_UIDS="$R_UID $P_UID" gate_case "m-$m" "$ON" "$MAINREF" "$(cat "$WORK/m-$m.rules")" "$NVTABLE" "$NVSELF")" = 'NOTREADY yes yes no yes yes'
  done
  { cat "$WORK/nv.table"; echo '8.8.8.8/32'; } > "$WORK/t-extra.table"
  grep -v 'fe80' "$WORK/nv.table" > "$WORK/t-short.table"
  : > "$WORK/t-empty.table"
  for t in extra short empty; do
    expect_not "install table verifier refuses: $t" install_table_ok "$WORK/t-$t.table"
    expect "gate refuses table: $t" test \
      "$(GATE_UIDS="$R_UID $P_UID" gate_case "t-$t" "$ON" "$MAINREF" "$(cat "$WORK/live.rules")" "$(cat "$WORK/t-$t.table")" "$NVSELF")" = 'NOTREADY yes yes yes no yes'
  done
elif grep -qi 'permission\|operation not permitted' <<< "$(/sbin/pfctl -nvf "$WORK/standin.main" 2>&1)"; then
  echo 'SKIP pfctl -nvf agreement checks (pfctl refused here; install --dry-run runs the same parse)'
else
  bad "pfctl -nvf does not parse the rendered anchor: $(/sbin/pfctl -nvf "$WORK/standin.main" 2>&1 | tail -n 3 | tr '\n' ' ')"
fi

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
expect_not 'profile allows nothing under the proxy program or its log' /bin/sh -c "grep -E '^\\(allow' '$PROFILE_SRC' | grep -q 'multica-research-proxy'"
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

echo "== proxy profile shape"
PP=$PROXY_PROFILE_SRC
expect 'proxy profile is default deny' grep -Fxq '(deny default)' "$PP"
expect_not 'proxy profile has no allow default' grep -Fq '(allow default' "$PP"
expect_not 'proxy profile never allows fork' grep -Fq 'process-fork' "$PP"
expect 'proxy profile execs only its interpreter (venv copy, then the framework Python.app)' test \
  "$(grep -c '^(allow process-exec' "$PP")" -eq 2
expect 'proxy profile writes only its log dir and /dev/null' test \
  "$(grep -E '^\(allow .*file-write' "$PP" | sort | tr '\n' '|')" = \
  '(allow file-read* file-write* (subpath (param "LOG_DIR")))|(allow file-write* (literal "/dev/null"))|'
expect 'proxy profile network: bind and accept on the loopback port, out to 443, mDNSResponder socket only' test \
  "$(grep -E '^\(allow network' "$PP" | sort | tr '\n' '|')" = \
  '(allow network-bind (local tcp "localhost:__RESEARCH_PROXY_PORT__"))|(allow network-inbound (local tcp "localhost:__RESEARCH_PROXY_PORT__"))|(allow network-outbound (remote tcp "*:443"))|(allow network-outbound (remote unix-socket (path-literal "/private/var/run/mDNSResponder")))|'
expect_not 'proxy profile allows no Mach service' grep -Eq '^\(allow mach-lookup' "$PP"
expect 'proxy profile looks up the Homebrew parents without listing them' test \
  "$(grep -c '^(allow file-read-metadata (literal "/opt' "$PP")" -eq 5
expect 'proxy profile reads only the python@3.14 Cellar from Homebrew' test \
  "$(grep -E '^\(allow file-read\* \(subpath "/opt' "$PP" | tr '\n' '|')" = '(allow file-read* (subpath "/opt/homebrew/Cellar/python@3.14"))|'
expect 'proxy profile under its own root: looks up the root and the self-address dir, reads only the self-address file' test \
  "$(grep -E '^\(allow .*"/usr/local/multica-research-proxy' "$PP" | LC_ALL=C sort | tr '\n' '|')" = \
  "(allow file-read* (literal \"$SELF_ADDRS_PATH\"))|(allow file-read-metadata (literal \"/usr/local/multica-research-proxy\"))|(allow file-read-metadata (literal \"/usr/local/multica-research-proxy/run\"))|"
for d in '"/Users"' '"/usr/local/multica-research"' '"/usr/local/multica-agent"' '"/Library/Keychains"' '"/System/Library/Keychains"'; do
  expect "proxy profile denies $d" grep -Fxq "(deny file-read* file-write* (subpath $d))" "$PP"
done
expect 'proxy profile: the /System/Library/Keychains deny is the final rule' test \
  "$(grep -E '^\(' "$PP" | tail -n 1)" = '(deny file-read* file-write* (subpath "/System/Library/Keychains"))'
P_LAST_ALLOW=$(grep -n '^(allow' "$PP" | tail -n 1 | cut -d: -f1)
P_FIRST_DENY=$(grep -n '^(deny file-read\* file-write\* (subpath "/Users"))' "$PP" | cut -d: -f1)
expect 'proxy profile denies come after every allow (last match wins)' test "${P_FIRST_DENY:-0}" -gt "${P_LAST_ALLOW:-0}"

echo "== proxy profile under sandbox-exec (current user, temporary venv and app)"
# The real thing, minus root: a venv built exactly as setup-research-account.sh
# builds it, the program in a temporary app dir (the real one when
# RESEARCH_PROXY_SRC names homer-workspace src/work_market, else a stand-in
# that imports the same standard library), the profile rendered with a test
# port and the self-address dir moved into the temporary directory. Only the
# temporary directory's parents get extra traversal rules (production paths
# sit under /usr/local, which the profile already names).
PYBASE=/opt/homebrew/bin/python3.14
PXS=$WORK/pxs
PXPORT=18997
if [[ ! -x $PYBASE ]]; then
  echo "SKIP proxy profile behaviour ($PYBASE not installed)"
elif ! /usr/bin/sandbox-exec -p '(version 1)(allow default)' /usr/bin/true >/dev/null 2>&1; then
  echo 'SKIP proxy profile behaviour (sandbox-exec refused here)'
elif ! "$PYBASE" -I -m venv --copies --clear --without-pip "$PXS/venv" >/dev/null 2>&1; then
  bad "could not build a test venv with $PYBASE"
else
  mkdir -p "$PXS/app/egress_vendor" "$PXS/log" "$PXS/out" "$PXS/run"
  printf '# written %s\n127.0.0.1\n::1\n192.0.2.5\n' "$(date +%s)" > "$PXS/run/self-addrs.txt"
  printf 'x\n' > "$PXS/run/other.txt"
  if [[ -n ${RESEARCH_PROXY_SRC:-} && -f ${RESEARCH_PROXY_SRC}/research_proxy.py ]]; then
    cp "$RESEARCH_PROXY_SRC/research_proxy.py" "$RESEARCH_PROXY_SRC/open_web.py" "$PXS/app/"
    cp "$RESEARCH_PROXY_SRC/egress_vendor/__init__.py" "$RESEARCH_PROXY_SRC/egress_vendor/tunnel_core.py" "$PXS/app/egress_vendor/"
    PX_REAL=1
  else
    echo 'NOTE RESEARCH_PROXY_SRC not set: the stand-in program imports the same standard library, reads --self-addrs and serves CONNECT 403 only'
    cat > "$PXS/app/research_proxy.py" <<'STANDIN'
import argparse, http.server, ipaddress, json, os, select, signal, socket, socketserver, sys, threading
from dataclasses import dataclass
from urllib.parse import urlsplit
a = argparse.ArgumentParser(); a.add_argument("--listen"); a.add_argument("--log"); a.add_argument("--self-addrs"); o = a.parse_args()
if o.self_addrs: open(o.self_addrs).read()
fd = os.open(o.log, os.O_WRONLY | os.O_APPEND | os.O_CREAT | os.O_NOFOLLOW, 0o640)
class H(http.server.BaseHTTPRequestHandler):
    def do_CONNECT(self):
        os.write(fd, (json.dumps({"host": self.path}) + "\n").encode()); self.send_error(403)
host, port = o.listen.rsplit(":", 1)
srv = http.server.ThreadingHTTPServer((host, int(port)), H)
print("research proxy: listening on %s" % o.listen, flush=True)
signal.signal(signal.SIGTERM, lambda *_: os._exit(0))
srv.serve_forever()
STANDIN
    PX_REAL=0
  fi
  TRAVERSE='(allow file-read-metadata'
  d=$PXS
  while [[ $d != / ]]; do TRAVERSE+=" (literal \"$d\")"; d=$(dirname "$d"); done
  TRAVERSE+=')'
  sed -e "s/__RESEARCH_PROXY_PORT__/$PXPORT/g" -e "s|/usr/local/multica-research-proxy/run|$PXS/run|g" "$PP" \
    | awk -v t="$TRAVERSE" '{ print } $0 == "(deny default)" { print t }' > "$PXS/proxy.sb"
  expect 'test profile: the self-address grants point at the temporary self-address dir' test "$(grep -c "\"$PXS/run" "$PXS/proxy.sb")" -eq 2
  PSB=(/usr/bin/sandbox-exec -f "$PXS/proxy.sb" -D VENV="$PXS/venv" -D APP="$PXS/app" -D LOG_DIR="$PXS/log")
  pin() { "${PSB[@]}" "$PXS/venv/bin/python" -s -E -c "$1"; }
  pout() { "$PXS/venv/bin/python" -s -E -c "$1"; }
  # name code: the control (same interpreter, no profile) must succeed first.
  p_denied() {
    if ! pout "$2" >/dev/null 2>&1; then echo "SKIP $1 (control failed outside the profile)"; return; fi
    expect_not "$1" pin "$2"
  }
  expect 'proxy profile compiles; the venv interpreter starts inside it' pin 'import sys; assert sys.prefix != sys.base_prefix'
  expect 'proxy profile: the program loads inside it (--help imports every module)' \
    "${PSB[@]}" "$PXS/venv/bin/python" -s -E "$PXS/app/research_proxy.py" --help
  expect 'proxy profile: binds and listens on 127.0.0.1:<port>' pin "import socket; s = socket.socket(); s.bind(('127.0.0.1', $PXPORT)); s.listen(1)"
  expect 'proxy profile: writes its log dir' pin "open('$PXS/log/probe', 'w').write('x')"
  expect 'proxy profile: reads the self-address file (and checks it is no symlink)' pin "import os, stat; assert stat.S_ISREG(os.lstat('$PXS/run/self-addrs.txt').st_mode); open('$PXS/run/self-addrs.txt').read()"
  p_denied 'proxy profile denies listing the self-address dir' "import os; os.listdir('$PXS/run')"
  p_denied 'proxy profile denies reading another file in the self-address dir' "open('$PXS/run/other.txt').read()"
  p_denied 'proxy profile denies writing the self-address file' "open('$PXS/run/self-addrs.txt', 'r+').close()"
  p_denied 'proxy profile denies creating a file in the self-address dir' "import os; p = '$PXS/run/new.txt'; open(p, 'w').close(); os.unlink(p)"
  p_denied 'proxy profile denies another loopback port' "import socket; s = socket.socket(); s.bind(('127.0.0.1', 0)); s.listen(1)"
  # Seatbelt's "localhost:<port>" bind filter also admits 0.0.0.0:<port>
  # (README "Known limits"; pf's inbound block covers it); recorded here so a
  # change in that shows up.
  if pin "import socket; s = socket.socket(); s.bind(('0.0.0.0', $PXPORT)); s.listen(1)" >/dev/null 2>&1; then
    echo 'NOTE proxy profile: Seatbelt admits a bind to 0.0.0.0:<port> under the localhost:<port> rule (known limit; pf blocks inbound to it)'
  else
    echo 'NOTE proxy profile: Seatbelt refuses a bind to 0.0.0.0:<port> here (the known limit no longer applies)'
  fi
  p_denied 'proxy profile denies listing /usr/local' "import os; os.listdir('/usr/local')"
  p_denied 'proxy profile denies listing /Users' "import os; os.listdir('/Users')"
  p_denied 'proxy profile denies listing /Library/Keychains' "import os; os.listdir('/Library/Keychains')"
  p_denied 'proxy profile denies listing /System/Library/Keychains' "import os; os.listdir('/System/Library/Keychains')"
  p_denied 'proxy profile denies listing /usr/local/multica-agent' "import os; os.listdir('/usr/local/multica-agent')"
  p_denied 'proxy profile denies writing /private/tmp' "import os; p = '/private/tmp/research-selftest-$$'; open(p, 'w').close(); os.unlink(p)"
  p_denied 'proxy profile denies writing its own program' "open('$PXS/app/x.py', 'w').close()"
  p_denied 'proxy profile denies listing the Homebrew Cellar' "import os; os.listdir('/opt/homebrew/Cellar')"
  if [[ -d /opt/homebrew/opt/openssl@3/lib ]]; then
    p_denied 'proxy profile denies other Homebrew packages (openssl@3)' "import os; os.listdir('/opt/homebrew/opt/openssl@3/lib')"
  fi
  p_denied 'proxy profile denies running another program' "import subprocess; subprocess.run(['/usr/bin/true'], check=True)"
  p_denied 'proxy profile denies fork' "import os, sys; pid = os.fork(); os._exit(0) if pid == 0 else os.waitpid(pid, 0)"
  "$PY" -I -c 'import os, socket, sys, time
s = socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.listen(4); time.sleep(20)' "$PXS/out/u.sock" >/dev/null 2>&1 &
  UPID=$!
  for _ in 1 2 3 4 5 6 7 8 9 10; do [[ -S $PXS/out/u.sock ]] && break; sleep 0.2; done
  p_denied 'proxy profile denies other Unix-domain sockets' "import socket; socket.socket(socket.AF_UNIX).connect('$PXS/out/u.sock')"
  kill "$UPID" 2>/dev/null; wait "$UPID" 2>/dev/null
  "$PY" -I -c 'import socket, time
s = socket.socket(); s.bind(("127.0.0.1", 18996)); s.listen(4); time.sleep(20)' >/dev/null 2>&1 &
  LPID=$!
  sleep 0.5
  p_denied 'proxy profile denies outbound other than 443 (127.0.0.1:18996)' "import socket; socket.create_connection(('127.0.0.1', 18996), timeout=3).close()"
  kill "$LPID" 2>/dev/null; wait "$LPID" 2>/dev/null
  if pout "import socket; socket.getaddrinfo('example.com', 443)" >/dev/null 2>&1; then
    expect 'proxy profile: name lookups work (mDNSResponder socket only)' pin "import socket; assert socket.getaddrinfo('example.com', 443)"
    if pout "import socket; socket.create_connection(('example.com', 443), timeout=5).close()" >/dev/null 2>&1; then
      expect 'proxy profile: outbound TCP 443 works' pin "import socket; socket.create_connection(('example.com', 443), timeout=5).close()"
    else
      echo 'SKIP outbound 443 inside the proxy profile (no public HTTPS from here)'
    fi
  else
    echo 'SKIP name lookups inside the proxy profile (this machine resolves no public names right now)'
  fi
  # The program itself, as its LaunchDaemon runs it: listening on loopback,
  # reading its self-address file, answering CONNECT, logging to its log dir.
  printf '# written %s\n127.0.0.1\n::1\n192.0.2.5\n' "$(date +%s)" > "$PXS/run/self-addrs.txt"
  "${PSB[@]}" "$PXS/venv/bin/python" -s -E "$PXS/app/research_proxy.py" --listen "127.0.0.1:$PXPORT" \
    --log "$PXS/log/egress.jsonl" --self-addrs "$PXS/run/self-addrs.txt" > "$PXS/out/proxy.out" 2>&1 &
  PXPID=$!
  for _ in $(seq 1 25); do grep -q 'listening on' "$PXS/out/proxy.out" 2>/dev/null && break; sleep 0.2; done
  expect 'proxy under its profile: the program starts with --self-addrs and listens' grep -q 'listening on' "$PXS/out/proxy.out"
  CODE=$(curl -s -m 10 -o /dev/null -w '%{http_connect}' --proxy "http://127.0.0.1:$PXPORT" https://localhost/ 2>/dev/null || true)
  expect 'proxy under its profile: refuses CONNECT localhost:443 with 403' test "$CODE" = 403
  expect 'proxy under its profile: wrote its decision log' grep -q '"localhost' "$PXS/log/egress.jsonl"
  if [[ $PX_REAL -eq 1 ]] && pout "import socket; socket.create_connection(('example.com', 443), timeout=5).close()" >/dev/null 2>&1; then
    CODE=$(curl -s -m 15 -o /dev/null -w '%{http_connect}' --proxy "http://127.0.0.1:$PXPORT" https://example.com/ 2>/dev/null || true)
    expect 'proxy under its profile: tunnels CONNECT example.com:443 (200)' test "$CODE" = 200
  fi
  kill "$PXPID" 2>/dev/null; wait "$PXPID" 2>/dev/null
fi

echo "== DNS: name lookups go through mDNSResponder, not the caller's own sockets"
# The README's DNS decision (no pf pass for port 53) rests on this: a process
# whose every IP socket is denied still resolves names, because libc asks
# mDNSResponder over local IPC and mDNSResponder (its own account) sends the
# queries. Runs only where sandbox-exec works and this machine resolves names.
NOIP='(version 1)(allow default)(deny network-outbound (remote ip))'
if ! /usr/bin/sandbox-exec -p "$NOIP" /usr/bin/true >/dev/null 2>&1; then
  echo 'SKIP DNS claim (sandbox-exec refused here)'
elif ! "$PY" -I -c 'import socket; socket.getaddrinfo("example.com", 443)' >/dev/null 2>&1; then
  echo 'SKIP DNS claim (this machine resolves no public names right now)'
else
  expect 'a process with every IP socket denied still resolves a public name' /usr/bin/sandbox-exec -p "$NOIP" \
    "$PY" -I -c 'import socket; assert socket.getaddrinfo("example.com", 443, type=socket.SOCK_STREAM)'
  expect 'control: that same process cannot open an IP socket itself' /usr/bin/sandbox-exec -p "$NOIP" \
    "$PY" -I -c 'import socket, sys
try:
    socket.create_connection(("1.1.1.1", 443), timeout=3)
except PermissionError:
    sys.exit(0)
sys.exit(1)'
fi

echo "== token hygiene"
expect_not 'no script turns on xtrace' grep -nE '^[[:space:]]*set[[:space:]]+-[a-zA-Z]*x' "${SCRIPTS[@]}"
expect 'enter-claude-token reads with a hidden prompt' grep -Fq "IFS= read -s -r -p 'Claude token (hidden): ' TOKEN" "$HERE/enter-claude-token.sh"
TOKEN_PRINTS=$(grep -nE '(echo|printf|logger|log|say|die|run)[[:space:]].*(\$TOKEN\b|\$\{TOKEN|CLAUDE_CODE_OAUTH_TOKEN)' "${CHECKED[@]}" \
  | grep -Fv "printf '%s\\n' \"\$TOKEN\" > \"\$TMP\"" || true)
if [[ -z $TOKEN_PRINTS ]]; then ok 'no script prints or logs the token'; else bad "token may be printed: $TOKEN_PRINTS"; fi
expect_not 'no token on an env/exec/sudo command line' grep -nE '(env|exec|sudo)[[:space:]].*(TOKEN|CLAUDE_CODE_OAUTH_TOKEN)=' "${CHECKED[@]}"
expect_not 'no --token=VALUE or --token "$..." on argv' grep -nE -- '--token[= ]+["$]' "${CHECKED[@]}"
expect 'setup logs in with the board token on stdin' grep -Fq 'multica login --token < "$TOKEN_TMP"' "$SETUP"
OAUTH_LINES=$(grep -n 'CLAUDE_CODE_OAUTH_TOKEN' "$START_SRC" | grep -Ev "CLAUDE_CODE_OAUTH_TOKEN=''|IFS= read -r CLAUDE_CODE_OAUTH_TOKEN < \"\\\$TOKEN_FILE\"|export CLAUDE_CODE_OAUTH_TOKEN\$|\\[\\[ -z \\\$CLAUDE_CODE_OAUTH_TOKEN|^[0-9]+:#" || true)
if [[ -z $OAUTH_LINES ]]; then ok 'start step only reads, validates and exports the token'; else bad "unexpected token use in start step: $OAUTH_LINES"; fi
EXEC_BLOCK=$(sed -n '/^exec "\$PY" -I -c "\$DROP_PY"/,$p' "$START_SRC")
expect 'start step has the exec line' test -n "$EXEC_BLOCK"
expect_not 'exec argv of the daemon never contains the token' grep -q TOKEN <<< "$EXEC_BLOCK"
expect_not 'the proxy plist never names the token file or variable' grep -Eq '/usr/local/multica-research/etc|CLAUDE_CODE_OAUTH_TOKEN' "$PROXY_PLIST_SRC"
expect_not 'the refresh script never names the token file or variable' grep -Eq '/usr/local/multica-research/etc|TOKEN' "$REFRESH_SRC"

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
expect_not 'start step never kills the proxy account' grep -Eq 'pkill.*PROXY_U' "$START_SRC"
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
printf '%s' '{"runtimes": [{"provider": "claude", "status": "online", "daemon_id": "d-1", "id": "r-1"}]}' > "$WORK/rt1.json"
printf '%s' '[{"provider": "claude", "status": "online", "daemon_id": "d-1", "id": "r-1"}, {"provider": "claude", "status": "offline", "daemon_id": "d-2", "id": "r-2"}]' > "$WORK/rt2.json"
expect 'runtime summary: one runtime' test "$("$PY" -I -c "$RUNTIME_SUMMARY" "$WORK/rt1.json")" = '1 1 claude d-1 r-1'
expect 'runtime summary: a second daemon id shows' test "$("$PY" -I -c "$RUNTIME_SUMMARY" "$WORK/rt2.json")" = '2 1 claude d-1,d-2 r-1,r-2'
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
expect_not 'the refresh script never reloads /etc/pf.conf' grep -Fq '/etc/pf.conf' "$REFRESH_SRC"
expect 'pf boot job enables pf, then (only if that worked) loads only the research anchor' grep -Fq '/sbin/pfctl -E && /sbin/pfctl -a multica-research -f /etc/pf.anchors/multica-research' <<< "$BOOT_ARGS"
BOOT_CMD=$(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments:2' "$BOOT_PLIST_SRC" 2>/dev/null)
expect 'pf boot job: enable and anchor load chained with && before anything else' test \
  "${BOOT_CMD%% && exec *}" = '/sbin/pfctl -E && /sbin/pfctl -a multica-research -f /etc/pf.anchors/multica-research'
expect_not 'pf boot job never ignores a failed enable or anchor load (no ; before the refresh loop)' grep -Fq ';' <<< "${BOOT_CMD%% && exec *}"
expect 'pf boot job then execs the root-owned refresh script (self-address file, then the self table, every 60 s)' test \
  "${BOOT_CMD#* && exec }" = '/bin/bash /usr/local/multica-research/bin/pf-self-refresh.sh'
expect 'install.sh installs the refresh script where the boot job runs it' grep -Fxq 'SELF_REFRESH=$BIN/pf-self-refresh.sh' "$HERE/install.sh"
expect 'install.sh bin dir is /usr/local/multica-research/bin' test \
  "$(grep -Fx 'ROOT=/usr/local/multica-research' "$HERE/install.sh")|$(grep -Fx 'BIN=$ROOT/bin' "$HERE/install.sh")" = 'ROOT=/usr/local/multica-research|BIN=$ROOT/bin'
expect 'refresh script refreshes every 60 s' grep -Fxq 'SELF_INTERVAL=60' "$REFRESH_SRC"
expect 'refresh script runs its loop only when executed, not when sourced' grep -Fxq 'if [[ ${BASH_SOURCE[0]:-} == "$0" ]]; then main; fi' "$REFRESH_SRC"
expect 'refresh script loads the table from the file it wrote' grep -Fq '"$SELF_PFCTL" -q -a "$SELF_ANCHOR" -t "$SELF_TABLE" -T replace -f "$SELF_FILE"' "$REFRESH_SRC"
expect 'refresh script writes the file before loading the table' before 'if write_self_file; then' '-T replace -f "$SELF_FILE"' "$REFRESH_SRC"
expect 'refresh script falls back to pf self for the table' grep -Fq '"$SELF_PFCTL" -q -a "$SELF_ANCHOR" -t "$SELF_TABLE" -T replace self' "$REFRESH_SRC"
expect 'refresh script renames without following a symlink at the destination' grep -Fq '/bin/mv -fh "$tmp" "$SELF_FILE"' "$REFRESH_SRC"
SELFNV=$(/sbin/pfctl -nvv -a multica-research -t research_proxy_self -T replace self 2>/dev/null | awk '$1 == "127.0.0.1" || $1 == "::1" { print $1 }' | sort -u | tr '\n' ' ')
if [[ -n $SELFNV ]]; then
  expect 'pfctl expands self in the fallback refresh command (pfctl -n, no root)' test "$SELFNV" = '127.0.0.1 ::1 '
else
  echo 'SKIP pfctl -n parse of the self refresh (pfctl refused here)'
fi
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
  # The proxy account's rules and table reference inside the research anchor:
  # this boundary's own change, not drift.
  /usr/bin/awk '{ print } $0 == "### anchor multica-research rules" {
    print "pass in quick on lo0 inet proto tcp from any to 127.0.0.1 port = 18999 user = 503 flags S/SA keep state"
    print "block return out quick proto tcp from any to <research_proxy_private> user = 503"
    print "block return in quick proto tcp all user = 503"
    print "pass out quick proto tcp from any to any port = 443 user = 503 flags S/SA keep state" }' "$G/before" > "$G/proxy-in-research"
  # The same proxy pass anywhere else is drift.
  /usr/bin/awk '{ print } $0 == "### main rules" { print "pass out quick proto tcp from any to any port = 443 user = 503 flags S/SA keep state" }' "$G/before" > "$G/proxy-in-main"
  /usr/bin/awk '{ print } $0 == "### anchor agent rules" { print "pass out quick proto tcp from any to any port = 443 user = 503 flags S/SA keep state" }' "$G/before" > "$G/proxy-in-agent"
  # A child anchor under multica-research (this boundary never makes one).
  printf '%s\n' "${base[@]}" '### anchor multica-research/x rules' 'pass out quick all' '### anchor multica-research/x nat' > "$G/research-child"
  /usr/bin/awk '{ print } $0 == "anchor \"multica-research\" all" { print "anchor \"multica-research/x\" all" }' "$G/before" > "$G/research-child-ref"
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
  echo "compare-proxy-in-research $(ok_or_bad pf_compare "$G/before" "$G/proxy-in-research")"
  echo "compare-proxy-install $(ok_or_bad pf_compare "$G/pre-install" "$G/proxy-in-research")"
  echo "compare-proxy-in-main $(ok_or_bad pf_compare "$G/before" "$G/proxy-in-main")"
  echo "compare-proxy-in-agent $(ok_or_bad pf_compare "$G/before" "$G/proxy-in-agent")"
  echo "compare-research-child $(ok_or_bad pf_compare "$G/before" "$G/research-child")"
  echo "compare-research-child-ref $(ok_or_bad pf_compare "$G/before" "$G/research-child-ref")"
  pf_compare "$G/before" "$G/agent-lost" > "$G/agent-lost.report" 2>&1 || true
  pf_compare "$G/before" "$G/main-swapped" > "$G/main-swapped.report" 2>&1 || true
  # Fake pfctl: "-f" flips a state file; with DRIFT=1 the reload drops the agent anchor's rule.
  cat > "$G/fakepfctl" <<'FAKE'
#!/bin/bash
S=$PFG_STATE
[[ -n ${FAIL_ON:-} && ${FAIL_ON} == "$*" ]] && exit 1
case "$*" in
  "-sr") if [[ -n ${PFG_LIVE_RULES:-} ]]; then cat "$PFG_LIVE_RULES"; else echo 'anchor "agent" all'; fi ;;
  "-sn") if [[ -n ${PFG_LIVE_NAT:-} ]]; then cat "$PFG_LIVE_NAT"; fi ;;
  "-nvf "*) cat "$PFG_NV" ;;
  "-sA") printf '  agent\n  com.apple\n' ;;
  "-a agent -sA") printf '  agent/sub\n' ;;
  "-a com.apple -sA") printf '  250.ApplicationFirewall\n' ;;
  "-a agent/sub -sA"|"-a com.apple/250.ApplicationFirewall -sA") : ;;
  "-a agent -sr") if [[ -f $S/reloaded && ${DRIFT:-0} == 1 && ! -f $S/agent-reloaded ]]; then :; else echo 'block drop out quick user 501'; fi ;;
  "-a agent/sub -sr") echo 'pass out quick user 501' ;;
  "-a agent -sn"|"-a agent/sub -sn") : ;;
  "-a agent -sT") echo '   agent_tbl' ;;
  "-a agent -t agent_tbl -T show") printf '   10.9.9.9\n   !10.9.0.0/16\n' ;;
  "-a agent -f "*) [[ ${RELOAD_WORKS:-1} == 1 ]] || exit 1; cp "${@: -1}" "$S/agent-reloaded" ;;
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
  pf_guarded_reload "$G/r2" restored > "$G/r2.out" 2>&1 && r=PASS || r=FAIL
  echo "guard-drift $r $([[ -f $G/restored ]] && echo restored || echo kept)"
  grep -q '^pf drift: the anchor agent rules section changed' "$G/r2/pf-drift.txt" && echo 'drift-named PASS' || echo 'drift-named FAIL'
  # The live-only agent rule came back from its saved file, not from pf.conf.
  N=$(awk -F '\t' '$2 == "agent" { print $1 }' "$G/r2/pf-before.txt.load/index")
  grep -Fxq 'block drop out quick user 501' "$G/r2/pf-before.txt.load/$N.conf" && grep -Fxq 'table <agent_tbl> persist { 10.9.9.9, !10.9.0.0/16 }' "$G/r2/pf-before.txt.load/$N.conf" \
    && echo 'saved-loadable PASS' || echo 'saved-loadable FAIL'
  [[ -f $PFG_STATE/agent-reloaded ]] && cmp -s "$PFG_STATE/agent-reloaded" "$G/r2/pf-before.txt.load/$N.conf" && echo 'anchor-reloaded PASS' || echo 'anchor-reloaded FAIL'
  pf_compare "$G/r2/pf-before.txt" "$G/r2/pf-restored.txt" >/dev/null 2>&1 && echo 'restored-matches PASS' || echo 'restored-matches FAIL'
  rm -f "$PFG_STATE/reloaded" "$PFG_STATE/agent-reloaded" "$G/restored"; mkdir -p "$G/r3"
  RELOAD_WORKS=0 pf_guarded_reload "$G/r3" restored > "$G/r3.out" 2>&1 && r=PASS || r=FAIL
  echo "guard-drift-unrestorable $r"
  grep -q 'NOT fully restored' "$G/r3.out" && grep -q 'FAILED' "$G/r3.out" && echo 'unrestorable-reported PASS' || echo 'unrestorable-reported FAIL'
  unset DRIFT
  # Preflight: the live main ruleset against what pf.conf loads (pfctl -n
  # prints wildcard anchors as "/*"; dummynet rules are not in pfctl -sr).
  printf '%s\n' 'scrub-anchor "/*" all fragment reassemble' 'nat-anchor "/*" all' 'rdr-anchor "/*" all' 'anchor "/*" all' 'anchor "agent" all' 'dummynet-anchor "/*" all' > "$G/nv"
  printf '%s\n' 'scrub-anchor "com.apple/*" all fragment reassemble' 'anchor "com.apple/*" all' 'anchor "agent" all' > "$G/live-rules"
  printf '%s\n' 'nat-anchor "com.apple/*" all' 'rdr-anchor "com.apple/*" all' > "$G/live-nat"
  { cat "$G/live-rules"; echo 'pass in quick proto tcp from any to any port = 22'; } > "$G/live-extra"
  grep -v agent "$G/live-rules" > "$G/live-missing"
  awk 'NR == 2 { held = $0; next } NR == 3 { print; print held; next } { print }' "$G/live-rules" > "$G/live-swapped"
  { cat "$G/live-rules"; echo 'dummynet-anchor "com.apple/*" all'; } > "$G/live-dummynet"
  { cat "$G/live-nat"; echo 'nat on en0 from 10.0.0.0/8 to any -> (en0)'; } > "$G/live-nat-extra"
  for c in rules:live-rules:live-nat extra:live-extra:live-nat missing:live-missing:live-nat swapped:live-swapped:live-nat dummynet:live-dummynet:live-nat nat-extra:live-rules:live-nat-extra; do
    IFS=: read -r name lr ln <<< "$c"
    mkdir -p "$G/pre-$name"
    PFG_NV=$G/nv PFG_LIVE_RULES=$G/$lr PFG_LIVE_NAT=$G/$ln pf_main_matches_conf "$G/pre-$name" > "$G/pre-$name.out" 2>&1 && r=PASS || r=FAIL
    echo "preflight-$name $r"
  done
  grep -Fq 'added: pass in quick proto tcp from any to any port = 22' "$G/pre-extra.out" && echo 'preflight-names-live-only PASS' || echo 'preflight-names-live-only FAIL'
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
want_result 'pf_compare: the proxy rules inside the research anchor are not drift' 'compare-proxy-in-research PASS'
want_result 'pf_compare: installing the research anchor with the proxy rules is not drift' 'compare-proxy-install PASS'
want_result 'pf_compare: a proxy-account rule in the main ruleset is drift' 'compare-proxy-in-main FAIL'
want_result 'pf_compare: a proxy-account rule in another anchor is drift' 'compare-proxy-in-agent FAIL'
want_result 'pf_compare: a child anchor under multica-research is drift' 'compare-research-child FAIL'
want_result 'pf_compare: a main reference to a multica-research child anchor is drift' 'compare-research-child-ref FAIL'
expect 'pf_compare names the changed section in plain words' grep -Fxq 'pf drift: the main rules section changed (4 rules before, 4 after)' "$G/main-swapped.report"
expect 'pf_compare says the order changed' grep -Fq 'same rules, different order' "$G/main-swapped.report"
want_result 'guarded reload without drift succeeds, no restore, marker written' 'guard-clean PASS kept marked'
want_result 'snapshot covers nested anchors' 'snapshot-nested PASS'
want_result 'snapshot prefixes a bare child anchor name with its parent' 'snapshot-bare-child PASS'
want_result 'snapshot fails when an anchor listing fails' 'snapshot-listing-failure FAIL'
want_result 'guarded reload with drift fails (drift was seen) and restores' 'guard-drift FAIL restored'
want_result 'drift report names the anchor' 'drift-named PASS'
want_result 'snapshot saves each anchor live rules and tables as a loadable file' 'saved-loadable PASS'
want_result 'drift restore re-loads the drifted anchor from its saved file' 'anchor-reloaded PASS'
want_result 'after the anchor re-load every section matches the snapshot again' 'restored-matches PASS'
expect 'restore reports the re-loaded anchor and the verified result' grep -Fq 're-loaded anchor agent from its saved live rules' "$G/r2.out"
expect 'restore reports that everything matches again' grep -Fq 'restored: every section outside multica-research matches the snapshot again' "$G/r2.out"
want_result 'guarded reload still fails when an anchor cannot be re-loaded' 'guard-drift-unrestorable FAIL'
want_result 'an anchor that cannot be re-loaded is reported, with what still differs' 'unrestorable-reported PASS'
want_result 'preflight: live main ruleset equal to pf.conf (wildcard names, dummynet aside) passes' 'preflight-rules PASS'
want_result 'preflight: a live-only main rule refuses' 'preflight-extra FAIL'
want_result 'preflight: a main rule missing live refuses' 'preflight-missing FAIL'
want_result 'preflight: main rules in another order refuse' 'preflight-swapped FAIL'
want_result 'preflight: a live dummynet anchor line is not compared' 'preflight-dummynet PASS'
want_result 'preflight: a live-only NAT rule refuses' 'preflight-nat-extra FAIL'
want_result 'preflight names the live-only rule' 'preflight-names-live-only PASS'
expect 'install.sh runs the main-ruleset preflight before any change' before 'pf_main_matches_conf "$WORK"' 'mark install-started' "$HERE/install.sh"
expect 'install.sh restores anchors on pre-change drift too' grep -Fq 'pf_restore "$RECEIPT/pf-snapshot-pre-change.txt" "$RECEIPT" install_pf_restore' "$HERE/install.sh"
expect 'rollback.sh restores anchors on pre-change drift too' grep -Fq 'pf_restore "$RB/pf-snapshot-pre-change.txt" "$RB" rollback_pf_restore' "$HERE/rollback.sh"
expect 'rollback.sh runs the main-ruleset preflight before stopping any job' before 'pf_main_matches_conf "$RB"' 'launchctl bootout "system/$LABEL" 2>/dev/null' "$HERE/rollback.sh"

echo "== fix 3: preflight, error trap, incomplete-receipt rollback"
INSTALL=$HERE/install.sh
expect 'install calls preflight before any change' test "$(grep -n '^preflight$' "$INSTALL" | cut -d: -f1)" -lt "$(line_of 'mark install-started' "$INSTALL")"
expect 'preflight checks every shipped source file' grep -Fq 'SOURCES=(pf.anchor multica-research.sb multica-research-proxy.sb start-research-daemon.sh pf-self-refresh.sh "$LABEL.plist" "$BOOT_LABEL.plist" "$PROXY_LABEL.plist" pf-guard.sh proxy-listen.sh rollback.sh)' "$INSTALL"
for want in 'account $U missing' '$H must be owned by $U, mode 0700' 'Claude token file must exist' '/Library/LaunchDaemons, /etc/pf.anchors or /etc/pf.conf missing' 'current /etc/pf.conf does not parse' 'rendered start step does not parse' \
            'account $PU missing' 'must have its own primary group $PU' '$PROXY_LOG_DIR must be a directory $PU:$PU 0750' 'something already listens on TCP port $PROXY_PORT' 'pf self-test: FAIL (table)' \
            'pf-self-refresh.sh does not parse' '$PROXY_RUN is a symlink or not a directory'; do
  expect "preflight checks: $want" grep -Fq -- "$want" "$INSTALL"
done
for f in '"$PROXY_PY"' '"$PROXY_APP/research_proxy.py"' '"$PROXY_APP/open_web.py"' '"$PROXY_APP/egress_vendor/__init__.py"' '"$PROXY_APP/egress_vendor/tunnel_core.py"'; do
  expect "preflight requires root-owned, not writable: $f" grep -Fq -- "$f" <<< "$(sed -n '/^preflight() {$/,/^}$/p' "$INSTALL")"
done
expect 'error trap is set right after install-started' before 'mark install-started' 'trap on_install_failure ERR' "$INSTALL"
expect 'error trap is set before the first pf change' before 'trap on_install_failure ERR' 'run cp /etc/pf.conf "$PF_BACKUP"' "$INSTALL"
expect 'error trap undoes with rollback.sh on this receipt' grep -Fq 'bash "$HERE/rollback.sh" --receipt "$RECEIPT"' "$INSTALL"
expect 'trap is dropped only after install-complete' before 'mark install-complete' 'trap - ERR INT TERM; fi' "$INSTALL"
expect 'trap is dropped exactly once' test "$(grep -c 'trap - ERR INT TERM; fi' "$INSTALL")" -eq 1
for pair in 'mark anchor-file-written|run install -o root -g wheel -m 0644 "$WORK/pf.anchor" "$ANCHOR_FILE"' \
            'mark anchor-appended|cat >> /etc/pf.conf' \
            'mark boot-job-bootstrapped|run launchctl bootstrap system "$BOOT_PLIST"' \
            'mark proxy-job-bootstrapped|run launchctl bootstrap system "$PROXY_PLIST"' \
            'mark daemon-job-bootstrapped|run launchctl bootstrap system "$DAEMON_PLIST"' \
            'printf '"'"'%s\n'"'"' "$dest" >> "$RECEIPT/files-installed.txt"|install -o root -g wheel -m "$mode" "$src" "$dest"'; do
  expect "receipt records before the change: ${pair%%|*}" before "${pair%%|*}" "${pair#*|}" "$INSTALL"
done
expect 'the proxy is bootstrapped after the pf boot job' before 'run launchctl bootstrap system "$BOOT_PLIST"' 'run launchctl bootstrap system "$PROXY_PLIST"' "$INSTALL"
expect 'the proxy is bootstrapped before the research daemon' before 'run launchctl bootstrap system "$PROXY_PLIST"' 'run launchctl bootstrap system "$DAEMON_PLIST"' "$INSTALL"
expect 'install waits for the proxy to listen (loopback only, as its account) before the daemon' \
  before 'proxy_wait_listening "$PROXY_PORT" "$PROXY_UID" "$PROXY_LISTEN_WAIT"' 'mark daemon-job-bootstrapped' "$INSTALL"
expect 'proxy job re-checked not loaded right before its bootstrap' before 'require_not_loaded "$PROXY_LABEL"' 'mark proxy-job-bootstrapped' "$INSTALL"
expect 'install makes the self-address dir root:wheel 0755' grep -Fq 'run install -d -o root -g wheel -m 0755 "$PROXY_RUN"' "$INSTALL"
expect 'install installs the refresh script root-owned 0755' grep -Fq 'install_file "$HERE/pf-self-refresh.sh" "$SELF_REFRESH" 0755' "$INSTALL"
expect 'install makes the self-address dir before bootstrapping the pf boot job' before 'run install -d -o root -g wheel -m 0755 "$PROXY_RUN"' 'run launchctl bootstrap system "$BOOT_PLIST"' "$INSTALL"
expect 'install installs the refresh script before bootstrapping the pf boot job' before 'install_file "$HERE/pf-self-refresh.sh" "$SELF_REFRESH" 0755' 'run launchctl bootstrap system "$BOOT_PLIST"' "$INSTALL"
expect 'install notes the boot job start time before its bootstrap (an older file does not count)' before 'BOOT_STARTED=$(date +%s)' 'run launchctl bootstrap system "$BOOT_PLIST"' "$INSTALL"
expect 'install waits for a fresh self-address file before the proxy' \
  before 'self_addrs_wait "$SELF_ADDRS" "$BOOT_STARTED" "$SELF_ADDRS_WAIT"' 'mark proxy-job-bootstrapped' "$INSTALL"
expect 'install waits at most 30 s for the self-address file' grep -Fxq 'SELF_ADDRS_WAIT=30' "$INSTALL"
expect 'install keeps a copy of the first self-address file in the receipt' grep -Fq 'cp -p "$SELF_ADDRS" "$RECEIPT/self-addrs.txt"' "$INSTALL"
for want in 'confirm_service_loaded "$BOOT_LABEL" || fail_install' 'confirm_service_loaded "$LABEL" || fail_install' 'multica-research-rules-final.txt' 'main ruleset does not reference the multica-research anchor' \
            'confirm_service_loaded "$PROXY_LABEL" || fail_install' 'proxy_listen_state "$PROXY_PORT" "$PROXY_UID"' "the proxy job's process does not run as \$PU" 'multica-research-table-final.txt' \
            'self_addrs_state "$SELF_ADDRS" "$BOOT_STARTED"'; do
  expect "verified before install-complete: $want" before "$want" 'mark install-complete' "$INSTALL"
done
expect 'install verifies the private table after the reload' grep -Fq 'verify_pf_table "$RECEIPT/multica-research-table.txt"' "$INSTALL"
DRYOUT=$(bash "$INSTALL" --dry-run --proxy-port 18999 2>&1)
expect 'install --dry-run runs preflight' grep -Eq '^preflight: (PASS|FAIL)' <<< "$DRYOUT"
if grep -q '^preflight: FAIL' <<< "$DRYOUT"; then
  expect_not 'a failed preflight changes nothing (no receipt step reached)' grep -Fq 'install-started' <<< "$DRYOUT"
else
  expect 'install --dry-run reaches install-started only after preflight PASS' test "$(grep -n '^preflight: PASS' <<< "$DRYOUT" | cut -d: -f1)" -lt "$(grep -n 'install-started' <<< "$DRYOUT" | head -n 1 | cut -d: -f1)"
fi
expect 'preflight refuses while any research job is loaded (boot job, proxy, daemon)' grep -Fq 'for f in "$BOOT_LABEL" "$PROXY_LABEL" "$LABEL"; do' "$INSTALL"
expect 'preflight refuses while either research job is loaded' grep -Fq 'preflight_fail "system/$f is loaded; run' "$INSTALL"
expect 'the loaded-job refusal is in preflight (before any receipt)' before 'preflight_fail "system/$f is loaded; run' 'run install -d -o root -g wheel -m 0700 "$RECEIPT"' "$INSTALL"
expect_not 'install never boots out a job' grep -Eq '^[^#]*launchctl bootout' "$INSTALL"
expect_not 'install has no booted-out markers' grep -Fq 'booted-out' "$INSTALL"
expect 'boot job re-checked not loaded right before its bootstrap' before 'require_not_loaded "$BOOT_LABEL"' 'mark boot-job-bootstrapped' "$INSTALL"
expect 'daemon job re-checked not loaded right before its bootstrap' before 'require_not_loaded "$LABEL"' 'mark daemon-job-bootstrapped' "$INSTALL"
expect 'install creates the proxy launchd log owned by the proxy account inside the root-owned log dir' grep -Fq 'install -o $PU -g $PU -m 0640 /dev/null "$PROXY_OUT_LOG"' "$INSTALL"
expect 'README tells the operator to roll back before a reinstall' grep -Fq 'refuses to run while any research job is' "$HERE/README.md"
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
expect_not 'incomplete, nothing recorded: the self-address file is left alone' grep -Fq "rm -f $SELF_ADDRS_PATH" <<< "$OUT"
for m in install-started anchor-file-written anchor-appended pf-reload-started boot-job-bootstrapped; do : > "$R/full/$m"; done
printf '%s\n' /usr/local/multica-research/multica-research.sb /usr/local/multica-research/bin/start-research-daemon.sh /etc/passwd \
  /Library/LaunchDaemons/com.markhomer.multica-research-proxy.plist /usr/local/multica-research/bin/pf-self-refresh.sh > "$R/full/files-installed.txt"
: > "$R/full/prev.multica-research.sb"
printf 'pf enabled\nToken : 18446744073709551\n' > "$R/full/pf-enable-token.txt"
OUT=$(rb_dry "$R/full")
expect 'incomplete: boots out only the job this attempt bootstrapped' grep -Fq 'bootout system/com.markhomer.pf-multica-research (this attempt' <<< "$OUT"
expect 'incomplete: removes the self-address file with the pf boot job' grep -Fq "rm -f $SELF_ADDRS_PATH" <<< "$OUT"
expect 'incomplete: removes the self-address file after booting out the pf boot job' test \
  "$(grep -n 'bootout system/com.markhomer.pf-multica-research' <<< "$OUT" | head -n 1 | cut -d: -f1)" -lt "$(grep -nF "rm -f $SELF_ADDRS_PATH" <<< "$OUT" | head -n 1 | cut -d: -f1)"
expect_not 'incomplete: leaves the daemon job alone when not recorded' grep -Fq 'bootout system/com.markhomer.multica-research-daemon' <<< "$OUT"
expect_not 'incomplete: leaves the proxy job alone when not recorded' grep -Fq 'bootout system/com.markhomer.multica-research-proxy' <<< "$OUT"
expect 'incomplete: restores a replaced file' grep -Fq "cp -p $R/full/prev.multica-research.sb /usr/local/multica-research/multica-research.sb" <<< "$OUT"
expect 'incomplete: removes a file it added' grep -Fq 'rm -f /usr/local/multica-research/bin/start-research-daemon.sh' <<< "$OUT"
expect 'incomplete: removes the refresh script it added' grep -Fq 'rm -f /usr/local/multica-research/bin/pf-self-refresh.sh' <<< "$OUT"
expect 'incomplete: removes the proxy plist it added' grep -Fq 'rm -f /Library/LaunchDaemons/com.markhomer.multica-research-proxy.plist' <<< "$OUT"
expect 'incomplete: runs the live-main-ruleset preflight when it will reload' grep -Fq 'pf preflight: the live main ruleset' <<< "$OUT"
expect 'incomplete: ignores a path it never installs' grep -Fq 'ignoring unexpected path in files-installed.txt: /etc/passwd' <<< "$OUT"
expect_not 'incomplete: never removes an unexpected path' grep -Fq 'rm -f /etc/passwd' <<< "$OUT"
expect 'incomplete: removes its pf.conf stanza' grep -Fq 'remove the four multica-research lines' <<< "$OUT"
expect 'incomplete: removes the anchor file it wrote' grep -Fq 'rm -f /etc/pf.anchors/multica-research' <<< "$OUT"
expect 'incomplete: reloads pf through the guard' grep -Fq 'guarded reload:' <<< "$OUT"
expect 'incomplete: flushes the anchor tables too' grep -Fq 'pfctl -a multica-research -F Tables' <<< "$OUT"
expect 'incomplete: releases its pf enable reference' grep -Fq 'pfctl -X 18446744073709551' <<< "$OUT"
mkdir -p "$R/proxy"
for m in install-started boot-job-bootstrapped proxy-job-bootstrapped; do : > "$R/proxy/$m"; done
OUT=$(rb_dry "$R/proxy")
expect 'incomplete: boots out the proxy job this attempt bootstrapped' grep -Fq 'bootout system/com.markhomer.multica-research-proxy (this attempt' <<< "$OUT"
expect 'incomplete: says the proxy was stopped' grep -Fq 'research proxy: stopped' <<< "$OUT"
: > "$R/restored/install-started"; : > "$R/restored/anchor-appended"; : > "$R/restored/pf-reload-started"; : > "$R/restored/pf-restored"
OUT=$(rb_dry "$R/restored")
expect 'incomplete: no second pf change after install restored pf' grep -Fq 'no pf change here' <<< "$OUT"
expect_not 'incomplete: no main-ruleset preflight when nothing reloads' grep -Fq 'pf preflight:' <<< "$OUT"
expect_not 'incomplete: no reload after install restored pf' grep -Fq 'guarded reload:' <<< "$OUT"
: > "$R/complete/install-started"; : > "$R/complete/install-complete"; : > "$R/complete/anchor-appended"; : > "$R/complete/anchor-file-written"
OUT=$(rb_dry "$R/complete")
expect 'complete receipt: full rollback mode' grep -Fq 'rollback mode: complete' <<< "$OUT"
expect 'complete receipt: reloads pf through the guard' grep -Fq 'guarded reload:' <<< "$OUT"
expect 'complete: checks the anchor file is still what the install wrote' grep -Fq "cmp /etc/pf.anchors/multica-research $R/complete/pf.anchor.rendered" <<< "$OUT"
expect 'complete: removes an anchor file the install created' grep -Fq 'rm -f /etc/pf.anchors/multica-research' <<< "$OUT"
expect 'complete: boots out the proxy job' grep -Fq 'bootout system/com.markhomer.multica-research-proxy' <<< "$OUT"
expect 'complete: removes the proxy plist and its profile' grep -Fq 'rm -f /Library/LaunchDaemons/com.markhomer.multica-research-proxy.plist /usr/local/multica-research-proxy/multica-research-proxy.sb' <<< "$OUT"
expect 'complete: removes the pf boot plist, the refresh script and the self-address file' grep -Fq \
  "rm -f /Library/LaunchDaemons/com.markhomer.pf-multica-research.plist /usr/local/multica-research/bin/pf-self-refresh.sh $SELF_ADDRS_PATH" <<< "$OUT"
expect 'complete: runs the live-main-ruleset preflight before any change' grep -Fq 'pf preflight: the live main ruleset' <<< "$OUT"
expect 'complete: the preflight comes before stopping any job' test \
  "$(grep -n 'pf preflight: the live main ruleset' <<< "$OUT" | cut -d: -f1)" -lt "$(grep -n 'bootout system/com.markhomer.multica-research-daemon' <<< "$OUT" | cut -d: -f1)"
expect 'complete: stops the daemon before the proxy' test \
  "$(grep -n 'bootout system/com.markhomer.multica-research-daemon' <<< "$OUT" | cut -d: -f1)" -lt "$(grep -n 'bootout system/com.markhomer.multica-research-proxy' <<< "$OUT" | cut -d: -f1)"
mkdir -p "$R/complete-prior"
for m in install-started install-complete anchor-appended anchor-file-written anchor-before; do : > "$R/complete-prior/$m"; done
OUT=$(rb_dry "$R/complete-prior")
expect 'complete: puts back a pre-existing anchor file' grep -Fq "install -o root -g wheel -m 0644 $R/complete-prior/anchor-before /etc/pf.anchors/multica-research" <<< "$OUT"
expect_not 'complete: never deletes a pre-existing anchor file' grep -Fq 'rm -f /etc/pf.anchors/multica-research' <<< "$OUT"
expect 'complete: the anchor check runs before any change' before 'cmp -s "$ANCHOR_FILE" "$RECEIPT/pf.anchor.rendered"' '  # Stop the daemon first, then the proxy (with the agent stopped nothing' "$RB_SRC"
expect 'complete: a changed anchor file stops rollback before any change' grep -Fq 'rollback stopped before any change: $ANCHOR_FILE is not the file this install wrote' "$RB_SRC"
expect 'default receipt skips rolled-back installs' grep -Fq '! -f $candidate/rolled-back' "$RB_SRC"
expect_not 'rollback never deletes an account or the proxy program' grep -Eq '^[^#]*(dscl|sysadminctl|rm -rf? [^ ]*multica-research-proxy)' "$RB_SRC"
expect_not 'rollback never removes the self-address dir' grep -Eq '^[^#]*(rmdir|rm -r)[^#]*run' "$RB_SRC"

echo "== boot order: start step waits for the pf wall"
expect 'gate wait is bounded by fixed constants' grep -Fxq 'PF_WAIT_SECONDS=60' "$START_SRC"
expect 'gate polls on a fixed interval' grep -Fxq 'PF_POLL_SECONDS=2' "$START_SRC"
expect 'gate uses the fixed pfctl path' grep -Fxq 'PFCTL=/sbin/pfctl' "$START_SRC"
expect 'pfctl and id are in the root-only check' grep -Fq '/usr/bin/pkill /usr/bin/id "$PFCTL"; do' "$START_SRC"
expect 'gate runs after the process sweep' before '/usr/bin/pkill -KILL -u "$U"' 'until pf_wall_ready "$RESEARCH_UID" "$PROXY_UID"; do' "$START_SRC"
expect 'gate runs before the token is read' before 'until pf_wall_ready "$RESEARCH_UID" "$PROXY_UID"; do' 'IFS= read -r CLAUDE_CODE_OAUTH_TOKEN' "$START_SRC"
expect 'gate runs before the daemon exec' before 'until pf_wall_ready "$RESEARCH_UID" "$PROXY_UID"; do' 'exec "$PY" -I -c "$DROP_PY"' "$START_SRC"
expect 'gate checks pf is enabled' grep -Fq '"$PFCTL" -s info' "$START_SRC"
expect 'gate checks the main ruleset reference' grep -Fq '"$PFCTL" -sr 2>/dev/null' "$START_SRC"
expect 'gate checks the research anchor rules' grep -Fq '"$PFCTL" -a "$PF_ANCHOR" -sr' "$START_SRC"
expect 'gate checks the private table' grep -Fq '"$PFCTL" -a "$PF_ANCHOR" -t "$PF_TABLE" -T show' "$START_SRC"
expect 'gate requires the exact slot sequence' grep -Fxq "PF_SLOTS='research-8080 research-proxy research-block-tcp research-block-udp proxy-listener proxy-self-block proxy-private-block proxy-block-in-tcp proxy-block-in-udp proxy-443 proxy-block-tcp proxy-block-udp'" "$START_SRC"
expect 'gate refuses with one plain line and a non-zero exit' grep -Fq 'die "pf wall not ready after ${PF_WAIT_SECONDS}s (pf enabled: $PF_ENABLED;' "$START_SRC"
expect 'gate log line names the private table' grep -Fq 'private table as expected: $PF_NETS;' "$START_SRC"
expect 'gate log line names the self table' grep -Fq 'self table loaded: $PF_SELF)"' "$START_SRC"
expect 'gate checks the self table' grep -Fq '"$PFCTL" -a "$PF_ANCHOR" -t "$PF_SELF_TABLE" -T show' "$START_SRC"
expect 'gate refuses when the proxy account is missing' grep -Fq 'PROXY_UID=$(/usr/bin/id -u "$PROXY_U") || die' "$START_SRC"
expect 'proof checks the installed start step has the gate' grep -Fq "grep -Fxq 'PF_WAIT_SECONDS=60' \"\$START\"" "$PROOF"
expect 'proof checks the last start found the wall ready' grep -Fq 'last daemon start found the pf wall ready' "$PROOF"
POB=$(sed -n '/^## pf at boot$/,/^## /p' "$README")
for want in '60 seconds' 'runner-offline Desk card' '30 minutes' 'KeepAlive' 'private table as expected' 'pf-self-refresh.sh' '-T replace -f' 'pf-boot.log' '300 s'; do
  expect "README pf at boot names: $want" grep -Fq -- "$want" <<< "$POB"
done
P1='pass out quick inet proto tcp from any to 127.0.0.1 port = 8080 user = 502 flags S/SA keep state'
P2='pass out quick inet proto tcp from any to 127.0.0.1 port = 18999 user = 502 flags S/SA keep state'
B1='block return out quick proto tcp all user = 502'
B2='block return out quick proto udp all user = 502'
X1='pass in quick on lo0 inet proto tcp from any to 127.0.0.1 port = 18999 user = 503 flags S/SA keep state'
XS='block return out quick proto tcp from any to <research_proxy_self> user = 503'
X2='block return out quick proto tcp from any to <research_proxy_private> user = 503'
XI1='block return in quick proto tcp all user = 503'
XI2='block return in quick proto udp all user = 503'
X3='pass out quick proto tcp from any to any port = 443 user = 503 flags S/SA keep state'
X4='block return out quick proto tcp all user = 503'
X5='block return out quick proto udp all user = 503'
RESEARCH4="$P1"$'\n'"$P2"$'\n'"$B1"$'\n'"$B2"
# lines X...: the proxy account's rules, joined in the given order
proxy_rules() { local IFS=$'\n'; echo "$*"; }
PROXY8=$(proxy_rules "$X1" "$XS" "$X2" "$XI1" "$XI2" "$X3" "$X4" "$X5")
GOOD="$RESEARCH4"$'\n'"$PROXY8"
gate_expect() { local name=$1 want=$2; shift 2; expect "gate: $name -> $want" test "$(gate_case "$name" "$@")" = "$want"; }
gate_proxy() { local name=$1; shift; gate_expect "$name" 'NOTREADY yes yes no yes yes' "$ON" "$MAINREF" "$RESEARCH4"$'\n'"$(proxy_rules "$@")"; }
gate_expect ready 'READY yes yes yes yes yes' "$ON" "$MAINREF" "$GOOD"
gate_expect pf-disabled 'NOTREADY no yes yes yes yes' "$OFF" "$MAINREF" "$GOOD"
gate_expect no-reference 'NOTREADY yes no yes yes yes' "$ON" 'anchor "com.apple/*" all' "$GOOD"
gate_expect child-reference-only 'NOTREADY yes no yes yes yes' "$ON" 'anchor "multica-research/x" all' "$GOOD"
gate_expect anchor-unreadable 'NOTREADY yes yes no yes yes' "$ON" "$MAINREF" NOFILE
gate_expect anchor-empty 'NOTREADY yes yes no yes yes' "$ON" "$MAINREF" ''
gate_expect extra-rule 'NOTREADY yes yes no yes yes' "$ON" "$MAINREF" "$GOOD"$'\npass out quick all'
gate_expect duplicate-rule 'NOTREADY yes yes no yes yes' "$ON" "$MAINREF" "$GOOD"$'\n'"$B2"
gate_expect missing-udp-block 'NOTREADY yes yes no yes yes' "$ON" "$MAINREF" "$P1"$'\n'"$P2"$'\n'"$B1"$'\n'"$PROXY8"
gate_expect wrong-proxy-port 'NOTREADY yes yes no yes yes' "$ON" "$MAINREF" "$P1"$'\n'"${P2/18999/18998}"$'\n'"$B1"$'\n'"$B2"$'\n'"$PROXY8"
gate_expect other-uid 'NOTREADY yes yes no yes yes' "$ON" "$MAINREF" "${GOOD//= 502/= 501}"
gate_expect pass-other-host 'NOTREADY yes yes no yes yes' "$ON" "$MAINREF" "${P1/127.0.0.1/10.0.0.1}"$'\n'"$P2"$'\n'"$B1"$'\n'"$B2"$'\n'"$PROXY8"
gate_expect research-only 'NOTREADY yes yes no yes yes' "$ON" "$MAINREF" "$RESEARCH4"
gate_proxy proxy-443-before-private "$X1" "$XS" "$X3" "$X2" "$XI1" "$XI2" "$X4" "$X5"
gate_expect proxy-rules-first 'NOTREADY yes yes no yes yes' "$ON" "$MAINREF" "$PROXY8"$'\n'"$RESEARCH4"
gate_expect proxy-other-uid 'NOTREADY yes yes no yes yes' "$ON" "$MAINREF" "$RESEARCH4"$'\n'"${PROXY8//= 503/= 504}"
gate_expect proxy-as-research-uid 'NOTREADY yes yes no yes yes' "$ON" "$MAINREF" "$RESEARCH4"$'\n'"${PROXY8//= 503/= 502}"
gate_proxy proxy-pass-port-80 "$X1" "$XS" "$X2" "$XI1" "$XI2" "${X3/= 443/= 80}" "$X4" "$X5"
gate_proxy proxy-listener-other-port "${X1/18999/18998}" "$XS" "$X2" "$XI1" "$XI2" "$X3" "$X4" "$X5"
gate_proxy proxy-private-other-table "$X1" "$XS" "${X2/research_proxy_private/other_table}" "$XI1" "$XI2" "$X3" "$X4" "$X5"
gate_expect table-unreadable 'NOTREADY yes yes yes no yes' "$ON" "$MAINREF" "$GOOD" NOFILE
gate_expect table-empty 'NOTREADY yes yes yes no yes' "$ON" "$MAINREF" "$GOOD" ''
gate_expect table-extra 'NOTREADY yes yes yes no yes' "$ON" "$MAINREF" "$GOOD" "$GOODTABLE"$'\n   8.8.8.8'
gate_expect table-short 'NOTREADY yes yes yes no yes' "$ON" "$MAINREF" "$GOOD" "$(grep -v fe80 <<< "$GOODTABLE")"

gate_proxy proxy-no-self-block "$X1" "$X2" "$XI1" "$XI2" "$X3" "$X4" "$X5"
gate_proxy proxy-self-after-443 "$X1" "$X2" "$XI1" "$XI2" "$X3" "$XS" "$X4" "$X5"
gate_proxy proxy-self-other-uid "$X1" "${XS/= 503/= 504}" "$X2" "$XI1" "$XI2" "$X3" "$X4" "$X5"
gate_proxy proxy-no-inbound-block "$X1" "$XS" "$X2" "$X3" "$X4" "$X5"
gate_proxy proxy-inbound-tcp-only "$X1" "$XS" "$X2" "$XI1" "$X3" "$X4" "$X5"
gate_proxy proxy-inbound-other-uid "$X1" "$XS" "$X2" "${XI1/= 503/= 504}" "${XI2/= 503/= 504}" "$X3" "$X4" "$X5"
gate_proxy proxy-inbound-before-listener "$XI1" "$XI2" "$X1" "$XS" "$X2" "$X3" "$X4" "$X5"
gate_proxy proxy-inbound-after-443 "$X1" "$XS" "$X2" "$X3" "$XI1" "$XI2" "$X4" "$X5"
gate_expect self-table-unreadable 'NOTREADY yes yes yes yes no' "$ON" "$MAINREF" "$GOOD" "$GOODTABLE" NOFILE
gate_expect self-table-empty 'NOTREADY yes yes yes yes no' "$ON" "$MAINREF" "$GOOD" "$GOODTABLE" ''
gate_expect self-table-no-loopback 'NOTREADY yes yes yes yes no' "$ON" "$MAINREF" "$GOOD" "$GOODTABLE" "$(grep -Ev '127.0.0.1|::1$' <<< "$GOODSELF")"
gate_expect self-table-only-loopback 'READY yes yes yes yes yes' "$ON" "$MAINREF" "$GOOD" "$GOODTABLE" $'   127.0.0.1\n   ::1'

echo "== proxy listener check (fake lsof)"
LS=$WORK/lsof
mkdir -p "$LS"
cat > "$LS/lsof" <<'FAKE'
#!/bin/bash
[[ "$*" == "-nP -iTCP:18999 -sTCP:LISTEN -Fun" ]] || exit 2
[[ -f $LSOF_FIXTURE ]] || exit 1
cat "$LSOF_FIXTURE"
FAKE
chmod +x "$LS/lsof"
printf 'p100\nu503\nf5\nn127.0.0.1:18999\n' > "$LS/ok"
printf 'p100\nu503\nf5\nn127.0.0.1:18999\np101\nu503\nf6\nn127.0.0.1:18999\n' > "$LS/ok2"
printf 'p100\nu503\nf5\nn*:18999\n' > "$LS/wildcard"
printf 'p100\nu502\nf5\nn127.0.0.1:18999\n' > "$LS/otheruid"
printf 'p100\nu503\nf5\nn127.0.0.1:18999\nf6\nn[::1]:18999\n' > "$LS/v6too"
printf 'p100\nu503\nf5\nn192.168.1.5:18999\n' > "$LS/lan"
listen_state() {
  ( source "$HERE/proxy-listen.sh"; PROXY_LSOF=$LS/lsof; LSOF_FIXTURE=$LS/$1 proxy_listen_state 18999 503 ) 2>/dev/null | cut -d: -f1
}
while read -r name want; do
  expect "listener $name -> $want" test "$(listen_state "$name")" = "$want"
done <<'CASES'
ok ok
ok2 ok
missing none
wildcard wrong
otheruid wrong
v6too wrong
lan wrong
CASES
expect 'listener wait gives up after its limit' test "$( ( source "$HERE/proxy-listen.sh"; PROXY_LSOF=$LS/lsof; LSOF_FIXTURE=$LS/missing proxy_wait_listening 18999 503 0 ) 2>/dev/null)" = none
expect 'proxy-listen.sh uses the fixed lsof path' grep -Fxq 'PROXY_LSOF=/usr/sbin/lsof' "$HERE/proxy-listen.sh"

echo "== self-address file check (fixtures)"
# proxy-listen.sh's self_addrs_state, as install and the proof run it, with
# the owner set to the current user (the real one is root:wheel).
expect 'proxy-listen.sh requires the self-address file to be root:wheel' grep -Fxq 'PROXY_SELF_OWNER=root:wheel' "$HERE/proxy-listen.sh"
expect "proxy-listen.sh uses the proxy's 300 s age limit" grep -Fxq 'PROXY_SELF_MAX_AGE=300' "$HERE/proxy-listen.sh"
SA=$WORK/selfaddrs
mkdir -p "$SA"
NOW=$(date +%s)
sa_fixture() {
  # name written|none [address...]
  local name=$1 written=$2; shift 2
  { if [[ $written != none ]]; then printf '# written %s\n' "$written"; fi
    if [[ $# -gt 0 ]]; then printf '%s\n' "$@"; fi; } > "$SA/$name"
  chmod 644 "$SA/$name"
}
sa_fixture ok "$NOW" 127.0.0.1 ::1 192.0.2.5 2001:db8::5
sa_fixture onlyloop "$NOW" 127.0.0.1 ::1
sa_fixture stale "$((NOW - 400))" 127.0.0.1 ::1 192.0.2.5
sa_fixture future "$((NOW + 120))" 127.0.0.1 ::1 192.0.2.5
sa_fixture older "$((NOW - 20))" 127.0.0.1 ::1 192.0.2.5
sa_fixture hostname "$NOW" 127.0.0.1 ::1 example.com
sa_fixture noloop "$NOW" 192.0.2.5
sa_fixture headeronly "$NOW"
sa_fixture empty none
sa_fixture mode600 "$NOW" 127.0.0.1 ::1; chmod 600 "$SA/mode600"
sa_fixture mode666 "$NOW" 127.0.0.1 ::1; chmod 666 "$SA/mode666"
printf 'written %s\n127.0.0.1\n::1\n' "$NOW" > "$SA/badfirst"; chmod 644 "$SA/badfirst"
printf '127.0.0.1\n::1\n# written %s\n' "$NOW" > "$SA/headerlast"; chmod 644 "$SA/headerlast"
ln -s "$SA/ok" "$SA/link"
mkdir "$SA/dir"
sa_state() { ( source "$HERE/proxy-listen.sh"; PROXY_SELF_OWNER="$(id -un):$(id -gn)"; self_addrs_state "$SA/$1" "${2:-0}" ) 2>/dev/null; }
sa_case() {
  # name not_before want_rc want_text
  local out rc=0
  out=$(sa_state "$1" "$2") || rc=$?
  [[ $rc == "$3" && $out == *"$4"* ]]
}
while IFS='|' read -r name nb rc want; do
  expect "self-address file $name (not before ${nb}) -> $want" sa_case "$name" "$nb" "$rc" "$want"
done <<CASES
ok|0|0|ok
ok|$((NOW - 5))|0|ok
onlyloop|0|0|ok
older|0|0|ok
older|$NOW|1|written before
stale|0|1|stale
future|0|1|written in the future
hostname|0|1|line 4 is not one IP address
noloop|0|1|lacks 127.0.0.1 or ::1
headeronly|0|1|lacks 127.0.0.1 or ::1
empty|0|1|empty
badfirst|0|1|first line is not
headerlast|0|1|first line is not
mode600|0|1|owner and mode are
mode666|0|1|owner and mode are
link|0|1|a symlink
missing|0|1|missing
dir|0|1|not a regular file
CASES
expect 'self-address file ok: counts 4 addresses, 2 non-loopback' test "$(sa_state ok 0 | cut -d' ' -f3-)" = '4 2'
expect 'self-address file with only the loopback pair: 0 non-loopback (the proof requires at least one)' test "$(sa_state onlyloop 0 | cut -d' ' -f4)" = 0
expect 'self-address wait gives up after its limit' test \
  "$( ( source "$HERE/proxy-listen.sh"; PROXY_SELF_OWNER="$(id -un):$(id -gn)"; self_addrs_wait "$SA/missing" 0 0 ) 2>/dev/null)" = missing
expect 'self-address wait returns at once for a fresh file' /bin/sh -c \
  "( . '$HERE/proxy-listen.sh'; PROXY_SELF_OWNER='$(id -un):$(id -gn)'; self_addrs_wait '$SA/ok' 0 0 ) | grep -q '^ok '"

echo "== pf boot job: self-address refresh (fake ifconfig and pfctl)"
SR=$WORK/selfref
mkdir -p "$SR/bin" "$SR/run" "$SR/elsewhere"
chmod 755 "$SR/run"
cat > "$SR/bin/ifconfig" <<'FAKE'
#!/bin/bash
[[ ${IFCONFIG_FAILS:-0} == 1 ]] && exit 1
cat <<'OUT'
lo0: flags=8049<UP,LOOPBACK,RUNNING,MULTICAST> mtu 16384
	inet 127.0.0.1 netmask 0xff000000
	inet6 ::1 prefixlen 128
	inet6 fe80::1%lo0 prefixlen 64 scopeid 0x1
en0: flags=8863<UP,BROADCAST,SMART,RUNNING,SIMPLEX,MULTICAST> mtu 1500
	ether aa:bb:cc:dd:ee:ff
	inet6 FE80::AAAA:BBBB%en0 prefixlen 64 secured scopeid 0xb
	inet 192.168.5.10 netmask 0xffffff00 broadcast 192.168.5.255
	inet6 2001:db8::5 prefixlen 64 autoconf secured
	inet 1.2.3.4.5 netmask 0xffffff00
	inet6 not-an-address prefixlen 64
	inet evil.example.com netmask 0xffffff00
utun3: flags=8051<UP,POINTOPOINT,RUNNING,MULTICAST> mtu 1280
	inet 100.101.102.103 --> 100.101.102.103 netmask 0xffffffff
	inet6 fd7a:115c:a1e0::1 prefixlen 48
OUT
FAKE
cat > "$SR/bin/pfctl" <<'FAKE'
#!/bin/bash
printf '%s\n' "$*" >> "$SR_LOG"
if [[ " $* " == *" -T replace -f "* ]]; then
  [[ ${PFCTL_FILE_FAILS:-0} == 1 ]] && { echo 'pfctl: Table does not exist.' >&2; exit 1; }
  cp "${@: -1}" "$SR_TABLE"
fi
exit 0
FAKE
chmod +x "$SR/bin/ifconfig" "$SR/bin/pfctl"
export SR_LOG=$SR/pfctl.log SR_TABLE=$SR/table-loaded
SR_EXPECT=$(printf '%s\n' 100.101.102.103 127.0.0.1 192.168.5.10 2001:db8::5 ::1 fd7a:115c:a1e0::1 fe80::1 fe80::aaaa:bbbb | LC_ALL=C sort)
SR_FILE=$SR/run/self-addrs.txt
SR_SELF_CALL='-q -a multica-research -t research_proxy_self -T replace self'
sr_run() {
  # dir [owner]: one refresh_once of the sourced script against the fakes;
  # prints "rc=<n> why=<reason>"
  ( source "$REFRESH_SRC"
    SELF_IFCONFIG=$SR/bin/ifconfig; SELF_PFCTL=$SR/bin/pfctl
    SELF_RUN_DIR=$1; SELF_FILE=$1/self-addrs.txt
    SELF_OWNER=${2:-$(id -un)}; SELF_GROUP=$(id -gn)
    refresh_once; echo "rc=$? why=$SELF_WHY" ) 2>/dev/null
}
: > "$SR_LOG"
SR_BEFORE=$(date +%s)
SR_OUT=$(sr_run "$SR/run")
SR_AFTER=$(date +%s)
expect 'refresh: writes the file and loads the table from it' test "$SR_OUT" = 'rc=0 why='
expect 'refresh: first line is "# written <epoch>", taken at the refresh' /usr/bin/awk -v b="$SR_BEFORE" -v a="$SR_AFTER" \
  'NR == 1 { ok = ($0 ~ /^# written [0-9]+$/ && $3 >= b && $3 <= a) } END { exit !ok }' "$SR_FILE"
expect 'refresh: lists exactly the numeric interface addresses (scope dropped, lower case, loopback pair, junk ignored)' test \
  "$(tail -n +2 "$SR_FILE" | LC_ALL=C sort)" = "$SR_EXPECT"
expect 'refresh: the file is a regular file, 0644, owned as told' test "$(stat -f '%HT %Lp %Su:%Sg' "$SR_FILE")" = "Regular File 644 $(id -un):$(id -gn)"
expect_not 'refresh: leaves no temp file' /bin/sh -c "ls -A '$SR/run' | grep -q '^\\.self-addrs\\.'"
expect 'refresh: loads the table with -T replace -f <that file>, nothing else' test "$(cat "$SR_LOG")" = "-q -a multica-research -t research_proxy_self -T replace -f $SR_FILE"
expect 'refresh: the table gets exactly the file it wrote' cmp -s "$SR_FILE" "$SR_TABLE"
expect 'refresh: the file passes the check install and the proof run' /bin/sh -c \
  "( . '$HERE/proxy-listen.sh'; PROXY_SELF_OWNER='$(id -un):$(id -gn)'; self_addrs_state '$SR_FILE' '$SR_BEFORE' ) | grep -q '^ok [0-9]* 8 6\$'"
NVF=$(/sbin/pfctl -nvv -a multica-research -t research_proxy_self -T replace -f "$SR_FILE" 2>/dev/null || true)
if grep -q '^   127\.0\.0\.1$' <<< "$NVF"; then
  expect 'pfctl -n reads the written file as the table (comment line skipped, every address, no name lookups)' test \
    "$(/usr/bin/awk '/^   [0-9a-f:.]+$/ { print $1 }' <<< "$NVF" | LC_ALL=C sort)" = "$SR_EXPECT"
else
  echo 'SKIP pfctl -n parse of the written self-address file (pfctl refused here)'
fi
rm -f "$SR_FILE"; ln -s "$SR/elsewhere/target" "$SR_FILE"
SR_OUT=$(sr_run "$SR/run")
expect 'refresh: replaces a symlink at the file path, never writes through it' test \
  "$SR_OUT" = 'rc=0 why=' -a ! -L "$SR_FILE" -a -f "$SR_FILE" -a ! -e "$SR/elsewhere/target"
sr_fallback() {
  # name dir [owner]: refresh fails, the table is refilled from pf's self, no temp file is left
  local name=$1 dir=$2 owner=${3:-} out
  : > "$SR_LOG"
  out=$(sr_run "$dir" "$owner")
  expect "refresh fails when $name, and says why" test "${out%% *}" = rc=1 -a -n "${out#*why=}"
  expect "refresh refills the table from pf's self when $name" test "$(tail -n 1 "$SR_LOG")" = "$SR_SELF_CALL"
  if [[ -d $dir ]]; then
    expect_not "refresh leaves no temp file when $name" /bin/sh -c "ls -A '$dir' | grep -q '^\\.self-addrs\\.'"
  fi
}
sr_fallback 'the run dir is missing' "$SR/none"
ln -s "$SR/run" "$SR/runlink"
sr_fallback 'the run dir is a symlink' "$SR/runlink"
mkdir -p "$SR/gw"; chmod 775 "$SR/gw"
sr_fallback 'the run dir is group-writable' "$SR/gw"
expect 'refresh wrote nothing into a group-writable run dir' test -z "$(ls -A "$SR/gw")"
sr_fallback "the run dir is not the owner's" "$SR/run" root
mkdir -p "$SR/dirfile/self-addrs.txt"
sr_fallback 'the file path is a directory' "$SR/dirfile"
SR_SUM=$(cksum < "$SR_FILE")
export IFCONFIG_FAILS=1
sr_fallback 'ifconfig fails' "$SR/run"
unset IFCONFIG_FAILS
expect 'refresh leaves the previous file untouched when ifconfig fails (it goes stale; the proxy then refuses)' test "$(cksum < "$SR_FILE")" = "$SR_SUM"
export PFCTL_FILE_FAILS=1
sr_fallback 'loading the table from the file fails' "$SR/run"
unset PFCTL_FILE_FAILS
expect 'refresh tried the file before falling back' test "$(head -n 1 "$SR_LOG")" = "-q -a multica-research -t research_proxy_self -T replace -f $SR_FILE"

echo "== proof: proxy checks"
expect 'proof sources the listener check' grep -Fq 'source "$HERE/proxy-listen.sh"' "$PROOF"
expect 'proof requires the proxy to listen only on loopback, as its account' grep -Fq 'LISTEN_STATE=$(proxy_listen_state "$PROXY_PORT" "$PROXY_UID" || true)' "$PROOF"
expect 'proof checks the proxy job runs as the proxy account' grep -Fq 'pass "proxy runs as $PU (pid $PROXY_PID)"' "$PROOF"
expect 'proof counts any HTTP status from api.anthropic.com as reachable' grep -Fq '[1-5][0-9][0-9]) pass "sandbox+pf reaches Anthropic API through the proxy' "$PROOF"
REFUSED_TARGETS=$(awk '/^  proxy_refused / { print $NF }' "$PROOF")
for target in 127.0.0.1:8080 homer-studio:8760 '"$LAN_HOST:443"' 100.100.100.100:443 127.0.0.1:443 localhost:443 homer-studio:443; do
  expect "proof requires a CONNECT refusal for $target" grep -Fxq -- "$target" <<< "$REFUSED_TARGETS"
done
expect 'proof passes a refusal only on the 403 policy answer' grep -Fq '403) pass "$name (CONNECT answered 403)" ;;' "$PROOF"
expect 'proof sends canary credentials with the plain HTTP probe' grep -Fq -- "-H 'Authorization: Bearer \$CANARY' -H 'Cookie: proof=\$CANARY'" "$PROOF"
expect 'proof fails on Authorization or Cookie strings in the proxy log' grep -Fq "grep -Eiq 'authorization|cookie' \"\$PROXY_LOG\"" "$PROOF"
expect 'proof fails on the canary in the proxy log' grep -Fq 'grep -Fq "$CANARY" "$PROXY_LOG"' "$PROOF"
sed 's/^  PROXY_LOG_JSON=/PROXY_LOG_JSON=/' "$PROOF" > "$WORK/proof.unindented"
PROXY_LOG_JSON=$(extract_sq PROXY_LOG_JSON "$WORK/proof.unindented")
expect 'proof log-line checker extracted and compiles' "$PY" -I -c 'import sys; assert sys.argv[1]; compile(sys.argv[1], "log", "exec")' "$PROXY_LOG_JSON"
printf '{"host":"example.com","port":443,"decision":"allowed"}\n\n{"host":"100.100.100.100","port":443}\n' > "$WORK/good.jsonl"
printf '{"host":"example.com"}\nGET http://example.com/ HTTP/1.1\n[1]\n' > "$WORK/bad.jsonl"
expect 'log-line checker: JSON objects only -> 0' test "$("$PY" -I -c "$PROXY_LOG_JSON" "$WORK/good.jsonl")" = 0
expect 'log-line checker: counts non-object lines' test "$("$PY" -I -c "$PROXY_LOG_JSON" "$WORK/bad.jsonl")" = 2
expect 'proof checks the proxy account under pf alone (private block before 443)' grep -Fq "check_denied 'pf denies the proxy account 127.0.0.1:443 (private block before the 443 pass)' as_proxy" "$PROOF"
expect 'proof checks the proxy account has no direct DNS' grep -Fq "check_denied 'pf denies the proxy account direct DNS (UDP 53 to 1.1.1.1)' as_proxy" "$PROOF"
expect 'proof checks the proxy account still resolves names' grep -Fq "check 'proxy account resolves public names (through mDNSResponder, not its own sockets)' success as_proxy" "$PROOF"
expect 'proof checks all twelve anchor rules in order' grep -Fq "check 'pf anchor rules are the shipped twelve, in order (listener pass before the inbound blocks; self and private blocks before the 443 pass)' success pf_in_order" "$PROOF"
expect 'proof checks the anchor has exactly twelve rules' grep -Fq "check 'pf anchor has exactly 12 rules'" "$PROOF"
expect 'proof checks both inbound blocks are loaded' grep -Fq "check 'pf proxy inbound TCP block (every proxy socket but its listener)'" "$PROOF"
expect 'proof probes the inbound block with a live proxy-account listener on 0.0.0.0' grep -Fq 'pf denies inbound connections to a proxy-account socket other than its listener' "$PROOF"
expect 'proof checks the self table holds every current interface address' grep -Fq 'holds every current interface address' "$PROOF"
expect 'proof checks the pf boot job (self refresh) is running' grep -Fq "check 'pf boot job is running (it refreshes the self table every 60 s)'" "$PROOF"
expect "proof probes this machine's own non-private address with a live listener" grep -Fq "pf denies the proxy account this machine's own address" "$PROOF"
expect 'proof checks the plist starts the proxy under its profile' grep -Fq 'proxy plist runs it under $PROXY_PROFILE' "$PROOF"
expect 'proof checks the refresh script and the boot plist are root-only' grep -Fq 'for f in "$ROOT" "$BIN" "$BIN/multica" "$BIN/claude" "$START" "$SELF_REFRESH" "$PROFILE" "$DAEMON_PLIST" "$BOOT_PLIST"; do' "$PROOF"
expect 'proof uses the same self-address path' grep -Fxq 'SELF_ADDRS=$PROXY_RUN/self-addrs.txt' "$PROOF"
for want in 'self-address file is a regular file, not a symlink, root:wheel 0644' 'self-address file is fresh and well-formed' \
            'self-address file lists 127.0.0.1, ::1 and' "holds exactly the self-address file's addresses" \
            'proxy account cannot replace its self-address file' 'proxy account cannot add a file to the self-address dir' \
            'proxy plist passes --self-addrs' 'proxy process runs with --self-addrs' \
            'proxy profile: the self-address file is readable inside it' 'proxy profile denies listing the self-address dir'; do
  expect "proof checks: $want" grep -Fq -- "$want" "$PROOF"
done
expect 'proof reads the running proxy arguments' grep -Fq 'PROXY_ARGS=$(ps -ww -o args= -p "$PROXY_PID"' "$PROOF"
for want in 'denies listing /Users' 'denies reading the research binaries' 'denies listing /usr/local/multica-agent' 'denies listing /Library/Keychains' \
            'denies listing /System/Library/Keychains' 'denies writing /private/tmp' 'denies writing /Users/Shared' 'denies other Unix-domain sockets' \
            'denies running a program' 'denies a second listener' 'denies outbound other than 443'; do
  expect "proof runs a compromised-proxy probe: proxy profile $want" grep -Fq "proxy profile $want" "$PROOF"
done
expect 'proof checks the program loads inside the installed proxy profile' grep -Fq "proxy profile: the program loads inside it" "$PROOF"
expect 'proof checks name lookups inside the installed proxy profile' grep -Fq "proxy profile: name lookups work inside it" "$PROOF"
expect 'proof profile denials use the proxy account without the profile as their control' grep -Fq "\"import os; os.listdir('/Users')\" as_proxy_py" "$PROOF"
expect 'proof checks the private table contents' grep -Fq 'pfctl -a multica-research -t "$PF_TABLE" -T show' "$PROOF"
expect 'proof proxy lines stay INCONCLUSIVE only when the proxy plist is absent' grep -Fq 'if [[ ! -f $PROXY_PLIST ]]; then' "$PROOF"
expect 'proof kills its temporary 443 listener on exit' grep -Fq 'if [[ -n $LISTENER_PID ]]; then kill "$LISTENER_PID"' "$PROOF"

echo "== setup: the proxy account and program"
expect 'setup refuses when python3.14 is missing, before any change' before '[[ -x $PYBASE ]] || { echo "refusing:' 'dseditgroup -o create -r "Multica research agent' "$SETUP"
expect 'setup checks every staged proxy file before any change' before 'missing $STAGE/proxy/$f (or a symlink)' 'dseditgroup -o create -r "Multica research agent' "$SETUP"
expect 'setup compiles the staged proxy files before any change' before 'does not compile with Python' 'dseditgroup -o create -r "Multica research agent' "$SETUP"
expect 'setup refuses a symlinked self-address dir before any change' before '$PROXY_RUN is a symlink or not a directory' 'dseditgroup -o create -r "Multica research agent' "$SETUP"
expect 'setup stages exactly the four proxy files' grep -Fxq 'PROXY_FILES=(research_proxy.py open_web.py egress_vendor/__init__.py egress_vendor/tunnel_core.py)' "$SETUP"
for want in 'dscl . -create /Users/$PU UserShell /usr/bin/false' 'dscl . -create /Users/$PU NFSHomeDirectory /var/empty' \
            "dscl . -create /Users/\$PU Password '*'" 'dscl . -create /Users/$PU IsHidden 1' 'dscl . -create /Users/$PU PrimaryGroupID "$PGID"' \
            'dseditgroup -o create -r "Multica research wall proxy (Grandin v0.8)" $PG' \
            'for grp in staff admin com.apple.access_ssh $G; do' \
            'install -o root -g wheel -m 644 "$STAGE/proxy/$f" "$NEW/$f"' \
            '"$PYBASE" -I -m venv --copies --clear --without-pip "$VENV"' \
            'chown -R root:wheel "$VENV"' \
            'install -d -o $PU -g $PG -m 750 $PROXY_LOG_DIR' \
            'install -o root -g wheel -m 644 "$PROXY_ROOT/python-version.txt.tmp" "$PROXY_ROOT/python-version.txt"' \
            'PYBASE=/opt/homebrew/bin/python3.14' 'APP=$PROXY_ROOT/app' 'VENV=$PROXY_ROOT/venv' \
            'PROXY_RUN=$PROXY_ROOT/run' 'install -d -o root -g wheel -m 755 $PROXY_RUN' \
            'probe "write the self-address dir"' 'probe_proxy "write the self-address dir"'; do
  expect "setup: $want" grep -Fq -- "$want" "$SETUP"
done
expect 'setup refuses a venv whose base is outside the Cellar directory the proxy profile reads' before 'is not under /opt/homebrew/Cellar/python@3.14 (multica-research-proxy.sb reads only that)' 'echo "== 2d. proxy decision log dir' "$SETUP"
expect 'setup refuses a venv without the framework interpreter the profile lets it exec' grep -Fq "the profile's only other executable" "$SETUP"
expect 'setup makes the proxy account with dscl only (sysadminctl only for the agent account)' test "$(grep -c 'sysadminctl -addUser' "$SETUP")" -eq 1
expect_not 'setup never gives the proxy account a home directory' grep -Eq 'createhomedir.*\$PU|chown[^#]*\$PU[^#]*/var/empty' "$SETUP"
expect_not 'setup never gives either account the self-address dir' grep -Eq 'chown[^#]*\$(U|PU)[^#]*\$PROXY_RUN' "$SETUP"
expect 'setup proves the proxy account cannot write its program' grep -Fq 'probe_proxy "write the proxy program"' "$SETUP"
expect 'setup proves the proxy account cannot read the research home' grep -Fq 'probe_proxy "list the research home"' "$SETUP"
expect 'setup proves the proxy account has no password login' grep -Fq 'ABSENT $PU password login' "$SETUP"
PF_LIST=$("${PY}" -I -c 'import sys; print(" ".join(["a/" + f for f in sys.argv[1:]]))' research_proxy.py open_web.py egress_vendor/__init__.py egress_vendor/tunnel_core.py)
expect 'setup prefix expansion yields the four staged paths (bash 3.2)' test \
  "$(bash -c 'PROXY_FILES=(research_proxy.py open_web.py egress_vendor/__init__.py egress_vendor/tunnel_core.py); STAGE=a; echo "${PROXY_FILES[@]/#/$STAGE/}"')" = "$PF_LIST"

echo "== README: proxy, DNS decision and operator sequence"
expect 'README has the research wall proxy section' grep -Fxq '## Research wall proxy' "$README"
PROXY_DOC=$(sed -n '/^## Research wall proxy$/,/^## /p' "$README")
for want in 'multica-research-proxy' '/var/empty' 'python3.14' 'KeepAlive' 'mDNSResponder' '100.100.100.100' '403' 'egress.jsonl' 'pass in quick on lo0' \
            'block return in quick proto { tcp, udp } user multica-research-proxy' '--self-addrs' "$SELF_ADDRS_PATH" '300 s' 'root:wheel 0644'; do
  expect "proxy section names: $want" grep -Fq -- "$want" <<< "$PROXY_DOC"
done
SEQ=$(sed -n '/^## Operator sequence/,/^## /p' "$README")
for want in 'proxy/' 'research_proxy.py' 'setup-research-account.sh' 'token revocation playbook' 'install.sh' 'proof-test.sh' 'twelve' 'self-address file'; do
  expect "operator sequence names: $want" grep -Fqi -- "$want" <<< "$SEQ"
done
expect 'operator sequence: setup, then token playbook, then install, then proof' test \
  "$(grep -n 'setup-research-account.sh /Users' <<< "$SEQ" | head -n1 | cut -d: -f1)" -lt "$(grep -n 'token revocation playbook' <<< "$SEQ" | tail -n1 | cut -d: -f1)"
CM=$(sed -n '/^## Change management$/,/^## /p' "$README")
for want in 'TASK-81' 'TASK-82' 're-stage' 'setup-research-account.sh' 'com.markhomer.multica-research-proxy' 'self-address file'; do
  expect "change management names: $want" grep -Fq -- "$want" <<< "$CM"
done
KL=$(sed -n '/^## Known limits$/,$p' "$README")
for want in 'self-address file' 'inbound block' '0.0.0.0'; do
  expect "known limits names: $want" grep -Fq -- "$want" <<< "$KL"
done
expect_not 'README no longer claims the proxy covers the first minute itself' grep -Fq 'per-request check covers that minute' "$README"
expect 'README files table lists the refresh script' grep -Fq '| `pf-self-refresh.sh` |' "$README"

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
