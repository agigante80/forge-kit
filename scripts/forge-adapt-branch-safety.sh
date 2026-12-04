#!/usr/bin/env bash
# forge-adapt-branch-safety.sh: is head-branch auto-delete safe for this repository's long-lived
# branches, and can it be turned on safely (#620)?
#
# GitHub's "Automatically delete head branches" deleted an integration branch the moment its
# release pull request merged, because the only ruleset with a deletion rule carried an admin
# bypass. Rulesets layer and the most restrictive applies, so a SECOND ruleset with only the
# deletion rule and an empty bypass list blocks deletion for everyone, admins included, while the
# admin keeps the other ruleset's bypass. Bypass lists are visible only to a caller with write
# access, so an arbitrary configuration cannot be proven safe by reading it: this script proves
# safety only through its own ruleset, named exactly KIT below and judged by content.
#
# Usage: forge-adapt-branch-safety.sh [--project <dir>] [--branch <name>]... [--apply]
#
#   --project  the project directory (default: the cwd). The script changes into it before
#              sourcing forge-lib, so the repository forge-lib resolves is the project's.
#   --branch   a long-lived branch besides the default branch; repeatable. Nothing is inferred.
#   --apply    create the kit ruleset when none exists, re-read it, and only when it covers every
#              branch turn the setting on. Never edits an existing ruleset.
#
# Output, tab separated, `repo` first:
#   repo      <owner/repo>
#   setting   on|off|unknown [reason]
#   rulesets  unreadable
#   weakened  <id(s)> <first failing condition | duplicate name>
#   branch    <name> covered|unsafe|cannot-verify <reason>
#   finding   unsafe-auto-delete|auto-delete-unverifiable <branches>
#   advice    <text>
#   applied   ruleset|setting <id or value>
#   refused   <reason>
#   unsupported <host> <ticket>
#
# Exit 0 reported (every degraded case and a refused write included); 2 usage, an invalid branch
# name, a --project outside a git work tree, or forge-lib not found; 4 refused before any request:
# FORGE_DRY_RUN=1 (the dry-run reads would be fiction), or --apply under an armed overnight run.
# GitHub only: Forgejo has no deletion ruleset, and #622 covers it.
set -uo pipefail
me=forge-adapt-branch-safety
KIT='forge-kit: never delete long-lived branches'
# check-ref-format accepts $(...), backticks, ; | and quotes; the advice row prints a command.
NAME_RE='^[A-Za-z0-9._/-]+$'
HERE="$(CDPATH= cd -- "$(dirname "$0")" && pwd)"
LIB="${FORGE_LIB:-$HERE/../plugins/forge-kit-devops/skills/forge-host/assets/forge-lib.sh}"

usage() { echo "$me: usage: forge-adapt-branch-safety.sh [--project <dir>] [--branch <name>]... [--apply]" >&2; exit 2; }
die() { echo "$me: $2" >&2; exit "$1"; }
row() { local IFS=$'\t'; printf '%s\n' "$*"; }
valid() { [[ $1 =~ $NAME_RE ]] && git check-ref-format --branch "$1" >/dev/null 2>&1; }

project="" apply=0 extra=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --project) [ "$#" -ge 2 ] && [ -n "$2" ] || usage; project="$2"; shift 2 ;;
    --branch) [ "$#" -ge 2 ] || usage; valid "$2" || die 2 "invalid branch name: $(printf '%q' "$2")"
              extra="$extra$2"$'\n'; shift 2 ;;
    --apply) apply=1; shift ;;
    -h|--help) sed -n '13,19p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) usage ;;
  esac
done
[ -n "$project" ] || project="$PWD"
[ -d "$project" ] || die 2 "not a directory: $project"
project="$(CDPATH= cd -- "$project" && pwd)" || die 2 "cannot enter: $project"
CDPATH= cd -- "$project" || die 2 "cannot enter: $project"
git rev-parse --is-inside-work-tree >/dev/null 2>&1 || die 2 "not inside a git work tree: $project"

if [ "${FORGE_DRY_RUN:-0}" = 1 ]; then
  row refused "FORGE_DRY_RUN=1: a dry run reads nothing real, so nothing can be judged"; exit 4
fi
if [ "$apply" = 1 ]; then
  root="$(git rev-parse --show-toplevel 2>/dev/null)"
  common="$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null)"
  for d in "$project" "$root" "${CLAUDE_PROJECT_DIR:-}" "${common:+$(dirname "$common")}"; do
    if [ -n "$d" ] && [ -e "$d/.claude/overnight/active.md" ]; then
      row refused "an overnight run is armed ($d/.claude/overnight/active.md); repository settings are never changed unattended"
      exit 4
    fi
  done
fi
[ -f "$LIB" ] || die 2 "forge-lib not found: $LIB (set FORGE_LIB)"
# shellcheck source=/dev/null
. "$LIB"

host="$(forge_host)" || die 2 "forge_host refused"
if [ "$host" != github ]; then row unsupported "$host" "see #622"; exit 0; fi
repo="$(forge_repo)" || die 2 "forge_repo could not name the repository"
row repo "$repo"

# The default branch is known only after a request, so it is validated after it. A failure is
# decided by rc, never by output: gh prints the error object, whose .default_branch reads `null`.
default="" defok=0
if rj="$(forge_api GET "/repos/$repo" 2>/dev/null)"; then
  default="$(printf '%s' "$rj" | jq -r '.default_branch // empty' 2>/dev/null)"
  valid "$default" && defok=1
fi

setting="$(forge_delete_branch_on_merge 2>/dev/null)"; src=$?
case "$src:$setting" in
  0:true) setting=on; row setting on ;;
  0:false) setting=off; row setting off ;;
  104:*) setting=unknown; row setting unknown "hidden from this caller (no push access)" ;;
  *) setting=unknown; row setting unknown "read failed" ;;
esac

# Branches as a JSON list of {name, def}; the default first, each --branch once.
blist="$(jq -nc --arg d "$default" --argjson ok "$defok" --arg x "$extra" '
  ([ if $ok == 1 then {name: $d, def: true} else empty end ]
   + [ $x | split("\n")[] | select(. != "") | {name: ., def: false} ])
  | reduce .[] as $b ([]; if any(.[]; .name == $b.name) then . else . + [$b] end)')"

unreadable=0 details="[]"
if list="$(forge_api_paginate "/repos/$repo/rulesets?includes_parents=true" 2>/dev/null)" \
   && printf '%s' "$list" | jq -e 'type == "array"' >/dev/null 2>&1; then
  badid=0
  while IFS=$'\t' read -r id name; do
    [ -n "$id" ] || continue
    if ! [[ $id =~ ^[0-9]+$ ]]; then badid=1; continue; fi
    if one="$(forge_api GET "/repos/$repo/rulesets/$id" 2>/dev/null)" \
       && printf '%s' "$one" | jq -e 'type == "object"' >/dev/null 2>&1; then
      details="$(jq -c --argjson o "$one" '. + [$o]' <<< "$details")"
    else
      details="$(jq -c --argjson id "$id" --arg n "$name" '. + [{id: $id, name: $n, _failed: true}]' <<< "$details")"
    fi
  done < <(printf '%s' "$list" | jq -r '.[] | select(.target == "branch") | [(.id | tostring), (.name // "")] | @tsv')
  [ "$badid" = 0 ] || row rulesets unreadable
else
  unreadable=1; row rulesets unreadable
fi

# JUDGE: every judgement, from the details, the branch list and the flags. Prints the weakened and
# branch rows, then one `STATE<TAB>json` line the shell reads (kit id, weakened, not-covered list).
JUDGE='
def bypass_visible: has("bypass_actors") and ((._failed // false) | not);
def inc: (.conditions.ref_name.include // []);
def globre: gsub("(?<c>[.+^$(){}|\\\\])"; "\\\(.c)") | gsub("\\*"; ".*") | gsub("\\?"; ".") | "^" + . + "$";
def kit_covers($b): inc as $i | ($i | index(["~ALL"])) != null or ($i | index(["refs/heads/\($b.name)"])) != null
  or ($b.def and ($i | index(["~DEFAULT_BRANCH"])) != null);
def pat_match($p; $s): ($p | startswith("~") | not) and ($s | test($p | globre));
def may_target($b): (._failed // false)
  or (inc | any(.[]; . == "~ALL" or . == "refs/heads/\($b.name)" or ($b.def and . == "~DEFAULT_BRANCH")
      or pat_match(.; "refs/heads/\($b.name)")));
def deletes: (._failed // false) or ((.enforcement == "active") and any((.rules // [])[]; .type == "deletion"));
def first_fail: if .enforcement != "active" then "enforcement is not active"
  elif (any((.rules // [])[]; .type == "deletion") | not) then "no deletion rule"
  elif (.conditions.ref_name.exclude // null) != [] then "exclude is not empty"
  elif .bypass_actors != [] then "bypass list is not empty" else null end;
. as $rs | $bl as $bs
| [ $rs[] | select(.name == $kitname) ] as $kits
| (if ($kits | length) > 1 then {w: true, kit: null, rows: ["weakened\t\([$kits[].id | tostring] | join(","))\tduplicate name"]}
   elif ($kits | length) == 1 then
     ($kits[0]) as $k
     | if ($k | bypass_visible) | not then {w: false, kit: $k, kstate: "hidden", rows: []}
       elif ($k | first_fail) != null then {w: true, kit: $k, kstate: "weakened", rows: ["weakened\t\($k.id)\t\($k | first_fail)"]}
       else {w: false, kit: $k, kstate: "intact", rows: []} end
   else {w: false, kit: null, rows: []} end) as $K
| ( [ $bs[] as $b
      | if $unread == 1 then [$b.name, "cannot-verify", "rulesets unreadable"]
        elif $K.kstate == "intact" and ($K.kit | kit_covers($b)) then [$b.name, "covered", "the kit ruleset"]
        elif $K.kstate == "hidden" and ($K.kit | (._failed // false) or kit_covers($b)) then [$b.name, "cannot-verify", "the kit ruleset bypass list is not visible"]
        else
          [ $rs[] | select(.name != $kitname) | select(deletes) | select(may_target($b)) ] as $c
          | if any($c[]; bypass_visible | not) then [$b.name, "cannot-verify", "a deletion ruleset that may target it hides its bypass list"]
            elif $K.kstate == "intact" then [$b.name, "unsafe", "not in the kit ruleset include"]
            elif ($c | length) == 0 then [$b.name, "unsafe", "no deletion rule"]
            elif ([ $c[].bypass_actors[] ] | length) > 0 then
              [$b.name, "unsafe", ([ $c[].bypass_actors[] | "\(.actor_type) \(.actor_id) (\(.bypass_mode))" ] | join(", "))]
            else [$b.name, "unsafe", "only rulesets other than the kit ruleset hold the deletion rule"] end
        end ] ) as $rows
| ($K.rows[]),
  ($rows[] | "branch\t\(.[0])\t\(.[1])\t\(.[2])"),
  "STATE\t\({kit: ($K.kit.id // null), kstate: ($K.kstate // null), weakened: $K.w,
             notcovered: [ $rows[] | select(.[1] != "covered") | .[0] ]} | tojson)"
'

judge() {  # judge: prints the rows; sets STATE
  local out
  out="$(printf '%s' "$details" | jq -r --argjson bl "$blist" --arg kitname "$KIT" --argjson unread "$unreadable" "$JUDGE")" \
    || die 2 "internal: the judgement failed"
  printf '%s\n' "$out" | grep -v '^STATE	'
  STATE="$(printf '%s\n' "$out" | sed -n 's/^STATE	//p')"
}
judge
[ "$defok" = 1 ] || row branch "(default)" cannot-verify "repository unreadable"
notcovered="$(jq -r '.notcovered | join(",")' <<< "$STATE")"
[ "$defok" = 1 ] || notcovered="${notcovered:+$notcovered,}(default)"

if [ -n "$notcovered" ]; then
  case "$setting" in
    on) row finding unsafe-auto-delete "$notcovered" ;;
    unknown) row finding auto-delete-unverifiable "$notcovered" ;;
  esac
fi
if [ "$setting" = off ]; then
  args=""; while IFS= read -r b; do [ -n "$b" ] && args="$args --branch $b"; done <<< "$extra"
  row advice "from the project root: bash \"\$FORGE_KIT_DIR/scripts/forge-adapt-branch-safety.sh\" --apply$args"
  row advice "it creates the ruleset \"$KIT\" (deletion rule, no bypass) and only then turns head-branch auto-delete on"
fi

[ "$apply" = 1 ] || exit 0

ADMIN="admin rights are needed to change rulesets or repository settings; report only"
weakened="$(jq -r '.weakened' <<< "$STATE")"
if [ "$weakened" = true ] || [ "$unreadable" = 1 ] || [ "$defok" = 0 ]; then
  row refused "nothing written: the rulesets or the repository could not be judged"; exit 0
fi
kit="$(jq -r '.kit // empty' <<< "$STATE")"
if [ -z "$kit" ]; then
  inc="$(jq -c '[ .[] | if .def then "~DEFAULT_BRANCH" else "refs/heads/\(.name)" end ]' <<< "$blist")"
  body="$(jq -nc --arg n "$KIT" --argjson inc "$inc" \
    '{name: $n, target: "branch", enforcement: "active", bypass_actors: [],
      conditions: {ref_name: {include: $inc, exclude: []}}, rules: [{type: "deletion"}]}')"
  if ! resp="$(forge_api POST "/repos/$repo/rulesets" "$body" 2>/dev/null)"; then row refused "$ADMIN"; exit 0; fi
  kit="$(printf '%s' "$resp" | jq -r '.id // empty' 2>/dev/null)"
  [[ $kit =~ ^[0-9]+$ ]] || { row refused "the ruleset was sent but its id was not returned; setting left unchanged"; exit 0; }
  row applied ruleset "$kit"
fi

# Re-read the kit ruleset by id and judge again: a rename or an edit between the read and the
# write cannot pass. A failed re-read counts as not covered.
if one="$(forge_api GET "/repos/$repo/rulesets/$kit" 2>/dev/null)" \
   && printf '%s' "$one" | jq -e 'type == "object"' >/dev/null 2>&1; then
  details="$(jq -c --argjson o "$one" --argjson id "$kit" '[ .[] | select(.id != $id) ] + [$o]' <<< "$details")"
else
  details="$(jq -c --argjson id "$kit" --arg n "$KIT" '[ .[] | select(.id != $id) ] + [{id: $id, name: $n, _failed: true}]' <<< "$details")"
fi
STATE="$(printf '%s' "$details" | jq -r --argjson bl "$blist" --arg kitname "$KIT" --argjson unread 0 "$JUDGE" | sed -n 's/^STATE	//p')"
# The rulesets list travels on stdin, never as one argument: an argument is capped at 128 KiB (#409).
if [ "$(jq -r '.kstate == "intact" and (.notcovered | length) == 0 and (.weakened | not)' <<< "$STATE")" != true ]; then
  if [ "$(jq -r '.kstate' <<< "$STATE")" = intact ]; then
    row refused "the kit ruleset does not cover every branch on re-read; setting left unchanged (widen it by hand)"
  else
    row refused "the kit ruleset could not be confirmed on re-read (its bypass list is not visible, or the read failed); setting left unchanged"
  fi
  exit 0
fi
[ "$setting" = on ] && exit 0
if ! forge_set_delete_branch_on_merge true 2>/dev/null; then row refused "$ADMIN"; exit 0; fi
if [ "$(forge_delete_branch_on_merge 2>/dev/null)" = true ]; then row applied setting true
else row refused "the setting was sent but the read-back did not confirm it"; fi
exit 0
