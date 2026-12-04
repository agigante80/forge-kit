#!/usr/bin/env bash
# Contract test for coderabbit-config/assets/check-coderabbit-applied.sh (#612).
#
# The script reads what the CodeRabbit app says it applied, so its worst failure is an exit 0 on
# text the app did not write: a human's copy, another app's bot, or a reply the bot was steered
# into. Every case runs against a stub gh on PATH with no network. The blocks are shaped like the
# real ones on this repository's own pull requests, with fake SHAs.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(git -C "$HERE" rev-parse --show-toplevel)"
SRC="$ROOT/plugins/forge-kit-review/skills/coderabbit-config/assets/check-coderabbit-applied.sh"

pass=0; fail=0
ok()  { echo "  ok: $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL: $1"; fail=$((fail + 1)); }
expect() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (expected '$2', got '$3')"; fi; }
contains() { if grep -qF -- "$1" <<< "$2"; then ok "$3"; else bad "$3 (no '$1' in output)"; fi; }
lacks() { if grep -qF -- "$1" <<< "$2"; then bad "$3 ('$1' in output)"; else ok "$3"; fi; }

T="$(mktemp -d "${TMPDIR:-/tmp}/test-cr-applied.XXXXXX")"
trap 'rm -rf "$T"' EXIT
H=1111111111111111111111111111111111111111
S=2222222222222222222222222222222222222222
S1=3333333333333333333333333333333333333333
S2=4444444444444444444444444444444444444444
HP=1111111999999999999999999999999999999999   # shares H's first 7 characters

# The stub gh: answers from $FIX, logs every argument vector, one per line.
mkdir -p "$T/bin" "$T/nogh"
cat > "$T/bin/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FIX/log"
case "$*" in
  "repo view"*) echo "o/r" ;;
  "api repos/o/r/pulls/12 --jq .head.sha") cat "$FIX/head" ;;
  *"issues/12/comments"*) [ -e "$FIX/fail_comments" ] && exit 1; cat "$FIX/comments" ;;
  *"pulls/12/reviews"*) cat "$FIX/reviews" ;;
  *) exit 1 ;;
esac
STUB
chmod +x "$T/bin/gh"
for t in jq bash env cat sed grep printf mktemp rm dirname; do
  p=$(command -v "$t") && ln -sf "$p" "$T/nogh/$t"
done
export FIX="$T/fix"

# block <file> <commit sha> <layers> [extra line]: a Run configuration block as the app prints it.
block() {
  printf '<details>\n<summary>Run configuration</summary>\n<dl><dd><br>\n\n'
  printf -- '- **Source mode**: Auto\n- **Repository**: [o/r](<https://github.com/o/r>)\n'
  [ "$1" = "-" ] || printf -- '- **File**: [%s](<https://github.com/o/r/blob/%s/%s>)\n' "$1" "$2" "$1"
  [ "$2" = "-" ] || printf -- '- **Commit**: [%s](<https://github.com/o/r/commit/%s>)\n' "${2:0:7}" "$2"
  [ "$3" = "-" ] || printf -- '- **Layers**: %s\n' "$3"
  [ $# -lt 4 ] || printf -- '%s\n' "$4"
  printf -- '- **Review profile**: CHILL\n</dd></dl>\n</details>\n'
}
quote() { sed 's/^/> /'; }
WALK='<!-- This is an auto-generated comment: summarize by coderabbit.ai -->'
# item <id> <login> <type> <time field> <time> <body>; comment items also carry created_at.
item() { jq -n --argjson id "$1" --arg l "$2" --arg t "$3" --arg k "$4" --arg v "$5" --arg b "$6" \
  '{id: $id, user: {login: $l, type: $t}, body: $b} + {($k): $v}'; }
walk() { jq -n --argjson id "$1" --arg c "$2" --arg u "$3" --arg b "$WALK
$4" '{id: $id, user: {login: "coderabbitai[bot]", type: "Bot"}, created_at: $c, updated_at: $u, body: $b}'; }
review() { item "$1" "coderabbitai[bot]" Bot submitted_at "$2" "$3"; }
fresh() { rm -rf "$FIX"; mkdir -p "$FIX"; echo "$H" > "$FIX/head"; echo '[]' > "$FIX/comments"; echo '[]' > "$FIX/reviews"; : > "$FIX/log"; }
comments() { jq -s '.' > "$FIX/comments"; }
reviews() { jq -s '.' > "$FIX/reviews"; }
run() { out=$(PATH="${P:-$T/bin:$PATH}" bash "$SRC" "$@" 2>"$T/err"); rc=$?; err=$(cat "$T/err"); }
CLEAN_H="$(block .coderabbit.yaml "$H" 'Repository YAML')"

echo "the script itself"
if bash -n "$SRC"; then ok "it parses"; else bad "it parses"; fi
# The shape, not the number: a pinned number fails every later bump.
if [[ $(sed -n 2p "$SRC") =~ ^#\ check-coderabbit-applied-version:\ [1-9][0-9]*$ ]]; then ok "the version marker is on line 2"; else bad "the version marker is on line 2"; fi
if grep -Eq 'mapfile|readarray|declare -A|\$\{[a-z_]+,,\}|\$\{[a-z_]+\^\^\}' "$SRC"; then bad "it uses a bash 4 feature"; else ok "it uses no bash 4 feature"; fi
if grep -qw eval "$SRC"; then bad "it evaluates text"; else ok "it has no eval"; fi

echo "positive"
fresh; review 1 2026-11-29T07:10:00Z "$CLEAN_H" | reviews
walk 2 2026-11-29T07:00:00Z 2026-11-29T07:20:00Z "$(block .coderabbit.yaml "$S" 'Repository YAML')" | comments
run --pr 12 --repo o/r
expect "a clean head block in a review exits 0" 0 "$rc"
expect "and prints one stdout line" 1 "$(grep -c . <<< "$out")"
contains "PR 12: CodeRabbit applied .coderabbit.yaml at 1111111" "$out" "naming the pull request, the file and the short commit"
expect "and nothing on stderr" "" "$err"
if grep -Eq -- '(^| )(-X|--method|-f|-F|--input|--field|--raw-field)( |$)' "$FIX/log"; then bad "a passing run made only GET calls"; else ok "a passing run made only GET calls"; fi
expect "and made the three reads" 3 "$(grep -c '^api ' "$FIX/log")"

fresh; walk 2 2026-11-29T07:00:00Z 2026-11-29T07:20:00Z "$(block .coderabbit.yaml "$H" 'Repository YAML' | quote)" | comments
run --pr 12 --repo o/r
expect "a block only in the Walkthrough, quoted inside details, exits 0" 0 "$rc"
contains "(Walkthrough, Repository YAML)" "$out" "and names the Walkthrough"

fresh; { echo '[{"id": 1, "user": {"login": "someone", "type": "User"}, "body": "hi", "created_at": "2026-11-29T06:00:00Z", "updated_at": "2026-11-29T06:00:00Z"}]'
  walk 2 2026-11-29T07:00:00Z 2026-11-29T07:20:00Z "$CLEAN_H" | jq -s '.'; } > "$FIX/comments"
run --pr 12 --repo o/r
expect "the head block on page 2 of the comments exits 0" 0 "$rc"

fresh; { review 1 2026-11-29T07:10:00Z "$CLEAN_H"; review 3 2026-11-29T07:30:00Z "$(block .coderabbit.yaml "$S" 'Repository YAML')"; } | reviews
run --pr 12 --repo o/r
expect "a head block wins over a later review naming another commit" 0 "$rc"
expect "with stderr empty" "" "$err"

# Selection compares the full SHA: a newer block whose commit only shares H's first 7 characters
# must not be chosen over an older block at H.
fresh; { review 1 2026-11-29T07:10:00Z "$CLEAN_H"; review 3 2026-11-29T07:30:00Z "$(block .coderabbit.yaml "$HP" 'Repository YAML')"; } | reviews
run --pr 12 --repo o/r
expect "a newer block sharing the head's prefix loses to the head block" 0 "$rc"

fresh; { walk 2 2026-11-29T07:00:00Z 2026-11-29T07:20:00Z "$CLEAN_H"
  walk 5 2026-11-29T07:40:00Z 2026-11-29T07:40:00Z "$(block .coderabbit.yaml "$S" 'Repository YAML')"; } | comments
run --pr 12 --repo o/r
expect "the earliest of two marked comments is the Walkthrough (clean earliest)" 0 "$rc"
# The swap: the earlier names S and the later, a reply that copied the marker, is clean at H.
fresh; { walk 2 2026-11-29T07:00:00Z 2026-11-29T07:20:00Z "$(block .coderabbit.yaml "$S" 'Repository YAML')"
  walk 5 2026-11-29T07:40:00Z 2026-11-29T07:40:00Z "$CLEAN_H"; } | comments
run --pr 12 --repo o/r
expect "a later marked reply is never read: exits 1" 1 "$rc"
contains "PR 12: Commit: the Walkthrough names $S" "$err" "and names the earliest's commit"

fresh; echo "$H" > "$FIX/head"; review 1 2026-11-29T07:10:00Z "$CLEAN_H" | reviews
run --pr 12
expect "the repository and head default from gh" 0 "$rc"
contains "repo view" "$(cat "$FIX/log")" "the repository came from gh repo view"
contains "api repos/o/r/pulls/12 --jq .head.sha" "$(cat "$FIX/log")" "the head came from the pull request"

fresh; review 1 2026-11-29T07:10:00Z "$(block .coderabbit.yml "$H" 'Repository YAML')" | reviews
run --pr 12 --repo o/r --file .coderabbit.yml
expect "--file names another config" 0 "$rc"

echo "negative: the block"
neg() { # neg <label> <block> <exit> <stderr text>
  fresh; review 1 2026-11-29T07:10:00Z "$2" | reviews; run --pr 12 --repo o/r
  expect "$1: exits $3" "$3" "$rc"; contains "$4" "$err" "$1: says $4"; expect "$1: prints nothing on stdout" "" "$out"
}
neg "an inherited layer" "$(block .coderabbit.yaml "$H" 'Repository YAML, Organization UI (inherited)')" 1 'PR 12: Layers: reads "Repository YAML, Organization UI (inherited)"'
expect "an inherited layer is one line" 1 "$(grep -c . <<< "$err")"
neg "the vendor-page Path form" "$(block .coderabbit.yaml "$H" 'Path: .coderabbit.yaml')" 1 "PR 12: Layers:"
neg "another config file" "$(block .coderabbit.yml "$H" 'Repository YAML')" 1 'PR 12: File: the review names ".coderabbit.yml"'
neg "another commit" "$(block .coderabbit.yaml "$S" 'Repository YAML')" 1 "PR 12: Commit: the review names $S, not the head $H"
neg "a commit sharing the head's 7-character prefix" "$(block .coderabbit.yaml "$HP" 'Repository YAML')" 1 "PR 12: Commit: the review names $HP"
neg "no Commit line" "$(block .coderabbit.yaml - 'Repository YAML')" 1 "PR 12: Commit: the line is missing"
neg "no File line" "$(block - "$H" 'Repository YAML')" 1 "PR 12: File: the line is missing"
neg "no Layers line" "$(block .coderabbit.yaml "$H" -)" 1 "PR 12: Layers: the line is missing"
neg "a parsing error" "$(printf '%s\n%s' '.coderabbit.yaml has a parsing error' "$CLEAN_H")" 1 "PR 12: parsing error:"
neg "Enforced overrides (synthetic)" "$(block .coderabbit.yaml "$H" 'Repository YAML' '- **Enforced overrides**: reviews.profile')" 1 "PR 12: Enforced overrides:"
neg "a rate-limit notice" "Rate limit exceeded. Please wait." 1 "PR 12: no Run configuration block"

fresh; review 1 2026-11-29T07:10:00Z "$CLEAN_H" | reviews
walk 2 2026-11-29T07:00:00Z 2026-11-29T07:20:00Z "$(printf '%s\n' '> .coderabbit.yaml has a parsing error')" | comments
run --pr 12 --repo o/r
expect "a parsing warning in the Walkthrough fails a clean review block" 1 "$rc"

echo "negative: whose text"
fresh; walk 2 2026-11-29T07:00:00Z 2026-11-29T07:05:00Z "$(block .coderabbit.yaml "$S" 'Repository YAML')" > "$FIX/a"
item 3 "coderabbitai[bot]" Bot updated_at 2026-11-29T07:30:00Z "$CLEAN_H" | jq '. + {created_at: "2026-11-29T07:30:00Z"}' > "$FIX/b"
jq -s '.' "$FIX/a" "$FIX/b" > "$FIX/comments"; run --pr 12 --repo o/r
expect "a bot mention reply carrying a clean block is ignored: exits 1" 1 "$rc"
expect "with one Commit line naming the Walkthrough's commit" 1 "$(grep -c "^PR 12: Commit: the Walkthrough names $S" <<< "$err")"

fresh; item 3 "coderabbitai[bot]" Bot updated_at 2026-11-29T07:30:00Z "$CLEAN_H" | jq '. + {created_at: "2026-11-29T07:30:00Z"}' | comments
run --pr 12 --repo o/r
expect "only a bot mention reply holds a block: exits 1" 1 "$rc"
contains "no Run configuration block" "$err" "and says no block"
expect "and prints nothing on stdout" "" "$out"

fresh; item 1 someone User updated_at 2026-11-29T07:00:00Z "hello" | comments; run --pr 12 --repo o/r
expect "only human comments exit 4" 4 "$rc"
contains "no CodeRabbit text on pull request 12 yet" "$err" "and say so"
expect "and print nothing on stdout" "" "$out"
fresh; item 1 someone User updated_at 2026-11-29T07:00:00Z "$WALK
$CLEAN_H" | jq '. + {created_at: "2026-11-29T07:00:00Z"}' | comments; run --pr 12 --repo o/r
expect "a human copy of a clean block exits 4" 4 "$rc"
fresh; item 1 "coderabbitai[bot]" User updated_at 2026-11-29T07:00:00Z "$WALK
$CLEAN_H" | jq '. + {created_at: "2026-11-29T07:00:00Z"}' | comments; run --pr 12 --repo o/r
expect "the bot login with type User exits 4" 4 "$rc"
fresh; item 1 "other-app[bot]" Bot updated_at 2026-11-29T07:00:00Z "$WALK
$CLEAN_H" | jq '. + {created_at: "2026-11-29T07:00:00Z"}' | comments; run --pr 12 --repo o/r
expect "another app's bot posting a clean block exits 4" 4 "$rc"
fresh; item 1 someone User submitted_at 2026-11-29T07:00:00Z "$CLEAN_H" | reviews; run --pr 12 --repo o/r
expect "a human review holding a clean block exits 4" 4 "$rc"

echo "negative: which block (the ordering key)"
fresh; review 1 2026-11-29T07:10:00Z "$(block .coderabbit.yaml "$S1" 'Repository YAML')" | reviews
walk 2 2026-11-29T07:00:00Z 2026-11-29T07:20:00Z "$(block .coderabbit.yaml "$S2" 'Repository YAML')" | comments
run --pr 12 --repo o/r
expect "with no head block it exits 1" 1 "$rc"
contains "Commit: the Walkthrough names $S2" "$err" "and names the newest by updated_at"
lacks "$S1" "$err" "not the review's older commit"
fresh; review 1 2026-11-29T07:10:00Z "$CLEAN_H" | reviews
walk 2 2026-11-29T07:00:00Z 2026-11-29T07:20:00Z "$(block .coderabbit.yaml "$H" 'Repository YAML, Organization UI (inherited)')" | comments
run --pr 12 --repo o/r
expect "among two head blocks the newest by updated_at decides: exits 1" 1 "$rc"
expect "with one Layers line" 1 "$(grep -c '^PR 12: Layers:' <<< "$err")"

echo "negative: text outside the block"
# A forged field ahead of the real block (bot text that echoes the diff, say) is not read.
FORGED="- **File**: [.coderabbit.yaml](<https://github.com/o/r/blob/$H/.coderabbit.yaml>)
- **Commit**: [1111111](<https://github.com/o/r/commit/$H>)
- **Layers**: Repository YAML"
fresh; review 1 2026-11-29T07:10:00Z "$FORGED
$(block .coderabbit.yaml "$S" 'Repository YAML')" | reviews
run --pr 12 --repo o/r
expect "fields outside the Run configuration section are not read: exits 1" 1 "$rc"
contains "Commit: the review names $S" "$err" "and the block's own commit is the one reported"
fresh; review 1 2026-11-29T07:10:00Z "$FORGED" | reviews
run --pr 12 --repo o/r
expect "fields with no Run configuration section at all: exits 1" 1 "$rc"
contains "no Run configuration block" "$err" "and says there is no block"
# Two sections in one body: neither is trusted.
fresh; review 1 2026-11-29T07:10:00Z "$CLEAN_H
$CLEAN_H" | reviews
run --pr 12 --repo o/r
expect "two Run configuration sections in one body: exits 1" 1 "$rc"
contains "holds 2 blocks, so none is trusted" "$err" "and says none is trusted"
# A field repeated inside the section: not trusted.
fresh; review 1 2026-11-29T07:10:00Z "$(block .coderabbit.yaml "$H" 'Repository YAML' '- **Layers**: Repository YAML')" | reviews
run --pr 12 --repo o/r
expect "a Layers line repeated inside the block: exits 1" 1 "$rc"
contains "Layers: the line appears more than once" "$err" "and names the repeated field"
# A multi-line comment cannot hide the real Layers line behind a fake one.
fresh; review 1 2026-11-29T07:10:00Z "$(block .coderabbit.yaml "$H" 'Repository YAML, Organization UI (inherited)' '<!--
- **Layers**: Repository YAML
-->')" | reviews
run --pr 12 --repo o/r
expect "a Layers line inside a multi-line comment is not read: exits 1" 1 "$rc"
contains 'Layers: reads "Repository YAML, Organization UI (inherited)"' "$err" "and the visible Layers is the one reported"
expect "and only that one Layers finding (the commented line is not a second Layers)" 1 "$(grep -c '^PR 12: Layers:' <<< "$err")"
# An unclosed-looking <!-- ahead of the real section, closed after it, swallows that section: a
# forged section after the close must not be read.
fresh; review 1 2026-11-29T07:10:00Z "echoed <!--
$(block .coderabbit.yaml "$S" 'Repository YAML')
-->
$CLEAN_H" | reviews
run --pr 12 --repo o/r
expect "a comment that swallows the real section: exits 1" 1 "$rc"
contains "an HTML comment covers a Run configuration header" "$err" "and says a comment covers a header"
# The section ends at its </details>: a line after it is not part of the block.
fresh; review 1 2026-11-29T07:10:00Z "$CLEAN_H
- **Enforced overrides**: reviews.profile" | reviews
run --pr 12 --repo o/r
expect "an Enforced overrides line after the block's </details> is not read: exits 0" 0 "$rc"
# The vendor's real summary line wraps the title in strong, picture and img tags.
fresh; review 1 2026-11-29T07:10:00Z "$(block .coderabbit.yaml "$H" 'Repository YAML' | sed 's#<summary>Run configuration</summary>#<summary><strong><picture><source media="(prefers-color-scheme: dark)" srcset="x.svg"><img src="y.svg" width="16" alt=""></picture> Run configuration</strong></summary>#')" | reviews
run --pr 12 --repo o/r
expect "the vendor's tagged summary line is found: exits 0" 0 "$rc"

echo "usage and tools"
fresh; run --pr abc; expect "--pr abc exits 2" 2 "$rc"; contains "--pr needs a number" "$err" "and says --pr needs a number"
run; expect "no --pr exits 2" 2 "$rc"
run --pr '12/../x'; expect "a path in --pr exits 2" 2 "$rc"
run --pr 12 --repo 'a/b?c'; expect "a query in --repo exits 2" 2 "$rc"
run --pr 12 --repo o/r --head abc1234; expect "a short --head exits 2" 2 "$rc"
# A newline is a whole-value failure: grep would match the first line alone and pass the rest.
run --pr 12 --repo $'o/r\nx'; expect "a newline in --repo exits 2" 2 "$rc"
run --pr 12 --repo o/r --head "$H"$'\nx'; expect "a newline after a valid --head exits 2" 2 "$rc"
contains "--head needs a 40-character SHA" "$err" "and says so"
expect "and no gh call was made for the bad arguments" "" "$(cat "$FIX/log")"
run --bogus; expect "an unknown option exits 2" 2 "$rc"
run --help; expect "--help exits 0" 0 "$rc"; contains "--pr" "$out" "and prints the usage"
P="$T/nogh" run --pr 12 --repo o/r; expect "no gh exits 3" 3 "$rc"; contains "gh is required" "$err" "and says gh is required"
mkdir -p "$T/nojq"; for t in bash env cat sed grep printf; do ln -sf "$(command -v "$t")" "$T/nojq/$t"; done; ln -sf "$T/bin/gh" "$T/nojq/gh"
P="$T/nojq" run --pr 12 --repo o/r; expect "no jq exits 2" 2 "$rc"; contains "jq is required" "$err" "and says jq is required"
fresh; review 1 2026-11-29T07:10:00Z "$CLEAN_H" | reviews; touch "$FIX/fail_comments"; run --pr 12 --repo o/r
expect "a failing gh call exits 3" 3 "$rc"; expect "with empty stdout" "" "$out"
fresh; echo 'not json' > "$FIX/comments"; run --pr 12 --repo o/r
expect "a reply that is not JSON exits 3" 3 "$rc"

echo "a skipped pull request (#621)"
SKIPM='<!-- This is an auto-generated comment: skip review by coderabbit.ai -->'
STAR='This repository does not receive automatic reviews because it has fewer than 10 stars.'
# skipnotice <reason line> [-]: the Walkthrough body after the summarize marker, in the order seen
# on #618, ending with a clean head block as the real notice does; a second argument `-` drops it.
skipnotice() {
  printf '%s\n' '<!-- review_stack_entry_start -->' \
    '<a href="https://app.coderabbit.ai/change-stack/o/r/pull/12"><picture><img alt="stack"></picture></a>' \
    '<!-- review_stack_entry_end -->' "$SKIPM" '> [!IMPORTANT]' '> ## Review skipped' '> ' "> $1" '> ' \
    '> - [ ] <!-- {"checkboxId": "x"} --> Trigger review'
  [ "${2:-}" = "-" ] || printf '%s\n' "$CLEAN_H"
}
fresh; walk 2 2026-11-29T07:00:00Z 2026-11-29T07:20:00Z "$(skipnotice "$STAR")" | comments
run --pr 12 --repo o/r
expect "a skip notice with no review exits 5" 5 "$rc"
expect "with the star reason on stderr, exactly" "PR 12: skipped: $STAR" "$err"
expect "and empty stdout" "" "$out"
fresh; walk 2 2026-11-29T07:00:00Z 2026-11-29T07:20:00Z "$(skipnotice 'Auto incremental reviews are disabled on this repository.')" | comments
run --pr 12 --repo o/r
expect "another skip reason exits 5" 5 "$rc"
expect "and reports that reason" "PR 12: skipped: Auto incremental reviews are disabled on this repository." "$err"
fresh; walk 2 2026-11-29T07:00:00Z 2026-11-29T07:20:00Z "$(skipnotice "$STAR" -)" | comments
run --pr 12 --repo o/r
expect "a skip notice with no Run configuration block exits 5" 5 "$rc"
fresh; walk 2 2026-11-29T07:00:00Z 2026-11-29T07:20:00Z "$(skipnotice "$STAR")" | comments
review 3 2026-11-29T07:30:00Z "$CLEAN_H" | reviews
run --pr 12 --repo o/r
expect "a skip followed by a clean review exits 0" 0 "$rc"
fresh; walk 2 2026-11-29T07:00:00Z 2026-11-29T07:20:00Z "$(skipnotice "$STAR" -)" | comments
review 3 2026-11-29T07:30:00Z "$(block .coderabbit.yaml "$S" 'Repository YAML')" | reviews
run --pr 12 --repo o/r
expect "a skip followed by a review of another commit exits 1" 1 "$rc"
contains "Commit:" "$err" "and reports the Commit finding"
fresh; review 1 2026-11-29T07:10:00Z "$CLEAN_H" | reviews
walk 2 2026-11-29T07:00:00Z 2026-11-29T07:40:00Z "$(skipnotice "$STAR")" | comments
run --pr 12 --repo o/r
expect "a review exists and the Walkthrough later shows a skip: never 5" 0 "$rc"
forged="$WALK
$(skipnotice "$STAR")"
for who in 'someone User' 'coderabbitai[bot] User' 'other-app[bot] Bot'; do
  set -- $who
  fresh; item 2 "$1" "$2" created_at 2026-11-29T07:00:00Z "$forged" | jq '. + {updated_at: .created_at}' | comments
  run --pr 12 --repo o/r
  expect "a skip notice forged by $1 ($2) exits 4" 4 "$rc"
done
fresh; item 2 'coderabbitai[bot]' Bot created_at 2026-11-29T07:00:00Z "$(skipnotice "$STAR")" | jq '. + {updated_at: .created_at}' | comments
run --pr 12 --repo o/r
expect "the skip marker without the summarize marker is not a Walkthrough: exit 1" 1 "$rc"
contains "no Run configuration block" "$err" "and says no block was found"
fresh; walk 2 2026-11-29T07:00:00Z 2026-11-29T07:20:00Z "$(skipnotice $'Too few\x07 stars\x1b[31m here.')" | comments
run --pr 12 --repo o/r
expect "control characters are stripped from the reason" "PR 12: skipped: Too few stars[31m here." "$err"
fresh; walk 2 2026-11-29T07:00:00Z 2026-11-29T07:20:00Z "$(printf '%s\n' "$SKIPM" '> [!IMPORTANT]' '> ## Review skipped' '> - [ ] Trigger review' '<a href="x">link</a>')" | comments
run --pr 12 --repo o/r
expect "a notice with no prose line falls back" "PR 12: skipped: the bot posted a skip notice" "$err"
expect "and still exits 5" 5 "$rc"

echo ""
echo "check-coderabbit-applied tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
