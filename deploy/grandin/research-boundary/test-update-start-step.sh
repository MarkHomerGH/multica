#!/bin/bash
# Offline tests for the narrow start-step updater. No root or real launchctl.
set -euo pipefail
HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

# Use the installer's render function as the independent expected renderer.
sed -n '/^render() {/,/^}/p' "$HERE/install.sh" > "$WORK/render.sh"
source "$WORK/render.sh"
cat > "$WORK/launchctl" <<'SH'
#!/bin/bash
printf '%s\n' "$1" >> "$FAKE_LOG"
read -r state pending boot_calls < "$FAKE_STATE"
save_state() { printf '%s %s %s\n' "$state" "$pending" "$boot_calls" > "$FAKE_STATE"; }
case $1 in
  bootout)
    if [[ $state != gone ]]; then
      state=stopping
      pending=${FAKE_GONE_POLLS:-0}
      save_state
    fi
    exit 0 ;;
  bootstrap)
    boot_calls=$((boot_calls + 1))
    if [[ $state != gone ]]; then
      save_state
      echo 'Bootstrap failed: 37: Operation already in progress' >&2
      exit 1
    fi
    if (( boot_calls <= ${FAKE_BOOT_FAIL_COUNT:-0} )) || [[ ${FAKE_BOOT_ALWAYS_FAIL:-0} == 1 ]]; then
      save_state
      echo 'Bootstrap failed: 5: Input/output error' >&2
      exit 1
    fi
    state=running
    save_state
    exit 0 ;;
  print)
    if [[ $state == stopping ]]; then
      if [[ ${FAKE_NEVER_GONE:-0} == 1 ]]; then exit 0; fi
      if (( pending > 0 )); then
        pending=$((pending - 1))
        save_state
        exit 0
      fi
      state=gone
      save_state
    fi
    if [[ $state == running ]]; then
      [[ ${FAKE_NO_PID:-0} == 0 ]] && printf 'state = running\npid = 12345\n'
      exit 0
    fi
    exit 1 ;;
esac
exit 1
SH
cat > "$WORK/getconf" <<'SH'
#!/bin/bash
[[ $1 == DARWIN_USER_TEMP_DIR ]] || exit 1
printf '%s\n' "$FAKE_GETCONF"
SH
cat > "$WORK/canonical" <<'SH'
#!/bin/bash
printf '%s\n' "$FAKE_CANONICAL"
SH
chmod +x "$WORK/launchctl" "$WORK/getconf" "$WORK/canonical"
PROXY_PORT=8765
RESEARCH_TMP=/private/var/folders/xx/yy/T
sed '/^# Claude.*default \/tmp\/claude-<uid>/d; /^export CLAUDE_CODE_TMPDIR=\$RESEARCH_TMP$/d' \
  "$HERE/start-research-daemon.sh" > "$WORK/old-source"
render "$WORK/old-source" "$WORK/expected-old" "$RESEARCH_TMP"
render "$HERE/start-research-daemon.sh" "$WORK/expected-new" "$RESEARCH_TMP"

N=0 BAD=0
result() {
  N=$((N + 1))
  if [[ $2 == 1 ]]; then echo "PASS $1"; else echo "FAIL $1"; BAD=$((BAD + 1)); fi
}
reset_case() {
  rm -rf "$WORK/case"
  mkdir -p "$WORK/case/bin" "$WORK/case/receipts"
  cp "$WORK/expected-old" "$WORK/case/bin/start-research-daemon.sh"
  : > "$WORK/case/log"
  export FAKE_LOG=$WORK/case/log
  export FAKE_STATE=$WORK/case/state
  printf 'running 0 0\n' > "$FAKE_STATE"
  export FAKE_GETCONF=$RESEARCH_TMP FAKE_CANONICAL=$RESEARCH_TMP
  export FAKE_BOOT_FAIL_COUNT=0 FAKE_BOOT_ALWAYS_FAIL=0 FAKE_NO_PID=0
  export FAKE_GONE_POLLS=0 FAKE_NEVER_GONE=0
  unset TEST_GONE_WAIT_SECONDS TEST_BOOTSTRAP_TRIES
}
run_update() {
  if OUT=$(START_PATH="$WORK/case/bin/start-research-daemon.sh" \
    RECEIPT_BASE="$WORK/case/receipts" LAUNCHCTL="$WORK/launchctl" \
    GETCONF_AS_ACCOUNT="$WORK/getconf" TEMP_DIR_CANONICALIZER="$WORK/canonical" \
    STALE_TMP="$WORK/case/stale" INSTALL_OWNER="$(id -un)" INSTALL_GROUP="$(id -gn)" \
    ID_U="${TEST_ID_U:-0}" WAIT_SECONDS=0 GONE_WAIT_SECONDS="${TEST_GONE_WAIT_SECONDS:-0}" \
    BOOTSTRAP_TRIES="${TEST_BOOTSTRAP_TRIES:-5}" SLEEP=/bin/true \
    STALE_OWNER_UID=505 ACCOUNT_UID=505 \
    bash "$HERE/update-start-step.sh" "$@" 2>"$WORK/case/stderr"); then RC=0; else RC=$?; fi
  ERR=$(cat "$WORK/case/stderr")
  OUT+=$'\n'"$ERR"
}
unchanged() { cmp -s "$WORK/expected-old" "$WORK/case/bin/start-research-daemon.sh"; }
restored() { [[ $RC -eq 1 ]] && unchanged && [[ $OUT == *'old start step was restored'* ]]; }

reset_case
run_update
result 'render matches install.sh render' "$([[ $RC -eq 0 ]] && cmp -s "$WORK/expected-new" "$WORK/case/bin/start-research-daemon.sh" && echo 1 || echo 0)"
result 'new copy exports Claude temp dir' "$(grep -Fxq 'export CLAUDE_CODE_TMPDIR=$RESEARCH_TMP' "$WORK/case/bin/start-research-daemon.sh" && echo 1 || echo 0)"
receipt=$(find "$WORK/case/receipts" -mindepth 1 -maxdepth 1 -type d -print -quit)
mode=$(if [[ $(uname) == Darwin ]]; then stat -f %Lp "$WORK/case/bin/start-research-daemon.sh"; else stat -c %a "$WORK/case/bin/start-research-daemon.sh"; fi)
result 'success records old new diff and mode 0755' "$([[ -f $receipt/old && -f $receipt/new && -s $receipt/diff && $mode == 755 ]] && echo 1 || echo 0)"

reset_case
cp "$WORK/expected-new" "$WORK/case/bin/start-research-daemon.sh"
run_update
result 'up to date does not restart' "$([[ $RC -eq 0 && $OUT == *'already up to date'* && ! -s $FAKE_LOG ]] && echo 1 || echo 0)"

reset_case
FAKE_CANONICAL=/private/var/folders/different/T; export FAKE_CANONICAL
run_update
result 'temp mismatch refuses unchanged' "$([[ $RC -eq 1 ]] && unchanged && [[ ! -s $FAKE_LOG ]] && echo 1 || echo 0)"

reset_case
sed -i.bak 's/^PROXY_PORT=.*/PROXY_PORT=__RESEARCH_PROXY_PORT__/' "$WORK/case/bin/start-research-daemon.sh"
cp "$WORK/case/bin/start-research-daemon.sh" "$WORK/case/before"
run_update
result 'unsubstituted port refuses unchanged' "$([[ $RC -eq 1 ]] && cmp -s "$WORK/case/before" "$WORK/case/bin/start-research-daemon.sh" && echo 1 || echo 0)"

reset_case
sed -i.bak 's/^PROXY_PORT=.*/PROXY_PORT=oops/' "$WORK/case/bin/start-research-daemon.sh"
cp "$WORK/case/bin/start-research-daemon.sh" "$WORK/case/before"
run_update
result 'malformed port refuses unchanged' "$([[ $RC -eq 1 ]] && cmp -s "$WORK/case/before" "$WORK/case/bin/start-research-daemon.sh" && echo 1 || echo 0)"

reset_case
FAKE_BOOT_FAIL_COUNT=5; export FAKE_BOOT_FAIL_COUNT
run_update
result 'bootstrap failure restores old copy' "$(restored && echo 1 || echo 0)"

reset_case
FAKE_GONE_POLLS=2; export FAKE_GONE_POLLS
TEST_GONE_WAIT_SECONDS=2
run_update
result 'waits for booted-out service before bootstrap' "$([[ $RC -eq 0 && $(sed -n '2,5p' "$FAKE_LOG" | tr '\n' ' ') == 'print print print bootstrap ' ]] && echo 1 || echo 0)"

reset_case
FAKE_BOOT_FAIL_COUNT=2; export FAKE_BOOT_FAIL_COUNT
run_update
result 'bootstrap retries after two transient failures' "$([[ $RC -eq 0 && $(grep -c '^bootstrap$' "$FAKE_LOG") -eq 3 ]] && echo 1 || echo 0)"

reset_case
FAKE_BOOT_ALWAYS_FAIL=1; export FAKE_BOOT_ALWAYS_FAIL
run_update
result 'bootstrap final error is reported and old copy restored' "$(restored && [[ $ERR == *'launchctl bootstrap said: Bootstrap failed: 5'* ]] && echo 1 || echo 0)"

reset_case
FAKE_NEVER_GONE=1; export FAKE_NEVER_GONE
TEST_GONE_WAIT_SECONDS=2
run_update
result 'service that never goes away restores old copy' "$(restored && [[ $OUT == *'could not stop the daemon job'* && $(grep -c '^bootstrap$' "$FAKE_LOG" || true) -eq 0 ]] && echo 1 || echo 0)"

reset_case
FAKE_NO_PID=1; export FAKE_NO_PID
run_update
result 'missing pid restores old copy' "$(restored && echo 1 || echo 0)"

reset_case
mkdir "$WORK/case/stale"
run_update
result 'owned stale temp directory removed' "$([[ $RC -eq 0 && ! -e $WORK/case/stale ]] && echo 1 || echo 0)"

reset_case
mkdir "$WORK/case/target"
ln -s "$WORK/case/target" "$WORK/case/stale"
run_update
result 'stale temp symlink left alone' "$([[ $RC -eq 0 && -L $WORK/case/stale && -d $WORK/case/target ]] && echo 1 || echo 0)"

reset_case
run_update --dry-run
result 'dry run changes nothing' "$([[ $RC -eq 0 ]] && unchanged && [[ ! -s $FAKE_LOG ]] && echo 1 || echo 0)"

reset_case
TEST_ID_U=123
run_update
unset TEST_ID_U
result 'non-root refuses unchanged' "$([[ $RC -eq 1 ]] && unchanged && [[ ! -s $FAKE_LOG ]] && echo 1 || echo 0)"

if [[ $BAD -eq 0 ]]; then echo "ALL PASS ($N cases)"; exit 0; fi
echo "$BAD of $N cases failed" >&2
exit 1
