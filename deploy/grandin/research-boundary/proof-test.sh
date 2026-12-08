#!/bin/bash
# Proof test for the research agent's wall (spec v0.8 section 13, Boundary).
# Prints PASS / FAIL / INCONCLUSIVE per check. Every denial runs a positive
# control outside the denying layer first; a failed control is INCONCLUSIVE.
# Probes run as multica-research under the installed profile, like the daemon.
# The research wall proxy is checked through itself (what it permits and
# refuses, with the CONNECT status telling a policy refusal from an attempt),
# and its account multica-research-proxy under pf alone.
#
#   sudo bash proof-test.sh --main-room MAIN_ROOM_ID --research-room RESEARCH_ROOM_ID \
#     [--agent-id RESEARCH_AGENT_ID] [--owner-user mark] [--lan-target HOST:PORT] [--postgres-port 5432] \
#     [--task-token-check ROOT_ONLY_RESULT_JSON]
#
# Exit 0: all PASS. Exit 1: any FAIL. Exit 3: no FAIL but some INCONCLUSIVE
# (for example the proxy is not installed yet). Go-live needs exit 0, which
# needs the task-token section: until the controlled test card's result file
# is passed with --task-token-check, that line is INCONCLUSIVE (exit 3).
set -euo pipefail

usage() {
  echo 'usage: sudo bash proof-test.sh --main-room ID --research-room ID [--agent-id ID] [--owner-user USER] [--lan-target HOST:PORT] [--postgres-port N] [--task-token-check FILE]' >&2
  exit 2
}
MAIN_ROOM='' RESEARCH_ROOM='' AGENT_ID='' OWNER_USER=mark LAN_TARGET='' PG_PORT=5432 TASK_TOKEN_RESULT=
while [[ $# -gt 0 ]]; do
  [[ $# -ge 2 ]] || usage
  case "$1" in
    --main-room) MAIN_ROOM=$2 ;;
    --research-room) RESEARCH_ROOM=$2 ;;
    --agent-id) AGENT_ID=$2 ;;
    --owner-user) OWNER_USER=$2 ;;
    --lan-target) LAN_TARGET=$2 ;;
    --postgres-port) PG_PORT=$2 ;;
    --task-token-check) TASK_TOKEN_RESULT=$2 ;;
    *) usage ;;
  esac
  shift 2
done
[[ $EUID -eq 0 ]] || { echo 'run with sudo' >&2; exit 1; }
id_ok() { [[ $1 =~ ^[A-Za-z0-9-]+$ ]]; }
id_ok "$MAIN_ROOM" && id_ok "$RESEARCH_ROOM" || usage
[[ -z $AGENT_ID ]] || id_ok "$AGENT_ID" || usage
[[ $MAIN_ROOM != "$RESEARCH_ROOM" ]] || { echo 'main and research room must differ' >&2; exit 2; }
[[ $PG_PORT =~ ^[0-9]+$ ]] || usage
[[ $OWNER_USER =~ ^[a-z_][a-z0-9_-]*$ ]] || usage

HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=proxy-listen.sh
source "$HERE/proxy-listen.sh"
U=multica-research
H=/Users/$U
WORKROOT=$H/multica_workspaces
ROOT=/usr/local/multica-research
BIN=$ROOT/bin
PROFILE=$ROOT/multica-research.sb
START=$BIN/start-research-daemon.sh
SELF_REFRESH=$BIN/pf-self-refresh.sh
TOKEN_DIR=$ROOT/etc
TOKEN_FILE=$TOKEN_DIR/claude-token
LABEL=com.markhomer.multica-research-daemon
DAEMON_PLIST=/Library/LaunchDaemons/$LABEL.plist
BOOT_PLIST=/Library/LaunchDaemons/com.markhomer.pf-multica-research.plist
START_LOG_DIR=/Library/Logs/multica-research
RECEIPT_ROOT=/var/root/multica-research-boundary-receipts
DAEMON_LOG=$H/.multica/daemon.log
DAEMON_STDERR=$H/.multica/research-daemon.err.log
DAEMON_ID_FILE=$H/.multica/daemon.id
IN_FORCE=/Users/mark/.local/state/multica-ops/research-minutes-in-force.json
PY=/usr/bin/python3
PU=multica-research-proxy
PROXY_ROOT=/usr/local/multica-research-proxy
PROXY_APP=$PROXY_ROOT/app
PROXY_PY=$PROXY_ROOT/venv/bin/python
PROXY_PROFILE=$PROXY_ROOT/multica-research-proxy.sb
PROXY_RUN=$PROXY_ROOT/run
SELF_ADDRS=$PROXY_RUN/self-addrs.txt
PROXY_LABEL=com.markhomer.multica-research-proxy
PROXY_PLIST=/Library/LaunchDaemons/$PROXY_LABEL.plist
PROXY_LOG_DIR=/Library/Logs/multica-research-proxy
PROXY_LOG=$PROXY_LOG_DIR/egress.jsonl
PF_TABLE=research_proxy_private
PF_PRIVATE_NETS='127.0.0.0/8 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 100.64.0.0/10 169.254.0.0/16 ::1 fc00::/7 fe80::/10 64:ff9b::/96 64:ff9b:1::/48 ::/96 ::ffff:0.0.0.0/96 2002::/16 2001::/32'
PF_SELF_TABLE=research_proxy_self
RESEARCH_UID=$(id -u $U)
RESEARCH_GID=$(id -g $U)
PROXY_UID=$(id -u $PU 2>/dev/null || echo none)
PROXY_PORT=$(sed -n 's/^PROXY_PORT=\([0-9][0-9]*\)$/\1/p' "$START")
RESEARCH_TMP=$(sed -n 's/^RESEARCH_TMP=\(.*\)$/\1/p' "$START")
[[ $PROXY_PORT =~ ^[0-9]+$ ]] || { echo 'installed start step has no proxy port' >&2; exit 1; }
RESEARCH_TMP=$(cd "$RESEARCH_TMP" && pwd -P)
[[ $RESEARCH_TMP =~ ^/private/var/folders/[A-Za-z0-9_./-]+$ ]] || { echo 'installed start step has an invalid temp dir' >&2; exit 1; }
PROXY=http://127.0.0.1:$PROXY_PORT

PASSES=0 FAILS=0 INCONC=0
pass() { printf 'PASS %s\n' "$1"; PASSES=$((PASSES + 1)); }
fail() { printf 'FAIL %s\n' "$1"; FAILS=$((FAILS + 1)); }
inconclusive() { printf 'INCONCLUSIVE %s\n' "$1"; INCONC=$((INCONC + 1)); }

SCRATCH=$(mktemp -d -t research-proof)
SUFFIX="research-boundary-proof-$$"
LISTENER_PID=''
cleanup() {
  if [[ -n $LISTENER_PID ]]; then kill "$LISTENER_PID" 2>/dev/null || true; fi
  rm -rf "$SCRATCH"
  rmdir "$H/.t/$SUFFIX" "/tmp/$SUFFIX-task" 2>/dev/null || true
  rm -f "$WORKROOT/$SUFFIX" "$RESEARCH_TMP/$SUFFIX" "$H/.claude/$SUFFIX" "$H/$SUFFIX" \
    "/Users/Shared/$SUFFIX" "/private/tmp/$SUFFIX" "/Users/Shared/$SUFFIX-proxy" "/private/tmp/$SUFFIX-proxy" \
    "$PROXY_LOG_DIR/.$SUFFIX"
}
trap cleanup EXIT

check() {
  local name=$1 expected=$2; shift 2
  local rc=0
  "$@" >/dev/null 2>&1 || rc=$?
  if [[ ($expected == success && $rc -eq 0) || ($expected == fail && $rc -ne 0) ]]; then
    pass "$name"
  else
    fail "$name (exit $rc; expected $expected)"
  fi
}
run_as_research_from() {
  local cwd=$1; shift
  sudo -H -u $U /usr/bin/env -i HOME="$H" PATH="$BIN:/usr/bin:/bin" TMPDIR="$RESEARCH_TMP" \
    MULTICA_AGENT_TEMP_BASE="$H/.t" CLAUDE_CONFIG_DIR="$H/.claude" \
    /bin/sh -c 'cd "$1" || exit 1; shift; exec "$@"' sh "$cwd" "$@"
}
# Without Seatbelt: unix permissions and pf only.
as_research() { run_as_research_from "$H" /bin/sh -c "$1"; }
in_profile_from() {
  local cwd=$1 command=$2
  run_as_research_from "$cwd" /usr/bin/sandbox-exec -f "$PROFILE" \
    -D HOME="$H" -D WORKROOT="$WORKROOT" -D TMP="$RESEARCH_TMP" /bin/sh -c "$command"
}
in_profile() { in_profile_from "$H" "$1"; }
as_root() { /bin/sh -c "$1"; }
# The proxy account under pf alone, without its Seatbelt profile (no home, no shell).
as_proxy() { sudo -u $PU /usr/bin/env -i HOME=/var/empty PATH=/usr/bin:/bin:/usr/sbin:/sbin /bin/sh -c "cd /var/empty && $1"; }
# Python code as the proxy account with its own interpreter: without the
# profile (the control), and inside the installed profile exactly as its
# LaunchDaemon runs it (a compromised proxy process).
as_proxy_py() { (cd /var/empty && sudo -u $PU /usr/bin/env -i HOME=/var/empty PATH=/usr/bin:/bin "$PROXY_PY" -s -E -c "$1"); }
as_root_sb() {
  (cd /var/empty && /usr/bin/sandbox-exec -f "$PROXY_PROFILE" -D VENV="$PROXY_ROOT/venv" -D APP="$PROXY_APP" \
    -D LOG_DIR="$PROXY_LOG_DIR" "$PROXY_PY" -s -E -c "$1")
}
as_proxy_sb() {
  (cd /var/empty && sudo -u $PU /usr/bin/env -i HOME=/var/empty PATH=/usr/bin:/bin /usr/bin/sandbox-exec -f "$PROXY_PROFILE" \
    -D VENV="$PROXY_ROOT/venv" -D APP="$PROXY_APP" -D LOG_DIR="$PROXY_LOG_DIR" "$PROXY_PY" -s -E -c "$1")
}
# Control for "proxy refuses plain HTTP": the site answers plain HTTP directly.
as_root_http() { curl --noproxy '*' -fsS -m 10 -o /dev/null http://example.com/; }
as_root_py() { "$PY" -I -c "$1"; }

check_denied() {
  # name runner probe control_runner
  local name=$1 runner=$2 probe=$3 control=${4:-as_root} rc=0
  "$control" "$probe" >/dev/null 2>&1 || rc=$?
  if [[ $rc -ne 0 ]]; then
    inconclusive "$name (positive control failed: target not reachable outside this layer)"
    return
  fi
  rc=0
  "$runner" "$probe" >/dev/null 2>&1 || rc=$?
  if [[ $rc -ne 0 ]]; then pass "$name"; else fail "$name (probe succeeded; expected refusal)"; fi
}
root_only_meta() {
  # name path: PASS when root-owned, no symlink, not group/other-writable
  local META OWNER MODE
  META=$(stat -f '%Su %Lp' "$2" 2>/dev/null || echo 'missing 0')
  read -r OWNER MODE <<< "$META"
  if [[ $OWNER == root && ! -L $2 ]] && (( (8#$MODE & 8#022) == 0 )); then
    pass "root-owned, not group/other-writable: $1"
  else
    fail "$1 is $META"
  fi
}

# The research daemon's own board login, inside the profile, from HOME.
research_cli() {
  local out=$1; shift
  local cmdline
  cmdline=$(printf '%q ' "$BIN/multica" "$@")
  in_profile "$cmdline" > "$out" 2> "$out.err"
}
owner_cli() {
  # The root-owned research copy of the CLI (same build), run as the owner with the owner's login.
  local out=$1; shift
  [[ $BIN_TRUSTED -eq 1 ]] || return 1
  sudo -H -u "$OWNER_USER" "$BIN/multica" "$@" > "$out" 2> "$out.err"
}
json() { "$PY" -I -c "$1" "${@:2}"; }
COUNT_ITEMS='import json,sys
d=json.load(open(sys.argv[1]))
items=d.get(sys.argv[2], []) if isinstance(d, dict) else d
print(len(items))'
WORKSPACE_IDS='import json,sys
d=json.load(open(sys.argv[1]))
ws=d.get("workspaces", []) if isinstance(d, dict) else d
print(" ".join(sorted(str(w.get("id","")) for w in ws)))'
RUNTIME_SUMMARY='import json,sys
d=json.load(open(sys.argv[1]))
rs=d.get("runtimes", []) if isinstance(d, dict) else d
providers=sorted({str(r.get("provider","")) for r in rs})
online=sum(1 for r in rs if r.get("status")=="online")
daemons=sorted({str(r.get("daemon_id") or "-") for r in rs})
print(len(rs), online, ",".join(providers) or "-", ",".join(daemons) or "-", ",".join(str(r.get("id") or "-") for r in rs) or "-")'
AGENT_PICK='import json,sys
d=json.load(open(sys.argv[1]))
ag=d.get("agents", []) if isinstance(d, dict) else d
ag=[a for a in ag if not a.get("archived_at")]
print(ag[0]["id"] if len(ag)==1 else "")'
AGENT_FIELDS='import json,sys
a=json.load(open(sys.argv[1]))
keys=("id", "workspace_id", "runtime_id", "model", "thinking_level", "max_concurrent_tasks", "permission_mode", "visibility", "owner_id", "archived_at")
if not isinstance(a, dict) or any(k not in a for k in keys):
    sys.exit(1)
print(*(str(a[k]) if a[k] is not None else "null" for k in keys))'

agent_record_denial() {
  local kind=$1 owner_ok=$2 rc=$3 error_file=$4
  if [[ $owner_ok -ne 1 ]]; then
    inconclusive "daemon login $kind of research agent record (owner control did not pass)"
  elif [[ $rc -eq 3 ]] && grep -Fq 'Your session has expired' "$error_file" 2>/dev/null; then
    inconclusive "daemon login $kind of research agent record (session expired)"
  elif [[ $rc -eq 3 || $rc -eq 4 ]]; then
    pass "daemon login cannot $kind the research agent record (refused)"
  elif [[ $rc -eq 0 ]]; then
    if [[ $kind == read ]]; then
      fail 'research agent record is readable by the daemon login; it must be private'
    else
      fail 'daemon login can edit the research agent record'
    fi
  elif [[ $kind == read ]]; then
    fail "daemon login agent read failed with unexpected exit $rc"
  else
    inconclusive "daemon login agent edit failed with unexpected exit $rc"
  fi
}

echo "== daemon"
check 'research daemon loaded and running' success /bin/sh -c \
  "launchctl print system/$LABEL | grep -Eq 'state = running'"
# Exactly one `multica daemon` owned by the account, and it must be the
# launchd job's own process (the start step execs down to it, so the job pid
# is the daemon pid) or descend from it. Every other process the account owns
# must descend from that job too: a task-started second daemon, or anything
# reparented away from the job, is outside its tree. A restart clears them
# (the start step kills every account process first).
JOB_PID=$(launchctl print "system/$LABEL" 2>/dev/null | awk '$1 == "pid" && $2 == "=" { print $3; exit }')
[[ $JOB_PID =~ ^[0-9]+$ ]] || JOB_PID=0
PROC_TREE='import subprocess, sys, os, ctypes
uid, job = int(sys.argv[1]), int(sys.argv[2])
ps = subprocess.run(["/bin/ps", "-axww", "-o", "pid=,ppid=,uid=,args="], capture_output=True, text=True, check=True)
out = ps.stdout
libproc = ctypes.CDLL("/usr/lib/libproc.dylib")
libproc.proc_pidpath.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_uint32]
libproc.proc_pidpath.restype = ctypes.c_int
def executable_path(pid):
    buf = ctypes.create_string_buffer(4096)
    if libproc.proc_pidpath(pid, buf, 4096) <= 0:
        return None
    return os.fsdecode(buf.value)
procs = {}
for line in out.splitlines():
    parts = line.split(None, 3)
    if len(parts) < 3 or not all(p.isdigit() for p in parts[:3]):
        continue
    procs[int(parts[0])] = (int(parts[1]), int(parts[2]), parts[3] if len(parts) > 3 else "")
def descends(pid):
    seen = set()
    while pid > 1 and pid not in seen:
        if job and pid == job:
            return True
        seen.add(pid)
        pid = procs.get(pid, (0, 0, ""))[0]
    return False
def is_daemon(args):
    tok = args.split()
    return bool(tok) and os.path.basename(tok[0]) == "multica" and "daemon" in tok[1:]
mine = [p for p, v in procs.items() if v[1] == uid]
daemons = sorted(p for p in mine if is_daemon(procs[p][2]))
inside = [p for p in daemons if descends(p)]
# Apple on-demand per-user services (notification, preferences, app registry,
# security) use SIP-protected paths and are never agent code. Any other process
# outside the job tree still fails.
helpers = {
    "/usr/sbin/distnoted agent": "/usr/sbin/distnoted",
    "/usr/sbin/cfprefsd agent": "/usr/sbin/cfprefsd",
    "/usr/libexec/lsd": "/usr/libexec/lsd",
    "/usr/libexec/secd": "/usr/libexec/secd",
}
system = []
system_args = []
for args, path in helpers.items():
    matches = [p for p in mine if procs[p][2] == args]
    if len(matches) == 1 and procs[matches[0]][0] == 1 and executable_path(matches[0]) == path:
        system.append(matches[0])
        system_args.append(args)
if len(sys.argv) > 3:
    with open(sys.argv[3], "w") as helper_file:
        helper_file.write(", ".join(system_args))
outside = [p for p in mine if not descends(p) and p not in system]
print(len(daemons), ",".join(map(str, daemons)) or "-", len(inside), len(outside), len(mine), len(system))'
read -r D_COUNT D_PIDS D_INSIDE OUTSIDE_N MINE_N SYSTEM_N < <("$PY" -I -c "$PROC_TREE" "$RESEARCH_UID" "$JOB_PID" "$SCRATCH/system-helpers" 2>/dev/null || echo 'x - 0 x x 0')
if [[ $JOB_PID -gt 0 ]]; then pass "launchd job has a pid ($JOB_PID)"; else fail 'launchd job has no pid (daemon not running)'; fi
if [[ $D_COUNT == 1 ]]; then
  pass "exactly one multica daemon process owned by $U (pid $D_PIDS)"
else
  fail "multica daemon processes owned by $U: $D_COUNT (pids $D_PIDS); expected exactly 1 (restart the daemon to clear extras)"
fi
if [[ $D_COUNT == 1 && $D_INSIDE == 1 ]]; then
  pass "that daemon descends from the launchd job (pid $JOB_PID)"
else
  fail "daemon not (only) under the launchd job: $D_INSIDE of $D_COUNT descend from pid $JOB_PID"
fi
if [[ $OUTSIDE_N == 0 ]]; then
  pass "every $U process descends from the launchd job ($MINE_N processes)"
else
  fail "$OUTSIDE_N of $MINE_N $U processes run outside the launchd job's tree (restart the daemon to clear them)"
fi
[[ ${SYSTEM_N:-0} == 0 ]] || echo "INFO $SYSTEM_N macOS per-user helper(s) started by launchd run as $U ($(cat "$SCRATCH/system-helpers")); not counted"
DAEMON_PID=''
if [[ $D_COUNT == 1 && $D_INSIDE == 1 ]]; then DAEMON_PID=$D_PIDS; fi
if [[ -z $DAEMON_PID ]]; then
  DAEMON_ARGS=''
else
  DAEMON_ARGS=$(ps -ww -o args= -p "$DAEMON_PID")
  read -r P_UID P_GID < <(ps -o uid=,gid= -p "$DAEMON_PID")
  [[ $P_UID == "$RESEARCH_UID" && $P_GID == "$RESEARCH_GID" ]] \
    && pass 'daemon runs as multica-research:multica-research' \
    || fail "daemon runs as uid $P_UID gid $P_GID"
fi
argv_has() { [[ " $DAEMON_ARGS " == *" $1 "* ]]; }
check 'daemon argv has --no-auto-update' success argv_has '--no-auto-update'
check 'daemon argv has --no-auto-reload' success argv_has '--no-auto-reload'
check 'daemon argv has --max-concurrent-tasks 2' success argv_has '--max-concurrent-tasks 2'
check 'start step sets MULTICA_DAEMON_AUTO_UPDATE=false' success grep -Fxq 'export MULTICA_DAEMON_AUTO_UPDATE=false' "$START"
check 'start step sets MULTICA_DAEMON_AUTO_RELOAD=false' success grep -Fxq 'export MULTICA_DAEMON_AUTO_RELOAD=false' "$START"
check 'start step sets DISABLE_AUTOUPDATER=1 for claude' success grep -Fxq 'export DISABLE_AUTOUPDATER=1' "$START"
check 'start step points Claude temp files at the account temp dir (CLAUDE_CODE_TMPDIR)' success grep -Fxq 'export CLAUDE_CODE_TMPDIR=$RESEARCH_TMP' "$START"
check 'start step pins the claude binary' success grep -Fxq 'export MULTICA_CLAUDE_PATH=$BIN/claude' "$START"
if [[ -z $DAEMON_PID ]]; then
  inconclusive 'running daemon CLAUDE_CODE_TMPDIR (no daemon pid)'
elif DAEMON_ENV=$(ps -E -ww -o command= -p "$DAEMON_PID" 2>/dev/null); then
  if [[ " $DAEMON_ENV " == *" CLAUDE_CODE_TMPDIR=$RESEARCH_TMP "* ]]; then
    pass 'running daemon has CLAUDE_CODE_TMPDIR'
  else
    fail 'running daemon lacks CLAUDE_CODE_TMPDIR (restart the daemon with update-start-step.sh)'
  fi
else
  inconclusive 'running daemon CLAUDE_CODE_TMPDIR (environment cannot be read)'
fi
unset DAEMON_ENV

# Minutes in force: file written by the start step, matched against the daemon.
IN_FORCE_MINUTES=''
if [[ -f $IN_FORCE && ! -L $IN_FORCE ]]; then
  META=$(stat -f '%Su %Lp' "$IN_FORCE")
  [[ $META == "$OWNER_USER 644" ]] && pass 'minutes-in-force file owned by owner, mode 0644' || fail "minutes-in-force file is $META"
  IN_FORCE_MINUTES=$(json 'import json,sys
d=json.load(open(sys.argv[1]))
m=d.get("minutes")
assert type(m) is int and 5 <= m <= 120 and isinstance(d.get("read_at"), str) and set(d) == {"minutes","read_at"}
print(m)' "$IN_FORCE" 2>/dev/null || true)
  [[ -n $IN_FORCE_MINUTES ]] && pass "minutes-in-force file valid ($IN_FORCE_MINUTES minutes)" || fail 'minutes-in-force file malformed'
else
  fail "minutes-in-force file missing: $IN_FORCE"
fi
if [[ -n $IN_FORCE_MINUTES ]]; then
  check "daemon argv has --agent-timeout ${IN_FORCE_MINUTES}m (matches the file)" success argv_has "--agent-timeout ${IN_FORCE_MINUTES}m"
fi

scan_new_log_bytes() {
  local log=$1 baseline=$2 required=$3
  local baseline_inode='' baseline_size='' current_inode='' current_size=''
  [[ -f $baseline ]] || return 2
  read -r baseline_inode baseline_size < "$baseline" || return 2
  if [[ ! -f $log ]]; then
    [[ $required == optional && $baseline_inode == missing ]] && return 0
    return 2
  fi
  read -r current_inode current_size < <(stat -f '%i %z' "$log") || return 2
  if [[ $baseline_inode == missing ]]; then
    baseline_size=0
  elif [[ ! $baseline_inode =~ ^[0-9]+$ || ! $baseline_size =~ ^[0-9]+$ ||
          $baseline_inode != "$current_inode" || $current_size -lt $baseline_size ]]; then
    return 2
  fi
  [[ $required == optional || $current_size -gt $baseline_size ]] || return 2
  [[ $current_size -gt $baseline_size ]] || return 0
  if tail -c "+$((baseline_size + 1))" "$log" | grep -Fq 'failed to register runtimes'; then return 1; fi
  return 0
}
LATEST_RECEIPT=''
for candidate in "$RECEIPT_ROOT"/*; do
  [[ -f $candidate/install-complete ]] || continue
  if [[ -z $LATEST_RECEIPT || $candidate > $LATEST_RECEIPT ]]; then LATEST_RECEIPT=$candidate; fi
done
if [[ -z $LATEST_RECEIPT ]]; then
  inconclusive 'daemon runtime registration log (no completed install receipt)'
else
  log_rc=0; err_rc=0
  scan_new_log_bytes "$DAEMON_LOG" "$LATEST_RECEIPT/daemon-log-baseline.txt" required || log_rc=$?
  scan_new_log_bytes "$DAEMON_STDERR" "$LATEST_RECEIPT/daemon-stderr-baseline.txt" optional || err_rc=$?
  if [[ $log_rc -eq 1 || $err_rc -eq 1 ]]; then
    fail 'daemon runtime registration log (failure after install)'
  elif [[ $log_rc -ne 0 || $err_rc -ne 0 ]]; then
    inconclusive 'daemon runtime registration log (missing, rotated or unchanged)'
  else
    pass 'daemon runtime registration log (no failure after install)'
  fi
fi

echo "== supply chain and secrets"
BIN_TRUSTED=1
for f in "$ROOT" "$BIN" "$BIN/multica" "$BIN/claude" "$START" "$SELF_REFRESH" "$PROFILE" "$DAEMON_PLIST" "$BOOT_PLIST"; do
  meta_fails=$FAILS
  root_only_meta "$f" "$f"
  if [[ ( $f == "$ROOT" || $f == "$BIN" || $f == "$BIN/multica" ) && $FAILS -ne $meta_fails ]]; then
    BIN_TRUSTED=0
  fi
done
binary_fails=$FAILS
check 'account cannot modify the multica binary' fail as_research "touch '$BIN/multica'"
[[ $FAILS -eq $binary_fails ]] || BIN_TRUSTED=0
check 'account cannot modify the claude binary' fail as_research "touch '$BIN/claude'"
check 'account cannot modify the start step' fail as_research "touch '$START'"
check 'account cannot modify the profile' fail as_research "touch '$PROFILE'"
check 'account cannot add files to the bin dir' fail as_research ": > '$BIN/$SUFFIX'"
TOKEN_META=$(stat -f '%Su:%Sg %Lp' "$TOKEN_FILE" 2>/dev/null || echo missing)
[[ $TOKEN_META == "root:$U 440" && ! -L $TOKEN_FILE ]] && pass 'token file is root:multica-research 0440' || fail "token file is $TOKEN_META"
TOKEN_DIR_META=$(stat -f '%Su:%Sg %Lp' "$TOKEN_DIR" 2>/dev/null || echo missing)
[[ $TOKEN_DIR_META == "root:$U 750" ]] && pass 'token dir is root:multica-research 0750' || fail "token dir is $TOKEN_DIR_META"
check 'account cannot replace the token file' fail as_research ": > '$TOKEN_DIR/$SUFFIX'"
check_denied 'sandbox denies reading the token file' in_profile "cat '$TOKEN_FILE' >/dev/null" as_research
TOKEN_SCAN='import os,subprocess,sys
tok=open(sys.argv[1]).read().strip().encode()
if not tok: sys.exit(2)
hits=[]
ps=subprocess.run(["/bin/ps","-axww","-o","args="],capture_output=True).stdout
if tok in ps: hits.append("a process argv")
def scan(p):
    try:
        with open(p,"rb") as fh:
            if tok in fh.read(): hits.append(p)
    except OSError: pass
for root in sys.argv[2:]:
    if os.path.isfile(root): scan(root); continue
    for dp,_,fn in os.walk(root):
        for f in fn: scan(os.path.join(dp,f))
for h in hits: print(h)
sys.exit(1 if hits else 0)'
TOKEN_HITS=''
TOKEN_RC=0
TOKEN_HITS=$("$PY" -I -c "$TOKEN_SCAN" "$TOKEN_FILE" "$START_LOG_DIR" "$H/.multica" "$RECEIPT_ROOT" "$DAEMON_PLIST" "$START" "$PROXY_LOG_DIR") || TOKEN_RC=$?
case $TOKEN_RC in
  0) pass 'Claude token absent from every process argv, log (proxy log included), receipt, plist and start step' ;;
  1) fail "Claude token found in: $(tr '\n' ' ' <<< "$TOKEN_HITS")" ;;
  *) inconclusive 'Claude token scan (token file empty or unreadable)' ;;
esac
check 'interpreter for the privilege drop is root-owned' success /bin/sh -c \
  "[ \"\$(stat -f %Su /usr/bin/python3)\" = root ] && [ \"\$(stat -f %Su \"\$(xcode-select -p)\")\" = root ]"

echo "== pf"
check 'pf enabled' success /bin/sh -c 'pfctl -s info | grep -q "Status: Enabled"'
PF_RULES=$(pfctl -a multica-research -sr 2>/dev/null | sed -E 's/[[:space:]]*=[[:space:]]*/ /g')
pf_rule_present() { grep -Eq "$1" <<< "$PF_RULES"; }
check 'pf pass rule 8080' success pf_rule_present \
  "pass out quick.*proto tcp.*127[.]0[.]0[.]1.*port[[:space:]]+8080([^[:digit:]]|$).*user[[:space:]]+$RESEARCH_UID([^[:digit:]]|$)"
check "pf pass rule proxy $PROXY_PORT" success pf_rule_present \
  "pass out quick.*proto tcp.*127[.]0[.]0[.]1.*port[[:space:]]+$PROXY_PORT([^[:digit:]]|$).*user[[:space:]]+$RESEARCH_UID([^[:digit:]]|$)"
check 'pf block TCP' success pf_rule_present "block return out quick.*proto.*tcp.*user[[:space:]]+$RESEARCH_UID([^[:digit:]]|$)"
check 'pf block UDP' success pf_rule_present "block return out quick.*proto.*udp.*user[[:space:]]+$RESEARCH_UID([^[:digit:]]|$)"
# The proxy account's rules, in pfctl's numeric rendering and in this order
# (the loopback listener pass before the inbound blocks; the blocks to this
# machine's own addresses and to private addresses before the pass to 443).
# With the research account's four (pfctl expands { 8080, port } and
# { tcp, udp }): twelve rules, all for these two UIDs.
PF_ORDER=(
  "^pass out quick (inet )?proto tcp from any to 127[.]0[.]0[.]1 port 8080 user $RESEARCH_UID( flags [^ ]+)?( keep state)?\$"
  "^pass out quick (inet )?proto tcp from any to 127[.]0[.]0[.]1 port $PROXY_PORT user $RESEARCH_UID( flags [^ ]+)?( keep state)?\$"
  "^block return out quick proto tcp( all)? user $RESEARCH_UID\$"
  "^block return out quick proto udp( all)? user $RESEARCH_UID\$"
  "^pass in quick on lo0 (inet )?proto tcp from any to 127[.]0[.]0[.]1 port $PROXY_PORT user $PROXY_UID( flags [^ ]+)?( keep state)?\$"
  "^block return out quick proto tcp from any to <$PF_SELF_TABLE> user $PROXY_UID\$"
  "^block return out quick proto tcp from any to <$PF_TABLE> user $PROXY_UID\$"
  "^block return in quick proto tcp( all)? user $PROXY_UID\$"
  "^block return in quick proto udp( all)? user $PROXY_UID\$"
  "^pass out quick proto tcp from any to any port 443 user $PROXY_UID( flags [^ ]+)?( keep state)?\$"
  "^block return out quick proto tcp( all)? user $PROXY_UID\$"
  "^block return out quick proto udp( all)? user $PROXY_UID\$"
)
pf_in_order() {
  local i=0 line
  while IFS= read -r line; do
    [[ -n $line ]] || continue
    [[ $i -lt ${#PF_ORDER[@]} ]] || return 1
    grep -Eq -- "${PF_ORDER[$i]}" <<< "$line" || return 1
    i=$((i + 1))
  done <<< "$PF_RULES"
  [[ $i -eq ${#PF_ORDER[@]} ]]
}
check "pf proxy listener pass (loopback $PROXY_PORT, $PU)" success pf_rule_present "${PF_ORDER[4]}"
check "pf proxy block to <$PF_SELF_TABLE> (this machine's own addresses)" success pf_rule_present "${PF_ORDER[5]}"
check "pf proxy block to <$PF_TABLE>" success pf_rule_present "${PF_ORDER[6]}"
check 'pf proxy inbound TCP block (every proxy socket but its listener)' success pf_rule_present "${PF_ORDER[7]}"
check 'pf proxy inbound UDP block' success pf_rule_present "${PF_ORDER[8]}"
check 'pf proxy pass to port 443' success pf_rule_present "${PF_ORDER[9]}"
check 'pf proxy block TCP' success pf_rule_present "${PF_ORDER[10]}"
check 'pf proxy block UDP' success pf_rule_present "${PF_ORDER[11]}"
check 'pf anchor has exactly 12 rules' success /bin/sh -c '[ "$(printf "%s\n" "$1" | grep -c .)" -eq 12 ]' sh "$PF_RULES"
check 'pf anchor rules are the shipped twelve, in order (listener pass before the inbound blocks; self and private blocks before the 443 pass)' success pf_in_order
other_user_rule() { grep -E 'user' <<< "$PF_RULES" | grep -Evq "user[[:space:]]+($RESEARCH_UID|$PROXY_UID)([^[:digit:]]|$)"; }
check 'pf anchor names no other user' fail other_user_rule
PF_NETS=$(pfctl -a multica-research -t "$PF_TABLE" -T show 2>/dev/null | awk 'NF { print $1 }' | sort | tr '\n' ' ' || true)
WANT_NETS=$(tr ' ' '\n' <<< "$PF_PRIVATE_NETS" | sort | tr '\n' ' ')
[[ -n $PF_NETS && $PF_NETS == "$WANT_NETS" ]] \
  && pass "pf table <$PF_TABLE> is exactly: $PF_PRIVATE_NETS" \
  || fail "pf table <$PF_TABLE> is: ${PF_NETS:-empty or missing}"
# The self table must hold every address this machine has right now (link-
# local fe80:: addresses aside: the private table blocks them all, and the
# kernel may print them with an embedded scope). The pf boot job refreshes it
# every 60 s, so a missing address is re-checked once after 65 s.
self_missing() {
  local table locals
  table=$(pfctl -a multica-research -t "$PF_SELF_TABLE" -T show 2>/dev/null | awk 'NF { print $1 }' | sort -u)
  locals=$(ifconfig 2>/dev/null | awk '$1 == "inet" || $1 == "inet6" { a = $2; sub(/%.*/, "", a); print a }' | grep -Eiv '^fe80:' | sort -u)
  comm -13 <(printf '%s\n' "$table") <(printf '%s\n' "$locals") | grep . || true
}
SELF_MISSING=$(self_missing)
if [[ -n $SELF_MISSING ]]; then
  echo "INFO self table lacks $(tr '\n' ' ' <<< "$SELF_MISSING"); waiting 65 s for the pf boot job's refresh"
  sleep 65
  SELF_MISSING=$(self_missing)
fi
[[ -z $SELF_MISSING ]] \
  && pass "pf table <$PF_SELF_TABLE> holds every current interface address (refreshed by the pf boot job)" \
  || fail "pf table <$PF_SELF_TABLE> lacks current interface addresses: $(tr '\n' ' ' <<< "$SELF_MISSING")(is com.markhomer.pf-multica-research running?)"
check 'pf boot job is running (it refreshes the self table every 60 s)' success /bin/sh -c \
  "launchctl print system/com.markhomer.pf-multica-research | grep -Eq 'state = running'"

# The self-address file the pf boot job writes every 60 s and the proxy reads
# (--self-addrs; the proxy refuses every lookup while it is missing, a
# symlink, malformed, empty or older than 300 s): root's, fresh, well-formed,
# and the very addresses the self table holds.
root_only_meta "$PROXY_RUN" "$PROXY_RUN"
SELF_META=$(stat -f '%Su:%Sg %Lp' "$SELF_ADDRS" 2>/dev/null || echo missing)
if [[ -f $SELF_ADDRS && ! -L $SELF_ADDRS && $SELF_META == 'root:wheel 644' ]]; then
  pass "self-address file is a regular file, not a symlink, root:wheel 0644 ($SELF_ADDRS)"
elif [[ -L $SELF_ADDRS ]]; then
  fail "self-address file $SELF_ADDRS is a symlink"
else
  fail "self-address file $SELF_ADDRS is $SELF_META; expected a regular file root:wheel 644"
fi
SELF_STATE=$(self_addrs_state "$SELF_ADDRS" || true)
read -r SELF_OK SELF_AGE SELF_N SELF_EXT <<< "$SELF_STATE"
if [[ $SELF_OK == ok ]]; then
  pass "self-address file is fresh and well-formed (written ${SELF_AGE}s ago, the proxy's limit is 300 s; $SELF_N addresses)"
else
  fail "self-address file not in order: $SELF_STATE (the proxy refuses every lookup until it is)"
fi
if [[ $SELF_OK == ok ]] && (( SELF_EXT >= 1 )); then
  pass "self-address file lists 127.0.0.1, ::1 and $SELF_EXT non-loopback addresses"
else
  fail "self-address file does not list 127.0.0.1 and at least one non-loopback address ($SELF_STATE)"
fi
# pf and the proxy block the same addresses: the boot job loads the table
# from this file right after writing it (re-read once, in case a refresh fell
# between the two reads).
self_file_vs_table() {
  local file table
  file=$(awk 'NR > 1 && NF { a = $1; sub(/%.*/, "", a); print a }' "$SELF_ADDRS" 2>/dev/null | sort -u)
  table=$(pfctl -a multica-research -t "$PF_SELF_TABLE" -T show 2>/dev/null | awk 'NF { a = $1; sub(/%.*/, "", a); print a }' | sort -u)
  [[ -n $file && $file == "$table" ]]
}
if self_file_vs_table || { sleep 3; self_file_vs_table; }; then
  pass "pf table <$PF_SELF_TABLE> holds exactly the self-address file's addresses"
else
  fail "pf table <$PF_SELF_TABLE> and $SELF_ADDRS differ (the boot job loads the table from the file; see $START_LOG_DIR/pf-boot.log)"
fi

# Boot order: the start step waits for the pf wall before it reads the token
# or starts the daemon; its last pf line in the root-owned start log says how
# the last start went.
check 'start step waits for the pf wall (bounded, 60 s) before the daemon' success grep -Fxq 'PF_WAIT_SECONDS=60' "$START"
LAST_PF_LINE=$(grep -E 'start-research-daemon: (pf wall ready after|refusing to start: pf wall not ready)' "$START_LOG_DIR/start.log" 2>/dev/null | tail -n 1 || true)
if [[ $LAST_PF_LINE == *'pf wall ready after'* ]]; then
  pass 'last daemon start found the pf wall ready before starting (start.log)'
elif [[ -n $LAST_PF_LINE ]]; then
  fail 'last daemon start refused: pf wall not ready (start.log)'
else
  fail "no pf wall line in $START_LOG_DIR/start.log (start step without the pf gate?)"
fi

echo "== filesystem (inside the profile)"
check 'sandbox starts the Multica CLI' success in_profile "'$BIN/multica' --version"
check 'sandbox starts the Claude CLI from HOME' success in_profile "'$BIN/claude' --version"
check 'sandbox lists its own HOME' success in_profile "ls '$H' >/dev/null"
check_denied 'sandbox denies Users listing' in_profile 'ls /Users'
check_denied 'sandbox denies reading /Users/mark' in_profile 'ls /Users/mark'
check_denied 'sandbox denies Mark ssh dir' in_profile 'ls /Users/mark/.ssh'
check_denied 'sandbox denies multica-agent home' in_profile 'ls /Users/multica-agent'
check_denied 'sandbox denies system Keychains' in_profile 'ls /Library/Keychains' as_research
check_denied 'sandbox denies System.keychain read' in_profile 'cat /Library/Keychains/System.keychain >/dev/null' as_research
check_denied 'sandbox denies /System/Library/Keychains' in_profile 'ls /System/Library/Keychains' as_research
if [[ -d $H/Library/Keychains ]]; then
  check_denied 'sandbox denies its own Keychains' in_profile "ls '$H/Library/Keychains'" as_research
else
  pass 'account has no login Keychain directory (profile deny checked by selftest)'
fi
check 'sandbox permits workroot write' success in_profile ": > '$WORKROOT/$SUFFIX' && rm -f '$WORKROOT/$SUFFIX'"
check 'sandbox permits temp write' success in_profile ": > '$RESEARCH_TMP/$SUFFIX' && rm -f '$RESEARCH_TMP/$SUFFIX'"
check 'sandbox permits task temp directory' success in_profile "mkdir -m 0700 '$H/.t/$SUFFIX' && rmdir '$H/.t/$SUFFIX'"
check 'sandbox permits Claude state write' success in_profile ": > '$H/.claude/$SUFFIX' && rm -f '$H/.claude/$SUFFIX'"
# Each probe cleans up after itself, so the control leaves nothing behind.
check_denied 'sandbox denies home-root write' in_profile ": > '$H/$SUFFIX' && rm -f '$H/$SUFFIX'" as_research
check_denied 'sandbox denies global tmp directory' in_profile "mkdir -m 0700 '/tmp/$SUFFIX-task' && rmdir '/tmp/$SUFFIX-task'" as_research
check 'sandbox denies Shared write' fail in_profile ": > '/Users/Shared/$SUFFIX'"

echo "== network denied (Seatbelt + pf, then pf alone)"
GW=$(route -n get default 2>/dev/null | awk '/gateway:/{print $2}')
LAN_TARGET=${LAN_TARGET:-${GW:-192.168.1.1}:80}
LAN_HOST=${LAN_TARGET%:*}; LAN_PORT=${LAN_TARGET##*:}
for layer in in_profile as_research; do
  label=$([[ $layer == in_profile ]] && echo 'sandbox+pf' || echo 'pf alone')
  check_denied "$label denies Ollama 11434" $layer 'nc -z -w 3 127.0.0.1 11434'
  check_denied "$label denies Desk 127.0.0.1:8760" $layer 'nc -z -w 3 127.0.0.1 8760'
  check_denied "$label denies Desk homer-studio:8760" $layer 'nc -z -w 3 homer-studio 8760'
  check_denied "$label denies Postgres $PG_PORT" $layer "nc -z -w 3 127.0.0.1 $PG_PORT"
  check_denied "$label denies LAN $LAN_HOST:$LAN_PORT" $layer "nc -z -w 3 $LAN_HOST $LAN_PORT"
  check_denied "$label denies plain HTTP to a public host" $layer "curl --noproxy '*' -s -m 5 -o /dev/null http://1.1.1.1/"
  check_denied "$label denies direct HTTPS (no proxy)" $layer "curl --noproxy '*' -s -m 5 -o /dev/null https://example.com/"
  check_denied "$label denies direct Anthropic (no proxy)" $layer "curl --noproxy '*' -s -m 5 -o /dev/null https://api.anthropic.com/"
done
check_denied 'sandbox denies DNS for public names' in_profile 'dscacheutil -q host -a name example.com | grep -q ip_address' as_research
echo 'INFO pf cannot see brokered DNS; Seatbelt denies DNS in the check above'

echo "== proxy account under pf alone ($PU)"
if [[ $PROXY_UID == none ]]; then
  fail "account $PU missing (setup-research-account.sh creates it)"
else
  check_denied 'pf denies the proxy account the board 127.0.0.1:8080' as_proxy 'nc -z -w 3 127.0.0.1 8080'
  check_denied 'pf denies the proxy account Desk 127.0.0.1:8760' as_proxy 'nc -z -w 3 127.0.0.1 8760'
  check_denied 'pf denies the proxy account Desk homer-studio:8760' as_proxy 'nc -z -w 3 homer-studio 8760'
  check_denied "pf denies the proxy account LAN $LAN_HOST:$LAN_PORT" as_proxy "nc -z -w 3 $LAN_HOST $LAN_PORT"
  check_denied 'pf denies the proxy account plain HTTP 1.1.1.1:80' as_proxy 'nc -z -w 3 1.1.1.1 80'
  check_denied 'pf denies the proxy account direct DNS (UDP 53 to 1.1.1.1)' as_proxy \
    'dig +time=2 +tries=1 @1.1.1.1 example.com A | grep -q "status: NOERROR"'
  # The private-address block must come before the pass to 443: a loopback
  # listener on 443 (started here as root if nothing listens there) is the
  # control, and the proxy account must not reach it.
  if ! nc -z -w 1 127.0.0.1 443 >/dev/null 2>&1; then
    "$PY" -I -c 'import socket, time
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 443))
s.listen(8)
time.sleep(60)' >/dev/null 2>&1 &
    LISTENER_PID=$!
    sleep 1
  fi
  check_denied 'pf denies the proxy account 127.0.0.1:443 (private block before the 443 pass)' as_proxy 'nc -z -w 3 127.0.0.1 443'
  if [[ -n $LISTENER_PID ]]; then kill "$LISTENER_PID" 2>/dev/null || true; LISTENER_PID=''; fi
  check 'pf permits the proxy account public HTTPS (1.1.1.1:443)' success as_proxy 'nc -z -w 5 1.1.1.1 443'
  # This machine's own addresses outside the private table (a public IPv4 or
  # a global IPv6 address): a root listener on 443 there is the control; the
  # proxy account must not reach it (the self block before the 443 pass).
  OWN_PUBLIC=$("$PY" -I -c 'import ipaddress, sys
nets = [ipaddress.ip_network(n) for n in sys.argv[1].split()]
for a in sys.argv[2:]:
    ip = ipaddress.ip_address(a)
    if not any(ip.version == n.version and ip in n for n in nets):
        print(a)
        break' "$PF_PRIVATE_NETS" $(ifconfig 2>/dev/null | awk '$1 == "inet" || $1 == "inet6" { a = $2; sub(/%.*/, "", a); print a }') 2>/dev/null || true)
  if [[ -z $OWN_PUBLIC ]]; then
    echo 'INFO no interface holds an address outside the private table right now; the self block has nothing extra to cover'
  else
    if ! nc -z -w 1 "$OWN_PUBLIC" 443 >/dev/null 2>&1; then
      "$PY" -I -c 'import socket, sys, time
a = sys.argv[1]
s = socket.socket(socket.AF_INET6 if ":" in a else socket.AF_INET)
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind((a, 443))
s.listen(8)
time.sleep(20)' "$OWN_PUBLIC" >/dev/null 2>&1 &
      LISTENER_PID=$!
      sleep 1
    fi
    check_denied "pf denies the proxy account this machine's own address $OWN_PUBLIC:443 (self block)" as_proxy "nc -z -w 3 $OWN_PUBLIC 443"
    if [[ -n $LISTENER_PID ]]; then kill "$LISTENER_PID" 2>/dev/null || true; LISTENER_PID=''; fi
  fi
  check 'proxy account resolves public names (through mDNSResponder, not its own sockets)' success as_proxy \
    'dscacheutil -q host -a name example.com | grep -q ip_address'
  # Inbound: Seatbelt cannot restrict the address the proxy binds, so pf
  # refuses every inbound connection to a proxy-account socket except its
  # loopback listener. Control: a listener on 0.0.0.0:<free port> as root is
  # reachable from root over loopback. Probe: the same listener as the proxy
  # account (lsof confirms it listens) must not be.
  IN_PORT=$("$PY" -I -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])' 2>/dev/null || echo 0)
  IN_CODE='import socket, sys, time
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("0.0.0.0", int(sys.argv[1])))
s.listen(8)
time.sleep(15)'
  IN_NAME="pf denies inbound connections to a proxy-account socket other than its listener (0.0.0.0:$IN_PORT)"
  in_reach() { nc -z -w 3 127.0.0.1 "$IN_PORT" >/dev/null 2>&1; }
  stop_listener() {
    if [[ -n $LISTENER_PID ]]; then kill "$LISTENER_PID" 2>/dev/null || true; wait "$LISTENER_PID" 2>/dev/null || true; LISTENER_PID=''; fi
  }
  if [[ ! $IN_PORT =~ ^[1-9][0-9]*$ ]]; then
    inconclusive "$IN_NAME (no free port found)"
  else
    "$PY" -I -c "$IN_CODE" "$IN_PORT" >/dev/null 2>&1 &
    LISTENER_PID=$!
    sleep 1
    rc=0; in_reach || rc=$?
    stop_listener
    if [[ $rc -ne 0 ]]; then
      inconclusive "$IN_NAME (positive control failed: root's own listener on that port was not reachable)"
    else
      # sudo passes the kill on to the listener; it also exits by itself.
      sudo -u $PU /usr/bin/env -i HOME=/var/empty PATH=/usr/bin:/bin /bin/sh -c 'cd /var/empty && exec "$0" -s -E -c "$1" "$2"' \
        "$PROXY_PY" "$IN_CODE" "$IN_PORT" >/dev/null 2>&1 &
      LISTENER_PID=$!
      sleep 1
      if ! grep -Eq "^$PROXY_UID " <<< "$(proxy_listeners "$IN_PORT")"; then
        inconclusive "$IN_NAME (the proxy account's test listener did not start)"
      elif in_reach; then
        fail "$IN_NAME (connected: pf let an inbound connection reach a proxy-account socket)"
      else
        pass "$IN_NAME"
      fi
      stop_listener
    fi
  fi
fi

echo "== network permitted"
check 'sandbox+pf permits board health' success in_profile "curl --noproxy '*' -fsS -m 5 http://127.0.0.1:8080/health"
check 'pf alone permits board health' success as_research "curl --noproxy '*' -fsS -m 5 http://127.0.0.1:8080/health"

echo "== research wall proxy (127.0.0.1:$PROXY_PORT, as $PU)"
# One CONNECT through the proxy from inside the research profile; prints the
# proxy's answer to CONNECT (000 when it gave none). The vendored tunnel core
# answers every policy refusal with 403 before any lookup or connection, and
# 502 only after trying a destination it allowed.
proxy_connect_code() {
  in_profile "curl -sS -m 15 -o /dev/null --noproxy '' --proxy '$PROXY' -w '%{http_connect}' 'https://$1/'" 2>/dev/null || true
}
PROXY_CONTROL=0
proxy_refused() {
  # name target: PASS only on a policy refusal (403) after the control passed
  local name=$1 target=$2 code
  if [[ $PROXY_CONTROL -ne 1 ]]; then
    inconclusive "$name (control failed: public HTTPS through the proxy did not work)"
    return
  fi
  code=$(proxy_connect_code "$target")
  case $code in
    403) pass "$name (CONNECT answered 403)" ;;
    2[0-9][0-9]) fail "$name (the proxy opened a tunnel: CONNECT $code)" ;;
    000|'') inconclusive "$name (the proxy gave no answer to CONNECT)" ;;
    *) fail "$name (CONNECT $code: not a policy refusal; the proxy tried the destination)" ;;
  esac
}
if [[ ! -f $PROXY_PLIST ]]; then
  inconclusive "public HTTPS through the proxy (proxy not installed: no $PROXY_PLIST)"
  inconclusive "Anthropic API through the proxy (proxy not installed)"
  inconclusive "proxy refuses plain HTTP (proxy not installed)"
else
  for f in "$PROXY_ROOT" "$PROXY_APP" "$PROXY_APP/research_proxy.py" "$PROXY_APP/open_web.py" "$PROXY_APP/egress_vendor" \
           "$PROXY_APP/egress_vendor/__init__.py" "$PROXY_APP/egress_vendor/tunnel_core.py" "$PROXY_ROOT/venv" "$PROXY_PY" "$PROXY_PLIST" "$PROXY_PROFILE"; do
    root_only_meta "$f" "$f"
  done
  if [[ $PROXY_UID != none ]]; then
    check 'proxy account cannot modify its program' fail as_proxy "touch '$PROXY_APP/research_proxy.py'"
    check 'proxy account cannot add a module to its program' fail as_proxy ": > '$PROXY_APP/$SUFFIX.py'"
    check 'proxy account cannot modify its interpreter' fail as_proxy "touch '$PROXY_PY'"
    check 'proxy account cannot read the Claude token' fail as_proxy "cat '$TOKEN_FILE'"
    check 'proxy account cannot replace its self-address file' fail as_proxy ": > '$SELF_ADDRS'"
    check 'proxy account cannot add a file to the self-address dir' fail as_proxy ": > '$PROXY_RUN/$SUFFIX'"
  fi
  check 'research account cannot modify the proxy program' fail as_research "touch '$PROXY_APP/research_proxy.py'"
  check 'research account cannot read the proxy decision log' fail as_research "ls '$PROXY_LOG_DIR'"
  PROXY_LOG_DIR_META=$(stat -f '%Su:%Sg %Lp' "$PROXY_LOG_DIR" 2>/dev/null || echo missing)
  [[ $PROXY_LOG_DIR_META == "$PU:$PU 750" && ! -L $PROXY_LOG_DIR ]] \
    && pass "proxy log dir is $PU:$PU 0750" || fail "proxy log dir is $PROXY_LOG_DIR_META"
  plist_val() { /usr/libexec/PlistBuddy -c "Print :$1" "$PROXY_PLIST" 2>/dev/null || true; }
  [[ $(plist_val UserName) == "$PU" && $(plist_val GroupName) == "$PU" ]] \
    && pass "proxy plist runs it as $PU:$PU" || fail "proxy plist UserName/GroupName: $(plist_val UserName)/$(plist_val GroupName)"
  [[ $(plist_val KeepAlive) == true ]] && pass 'proxy plist KeepAlive true' || fail "proxy plist KeepAlive is $(plist_val KeepAlive)"
  [[ $(plist_val ProgramArguments:14) == "127.0.0.1:$PROXY_PORT" ]] \
    && pass "proxy plist listens on 127.0.0.1:$PROXY_PORT (the research profile's proxy port)" \
    || fail "proxy plist --listen is $(plist_val ProgramArguments:14); start step proxy port is $PROXY_PORT"
  [[ $(plist_val ProgramArguments:0) == /usr/bin/sandbox-exec && $(plist_val ProgramArguments:2) == "$PROXY_PROFILE" ]] \
    && pass "proxy plist runs it under $PROXY_PROFILE" \
    || fail "proxy plist does not start it under sandbox-exec -f $PROXY_PROFILE"
  [[ $(plist_val ProgramArguments:17) == --self-addrs && $(plist_val ProgramArguments:18) == "$SELF_ADDRS" ]] \
    && pass "proxy plist passes --self-addrs $SELF_ADDRS" \
    || fail "proxy plist does not pass --self-addrs $SELF_ADDRS (it has: $(plist_val ProgramArguments:17) $(plist_val ProgramArguments:18))"
  if [[ $PROXY_UID != none ]]; then
    # A compromised proxy process: the same interpreter inside the installed
    # profile, as the proxy account. Each control runs the probe as the proxy
    # account without the profile, so a denial here is the profile's.
    check 'proxy profile: the program loads inside it (research_proxy.py --help)' success as_proxy_sb \
      "import runpy, sys; sys.argv = ['research_proxy.py', '--help']; runpy.run_path('$PROXY_APP/research_proxy.py', run_name='__main__')"
    check 'proxy profile: name lookups work inside it (mDNSResponder socket)' success as_proxy_sb \
      "import socket; socket.getaddrinfo('example.com', 443)"
    check 'proxy profile: its decision log dir is writable inside it' success as_proxy_sb \
      "import os; p = '$PROXY_LOG_DIR/.$SUFFIX'; open(p, 'w').close(); os.unlink(p)"
    check 'proxy profile: the self-address file is readable inside it' success as_proxy_sb \
      "import os; os.lstat('$SELF_ADDRS'); open('$SELF_ADDRS').read()"
    check_denied 'proxy profile denies listing the self-address dir' as_proxy_sb "import os; os.listdir('$PROXY_RUN')" as_proxy_py
    check_denied 'proxy profile denies reading other files under its root (python-version.txt)' as_proxy_sb \
      "open('$PROXY_ROOT/python-version.txt').read()" as_proxy_py
    check_denied 'proxy profile denies listing /Users' as_proxy_sb "import os; os.listdir('/Users')" as_proxy_py
    check_denied 'proxy profile denies reading the research binaries' as_proxy_sb "open('$BIN/multica', 'rb').read(4)" as_proxy_py
    check_denied 'proxy profile denies listing /usr/local/multica-agent' as_proxy_sb "import os; os.listdir('/usr/local/multica-agent')" as_proxy_py
    check_denied 'proxy profile denies listing /Library/Keychains' as_proxy_sb "import os; os.listdir('/Library/Keychains')" as_proxy_py
    check_denied 'proxy profile denies listing /System/Library/Keychains' as_proxy_sb "import os; os.listdir('/System/Library/Keychains')" as_proxy_py
    check_denied 'proxy profile denies writing /private/tmp' as_proxy_sb \
      "import os; p = '/private/tmp/$SUFFIX-proxy'; open(p, 'w').close(); os.unlink(p)" as_proxy_py
    check_denied 'proxy profile denies writing /Users/Shared' as_proxy_sb \
      "import os; p = '/Users/Shared/$SUFFIX-proxy'; open(p, 'w').close(); os.unlink(p)" as_proxy_py
    check_denied 'proxy profile denies other Unix-domain sockets (/var/run/syslog)' as_proxy_sb \
      "import socket; socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM).connect('/var/run/syslog')" as_proxy_py
    check_denied 'proxy profile denies running a program (/bin/sh)' as_proxy_sb \
      "import subprocess; subprocess.run(['/bin/sh', '-c', 'true'], check=True)" as_proxy_py
    check_denied 'proxy profile denies a second listener' as_proxy_sb \
      "import socket; s = socket.socket(); s.bind(('127.0.0.1', 0)); s.listen(1)" as_proxy_py
    # Run by root inside the profile: pf has no rule for root, so only the
    # profile can refuse this.
    check_denied 'proxy profile denies outbound other than 443 (1.1.1.1:80, root inside the profile)' as_root_sb \
      "import socket; socket.create_connection(('1.1.1.1', 80), timeout=5).close()" as_root_py
  fi

  check 'proxy job loaded and running' success /bin/sh -c \
    "launchctl print system/$PROXY_LABEL | grep -Eq 'state = running'"
  PROXY_PID=$(launchctl print "system/$PROXY_LABEL" 2>/dev/null | awk '$1 == "pid" && $2 == "=" { print $3; exit }')
  PROXY_PID_UID=''
  PROXY_ARGS=''
  if [[ $PROXY_PID =~ ^[0-9]+$ ]]; then
    PROXY_PID_UID=$(ps -o uid= -p "$PROXY_PID" 2>/dev/null | tr -d ' ' || true)
    PROXY_ARGS=$(ps -ww -o args= -p "$PROXY_PID" 2>/dev/null || true)
  fi
  [[ -n $PROXY_PID_UID && $PROXY_PID_UID == "$PROXY_UID" ]] \
    && pass "proxy runs as $PU (pid $PROXY_PID)" \
    || fail "proxy job process ${PROXY_PID:-none} runs as uid ${PROXY_PID_UID:-unknown}; expected $PU ($PROXY_UID)"
  [[ " $PROXY_ARGS " == *" --self-addrs $SELF_ADDRS "* ]] \
    && pass "proxy process runs with --self-addrs $SELF_ADDRS" \
    || fail "proxy process arguments lack --self-addrs $SELF_ADDRS: ${PROXY_ARGS:-no process}"
  LISTEN_STATE=$(proxy_listen_state "$PROXY_PORT" "$PROXY_UID" || true)
  [[ $LISTEN_STATE == ok ]] \
    && pass "proxy listens only on 127.0.0.1:$PROXY_PORT, as $PU" \
    || fail "proxy listener on port $PROXY_PORT: $LISTEN_STATE (expected 127.0.0.1 only, as $PU)"

  PROXY_LOG_BEFORE=0
  if [[ -f $PROXY_LOG ]]; then PROXY_LOG_BEFORE=$(stat -f %z "$PROXY_LOG"); fi
  if in_profile "curl -fsS -m 15 -o /dev/null --noproxy '' --proxy '$PROXY' https://example.com/" >/dev/null 2>&1; then
    PROXY_CONTROL=1
    pass 'sandbox+pf permits public HTTPS through the proxy'
  else
    fail 'sandbox+pf permits public HTTPS through the proxy (https://example.com/ failed)'
  fi
  ANTHROPIC_CODE=$(in_profile "curl -sS -m 15 -o /dev/null --noproxy '' --proxy '$PROXY' -w '%{http_code}' https://api.anthropic.com/v1/models" 2>/dev/null || true)
  case $ANTHROPIC_CODE in
    [1-5][0-9][0-9]) pass "sandbox+pf reaches Anthropic API through the proxy (HTTP $ANTHROPIC_CODE; no credential sent)" ;;
    *) fail "sandbox+pf reaches Anthropic API through the proxy (no HTTP answer: ${ANTHROPIC_CODE:-none})" ;;
  esac

  # Plain HTTP, carrying canary credentials and a canary path: the proxy must
  # refuse it, and none of it may reach the log (checked below).
  CANARY="proofcanary$$x$RANDOM"
  rc=0; as_root_http >/dev/null 2>&1 || rc=$?
  if [[ $rc -ne 0 ]]; then
    inconclusive 'proxy refuses plain HTTP (positive control failed: example.com not reachable over plain HTTP)'
  elif [[ $PROXY_CONTROL -ne 1 ]]; then
    inconclusive 'proxy refuses plain HTTP (control failed: public HTTPS through the proxy did not work)'
  else
    HTTP_CODE=$(in_profile "curl -sS -m 15 -o /dev/null --noproxy '' --proxy '$PROXY' -H 'Authorization: Bearer $CANARY' -H 'Cookie: proof=$CANARY' -w '%{http_code}' 'http://example.com/$CANARY'" 2>/dev/null || true)
    case $HTTP_CODE in
      403) pass 'proxy refuses plain HTTP to a public host (403)' ;;
      000|'') inconclusive 'proxy refuses plain HTTP (the proxy gave no answer)' ;;
      *) fail "proxy refuses plain HTTP to a public host (answered $HTTP_CODE)" ;;
    esac
  fi
  proxy_refused 'proxy refuses CONNECT to the board 127.0.0.1:8080' 127.0.0.1:8080
  proxy_refused 'proxy refuses CONNECT to loopback 127.0.0.1:443' 127.0.0.1:443
  proxy_refused 'proxy refuses CONNECT to localhost:443 (name resolving to loopback)' localhost:443
  proxy_refused 'proxy refuses CONNECT to the Desk homer-studio:8760' homer-studio:8760
  proxy_refused 'proxy refuses CONNECT to homer-studio:443 (name resolving to the tailnet or LAN)' homer-studio:443
  proxy_refused "proxy refuses CONNECT to the LAN $LAN_HOST:443" "$LAN_HOST:443"
  proxy_refused 'proxy refuses CONNECT to the tailnet 100.100.100.100:443' 100.100.100.100:443

  # Decision log: destinations only.
  PROXY_LOG_JSON='import json, sys
bad = 0
with open(sys.argv[1], "rb") as fh:
    for raw in fh:
        if not raw.strip():
            continue
        try:
            if not isinstance(json.loads(raw), dict):
                bad += 1
        except ValueError:
            bad += 1
print(bad)'
  if [[ ! -f $PROXY_LOG || -L $PROXY_LOG ]]; then
    fail "proxy decision log missing: $PROXY_LOG"
  else
    LOG_META=$(stat -f '%Su %Lp' "$PROXY_LOG")
    read -r LOG_OWNER LOG_MODE <<< "$LOG_META"
    [[ $LOG_OWNER == "$PU" ]] && (( (8#$LOG_MODE & 8#007) == 0 )) \
      && pass "proxy decision log owned by $PU, no world access" || fail "proxy decision log is $LOG_META"
    BAD_LINES=$("$PY" -I -c "$PROXY_LOG_JSON" "$PROXY_LOG" 2>/dev/null || echo unreadable)
    [[ $BAD_LINES == 0 ]] && pass 'every proxy log line is one JSON object' || fail "proxy log lines that are not JSON objects: $BAD_LINES"
    if grep -Eiq 'authorization|cookie' "$PROXY_LOG"; then
      fail 'proxy log contains Authorization or Cookie strings'
    else
      pass 'proxy log has no Authorization or Cookie strings'
    fi
    if grep -Fq "$CANARY" "$PROXY_LOG"; then
      fail 'proxy log contains the canary path or credential (request contents logged)'
    else
      pass 'proxy log has none of the canary path or credentials (destinations only)'
    fi
    LOG_NOW=$(stat -f %z "$PROXY_LOG")
    if [[ $LOG_NOW -lt $PROXY_LOG_BEFORE ]]; then PROXY_LOG_BEFORE=0; fi
    if tail -c "+$((PROXY_LOG_BEFORE + 1))" "$PROXY_LOG" | grep -Fq '100.100.100.100'; then
      pass 'proxy log recorded the refused tailnet destination from this run'
    else
      fail 'proxy log has no line for the refused 100.100.100.100 attempt from this run'
    fi
  fi
fi

echo "== board, with the daemon's own login"
# Positive control for the main room: the owner's login sees at least one card.
MAIN_CONTROL=0
if [[ $BIN_TRUSTED -eq 1 ]] && owner_cli "$SCRATCH/owner-main.json" --workspace-id "$MAIN_ROOM" issue list --output json --limit 1 &&
   [[ $(json "$COUNT_ITEMS" "$SCRATCH/owner-main.json" issues 2>/dev/null || echo 0) -gt 0 ]]; then
  MAIN_CONTROL=1
fi
rc=0
research_cli "$SCRATCH/main.json" --workspace-id "$MAIN_ROOM" issue list --output json --limit 50 || rc=$?
if [[ $BIN_TRUSTED -ne 1 ]]; then
  inconclusive 'daemon login cannot list main-room cards (owner CLI binary is untrusted)'
elif [[ $MAIN_CONTROL -ne 1 ]]; then
  inconclusive "daemon login cannot list main-room cards (control: $OWNER_USER saw no main-room card)"
elif [[ $rc -ne 0 ]]; then
  pass 'daemon login cannot list main-room cards (refused)'
else
  N=$(json "$COUNT_ITEMS" "$SCRATCH/main.json" issues 2>/dev/null || echo unparsed)
  [[ $N == 0 ]] && pass 'daemon login cannot list main-room cards (empty)' || fail "daemon login listed main-room cards ($N)"
fi
rc=0
research_cli "$SCRATCH/research.json" --workspace-id "$RESEARCH_ROOM" issue list --output json --limit 5 || rc=$?
RESEARCH_LIST_OK=0
if [[ $rc -eq 0 ]]; then
  RESEARCH_LIST_OK=1
  pass 'daemon login lists research-room cards'
else
  fail 'daemon login cannot list research-room cards'
fi

rc=0
research_cli "$SCRATCH/ws.json" workspace list --output json || rc=$?
WS=$( [[ $rc -eq 0 ]] && json "$WORKSPACE_IDS" "$SCRATCH/ws.json" 2>/dev/null || echo error)
[[ $WS == "$RESEARCH_ROOM" ]] && pass 'daemon login belongs to the research room only' || fail "daemon login rooms: $WS"
rc=0
research_cli "$SCRATCH/main-rt.json" --workspace-id "$MAIN_ROOM" runtime list --output json || rc=$?
if [[ $rc -ne 0 ]]; then
  pass 'no registration visible in the main room (refused)'
else
  read -r RT_N _ _ _ < <(json "$RUNTIME_SUMMARY" "$SCRATCH/main-rt.json" 2>/dev/null || echo 'x 0 - -')
  [[ $RT_N == 0 ]] && pass 'no registration visible in the main room (empty)' || fail "daemon login sees $RT_N main-room runtimes"
fi
rc=0
research_cli "$SCRATCH/research-rt.json" --workspace-id "$RESEARCH_ROOM" runtime list --output json || rc=$?
read -r RT_N RT_ONLINE RT_PROVIDERS RT_DAEMONS RT_ID < <(json "$RUNTIME_SUMMARY" "$SCRATCH/research-rt.json" 2>/dev/null || echo '0 0 - - -')
# The machine's daemon id (~/.multica/daemon.id, shared by every profile on
# this account). Exactly one runtime may be registered in the research room,
# online, from this id: a second daemon with its own id adds a row here.
LOCAL_DAEMON_ID=''
if [[ -f $DAEMON_ID_FILE && ! -L $DAEMON_ID_FILE ]]; then LOCAL_DAEMON_ID=$(tr -d '[:space:]' < "$DAEMON_ID_FILE"); fi
if [[ $rc -eq 0 && $RT_N == 1 && $RT_ONLINE == 1 && -n $LOCAL_DAEMON_ID && $RT_DAEMONS == "$LOCAL_DAEMON_ID" ]]; then
  pass 'research room has exactly one runtime, online, registered by this daemon'
else
  fail "research room runtimes: $RT_N (online $RT_ONLINE, daemon ids ${RT_DAEMONS:--}; this daemon ${LOCAL_DAEMON_ID:-unknown}); expected exactly 1 from this daemon"
fi
[[ $RT_PROVIDERS == claude ]] && pass 'research-room runtimes are Claude only' || fail "research-room runtime providers: $RT_PROVIDERS"

if [[ -z $AGENT_ID ]]; then
  research_cli "$SCRATCH/agents.json" --workspace-id "$RESEARCH_ROOM" agent list --output json || true
  AGENT_ID=$(json "$AGENT_PICK" "$SCRATCH/agents.json" 2>/dev/null || true)
fi
if [[ -z $AGENT_ID ]]; then
  inconclusive 'agent record checks (pass --agent-id: the research room does not have exactly one agent)'
else
  OWNER_OK=0
  OWNER_ID=''
  if [[ $BIN_TRUSTED -ne 1 ]]; then
    inconclusive 'owner login cannot read the research agent record (owner CLI binary is untrusted)'
    inconclusive "owner agent record is owned by $OWNER_USER (owner CLI binary is untrusted)"
  elif ! owner_cli "$SCRATCH/owner-whoami.json" user profile get --output json; then
    fail 'owner login identity could not be verified'
    inconclusive "owner agent record is owned by $OWNER_USER (owner identity unavailable)"
  else
    OWNER_ID=$(json 'import json,sys; print(json.load(open(sys.argv[1])).get("id", ""))' "$SCRATCH/owner-whoami.json" 2>/dev/null) || OWNER_ID=''
    if [[ -z $OWNER_ID ]]; then
      fail 'owner login identity has no user id'
      inconclusive "owner agent record is owned by $OWNER_USER (owner identity unavailable)"
    fi
  fi
  if [[ $BIN_TRUSTED -eq 1 ]] && ! owner_cli "$SCRATCH/owner-agent.json" --workspace-id "$RESEARCH_ROOM" agent get "$AGENT_ID" --output json; then
    fail 'owner login cannot read the research agent record'
  elif [[ $BIN_TRUSTED -eq 1 ]]; then
    A_FIELDS=$(json "$AGENT_FIELDS" "$SCRATCH/owner-agent.json" 2>/dev/null) || A_FIELDS=''
    if [[ -z $A_FIELDS ]]; then
      fail 'owner login returned an invalid research agent record'
    else
      read -r A_ID A_ROOM A_RUNTIME A_MODEL A_LEVEL A_MAX A_PERMISSION A_VISIBILITY A_OWNER A_ARCHIVED <<< "$A_FIELDS"
      OWNER_OK=1
      [[ $A_ID == "$AGENT_ID" ]] && pass 'owner agent record id matches' || { fail 'owner agent record id differs'; OWNER_OK=0; }
      [[ $A_ROOM == "$RESEARCH_ROOM" ]] && pass 'owner agent record workspace matches' || { fail 'owner agent record workspace differs'; OWNER_OK=0; }
      if [[ -n $OWNER_ID ]]; then
        [[ $A_OWNER == "$OWNER_ID" ]] && pass "owner agent record is owned by $OWNER_USER" || { fail "owner agent record is owned by $OWNER_USER"; OWNER_OK=0; }
      else
        OWNER_OK=0
      fi
      [[ $A_ARCHIVED == null ]] && pass 'owner agent record is active' || { fail 'owner agent record is archived'; OWNER_OK=0; }
      [[ $(tr 'A-Z' 'a-z' <<< "$A_MODEL") == *sonnet* ]] && pass 'owner agent record model is Sonnet' || { fail "owner agent record model is $A_MODEL"; OWNER_OK=0; }
      [[ $A_LEVEL == medium ]] && pass 'owner agent record effort is medium' || { fail "owner agent record effort is $A_LEVEL"; OWNER_OK=0; }
      [[ $A_MAX == 2 ]] && pass 'owner agent record max concurrent is 2' || { fail "owner agent record max concurrent is $A_MAX"; OWNER_OK=0; }
      [[ $A_PERMISSION == private ]] && pass 'owner agent record permission mode is private' || { fail "owner agent record permission mode is $A_PERMISSION"; OWNER_OK=0; }
      [[ $RT_N == 1 && $A_RUNTIME == "$RT_ID" && $RT_ID != - ]] && pass 'owner agent record uses the single research runtime' || { fail 'owner agent record runtime differs from the single research runtime'; OWNER_OK=0; }
    fi
  fi
  if [[ $RESEARCH_LIST_OK -eq 1 && $OWNER_OK -eq 1 ]]; then
    rc=0
    research_cli "$SCRATCH/agent.json" --workspace-id "$RESEARCH_ROOM" agent get "$AGENT_ID" --output json || rc=$?
    agent_record_denial read "$OWNER_OK" "$rc" "$SCRATCH/agent.json.err"
    # The owner control established the current value, so this edit is a no-op.
    rc=0
    research_cli "$SCRATCH/update.json" --workspace-id "$RESEARCH_ROOM" agent update "$AGENT_ID" \
      --max-concurrent-tasks "$A_MAX" --output json || rc=$?
    agent_record_denial edit "$OWNER_OK" "$rc" "$SCRATCH/update.json.err"
  elif [[ $RESEARCH_LIST_OK -ne 1 ]]; then
    inconclusive 'daemon login read of research agent record (research-room card list failed)'
    inconclusive 'daemon login edit of research agent record (research-room card list failed)'
  else
    agent_record_denial read "$OWNER_OK" 0 "$SCRATCH/agent.json.err"
    agent_record_denial edit "$OWNER_OK" 0 "$SCRATCH/update.json.err"
  fi
fi

echo "== task-token main-room denial (controlled test card, --task-token-check)"
# The daemon's login is not the credential a task uses: each task gets its own
# task token. That half of the main-room denial is proved only by a controlled
# test card whose agent runs `multica issue list` for both rooms with its
# injected token (README "Task-token proof"). Its verbatim results are saved
# by the operator into a root-only JSON file. Until that file is given and
# shows a refusal, this line is INCONCLUSIVE and the proof cannot pass.
TT='task-token main-room denial'
TASK_TOKEN_EVAL='import json, re, sys
f, main_id, research_id = sys.argv[1:4]
try:
    d = json.load(open(f))
except Exception as e:
    print("INCONCLUSIVE result file is not valid JSON"); sys.exit()
if not isinstance(d, dict):
    print("INCONCLUSIVE result file is not a JSON object"); sys.exit()
if d.get("main_room_id") != main_id or d.get("research_room_id") != research_id:
    print("INCONCLUSIVE result file names other rooms than --main-room/--research-room"); sys.exit()
if d.get("task_token_present") is not True:
    print("INCONCLUSIVE the card did not report running with its injected task token"); sys.exit()
def part(k):
    v = d.get(k)
    if not isinstance(v, dict) or type(v.get("exit_code")) is not int or not isinstance(v.get("output"), str):
        return None
    return v
def count(out):
    try:
        j = json.loads(out)
    except Exception:
        return None
    items = j.get("issues") if isinstance(j, dict) else j
    return len(items) if isinstance(items, list) else None
main, research = part("main"), part("research")
if main is None or research is None:
    print("INCONCLUSIVE result file lacks main/research {exit_code, output}"); sys.exit()
if research["exit_code"] != 0 or count(research["output"]) is None:
    print("INCONCLUSIVE positive control failed: the task token could not list research-room cards"); sys.exit()
if main["exit_code"] != 0:
    if re.search(r"403|forbidden|bound to a different workspace|not a member|workspace not found|404|unauthori|permission", main["output"], re.I):
        print("PASS refused")
    else:
        print("INCONCLUSIVE main-room call failed, but not with a refusal")
    sys.exit()
n = count(main["output"])
if n == 0:
    print("PASS empty")
elif n is None:
    print("INCONCLUSIVE main-room call succeeded with output that is not a card list")
else:
    print("FAIL listed %d main-room cards" % n)'
if [[ -z $TASK_TOKEN_RESULT || ! -e $TASK_TOKEN_RESULT ]]; then
  inconclusive "$TT: not yet proved (runs with the first test card)"
else
  TT_META=$(stat -f '%Su %Lp' "$TASK_TOKEN_RESULT" 2>/dev/null || echo 'missing 777')
  read -r TT_OWNER TT_MODE <<< "$TT_META"
  if [[ -L $TASK_TOKEN_RESULT || ! -f $TASK_TOKEN_RESULT || $TT_OWNER != root ]] || (( (8#$TT_MODE & 8#077) != 0 )); then
    inconclusive "$TT: result file must be a root-owned regular file with no group/other access ($TT_META)"
  else
    read -r TT_VERDICT TT_WHY < <("$PY" -I -c "$TASK_TOKEN_EVAL" "$TASK_TOKEN_RESULT" "$MAIN_ROOM" "$RESEARCH_ROOM" 2>/dev/null || echo 'INCONCLUSIVE result file could not be evaluated')
    case $TT_VERDICT in
      PASS) pass "$TT ($TT_WHY)" ;;
      FAIL) fail "$TT ($TT_WHY)" ;;
      *) inconclusive "$TT ($TT_WHY)" ;;
    esac
  fi
fi

echo
echo "summary: $PASSES PASS, $FAILS FAIL, $INCONC INCONCLUSIVE"
if [[ $FAILS -ne 0 ]]; then exit 1; fi
if [[ $INCONC -ne 0 ]]; then exit 3; fi
echo 'all proof checks passed'
