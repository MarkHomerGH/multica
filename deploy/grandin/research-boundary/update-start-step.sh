#!/bin/bash
# Replace only the installed research daemon start step, then restart its job.
set -euo pipefail
umask 077

HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
SOURCE=$HERE/start-research-daemon.sh
START_PATH=${START_PATH:-/usr/local/multica-research/bin/start-research-daemon.sh}
RECEIPT_BASE=${RECEIPT_BASE:-/var/root/multica-research-boundary-receipts}
LAUNCHCTL=${LAUNCHCTL:-/bin/launchctl}
GETCONF_AS_ACCOUNT=${GETCONF_AS_ACCOUNT:-}
STALE_TMP=${STALE_TMP:-/private/tmp/claude-505}
INSTALL_OWNER=${INSTALL_OWNER:-root}
INSTALL_GROUP=${INSTALL_GROUP:-wheel}
LABEL=com.markhomer.multica-research-daemon
PLIST=${DAEMON_PLIST:-/Library/LaunchDaemons/$LABEL.plist}
WAIT_SECONDS=${WAIT_SECONDS:-60}
GONE_WAIT_SECONDS=${GONE_WAIT_SECONDS:-30}
BOOTSTRAP_TRIES=${BOOTSTRAP_TRIES:-5}
SLEEP=${SLEEP:-sleep}
DRY=0

[[ $# -eq 0 || ( $# -eq 1 && $1 == --dry-run ) ]] || {
  echo 'usage: bash update-start-step.sh [--dry-run]' >&2; exit 2;
}
[[ $# -eq 0 ]] || DRY=1
if [[ $DRY -eq 0 && ${ID_U:-$(id -u)} -ne 0 ]]; then
  echo 'run as root to update the installed start step' >&2; exit 1
fi

WORK=$(mktemp -d)
ATOM=''
cleanup() { [[ -z $ATOM ]] || rm -f -- "$ATOM"; rm -rf -- "$WORK"; }
trap cleanup EXIT

read_installed_values() {
  [[ -f $START_PATH && ! -L $START_PATH && -r $START_PATH ]] || return 1
  PROXY_PORT=$(sed -n 's/^PROXY_PORT=//p' "$START_PATH")
  RESEARCH_TMP=$(sed -n 's/^RESEARCH_TMP=//p' "$START_PATH")
  [[ $PROXY_PORT =~ ^[0-9]+$ && $RESEARCH_TMP =~ ^/private/var/folders/[A-Za-z0-9_./-]+$ ]]
}
account_temp() {
  local raw
  if [[ -n $GETCONF_AS_ACCOUNT ]]; then
    raw=$("$GETCONF_AS_ACCOUNT" DARWIN_USER_TEMP_DIR) || return 1
  else
    raw=$(sudo -u multica-research /usr/bin/getconf DARWIN_USER_TEMP_DIR) || return 1
  fi
  if [[ -n ${TEMP_DIR_CANONICALIZER:-} ]]; then
    "$TEMP_DIR_CANONICALIZER" "$raw"
  else
    (cd "$raw" && pwd -P)
  fi
}
render() {
  sed -e "s|__RESEARCH_PROXY_PORT__|$PROXY_PORT|g" \
      -e "s|__RESEARCH_TMP__|$RESEARCH_TMP|g" "$SOURCE" > "$WORK/new"
  if grep -Eq '__RESEARCH_PROXY_PORT__|__RESEARCH_TMP__' "$WORK/new"; then
    echo 'rendered start step still has a placeholder' >&2; return 1
  fi
  bash -n "$WORK/new" || { echo 'rendered start step does not parse' >&2; return 1; }
}
diff_summary() {
  local added removed
  added=$(awk '/^\+[^+]/ { n++ } END { print n+0 }' "$WORK/diff")
  removed=$(awk '/^-[^-]/ { n++ } END { print n+0 }' "$WORK/diff")
  echo "diff summary: $added added, $removed removed"
}
make_diff() {
  : > "$WORK/diff"
  if diff -u "$START_PATH" "$WORK/new" > "$WORK/diff"; then
    return 1
  else
    [[ $? -eq 1 ]] || { echo 'could not compare start steps' >&2; exit 1; }
  fi
}

if ! read_installed_values; then
  if [[ $DRY -eq 0 ]]; then
    echo 'installed start step is missing or has an invalid proxy port or temp directory' >&2
    exit 1
  fi
  PROXY_PORT=8765
  RESEARCH_TMP=/private/var/folders/xx/yy/T
  echo 'dry run: installed values unavailable; using sample values'
fi
if [[ $DRY -eq 0 ]]; then
  CURRENT_TMP=$(account_temp) || { echo 'cannot read the account temp directory' >&2; exit 1; }
  [[ $CURRENT_TMP == "$RESEARCH_TMP" ]] || {
    echo 'account temp directory differs from the installed start step; leaving it unchanged' >&2
    exit 1
  }
fi
render
if [[ $DRY -eq 1 ]]; then
  echo "dry run: would render $SOURCE and replace $START_PATH, then restart $LABEL"
  if [[ -f $START_PATH && ! -L $START_PATH && -r $START_PATH ]]; then
    if make_diff; then diff_summary; else echo 'diff summary: already up to date'; fi
  else
    echo 'diff summary: installed copy unavailable'
  fi
  exit 0
fi
if ! make_diff; then echo 'already up to date'; exit 0; fi

TS=$(date -u +%Y%m%dT%H%M%SZ)
RECEIPT=$RECEIPT_BASE/$TS-start-step
mkdir -p -m 0700 "$RECEIPT_BASE"
mkdir -m 0700 "$RECEIPT" || { echo 'cannot create start-step receipt' >&2; exit 1; }
cp -p "$START_PATH" "$RECEIPT/old"
cp "$WORK/new" "$RECEIPT/new"
cp "$WORK/diff" "$RECEIPT/diff"
diff_summary

atomic_install() {
  local src=$1 dir
  dir=$(dirname -- "$START_PATH")
  ATOM=$(mktemp "$dir/.start-research-daemon.XXXXXX") || return 1
  if ! install -o "$INSTALL_OWNER" -g "$INSTALL_GROUP" -m 0755 "$src" "$ATOM" \
      || ! mv -f -- "$ATOM" "$START_PATH"; then
    rm -f -- "$ATOM"
    ATOM=''
    return 1
  fi
  ATOM=''
}
bootout() {
  local output
  if output=$("$LAUNCHCTL" bootout "system/$LABEL" 2>&1); then return 0; fi
  case $output in
    *'Could not find service'*|*'No such process'*|*'not loaded'*) return 0 ;;
  esac
  echo 'could not stop the daemon job' >&2
  return 1
}
wait_for_gone() {
  local elapsed=0
  while "$LAUNCHCTL" print "system/$LABEL" >/dev/null 2>&1; do
    (( elapsed == GONE_WAIT_SECONDS )) && return 1
    "$SLEEP" 1
    elapsed=$((elapsed + 1))
  done
}
bootstrap() {
  local attempt output=''
  for (( attempt=1; attempt<=BOOTSTRAP_TRIES; attempt++ )); do
    if output=$("$LAUNCHCTL" bootstrap system "$PLIST" 2>&1); then return 0; fi
    (( attempt == BOOTSTRAP_TRIES )) || "$SLEEP" 2
  done
  output=${output%%$'\n'*}
  echo "launchctl bootstrap said: ${output:0:200}" >&2
  return 1
}
wait_for_pid() {
  local elapsed=0 output
  while (( elapsed <= WAIT_SECONDS )); do
    output=$("$LAUNCHCTL" print "system/$LABEL" 2>/dev/null) || output=''
    if [[ $output =~ (^|[[:space:]])pid[[:space:]]*=[[:space:]]*[0-9]+([[:space:]]|$) ]]; then return 0; fi
    (( elapsed == WAIT_SECONDS )) && break
    sleep 1
    elapsed=$((elapsed + 1))
  done
  return 1
}
restore_old() {
  local reason=$1
  if ! atomic_install "$RECEIPT/old"; then
    echo "$reason; could not restore the old start step" >&2
    exit 1
  fi
  if ! bootout || ! wait_for_gone || ! bootstrap; then
    echo "$reason; old start step was restored, but the daemon restart failed" >&2
    exit 1
  fi
  echo "$reason; old start step was restored" >&2
  exit 1
}

if ! atomic_install "$RECEIPT/new"; then restore_old 'could not install the new start step'; fi
if ! bootout || ! wait_for_gone; then restore_old 'could not stop the daemon job'; fi
if ! bootstrap; then restore_old 'could not start the daemon job'; fi
if ! wait_for_pid; then restore_old 'daemon did not report a running pid within 60 seconds'; fi

if [[ -e $STALE_TMP || -L $STALE_TMP ]]; then
  if [[ -d $STALE_TMP && ! -L $STALE_TMP ]]; then
    # Clean-up only: the update has already succeeded, so a failure here warns and never restores.
    ACCOUNT_UID=${ACCOUNT_UID:-$(id -u multica-research 2>/dev/null || echo none)}
    OWNER_UID=${STALE_OWNER_UID:-$(stat -f %u "$STALE_TMP" 2>/dev/null || echo unknown)}
    if [[ $OWNER_UID == "$ACCOUNT_UID" ]]; then
      rm -rf -- "$STALE_TMP" || echo 'note: could not remove the stale Claude temp directory; left in place'
    else
      echo 'note: stale Claude temp directory has a different owner; left in place'
    fi
  else
    echo 'note: stale Claude temp path is not an account-owned directory; left in place'
  fi
fi
echo 'start step updated; now run proof-test.sh'
