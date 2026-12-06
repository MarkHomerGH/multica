#!/bin/bash
# Sourced by install.sh and rollback.sh. Every whole-pf reload
# (`pfctl -f /etc/pf.conf`) in this boundary goes through pf_guarded_reload:
#   1. snapshot the complete effective ruleset (main filter and NAT/RDR rules,
#      then every anchor `pfctl -sA` lists, recursing with `pfctl -a <anchor>
#      -sA` into each anchor's children, each with its own `-sr` and `-sn`);
#   2. reload /etc/pf.conf;
#   3. snapshot again and require every rule that was present before, outside
#      the multica-research anchor, to still be present;
#   4. on any drift, name the anchor/section and the missing rule text (rule
#      text is not secret), run the caller's restore step, which re-loads the
#      saved pre-change pf.conf, and return non-zero.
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

# pf_compare BEFORE AFTER: exit 0 when every rule in BEFORE outside the
# multica-research anchor (and outside the main ruleset's own reference to
# it) is still in AFTER's same section. Prints each drifting section and its
# missing rules.
pf_compare() {
  /usr/bin/awk '
    FNR == 1 { file++ }
    /^### / { sec = substr($0, 5); next }
    file == 1 {
      if (sec ~ /^anchor multica-research( |\/)/) next
      if (sec ~ /^main / && $0 ~ /"multica-research(\/[^"]*)?"/) next
      before[sec SUBSEP $0] = 1; order[++n] = sec SUBSEP $0; next
    }
    file == 2 { after[sec SUBSEP $0] = 1 }
    END {
      drift = 0
      for (i = 1; i <= n; i++) {
        k = order[i]
        if (k in after || k in seen) continue
        seen[k] = 1
        split(k, part, SUBSEP)
        if (!(part[1] in named)) { printf "pf drift in %s:\n", part[1]; named[part[1]] = 1 }
        printf "  missing: %s\n", part[2]
        drift = 1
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
    echo 'pf: rules outside multica-research changed; restoring the saved pre-change pf.conf' >&2
    "$restore" || echo 'pf: RESTORE FAILED; inspect /etc/pf.conf and pfctl -sr now' >&2
    echo 'pf: rules that existed only in the live ruleset (in no file) cannot be restored by a reload; their owner must reload them' >&2
    return 1
  fi
}
