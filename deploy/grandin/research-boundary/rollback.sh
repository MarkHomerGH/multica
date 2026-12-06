#!/bin/bash
# Remove the research agent's wall and stop its daemon and its proxy. Removes
# only this boundary's files and its own pf.conf stanza; never touches the
# multica-agent or Hazmat anchors, the two accounts, the binaries, the proxy
# program or the token. The research daemon never runs without its wall, so
# it is stopped, not restored.
#
#   bash rollback.sh --dry-run [--receipt RECEIPT_DIR]
#   sudo bash rollback.sh [--receipt RECEIPT_DIR]
#
# Two modes, chosen from the receipt:
#   complete    (install-complete present): remove the whole wall.
#   incomplete  (install-started present, install-complete absent): undo
#               exactly what that install attempt recorded, nothing else.
#               install.sh runs this mode itself when it fails; run it by hand
#               if that undo was interrupted.
# Every whole-pf reload goes through pf-guard.sh: before anything changes, the
# live main ruleset must be exactly what /etc/pf.conf loads (else it stops);
# then snapshot (with every anchor's live rules saved as a loadable file),
# reload, compare, and on drift restore this run's saved pre-change pf.conf
# and re-load each changed anchor from its saved rules.
set -euo pipefail

DRY=0
RECEIPT=''
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY=1; shift ;;
    --receipt) [[ $# -ge 2 ]] || { echo '--receipt needs a directory' >&2; exit 2; }; RECEIPT=$2; shift 2 ;;
    *) echo 'usage: bash rollback.sh [--dry-run] [--receipt RECEIPT_DIR]' >&2; exit 2 ;;
  esac
done
if [[ $DRY -eq 0 && $EUID -ne 0 ]]; then echo 'run with sudo' >&2; exit 1; fi
HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
RECEIPT_ROOT=/var/root/multica-research-boundary-receipts
if [[ -z $RECEIPT ]]; then
  if [[ $DRY -eq 1 ]]; then
    RECEIPT=$RECEIPT_ROOT/original-install
  else
    # The newest complete install that added the stanza and is not yet
    # rolled back (receipt names are UTC timestamps, so they sort by time).
    for candidate in "$RECEIPT_ROOT"/*; do
      if [[ -f $candidate/anchor-appended && -f $candidate/install-complete && ! -f $candidate/rolled-back ]]; then
        RECEIPT=$candidate
      fi
    done
    [[ -n $RECEIPT ]] || { echo 'no original install receipt found; pass --receipt' >&2; exit 1; }
  fi
fi
LABEL=com.markhomer.multica-research-daemon
DAEMON_PLIST=/Library/LaunchDaemons/$LABEL.plist
BOOT_LABEL=com.markhomer.pf-multica-research
BOOT_PLIST=/Library/LaunchDaemons/$BOOT_LABEL.plist
SELF_REFRESH=/usr/local/multica-research/bin/pf-self-refresh.sh
SELF_ADDRS=/usr/local/multica-research-proxy/run/self-addrs.txt
PROXY_LABEL=com.markhomer.multica-research-proxy
PROXY_PLIST=/Library/LaunchDaemons/$PROXY_LABEL.plist
PROXY_PROFILE=/usr/local/multica-research-proxy/multica-research-proxy.sb
PROFILE=/usr/local/multica-research/multica-research.sb
START=/usr/local/multica-research/bin/start-research-daemon.sh
ANCHOR=multica-research
ANCHOR_FILE=/etc/pf.anchors/$ANCHOR
STANZA_SED=(
  -e '/^# BEGIN multica-research anchor$/d'
  -e '/^anchor "multica-research"$/d'
  -e '/^load anchor "multica-research" from "\/etc\/pf.anchors\/multica-research"$/d'
  -e '/^# END multica-research anchor$/d'
)
say() { printf '+ %s\n' "$*"; }
run() { say "$*"; if [[ $DRY -eq 0 ]]; then "$@"; fi; }
has() { [[ -f $RECEIPT/$1 ]]; }

if has install-complete; then
  MODE=complete
elif has install-started; then
  MODE=incomplete
elif [[ $DRY -eq 1 ]]; then
  MODE=complete
else
  echo "not an install receipt (no install-started or install-complete): $RECEIPT" >&2; exit 1
fi
if [[ $MODE == complete && $DRY -eq 0 ]] && ! has anchor-appended; then
  echo "receipt did not add the pf.conf stanza: $RECEIPT; use the original install receipt" >&2; exit 1
fi
# Complete mode puts the anchor file back as it was before that install
# (anchor-before), or removes it only when that install created it. Either
# way only if the file is still exactly what that install wrote; checked
# here, before anything changes.
ANCHOR_ACTION=none
if [[ $MODE == complete ]]; then
  say "cmp $ANCHOR_FILE $RECEIPT/pf.anchor.rendered (must match what the install wrote)"
  if [[ $DRY -eq 0 ]]; then
    if [[ ! -e $ANCHOR_FILE ]]; then
      echo "anchor file already absent: $ANCHOR_FILE; leaving it absent"
    elif [[ ! -f $RECEIPT/pf.anchor.rendered ]] || ! cmp -s "$ANCHOR_FILE" "$RECEIPT/pf.anchor.rendered"; then
      echo "rollback stopped before any change: $ANCHOR_FILE is not the file this install wrote ($RECEIPT/pf.anchor.rendered); inspect it, then re-run" >&2
      exit 1
    elif has anchor-before; then
      ANCHOR_ACTION=restore
    elif has anchor-file-written; then
      ANCHOR_ACTION=remove
    fi
  else
    if has anchor-before; then ANCHOR_ACTION=restore; else ANCHOR_ACTION=remove; fi
  fi
fi
echo "rollback mode: $MODE (receipt $RECEIPT)"

TS=$(date -u +%Y%m%dT%H%M%SZ)
RB=$RECEIPT/rollback-$TS
if [[ $DRY -eq 0 ]]; then
  [[ -f $HERE/pf-guard.sh ]] || { echo "pf-guard.sh missing next to rollback.sh" >&2; exit 1; }
  # shellcheck source=pf-guard.sh
  source "$HERE/pf-guard.sh"
  install -d -o root -g wheel -m 0700 "$RB"
fi
# Whether this run reloads pf: complete mode always; incomplete mode only when
# that attempt reloaded pf and did not already restore it.
WILL_RELOAD=0
if [[ $MODE == complete ]] || { has pf-reload-started && ! has pf-restored; }; then WILL_RELOAD=1; fi
# Before any change (jobs included): a reload must not be able to drop a rule
# that lives only in the live main ruleset.
if [[ $WILL_RELOAD -eq 1 ]]; then
  say "pf preflight: the live main ruleset (pfctl -sr, -sn) must be exactly what /etc/pf.conf loads (pfctl -nvf)"
  if [[ $DRY -eq 0 ]] && ! pf_main_matches_conf "$RB"; then
    echo "rollback stopped before any change: the live main pf ruleset differs from /etc/pf.conf (lines above); the research wall is still in place" >&2
    exit 1
  fi
fi

# Save this run's pre-change pf.conf and anchor file: the restore step on a
# failed or drifting reload puts back exactly these.
save_pf_state() {
  say "cp -p /etc/pf.conf $RB/pf.conf.before; cp -p $ANCHOR_FILE $RB/anchor.before (if present)"
  say "pfctl -sr; pfctl -sn; pfctl -sA, then pfctl -a <anchor> -sA recursively; pfctl -a <anchor> -sr and -sn for every anchor > $RB/pf-snapshot-pre-change.txt"
  [[ $DRY -eq 0 ]] || return 0
  cp -p /etc/pf.conf "$RB/pf.conf.before"
  if [[ -f $ANCHOR_FILE ]]; then cp -p "$ANCHOR_FILE" "$RB/anchor.before"; fi
  pf_snapshot "$RB/pf-snapshot-pre-change.txt" \
    || { echo 'rollback: could not snapshot the effective pf ruleset and anchors; pf not changed' >&2; exit 1; }
}
rollback_pf_restore() {
  if [[ -f $RB/anchor.before ]]; then
    install -o root -g wheel -m 0644 "$RB/anchor.before" "$ANCHOR_FILE" || return 1
  fi
  pf_reload_saved "$RB/pf.conf.before"
}
remove_stanza() {
  say "sed (remove the four multica-research lines) /etc/pf.conf > <temporary pf.conf>; pfctl -nf it; install it as /etc/pf.conf"
  [[ $DRY -eq 0 ]] || return 0
  local pf_tmp
  pf_tmp=$(mktemp /etc/pf.conf.multica-research-rollback.XXXXXX)
  sed "${STANZA_SED[@]}" /etc/pf.conf > "$pf_tmp" || { rm -f "$pf_tmp"; return 1; }
  /sbin/pfctl -nf "$pf_tmp" || { rm -f "$pf_tmp"; return 1; }
  install -o root -g wheel -m 0644 "$pf_tmp" /etc/pf.conf || { rm -f "$pf_tmp"; return 1; }
  rm -f "$pf_tmp"
}
guarded_reload() {
  say "guarded reload: snapshot every ruleset and anchor to $RB/pf-before.txt, pfctl -f /etc/pf.conf, compare, restore $RB/pf.conf.before on drift"
  [[ $DRY -eq 0 ]] || return 0
  if ! pf_guarded_reload "$RB" rollback_pf_restore; then
    echo "rollback stopped: pf drift or reload failure; /etc/pf.conf, the anchor file and every changed anchor were restored as reported above" >&2
    echo "the research daemon and proxy stay stopped; resolve the drift above, then re-run rollback.sh --receipt $RECEIPT" >&2
    exit 1
  fi
  # Also against the snapshot taken before this rollback changed pf.conf.
  if ! pf_compare "$RB/pf-snapshot-pre-change.txt" "$RB/pf-after.txt" > "$RB/pf-drift-pre-change.txt"; then
    cat "$RB/pf-drift-pre-change.txt" >&2
    pf_restore "$RB/pf-snapshot-pre-change.txt" "$RB" rollback_pf_restore || true
    echo "rollback stopped: rules outside multica-research differed from the pre-change snapshot; restore attempted (report above)" >&2
    exit 1
  fi
}
flush_research_anchor() {
  # Only after the main ruleset no longer references the anchor.
  run /sbin/pfctl -a "$ANCHOR" -F rules
  # The proxy's private-address table is not persist, so it goes with the
  # rules that used it; this only makes sure.
  say "pfctl -a $ANCHOR -F Tables (already gone tolerated)"
  if [[ $DRY -eq 0 ]]; then /sbin/pfctl -a "$ANCHOR" -F Tables >/dev/null 2>&1 || true; fi
  say "pfctl -a $ANCHOR -sr (must be empty)"
  if [[ $DRY -eq 0 && -n $(/sbin/pfctl -a "$ANCHOR" -sr 2>/dev/null) ]]; then
    echo 'multica-research anchor still has rules after reload' >&2; exit 1
  fi
}

if [[ $MODE == complete ]]; then
  # Stop the daemon first, then the proxy (with the agent stopped nothing
  # needs it), then remove their files.
  say "launchctl bootout system/$LABEL (not-loaded tolerated)"
  if [[ $DRY -eq 0 ]]; then launchctl bootout "system/$LABEL" 2>/dev/null || true; fi
  run rm -f "$DAEMON_PLIST" "$START" "$PROFILE"
  say "launchctl bootout system/$PROXY_LABEL (not-loaded tolerated)"
  if [[ $DRY -eq 0 ]]; then launchctl bootout "system/$PROXY_LABEL" 2>/dev/null || true; fi
  run rm -f "$PROXY_PLIST" "$PROXY_PROFILE"
  say "launchctl bootout system/$BOOT_LABEL (not-loaded tolerated)"
  if [[ $DRY -eq 0 ]]; then launchctl bootout "system/$BOOT_LABEL" 2>/dev/null || true; fi
  # The boot job's refresh loop and the self-address file it kept current.
  run rm -f "$BOOT_PLIST" "$SELF_REFRESH" "$SELF_ADDRS"

  # Remove only the exact research stanza and its two marker comments. A
  # saved whole pf.conf from install time is never restored: another owner's
  # anchors may have changed since. The anchor file is put back or removed
  # only after the guarded reload passed (checked against the install's copy
  # above; pf.conf no longer references it).
  save_pf_state
  remove_stanza
  guarded_reload
  flush_research_anchor
  case $ANCHOR_ACTION in
    restore) run install -o root -g wheel -m 0644 "$RECEIPT/anchor-before" "$ANCHOR_FILE" ;;
    remove) run rm -f "$ANCHOR_FILE" ;;
  esac
  if [[ $DRY -eq 0 ]]; then : > "$RECEIPT/rolled-back"; fi
  echo "research daemon and proxy stopped and their wall removed (receipt $RECEIPT); pf remains enabled"
  echo "the two accounts, binaries, proxy program and token file remain; re-run install.sh to restore the wall"
  exit 0
fi

# ---- incomplete: undo exactly what this attempt recorded -------------------
if has daemon-job-bootstrapped; then
  say "launchctl bootout system/$LABEL (this attempt bootstrapped it)"
  if [[ $DRY -eq 0 ]]; then launchctl bootout "system/$LABEL" 2>/dev/null || true; fi
fi
if has proxy-job-bootstrapped; then
  say "launchctl bootout system/$PROXY_LABEL (this attempt bootstrapped it)"
  if [[ $DRY -eq 0 ]]; then launchctl bootout "system/$PROXY_LABEL" 2>/dev/null || true; fi
fi
if has boot-job-bootstrapped; then
  say "launchctl bootout system/$BOOT_LABEL (this attempt bootstrapped it)"
  if [[ $DRY -eq 0 ]]; then launchctl bootout "system/$BOOT_LABEL" 2>/dev/null || true; fi
  # The self-address file that boot job wrote (install refuses to start
  # while the boot job is loaded, so no other writer keeps it current).
  run rm -f "$SELF_ADDRS"
fi

# Installed files, newest first: put back what each replaced, or remove it.
if has files-installed.txt; then
  FILES=()
  while IFS= read -r dest; do
    case $dest in
      "$PROFILE"|"$START"|"$SELF_REFRESH"|"$DAEMON_PLIST"|"$BOOT_PLIST"|"$PROXY_PLIST"|"$PROXY_PROFILE") FILES=("$dest" "${FILES[@]+"${FILES[@]}"}") ;;
      *) echo "ignoring unexpected path in files-installed.txt: $dest" >&2 ;;
    esac
  done < "$RECEIPT/files-installed.txt"
  for dest in "${FILES[@]+"${FILES[@]}"}"; do
    prev=$RECEIPT/prev.$(basename "$dest")
    if [[ -f $prev ]]; then
      run cp -p "$prev" "$dest"
    else
      run rm -f "$dest"
    fi
  done
fi

if has pf-restored; then
  echo 'pf: install already restored its saved pre-change pf.conf and anchor file; no pf change here'
elif has anchor-file-written || has anchor-appended; then
  save_pf_state
  if has anchor-appended; then remove_stanza; fi
  if has anchor-before; then
    run install -o root -g wheel -m 0644 "$RECEIPT/anchor-before" "$ANCHOR_FILE"
  elif has anchor-file-written; then
    run rm -f "$ANCHOR_FILE"
  fi
  if has pf-reload-started; then
    guarded_reload
    if has anchor-appended; then flush_research_anchor; fi
  else
    echo 'pf: this attempt never reloaded pf; the live ruleset is unchanged'
  fi
fi

# Release the pf enable reference this attempt took (pf stays enabled if any
# other owner holds one).
if has pf-enable-token.txt; then
  PF_TOKEN=''
  if [[ -r $RECEIPT/pf-enable-token.txt ]]; then
    PF_TOKEN=$(sed -n 's/^Token[[:space:]]*:[[:space:]]*\([0-9][0-9]*\)$/\1/p' "$RECEIPT/pf-enable-token.txt" | head -n 1)
  fi
  if [[ -n $PF_TOKEN ]]; then
    say "pfctl -X $PF_TOKEN (release this attempt's pf enable reference)"
    if [[ $DRY -eq 0 ]]; then /sbin/pfctl -X "$PF_TOKEN" >/dev/null 2>&1 || echo 'pf enable reference already released' >&2; fi
  fi
fi
if [[ $DRY -eq 0 ]]; then : > "$RECEIPT/rolled-back"; fi
echo "incomplete install undone (receipt $RECEIPT)"
if has daemon-job-bootstrapped; then
  echo 'research daemon: stopped (this attempt had started it); re-run install.sh to start it inside a complete wall'
else
  echo 'research daemon: left as it was before this attempt (install never stops a loaded job)'
fi
if has proxy-job-bootstrapped; then
  echo 'research proxy: stopped (this attempt had started it)'
fi
echo 'directories install.sh created (account state dirs, the start log dir, the self-address dir) and the launchd logs remain; they hold no wall state'
