#!/bin/bash
# Sourced by install.sh and rollback.sh. Every whole-pf reload
# (`pfctl -f /etc/pf.conf`) in this boundary goes through pf_guarded_reload,
# after pf_main_matches_conf:
#   0. preflight (pf_main_matches_conf): the live main ruleset must be exactly
#      what /etc/pf.conf loads into it; a rule that exists only in the live
#      main ruleset would be lost by any reload and no file can bring it
#      back, so the caller refuses before changing anything;
#   1. snapshot the complete effective ruleset (main filter and NAT/RDR rules,
#      then every anchor `pfctl -sA` lists, recursing with `pfctl -a <anchor>
#      -sA` into each anchor's children, each with its own `-sr` and `-sn`),
#      and save every anchor's live rules and tables as a file
#      `pfctl -a <anchor> -f` can load again;
#   2. reload /etc/pf.conf;
#   3. snapshot again and require every section outside the multica-research
#      anchor to hold the same rules in the same order (duplicates included);
#      only this anchor's own rules (the research and proxy accounts' rules,
#      checked exactly by install.sh and the start step's gate) and the main
#      ruleset's one reference line to it may differ;
#   4. on any drift, name the section and the missing or added rule text
#      (rule text is not secret), run the caller's restore step (the saved
#      pre-change pf.conf and anchor file, re-loaded), then re-load every
#      anchor whose live rules still differ from the snapshot from its saved
#      file, compare once more, report exactly which sections now match and
#      which still differ, and return non-zero either way.

# Fixed path; selftest.sh reassigns it after sourcing to run against a fake.
PF_GUARD_PFCTL=/sbin/pfctl

# pf_list_anchors OUT: every anchor path, top level from `pfctl -sA`, then
# each anchor's children from `pfctl -a <anchor> -sA`, recursively. pfctl
# prints children as full paths; a bare child name is prefixed with its
# parent. Depth is bounded so a malformed listing cannot recurse forever.
pf_list_anchors() {
  : > "$1" || return 1
  _pf_list_children "$1" '' 0
}
_pf_list_children() {
  local out=$1 parent=$2 depth=$3 listing child
  [[ $depth -le 16 ]] || { echo "pf: anchor nesting deeper than 16 under $parent" >&2; return 1; }
  if [[ -z $parent ]]; then
    listing=$("$PF_GUARD_PFCTL" -sA 2>/dev/null) || return 1
  else
    listing=$("$PF_GUARD_PFCTL" -a "$parent" -sA 2>/dev/null) || return 1
  fi
  while IFS= read -r child; do
    child=${child#"${child%%[![:space:]]*}"}
    child=${child%"${child##*[![:space:]]}"}
    [[ -n $child ]] || continue
    [[ -z $parent || $child == "$parent"/* ]] || child=$parent/$child
    grep -Fxq -- "$child" "$out" && continue
    printf '%s\n' "$child" >> "$out"
    _pf_list_children "$out" "$child" $((depth + 1)) || return 1
  done <<< "$listing"
}

# pf_snapshot OUT: writes "### <section>" headers each followed by that
# section's rules: the main ruleset (`pfctl -sr`, `pfctl -sn`), then for every
# anchor from pf_list_anchors its `pfctl -a <anchor> -sr` and `-sn`. The anchor
# list itself is kept in OUT.anchors. Each anchor's live rules and tables are
# also saved as a loadable file, OUT.load/<n>.conf, with OUT.load/index
# mapping n to the anchor name (pf_restore_anchors loads them). Fails if any
# pfctl read fails, so an empty "before" can never make the comparison pass
# trivially.
pf_snapshot() {
  local out=$1 anchor rules nat n=0
  {
    printf '### main rules\n'
    "$PF_GUARD_PFCTL" -sr 2>/dev/null || return 1
    printf '### main nat\n'
    "$PF_GUARD_PFCTL" -sn 2>/dev/null || return 1
  } > "$out" || return 1
  pf_list_anchors "$out.anchors" || return 1
  rm -rf "$out.load" || return 1
  mkdir -m 0700 "$out.load" || return 1
  : > "$out.load/index" || return 1
  while IFS= read -r anchor; do
    n=$((n + 1))
    rules=$("$PF_GUARD_PFCTL" -a "$anchor" -sr 2>/dev/null) || return 1
    nat=$("$PF_GUARD_PFCTL" -a "$anchor" -sn 2>/dev/null) || return 1
    {
      printf '### anchor %s rules\n' "$anchor"
      [[ -z $rules ]] || printf '%s\n' "$rules"
      printf '### anchor %s nat\n' "$anchor"
      [[ -z $nat ]] || printf '%s\n' "$nat"
    } >> "$out" || return 1
    pf_anchor_loadable "$anchor" "$rules" "$nat" > "$out.load/$n.conf" || return 1
    printf '%s\t%s\n' "$n" "$anchor" >> "$out.load/index" || return 1
  done < "$out.anchors"
}

# pf_anchor_loadable ANCHOR RULES NAT: prints a ruleset `pfctl -a ANCHOR -f`
# loads back: the anchor's tables with their current addresses (as plain
# persist tables: a const flag is not restored), then its scrub rules, its
# NAT/RDR rules and its filter rules, in the order pf.conf requires.
pf_anchor_loadable() {
  local anchor=$1 rules=$2 nat=$3 tables table entries
  tables=$("$PF_GUARD_PFCTL" -a "$anchor" -sT 2>/dev/null) || return 1
  while IFS= read -r table; do
    table=${table#"${table%%[![:space:]]*}"}
    table=${table%"${table##*[![:space:]]}"}
    [[ -n $table ]] || continue
    entries=$("$PF_GUARD_PFCTL" -a "$anchor" -t "$table" -T show 2>/dev/null) || return 1
    printf 'table <%s> persist { %s }\n' "$table" \
      "$(/usr/bin/awk 'NF { printf "%s%s", sep, $1; sep = ", " }' <<< "$entries")"
  done <<< "$tables"
  /usr/bin/grep -E '^scrub' <<< "$rules" || true
  [[ -z $nat ]] || printf '%s\n' "$nat"
  /usr/bin/grep -Ev '^scrub' <<< "$rules" || true
}

# pf_compare BEFORE AFTER: exit 0 only when every section outside the
# multica-research anchor holds the same rules in the same order, with the
# same duplicates. The only difference allowed is this boundary's own: the
# two sections of the multica-research anchor itself (not its children: this
# boundary never creates any), and in the main ruleset exactly the line
# `anchor "multica-research" all` (added by install, removed by rollback); any
# other line naming multica-research, such as a child anchor reference, is
# drift. A section absent on one side counts as empty. For each changed
# section it prints one plain line naming it, then the rules missing or added
# (with repeats), or that the same rules now run in a different order.
pf_compare() {
  /usr/bin/awk '
    function ours(s) { return s == "anchor multica-research rules" || s == "anchor multica-research nat" }
    { f = (FILENAME == ARGV[1]) ? 1 : 2 }
    /^### / {
      sec = substr($0, 5)
      if (!(sec in known)) { known[sec] = 1; secs[++ns] = sec }
      next
    }
    NF == 0 { next }
    {
      if (ours(sec)) next
      if (sec == "main rules" && $0 ~ /^anchor "multica-research"( all)?$/) next
      k = f SUBSEP sec
      line[k, ++cnt[k]] = $0
    }
    END {
      drift = 0
      for (s = 1; s <= ns; s++) {
        sec = secs[s]
        if (ours(sec)) continue
        b = 1 SUBSEP sec; a = 2 SUBSEP sec
        nb = cnt[b] + 0; na = cnt[a] + 0
        same = (nb == na)
        for (i = 1; same && i <= nb; i++) if (line[b, i] != line[a, i]) same = 0
        if (same) continue
        drift = 1
        printf "pf drift: the %s section changed (%d rules before, %d after)\n", sec, nb, na
        split("", m)
        for (i = 1; i <= nb; i++) m[line[b, i]]++
        for (i = 1; i <= na; i++) m[line[a, i]]--
        listed = 0
        for (i = 1; i <= nb; i++) if (m[line[b, i]] > 0) { printf "  missing: %s\n", line[b, i]; m[line[b, i]]--; listed = 1 }
        for (i = 1; i <= na; i++) if (m[line[a, i]] < 0) { printf "  added: %s\n", line[a, i]; m[line[a, i]]++; listed = 1 }
        if (!listed) printf "  same rules, different order (pf evaluates them top to bottom)\n"
      }
      exit drift
    }' "$1" "$2"
}

# pf_reload_saved SAVED_CONF: put the saved pre-change pf.conf back and
# re-load it. Callers restore their anchor file first.
pf_reload_saved() {
  local saved=$1
  [[ -f $saved ]] || { echo "pf: saved pre-change pf.conf missing: $saved" >&2; return 1; }
  install -o root -g wheel -m 0644 "$saved" /etc/pf.conf || return 1
  "$PF_GUARD_PFCTL" -f /etc/pf.conf
}

# pf_section_text SNAPSHOT SECTION: the rule lines of one section.
pf_section_text() {
  /usr/bin/awk -v want="$2" '/^### / { on = (substr($0, 5) == want); next } on && NF' "$1"
}

# pf_anchor_differs BEFORE AFTER ANCHOR: 0 when the anchor's rules or NAT
# rules differ (text, count or order) between the two snapshots.
pf_anchor_differs() {
  local kind
  for kind in rules nat; do
    [[ "$(pf_section_text "$1" "anchor $3 $kind")" == "$(pf_section_text "$2" "anchor $3 $kind")" ]] || return 0
  done
  return 1
}

# pf_restore_anchors SNAPSHOT DIR: after the caller re-loaded its saved
# pf.conf, re-load every anchor (other than multica-research) whose live rules
# differ from SNAPSHOT, each from the loadable file pf_snapshot saved for it
# (`pfctl -a <anchor> -f SNAPSHOT.load/<n>.conf`), then snapshot again and
# report, per section, what matches SNAPSHOT now and what still differs.
# Returns 0 only when nothing outside multica-research differs any more.
pf_restore_anchors() {
  local snap=$1 dir=$2 n anchor rc=0 reloaded=0
  [[ -f $snap.load/index ]] || { echo "pf: no saved anchor rules for $snap; anchors not re-loaded" >&2; return 1; }
  if ! pf_snapshot "$dir/pf-restore-check.txt"; then
    echo 'pf: could not read the ruleset after restoring pf.conf; anchors not re-loaded' >&2
    return 1
  fi
  while IFS=$'\t' read -r n anchor; do
    [[ -n $anchor && $anchor != multica-research ]] || continue
    pf_anchor_differs "$snap" "$dir/pf-restore-check.txt" "$anchor" || continue
    reloaded=1
    if "$PF_GUARD_PFCTL" -a "$anchor" -f "$snap.load/$n.conf" >/dev/null 2>&1; then
      echo "pf: re-loaded anchor $anchor from its saved live rules ($snap.load/$n.conf)" >&2
    else
      echo "pf: re-loading anchor $anchor from $snap.load/$n.conf FAILED" >&2
      rc=1
    fi
  done < "$snap.load/index"
  [[ $reloaded -eq 1 ]] || echo 'pf: no anchor differed from the snapshot after restoring pf.conf' >&2
  if ! pf_snapshot "$dir/pf-restored.txt"; then
    echo 'pf: could not read the ruleset after re-loading anchors; state unverified' >&2
    return 1
  fi
  if pf_compare "$snap" "$dir/pf-restored.txt" > "$dir/pf-restored-drift.txt"; then
    echo 'pf: restored: every section outside multica-research matches the snapshot again' >&2
  else
    echo 'pf: NOT fully restored; these sections still differ from the snapshot:' >&2
    cat "$dir/pf-restored-drift.txt" >&2
    rc=1
  fi
  return $rc
}

# pf_restore SNAPSHOT DIR RESTORE_FN: the caller's restore step (its anchor
# file and saved pre-change pf.conf, re-loaded), then pf_restore_anchors.
# Returns 0 only when the restore left everything outside multica-research as
# SNAPSHOT recorded it. Callers fail either way: drift was seen.
pf_restore() {
  local snap=$1 dir=$2 restore=$3 rc=0
  if ! "$restore"; then
    echo 'pf: RESTORE of the saved pre-change pf.conf FAILED; inspect /etc/pf.conf and pfctl -sr now' >&2
    rc=1
  fi
  pf_restore_anchors "$snap" "$dir" || rc=1
  return $rc
}

# pf_main_lines: reads pfctl rule text on stdin and prints it the way the
# preflight compares it. Blank lines, options (`set`), table definitions and
# dummynet rules (a separate macOS ruleset `pfctl -sr` does not list) are
# dropped. `pfctl -n` prints a wildcard anchor such as "com.apple/*" as "/*",
# so every wildcard anchor name is reduced to "/*" on both sides.
pf_main_lines() {
  /usr/bin/sed -E -e 's/[[:space:]]+$//' -e 's/"[^"]*\/\*"/"\/*"/g' \
    | /usr/bin/grep -Ev '^$|^set[[:space:]]|^table[[:space:]]+<|^dummynet(-anchor)?[[:space:]]' || true
}

# pf_main_matches_conf DIR: preflight for any whole reload. The live main
# ruleset (`pfctl -sr`, `pfctl -sn`) must hold exactly the rules /etc/pf.conf
# loads into it (`pfctl -nvf` on a copy without its `load anchor` lines, so
# only main-ruleset rules print), in the same order. A live-only main rule
# would be lost by the reload, and no saved file can recreate it, so on any
# difference this prints the rules and returns 1: the caller changes nothing.
# Anchors are not compared here: their live rules are saved and re-loaded.
pf_main_matches_conf() {
  local dir=$1 nv live_rules live_nat
  /usr/bin/grep -Ev '^[[:space:]]*load[[:space:]]+anchor[[:space:]]' /etc/pf.conf > "$dir/pf-main-conf.txt" || true
  nv=$("$PF_GUARD_PFCTL" -nvf "$dir/pf-main-conf.txt" 2>/dev/null) \
    || { echo 'pf: /etc/pf.conf does not parse (pfctl -nvf)' >&2; return 1; }
  live_rules=$("$PF_GUARD_PFCTL" -sr 2>/dev/null) || { echo 'pf: cannot read the live main ruleset (pfctl -sr)' >&2; return 1; }
  live_nat=$("$PF_GUARD_PFCTL" -sn 2>/dev/null) || { echo 'pf: cannot read the live main NAT rules (pfctl -sn)' >&2; return 1; }
  {
    printf '### main rules\n'
    pf_main_lines <<< "$nv" | /usr/bin/grep -Ev '^(no[[:space:]]+)?(nat|rdr|binat)(-anchor)?[[:space:]]' || true
    printf '### main nat\n'
    pf_main_lines <<< "$nv" | /usr/bin/grep -E '^(no[[:space:]]+)?(nat|rdr|binat)(-anchor)?[[:space:]]' || true
  } > "$dir/pf-main-expected.txt"
  {
    printf '### main rules\n'
    pf_main_lines <<< "$live_rules"
    printf '### main nat\n'
    pf_main_lines <<< "$live_nat"
  } > "$dir/pf-main-live.txt"
  if ! pf_compare "$dir/pf-main-expected.txt" "$dir/pf-main-live.txt" > "$dir/pf-main-diff.txt"; then
    echo 'pf: the live main ruleset is not what /etc/pf.conf loads ("missing" = in the file, not live; "added" = live only):' >&2
    /usr/bin/sed 's/^pf drift: /pf: /' "$dir/pf-main-diff.txt" >&2
    echo 'pf: a whole reload would drop the live-only main rules and nothing can recreate them; nothing changed. Find their owner, then re-run.' >&2
    return 1
  fi
}

# pf_guarded_reload DIR RESTORE_FN [MARKER]: snapshot into DIR, touch MARKER
# (if given) just before the reload, reload /etc/pf.conf, compare. On a failed
# reload or any drift, restore (pf_restore: RESTORE_FN, then every drifted
# anchor from its saved live rules), report, and return 1.
pf_guarded_reload() {
  local dir=$1 restore=$2 marker=${3:-}
  if ! pf_snapshot "$dir/pf-before.txt"; then
    echo 'pf: could not snapshot the effective ruleset; /etc/pf.conf not reloaded' >&2
    return 1
  fi
  if [[ -n $marker ]]; then : > "$marker" || return 1; fi
  if ! "$PF_GUARD_PFCTL" -f /etc/pf.conf; then
    echo 'pf: reload of /etc/pf.conf failed; restoring the saved pre-change pf.conf and anchors' >&2
    pf_restore "$dir/pf-before.txt" "$dir" "$restore" || true
    return 1
  fi
  if ! pf_snapshot "$dir/pf-after.txt"; then
    echo 'pf: could not snapshot after reload; restoring the saved pre-change pf.conf and anchors' >&2
    pf_restore "$dir/pf-before.txt" "$dir" "$restore" || true
    return 1
  fi
  if ! pf_compare "$dir/pf-before.txt" "$dir/pf-after.txt" > "$dir/pf-drift.txt"; then
    cat "$dir/pf-drift.txt" >&2
    echo 'pf: rules outside multica-research changed (text, count or order); restoring the saved pre-change pf.conf, then each changed anchor from its saved live rules' >&2
    pf_restore "$dir/pf-before.txt" "$dir" "$restore" || true
    return 1
  fi
}
