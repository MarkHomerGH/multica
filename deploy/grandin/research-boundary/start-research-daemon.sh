#!/bin/bash
# Grandin research daemon start step. Installed root:wheel 0755 at
# /usr/local/multica-research/bin/start-research-daemon.sh by install.sh,
# which substitutes __RESEARCH_PROXY_PORT__ and __RESEARCH_TMP__.
# launchd runs it as root (com.markhomer.multica-research-daemon). It:
#   1. reads minutes per job from the GH OS settings file (spec v0.8
#      interface 6/6a: no symlink follow, version 1, integers, 5..120, else 40)
#      and records the value in force for the homer-workspace report;
#   2. stops every process multica-research still owns (SIGKILL, bounded
#      wait, refuses to start if any survive), so no leftover or hidden
#      daemon or task outlives a restart;
#   3. waits (at most 60 s) for the pf wall: pf enabled, the main ruleset
#      referencing the multica-research anchor, that anchor holding exactly
#      the research and proxy rules for this proxy port and the two accounts'
#      uids, in order, its private-address table holding exactly the shipped
#      networks and its self table holding at least the loopback pair; if it
#      never appears, logs one line and exits
#      non-zero (no daemon);
#   4. reads the Claude token from the root-owned token file into the
#      environment (never argv, never logged);
#   5. drops to multica-research (setgroups, setgid, setuid; verified
#      irreversible) and execs sandbox-exec with the research profile, which
#      execs the daemon.
# Everything this step reads or runs is root-owned and outside the account's
# reach, so the agent cannot change its own limits, token or profile.
set -euo pipefail
set +x
umask 077

U=multica-research
PROXY_U=multica-research-proxy
H=/Users/$U
ROOT=/usr/local/multica-research
BIN=$ROOT/bin
PROFILE=$ROOT/multica-research.sb
TOKEN_FILE=$ROOT/etc/claude-token
LIMITS_FILE=/Users/mark/production/homer-agents/workspace/tasks/board-research-limits.json
IN_FORCE_OWNER=mark
IN_FORCE_BASE=/Users/mark
IN_FORCE_REL=.local/state/multica-ops/research-minutes-in-force.json
PY=/usr/bin/python3
MAX_CONCURRENT=2
PROXY_PORT=__RESEARCH_PROXY_PORT__
RESEARCH_TMP=__RESEARCH_TMP__
PFCTL=/sbin/pfctl
PF_ANCHOR=multica-research
PF_WAIT_SECONDS=60
PF_POLL_SECONDS=2

log() { printf '%s start-research-daemon: %s\n' "$(/bin/date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >&2; }
die() { log "refusing to start: $*"; exit 1; }

[[ $EUID -eq 0 ]] || die 'must be started as root by launchd'
[[ $PROXY_PORT =~ ^[0-9]+$ ]] || die 'proxy port placeholder was not substituted'
[[ $RESEARCH_TMP =~ ^/private/var/folders/[A-Za-z0-9_./-]+$ ]] || die 'temp dir placeholder was not substituted'

# Start from an empty environment: nothing launchd or an operator exported
# reaches the daemon unless it is set below. The root phase keeps root's own
# HOME and no TMPDIR, so no root process writes into the account's dirs.
while IFS= read -r name; do unset "$name" 2>/dev/null || true; done < <(compgen -e)
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
export HOME=/var/root

# Fail closed if anything the root phase trusts is writable by someone else.
root_only() {
  local path=$1 owner mode
  [[ -e $path && ! -L $path ]] || die "$path missing or a symlink"
  read -r owner mode < <(/usr/bin/stat -f '%Su %Lp' "$path")
  [[ $owner == root ]] || die "$path not owned by root"
  (( (8#$mode & 8#022) == 0 )) || die "$path writable by group or others"
}
for p in "$ROOT" "$BIN" "$BIN/multica" "$BIN/claude" "$BIN/start-research-daemon.sh" "$PROFILE" "$PY" /usr/bin/sandbox-exec /usr/bin/pgrep /usr/bin/pkill /usr/bin/id "$PFCTL"; do
  root_only "$p"
done

# --- 1. Minutes per job (interface 6 / 6a) -------------------------------
read -r -d '' MINUTES_PY <<'MINUTES_PY' || true
import json, os, stat, sys
DEFAULT = 40
def out(n, why):
    print(n)
    print(why, file=sys.stderr)
    sys.exit(0)
try:
    fd = os.open(sys.argv[1], os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
except FileNotFoundError:
    out(DEFAULT, "limits file missing: default")
except OSError as e:
    out(DEFAULT, "limits file not opened (%s): default" % e.__class__.__name__)
try:
    if not stat.S_ISREG(os.fstat(fd).st_mode):
        out(DEFAULT, "limits file is not a regular file: default")
    data = os.read(fd, 65537)
finally:
    os.close(fd)
if len(data) > 65536:
    out(DEFAULT, "limits file too large: default")
try:
    doc = json.loads(data)
except Exception:
    out(DEFAULT, "limits file is not valid JSON: default")
if not isinstance(doc, dict) or type(doc.get("version")) is not int or doc["version"] != 1:
    out(DEFAULT, "limits file version is not 1: default")
m = doc.get("minutes_per_job")
if type(m) is not int or not 5 <= m <= 120:
    out(DEFAULT, "minutes_per_job missing, not an integer or outside 5..120: default")
out(m, "limits file")
MINUTES_PY

MINUTES=$("$PY" -I -c "$MINUTES_PY" "$LIMITS_FILE") || MINUTES=40
[[ $MINUTES =~ ^[0-9]+$ ]] && (( MINUTES >= 5 && MINUTES <= 120 )) || MINUTES=40
log "minutes per job in force: $MINUTES"

# Record the value in force for the homer-workspace report (owner mark, 0644,
# atomic rename; no symlink followed). A failure here is logged, not fatal:
# the report then shows a stale value, research keeps running.
read -r -d '' IN_FORCE_PY <<'IN_FORCE_PY' || true
import datetime, json, os, pwd, sys
base, rel, owner, minutes = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])
pw = pwd.getpwnam(owner)
parts = rel.split("/")
dirs, name = parts[:-1], parts[-1]
D = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
fd = os.open(base, D)
try:
    for part in dirs:
        try:
            nfd = os.open(part, D, dir_fd=fd)
        except FileNotFoundError:
            os.mkdir(part, 0o700, dir_fd=fd)
            nfd = os.open(part, D, dir_fd=fd)
            os.fchown(nfd, pw.pw_uid, pw.pw_gid)
            os.fchmod(nfd, 0o700)
        os.close(fd)
        fd = nfd
    body = json.dumps({
        "minutes": minutes,
        "read_at": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    }).encode() + b"\n"
    tmp = ".%s.%d.tmp" % (name, os.getpid())
    tfd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o644, dir_fd=fd)
    try:
        os.fchown(tfd, pw.pw_uid, pw.pw_gid)
        os.fchmod(tfd, 0o644)
        os.write(tfd, body)
        os.fsync(tfd)
    finally:
        os.close(tfd)
    os.rename(tmp, name, src_dir_fd=fd, dst_dir_fd=fd)
finally:
    os.close(fd)
IN_FORCE_PY

if ! "$PY" -I -c "$IN_FORCE_PY" "$IN_FORCE_BASE" "$IN_FORCE_REL" "$IN_FORCE_OWNER" "$MINUTES"; then
  log "WARNING: could not record $IN_FORCE_BASE/$IN_FORCE_REL"
fi

# --- 2. Stop every process the account still owns -------------------------
# A task runs as the same account as the daemon, so it can leave processes
# behind, including a second daemon under another CLI profile. None of them
# survives a restart: SIGKILL everything owned by the account (real or
# effective uid), repeat until none remain (bounded, about 10 s), and refuse
# to start if any is left. Only counts are logged. Runs before the token is
# read, so these helpers never carry it in their environment. The proxy runs
# as its own account and is never touched here.
count_account_procs() {
  { /usr/bin/pgrep -u "$U" || true; /usr/bin/pgrep -U "$U" || true; } 2>/dev/null \
    | /usr/bin/sort -u | /usr/bin/wc -l | /usr/bin/tr -d ' '
}
FOUND=$(count_account_procs)
for ((i = 0; i < 20; i++)); do
  [[ $(count_account_procs) -eq 0 ]] && break
  /usr/bin/pkill -KILL -u "$U" 2>/dev/null || true
  /usr/bin/pkill -KILL -U "$U" 2>/dev/null || true
  /bin/sleep 0.5
done
LEFT=$(count_account_procs)
log "leftover $U processes before start: $FOUND found, $LEFT remaining after SIGKILL"
[[ $LEFT -eq 0 ]] || die "$LEFT $U processes survived SIGKILL"

# --- 3. Wait for the pf wall -------------------------------------------------
# At boot this job and the pf jobs (com.apple.pfctl loads /etc/pf.conf, the
# research boot job enables pf and loads the anchor) run in no fixed order.
# The daemon starts only once pfctl (root, kernel state) shows: pf enabled;
# the main ruleset's `anchor "multica-research"` reference; in that anchor
# exactly the shipped rules as pfctl expands them, in this order (PF_SLOTS):
# the research account's pass to 8080 and to the proxy port and its TCP and
# UDP blocks, then the proxy account's loopback listener pass, its block to
# this machine's own addresses (the self table), its block to the private
# table, its inbound TCP and UDP blocks (every socket but the listener), its
# pass to port 443 and its outbound TCP and UDP blocks; the private table
# holding exactly PF_PRIVATE_NETS; and the self table (filled from pf's `self`
# at load, then refreshed by the pf boot job) holding at least
# PF_SELF_REQUIRED, which every refresh contains. KeepAlive is false, so a
# timeout leaves the daemon down until a restart; the bridge's runner-offline
# Desk card reports it.
PF_SLOTS='research-8080 research-proxy research-block-tcp research-block-udp proxy-listener proxy-self-block proxy-private-block proxy-block-in-tcp proxy-block-in-udp proxy-443 proxy-block-tcp proxy-block-udp'
PF_TABLE=research_proxy_private
PF_PRIVATE_NETS='127.0.0.0/8 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 100.64.0.0/10 169.254.0.0/16 ::1 fc00::/7 fe80::/10 64:ff9b::/96 64:ff9b:1::/48 ::/96 ::ffff:0.0.0.0/96 2002::/16 2001::/32'
PF_SELF_TABLE=research_proxy_self
PF_SELF_REQUIRED='127.0.0.1 ::1'
# pf_anchor_slots UID PROXY_UID: reads `pfctl -a multica-research -sr` on
# stdin and prints one slot name per rule, in order ("other" for any rule
# that is not exactly one of the shipped ones for these uids).
pf_anchor_slots() {
  local uid=$1 puid=$2 line slot
  while IFS= read -r line; do
    [[ -n $line ]] || continue
    line=$(/usr/bin/sed -E 's/[[:space:]]*=[[:space:]]*/ /g' <<< "$line")
    slot=other
    if [[ $line =~ ^pass\ out\ quick\ (inet\ )?proto\ tcp\ from\ any\ to\ 127\.0\.0\.1\ port\ ([0-9]+)\ user\ ([0-9]+)(\ flags\ [^\ ]+)?(\ keep\ state)?$ ]]; then
      if [[ ${BASH_REMATCH[3]} == "$uid" && ${BASH_REMATCH[2]} == 8080 ]]; then slot=research-8080; fi
      if [[ ${BASH_REMATCH[3]} == "$uid" && ${BASH_REMATCH[2]} == "$PROXY_PORT" ]]; then slot=research-proxy; fi
    elif [[ $line =~ ^block\ return\ out\ quick\ proto\ (tcp|udp)(\ all)?\ user\ ([0-9]+)$ ]]; then
      if [[ ${BASH_REMATCH[3]} == "$uid" ]]; then slot=research-block-${BASH_REMATCH[1]}; fi
      if [[ ${BASH_REMATCH[3]} == "$puid" ]]; then slot=proxy-block-${BASH_REMATCH[1]}; fi
    elif [[ $line =~ ^block\ return\ in\ quick\ proto\ (tcp|udp)(\ all)?\ user\ ([0-9]+)$ ]]; then
      if [[ ${BASH_REMATCH[3]} == "$puid" ]]; then slot=proxy-block-in-${BASH_REMATCH[1]}; fi
    elif [[ $line =~ ^pass\ in\ quick\ on\ lo0\ (inet\ )?proto\ tcp\ from\ any\ to\ 127\.0\.0\.1\ port\ ([0-9]+)\ user\ ([0-9]+)(\ flags\ [^\ ]+)?(\ keep\ state)?$ ]]; then
      if [[ ${BASH_REMATCH[3]} == "$puid" && ${BASH_REMATCH[2]} == "$PROXY_PORT" ]]; then slot=proxy-listener; fi
    elif [[ $line =~ ^block\ return\ out\ quick\ proto\ tcp\ from\ any\ to\ \<([a-z_]+)\>\ user\ ([0-9]+)$ ]]; then
      if [[ ${BASH_REMATCH[1]} == "$PF_TABLE" && ${BASH_REMATCH[2]} == "$puid" ]]; then slot=proxy-private-block; fi
      if [[ ${BASH_REMATCH[1]} == "$PF_SELF_TABLE" && ${BASH_REMATCH[2]} == "$puid" ]]; then slot=proxy-self-block; fi
    elif [[ $line =~ ^pass\ out\ quick\ proto\ tcp\ from\ any\ to\ any\ port\ ([0-9]+)\ user\ ([0-9]+)(\ flags\ [^\ ]+)?(\ keep\ state)?$ ]]; then
      if [[ ${BASH_REMATCH[1]} == 443 && ${BASH_REMATCH[2]} == "$puid" ]]; then slot=proxy-443; fi
    fi
    printf '%s\n' "$slot"
  done
}
# pf_wall_ready UID PROXY_UID: 0 when ready; sets PF_ENABLED, PF_REFERENCED,
# PF_RULES, PF_NETS and PF_SELF.
pf_wall_ready() {
  local uid=$1 puid=$2 info main rules table selft slots nets want addr
  PF_ENABLED=no PF_REFERENCED=no PF_RULES=no PF_NETS=no PF_SELF=no
  # Whole outputs first, then match (no early-exit grep on a pipe under pipefail).
  info=$("$PFCTL" -s info 2>/dev/null) || info=''
  main=$("$PFCTL" -sr 2>/dev/null) || main=''
  rules=$("$PFCTL" -a "$PF_ANCHOR" -sr 2>/dev/null) || rules=''
  table=$("$PFCTL" -a "$PF_ANCHOR" -t "$PF_TABLE" -T show 2>/dev/null) || table=''
  selft=$("$PFCTL" -a "$PF_ANCHOR" -t "$PF_SELF_TABLE" -T show 2>/dev/null) || selft=''
  if /usr/bin/grep -Eq '^Status: Enabled( |$)' <<< "$info"; then PF_ENABLED=yes; fi
  if /usr/bin/grep -Eq "^anchor \"$PF_ANCHOR\"( |\$)" <<< "$main"; then PF_REFERENCED=yes; fi
  slots=$(pf_anchor_slots "$uid" "$puid" <<< "$rules" | /usr/bin/tr '\n' ' ')
  if [[ $slots == "$PF_SLOTS " ]]; then PF_RULES=yes; fi
  nets=$(/usr/bin/awk 'NF { print $1 }' <<< "$table" | /usr/bin/sort | /usr/bin/tr '\n' ' ')
  want=$(/usr/bin/tr ' ' '\n' <<< "$PF_PRIVATE_NETS" | /usr/bin/sort | /usr/bin/tr '\n' ' ')
  if [[ -n $nets && $nets == "$want" ]]; then PF_NETS=yes; fi
  PF_SELF=yes
  for addr in $PF_SELF_REQUIRED; do
    /usr/bin/awk -v a="$addr" 'NF && $1 == a { f = 1 } END { exit !f }' <<< "$selft" || PF_SELF=no
  done
  [[ $PF_ENABLED == yes && $PF_REFERENCED == yes && $PF_RULES == yes && $PF_NETS == yes && $PF_SELF == yes ]]
}
RESEARCH_UID=$(/usr/bin/id -u "$U") || die "account $U missing"
[[ $RESEARCH_UID =~ ^[0-9]+$ && $RESEARCH_UID -ne 0 ]] || die "account $U has an invalid uid"
PROXY_UID=$(/usr/bin/id -u "$PROXY_U") || die "account $PROXY_U missing (setup-research-account.sh creates it)"
[[ $PROXY_UID =~ ^[0-9]+$ && $PROXY_UID -ne 0 && $PROXY_UID -ne $RESEARCH_UID ]] || die "account $PROXY_U has an invalid uid"
PF_WAITED=0
until pf_wall_ready "$RESEARCH_UID" "$PROXY_UID"; do
  if (( PF_WAITED >= PF_WAIT_SECONDS )); then
    die "pf wall not ready after ${PF_WAIT_SECONDS}s (pf enabled: $PF_ENABLED; main ruleset references $PF_ANCHOR: $PF_REFERENCED; research and proxy rules as expected: $PF_RULES; private table as expected: $PF_NETS; self table loaded: $PF_SELF)"
  fi
  /bin/sleep "$PF_POLL_SECONDS"
  PF_WAITED=$((PF_WAITED + PF_POLL_SECONDS))
done
log "pf wall ready after ${PF_WAITED}s"

# --- 4. Claude token (root-owned file, read once, environment only) --------
root_only "$ROOT/etc"
[[ -f $TOKEN_FILE && ! -L $TOKEN_FILE ]] || die 'Claude token file missing (run enter-claude-token.sh)'
read -r TOKEN_META < <(/usr/bin/stat -f '%Su:%Sg %Lp' "$TOKEN_FILE")
[[ $TOKEN_META == "root:$U 440" ]] || die 'Claude token file must be root:multica-research 0440'
CLAUDE_CODE_OAUTH_TOKEN=''
IFS= read -r CLAUDE_CODE_OAUTH_TOKEN < "$TOKEN_FILE" || true
if [[ -z $CLAUDE_CODE_OAUTH_TOKEN || $CLAUDE_CODE_OAUTH_TOKEN =~ [[:space:]] ]]; then
  CLAUDE_CODE_OAUTH_TOKEN=''
  die 'Claude token file is empty or malformed'
fi
export CLAUDE_CODE_OAUTH_TOKEN

# --- 5. Daemon environment (flags below repeat the limits: flag > env > the
# account-writable ~/.multica/config.json, server/cmd/multica/cmd_daemon.go) --
export MULTICA_SERVER_URL=http://127.0.0.1:8080
export MULTICA_WORKSPACES_ROOT=$H/multica_workspaces
export MULTICA_AGENT_TEMP_BASE=$H/.t
export MULTICA_AGENT_TIMEOUT=${MINUTES}m
export MULTICA_DAEMON_MAX_CONCURRENT_TASKS=$MAX_CONCURRENT
export MULTICA_DAEMON_AUTO_UPDATE=false
export MULTICA_DAEMON_AUTO_RELOAD=false
export MULTICA_CLAUDE_PATH=$BIN/claude
export CLAUDE_CONFIG_DIR=$H/.claude
export DISABLE_AUTOUPDATER=1
# Claude's default /tmp/claude-<uid> is outside the sandbox's writable roots; the account's private temp dir is TMP in the profile.
export CLAUDE_CODE_TMPDIR=$RESEARCH_TMP
export CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1
export HTTPS_PROXY=http://127.0.0.1:$PROXY_PORT
export HTTP_PROXY=http://127.0.0.1:$PROXY_PORT
export https_proxy=$HTTPS_PROXY
export http_proxy=$HTTP_PROXY
export NO_PROXY=127.0.0.1,localhost
export no_proxy=$NO_PROXY
export PATH=$BIN:/usr/bin:/bin

# --- 6. Privilege drop, then Seatbelt, then the daemon ---------------------
# Runs as root until setuid; HOME/TMPDIR/USER/LOGNAME switch to the account
# only after the drop. The account's stdout/stderr logs are opened as the
# account (no root write into its home).
read -r -d '' DROP_PY <<'DROP_PY' || true
import grp, os, pwd, sys
user, home, tmp, out_log, err_log = sys.argv[1:6]
cmd = sys.argv[6:]
pw = pwd.getpwnam(user)
gr = grp.getgrnam(user)
if pw.pw_uid == 0 or gr.gr_gid == 0 or pw.pw_gid != gr.gr_gid or pw.pw_dir != home:
    sys.exit("start-research-daemon: account identity check failed")
os.setgroups([gr.gr_gid])
os.setgid(gr.gr_gid)
os.setuid(pw.pw_uid)
try:
    os.setuid(0)
except PermissionError:
    pass
else:
    sys.exit("start-research-daemon: privilege drop failed (setuid(0) succeeded)")
if (os.getuid(), os.geteuid(), os.getgid(), os.getegid()) != (pw.pw_uid, pw.pw_uid, gr.gr_gid, gr.gr_gid):
    sys.exit("start-research-daemon: privilege drop verification failed")
# The /usr/bin/python3 shim and CoreFoundation add these; none belong to the daemon.
for key in ("SDKROOT", "CPATH", "LIBRARY_PATH", "MANPATH", "__CF_USER_TEXT_ENCODING", "SHLVL"):
    os.environ.pop(key, None)
os.environ.update(HOME=home, TMPDIR=tmp, USER=user, LOGNAME=user)
os.chdir(home)
os.umask(0o077)
for target, path in ((1, out_log), (2, err_log)):
    fd = os.open(path, os.O_WRONLY | os.O_APPEND | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    os.dup2(fd, target)
    os.close(fd)
os.execv(cmd[0], cmd)
DROP_PY

log "starting daemon as $U under $PROFILE (max $MAX_CONCURRENT at once, ${MINUTES}m per run, proxy port $PROXY_PORT)"
exec "$PY" -I -c "$DROP_PY" "$U" "$H" "$RESEARCH_TMP" \
  "$H/.multica/research-daemon.out.log" "$H/.multica/research-daemon.err.log" \
  /usr/bin/sandbox-exec -f "$PROFILE" \
  -D HOME="$H" -D WORKROOT="$H/multica_workspaces" -D TMP="$RESEARCH_TMP" \
  "$BIN/multica" daemon start --foreground --no-auto-update --no-auto-reload \
  --max-concurrent-tasks "$MAX_CONCURRENT" --agent-timeout "${MINUTES}m"
