#!/bin/bash
# Sourced by install.sh and rollback.sh. Every whole-pf reload
# (`pfctl -f /etc/pf.conf`) in this boundary goes through pf_guarded_reload:
#   1. snapshot the complete effective ruleset (main filter and NAT/RDR rules,
#      then every anchor `pfctl -sA` lists, recursing with `pfctl -a <anchor>
#      -sA` into each anchor's children, each with its own `-sr` and `-sn`);
#   2. reload /etc/pf.conf;
#   3. snapshot again and require every section outside the multica-research
#      anchor to hold the same rules in the same order (duplicates included);
#      only this anchor's own rules (the research and proxy accounts' rules,
#      checked exactly by install.sh and the start step's gate) and the main
#      ruleset's one reference line to it may differ;
#   4. on any drift, name the section and the missing or added rule text
#      (rule text is not secret), run the caller's restore step, which
#      re-loads the saved pre-change pf.conf, and return non-zero.
# Rules only one live ruleset held (loaded at runtime by another owner and in
# no file) cannot be brought back by any reload; the drift report names them
# so their owner can reload them.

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
# list itself is kept in OUT.anchors. Fails if any pfctl read fails, so an
# empty "before" can never make the comparison pass trivially.
pf_snapshot() {
  local out=$1 anchor
  {
    printf '### main rules\n'
    "$PF_GUARD_PFCTL" -sr 2>/dev/null || return 1
    printf '### main nat\n'
    "$PF_GUARD_PFCTL" -sn 2>/dev/null || return 1
  } > "$out" || return 1
  pf_list_anchors "$out.anchors" || return 1
  while IFS= read -r anchor; do
    {
      printf '### anchor %s rules\n' "$anchor"
      "$PF_GUARD_PFCTL" -a "$anchor" -sr 2>/dev/null || return 1
      printf '### anchor %s nat\n' "$anchor"
      "$PF_GUARD_PFCTL" -a "$anchor" -sn 2>/dev/null || return 1
    } >> "$out" || return 1
  done < "$out.anchors"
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

# pf_guarded_reload DIR RESTORE_FN [MARKER]: snapshot into DIR, touch MARKER
# (if given) just before the reload, reload /etc/pf.conf, compare. On a failed
# reload or any drift, call RESTORE_FN and return 1.
pf_guarded_reload() {
  local dir=$1 restore=$2 marker=${3:-}
  if ! pf_snapshot "$dir/pf-before.txt"; then
    echo 'pf: could not snapshot the effective ruleset; /etc/pf.conf not reloaded' >&2
    return 1
  fi
  if [[ -n $marker ]]; then : > "$marker" || return 1; fi
  if ! "$PF_GUARD_PFCTL" -f /etc/pf.conf; then
    echo 'pf: reload of /etc/pf.conf failed; restoring the saved pre-change pf.conf' >&2
    "$restore" || echo 'pf: RESTORE FAILED; inspect /etc/pf.conf and pfctl -sr now' >&2
    return 1
  fi
  if ! pf_snapshot "$dir/pf-after.txt"; then
    echo 'pf: could not snapshot after reload; restoring the saved pre-change pf.conf' >&2
    "$restore" || echo 'pf: RESTORE FAILED; inspect /etc/pf.conf and pfctl -sr now' >&2
    return 1
  fi
  if ! pf_compare "$dir/pf-before.txt" "$dir/pf-after.txt" > "$dir/pf-drift.txt"; then
    cat "$dir/pf-drift.txt" >&2
    echo 'pf: rules outside multica-research changed (text, count or order); restoring the saved pre-change pf.conf' >&2
    "$restore" || echo 'pf: RESTORE FAILED; inspect /etc/pf.conf and pfctl -sr now' >&2
    echo 'pf: rules that existed only in the live ruleset (in no file) cannot be restored by a reload; their owner must reload them' >&2
    return 1
  fi
}
