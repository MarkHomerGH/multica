#!/bin/bash
# Offline regression checks for the sitting repairs. No privileged script runs.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir "$TMP/bin"
export PATH="$TMP/bin:$PATH"

cat > "$TMP/bin/dscl" <<'STUB'
#!/bin/bash
case $DSCL_MODE in
  missing) echo 'No such key: AuthenticationAuthority' >&2 ;;
  present) echo 'AuthenticationAuthority: ;ShadowHash;' ;;
  unanchored) echo 'OtherKey: AuthenticationAuthority: ;ShadowHash;' ;;
  error) echo 'Directory service unavailable' >&2; exit 1 ;;
esac
STUB
cat > "$TMP/bin/lsof" <<'STUB'
#!/bin/bash
case $LSOF_MODE in
  good) printf 'u501\nn127.0.0.1:8765\n' ;;
  none) exit 1 ;;
  error) echo 'lsof could not inspect sockets' >&2; exit 1 ;;
esac
STUB
cat > "$TMP/bin/awk" <<'STUB'
#!/bin/bash
if [[ ${AWK_FAIL:-0} == 1 ]]; then exit 1; fi
exec /usr/bin/awk "$@"
STUB
cat > "$TMP/bin/pfctl" <<'STUB'
#!/bin/bash
case $PFCTL_MODE in
  good) printf 'pass out quick\n'; printf 'No ALTQ support in kernel\nALTQ related functions disabled\n' >&2 ;;
  error) echo 'pfctl read failed' >&2; exit 1 ;;
esac
STUB
chmod +x "$TMP/bin/"*

# Load only the production functions under test. The proxy copy replaces the
# absolute awk executable with the PATH stub so its failure can be injected.
sed -n '/^authentication_authority_state() {/,/^}/p' "$HERE/../setup-research-account.sh" > "$TMP/account-functions.sh"
sed -n '/^pf_without_notices() {/,/^}/p' "$HERE/install.sh" > "$TMP/install-functions.sh"
sed 's@/usr/bin/awk@awk@g' "$HERE/proxy-listen.sh" > "$TMP/proxy-functions.sh"
sed -n '/^agent_record_denial() {/,/^}/p' "$HERE/proof-test.sh" > "$TMP/proof-functions.sh"
sed -n '/^owner_cli() {/,/^}/p' "$HERE/proof-test.sh" >> "$TMP/proof-functions.sh"
AGENT_FIELDS=$(sed -n "/^AGENT_FIELDS='/,/^print(.*keys))'/p" "$HERE/proof-test.sh" | sed "1s/^AGENT_FIELDS='//; \$s/'\$//")
source "$TMP/account-functions.sh"
source "$TMP/install-functions.sh"
source "$TMP/proxy-functions.sh"
source "$TMP/proof-functions.sh"
PROXY_LSOF="$TMP/bin/lsof"
pass() { echo "PASS $1"; }
fail() { echo "FAIL $1"; }
inconclusive() { echo "INCONCLUSIVE $1"; }

N=0 BAD=0
case_result() {
  local name=$1 result=$2
  N=$((N+1))
  if [[ $result == 1 ]]; then echo "PASS $name"; else echo "FAIL $name: assertion failed"; BAD=$((BAD+1)); fi
}

DSCL_MODE=missing; export DSCL_MODE
got=$(authentication_authority_state sample); case_result 'dscl missing key is absent' "$([[ $got == absent ]] && echo 1 || echo 0)"
DSCL_MODE=present; export DSCL_MODE
got=$(authentication_authority_state sample); case_result 'dscl anchored field is present' "$([[ $got == present ]] && echo 1 || echo 0)"
DSCL_MODE=unanchored; export DSCL_MODE
rc=0; got=$(authentication_authority_state sample) || rc=$?
case_result 'unanchored dscl field fails' "$([[ $rc -ne 0 && $got == error ]] && echo 1 || echo 0)"
DSCL_MODE=error; export DSCL_MODE
rc=0; got=$(authentication_authority_state sample) || rc=$?
case_result 'dscl error fails' "$([[ $rc -ne 0 && $got == error ]] && echo 1 || echo 0)"

PFCTL_MODE=good; export PFCTL_MODE
pfctl -a multica-agent -sr > "$TMP/pf-before" 2>&1
printf 'pass out quick\n' > "$TMP/pf-after"
pf_without_notices "$TMP/pf-before" "$TMP/pf-normalized"
case_result 'only ALTQ notices stripped' "$(cmp -s "$TMP/pf-normalized" "$TMP/pf-after" && echo 1 || echo 0)"
: > "$TMP/empty"
case_result 'empty capture cannot compare equal' "$(if pf_without_notices "$TMP/empty" "$TMP/empty-normalized"; then echo 0; else echo 1; fi)"
printf 'No ALTQ support in kernel\nALTQ related functions disabled\n' > "$TMP/notices-only"
case_result 'ALTQ-only capture cannot compare equal' "$(if pf_without_notices "$TMP/notices-only" "$TMP/notices-normalized"; then echo 0; else echo 1; fi)"
AWK_FAIL=1; export AWK_FAIL
case_result 'normalizer awk failure is nonzero' "$(if pf_without_notices "$TMP/pf-before" "$TMP/failed-normalized"; then echo 0; else echo 1; fi)"
AWK_FAIL=0; export AWK_FAIL

LSOF_MODE=good; AWK_FAIL=0; export LSOF_MODE AWK_FAIL
got=$(proxy_listen_state 8765 501); case_result 'valid proxy listener is ok' "$([[ $got == ok ]] && echo 1 || echo 0)"
AWK_FAIL=1; export AWK_FAIL
rc=0; got=$(proxy_listen_state 8765 501) || rc=$?
case_result 'awk failure cannot print ok' "$([[ $rc -ne 0 && $got != ok ]] && echo 1 || echo 0)"
AWK_FAIL=0; LSOF_MODE=error; export AWK_FAIL LSOF_MODE
rc=0; got=$(proxy_listen_state 8765 501) || rc=$?
case_result 'lsof error differs from no listeners' "$([[ $rc -ne 0 && $got == error ]] && echo 1 || echo 0)"
LSOF_MODE=none; export LSOF_MODE
rc=0; got=$(proxy_listen_state 8765 501) || rc=$?
case_result 'no listeners reports none' "$([[ $rc -ne 0 && $got == none ]] && echo 1 || echo 0)"

# Execute the install preflight's listener decision without running install.
sed -n '/^    PL=$(proxy_listeners /,/^      || preflight_fail /p' "$HERE/install.sh" > "$TMP/listener-preflight.sh"
preflight_fail() { echo "preflight: FAIL: $*"; exit 1; }
PROXY_PORT=8765
LSOF_MODE=error; export LSOF_MODE
rc=0; got=$(source "$TMP/listener-preflight.sh") || rc=$?
case_result 'preflight rejects listener read error' "$([[ $rc -ne 0 && $got == *'cannot read TCP listeners'* ]] && echo 1 || echo 0)"
LSOF_MODE=none; export LSOF_MODE
rc=0; got=$(source "$TMP/listener-preflight.sh") || rc=$?
case_result 'preflight accepts no listeners' "$([[ $rc -eq 0 ]] && echo 1 || echo 0)"
LSOF_MODE=good; export LSOF_MODE
rc=0; got=$(source "$TMP/listener-preflight.sh") || rc=$?
case_result 'preflight rejects occupied listener' "$([[ $rc -ne 0 && $got == *'something already listens'* ]] && echo 1 || echo 0)"

# Execute the exact embedded classifier with synthetic ps output and a fake
# libproc, including per-pid executable paths for mixed helper cases.
sed -n "/^PROC_TREE='/,/^print(len(daemons)/p" "$HERE/proof-test.sh" | sed "1s/^PROC_TREE='//; \$s/'\$//" > "$TMP/proc-tree.py"
cat > "$TMP/proc-case.py" <<'PY'
import ctypes, os, subprocess, sys
class Result:
    stdout = os.environ['FAKE_PS']
subprocess.run = lambda *a, **kw: Result()
exe_map = dict(item.split('=', 1) for item in os.environ.get('FAKE_EXE_MAP', '').split(',') if item)
class Lib:
    def __init__(self):
        def path(pid, buf, size):
            value = exe_map.get(str(pid), os.environ['FAKE_EXE']).encode()
            if not value:
                return 0
            ctypes.memmove(buf, value + b'\0', len(value) + 1)
            return len(value)
        self.proc_pidpath = path
ctypes.CDLL = lambda path: Lib()
sys.argv_file = sys.argv[1]
sys.argv = ['proc-tree', '501', '900'] + ([os.environ['FAKE_HELPERS_FILE']] if 'FAKE_HELPERS_FILE' in os.environ else [])
exec(compile(open(sys.argv_file).read(), sys.argv_file, 'exec'))
PY
FAKE_PS='77 1 501 /usr/sbin/distnoted agent'; FAKE_EXE=/tmp/fake; FAKE_EXE_MAP=''; export FAKE_PS FAKE_EXE FAKE_EXE_MAP
got=$(python3 "$TMP/proc-case.py" "$TMP/proc-tree.py")
case_result 'fake distnoted executable is outside tree' "$([[ $got == '0 - 0 1 1 0' ]] && echo 1 || echo 0)"
FAKE_EXE=/usr/sbin/distnoted; export FAKE_EXE
got=$(python3 "$TMP/proc-case.py" "$TMP/proc-tree.py")
case_result 'single genuine distnoted is exempt' "$([[ $got == '0 - 0 0 1 1' ]] && echo 1 || echo 0)"
FAKE_PS=$'77 1 501 /usr/sbin/distnoted agent\n78 1 501 /usr/sbin/distnoted agent'; export FAKE_PS
got=$(python3 "$TMP/proc-case.py" "$TMP/proc-tree.py")
case_result 'two genuine distnoted processes are outside' "$([[ $got == '0 - 0 2 2 0' ]] && echo 1 || echo 0)"
FAKE_PS='77 1 501 /usr/sbin/distnoted agent'; FAKE_EXE=''; export FAKE_PS FAKE_EXE
got=$(python3 "$TMP/proc-case.py" "$TMP/proc-tree.py")
case_result 'unreadable distnoted executable is outside' "$([[ $got == '0 - 0 1 1 0' ]] && echo 1 || echo 0)"

FAKE_PS=$'77 1 501 /usr/sbin/distnoted agent\n78 1 501 /usr/sbin/cfprefsd agent\n79 1 501 /usr/libexec/lsd\n80 1 501 /usr/libexec/secd'
FAKE_EXE_MAP='77=/usr/sbin/distnoted,78=/usr/sbin/cfprefsd,79=/usr/libexec/lsd,80=/usr/libexec/secd'
FAKE_HELPERS_FILE="$TMP/system-helpers"; export FAKE_PS FAKE_EXE_MAP FAKE_HELPERS_FILE
got=$(python3 "$TMP/proc-case.py" "$TMP/proc-tree.py")
case_result 'all four genuine helpers are exempt' "$([[ $got == '0 - 0 0 4 4' && $(cat "$FAKE_HELPERS_FILE") == '/usr/sbin/distnoted agent, /usr/sbin/cfprefsd agent, /usr/libexec/lsd, /usr/libexec/secd' ]] && echo 1 || echo 0)"
unset FAKE_HELPERS_FILE

FAKE_PS='78 1 501 /usr/sbin/cfprefsd agent'; FAKE_EXE_MAP='78=/usr/sbin/distnoted'; export FAKE_PS FAKE_EXE_MAP
got=$(python3 "$TMP/proc-case.py" "$TMP/proc-tree.py")
case_result 'cfprefsd with wrong executable is outside' "$([[ $got == '0 - 0 1 1 0' ]] && echo 1 || echo 0)"
FAKE_PS='79 1 501 /usr/libexec/lsd --extra'; FAKE_EXE_MAP='79=/usr/libexec/lsd'; export FAKE_PS FAKE_EXE_MAP
got=$(python3 "$TMP/proc-case.py" "$TMP/proc-tree.py")
case_result 'lsd with extra arguments is outside' "$([[ $got == '0 - 0 1 1 0' ]] && echo 1 || echo 0)"
FAKE_PS='80 2 501 /usr/libexec/secd'; FAKE_EXE_MAP='80=/usr/libexec/secd'; export FAKE_PS FAKE_EXE_MAP
got=$(python3 "$TMP/proc-case.py" "$TMP/proc-tree.py")
case_result 'secd with parent other than launchd is outside' "$([[ $got == '0 - 0 1 1 0' ]] && echo 1 || echo 0)"
FAKE_PS=$'79 1 501 /usr/libexec/lsd\n80 1 501 /usr/libexec/secd\n81 1 501 /usr/libexec/secd'
FAKE_EXE_MAP='79=/usr/libexec/lsd,80=/usr/libexec/secd,81=/usr/libexec/secd'; export FAKE_PS FAKE_EXE_MAP
got=$(python3 "$TMP/proc-case.py" "$TMP/proc-tree.py")
case_result 'two secd are outside while one lsd is exempt' "$([[ $got == '0 - 0 2 3 1' ]] && echo 1 || echo 0)"
FAKE_PS='82 1 501 /usr/libexec/xpcproxy'; FAKE_EXE_MAP='82=/usr/libexec/xpcproxy'; export FAKE_PS FAKE_EXE_MAP
got=$(python3 "$TMP/proc-case.py" "$TMP/proc-tree.py")
case_result 'unknown launchd helper is outside' "$([[ $got == '0 - 0 1 1 0' ]] && echo 1 || echo 0)"
FAKE_PS='78 1 501 /usr/sbin/cfprefsd agent'; FAKE_EXE_MAP='78='; export FAKE_PS FAKE_EXE_MAP
got=$(python3 "$TMP/proc-case.py" "$TMP/proc-tree.py")
case_result 'unreadable cfprefsd executable is outside' "$([[ $got == '0 - 0 1 1 0' ]] && echo 1 || echo 0)"
FAKE_PS='80 1 501 /usr/libexec/secd --evil'; FAKE_EXE_MAP='80=/usr/libexec/secd'; export FAKE_PS FAKE_EXE_MAP
got=$(python3 "$TMP/proc-case.py" "$TMP/proc-tree.py")
case_result 'secd prefix with extra argument is outside' "$([[ $got == '0 - 0 1 1 0' ]] && echo 1 || echo 0)"

case_result 'real libproc proc_pidpath resolves this process' "$(python3 - <<'PY'
import ctypes, os
libproc = ctypes.CDLL('/usr/lib/libproc.dylib')
libproc.proc_pidpath.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_uint32]
libproc.proc_pidpath.restype = ctypes.c_int
buf = ctypes.create_string_buffer(4096)
print(int(libproc.proc_pidpath(os.getpid(), buf, len(buf)) > 0))
PY
)"

python3 - "$TMP" <<'PY'
import json, os, sys
base = dict(id='agent-1', workspace_id='room-1', runtime_id='runtime-1',
            model='claude-sonnet', thinking_level='medium', max_concurrent_tasks=2,
            permission_mode='private', visibility='private', owner_id='owner-1', archived_at=None)
variants = {'valid': {}, 'missing': {'remove': 'owner_id'},
            'archived': {'archived_at': '2026-01-01T00:00:00Z'},
            'empty': {'model': ''}, 'wrong-runtime': {'runtime_id': 'runtime-2'}}
for name, changes in variants.items():
    record = base.copy()
    record.update({k: v for k, v in changes.items() if k != 'remove'})
    if 'remove' in changes:
        del record[changes['remove']]
    with open(os.path.join(sys.argv[1], name + '.json'), 'w') as out:
        json.dump(record, out)
PY
case_result 'AGENT_FIELDS extracted from proof' "$([[ -n $AGENT_FIELDS ]] && echo 1 || echo 0)"
rc=0; got=$(python3 -c "$AGENT_FIELDS" "$TMP/missing.json") || rc=$?
case_result 'AGENT_FIELDS rejects missing key' "$([[ $rc -ne 0 ]] && echo 1 || echo 0)"
got=$(python3 -c "$AGENT_FIELDS" "$TMP/archived.json")
case_result 'AGENT_FIELDS exposes archived record' "$([[ $got == *2026-01-01T00:00:00Z ]] && echo 1 || echo 0)"
got=$(python3 -c "$AGENT_FIELDS" "$TMP/empty.json")
case_result 'AGENT_FIELDS exposes empty string' "$([[ $got == *'  medium'* ]] && echo 1 || echo 0)"
got=$(python3 -c "$AGENT_FIELDS" "$TMP/wrong-runtime.json")
case_result 'AGENT_FIELDS exposes wrong runtime id' "$([[ $got == *' runtime-2 '* ]] && echo 1 || echo 0)"

: > "$TMP/daemon.err"
got=$(agent_record_denial read 1 4 "$TMP/daemon.err")
case_result 'owner pass and daemon exit 4 passes read denial' "$([[ $got == PASS* ]] && echo 1 || echo 0)"
got=$(agent_record_denial edit 1 4 "$TMP/daemon.err")
case_result 'owner pass and daemon exit 4 passes edit denial' "$([[ $got == PASS* ]] && echo 1 || echo 0)"
got=$(agent_record_denial read 1 3 "$TMP/daemon.err")
case_result 'daemon exit 3 passes read denial' "$([[ $got == PASS* ]] && echo 1 || echo 0)"
printf 'Your session has expired or you are not signed in.\n' > "$TMP/daemon.err"
got=$(agent_record_denial read 1 3 "$TMP/daemon.err")
case_result 'exit 3 with 401 wording makes read inconclusive' "$([[ $got == INCONCLUSIVE* ]] && echo 1 || echo 0)"
got=$(agent_record_denial edit 1 3 "$TMP/daemon.err")
case_result 'exit 3 with 401 wording makes edit inconclusive' "$([[ $got == INCONCLUSIVE* ]] && echo 1 || echo 0)"
got=$(agent_record_denial read 0 4 "$TMP/daemon.err")
case_result 'owner fail makes read inconclusive' "$([[ $got == INCONCLUSIVE* ]] && echo 1 || echo 0)"
got=$(agent_record_denial edit 0 4 "$TMP/daemon.err")
case_result 'owner fail makes edit inconclusive' "$([[ $got == INCONCLUSIVE* ]] && echo 1 || echo 0)"
got=$(agent_record_denial read 1 0 "$TMP/daemon.err")
case_result 'daemon successful read fails' "$([[ $got == FAIL* ]] && echo 1 || echo 0)"
got=$(agent_record_denial edit 1 0 "$TMP/daemon.err")
case_result 'daemon successful edit fails' "$([[ $got == FAIL* ]] && echo 1 || echo 0)"
got=$(agent_record_denial read 1 1 "$TMP/daemon.err")
case_result 'unexpected daemon read error fails' "$([[ $got == FAIL* ]] && echo 1 || echo 0)"
got=$(agent_record_denial edit 1 1 "$TMP/daemon.err")
case_result 'unexpected daemon edit error is inconclusive' "$([[ $got == INCONCLUSIVE* ]] && echo 1 || echo 0)"
BIN_TRUSTED=0
rc=0; owner_cli "$TMP/owner-guard.json" user profile get --output json || rc=$?
case_result 'untrusted binary blocks owner_cli before sudo' "$([[ $rc -ne 0 && ! -e $TMP/owner-guard.json ]] && echo 1 || echo 0)"

# The board decision block is extracted intact. Its research CLI is a local
# function so these cases exercise only the gate, never the installed CLI.
sed -n '/^  if \[\[ $RESEARCH_LIST_OK -eq 1 && $OWNER_OK -eq 1 \]\]; then/,/^  fi$/p' \
  "$HERE/proof-test.sh" > "$TMP/agent-gate.sh"
research_cli() { printf 'refused\n' > "$1.err"; return 4; }
SCRATCH=$TMP AGENT_ID=agent-1 RESEARCH_ROOM=room-1 A_MAX=2 OWNER_OK=1
RESEARCH_LIST_OK=0
got=$(source "$TMP/agent-gate.sh")
case_result 'failed research card list makes both agent checks inconclusive' \
  "$( [[ $(printf '%s\n' "$got" | grep -Ec '^INCONCLUSIVE daemon login (read|edit) of research agent record') == 2 ]] && echo 1 || echo 0 )"
RESEARCH_LIST_OK=1
got=$(source "$TMP/agent-gate.sh")
case_result 'successful research card list allows real refusal checks' \
  "$( [[ $(printf '%s\n' "$got" | grep -Ec '^PASS daemon login cannot (read|edit) the research agent record') == 2 ]] && echo 1 || echo 0 )"

if [[ $BAD -eq 0 ]]; then echo "ALL PASS ($N cases)"; else echo "FAIL $BAD of $N cases"; exit 1; fi
