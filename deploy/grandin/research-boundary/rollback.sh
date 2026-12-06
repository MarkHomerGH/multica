#!/bin/bash
# Remove the research agent's wall and stop its daemon. Removes only this
# boundary's files and its own pf.conf stanza; never touches the multica-agent
# or Hazmat anchors, the account, its binaries or its token. The research
# daemon never runs without its wall, so it is stopped, not restored.
#
#   bash rollback.sh --dry-run [--receipt RECEIPT_DIR]
#   sudo bash rollback.sh [--receipt RECEIPT_DIR]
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
RECEIPT_ROOT=/var/root/multica-research-boundary-receipts
if [[ -z $RECEIPT ]]; then
  if [[ $DRY -eq 1 ]]; then
    RECEIPT=$RECEIPT_ROOT/original-install
  else
    for candidate in "$RECEIPT_ROOT"/*; do
      if [[ -f $candidate/anchor-appended && -f $candidate/install-complete ]]; then
        RECEIPT=$candidate
        break
      fi
    done
    [[ -n $RECEIPT ]] || { echo 'no original install receipt found; pass --receipt' >&2; exit 1; }
  fi
fi
LABEL=com.markhomer.multica-research-daemon
DAEMON_PLIST=/Library/LaunchDaemons/$LABEL.plist
BOOT_LABEL=com.markhomer.pf-multica-research
BOOT_PLIST=/Library/LaunchDaemons/$BOOT_LABEL.plist
PROFILE=/usr/local/multica-research/multica-research.sb
START=/usr/local/multica-research/bin/start-research-daemon.sh
say() { printf '+ %s\n' "$*"; }
run() { say "$*"; if [[ $DRY -eq 0 ]]; then "$@"; fi; }

[[ $DRY -eq 1 || -f $RECEIPT/anchor-appended ]] || {
  echo "receipt did not add the pf.conf stanza: $RECEIPT; use the original install receipt" >&2; exit 1;
}
[[ $DRY -eq 1 || -f $RECEIPT/install-complete ]] || {
  echo "install did not complete: $RECEIPT" >&2; exit 1;
}

# Stop the daemon first, then remove its start step, profile and plist.
say "launchctl bootout system/$LABEL (not-loaded tolerated)"
if [[ $DRY -eq 0 ]]; then launchctl bootout "system/$LABEL" 2>/dev/null || true; fi
run rm -f "$DAEMON_PLIST" "$START" "$PROFILE"

say "launchctl bootout system/$BOOT_LABEL (not-loaded tolerated)"
if [[ $DRY -eq 0 ]]; then launchctl bootout "system/$BOOT_LABEL" 2>/dev/null || true; fi

# Remove only the exact research stanza and its two marker comments.
# Never restore a saved whole pf.conf: another owner's anchors may have changed.
say 'mktemp /etc/pf.conf.multica-research-rollback.XXXXXX'
say "sed -e '/^# BEGIN multica-research anchor$/d' -e '/^anchor \"multica-research\"$/d' -e '/^load anchor \"multica-research\" from \"\/etc\/pf.anchors\/multica-research\"$/d' -e '/^# END multica-research anchor$/d' /etc/pf.conf > <temporary pf.conf>"
if [[ $DRY -eq 0 ]]; then
  PF_TMP=$(mktemp /etc/pf.conf.multica-research-rollback.XXXXXX)
  trap 'rm -f "$PF_TMP"' EXIT
  sed -e '/^# BEGIN multica-research anchor$/d' \
      -e '/^anchor "multica-research"$/d' \
      -e '/^load anchor "multica-research" from "\/etc\/pf.anchors\/multica-research"$/d' \
      -e '/^# END multica-research anchor$/d' \
      /etc/pf.conf > "$PF_TMP"
else
  PF_TMP='<temporary pf.conf>'
fi
run pfctl -nf "$PF_TMP"
run install -o root -g wheel -m 0644 "$PF_TMP" /etc/pf.conf
run rm -f /etc/pf.anchors/multica-research
run rm -f "$BOOT_PLIST"
run pfctl -f /etc/pf.conf
say "pfctl -a multica-research -sr (must be empty)"
if [[ $DRY -eq 0 ]]; then
  if [[ -n $(pfctl -a multica-research -sr 2>/dev/null) ]]; then
    echo 'multica-research anchor still has rules after reload' >&2; exit 1
  fi
fi
echo "research daemon stopped and its wall removed (receipt $RECEIPT); pf remains enabled"
echo "the account, binaries and token file remain; re-run install.sh to restore the wall"
