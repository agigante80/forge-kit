#!/usr/bin/env bash
# Contract test for check-public-leaks.sh, the public half of the leak guard (#155, split from #99).
#
# WHY EVERY RULE GETS A NEAR-MISS CASE. All three rules are shape rules with an escape hatch, and a
# shape rule fails by being too eager, not by being too quiet. `/home/user/` has to survive, because
# a document explaining where a file lives has to say so; `~/projects` has to survive, because it is
# the canonical example root; `noreply@` has to survive, because it cannot reach a mailbox. A suite
# that only proved the patterns fire would ship a guard nobody can write documentation under, and
# the first response to that is to delete the guard.
#
# WHY THIS FILE IS IN forge-kit's OWN ALLOW-FILE. It is the one place a real-shaped home path and a
# real-shaped address must appear as literals. The samples are what prove the patterns can fire, and
# a guard that cannot fire reports a safety it is not providing. The scanner skips ITSELF without
# being asked (its own source carries the patterns); it skips this file only because forge-kit's
# allow-file says so, which is the general mechanism proving itself rather than a second exemption.

set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT/plugins/forge-kit-security/skills/leak-guard/assets/check-public-leaks.sh"
LIB="$ROOT/plugins/forge-kit-security/skills/leak-guard/assets/leak-lib.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

passed=0; failed=0
ok()  { printf '  ok: %s\n' "$1"; passed=$((passed+1)); }
bad() { printf '  FAIL: %s\n' "$1"; failed=$((failed+1)); }
expect() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (expected '$2', got '$3')"; fi; }
lacks()    { if grep -qF -- "$1" <<< "$2"; then bad "$3 (found '$1')"; else ok "$3"; fi; }
contains() { if grep -qiF -- "$1" <<< "$2"; then ok "$3"; else bad "$3 (no '$1' in '$2')"; fi; }

[ -f "$SCRIPT" ] || { echo "missing script: $SCRIPT"; exit 1; }
[ -f "$LIB" ] || { echo "missing library: $LIB"; exit 1; }

# --- helpers ---------------------------------------------------------------
# Run the scanner over one file whose single line is $1. Echoes the exit code; output in $OUT.
OUT=""
scan_line() {
  local content="$1"; shift
  printf '%s\n' "$content" > "$WORK/sample.txt"
  OUT="$("$SCRIPT" "$@" "$WORK/sample.txt" 2>"$WORK/err.txt")"
  echo $?
}
# "does this line trip any rule?" as yes/no, which is what a near-miss case actually asserts.
trips() { local rc; rc="$(scan_line "$@")"; [ "$rc" = "1" ] && echo yes || echo no; }

echo "== rule A: absolute home paths, by shape =="
expect "a real /home/<name>/ path trips"        yes "$(trips '/home/alice/notes.txt')"
expect "a real /Users/<name>/ path trips"       yes "$(trips 'see /Users/bob/Desktop/x')"
expect "the /home/user/ placeholder survives"   no  "$(trips 'install to /home/user/.claude/')"
expect "the /home/<user>/ placeholder survives" no  "$(trips 'install to /home/<user>/.claude/')"
expect "the /home/.../ placeholder survives"    no  "$(trips 'install to /home/.../.claude/')"
expect "the /home/\$USER/ form survives"         no  "$(trips 'install to /home/$USER/.claude/')"
expect "/Users/username/ survives"              no  "$(trips 'install to /Users/username/x')"
expect "/home/ with no segment does not trip"   no  "$(trips 'the /home/ directory')"
# /home/.. is the relative-path idiom, not a username: the segment strips to nothing, and before
# this fix nothing in the allow-file could suppress it either (fleet hit: actual-mcp-server's
# budget_loader_postcondition.test.js).
expect "the /home/.. relative-path idiom survives" no  "$(trips 'require(from + "/home/../fixtures")')"
expect "/home/alice/ still trips (no regression from the /home/.. fix)" yes \
  "$(trips '/home/alice/notes.txt')"

# #230: /home/ INSIDE a relative path is a directory called home, not a home directory. Rule A is
# anchored the way rule C is (#211): the byte before /home/ or /Users/ must not be a word byte or a
# dot. A real path always starts at a boundary (a quote, =, (, a space, start of line).
# #223: the scanner's own comments must not look like a leak to a HOST project's guard. The asset
# skips itself, but two of seventeen rollout repositories carried an independent "no home path in
# any tracked file" test that fired on the scanner's doc examples the moment it was copied in. The
# examples are kept (a rule without its firing shape is unreviewable) in placeholder form.
echo "== the scanner's own source carries no real-shaped example (#223) =="
# The classes admit case and digits (a host guard's would), and a home path needs no trailing
# slash to look real, so `/home/<word>` with no slash counts too (review round 1). Placeholder
# forms and the redaction demo (`/home/ab***/`) are the only exclusions.
HOSTRE='/home/[A-Za-z0-9._-]+|/Users/[A-Za-z0-9._-]+|~/[A-Za-z0-9._-]+/|[A-Za-z0-9._-]+@[A-Za-z0-9-]+\.[A-Za-z]+'
expect "the whole asset has zero lines matching a host guard's shapes" 0 "$(grep -E "$HOSTRE" "$SCRIPT" | grep -vcE '/home/<|/Users/<|~/<|<name>@|\*\*\*/' )"
M223="$WORK/mutant-223.sh"; sed '3s|^|# documentation example: a person at /home/alice/notes\n|' "$SCRIPT" > "$M223"
expect "a real-shaped example reintroduced into one comment is found, exactly once, at line 3 (documentation example matches a real-path shape)" 3 "$(grep -nE "$HOSTRE" "$M223" | grep -vE '/home/<|/Users/<|~/<|<name>@|\*\*\*/' | cut -d: -f1 | tr '\n' ' ' | sed 's/ $//')"

echo "== rule A: a /home/ preceded by a word byte or a dot is not a home directory (#230) =="
expect "./home/Foo.vue (a relative import) does not trip"  no  "$(trips "import Foo from './home/Foo.vue'")"
expect "src/home/index.ts does not trip"                    no  "$(trips 'export * from "src/home/index.ts"')"
expect "./Users/bob/x does not trip (symmetry)"             no  "$(trips 'see ./Users/bob/x')"
expect "a URL path https://example.com/home/alice does not trip" no "$(trips 'https://example.com/home/alice')"
expect "/home/alice/x at the start of the line still trips" yes "$(trips '/home/alice/x')"
expect '"/home/alice" after a quote still trips'             yes "$(trips 'p = "/home/alice"')"
expect "path=/home/alice after = still trips"                yes "$(trips 'path=/home/alice')"
expect "(/home/alice) after ( still trips"                   yes "$(trips 'see (/home/alice)')"
expect "a space then /home/alice/x still trips"              yes "$(trips 'https://example.com/ /home/alice/x')"
expect "//home/alice (a doubled slash) still trips"          yes "$(trips 'x //home/alice/y')"
expect "see /Users/bob/Desktop/x still trips"                yes "$(trips 'see /Users/bob/Desktop/x')"
scan_line 'path=/home/alice/x' >/dev/null
expect "the evidence is the path without its boundary byte" "$WORK/sample.txt:1: home-path: /home/alice/" "$OUT"
scan_line 'see ~/home/x' >/dev/null
expect "~/home/x still lands on rule B with rule B's evidence (the anchor class excludes ~)" "$WORK/sample.txt:1: home-root: ~/home/" "$OUT"
printf 'root home\n' > "$WORK/allow-home"
expect "and its root allow entry still suppresses it (review round 1)" 0 "$(scan_line 'see ~/home/x' --allow-file "$WORK/allow-home")"
scan_line 'diff +/home/alice@corp.io' >/dev/null
expect "an anchor byte in the email class with an @ in the segment is still a home path, not an address" "$WORK/sample.txt:1: home-path: /home/alice@corp.io" "$OUT"
# The header names the shape it gives up, the way it names rule C's two.
expect "the header's shape list names the word-byte boundary" 1 "$(grep -c 'preceded by a word byte or a dot' "$SCRIPT")"
# The mutant: the anchor removed must report the relative import again, or the cases above prove nothing.
MUT230="$WORK/mutant-230.sh"; sed "s#^RE_HOME='(^|\[^A-Za-z0-9_.~\])(/home#RE_HOME='(/home#" "$SCRIPT" > "$MUT230"; chmod +x "$MUT230"
expect "mutant ledger (#230): the anchored RE_HOME line exists" 1 "$(grep -c "^RE_HOME='(^|\[^A-Za-z0-9_.~\])(/home" "$SCRIPT")"
expect "mutant ledger (#230): the anchor is gone from the mutant" 0 "$(grep -c "^RE_HOME='(^|" "$MUT230")"
printf '%s\n' "import Foo from './home/Foo.vue'" > "$WORK/m230.txt"
# #414: a crash is not a kill (#330). lk_expect runs the build, classifies it with
# scripts/mutant-crash.sh against lk_live, and only then calls expect; a crash prints
# `mutant #<name> crashed (<reason>)`. A message and exit 1 is exactly the 1 both cases expect.
. "$ROOT/scripts/mutant-crash.sh"
printf 'nothing to see here\n' > "$WORK/lk-clean.txt"
# lk_live <build> [options]: the build, with the case's leading options, on a one-line clean text
# file exits 0 with empty stdout and empty stderr.
lk_live() { local o; o="$("$@" "$WORK/lk-clean.txt" 2>&1)" || return 1; [ -z "$o" ]; }
lk_expect() {  # lk_expect <name> <rc> <build> <args...>: the last arg is the file, the rest options
  local name="$1" want="$2" build="$3" rc why text; shift 3
  case "$name" in
    230) text="mutant (#230): without the anchor the relative import is reported again" ;;
    *) text="mutant (#227): with a stripped-only compare the bracketed entry no longer matches as written" ;;
  esac
  "$build" "$@" >/dev/null 2>&1; rc=$?
  why=$(mutant_crash_reason_live "$build" lk_live "$build" "${@:1:$#-1}")
  if [ -n "$why" ]; then bad "mutant #$name crashed ($why)"; return; fi
  expect "$text" "$want" "$rc"
}
lk_expect 230 1 "$MUT230" "$WORK/m230.txt"
# Crash control (#414): $MUT230 plus a message and exit 1, the status the case expects. lk_expect
# runs in $( ), so its row stays out of the total, and the capture is not echoed.
sed '1a\
echo "boom360" >\&2; exit 1' "$MUT230" > "$WORK/mutant-230-crash.sh"; chmod +x "$WORK/mutant-230-crash.sh"
crash_ok=1
cmp -s "$WORK/mutant-230-crash.sh" "$MUT230" && crash_ok=0
cap=$(lk_expect 230 1 "$WORK/mutant-230-crash.sh" "$WORK/m230.txt")
case "$cap" in *"ok: mutant (#230)"*) crash_ok=0 ;; *"FAIL: mutant #230 crashed (the liveness run failed)"*) ;; *) crash_ok=0 ;; esac
[ "$crash_ok" = 1 ] && ok "crash control: lk_expect reports a crashing scanner as crashed, never as a kill" \
  || bad "crash control: lk_expect credited or missed a crashing scanner"

echo "== rule B: ~/ roots, by allowlist =="
expect "an unlisted ~/ root trips"              yes "$(trips 'cloned into ~/secret-clients/thing')"

# #227: a history rewrite that redacts a private root replaces it with a MARKER, and the scanner
# must know the two markers it will meet ([redacted], the fleet's convention; ***REMOVED***,
# filter-repo's default) or the very rewrite that removed the leak leaves the scan red. A marker
# is a literal, never a shape: ~/[myco]/ is still a root. Rule B compares the RAW root first and
# the stripped one second, as rule A does: strip_tail pops the marker's own "]", so a stripped-only
# compare could never match the literal, and an allow-file "root [redacted]" only worked without
# its closing bracket.
echo "== rule B and rule A: redaction markers are not roots or users (#227) =="
expect "~/[redacted]/ is not a root"                no  "$(trips 'see ~/[redacted]/notes')"
expect "~/<redacted>/ is not a root"                no  "$(trips 'see ~/<redacted>/notes')"
expect "~/***REMOVED***/ (filter-repo default) is not a root" no "$(trips 'see ~/***REMOVED***/notes')"
expect "/home/[redacted]/ is not a user"            no  "$(trips 'see /home/[redacted]/notes')"
expect "/home/<redacted>/ is not a user"            no  "$(trips 'see /home/<redacted>/notes')"
expect "/home/***REMOVED***/ is not a user"         no  "$(trips 'see /home/***REMOVED***/notes')"
expect "~/redacted/ (no brackets) is still a root"  yes "$(trips 'see ~/redacted/notes')"
expect "/home/redacted/ is still a user"            yes "$(trips 'see /home/redacted/notes')"
expect "~/[myco]/ is still a root: a marker is a literal, not a shape" yes "$(trips 'see ~/[myco]/notes')"
printf 'root [redacted]\n' > "$WORK/allow-marker"
printf 'root [redacted-other]\n' > "$WORK/allow-marker-other"
expect "an allow-file 'root [redacted]' works WITH its closing bracket (raw compare first)" 0 "$(scan_line 'see ~/[redacted]/notes' --allow-file "$WORK/allow-marker")"
expect "and a different bracketed root is not covered by it" 1 "$(scan_line 'see ~/[redacted-other]/notes' --allow-file "$WORK/allow-marker")"
expect "a bracketed allow entry matches its own root as written" 0 "$(scan_line 'see ~/[redacted-other]/notes' --allow-file "$WORK/allow-marker-other")"
expect "the header names the two markers" 1 "$(grep -c 'filter-repo.s own default' "$SCRIPT")"
# The mutant: rule B back to the stripped-only compare must fail the bracket-as-written case.
# Punctuation after the marker: the literal sits between the raw and the fully stripped forms
# (review round 1), so the compare runs at every step.
expect "~/[redacted]. at the end of a sentence is not a root"  no  "$(trips 'cloned into ~/[redacted].')"
expect "(~/[redacted]) in brackets is not a root"              no  "$(trips '(see ~/[redacted])')"
expect "/home/[redacted]. at the end of a sentence is not a user" no "$(trips 'was at /home/[redacted].')"
expect "~/[myco]. is still a root"                             yes "$(trips 'cloned into ~/[myco].')"
# The mutant: the stepwise compare replaced by the stripped-only one must fail the bracket-as-written case.
MUT227="$WORK/mutant-227.sh"; sed 's/^      in_list_stripping "$rawroot" "${ALLOW_ROOTS\[@\]}" && return 0   # every step (#227).*$/      strip_tail "$rawroot"; in_list "$STRIPPED" "${ALLOW_ROOTS[@]}" \&\& return 0/' "$SCRIPT" > "$MUT227"; chmod +x "$MUT227"
expect "mutant ledger (#227): the stepwise compare line exists" 1 "$(grep -c '^      in_list_stripping "$rawroot" "${ALLOW_ROOTS\[@\]}" && return 0   # every step (#227)' "$SCRIPT")"
cmp -s "$SCRIPT" "$MUT227" && bad "mutant ledger (#227): the sed did not apply" || ok "mutant ledger (#227): the mutant differs from the script"
printf 'see ~/[redacted-other]/notes\n' > "$WORK/m227.txt"
lk_expect 227 1 "$MUT227" --allow-file "$WORK/allow-marker-other" "$WORK/m227.txt"

echo "== the marker key: a custom redaction marker (#391) =="
printf 'marker [myco]\n' > "$WORK/allow-mk"
expect "marker [myco] silences ~/[myco]/x"                   0 "$(scan_line 'see ~/[myco]/x' --allow-file "$WORK/allow-mk")"
expect "marker [myco] silences /home/[myco]/x"               0 "$(scan_line 'see /home/[myco]/x' --allow-file "$WORK/allow-mk")"
expect "and /Users/[myco]/x"                                 0 "$(scan_line 'see /Users/[myco]/x' --allow-file "$WORK/allow-mk")"
expect "and with sentence punctuation after it"              0 "$(scan_line 'cloned into ~/[myco].' --allow-file "$WORK/allow-mk")"
expect "near miss: ~/[mycoX]/x is still a root"              1 "$(scan_line 'see ~/[mycoX]/x' --allow-file "$WORK/allow-mk")"
expect "near miss: /home/[mycoX]/x is still a user"         1 "$(scan_line 'see /home/[mycoX]/x' --allow-file "$WORK/allow-mk")"
expect "near miss: /home/[myc]/x is still a user"           1 "$(scan_line 'see /home/[myc]/x' --allow-file "$WORK/allow-mk")"
expect "without the entry ~/[myco]/x is still a root"        1 "$(scan_line 'see ~/[myco]/x')"
# Each refused value is pinned by its exit code AND by the message for its class (#440): an exit 2
# from the wrong arm would otherwise pass. The tab row stops the whitespace alternative resting
# on the space byte alone.
M_SHAPE='marker must be one bracketed token, [name]'
M_EMPTY='marker cannot be empty'
M_BYTES='marker cannot contain a slash, whitespace, a double quote or a backtick (a path segment yields none of them), so this entry could never match'
while IFS='|' read -r want v; do
  case "$v" in TAB) v=$'[a\tb]' ;; esac
  printf 'marker %s\n' "$v" > "$WORK/bad-mk"
  "$SCRIPT" --allow-file "$WORK/bad-mk" "$WORK/sample.txt" >/dev/null 2>"$WORK/err.txt"
  expect "marker '$v' refuses the run (#391)" 2 "$?"
  case "$want" in shape) m="$M_SHAPE: $v" ;; empty) m="$M_EMPTY, write [name]: $v" ;; *) m="$M_BYTES: $v" ;; esac
  contains "$m" "$(cat "$WORK/err.txt")" "marker '$v' is refused with the $want message (#440)"
done <<'MKREFUSE'
shape|myco
shape|[myco
shape|myco]
shape|[a]/
empty|[]
bytes|[a/b]
bytes|[a b]
bytes|TAB
bytes|[a"b]
bytes|[a`b]
MKREFUSE
contains "marker must be one bracketed token" "$(printf 'marker myco\n' > "$WORK/bad-mk"; "$SCRIPT" --allow-file "$WORK/bad-mk" "$WORK/sample.txt" 2>&1 >/dev/null)" "and the refusal says what a marker is"
contains "(want root, prefix, marker, email or skip)" "$(printf 'bogus x\n' > "$WORK/bad-mk"; "$SCRIPT" --allow-file "$WORK/bad-mk" "$WORK/sample.txt" 2>&1 >/dev/null)" "and the unknown-key message lists marker"
# Mutants, each built from a copy: the script is never edited in place.
mk_mut() {  # mk_mut <name> <sed expr>: build, prove it differs
  MKM="$WORK/mutant-391-$1.sh"; sed "$2" "$SCRIPT" > "$MKM"; chmod +x "$MKM"
  cmp -s "$SCRIPT" "$MKM" && bad "mutant ledger (#391 $1): the sed did not apply" || ok "mutant ledger (#391 $1): the mutant differs"
}
mk_mut noroot 's/^        ALLOW_ROOTS+=("$val"); PLACEHOLDER_USERS+=("$val") ;;/        PLACEHOLDER_USERS+=("$val") ;;/'
printf 'see ~/[myco]/x\n' > "$WORK/m391a.txt"; printf 'see /home/[myco]/x\n' > "$WORK/m391b.txt"
"$MKM" --allow-file "$WORK/allow-mk" "$WORK/m391a.txt" >/dev/null 2>&1; expect "mutant (#391): marker not added to the roots reports ~/[myco]/x" 1 "$?"
mk_mut nouser 's/^        ALLOW_ROOTS+=("$val"); PLACEHOLDER_USERS+=("$val") ;;/        ALLOW_ROOTS+=("$val") ;;/'
"$MKM" --allow-file "$WORK/allow-mk" "$WORK/m391b.txt" >/dev/null 2>&1; expect "mutant (#391): marker not added to the users reports /home/[myco]/x" 1 "$?"
mk_mut noshape 's/^          \\\[\*\\\]) : ;;/          *) : ;;/'
printf 'marker myco\n' > "$WORK/bad-mk"; "$MKM" --allow-file "$WORK/bad-mk" "$WORK/lk-clean.txt" >/dev/null 2>&1
expect "mutant (#391): without the shape check marker myco is accepted, not refused" 0 "$?"
mk_mut noslash "s/^          \\*\\[\$' .t.n.v.f.r'\\]\\*|\\*\\/\\*|/          *[\$' \\\\t\\\\n\\\\v\\\\f\\\\r']*|/"
printf 'marker [a/b]\n' > "$WORK/bad-mk"; "$MKM" --allow-file "$WORK/bad-mk" "$WORK/lk-clean.txt" >/dev/null 2>&1
expect "mutant (#391): without the slash refusal [a/b] is accepted, not refused" 0 "$?"
# One alternative each (#440). The replaced text carries its neighbour so it matches the marker arm,
# not the root or prefix arm that shares the same byte-class alternatives. mk_lit replaces a LITERAL substring (bash pattern in quotes, so no
# regex or sed escaping to get wrong) and mk_mut's ledger proves it applied. Each deletes exactly
# one alternative, so its row dies only because its own value reaches that arm.
mk_lit() {  # mk_lit <name> <literal> <replacement>
  local c; c="$(cat "$SCRIPT"; echo x)"; c="${c%x}"
  MKM="$WORK/mutant-391-$1.sh"; printf '%s' "${c/"$2"/$3}" > "$MKM"; chmod +x "$MKM"
  cmp -s "$SCRIPT" "$MKM" && bad "mutant ledger (#391 $1): the replacement did not apply" || ok "mutant ledger (#391 $1): the mutant differs"
}
mk_lit nows  $'*[$\x27 \\t\\n\\v\\f\\r\x27]*|*/*|' '*/*|'
printf 'marker [a b]\n' > "$WORK/bad-mk"; "$MKM" --allow-file "$WORK/bad-mk" "$WORK/lk-clean.txt" >/dev/null 2>&1
expect "mutant (#391): without the whitespace refusal [a b] is accepted, not refused" 0 "$?"
printf 'marker [a\tb]\n' > "$WORK/bad-mk"; "$MKM" --allow-file "$WORK/bad-mk" "$WORK/lk-clean.txt" >/dev/null 2>&1
expect "mutant (#391): and the tab form is accepted too" 0 "$?"
mk_lit noquote $'*/*|*\x27"\x27*|' '*/*|'
printf 'marker [a"b]\n' > "$WORK/bad-mk"; "$MKM" --allow-file "$WORK/bad-mk" "$WORK/lk-clean.txt" >/dev/null 2>&1
expect "mutant (#391): without the double quote refusal [a-quote-b] is accepted, not refused" 0 "$?"
mk_lit notick $'|*\x27`\x27*) die "$ALLOW_FILE:$lineno: marker cannot contain' $') die "$ALLOW_FILE:$lineno: marker cannot contain'
printf 'marker [a`b]\n' > "$WORK/bad-mk"; "$MKM" --allow-file "$WORK/bad-mk" "$WORK/lk-clean.txt" >/dev/null 2>&1
expect "mutant (#391): without the backtick refusal [a-backtick-b] is accepted, not refused" 0 "$?"
mk_lit noempty $'\x27\x27) die "$ALLOW_FILE:$lineno: marker cannot be empty, write [name]: $val" ;;' $'\x27\x27) : ;;'
printf 'marker []\n' > "$WORK/bad-mk"; "$MKM" --allow-file "$WORK/bad-mk" "$WORK/lk-clean.txt" >/dev/null 2>&1
expect "mutant (#391): without the empty refusal [] is accepted, not refused" 0 "$?"
# An all-punctuation name is a bracketed token like any other (#440; the 2026-10-09 comment on
# the ticket). It silences exactly its own literal: a longer name or a trailing letter is still
# a root, so the entry cannot hide a different directory.
printf 'marker [.]\n' > "$WORK/allow-dot"
expect "marker [.] silences /home/[.]/x"                      0 "$(scan_line 'see /home/[.]/x' --allow-file "$WORK/allow-dot")"
expect "marker [.] silences ~/[.]/x"                          0 "$(scan_line 'see ~/[.]/x' --allow-file "$WORK/allow-dot")"
expect "without the entry /home/[.]/x is reported"            1 "$(scan_line 'see /home/[.]/x')"
printf 'see /home/[.]/x\n' > "$WORK/dot.txt"
contains "/home/[.]/" "$("$SCRIPT" "$WORK/dot.txt")" "and the report names the segment"
expect "near miss: /home/[..]/x stays reported"               1 "$(scan_line 'see /home/[..]/x' --allow-file "$WORK/allow-dot")"
printf 'see /home/[..]/x\n' > "$WORK/dot2.txt"
contains "/home/[..]/" "$("$SCRIPT" --allow-file "$WORK/allow-dot" "$WORK/dot2.txt")" "and the report names /home/[..]/"
expect "prefix near miss: /home/[.]x/y stays reported"        1 "$(scan_line 'see /home/[.]x/y' --allow-file "$WORK/allow-dot")"
expect "prefix near miss: ~/[.]x/y stays reported"            1 "$(scan_line 'see ~/[.]x/y' --allow-file "$WORK/allow-dot")"
# Mutants for the [.] rows. nopunct refuses a one-byte punctuation name, so the accept rows die.
# nobound drops the lower length bound and noeq drops the prefix equality, so the [.]x and [..]
# near misses die. wrongmsg gives the empty arm the byte-class message, so the message rows die.
mk_lit nopunct $'\x27\x27) die "$ALLOW_FILE:$lineno: marker cannot be empty' $'\x27\x27|[!a-zA-Z0-9]) die "$ALLOW_FILE:$lineno: marker cannot be empty'
"$MKM" --allow-file "$WORK/allow-dot" "$WORK/dot.txt" >/dev/null 2>&1
expect "mutant (#440): refusing a punctuation-only name makes marker [.] exit 2, not 0" 2 "$?"
mk_lit nobound $'[ "$n" -ge "$min" ] && ' ''
printf 'see /home/[.]x/y\n' > "$WORK/dotx.txt"; printf 'see ~/[.]x/y\n' > "$WORK/dotx2.txt"
"$MKM" --allow-file "$WORK/allow-dot" "$WORK/dotx.txt" >/dev/null 2>&1
expect "mutant (#440): without the lower bound marker [.] silences /home/[.]x/y" 0 "$?"
"$MKM" --allow-file "$WORK/allow-dot" "$WORK/dotx2.txt" >/dev/null 2>&1
expect "mutant (#440): and ~/[.]x/y" 0 "$?"
mk_lit noeq $'    [ "${s:0:n}" = "$e" ] || continue\n' ''
"$MKM" --allow-file "$WORK/allow-dot" "$WORK/dot2.txt" >/dev/null 2>&1
expect "mutant (#440): without the prefix equality marker [.] silences /home/[..]/x" 0 "$?"
mk_lit wrongmsg 'marker cannot be empty, write [name]' 'marker cannot contain a slash, whitespace, a double quote or a backtick (a path segment yields none of them), so this entry could never match'
printf 'marker []\n' > "$WORK/bad-mk"
lacks "marker cannot be empty" "$("$MKM" --allow-file "$WORK/bad-mk" "$WORK/lk-clean.txt" 2>&1 >/dev/null)" "mutant (#440): the empty arm with the wrong message no longer says the marker is empty"

echo "== rule B: roots that are not a person's =="
# The heading above this row is read from this file's own source (#440): a block inserted between a
# heading and its rows silently re-labels them, as the #391 block once did to the rows below.
HEAD_ABOVE="$(awk '/^echo "== /{h=$0} /^expect "~\/projects survives"/{print h; exit}' "$0")"
contains "rule B" "$HEAD_ABOVE" "the heading above ~/projects survives names rule B (#440)"
lacks "marker key" "$HEAD_ABOVE" "and is not the marker key heading (#440)"
expect "~/projects survives"                    no  "$(trips 'cloned into ~/projects/thing')"
expect "~/.claude survives"                     no  "$(trips 'edit ~/.claude/settings.json')"
expect "~/.config survives"                     no  "$(trips 'edit ~/.config/app.toml')"
expect "~/dev survives"                         no  "$(trips 'cloned into ~/dev/thing')"
expect "~/code survives"                        no  "$(trips 'cloned into ~/code/thing')"
expect "~/src survives"                         no  "$(trips 'cloned into ~/src/thing')"
expect "~/work survives"                        no  "$(trips 'cloned into ~/work/thing')"
expect "the ~/<root> placeholder survives"      no  "$(trips 'cloned into ~/<root>/thing')"
expect "bare ~/ survives"                       no  "$(trips 'relative to ~/ itself')"
expect "a trailing period does not hide a root" yes "$(trips 'it lives in ~/acme-client.')"
expect "trailing punctuation is not part of the root" no "$(trips 'it lives in ~/projects.')"
# ~/} and ~/... are shell/shape fragments (a "$HOME/..."-style line, a bare ellipsis), not a
# person's home: the root strips to nothing. Fleet hit: this scanner's own source, and a home-path
# style doc example.
expect "~/} survives (a shell-fragment root, not a person)" no "$(trips 'like \"\$HOME/...\": echo ~/}')"
expect "~/... survives (an ellipsis root, not a person)"    no "$(trips 'root at ~/... something')"

echo "== rule C: email addresses =="
expect "a real address trips"                   yes "$(trips 'mail alice@realdomain.com for help')"
expect "noreply@ survives"                      no  "$(trips 'from noreply@github.com')"
expect "no-reply@ survives"                     no  "$(trips 'from no-reply@github.com')"
expect "example.com survives"                   no  "$(trips 'try someone@example.com')"
expect "the .invalid TLD survives"              no  "$(trips 'try someone@mail.invalid')"
expect "the .example TLD survives"              no  "$(trips 'try someone@mail.example')"
expect "a bare @mention does not trip"          no  "$(trips 'thanks @agigante80 for the fix')"
expect "the git@ SSH clone user survives"       no  "$(trips 'clone git@github.com:owner/repo.git')"

echo "== shapes the tree actually contains =="
# Every one of these was found by running the scanner over forge-kit's own tree. A rule that only
# meets its author's fixtures is a rule that has not met prose yet.
expect "a code-span root is read without its backtick" yes \
  "$(trips 'clone it into `~/acme-client`, then run')"
expect "and an allowed root in a code span still survives" no \
  "$(trips 'clone it into `~/projects`, then run')"
expect "~/.ssh survives"                        no  "$(trips 'add the key to ~/.ssh/config')"
expect "~/.bashrc survives"                     no  "$(trips 'export it from ~/.bashrc, then reload')"

echo "== the allow-file =="
cat > "$WORK/allow" <<'ALLOW'
# comment lines and blank lines are ignored

root ~/forge-kit
prefix /home/runner/
email a.gigante@gmail.com
skip docs/leaky.md
ALLOW
expect "an allowed root survives"     no  "$(trips 'cloned into ~/forge-kit/scripts' --allow-file "$WORK/allow")"
expect "an allowed prefix survives"   no  "$(trips 'runs under /home/runner/work/x' --allow-file "$WORK/allow")"
# The placeholder check strips trailing punctuation and the prefix check did not, so an allowed
# prefix at the end of a sentence, or inside brackets, reported a leak anyway.
expect "an allowed prefix survives a trailing period" no \
  "$(trips 'it lands in /home/runner.' --allow-file "$WORK/allow")"
expect "an allowed prefix survives being bracketed"   no \
  "$(trips 'it lands in (/home/runner), then builds' --allow-file "$WORK/allow")"
expect "an allowed address survives"  no  "$(trips 'author a.gigante@gmail.com' --allow-file "$WORK/allow")"
expect "allowing one root does not allow another" yes \
  "$(trips 'cloned into ~/other-thing/x' --allow-file "$WORK/allow")"

# Rule A's match is exactly one segment, so a prefix deeper than that can never equal it. Left
# unchecked, `prefix /home/runner/work/myrepo` parses cleanly and silently does nothing, which is
# the shape of config bug this component refuses rather than absorbs everywhere else.
printf 'prefix /home/runner/work/myrepo\n' > "$WORK/deep-allow"
"$SCRIPT" --allow-file "$WORK/deep-allow" "$WORK/sample.txt" >/dev/null 2>"$WORK/err.txt"
expect "a prefix deeper than one segment refuses the run" 2 "$?"
contains "one segment" "$(cat "$WORK/err.txt")" "and explains that rule A judges one segment"

# A prefix segment that strips to nothing ("..") is never a username, so judge() would return
# before ALLOW_PREFIXES is ever consulted: such an entry can never match anything. Refused at
# parse time rather than accepted as a silent no-op.
printf 'prefix /home/..\n' > "$WORK/punct-allow"
"$SCRIPT" --allow-file "$WORK/punct-allow" "$WORK/sample.txt" >/dev/null 2>"$WORK/err.txt"
expect "a punctuation-only prefix segment refuses the run" 2 "$?"
contains "cannot be a username" "$(cat "$WORK/err.txt")" "and explains why"

# #242: two more dead prefix shapes. Rule A strips the match and compares it EXACTLY against the
# unstripped entry, so an entry ending in a TAIL_PUNCT byte can never equal a match, and RE_HOME
# yields no whitespace, double quote or backtick. Unlike root there is NO bracketed exemption,
# because the two keys compare differently. The `/home/..` ordering case above is kept as it is.
echo "== #242: a prefix ending in punctuation, or carrying what rule A cannot yield, is refused =="
printf 'x\n' > "$WORK/sample.txt"
for v in '/home/alice.' '/home/alice)' '/Users/bob,' '/home/[myco]' '/home/[redacted]'; do
  printf 'prefix %s\n' "$v" > "$WORK/pfx-end"
  "$SCRIPT" --allow-file "$WORK/pfx-end" "$WORK/sample.txt" >/dev/null 2>"$WORK/err.txt"
  expect "a prefix ending in punctuation ($v) refuses the run (#242)" 2 "$?"
  contains "pfx-end:1: prefix segment cannot end in punctuation" "$(cat "$WORK/err.txt")" "and names the line ($v)"
  contains "so this entry could never match: $v" "$(cat "$WORK/err.txt")" "and says it could never match, with the value ($v)"
done
for v in '/home/a b' '/home/a"b' '/home/a`b' "$(printf '/home/a\tb')" "$(printf '/home/a\vb')" "$(printf '/home/a\fb')" "$(printf '/home/a\rb')"; do
  printf 'prefix %s\n' "$v" > "$WORK/pfx-ws"
  "$SCRIPT" --allow-file "$WORK/pfx-ws" "$WORK/sample.txt" >/dev/null 2>"$WORK/err.txt"
  expect "a prefix carrying what rule A cannot yield (a space, quote, backtick, tab, VT, FF or CR) refuses the run (#242)" 2 "$?"
  contains "prefix segment cannot contain whitespace, a double quote or a backtick" "$(cat "$WORK/err.txt")" "and explains why"
done
# Where both refusals apply, the whitespace/quote/backtick one wins: it is checked first.
for v in '/home/a"' '/home/a b.'; do
  printf 'prefix %s\n' "$v" > "$WORK/pfx-both"
  "$SCRIPT" --allow-file "$WORK/pfx-both" "$WORK/sample.txt" >/dev/null 2>"$WORK/err.txt"
  expect "an entry failing both refusals ($v) exits 2 (#242)" 2 "$?"
  contains "prefix segment cannot contain whitespace" "$(cat "$WORK/err.txt")" "and the whitespace message wins ($v)"
  lacks "cannot end in punctuation" "$(cat "$WORK/err.txt")" "and the punctuation message does not appear ($v)"
done
# A trailing single quote is TAIL_PUNCT too, so it is refused (the mid-name quote below is not).
printf "prefix /home/o'brien'\n" > "$WORK/pfx-end"
"$SCRIPT" --allow-file "$WORK/pfx-end" "$WORK/sample.txt" >/dev/null 2>"$WORK/err.txt"
expect "a prefix ending in a single quote (/home/o'brien') refuses the run (#242)" 2 "$?"
# Locale independence: the whitespace test must not change its verdict with the caller's locale.
printf 'prefix /home/a\xe2\x80\x83b\n' > "$WORK/pfx-emsp"
rc_c=$(LC_ALL=C "$SCRIPT" --allow-file "$WORK/pfx-emsp" "$WORK/sample.txt" >/dev/null 2>&1; echo $?)
utf8loc=""
for l in C.UTF-8 C.utf8 en_US.UTF-8 en_GB.utf8; do
  [ "$(LC_ALL=$l locale charmap 2>/dev/null)" = UTF-8 ] && { utf8loc=$l; break; }
done
if [ -n "$utf8loc" ]; then
  rc_u=$(LC_ALL=$utf8loc "$SCRIPT" --allow-file "$WORK/pfx-emsp" "$WORK/sample.txt" >/dev/null 2>&1; echo $?)
  expect "a prefix holding U+2003 gives the same verdict under LC_ALL=C and $utf8loc (#242)" "$rc_c" "$rc_u"
  expect "and that verdict is acceptance, since rule A's C-locale class can yield U+2003 (#242)" 0 "$rc_u"
else
  ok "no UTF-8 locale installed on this machine: the U+2003 locale-parity case was not run"
fi
for v in '/home/runner' '/home/runner/' '/home/<user>' '/Users/<seg>' '/home/alice' "/home/o'brien" '/home/a.b' '/home/a]b'; do
  printf 'prefix %s\n' "$v" > "$WORK/pfx-ok"
  "$SCRIPT" --allow-file "$WORK/pfx-ok" "$WORK/sample.txt" >/dev/null 2>&1
  expect "an accepted prefix ($v) still parses (#242)" 0 "$?"
done
printf "prefix /home/o'brien\n" > "$WORK/pfx-quote"
expect "and prefix o'brien suppresses its row (mid-name punctuation is a name byte)" 0 "$(scan_line "see /home/o'brien/x" --allow-file "$WORK/pfx-quote")"
expect "and the same row is reported without the entry" 1 "$(scan_line "see /home/o'brien/x")"

# Mutants, each applied (cmp -s) and each killed.
# scan_line above rewrote sample.txt, so restore the clean one: a mutant that accepts the dead entry must exit 0.
printf 'x\n' > "$WORK/sample.txt"
M242="$WORK/mutant-242-punct.sh"
grep -v '^        \[ "\$STRIPPED" = "\$rest" \] || die ' "$SCRIPT" > "$M242"; chmod +x "$M242"
expect "mutant ledger (#242 punctuation refusal dropped): the line exists once" 1 "$(grep -c '^        \[ "\$STRIPPED" = "\$rest" \] || die ' "$SCRIPT")"
cmp -s "$SCRIPT" "$M242" && bad "mutant ledger (#242 punctuation refusal dropped): nothing was removed" || ok "mutant ledger (#242 punctuation refusal dropped): the mutant differs"
printf 'prefix /home/alice.\n' > "$WORK/pfx-end"
"$M242" --allow-file "$WORK/pfx-end" "$WORK/sample.txt" >/dev/null 2>&1; rc=$?
[ "$rc" = 0 ] && ok "mutant (#242): without the punctuation refusal the dead entry is accepted (exit $rc)" || bad "mutant (#242): the dead entry is still refused"

M242B="$WORK/mutant-242-ws.sh"
awk '/prefix segment cannot contain whitespace/ {next} {print}' "$SCRIPT" > "$M242B"; chmod +x "$M242B"
expect "mutant ledger (#242 whitespace refusal dropped): the line exists once" 1 "$(grep -c 'prefix segment cannot contain whitespace' "$SCRIPT")"
cmp -s "$SCRIPT" "$M242B" && bad "mutant ledger (#242 whitespace refusal dropped): nothing was removed" || ok "mutant ledger (#242 whitespace refusal dropped): the mutant differs"
printf 'prefix /home/a b\n' > "$WORK/pfx-ws"
"$M242B" --allow-file "$WORK/pfx-ws" "$WORK/sample.txt" >/dev/null 2>&1; rc=$?
[ "$rc" = 0 ] && ok "mutant (#242): without the whitespace refusal the dead entry is accepted (exit $rc)" || bad "mutant (#242): the whitespace entry is still refused"

M242C="$WORK/mutant-242-tab.sh"
sed '/prefix segment cannot contain/s/\*\[[^]]*\]\*|/*" "*|/' "$SCRIPT" > "$M242C"; chmod +x "$M242C"
expect "mutant ledger (#242 tab): the whitespace-byte pattern is on the prefix line" 1 "$(grep -c '\*\[\$[^]]*\]\*|.*prefix segment cannot contain' "$SCRIPT")"
cmp -s "$SCRIPT" "$M242C" && bad "mutant ledger (#242 tab): the sed did not apply" || ok "mutant ledger (#242 tab): the mutant differs"
printf 'prefix /home/a b\n' > "$WORK/pfx-ws"
"$M242C" --allow-file "$WORK/pfx-ws" "$WORK/sample.txt" >/dev/null 2>&1
expect "mutant (#242 tab): a space alone still refuses (the mutant is otherwise live)" 2 "$?"
printf 'prefix /home/a\tb\n' > "$WORK/pfx-tab"
"$M242C" --allow-file "$WORK/pfx-tab" "$WORK/sample.txt" >/dev/null 2>&1; rc=$?
[ "$rc" = 0 ] && ok "mutant (#242 tab): with only a space tested a tab entry is accepted (exit $rc)" || bad "mutant (#242 tab): the tab entry is still refused"

M242D="$WORK/mutant-242-contains.sh"
sed 's/^        \[ "\$STRIPPED" = "\$rest" \] || die /        case "$rest" in *[.]*|*"]"*|*"'"'"'"*) false ;; *) true ;; esac || die /' "$SCRIPT" > "$M242D"; chmod +x "$M242D"
expect "mutant ledger (#242 contains-punctuation): the target line exists once" 1 "$(grep -c '^        \[ "\$STRIPPED" = "\$rest" \] || die ' "$SCRIPT")"
cmp -s "$SCRIPT" "$M242D" && bad "mutant ledger (#242 contains-punctuation): the sed did not apply" || ok "mutant ledger (#242 contains-punctuation): the mutant differs"
printf 'prefix /home/alice.\n' > "$WORK/pfx-end"
"$M242D" --allow-file "$WORK/pfx-end" "$WORK/sample.txt" >/dev/null 2>"$WORK/err.txt"
expect "mutant (#242 contains-punctuation): still refuses a trailing period (live)" 2 "$?"
printf 'prefix /home/a.b\n' > "$WORK/pfx-ok"
"$M242D" --allow-file "$WORK/pfx-ok" "$WORK/sample.txt" >/dev/null 2>"$WORK/err2.txt"
expect "mutant (#242 contains-punctuation): refuses mid-name punctuation, which the accept loop above forbids" 2 "$?"
contains "cannot end in punctuation" "$(cat "$WORK/err.txt")" "mutant (#242 contains-punctuation): the trailing-period refusal is the punctuation message, not a crash"
contains "cannot end in punctuation" "$(cat "$WORK/err2.txt")" "mutant (#242 contains-punctuation): the mid-name refusal is the punctuation message, not a crash"

M242E="$WORK/mutant-242-bracket.sh"
sed 's/^        \[ "\$STRIPPED" = "\$rest" \] || die /        [ "$STRIPPED" = "$rest" ] || case "$rest" in \\[*\\]) true ;; *) false ;; esac || die /' "$SCRIPT" > "$M242E"; chmod +x "$M242E"
expect "mutant ledger (#242 bracket exemption copied): the target line exists once" 1 "$(grep -c '^        \[ "\$STRIPPED" = "\$rest" \] || die ' "$SCRIPT")"
cmp -s "$SCRIPT" "$M242E" && bad "mutant ledger (#242 bracket exemption copied): the sed did not apply" || ok "mutant ledger (#242 bracket exemption copied): the mutant differs"
printf 'prefix /home/[myco]\n' > "$WORK/pfx-end"
"$M242E" --allow-file "$WORK/pfx-end" "$WORK/sample.txt" >/dev/null 2>&1; rc=$?
[ "$rc" = 0 ] && ok "mutant (#242 bracket exemption copied): the dead bracketed entry is accepted (exit $rc)" || bad "mutant (#242 bracket exemption copied): still refused"

M242F="$WORK/mutant-242-squote.sh"
sed 's/^        \[ "\$STRIPPED" = "\$rest" \] || die /        [ "$STRIPPED" = "$rest" ] || case "$rest" in *"'"'"'") : ;; *) false ;; esac || die /' "$SCRIPT" > "$M242F"; chmod +x "$M242F"
expect "mutant ledger (#242 trailing quote exempted): the target line exists once" 1 "$(grep -c '^        \[ "\$STRIPPED" = "\$rest" \] || die ' "$SCRIPT")"
cmp -s "$SCRIPT" "$M242F" && bad "mutant ledger (#242 trailing quote exempted): the sed did not apply" || ok "mutant ledger (#242 trailing quote exempted): the mutant differs"
printf "prefix /home/o'brien'\n" > "$WORK/pfx-end"
"$M242F" --allow-file "$WORK/pfx-end" "$WORK/sample.txt" >/dev/null 2>&1; rc=$?
[ "$rc" = 0 ] && ok "mutant (#242 trailing quote exempted): the dead entry is accepted (exit $rc)" || bad "mutant (#242 trailing quote exempted): still refused or crashed (exit $rc)"
printf 'prefix /home/alice.\n' > "$WORK/pfx-end"
"$M242F" --allow-file "$WORK/pfx-end" "$WORK/sample.txt" >/dev/null 2>&1
expect "mutant (#242 trailing quote exempted): still refuses a trailing period (live)" 2 "$?"

# #224: the root key gets the same guard. A root that strips to nothing ("..", "}", "...") is
# returned clean by rule B before the list is consulted, so the entry can never change a verdict;
# it sits in a tracked allow-file looking like a decision somebody made. One of the seventeen
# rollout repositories carried `root }`. The three markers strip to something and stay accepted.
printf 'x\n' > "$WORK/sample.txt"
for v in '..' '}' '...' ')' '~/..'; do
  printf 'root %s\n' "$v" > "$WORK/punct-root"
  "$SCRIPT" --allow-file "$WORK/punct-root" "$WORK/sample.txt" >/dev/null 2>"$WORK/err.txt"
  expect "a punctuation-only root entry ($v) refuses the run (#224)" 2 "$?"
  contains "root cannot be entirely punctuation" "$(cat "$WORK/err.txt")" "and explains why ($v)"
done
for v in '[redacted]' '<redacted>' '***REMOVED***' '.codex' 'foo'; do
  printf 'root %s\n' "$v" > "$WORK/ok-root"
  "$SCRIPT" --allow-file "$WORK/ok-root" "$WORK/sample.txt" >/dev/null 2>"$WORK/err.txt"
  expect "a root entry that strips to something ($v) is accepted" 0 "$?"
done
printf 'root .codex\n' > "$WORK/ok-root"
expect "and an accepted dotfile root suppresses its match" 0 "$(scan_line 'edit ~/.codex/config' --allow-file "$WORK/ok-root")"
# The copy-paste shape: rule B prints `~/foo/`, so an allow line written from the report carries
# the slash, and stored with it the entry could never match (review round 1).
printf 'root ~/foo/\n' > "$WORK/slash-root"
expect "a root written with its trailing slash, as the report prints it, still suppresses" 0 "$(scan_line 'see ~/foo/bar' --allow-file "$WORK/slash-root")"
printf 'root ~/\n' > "$WORK/bare-root"
"$SCRIPT" --allow-file "$WORK/bare-root" "$WORK/sample.txt" >/dev/null 2>"$WORK/err.txt"
expect "root ~/ alone strips to nothing and refuses" 2 "$?"
# #240: the remaining dead root shapes, refused by ONE clause after the strips: a two-segment
# root, a doubled slash (only one is stripped, so a slash remains) and a bare tilde (nothing
# strips it), each of which rule B could never yield as a one-segment root.
printf 'x\n' > "$WORK/sample.txt"
for v in '~/a/b' 'a/b' '//' '~/foo//' '~'; do
  printf 'root %s\n' "$v" > "$WORK/dead-root"
  "$SCRIPT" --allow-file "$WORK/dead-root" "$WORK/sample.txt" >/dev/null 2>"$WORK/err.txt"
  expect "a root that is not exactly one segment ($v) refuses the run (#240)" 2 "$?"
  contains "root must name exactly one segment" "$(cat "$WORK/err.txt")" "and explains why ($v)"
done
for v in '~/work' 'work' '.codex' '[redacted]' '<redacted>' '***REMOVED***' '<root>' '~/clients/'; do
  printf 'root %s\n' "$v" > "$WORK/live-root"
  "$SCRIPT" --allow-file "$WORK/live-root" "$WORK/sample.txt" >/dev/null 2>"$WORK/err.txt"
  expect "a one-segment root ($v) is still accepted" 0 "$?"
done
# #240: the shared key/value split leaked a leading space into the value when two spaces followed
# the key, for EVERY key: `root  foo` stored " foo" and never matched foo.
printf 'root  foo\n' > "$WORK/two-space"
expect "two spaces after the key: root  foo allows ~/foo/x" 0 "$(scan_line 'see ~/foo/x' --allow-file "$WORK/two-space")"
expect "and still reports ~/other/x" 1 "$(scan_line 'see ~/other/x' --allow-file "$WORK/two-space")"
printf 'email  ab@cd.io\n' > "$WORK/two-space-email"
expect "two spaces after the key on another key: email  ab@cd.io allows the address (near miss)" 0 "$(scan_line 'mail ab@cd.io' --allow-file "$WORK/two-space-email")"
expect "and that address is reported without the entry" 1 "$(scan_line 'mail ab@cd.io')"

printf 'x\n' > "$WORK/sample.txt"
"$SCRIPT" --allow-file "$WORK/nope" "$WORK/sample.txt" >/dev/null 2>&1
expect "a missing allow-file refuses the run" 2 "$?"

printf 'nonsense line\n' > "$WORK/bad-allow"
"$SCRIPT" --allow-file "$WORK/bad-allow" "$WORK/sample.txt" >/dev/null 2>&1
expect "an unparseable allow-file line refuses the whole run" 2 "$?"

echo "== output shape and exit codes =="
printf 'clean line\n' > "$WORK/sample.txt"
"$SCRIPT" "$WORK/sample.txt" >/dev/null 2>&1
expect "a clean file exits 0" 0 "$?"

printf 'one\n/home/alice/x\nthree\n' > "$WORK/shape.txt"
OUT="$("$SCRIPT" "$WORK/shape.txt" 2>/dev/null)"
expect "violations exit 1" 1 "$?"
expect "the report names file, line, rule and evidence" \
  "$WORK/shape.txt:2: home-path: /home/alice/" "$OUT"

printf '/home/alice/x\n~/acme/y\n' > "$WORK/two.txt"
OUT="$("$SCRIPT" "$WORK/two.txt" 2>/dev/null)"
expect "two violations report as two lines" 2 "$(printf '%s\n' "$OUT" | grep -c ':')"

"$SCRIPT" --nonsense "$WORK/sample.txt" >/dev/null 2>&1
expect "an unknown flag refuses the run" 2 "$?"

echo "== what is not scanned =="
printf '/home/alice/x\n' > "$WORK/skipme.png"
"$SCRIPT" "$WORK/skipme.png" >/dev/null 2>&1
expect "a binary suffix is skipped" 0 "$?"

printf '/home/alice/x\n' > "$WORK/package-lock.json"
"$SCRIPT" "$WORK/package-lock.json" >/dev/null 2>&1
expect "a lockfile is skipped" 0 "$?"

printf '/home/alice/x\n\000\000binary\n' > "$WORK/blob.dat"
OUT="$("$SCRIPT" "$WORK/blob.dat" 2>"$WORK/err.txt")"
rc=$?
expect "a null-byte file is treated as binary and skipped" 0 "$rc"
expect "and it produces no stderr warnings" "" "$(cat "$WORK/err.txt")"

"$SCRIPT" "$SCRIPT" >/dev/null 2>&1
expect "the scanner never reports itself" 0 "$?"

mkdir -p "$WORK/docs"
printf '/home/alice/x\n' > "$WORK/docs/leaky.md"
( cd "$WORK" && "$SCRIPT" --allow-file "$WORK/allow" docs/leaky.md ) >/dev/null 2>&1
expect "a skip entry excludes that path" 0 "$?"

echo "== skip is an exact path or a path suffix, and a wildcard is refused (#226) =="
# The private half now matches skip by this rule too, so one .leak-guard-allow line means one thing.
SKREPO="$WORK/skip226"; mkdir -p "$SKREPO"
( cd "$SKREPO" && git init -q . && git config user.email t@t.invalid && git config user.name t
  mkdir -p src/deep lib vendor/src/deep 'app/[slug]' app/s
  printf 'clean\n' > src/a.log
  for f in src/deep/leak.log lib/x.log vendor/src/deep/leak.log 'app/[slug]/page.tsx' app/s/page.tsx; do
    printf 'see /home/alice/x\n' > "$f"; done
  git add -A && git commit -qm seed ) >/dev/null 2>&1
S226=""
srun226() {  # srun226 <allow-file line>...: one --all run; OUT, ERR and RC as variables
  printf '%s\n' "$@" > "$WORK/allow226"
  OUT="$( cd "$SKREPO" && "${S226:-$SCRIPT}" --all --allow-file "$WORK/allow226" 2>"$WORK/err.txt" )"; RC=$?; ERR="$(cat "$WORK/err.txt")"
}
srun226 'skip src/deep/leak.log'
lacks "src/deep/leak.log:" "$OUT" "skip src/deep/leak.log silences that path"
lacks "vendor/src/deep/leak.log" "$OUT" "and the same relative path under another parent (suffix)"
contains "lib/x.log:1: home-path: /home/alice/" "$OUT" "while lib/x.log is still reported"
expect "and the run exits 1" 1 "$RC"
srun226 'skip leak.log'
lacks "leak.log" "$OUT" "skip leak.log (a bare suffix) silences both nested leak.log files"
contains "lib/x.log:1:" "$OUT" "and lib/x.log is still reported"
srun226 'skip eep/leak.log'
contains "src/deep/leak.log:1:" "$OUT" "near-miss: a suffix not starting at a slash matches nothing"
srun226 'skip app/[slug]/page.tsx'
lacks "app/[slug]/page.tsx" "$OUT" "skip app/[slug]/page.tsx is accepted and matches its literal path"
contains "app/s/page.tsx:1:" "$OUT" "and app/s/page.tsx is still reported"
expect "with exit 1 and no refusal" "1|" "$RC|$ERR"
srun226 'skip [slug]/page.tsx'
lacks "app/[slug]/page.tsx" "$OUT" "skip [slug]/page.tsx silences app/[slug]/page.tsx as a literal suffix"
contains "app/s/page.tsx:1:" "$OUT" "and the suffix compare is quoted too: app/s/page.tsx is still reported"
for v in 'src/*.log' '?x' '*'; do
  srun226 '# a comment' '' "skip $v"
  expect "skip $v is refused with exit 2 at parse, with no report" "2|" "$RC|$OUT"
  expect "and the message names file, line and the value" \
    "check-public-leaks: $WORK/allow226:3: skip is matched as an exact path or a path suffix, so a wildcard could never match: $v" "$ERR"
done
srun226 'skip src/deep/'
expect "skip src/deep/ (a trailing slash) is refused with exit 2, with no report" "2|" "$RC|$OUT"
expect "and the message says why, with the value" \
  "check-public-leaks: $WORK/allow226:1: skip names a file, so a value ending in / could never match: src/deep/" "$ERR"
# The mutant: the refusal deleted, so the glob is accepted and silently dead.
S226="$WORK/mutant-226-norefuse.sh"; sed '/skip is matched as an exact path or a path suffix/d' "$SCRIPT" > "$S226"; chmod +x "$S226"
cmp -s "$SCRIPT" "$S226" && bad "mutant ledger (#226): the refusal sed did not apply" || ok "mutant ledger (#226): the refusal mutant differs"
srun226 'skip src/*.log'
expect "mutant (#226): without the refusal skip src/*.log is accepted, dead, and the run reports" 1 "$RC"
S226=""

echo "== git modes =="
REPO="$WORK/repo"
mkdir -p "$REPO" && ( cd "$REPO"
  git init -q . && git config user.email t@t.invalid && git config user.name t
  printf 'clean\n' > tracked.md
  git add tracked.md && git commit -qm base
) >/dev/null 2>&1
BASE="$(cd "$REPO" && git rev-parse HEAD)"

printf '/home/alice/x\n' > "$REPO/untracked.md"
( cd "$REPO" && "$SCRIPT" --all ) >/dev/null 2>&1
expect "--all ignores an untracked file" 0 "$?"

( cd "$REPO" && git add untracked.md )
( cd "$REPO" && "$SCRIPT" --all ) >/dev/null 2>&1
expect "--all reports a tracked file once it is added" 1 "$?"

( cd "$REPO" && git commit -qm add >/dev/null )
printf '/home/bob/y\n' > "$REPO/worktree-only.md"
( cd "$REPO" && "$SCRIPT" --staged ) >/dev/null 2>&1
expect "--staged ignores an unstaged worktree change" 0 "$?"

( cd "$REPO" && git add worktree-only.md && "$SCRIPT" --staged ) >/dev/null 2>&1
expect "--staged reports staged content" 1 "$?"

( cd "$REPO" && git commit -qm second >/dev/null )
( cd "$REPO" && "$SCRIPT" --range "$BASE" ) >/dev/null 2>&1
expect "--range reports a file changed since the base" 1 "$?"

( cd "$REPO" && "$SCRIPT" --range HEAD ) >/dev/null 2>&1
expect "--range over an empty range is clean" 0 "$?"

( cd "$REPO" && "$SCRIPT" --range deadbeefdeadbeefdeadbeefdeadbeefdeadbeef ) >/dev/null 2>&1
expect "--range refuses a base ref that does not exist" 2 "$?"

echo "== the shipped asset is a component =="
grep -qE '^# [a-z0-9-]+-version: [0-9]+$' "$SCRIPT" \
  && ok "carries a version marker" || bad "carries a version marker"
grep -qE '^# [a-z0-9-]+-version: [0-9]+$' "$LIB" \
  && ok "leak-lib.sh carries a version marker" || bad "leak-lib.sh carries a version marker"
OUT="$(bash "$LIB" --help 2>"$WORK/lib-err.txt")"; rc=$?
expect "leak-lib.sh executed rather than sourced refuses (#206)" 2 "$rc"
contains "sourced by the leak scanners, not a command" "$(cat "$WORK/lib-err.txt")" "and says it is sourced"
expect "and prints nothing on stdout" "" "$OUT"
grep -qi 'would not have caught' "$SCRIPT" \
  && ok "states its own limit of reach in the source" \
  || bad "states its own limit of reach in the source"
# The reach statement was incomplete, and a review found the gap: both rules judge the FIRST path
# segment only, so a private directory NAME below an allowed root is invisible to the public half.
grep -qi 'first segment' "$SCRIPT" \
  && ok "and discloses that only the first path segment is judged" \
  || bad "and discloses that only the first path segment is judged"


echo "== the scanner skips itself in EVERY mode, not just when read from disk =="
# Found by the pre-commit hook, on this component's own commit. In --staged and --range the file
# being read is a temp blob, so comparing the SCANNED path to the script's own path never matches
# and the guard reports its own source as a leak. Every project that vendors the asset into its
# tree and wires the commit hook hits this on the commit that installs it.
SELFREPO="$WORK/selfrepo"; mkdir -p "$SELFREPO/scripts"
( cd "$SELFREPO" && git init -q . && git config user.email t@t.invalid && git config user.name t
  printf 'x\n' > seed.md && git add seed.md && git commit -qm seed ) >/dev/null 2>&1
cp "$SCRIPT" "$SELFREPO/scripts/check-public-leaks.sh"
cp "$ROOT/plugins/forge-kit-security/skills/leak-guard/assets/check-private-leaks.sh" \
   "$SELFREPO/scripts/check-private-leaks.sh"
# The scanners ALONE (#206): every tree mode below must run without leak-lib.sh beside them.
[ ! -f "$SELFREPO/scripts/leak-lib.sh" ] && ok "the installed-project copy has no leak-lib.sh beside it" \
  || bad "the installed-project copy has no leak-lib.sh beside it"
( cd "$SELFREPO" && git add scripts && ./scripts/check-public-leaks.sh --staged ) >/dev/null 2>&1
expect "--staged does not report the public scanner's own source" 0 "$?"
( cd "$SELFREPO" && git commit -qm add >/dev/null 2>&1
  ./scripts/check-public-leaks.sh --range HEAD~1 ) >/dev/null 2>&1
expect "--range does not report it either" 0 "$?"
( cd "$SELFREPO" && ./scripts/check-public-leaks.sh --all ) >/dev/null 2>&1
expect "--all does not report it either" 0 "$?"
( cd "$SELFREPO" && ./scripts/check-public-leaks.sh --head ) >/dev/null 2>&1
expect "--head does not report it either (#375)" 0 "$?"


echo "== --history: the publishable history, read by declared byte length =="
# MUTANTS RUN AGAINST THESE SECTIONS (2026-09-14), each by editing a scratch copy of the scanner and
# confirming the edit applied; recorded here so the claim can be re-run rather than trusted. Killed:
# the r<0 gate replaced by a shape test (the case below runs it); NUL objects not dropped; -m dropped
# from the path map; GIT_OBJECT_DIRECTORY, alternates, unreadable-object and grafts refusals removed;
# redaction disabled; commit headers scanned as body; self-skip by content alone; self basename not
# recognised; refs/replace honoured; every -c override dropped; the map shape check weakened;
# the --orphans content test applied to every object; the reader stage's status
# unchecked; the merge group's first stage failing. Re-run 2026-09-16 (#210): the enumeration and
# the path map each reverted to --branches --tags --remotes (both run below, each losing a finding);
# --exclude placed after --all (the stash case fails); --all replaced by HEAD --branches
# (refs/original lost). The former "--remotes dropped" mutant no longer exists, since --remotes is
# no longer named. Equivalent (no observable difference, kept for
# hygiene): the terminator record emitted (an empty line matches nothing), the buffer cleared on drop
# (memory only). Not killable in CI: a regex over the path line (aborts only under Apple's awk).
# Since #206 the reader and the object selection live in leak-lib.sh, so a mutant of either is a
# scratch copy of the LIBRARY beside a scratch copy of the scanner (mutlib below): a sed over
# $SCRIPT would edit nothing, and a scanner copied alone refuses --history (exit 2) for want of the
# library. Re-run 2026-10-07 (#206) through mutlib: the enumeration, the path map, the r<0 gate and
# the log.showSignature override, each killed below. By hand, not in the suite: the public scanner
# passing an empty separator (history_read "") fails the forged-header case.
# Every case runs against a throwaway repository built here, never against this one. A helper
# makes a fresh repo per scenario so no case can lean on another's objects.
mutlib() {  # mutlib <sed script>: $WORK/mut holds the scanner beside a library edited by <sed script>
  mkdir -p "$WORK/mut"; cp "$SCRIPT" "$WORK/mut/"; sed "$1" "$LIB" > "$WORK/mut/leak-lib.sh"
}
# A --history mutant of the SCANNER is built in $WORK/lone, beside an unedited library, and never
# in $WORK itself, where the no-library negatives copy a scanner alone (#206).
mkdir -p "$WORK/lone"; cp "$LIB" "$WORK/lone/"
onediff() {  # onediff <a> <b>: "<removed> <added>" line counts; "1 1" is a one-line edit (#453)
  printf '%s %s' "$(diff "$1" "$2" | grep -c '^<')" "$(diff "$1" "$2" | grep -c '^>')"
}
HREPO=""
mkrepo() {  # mkrepo <name>: a fresh repository, cwd-independent; sets HREPO
  HREPO="$WORK/hist-$1"; rm -rf "$HREPO"; mkdir -p "$HREPO"
  ( cd "$HREPO" && git init -q . && git config user.email t@t.invalid && git config user.name t \
    && printf 'seed\n' > seed.md && git add seed.md && git commit -qm seed ) >/dev/null 2>&1
}
hcommit() {  # hcommit <file> <content-printf-format> [msg]: write, add, commit in HREPO
  ( cd "$HREPO" && printf "$2" > "$1" && git add -- "$1" && git commit -qm "${3:-add $1}" ) >/dev/null 2>&1
}
hrun() {  # hrun [flags]: run the scanner in HREPO; output in OUT, stderr in ERR, exit code in RC.
  # Sets variables rather than echoing the code: a caller's $(...) would run this in a subshell
  # and lose OUT, which is exactly what happened on the first run of this section.
  OUT="$( cd "$HREPO" && "$SCRIPT" "$@" 2>"$WORK/herr.txt" )"; RC=$?; ERR="$(cat "$WORK/herr.txt")"
}
hoid() { ( cd "$HREPO" && git rev-parse "$1" ); }

mkrepo redacted
hcommit notes.md 'see ~/secretroot/notes\n'
hrun --history; rc=$RC; expect "--history: an unrewritten private root is reported" 1 "$rc"
contains "home-root: ~/se********/" "$OUT" "--history: redacted evidence for the root"
# The rewrite: the commit is amended with the marker in place of the root, so the old blob is
# unreachable (a filter-repo --replace-text run leaves the same shape behind).
( cd "$HREPO" && printf 'see ~/[redacted]/notes\n' > notes.md && git add notes.md && git commit -q --amend -m rewritten ) >/dev/null 2>&1
hrun --history; rc=$RC; expect "--history: after the rewrite replaces it with [redacted], the scan is clean (#227)" 0 "$rc"
hrun --history --orphans; rc=$RC; expect "--history --orphans still reaches the pre-rewrite blob" 1 "$rc"

mkrepo relimport
hcommit screen.vue "import A from './home/A.vue'\n"
hrun --history; rc=$RC; expect "--history: a relative ./home/ import is not a home path (#230)" 0 "$rc"
hcommit note.md 'const p = "/home/alice/notes"\n'
hrun --history; rc=$RC; expect "--history: a quoted /home/alice/ still is" 1 "$rc"
contains "home-path: /home/al***/" "$OUT" "--history: the evidence is the path, redacted"

mkrepo deleted
hcommit leak.md 'see /home/alice/proj/x\n'
( cd "$HREPO" && git rm -q leak.md && git commit -qm remove ) >/dev/null 2>&1
hrun --all; rc=$RC; expect "a leak committed then deleted is invisible to --all" 0 "$rc"
hrun --history; rc=$RC; expect "and --history finds it" 1 "$rc"
contains "leak.md@$(hoid HEAD~1:leak.md):1: home-path: /home/al***/" "$OUT" "at <path>@<oid>:<line>, evidence redacted"
n="$(printf '%s\n' "$OUT" | grep -c .)"; expect "exactly one line" 1 "$n"

echo "== --history: orphans are opt-in, and the help text says what carries them =="
mkrepo orphan
hcommit oops.md 'oops /home/grace/\n' oops
( cd "$HREPO" && git rm -q oops.md && git commit -q --amend --allow-empty -m fixed ) >/dev/null 2>&1
hrun --history; rc=$RC; expect "an amended-away leak is not in the publishable set" 0 "$rc"
hrun --history --orphans; rc=$RC; expect "--orphans reaches it" 1 "$rc"
contains "blob@" "$OUT" "labelled blob@<oid> since no path is known"
contains "home-path: /home/gr***/" "$OUT" "and redacted"
( cd "$HREPO" && git reflog expire --expire=now --all && git gc -q --prune=now ) >/dev/null 2>&1
hrun --history --orphans; rc=$RC; expect "after the prune step nothing is left to find" 0 "$rc"
h="$("$SCRIPT" --help 2>&1)"
contains "clone over a URL never" "$h" "--help says a push, a bundle and a URL clone never send orphans"
contains "local PATH" "$h" "and that a local-path clone does"
contains "weaker content test" "$h" "and that the self-skip under --orphans is the weaker content test"

echo "== --history: every ref a mirror push sends (#210) =="
# The first cut enumerated --branches --tags --remotes, so a scrubbed history whose filter-branch
# backup under refs/original still held the leak scanned clean, as did refs/notes, a detached HEAD
# and any custom namespace. The set is now --exclude=refs/stash --all. The mutants below revert
# the enumeration and the path map separately, and each must LOSE THE FINDING against a fixture
# that passes only because of the widened set; a fixture that also passes against the mutant is
# testing nothing (three such fixtures were caught by the gate on the ticket's first draft).
mkrepo original
hcommit leak.md '/home/alice/x\n'
L="$(hoid HEAD)"
# reset --hard, not checkout --orphan: the orphan keeps the index, so the "clean" tip held the leak.
( cd "$HREPO" && git update-ref refs/original/refs/heads/scrubbed "$L" && git reset -q --hard HEAD~1 ) >/dev/null 2>&1
hrun --history; expect "a leak reachable only from refs/original (a filter-branch backup) is reported" 1 "$RC"
contains "leak.md@$(hoid "$L:leak.md"):1: home-path:" "$OUT" "at its path"
( cd "$HREPO" && git update-ref -d refs/original/refs/heads/scrubbed ) >/dev/null 2>&1
hrun --history; expect "with the backup ref deleted the blob is unreachable and not reported" 0 "$RC"
hrun --history --orphans; expect "and --orphans still reaches it in the store" 1 "$RC"

mkrepo notes
hcommit clean.md 'ok\n'
( cd "$HREPO" && git notes add -m '/home/alice/x' HEAD ) >/dev/null 2>&1
hrun --history; expect "a leak only in refs/notes/commits is reported" 1 "$RC"
contains "home-path:" "$OUT" "as a home path"
contains "$(hoid HEAD)@" "$OUT" "labelled by the annotated commit's oid, which is the blob's name in the notes tree"
# `git notes remove` commits a new notes tree whose PARENT still holds the blob, so the ref must
# go, not the note: found on the first run, where the gate's remove-and-gc draft still reported.
# No gc here: the blob stays in the store, so this passes only for a scanner reading reachability.
( cd "$HREPO" && git update-ref -d refs/notes/commits ) >/dev/null 2>&1
hrun --history; expect "with the notes ref deleted nothing is reported (reachability, not presence)" 0 "$RC"
hrun --history --orphans; expect "and --orphans still finds the blob in the store" 1 "$RC"

mkrepo detached
hcommit leak.md '/home/alice/x\n'
# symbolic-ref, never a hardcoded refs/heads/master: the default branch name is user config.
( cd "$HREPO" && B="$(git symbolic-ref HEAD)" && git checkout -q --detach && git update-ref -d "$B" ) >/dev/null 2>&1
hrun --history; expect "a leak reachable only from a detached HEAD is reported (over-reporting, the safe side)" 1 "$RC"

mkrepo blobref
( cd "$HREPO" && o="$(printf '/home/alice/x\n' | git hash-object -w --stdin)" && git update-ref refs/misc/raw "$o" ) >/dev/null 2>&1
hrun --history; expect "a ref pointing straight at a blob is reported" 1 "$RC"
contains "blob@" "$OUT" "labelled blob@<oid>, since no commit ever carried it"

mkrepo stash
hcommit clean.md 'ok\n'
( cd "$HREPO" && printf '/home/alice/x\n' > leak.md && git add leak.md && git stash push -q ) >/dev/null 2>&1
( cd "$HREPO" && git rev-parse -q --verify refs/stash >/dev/null ) && ok "the fixture holds a stash entry" || bad "the fixture holds a stash entry"
hrun --history; expect "a leak only in refs/stash is not reported: no push sends it" 0 "$RC"
hrun --history --orphans; expect "--orphans reaches the stash" 1 "$RC"

# The path map must walk the same set: this blob's CURRENT name is skipped (.png) and only the
# refs/original walk knows it was once leak.md. Only the map rescues it.
mkrepo pathmap
hcommit leak.md '/home/alice/x\n'
( cd "$HREPO" && git mv leak.md leak.png && git commit -qm png && git update-ref refs/original/refs/heads/scrubbed HEAD && git reset -q --hard HEAD~2 ) >/dev/null 2>&1
hrun --history; expect "a blob skipped by its current name is read for its historical one, through refs/original" 1 "$RC"
contains "leak.md@" "$OUT" "at the historical path"

mutlib 's/rev-list --objects --exclude=refs\/stash --all/rev-list --objects --branches --tags --remotes/'; MUT="$WORK/mut/check-public-leaks.sh"
expect "mutant ledger: the library enumerates with --exclude=refs/stash --all" 1 "$(grep -c -- 'rev-list --objects --exclude=refs/stash --all' "$LIB")"
expect "the enumeration mutant reads branches, tags and remotes only" 1 "$(grep -c -- 'rev-list --objects --branches --tags --remotes' "$WORK/mut/leak-lib.sh")"
mkrepo original2
hcommit leak.md '/home/alice/x\n'
( cd "$HREPO" && git update-ref refs/original/refs/heads/scrubbed HEAD && git reset -q --hard HEAD~1 ) >/dev/null 2>&1
( cd "$HREPO" && "$MUT" --history ) >/dev/null 2>&1; expect "the enumeration mutant loses the refs/original finding" 0 "$?"
hrun --history; expect "the scanner finds it" 1 "$RC"
mutlib 's/log -m --exclude=refs\/stash --all --raw/log -m --branches --tags --remotes --raw/'; MUT2="$WORK/mut/check-public-leaks.sh"
expect "mutant ledger: the path map walks --exclude=refs/stash --all" 1 "$(grep -c -- 'log -m --exclude=refs/stash --all --raw' "$LIB")"
expect "the path-map mutant walks branches, tags and remotes only" 1 "$(grep -c -- 'log -m --branches --tags --remotes --raw' "$WORK/mut/leak-lib.sh")"
mkrepo pathmap2
hcommit leak.md '/home/alice/x\n'
( cd "$HREPO" && git mv leak.md leak.png && git commit -qm png && git update-ref refs/original/refs/heads/scrubbed HEAD && git reset -q --hard HEAD~2 ) >/dev/null 2>&1
( cd "$HREPO" && "$MUT2" --history ) >/dev/null 2>&1; expect "the path-map mutant loses the finding (its only mapped name is the skipped leak.png)" 0 "$?"
hrun --history; expect "the scanner finds it" 1 "$RC"
h="$("$SCRIPT" --help 2>&1)"
contains "filter-branch" "$h" "--help names filter-branch's refs/original"
contains "mirror" "$h" "and the mirror push"

echo "== --history: a forged batch header hides nothing, and the mutant proves the counting is load-bearing =="
# Line 1 is shaped exactly like a cat-file header declaring a huge size; a reader that trusted it
# would wait for 999999 bytes and never emit the line after it. The reader counts the real
# object's bytes and reaches line 2.
mkrepo forged
hcommit forged.md '0000000000000000000000000000000000000000 blob 999999\n/home/alice/x\n'
hrun --history; rc=$RC; expect "the leak after a forged header is reported" 1 "$rc"
contains "forged.md@$(hoid HEAD:forged.md):2: home-path: /home/al***/" "$OUT" "at line 2"
# The mutant: the same library with the reader's r<0 gate replaced by a shape test, so any line
# that LOOKS like a header is taken as one. It must exit 0 here, or the gate was never doing work.
RLT0='s/^r < 0 {$/NF == 3 \&\& length($1) == 40 \&\& $3 ~ \/^[0-9]+$\/ {/'
mutlib "$RLT0"; MUT="$WORK/mut/check-public-leaks.sh"
grep -q '^r < 0 {$' "$LIB" && ok "the library carries the r<0 gate the mutant removes" || bad "the library carries the r<0 gate the mutant removes"
expect "and the gate is defined once across the shipped assets (#206)" 1 "$(cat "$ROOT"/plugins/forge-kit-security/skills/leak-guard/assets/*.sh | grep -c '^r < 0 {$')"
grep -q '^r < 0 {$' "$WORK/mut/leak-lib.sh" && bad "the mutant no longer carries it" || ok "the mutant no longer carries it"
( cd "$HREPO" && "$MUT" --history ) >/dev/null 2>&1
expect "the mutant misses the leak (exit 0)" 0 "$?"
# The pre-#206 shape: the sed over the scanner alone. It edits nothing and, copied without the
# library, refuses, so the "exit 0" above could never pass vacuously through it.
sed "$RLT0" "$SCRIPT" > "$WORK/mutant-public.sh"; chmod +x "$WORK/mutant-public.sh"
( cd "$HREPO" && "$WORK/mutant-public.sh" --history ) >/dev/null 2>"$WORK/mp-err.txt"
expect "the old mutant shape, a scanner alone, refuses instead of missing (exit 2)" 2 "$?"
contains "leak-lib.sh" "$(cat "$WORK/mp-err.txt")" "naming the library"

echo "== --history: leak-lib.sh, sourced by the history branch and only there (#206) =="
mkrepo lib
hcommit leak.md '/home/alice/x\n'
hrun --history; expect "a scanner beside the shipped library reports the leak" 1 "$RC"
contains "leak.md@$(hoid HEAD:leak.md):1: home-path: /home/al***/" "$OUT" "at its path"
mkdir -p "$WORK/nolib"; cp "$SCRIPT" "$WORK/nolib/"
OUT="$( cd "$HREPO" && "$WORK/nolib/check-public-leaks.sh" --history 2>"$WORK/nolib-err.txt" )"; rc=$?; ERR="$(cat "$WORK/nolib-err.txt")"
expect "a scanner alone refuses --history" 2 "$rc"
contains "leak-lib.sh" "$ERR" "naming the library"
contains "is not there" "$ERR" "and saying it is absent, not unreadable"
case "$ERR" in check-public-leaks:*) ok "with this scanner's own prefix" ;; *) bad "with this scanner's own prefix (got '$ERR')" ;; esac
expect "on one stderr line" 1 "$(printf '%s\n' "$ERR" | grep -c .)"
lacks "$WORK" "$ERR" "and never the directory it looked in (a refusal gets pasted into issues)"
expect "and nothing on stdout, so a refusal never reads as clean" "" "$OUT"
( cd "$HREPO" && "$WORK/nolib/check-public-leaks.sh" --all ) >/dev/null 2>"$WORK/nolib-err.txt"
expect "while the tree modes still run without it (the leak is reported)" 1 "$?"
expect "with nothing on stderr" "" "$(cat "$WORK/nolib-err.txt")"
mutlib 's/^history_read() {/history_read_v0() {/'; MUT="$WORK/mut/check-public-leaks.sh"
expect "mutant ledger: the wrong-version library no longer defines history_read" 0 "$(grep -c '^history_read() {' "$WORK/mut/leak-lib.sh")"
( cd "$HREPO" && "$MUT" --history ) >/dev/null 2>"$WORK/wv-err.txt"
expect "a library that does not define history_read refuses (exit 2, not 127)" 2 "$?"
contains "does not define history_read" "$(cat "$WORK/wv-err.txt")" "and says so"
lacks "command not found" "$(cat "$WORK/wv-err.txt")" "rather than bash's own error"
mkdir -p "$WORK/unread"; cp "$SCRIPT" "$LIB" "$WORK/unread/"; chmod 000 "$WORK/unread/leak-lib.sh"
if [ -r "$WORK/unread/leak-lib.sh" ]; then
  # root reads a mode-000 file; print the same number of rows as the run path.
  for i in 1 2 3; do ok "(skipped, running as root) the unreadable-library case $i"; done
else
  ( cd "$HREPO" && "$WORK/unread/check-public-leaks.sh" --history ) >/dev/null 2>"$WORK/ur-err.txt"
  expect "an unreadable library refuses (exit 2)" 2 "$?"
  contains "cannot read the leak-lib.sh" "$(cat "$WORK/ur-err.txt")" "and says so"
  lacks "$WORK" "$(cat "$WORK/ur-err.txt")" "without bash's own error and its absolute path"
fi
chmod 644 "$WORK/unread/leak-lib.sh"
# log.showSignature (#206): a signed commit makes `git log` print signature lines into the path
# map. The library's -c log.showSignature=false is what lets the scan succeed; without it the shape
# check refuses. Skipped with the same row count when ssh-keygen or ssh signing (git 2.34) is absent.
SIGR="$WORK/hist-signed"; rm -rf "$SIGR"; mkdir -p "$SIGR"
sig_ok=0
if command -v ssh-keygen >/dev/null 2>&1 && ssh-keygen -q -t ed25519 -N '' -f "$WORK/sigkey" >/dev/null 2>&1; then
  printf 't@t.invalid %s\n' "$(cut -d' ' -f1,2 "$WORK/sigkey.pub")" > "$WORK/allowed"
  ( cd "$SIGR" && git init -q . && git config user.email t@t.invalid && git config user.name t \
    && git config gpg.format ssh && git config user.signingkey "$WORK/sigkey" && git config commit.gpgsign true \
    && git config gpg.ssh.allowedSignersFile "$WORK/allowed" \
    && printf '/home/alice/x\n' > leak.md && git add leak.md && git commit -qm signed \
    && git config log.showSignature true && grep -q 'Good "git" signature' <<< "$(git log -1)" ) >/dev/null 2>&1 && sig_ok=1
fi
if [ "$sig_ok" = 1 ]; then
  HREPO="$SIGR"
  hrun --history; expect "an ssh-signed history under log.showSignature=true is scanned" 1 "$RC"
  contains "leak.md@$(hoid HEAD:leak.md):1: home-path: /home/al***/" "$OUT" "and the leak is reported"
  mutlib 's/ -c log.showSignature=false//'; MUT="$WORK/mut/check-public-leaks.sh"
  expect "the showSignature mutant drops the override" 0 "$(grep -c 'showSignature=false' "$WORK/mut/leak-lib.sh")"
  ( cd "$HREPO" && "$MUT" --history ) >/dev/null 2>"$WORK/sig-err.txt"
  expect "without the override the path map is refused (exit 2)" 2 "$?"
  contains "path map desynchronised at record 1" "$(cat "$WORK/sig-err.txt")" "by the shape check"
else
  for i in 1 2 3 4 5; do ok "(skipped, no ssh-keygen or no ssh signing) the log.showSignature case $i"; done
fi

echo "== --history: an object is scanned unless EVERY path it ever had is skipped =="
mkrepo twins
( cd "$HREPO" && printf 'same /home/alice/x\n' > zzz.md && cp zzz.md aaa.lock && git add zzz.md aaa.lock && git commit -qm twins ) >/dev/null 2>&1
hrun --history; rc=$RC; expect "identical content at zzz.md and aaa.lock is reported" 1 "$rc"
n="$(printf '%s\n' "$OUT" | grep -cF "@$(hoid HEAD:zzz.md):1: home-path: /home/al***/")"; expect "exactly once" 1 "$n"
contains "zzz.md@" "$OUT" "at the path that is not skipped"
printf 'skip zzz.md\n' > "$WORK/hallow"
hrun --history --allow-file "$WORK/hallow"; rc=$RC; expect "with zzz.md skipped by the allow-file, every path is skipped and it is not reported" 0 "$rc"
( cd "$HREPO" && cp zzz.md keep.md && git add keep.md && git commit -qm keep ) >/dev/null 2>&1
hrun --history --allow-file "$WORK/hallow"; rc=$RC; expect "a third, unskipped path brings it back" 1 "$rc"
contains "keep.md@" "$OUT" "reported at that path"
# #226: the suffix rule decides a blob's paths under --history, and a wildcard is refused there too.
mkrepo suffix226
( cd "$HREPO" && mkdir -p deep && printf 'one /home/alice/x\n' > deep/zzz.md && printf 'two /home/alice/x\n' > xzzz.md \
  && git add -A && git commit -qm add ) >/dev/null 2>&1
hrun --history --allow-file "$WORK/hallow"; rc=$RC
lacks "deep/zzz.md@" "$OUT" "--history: skip zzz.md silences deep/zzz.md as a path suffix (#226)"
contains "xzzz.md@" "$OUT" "--history: and xzzz.md, which ends in it without a slash, is still reported (#226)"
printf 'skip *.md\n' > "$WORK/hallow226"
hrun --history --allow-file "$WORK/hallow226"; rc=$RC
expect "--history: skip *.md is refused with exit 2 (#226)" 2 "$rc"
contains "hallow226:1: skip is matched as an exact path or a path suffix" "$ERR" "--history: and says why (#226)"
mkrepo locks
( cd "$HREPO" && printf 'same /home/alice/x\n' > aaa.lock && cp aaa.lock bbb.lock && git add aaa.lock bbb.lock && git commit -qm locks ) >/dev/null 2>&1
hrun --history; rc=$RC; expect "content that only ever lived in lockfiles is not reported" 0 "$rc"
# #207: allow entries reach --history. A root and an email silence only their own value, and a
# multi-segment root is refused rather than ignored. Each kind gets its own repo, so a row that
# adds a commit cannot change what an earlier row read (#438).
mkrepo allowhist
( cd "$HREPO" && printf 'see ~/foo/ and ab@cd.io here\n' > a.md && git add a.md && git commit -qm allowhist ) >/dev/null 2>&1
hrun --history; expect "a root and an address are reported without an allow-file" 1 "$RC"
contains "home-root:" "$OUT" "and the root is a finding of its own"
contains "email: ab" "$OUT" "and the address is a finding of its own"
printf 'root ~/foo\n' > "$WORK/hallow1"
hrun --history --allow-file "$WORK/hallow1"; expect "allowing the root alone leaves the address reported" 1 "$RC"
contains "email: ab" "$OUT" "and the finding left is the address"
lacks "home-root:" "$OUT" "and the allowed root is not reported"
printf 'root ~/foo\nemail ab@cd.io\n' > "$WORK/hallow2"
hrun --history --allow-file "$WORK/hallow2"; expect "a root and an email entry silence exactly those values in history" 0 "$RC"
expect "and a single-segment root parses with nothing on stderr" "" "$ERR"
# ~/foobar, not ~/bar: only a root the entry is a prefix of reaches the #239 lower bound, so only
# it turns red when the bound is dropped (#438). The mutant runs before any later commit lands.
( cd "$HREPO" && printf 'see ~/foobar/ here\n' > b.md && git add b.md && git commit -qm other ) >/dev/null 2>&1
hrun --history --allow-file "$WORK/hallow2"; expect "a longer root the entry is a prefix of is still reported" 1 "$RC"
contains "home-root: ~/fo" "$OUT" "and it is reported as a root"
MUTHB="$WORK/lone/mutant-history-lower-bound.sh"
sed 's#^    \[ "\$n" -ge "\$min" \] && ##' "$SCRIPT" > "$MUTHB"; chmod +x "$MUTHB"
expect "mutant ledger (#438): the --history lower-bound mutant is a one-line edit" "1 1" "$(onediff "$SCRIPT" "$MUTHB")"
( cd "$HREPO" && "$MUTHB" --history --allow-file "$WORK/hallow2" ) >/dev/null 2>&1
expect "without the lower bound the root entry silences the longer root in history (mutant exits 0)" 0 "$?"
printf 'root ~/foo/deeper\n' > "$WORK/hallow3"
hrun --history --allow-file "$WORK/hallow3"; expect "a multi-segment root is refused (exit 2)" 2 "$RC"
contains "root must name exactly one segment, because rule B matches one segment and nothing deeper: ~/foo/deeper" "$ERR" "and refused for that reason"
mkrepo allowmail
( cd "$HREPO" && printf 'mail ab@cd.io\n' > a.md && git add a.md && git commit -qm mail ) >/dev/null 2>&1
hrun --history --allow-file "$WORK/hallow2"; expect "an email entry silences its own address in history" 0 "$RC"
( cd "$HREPO" && printf 'mail zz@cd.io\n' > b.md && git add b.md && git commit -qm other ) >/dev/null 2>&1
hrun --history --allow-file "$WORK/hallow2"; expect "a different address is still reported" 1 "$RC"
contains "email: zz" "$OUT" "and the finding is that address"
mkrepo allowprefix
( cd "$HREPO" && printf 'see /home/runner/x\n' > a.md && git add a.md && git commit -qm prefix ) >/dev/null 2>&1
printf 'prefix /home/runner\n' > "$WORK/hallow5"
hrun --history --allow-file "$WORK/hallow5"; expect "a prefix entry silences its own path in history" 0 "$RC"
( cd "$HREPO" && printf 'and /home/runnerx/y\n' > b.md && git add b.md && git commit -qm longer ) >/dev/null 2>&1
hrun --history --allow-file "$WORK/hallow5"; expect "a longer name the prefix starts is still reported" 1 "$RC"
contains "home-path: /home/ru" "$OUT" "and it is reported as a home path"
MUTPX="$WORK/lone/mutant-history-prefix-glob.sh"
sed 's#"\$p"|"\$p"/\*)#"$p"*)#' "$SCRIPT" > "$MUTPX"; chmod +x "$MUTPX"
expect "mutant ledger (#438): the prefix-glob mutant is a one-line edit" "1 1" "$(onediff "$SCRIPT" "$MUTPX")"
( cd "$HREPO" && "$MUTPX" --history --allow-file "$WORK/hallow5" ) >/dev/null 2>&1
expect "with a bare \"\$p\"* glob the prefix silences the longer name (mutant exits 0)" 0 "$?"
# A merge commit resolved to content in neither parent, and a file that exists only in the merge:
# without -m on the path map, neither has an entry and the every-path rule would skip them vacuously.
mkrepo merge
hcommit f.txt 'base\n'
( cd "$HREPO" && git checkout -q -b side && printf 'side\n' > f.txt && git commit -qam side \
  && git checkout -q master 2>/dev/null || git checkout -q main; printf 'main\n' > f.txt && git commit -qam main
  git merge -q --no-commit side >/dev/null 2>&1; printf 'evil /home/alice/x\n' > f.txt; printf 'only /home/bob/y\n' > only-in-merge.txt
  git add f.txt only-in-merge.txt && git commit -qm merged ) >/dev/null 2>&1
hrun --history; rc=$RC; expect "an evil merge is reported" 1 "$rc"
contains "f.txt@" "$OUT" "the resolved file"
contains "only-in-merge.txt@" "$OUT" "and the merge-only file"
# The case -m actually decides: rev-list gives every reachable blob ONE path, so the map only
# matters when that path is skipped and the other exists only in the merge. Here the same content
# lands at x.lock (rev-list's pick, sorted first, a lockfile) and x.md in the merge commit alone.
mkrepo mergelock
hcommit f.txt 'base\n'
( cd "$HREPO" && git checkout -q -b side2 && printf 'side\n' > f.txt && git commit -qam side \
  && { git checkout -q master 2>/dev/null || git checkout -q main; }; printf 'main\n' > f.txt && git commit -qam main
  git merge -q --no-commit side2 >/dev/null 2>&1; printf 'twin /home/alice/x\n' > x.lock; cp x.lock x.md
  git add f.txt x.lock x.md && git commit -qm merged ) >/dev/null 2>&1
hrun --history; rc=$RC; expect "content at a lockfile AND a merge-only path is reported" 1 "$rc"
contains "x.md@" "$OUT" "at the path the map (with -m) supplies"

echo "== --history: foreign stores are refused =="
mkrepo origin
hcommit notes.md '/home/alice/x\n'
hrun --history; rc=$RC; expect "an ordinary repository with one leaking blob reports it" 1 "$rc"
contains "notes.md@$(hoid HEAD:notes.md):1: home-path: /home/al***/" "$OUT" "at its path"
ORIG="$HREPO"
git clone -q --shared "$ORIG" "$WORK/hist-shared" >/dev/null 2>&1
HREPO="$WORK/hist-shared"
hrun --history; rc=$RC; expect "a --shared clone is refused" 2 "$rc"
contains "refusing --history: objects/info/alternates points outside this repository" "$ERR" "and says why"
( cd "$WORK/hist-shared" && git worktree add -q "$WORK/hist-linked" -b linked ) >/dev/null 2>&1
HREPO="$WORK/hist-linked"
hrun --history; rc=$RC; expect "a linked worktree inside it (.git is a file) is refused too" 2 "$rc"
contains "alternates" "$ERR" "through git rev-parse --git-path, not a literal path"
HREPO="$ORIG"
OUT="$( cd "$HREPO" && GIT_ALTERNATE_OBJECT_DIRECTORIES=/nonexistent "$SCRIPT" --history 2>"$WORK/herr.txt" )"; rc=$?
expect "GIT_ALTERNATE_OBJECT_DIRECTORIES set is refused" 2 "$rc"
contains "refusing --history: GIT_ALTERNATE_OBJECT_DIRECTORIES is set" "$(cat "$WORK/herr.txt")" "by name"
OUT="$( cd "$HREPO" && GIT_OBJECT_DIRECTORY="$WORK/hist-shared/.git/objects" "$SCRIPT" --history 2>"$WORK/herr.txt" )"; rc=$?
expect "GIT_OBJECT_DIRECTORY set is refused" 2 "$rc"
contains "refusing --history: GIT_OBJECT_DIRECTORY is set" "$(cat "$WORK/herr.txt")" "by name"
( cd "$ORIG" && git config uploadpack.allowFilter true )
git clone -q --filter=blob:none "file://$ORIG" "$WORK/hist-partial" >/dev/null 2>&1
HREPO="$WORK/hist-partial"
hrun --history; rc=$RC; expect "a partial clone is refused" 2 "$rc"
contains "this is a partial clone; --history would fetch every missing object from origin" "$ERR" "naming the remote"

echo "== --history: commit and tag messages are in scope, identity lines are not =="
mkrepo messages
( cd "$HREPO" && git commit -q --allow-empty -m 'fix /home/alice/x' ) >/dev/null 2>&1
hrun --history; rc=$RC; expect "a leak in a commit SUBJECT is reported" 1 "$rc"
c="$(hoid HEAD)"; ln="$( cd "$HREPO" && git cat-file -p "$c" | grep -n '/home/alice' | cut -d: -f1 )"
contains "commit@$c:$ln: home-path: /home/al***/" "$OUT" "as commit@<oid>:<line of git cat-file -p>"
( cd "$HREPO" && git tag -a v1 -m 'release' -m 'thanks, see /home/alice/x' ) >/dev/null 2>&1
hrun --history; rc=$RC; expect "a leak in an annotated tag message is reported" 1 "$rc"
t="$(hoid v1)"; ln="$( cd "$HREPO" && git cat-file -p "$t" | grep -n '/home/alice' | cut -d: -f1 )"
contains "tag@$t:$ln: home-path: /home/al***/" "$OUT" "as tag@<oid>:<line>"
mkrepo identity
( cd "$HREPO" && git commit -q --allow-empty --author='Alice <alice@corp.io>' -m 'clean subject' -m 'clean body' ) >/dev/null 2>&1
hrun --history; rc=$RC; expect "an address on the author line is not reported" 0 "$rc"

echo "== --history: evidence is redacted by default, shown on request =="
mkrepo redact
hcommit three.md '/home/alice/x\n~/secret-clients/y\nalice@corp.io\n'
hrun --history; rc=$RC; expect "three leaks reported" 1 "$rc"
contains ":1: home-path: /home/al***/" "$OUT" "the username segment is redacted"
contains ':2: home-root: ~/se************/' "$OUT" "the ~/ root is redacted"
contains ':3: email: al***********' "$OUT" "the whole address is redacted (corp.example would be exempt as an RFC 2606 TLD)"
hrun --history --show-evidence; rc=$RC; expect "--show-evidence still reports" 1 "$rc"
contains ':1: home-path: /home/alice/' "$OUT" "the path whole"
contains ':2: home-root: ~/secret-clients/' "$OUT" "the root whole"
contains ':3: email: alice@corp.io' "$OUT" "the address whole"
hrun --all --show-evidence; rc=$RC; expect "--show-evidence without --history is refused" 2 "$rc"
contains "--show-evidence is only valid with --history" "$ERR" "and says so"

echo "== --history: a mode, not a flag =="
hrun --history three.md; rc=$RC; expect "--history with a path is refused" 2 "$rc"
contains "--history takes no paths" "$ERR" "and says so"
hrun --orphans; rc=$RC; expect "--orphans without --history is refused" 2 "$rc"
contains "--orphans is only valid with --history" "$ERR" "and says so"

echo "== --history: a binary object blinds nothing after it =="
mkrepo binary
( cd "$HREPO" && printf 'bin\0ary /home/bob/y\n' > bin.dat && git add bin.dat && git commit -qm bin ) >/dev/null 2>&1
hcommit text.md '/home/alice/x\n'
hrun --history; rc=$RC; expect "the text blob after a NUL blob is reported" 1 "$rc"
n="$(printf '%s\n' "$OUT" | grep -c .)"; expect "and only it" 1 "$n"
contains "text.md@" "$OUT" "at its path"
mkrepo binonly
( cd "$HREPO" && printf 'bin\0ary /home/bob/y\n' > bin.dat && git add bin.dat && git commit -qm bin ) >/dev/null 2>&1
hrun --history; rc=$RC; expect "a leak only inside a NUL blob is not reported, as in the tree modes" 0 "$rc"

echo "== --history: the platform claims live here, not in the header =="
mkrepo bytes
hcommit utf8.md 'prose with an em dash \342\200\224 and caf\303\251 before it\n/home/alice/x\n'
( cd "$HREPO" && { head -c 9000 /dev/zero | tr '\0' a; printf '\n/home/alice/x\n'; } > long.md && git add long.md && git commit -qm long ) >/dev/null 2>&1
hrun --history; rc=$RC; expect "leaks after a multibyte line and after a 9000-byte line are reported" 1 "$rc"
contains "utf8.md@$(hoid HEAD:utf8.md):2:" "$OUT" "the one after the UTF-8 line, at line 2"
contains "long.md@$(hoid HEAD:long.md):2:" "$OUT" "the one after the long line, at line 2"
( cd "$HREPO" && printf 'caf\351 latin-1 then /home/alice/x\n' > latin.md && git add latin.md && git commit -qm latin ) >/dev/null 2>&1
# Pins the behaviour, not the flag: under LC_ALL=C GNU grep calls nothing here binary (no NUL
# survives tr), so -a is defence in depth for other greps and this case cannot tell them apart.
hrun --history; rc=$RC; expect "a leak on a line with an invalid UTF-8 byte is reported" 1 "$rc"
contains "latin.md@" "$OUT" "at its path"

echo "== --history: the self-skip is an identity test, not a content test =="
mkrepo self
( cd "$HREPO" && mkdir -p old && cp "$SCRIPT" old/check-public-leaks.sh && git add old && git commit -qm old ) >/dev/null 2>&1
hrun --history; rc=$RC; expect "a past copy of the scanner at another path is not reported" 0 "$rc"
( cd "$HREPO" && printf '#!/usr/bin/env bash\n# check-public-leaks-version: 3\n#\n# a document QUOTING the marker\n#\n/home/alice/x\n' > docs-notes.md && git add docs-notes.md && git commit -qm quote ) >/dev/null 2>&1
hrun --history; rc=$RC; expect "a document quoting the marker line is not self" 1 "$rc"
contains "docs-notes.md@$(hoid HEAD:docs-notes.md):6: home-path: /home/al***/" "$OUT" "and its leak is reported at line 6"
mkrepo selforphan
( cd "$HREPO" && cp "$SCRIPT" check-public-leaks.sh && git add check-public-leaks.sh && git commit -qm copy \
  && git rm -q check-public-leaks.sh && git commit -q --amend --allow-empty -m gone ) >/dev/null 2>&1
hrun --history --orphans; rc=$RC; expect "a nameless past copy under --orphans is skipped by the content test" 0 "$rc"


echo "== --history: the path map survives user git config, and refuses what it cannot parse =="
# Each of these was reproduced hiding a reachable leak in review: the map desynchronised or lost
# entries, and the every-path rule then suppressed a blob whose rev-list path was a lockfile.
# The shape that log.diffMerges decides: content at a lockfile in an ordinary commit, and at a
# real name ONLY through a merge resolution. With log.diffMerges=off the merge's diff is omitted
# from --raw, the map has no zzz.md entry, and rev-list's aaa.lock is the only path: suppressed.
# (log.diffMerges=combined is refused by the shape check instead; log.showSignature has its own
# case below, an ssh-signed commit, since #206.)
mkrepo cfg
hcommit f.txt 'base\n'
( cd "$HREPO" && printf 'twin /home/alice/x\n' > aaa.lock && git add aaa.lock && git commit -qm lock \
  && git checkout -q -b side3 && printf 'side\n' > f.txt && git commit -qam side \
  && { git checkout -q master 2>/dev/null || git checkout -q main; }; printf 'main\n' > f.txt && git commit -qam main
  git merge -q --no-commit side3 >/dev/null 2>&1; cp aaa.lock zzz.md; git add f.txt zzz.md && git commit -qm merged ) >/dev/null 2>&1
hrun --history; rc=$RC; expect "the merge-only twin is reported with default config" 1 "$rc"
for cfg in log.diffMerges=off log.diffMerges=combined; do
  ( cd "$HREPO" && git config "${cfg%%=*}" "${cfg#*=}" )
  hrun --history; rc=$RC; expect "with $cfg set it is still reported" 1 "$rc"
  ( cd "$HREPO" && git config --unset "${cfg%%=*}" )
done
mkrepo rootonly
( cd "$HREPO" && git checkout -q --orphan fresh && git rm -qrf . && printf 'twin /home/alice/x\n' > aaa.lock && cp aaa.lock zzz.md \
  && git add aaa.lock zzz.md && git commit -qm root && { git branch -q -D master 2>/dev/null || git branch -q -D main 2>/dev/null; }; git config log.showRoot false ) >/dev/null 2>&1
hrun --history; rc=$RC; expect "twins in a ROOT commit with log.showRoot=false are still reported" 1 "$rc"
mkrepo subdir
( cd "$HREPO" && mkdir sub && printf 'twin /home/alice/x\n' > aaa.lock && cp aaa.lock zzz.md && git add aaa.lock zzz.md && git commit -qm twins && git config diff.relative true ) >/dev/null 2>&1
OUT="$( cd "$HREPO/sub" && "$SCRIPT" --history 2>/dev/null )"; rc=$?
expect "run from a subdirectory with diff.relative=true, the twins are still reported" 1 "$rc"
mkrepo newline
( cd "$HREPO" && printf 'twin /home/alice/x\n' > aaa.lock && cp aaa.lock zzz.md && git add aaa.lock zzz.md && git commit -qm twins \
  && printf 'x\n' > "$(printf 'weird\nname.txt')" && git add . && git commit -qm weird ) >/dev/null 2>&1
hrun --history; rc=$RC; expect "a path containing a newline makes the map unparseable, and the scan refuses" 2 "$rc"
contains "path map desynchronised" "$ERR" "saying so"

echo "== --history: a store git cannot read in full is refused, never scanned partially =="
mkrepo corrupt
hcommit leak.md '/home/alice/x\n'
# Loose objects are written read-only, so the file is removed and rewritten, not overwritten.
( cd "$HREPO" && o="$(git rev-parse HEAD:leak.md)" && f=".git/objects/${o:0:2}/${o:2}" && rm -f "$f" && printf 'garbage' > "$f" ) >/dev/null 2>&1
hrun --history; rc=$RC; expect "a corrupt loose object refuses the scan" 2 "$rc"
contains "cannot read every object" "$ERR" "and says which"
# A corrupt PACK is different: --batch-check still lists the object, and git cat-file --batch dies
# mid-stream. The reader pipeline's status check is what refuses it.
mkrepo corruptpack
hcommit leak.md '/home/alice/x\n'
( cd "$HREPO" && git gc -q && pack="$(ls .git/objects/pack/*.pack | head -1)" && chmod u+w "$pack" \
  && sz="$(wc -c < "$pack")" && printf 'XXXXXXXX' | dd of="$pack" bs=1 seek=$((sz / 2)) conv=notrunc ) >/dev/null 2>&1
hrun --history; rc=$RC; expect "a corrupt pack refuses the scan rather than reporting what was read" 2 "$rc"

echo "== --history: what git shows is not always what a push sends =="
mkrepo replace
hcommit leak.md '/home/alice/x\n'
( cd "$HREPO" && leaky="$(git rev-parse HEAD)" && git rm -q leak.md && git commit -qm clean && git replace "$leaky" HEAD ) >/dev/null 2>&1
hrun --history; rc=$RC; expect "a commit hidden by git replace is still scanned (a push sends it)" 1 "$rc"
contains "leak.md@" "$OUT" "at its path"
( cd "$HREPO" && git replace -d "$(git replace -l)" && printf '%s %s\n' "$(git rev-parse HEAD)" "$(git rev-parse HEAD)" > .git/info/grafts ) >/dev/null 2>&1
hrun --history; rc=$RC; expect "a grafts file is refused, since it cannot be switched off" 2 "$rc"
contains "grafts" "$ERR" "and named"

echo "== --history: a branch that exists only on the remote is publishable =="
mkrepo remoteonly
( cd "$HREPO" && git init -q --bare "$WORK/hist-bare" && git remote add origin "$WORK/hist-bare" \
  && git checkout -q -b wip && printf '/home/alice/x\n' > wip.md && git add wip.md && git commit -qm wip \
  && git push -q origin wip && { git checkout -q master 2>/dev/null || git checkout -q main; } && git branch -q -D wip ) >/dev/null 2>&1
hrun --history; rc=$RC; expect "a leak on a branch deleted locally but pushed is reported" 1 "$rc"
contains "wip.md@" "$OUT" "at its path, not as an orphan"

echo "== --history: --orphans never narrows what --history reports =="
mkrepo widen
( cd "$HREPO" && printf '#!/usr/bin/env bash\n# check-public-leaks-version: 3\n#\n/home/alice/x\n' > quoting.md && git add quoting.md && git commit -qm q ) >/dev/null 2>&1
hrun --history; rc=$RC;           expect "a reachable document quoting the marker is reported by --history" 1 "$rc"
hrun --history --orphans; rc=$RC; expect "and still by --history --orphans (the content test is for pathless objects only)" 1 "$rc"

echo "== --history: shapes the store can take =="
mkrepo cjk
( cd "$HREPO" && printf '/home/alice/x\n' > "$(printf '\303\251tude.md')" && git add . && git commit -qm accent ) >/dev/null 2>&1
# Can only fail under Apple's awk (a regex over that path line aborts it); under gawk or mawk it
# passes whatever the code does, so it is a floor case, not a CI case.
hrun --history; rc=$RC; expect "a path whose first byte is over 0x7F is scanned (no regex over a path line)" 1 "$rc"
mkrepo bareclone
hcommit leak.md '/home/alice/x\n'
git clone -q --bare "$HREPO" "$WORK/hist-bare2" >/dev/null 2>&1
HREPO="$WORK/hist-bare2"
hrun --history; rc=$RC; expect "a bare repository is scanned (no work tree needed)" 1 "$rc"
if git init -q --object-format=sha256 "$WORK/hist-sha256" >/dev/null 2>&1; then
  HREPO="$WORK/hist-sha256"
  ( cd "$HREPO" && git config user.email t@t.invalid && git config user.name t && printf '/home/alice/x\n' > leak.md && git add leak.md && git commit -qm leak ) >/dev/null 2>&1
  hrun --history; rc=$RC; expect "a SHA-256 repository is scanned (64-hex headers)" 1 "$rc"
  contains "leak.md@" "$OUT" "at its path"
else
  ok "SHA-256 repositories: this git cannot create one, case skipped"
fi


echo "== the tree modes fail closed, the way --history does (#208) =="
# Each of these was a silent exit 0 on a real leak at 89e774f, found by the overnight audit.
mkrepo rename
( cd "$HREPO" && for i in $(seq 1 20); do echo "line $i"; done > a.md && git add a.md && git commit -qm twenty \
  && git mv a.md b.md && printf '/home/alice/x\n' >> b.md && git add b.md ) >/dev/null 2>&1
st="$( cd "$HREPO" && git diff --cached --name-status | cut -c1 )"; expect "fixture: git sees a rename" R "$st"
hrun --staged; rc=$RC; expect "a renamed-and-edited file is reported by --staged" 1 "$rc"
contains "b.md:21: home-path: /home/alice/" "$OUT" "at its new name and line"
( cd "$HREPO" && git commit -qm renamed ) >/dev/null 2>&1
hrun --range HEAD~1; rc=$RC; expect "and by --range" 1 "$rc"
contains "b.md:21:" "$OUT" "at the new name"
mkrepo purerename
( cd "$HREPO" && for i in $(seq 1 20); do echo "line $i"; done > a.md && git add a.md && git commit -qm twenty && git mv a.md c.md ) >/dev/null 2>&1
hrun --staged; rc=$RC; expect "a pure rename adds no content and is clean" 0 "$rc"
mkrepo typechange
( cd "$HREPO" && ln -s seed.md link.md && git add link.md && git commit -qm link && rm link.md && printf '/home/alice/x\n' > link.md && git add link.md ) >/dev/null 2>&1
st="$( cd "$HREPO" && git diff --cached --name-status | cut -c1 )"; expect "fixture: git sees a typechange" T "$st"
hrun --staged; rc=$RC; expect "a symlink replaced by a leaking file is reported" 1 "$rc"
contains "link.md:1:" "$OUT" "at its path"
mkrepo stagesyntax
( cd "$HREPO" && printf '/home/alice/x\n' > '0:x' && git add -- '0:x' ) >/dev/null 2>&1
hrun --staged; rc=$RC; expect "a staged path shaped like a stage spec (0:x) is reported" 1 "$rc"
contains "0:x:1:" "$OUT" "at its path"
mkrepo gitlink
( cd "$HREPO" && printf '/home/alice/x\n' > leak.md && git add leak.md \
  && git update-index --add --cacheinfo 160000,1111111111111111111111111111111111111111,sub ) >/dev/null 2>&1
hrun --staged; rc=$RC; expect "a staged gitlink beside a staged leak: reported, never a refusal" 1 "$rc"
# A gitlink whose commit IS in the store: git show would print the commit, and its message was
# scanned as the file (review). Only a blob is read.
( cd "$HREPO" && c="$(git commit-tree -m '/home/carol/z in a message' "$(git write-tree)")" \
  && git update-index --add --cacheinfo 160000,"$c",present ) >/dev/null 2>&1
hrun --staged; rc=$RC
lacks "present:" "$OUT" "a gitlink whose commit is present is not scanned as a file"
mkrepo symlink
( cd "$HREPO" && ln -s /home/alice/secret dangling && git add dangling && git commit -qm link ) >/dev/null 2>&1
hrun --all; rc=$RC; expect "a tracked symlink is scanned as its link TEXT under --all (it used to be followed and skipped)" 1 "$rc"
contains "dangling:1: home-path: /home/alice/" "$OUT" "at the link's path"
( cd "$HREPO" && git rm -q dangling && ln -s /home/alice/secret staged-link && git add staged-link ) >/dev/null 2>&1
hrun --staged; rc=$RC; expect "and a staged symlink is reported the same way" 1 "$rc"
mkrepo optnames
( cd "$HREPO" && printf '/home/alice/x\n' > ./-v && printf '/home/bob/y\n' > ./- && git add -- -v - && git commit -qm dashes ) >/dev/null 2>&1
OUT="$( cd "$HREPO" && "$SCRIPT" --all </dev/null 2>"$WORK/herr.txt" )"; rc=$?
expect "files named -v and - are scanned, not read as options or stdin" 1 "$rc"
contains "-v:1:" "$OUT" "the -v file"
contains "-:1:" "$OUT" "and the - file, with stdin from /dev/null"
mkrepo notmp
( cd "$HREPO" && printf '/home/alice/x\n' > leak.md && git add leak.md ) >/dev/null 2>&1
OUT="$( cd "$HREPO" && TMPDIR="$WORK/does-not-exist" "$SCRIPT" --staged </dev/null 2>"$WORK/herr.txt" )"; rc=$?
expect "mktemp failure refuses --staged" 2 "$rc"
contains "cannot create a temp directory" "$(cat "$WORK/herr.txt")" "and says so"
[ -z "$OUT" ] && ok "with nothing on stdout" || bad "with nothing on stdout (got '$OUT')"
OUT="$( cd "$HREPO" && TMPDIR="$WORK/does-not-exist" "$SCRIPT" --all </dev/null 2>"$WORK/herr.txt" )"; rc=$?
expect "and --all under the same TMPDIR refuses the same way" 2 "$rc"
mkrepo nowrite
( cd "$HREPO" && head -c 3000 /dev/zero | tr '\0' a > big.md && printf '\n/home/alice/x\n' >> big.md && git add big.md ) >/dev/null 2>&1
# No trap in the harness: the kernel KILLS git show under RLIMIT_FSIZE, and it is the scanner's
# job to keep the shell's own notice for a signalled child (which carries the script's path) off
# its stderr (review of #208).
( cd "$HREPO" && ulimit -f 1 && "$SCRIPT" --staged </dev/null >"$WORK/wout.txt" 2>"$WORK/werr.txt"; echo $? > "$WORK/wrc.txt" ) 2>/dev/null
expect "a blob the scanner cannot write refuses --staged" 2 "$(cat "$WORK/wrc.txt")"
contains "could not read big.md" "$(cat "$WORK/werr.txt")" "naming the file"
lacks "$WORK" "$(cat "$WORK/werr.txt")" "and never the temp path"
lacks "$ROOT" "$(cat "$WORK/werr.txt")" "nor the script's path, even for a child killed by a signal"
if [ "$(id -u)" -ne 0 ]; then
  mkrepo unreadable
  ( cd "$HREPO" && printf '/home/alice/x\n' > leak.md && git add leak.md && git commit -qm leak && chmod 000 leak.md ) >/dev/null 2>&1
  hrun --all; rc=$RC; expect "a tracked file the scanner cannot open refuses --all" 2 "$rc"
  contains "could not read leak.md" "$ERR" "naming the file"
  lacks "$ROOT" "$ERR" "and never the script's own path"
  [ -z "$OUT" ] && ok "with nothing on stdout" || bad "with nothing on stdout"
  ( cd "$HREPO" && chmod 644 leak.md ) >/dev/null 2>&1
  hrun --all; rc=$RC; expect "readable again, it is reported" 1 "$rc"
else
  ok "unreadable-file case skipped: running as root"
fi
MUT="$WORK/mutant-renames.sh"; sed 's/ --no-renames / /' "$SCRIPT" > "$MUT"; chmod +x "$MUT"
grep -q -- '--no-renames' "$SCRIPT" && ok "mutant ledger: the scanner passes --no-renames" || bad "mutant ledger: --no-renames not found"
mkrepo rename2
( cd "$HREPO" && for i in $(seq 1 20); do echo "line $i"; done > a.md && git add a.md && git commit -qm twenty && git mv a.md b.md && printf '/home/alice/x\n' >> b.md && git add b.md ) >/dev/null 2>&1
( cd "$HREPO" && "$MUT" --staged ) >/dev/null 2>&1; expect "mutant (a): without --no-renames the rename is missed" 0 "$?"
MUT2="$WORK/mutant-filter.sh"; sed 's/--diff-filter=ACMT/--diff-filter=ACM/' "$SCRIPT" > "$MUT2"; chmod +x "$MUT2"
mkrepo typechange2
( cd "$HREPO" && ln -s seed.md link.md && git add link.md && git commit -qm link && rm link.md && printf '/home/alice/x\n' > link.md && git add link.md ) >/dev/null 2>&1
( cd "$HREPO" && "$MUT2" --staged ) >/dev/null 2>&1; expect "mutant (b): without T in the filter the typechange is missed" 0 "$?"

echo "== --head: HEAD's committed tree, never the working tree (#375) =="
# The pre-push hook's mode. --all reads the working tree, so a leak committed at HEAD and edited
# out only in an uncommitted change passed the hook although the push publishes it. MUTANTS RUN
# AGAINST THIS SECTION, each on a scratch copy with `cmp -s` proving the edit applied, each killed:
# the read taken from the worktree file; the root anchor deleted (killed by G3); the anchor moved ahead of the option reads (killed by G4); the
# unborn-HEAD refusal removed; the `ls-tree` pre-check removed; the `--head takes no paths` refusal
# removed; the 160000 gitlink mode admitted. Every fixture is a fresh repo (mkrepo), so no case
# leans on another's tree and none leaves it dirty for the next.
NEWMODES='one mode only: --all, --staged, --range, --head or --history'
mkrepo h-clean
hrun --head; rc=$RC; expect "--head over a clean HEAD exits 0" 0 "$rc"
[ -z "$OUT" ] && ok "with no output" || bad "with no output (got '$OUT')"
mkrepo h-masked
hcommit leak.md '/home/alice/x\n'
printf 'edited out\n' > "$HREPO/leak.md"
hrun --head; rc=$RC; expect "--head reports a committed leak masked by an uncommitted fix" 1 "$rc"
contains "home-path" "$OUT" "and prints the home-path finding"
contains "leak.md:1:" "$OUT" "for that file"
hrun --all; rc=$RC; expect "(the defect: --all reads the working tree and reports the same state clean)" 0 "$rc"
mkrepo h-uncommitted
printf '/home/alice/x\n' >> "$HREPO/seed.md"
hrun --head; rc=$RC; expect "--head ignores an uncommitted-only leak (consequence to confirm: it is never published)" 0 "$rc"
( cd "$HREPO" && git add seed.md && git commit -qm leak ) >/dev/null 2>&1
hrun --head; rc=$RC; expect "the same edit, committed, is reported" 1 "$rc"
contains "home-path" "$OUT" "as a home-path finding"
mkrepo h-deleted
hcommit mail.md 'write to bob@realdomain.com\n'
rm -f "$HREPO/mail.md"
hrun --head; rc=$RC; expect "a committed leak in a file deleted in the worktree is still reported" 1 "$rc"
contains "email" "$OUT" "as an email finding"
hrun --all; rc=$RC; expect "(the defect: --all skips the deleted file)" 0 "$rc"
mkrepo h-deleted-clean
hcommit fine.md 'nothing here\n'
rm -f "$HREPO/fine.md"
hrun --head; rc=$RC; expect "a clean file deleted in the worktree exits 0" 0 "$rc"
[ -z "$OUT" ] && ok "with no output" || bad "with no output (got '$OUT')"
mkrepo h-renamed
hcommit a.md '/home/alice/x\n'
mv "$HREPO/a.md" "$HREPO/b.md"
hrun --head; rc=$RC; expect "a file renamed in the worktree and not committed is found under its old name" 1 "$rc"
contains "a.md:1:" "$OUT" "at the committed path"
mkrepo h-binary
( cd "$HREPO" && printf '\0/home/alice/x\n' > blob.dat && git add blob.dat && git commit -qm bin ) >/dev/null 2>&1
hrun --head; rc=$RC; expect "a binary file (NUL bytes) is skipped, as under --all" 0 "$rc"
mkrepo h-symlink
( cd "$HREPO" && ln -s /home/alice/secret dangling && git add dangling && git commit -qm link ) >/dev/null 2>&1
hrun --head; rc=$RC; expect "a tracked symlink is scanned as its link text, the parity of --all" 1 "$rc"
contains "dangling:1: home-path: /home/alice/" "$OUT" "at the link's path"
mkrepo h-gitlink
( cd "$HREPO" && c="$(git commit-tree -m '/home/carol/z in a message' "$(git write-tree)")" \
  && git update-index --add --cacheinfo 160000,"$c",present && git commit -qm gitlink ) >/dev/null 2>&1
hrun --head; rc=$RC; expect "a committed gitlink is skipped, never read and never a refusal" 0 "$rc"
lacks "present:" "$OUT" "its commit message is not scanned as a file"

echo "== --head: the refusals, each with its own message =="
mkdir -p "$WORK/h-nogit"
OUT="$( cd "$WORK/h-nogit" && GIT_CEILING_DIRECTORIES="$WORK" "$SCRIPT" --head 2>"$WORK/herr.txt" )"; rc=$?
expect "C1: --head outside a git work tree refuses" 2 "$rc"
contains "not inside a git work tree (pass explicit paths to scan without git)" "$(cat "$WORK/herr.txt")" "and says so"
mkdir -p "$WORK/h-unborn"; ( cd "$WORK/h-unborn" && git init -q . ) >/dev/null 2>&1
OUT="$( cd "$WORK/h-unborn" && "$SCRIPT" --head 2>"$WORK/herr.txt" )"; rc=$?
expect "C2: --head on an unborn HEAD refuses, it never reports clean" 2 "$rc"
contains "check-public-leaks: HEAD not found: no commits yet, so --head has nothing to scan" "$(cat "$WORK/herr.txt")" "and names the cause"
mkrepo h-modes
hrun --head --all; rc=$RC; expect "C3: --head with --all refuses" 2 "$rc"
contains "$NEWMODES" "$ERR" "and lists every mode, --head included"
hrun --all --head; rc=$RC; expect "and in the other order" 2 "$rc"
contains "$NEWMODES" "$ERR" "with the same text"
hrun --history --head; rc=$RC; expect "and with --history" 2 "$rc"
mkrepo h-leak
hcommit leak.md '/home/alice/x\n'
hrun --head; rc=$RC; expect "C4: a HEAD carrying one leaking file exits 1, so the mode ran rather than returning early" 1 "$rc"
contains "leak.md:1: home-path" "$OUT" "and prints the finding"
hrun --head leak.md; rc=$RC; expect "C5: --head with an explicit path refuses (paths would silently replace the mode)" 2 "$rc"
contains "--head takes no paths" "$ERR" "and says so"
SHIM="$WORK/h-shim"; mkdir -p "$SHIM"
REALGIT="$(command -v git)"
printf '#!/bin/sh\n[ "$1" = ls-tree ] && exit 1\nexec "%s" "$@"\n' "$REALGIT" > "$SHIM/git"; chmod +x "$SHIM/git"
OUT="$( cd "$HREPO" && PATH="$SHIM:$PATH" "$SCRIPT" --head 2>"$WORK/herr.txt" )"; rc=$?
expect "C6: a failing tree listing refuses, it never reports clean" 2 "$rc"
contains "could not list HEAD's tree" "$(cat "$WORK/herr.txt")" "and says so"

echo "== the tree modes scan the whole repository from any directory (G, #401) =="
# `--all` and `--head` change to the work-tree root after the allow file and list are read, so a
# run from sub/ covers every tracked file and prints root-relative paths. G1 was the #375 row for
# `HEAD:./$f`; it now also pins the root-relative name.
mkrepo h-sub
( cd "$HREPO" && printf 'clean\n' > README.md && mkdir sub && printf '/home/alice/x\n' > sub/README.md \
  && git add -A && git commit -qm sub ) >/dev/null 2>&1
for m in --head --all; do
  OUT="$( cd "$HREPO/sub" && "$SCRIPT" $m 2>"$WORK/herr.txt" )"; rc=$?
  expect "G1 ($m): from sub/, a leaking sub/README.md is reported, never judged by the clean root README.md" 1 "$rc"
  contains "sub/README.md:1: home-path" "$OUT" "G1 ($m): as a root-relative home-path finding for sub/README.md"
done
mkrepo h-sub-clean
( cd "$HREPO" && printf 'clean\n' > README.md && mkdir sub && printf 'also clean\n' > sub/README.md \
  && git add -A && git commit -qm sub ) >/dev/null 2>&1
for m in --head --all; do
  OUT="$( cd "$HREPO/sub" && "$SCRIPT" $m 2>"$WORK/herr.txt" )"; rc=$?
  expect "G2 ($m): a clean tree run from sub/ exits 0" 0 "$rc"
  [ -z "$OUT" ] && ok "G2 ($m): with no output" || bad "G2 ($m): with no output (got '$OUT')"
done
mkrepo h-root
( cd "$HREPO" && printf '/home/alice/x\n' > leak.md && mkdir sub && printf 'clean\n' > sub/README.md \
  && git add -A && git commit -qm root ) >/dev/null 2>&1
for m in --head --all; do
  OUT="$( cd "$HREPO/sub" && "$SCRIPT" $m 2>"$WORK/herr.txt" )"; rc=$?
  expect "G3 ($m): from sub/, a committed root leak is reported" 1 "$rc"
  contains "leak.md:1: home-path" "$OUT" "G3 ($m): named root-relative as leak.md"
  lacks "sub/README.md" "$OUT" "G3 ($m): and the clean sub/README.md is not named"
done
printf 'skip leak.md\n' > "$HREPO/sub/al"
OUT="$( cd "$HREPO/sub" && "$SCRIPT" --all --allow-file ./al 2>"$WORK/herr.txt" )"; rc=$?
expect "G4: a caller-relative --allow-file ./al from sub/ is read before the anchor (the skip holds, exit 0)" 0 "$rc"

echo "== --head fails closed, the way the other tree modes do (#208) =="
mkrepo h-notmp
hcommit leak.md '/home/alice/x\n'
OUT="$( cd "$HREPO" && TMPDIR="$WORK/does-not-exist" "$SCRIPT" --head </dev/null 2>"$WORK/herr.txt" )"; rc=$?
expect "mktemp failure refuses --head" 2 "$rc"
contains "cannot create a temp directory" "$(cat "$WORK/herr.txt")" "and says so"
mkrepo h-nowrite
( cd "$HREPO" && head -c 3000 /dev/zero | tr '\0' a > big.md && printf '\n/home/alice/x\n' >> big.md \
  && git add big.md && git commit -qm big ) >/dev/null 2>&1
( cd "$HREPO" && ulimit -f 1 && "$SCRIPT" --head </dev/null >"$WORK/wout.txt" 2>"$WORK/werr.txt"; echo $? > "$WORK/wrc.txt" ) 2>/dev/null
expect "a blob the scanner cannot write refuses --head" 2 "$(cat "$WORK/wrc.txt")"
contains "could not read big.md" "$(cat "$WORK/werr.txt")" "naming the file"
lacks "$WORK" "$(cat "$WORK/werr.txt")" "and never the temp path"
lacks "$ROOT" "$(cat "$WORK/werr.txt")" "nor the script's path"

SKILLMD="$ROOT/plugins/forge-kit-security/skills/leak-guard/SKILL.md"
# Prose pin (#384): SKILL.md says --head fetches lazily in a partial clone and that an unreachable
# remote exits 2. The mutant deletes the sentence in a scratch copy; the same pin must then fail.
pin_skill() { grep -q -- '`--head` is not refused in a partial clone' "$1" && grep -q 'fetches the missing ones lazily' "$1" && grep -q 'exits 2' "$1"; }
pin_skill "$SKILLMD" && ok "SKILL.md documents --head's lazy fetch in a partial clone" \
  || bad "SKILL.md documents --head's lazy fetch in a partial clone"
sed '/^`--head` is not refused in a partial clone/d' "$SKILLMD" > "$WORK/skill-mut.md"
if ! cmp -s "$WORK/skill-mut.md" "$SKILLMD"; then
  ok "mutant ledger (skill-sentence-deleted): the scratch copy differs from SKILL.md"
  pin_skill "$WORK/skill-mut.md" && bad "mutant: with the sentence deleted the prose pin still passes" \
    || ok "mutant: with the sentence deleted the prose pin fails"
else
  bad "mutant ledger (skill-sentence-deleted): the edit changed nothing"
fi
echo "== --head in a partial clone (#384) =="
# Not refused (unlike --history): git fetches the missing blobs lazily. A reachable promisor remote
# scans clean and fetches them; with lazy fetch off, which is what an unreachable remote looks like,
# the read fails and the scan exits 2 naming the file rather than reporting clean.
PCSRC="$WORK/pc-src"; rm -rf "$PCSRC"; mkdir -p "$PCSRC"
( cd "$PCSRC" && git init -q . && git config user.email t@t.invalid && git config user.name t \
  && git config uploadpack.allowFilter true && printf 'clean\n' > a.md && git add a.md \
  && git commit -qm a ) >/dev/null 2>&1
pc_clone() {  # pc_clone <name>: a blobless clone with the one blob missing; sets PCLONE
  PCLONE="$WORK/pc-$1"; rm -rf "$PCLONE"
  git clone -q --no-checkout --filter=blob:none "file://$PCSRC" "$PCLONE" >/dev/null 2>&1
}
pc_missing() { git -C "$PCLONE" rev-list --objects --missing=print --all 2>/dev/null | grep -c '^?'; }
pc_clone ok
expect "the blobless clone starts with one missing blob" 1 "$(pc_missing)"
( cd "$PCLONE" && "$SCRIPT" --head ) >/dev/null 2>&1; rc=$?
expect "--head in a partial clone with a reachable remote exits 0" 0 "$rc"
expect "and has fetched the missing blob lazily" 0 "$(pc_missing)"
pc_clone offline
# GIT_NO_LAZY_FETCH=1 stops git fetching a missing blob from the promisor remote (honoured by git
# 2.45.0 and by the 2.39.4 and later security releases that carry it, and by distro builds that
# backport it, whatever version string they report). On a git without it the lazy fetch from the
# file:// remote succeeds, the scan exits 0, and the exit-2 expectation below FAILS LOUDLY. That is
# the signal to use a newer git: never loosen the expectation to make an older git green.
OUT="$( cd "$PCLONE" && GIT_NO_LAZY_FETCH=1 "$SCRIPT" --head 2>&1 )"; rc=$?
expect "--head with lazy fetch unavailable exits 2" 2 "$rc"
contains "check-public-leaks: could not read a.md" "$OUT" "naming the file"

echo "== --head: the mutants, each applied (cmp -s) and each killed =="
# #414: the four kills a crash can satisfy are classified first. hm_kill <name> runs
# scripts/mutant-crash.sh on $HMUT against hm_live and, on a reason, prints
# `mutant <name> crashed (<reason>)` and returns 1, so the kill line never runs. Each case captures
# its status in rc on the line that runs the build, because hm_kill overwrites $?.
mkrepo hm-live
( CDPATH= cd -- "$HREPO" && git rm -q seed.md && printf 'clean\n' > a.md && git add a.md \
  && git commit -q --amend -m a ) >/dev/null 2>&1
HMLIVE="$HREPO"
# hm_live <build>: in a one-commit repository holding a clean a.md, --head exits 0 with empty stdout.
hm_live() { local o; o="$( CDPATH= cd -- "$HMLIVE" && "$1" --head )" || return 1; [ -z "$o" ]; }
hm_kill() {  # hm_kill <name>: 0 when $HMUT is live; else the crashed FAIL and 1
  local why; why=$(mutant_crash_reason_live "$HMUT" hm_live "$HMUT")
  [ -z "$why" ] && return 0
  bad "mutant $1 crashed ($why)"; return 1
}
hm_c2() {  # hm_c2 <name>: the C2 case (an unborn HEAD) on $HMUT, then its kill
  OUT="$( CDPATH= cd -- "$WORK/h-unborn" && "$HMUT" --head 2>&1 )"; rc=$?
  hm_kill "$1" || return 0
  lacks "HEAD not found" "$OUT" "mutant: without the unborn-HEAD refusal the C2 message is gone"
}
hm_c5() {  # hm_c5 <name>: the C5 case (--head with a path, over a committed leak) on $HMUT, then its kill
  mkrepo hm-paths; hcommit leak.md "$(printf '%s/alice/x' /home)\n"
  ( CDPATH= cd -- "$HREPO" && "$HMUT" --head leak.md ) >/dev/null 2>&1; rc=$?
  hm_kill "$1" || return 0
  [ "$rc" != 2 ] && ok "mutant: without the refusal --head with a path no longer exits 2 (C5 fails it)" \
    || bad "mutant: without the refusal --head with a path no longer exits 2"
}
head_mutant() {  # head_mutant <name> <sed script>: scratch copy in $HMUT; returns 1 when the edit changed nothing
  HMUT="$WORK/mutant-head-$1.sh"; sed "$2" "$SCRIPT" > "$HMUT"; chmod +x "$HMUT"
  if cmp -s "$HMUT" "$SCRIPT"; then bad "mutant ledger ($1): the edit changed nothing"; return 1; fi
  ok "mutant ledger ($1): the scratch copy differs from the scanner"
}
if head_mutant worktree-read 's|^    head)   {.*$|    head)   scanfile="$f" ;;|'; then
  mkrepo hm-masked; hcommit leak.md '/home/alice/x\n'; printf 'edited out\n' > "$HREPO/leak.md"
  ( cd "$HREPO" && "$HMUT" --head ) >/dev/null 2>&1
  expect "mutant: reading the worktree file instead of HEAD misses the masked leak (the masked case fails it)" 0 "$?"
fi
# The `HEAD:$f` (no `./`) mutant is retired (#401): the scan now runs from the root, where the two
# forms read the same blob, so it is equivalent. The anchor itself carries the mutants instead.
if head_mutant anchor-dropped '/^    \[ -n "\$top" \] && CDPATH= cd -- "\$top" || die/d'; then
  mkrepo hm-root
  ( cd "$HREPO" && printf '/home/alice/x\n' > leak.md && mkdir sub && printf 'clean\n' > sub/README.md \
    && git add -A && git commit -qm root ) >/dev/null 2>&1
  ( cd "$HREPO/sub" && "$HMUT" --all ) >/dev/null 2>&1
  expect "mutant: without the anchor a run from sub/ misses the root leak (G3 fails it)" 0 "$?"
fi
if head_mutant anchor-early 's|^ALLOW_FILE=""$|ALLOW_FILE=""; CDPATH= cd -- "$(git rev-parse --show-toplevel)"|'; then
  mkrepo hm-early
  ( cd "$HREPO" && printf '/home/alice/x\n' > leak.md && mkdir sub && printf 'clean\n' > sub/README.md \
    && git add -A && git commit -qm root ) >/dev/null 2>&1
  printf 'skip leak.md\n' > "$HREPO/sub/al"
  ( cd "$HREPO/sub" && "$HMUT" --all --allow-file ./al ) >/dev/null 2>&1; rc=$?
  [ "$rc" != 0 ] && ok "mutant: an anchor ahead of the option reads resolves ./ against the root (G4 fails it, rc=$rc)" \
    || bad "mutant: an anchor ahead of the option reads resolves ./ against the root"
fi
if head_mutant no-unborn-check 's|^        \|\| die "HEAD not found: no commits yet.*$|        \|\| true|'; then
  hm_c2 no-unborn-check
fi
if head_mutant read-error-swallowed '/^    head)/s/|| die "could not read \$f"/|| true/'; then
  pc_clone offline-mut
  OUT="$( cd "$PCLONE" && GIT_NO_LAZY_FETCH=1 "$HMUT" --head 2>&1 )"; rc=$?
  hm_kill read-error-swallowed && { [ "$rc" != 2 ] && ok "mutant: without the read failure a missing blob no longer exits 2 (the lazy-fetch case fails it)" \
    || bad "mutant: without the read failure a missing blob no longer exits 2"; }
fi
if head_mutant no-precheck 's|^      git ls-tree -r -z HEAD >/dev/null 2>&1 .*$|      :|'; then
  ( cd "$HREPO" && PATH="$SHIM:$PATH" "$HMUT" --head ) >/dev/null 2>&1
  expect "mutant: without the ls-tree pre-check a failing listing reads as clean (C6 fails it)" 0 "$?"
fi
if head_mutant no-paths-refusal 's|^\[ "\$MODE" != head \].*$|:|'; then
  hm_c5 no-paths-refusal
fi
if head_mutant gitlink-admitted 's/100644|100755|120000/100644|100755|120000|160000/'; then
  mkrepo hm-gitlink
  ( cd "$HREPO" && git update-index --add --cacheinfo 160000,1111111111111111111111111111111111111111,sub \
    && git commit -qm gitlink ) >/dev/null 2>&1
  ( cd "$HREPO" && "$SCRIPT" --head ) >/dev/null 2>&1
  expect "(the real scanner skips an absent-commit gitlink)" 0 "$?"
  ( cd "$HREPO" && "$HMUT" --head ) >/dev/null 2>&1; rc=$?
  hm_kill gitlink-admitted && expect "mutant: admitting 160000 makes a gitlink a refusal (the gitlink case fails it)" 2 "$rc"
fi
# Crash control (#414): an exit 127 scanner prints no `HEAD not found`, the C2 kill's evidence.
# head_mutant and hm_c2 run in $( ), so this adds one row, and the capture is not echoed.
cap=$(head_mutant crash-control '1a\
exit 127' && hm_c2 crash-control)
crash_ok=1
cmp -s "$WORK/mutant-head-crash-control.sh" "$SCRIPT" && crash_ok=0
case "$cap" in *"C2 message is gone"*) crash_ok=0 ;; *"FAIL: mutant crash-control crashed (the liveness run failed)"*) ;; *) crash_ok=0 ;; esac
[ "$crash_ok" = 1 ] && ok "crash control: hm_kill reports a crashing scanner as crashed, never as a kill" \
  || bad "crash control: hm_kill credited or missed a crashing scanner"
# Survivor control (#414): a plain copy of the scanner is live and still refuses --head with a path
# (exit 2), so the C5 kill, which reads the case's own rc and never hm_kill's 0, must not credit it.
cap=$(HMUT="$WORK/mutant-head-survivor.sh"; cp "$SCRIPT" "$HMUT"; hm_c5 survivor-control)
surv_ok=1
cmp -s "$WORK/mutant-head-survivor.sh" "$SCRIPT" || surv_ok=0
case "$cap" in *"ok: mutant: without the refusal"*) surv_ok=0 ;; *"FAIL: mutant: without the refusal --head with a path no longer exits 2"*) ;; *) surv_ok=0 ;; esac
[ "$surv_ok" = 1 ] && ok "survivor control: a live build that still exits 2 is not credited on no-paths-refusal" \
  || bad "survivor control: a live build that still exits 2 was credited on no-paths-refusal"

echo "== --help does not go stale when the header is edited =="
# It printed a hardcoded line range, so growing the header by seven lines truncated the output
# mid-sentence and dropped the usage synopsis entirely. A help text that silently rots is worse
# than none, because it reads as current.
for asset in "$SCRIPT" "$ROOT/plugins/forge-kit-security/skills/leak-guard/assets/check-private-leaks.sh"; do
  a="$(basename "$asset")"
  h="$("$asset" --help 2>&1)"
  contains "$a [--staged" "$h" "$a --help shows its usage synopsis"
  contains "Exit 0 clean" "$h" "$a --help shows its exit-code contract"
  grep -q "sed -n '[0-9]*,[0-9]*p'" "$asset" \
    && bad "$a --help does not print a hardcoded line range" \
    || ok "$a --help does not print a hardcoded line range"
  lacks "leak-lib-version" "$h" "$a --help does not print the library's marker (#206)"
  lacks "$(sed -n '4s/^# //p' "$LIB")" "$h" "$a --help does not print the library's description"
done
h="$("$SCRIPT" --help 2>&1)"; hrc=$?
# #447: the #259 maintainer note sits below the header, so --help opens with what the script does.
first447=$(printf '%s\n' "$h" | awk 'NF{print; exit}')
case "$first447" in "The public half of the leak guard"*) ok "check-public-leaks.sh --help opens with the purpose line (#447)" ;; *) bad "check-public-leaks.sh --help opens with the purpose line (#447) (got '$first447')" ;; esac
expect "check-public-leaks.sh --help exits 0 (#447)" 0 "$hrc"
grep -q 'NO .awk -v. IN THIS FILE' <<< "$h" \
  && bad "check-public-leaks.sh --help does not print the #259 maintainer note (#447)" \
  || ok "check-public-leaks.sh --help does not print the #259 maintainer note (#447)"
hb447=$(awk 'NR>1 && /^$/{print NR; exit}' "$SCRIPT"); nl447=$(grep -n -m1 'NO .awk -v. IN THIS FILE' "$SCRIPT" | cut -d: -f1)
expect "check-public-leaks.sh the #259 note stays in the source once, below the header (#447)" "1 below" \
  "$(grep -c 'NO .awk -v. IN THIS FILE' "$SCRIPT") $([ "${nl447:-0}" -gt "${hb447:-0}" ] && echo below || echo above)"
# The reach sentence #198 added is each scanner's own statement about itself, so it is pinned by
# that scanner's suite rather than by the generic loop above (#199). The needle is the shared core
# both headers print on one --help line; the reason after it is prose and may be reworded.
contains 'pass `grep -a` over a `git cat-file --batch` stream' "$("$SCRIPT" --help 2>&1)" \
  "check-public-leaks.sh --help states the grep -a rule for scanning the store by hand"
# The history limit is the one most likely to matter (#185) and was pinned nowhere until #200. Two
# needles, each occurring exactly once in this scanner's --help: the limit and the pointer past it.
# `gitleaks` itself is named twice there, so it is not the needle.
h="$("$SCRIPT" --help 2>&1)"
# #191 replaced the "never looks at history" limit with the opt-in mode; these pin what the header
# now claims: the tree modes still never look, --history reads the publishable history, and it is
# never a hook.
contains 'tree modes never look at history' "$h" "check-public-leaks.sh --help states that the tree modes never look at history"
contains 'reads the publishable history' "$h" "check-public-leaks.sh --help states what --history reads"
contains 'never wired into a hook' "$h" "check-public-leaks.sh --help states that --history is never a hook"


echo "== rule C is linear in the line length, in both modes and both locales (#211) =="
# The defect: unanchored, rule C's local part can start at every position of a long word-class run
# and grep leaves its DFA to retry each one (64 KB then one address: 105 s). Two halves fix it, the
# anchor and LC_ALL=C on the tree grep, and judge()'s split is a third quadratic in bash. Each half
# has a mutant here, and the ledger pair beside it (the scanner carries the construct, the mutant
# does not) is what kills it (#417: the mutants are no longer timed).
# MUTANTS (2026-09-16, #211): the anchor removed from RE_MAIL; LC_ALL=C removed from the tree grep;
# the IFS=@ read split replaced by ${addr#*@}. All three were quadratic when run. The bound the
# real-scanner rows use is this suite's own helper, never GNU `timeout`, which stock macOS does
# not ship.
bounded() {  # bounded <secs> <cmd...>: cmd in its own process group; 124 if the bound kills it
  # The bound kills with SIGALRM and only status 142 (128 + 14) reads as 124, so a command that dies
  # of any OTHER signal keeps its own status (143 TERM, 138 USR1, 137 KILL; Linux numbering): a
  # crash must not masquerade as "killed at the bound" (#315). A bound kill and a self-SIGTERM both arrive as raw
  # 143 (measured on bash 5.2.21), so mapping 143 would not discriminate; SIGALRM does, with no
  # state and no bash-4 feature (bash 3.2 behaviour is unmeasured). RESIDUAL: a command that dies
  # of its own SIGALRM also reads 124.
  # ESCALATION (#402): a command that ignores or takes over SIGALRM (trap "" ALRM, its own alarm())
  # would run past the bound and hang the suite with no tally, so the watcher follows ALRM with
  # SIGKILL after a 3 s grace; such a survivor reads 137, which fails its row loudly. Once the
  # command exits, `kill -KILL -- -"$w"` takes the watcher's group, its grace sleep included, so
  # the escalation can never reach a recycled group. That kill is KILL, not TERM (#605): a plain
  # TERM missed about 1 early return in 370 and the watcher then lived out its whole bound. The
  # cause is a hypothesis, not established: the TERM lands in the watcher's freshly forked child
  # before it execs `sleep`, is taken by bash's handler there and is lost at the exec; a signal
  # that cannot be caught cannot be lost that way. The watcher's group holds only sleeps, so KILL
  # skips no cleanup. RESIDUALS: nothing can trap SIGKILL, so the grace is the
  # only extra wall time; KILL skips the command's EXIT trap (test-check-contributor-docs.sh keeps
  # its own TERM-based copy for that reason, #261); and a command that forks a child into ANOTHER
  # process group escapes both signals, as it always did.
  local secs="$1"; shift
  ( set -m
    "$@" & pid=$!
    ( sleep "$secs"; kill -s ALRM -- -"$pid" 2>/dev/null; sleep 3; kill -s KILL -- -"$pid" 2>/dev/null ) >/dev/null 2>&1 & w=$!
    set +m
    wait "$pid" 2>/dev/null; rc=$?
    kill -KILL -- -"$w" 2>/dev/null
    [ "$rc" -eq 142 ] && rc=124; exit "$rc" )
}
# The watcher is spawned while set -m is still on, so it is its own group and the kill reaches its
# sleep, and its stdio is detached so that sleep cannot hold a capture pipe open: written the naive
# way, OUT="$(bounded 10 ...)" blocks for the whole bound even when the command returns at once.
# COPIES (#261): this helper is defined three times. Here is the original; scripts/test-forge-lib.sh
# carries the same body and the same notes; scripts/test-check-contributor-docs.sh is deliberately
# divergent (plain TERM at the bound, no KILL escalation, an INT/TERM trap, every status >= 128
# read as 124), though its early-return watcher kill is KILL like this one's (#605). A change to the signals, the watcher or these notes in one copy means checking the
# other two. NO LOCKSTEP GUARD AND NO SHARED HELPER, weighed in #261: the two matching bodies were
# identical once comments are stripped when it was weighed, so a guard would have found nothing; a guard compares code
# and cannot protect these notes, which are what failed to travel; a guard would need an exception
# for the divergent copy on day one, and a shared helper would force that copy into a flag
# (scripts/guard-lib.sh shares only where consumers could never legitimately differ). A review
# that proposes either is re-litigating #261.
# #417: no row below judges a MUTANT by wall time. The former timed-mutant rows told a
# quadratic mutant from the linear scanner by a fixed bound sized against one runner's speed: a
# fast CI runner finished #217's home-arm cut mutant in 16 s under a 20 s bound and Validate failed
# on main (run 37595575207). Every one of them had a structural twin that already kills the same
# mutant, so the timing row added nothing the twin lacks and is gone, with its accept predicate (the
# only caller) and the #415 rows that pinned it. The twin is the ledger pair beside each mutant: the
# scanner carries the exact construct the mutant removes, the mutant does not. A whole-suite run
# against each mutant on 2026-10-08 (scanner replaced by the mutant) failed that scanner-side row by
# name, apart from the real-scanner timing rows. The rows that still time the REAL scanner (bounded
# N, expect exit 1) can fail only on a runner too slow for the bound, never on one too fast. A new
# quadratic-mutant case gets a ledger pair, never a timed kill: that was decided once (#417) and a
# review that proposes the timed kill again is re-litigating it. The private suite has no timing
# row of this shape, so it needed no change.
echo "== #315: bounded() maps only its own SIGALRM kill to 124 =="
bounded 1 sleep 30 >/dev/null 2>&1
expect "bounded: a command that outlives the bound reads 124" 124 "$?"
bounded 10 sh -c 'exit 3' >/dev/null 2>&1
expect "bounded: a normal exit keeps its status (3)" 3 "$?"
bounded 10 true >/dev/null 2>&1
expect "bounded: a command that succeeds reads 0" 0 "$?"
bounded 10 sh -c 'kill -USR1 $$' >/dev/null 2>&1; rc=$?
expect "bounded: a self-SIGUSR1 keeps 128 + USR1, not 124" $((128 + $(kill -l USR1))) "$rc"
bounded 10 sh -c 'kill -KILL $$' >/dev/null 2>&1; rc=$?
expect "bounded: a self-SIGKILL keeps 128 + KILL, not 124" $((128 + $(kill -l KILL))) "$rc"
bounded 10 sh -c 'kill -TERM $$' >/dev/null 2>&1; rc=$?
expect "bounded: a self-SIGTERM keeps 128 + TERM, not 124 (the watcher did not fire)" $((128 + $(kill -l TERM))) "$rc"
bounded 10 sh -c 'kill -ALRM $$' >/dev/null 2>&1
expect "bounded: the residual, a command's own SIGALRM reads 124 (recorded above, pinned here)" 124 "$?"
T315="$(date +%s)"; OUT="$(bounded 5 true)"; rc=$?; T315="$(( $(date +%s) - T315 ))"
expect "bounded: a command that returns at once is captured with status 0" 0 "$rc"
[ "$T315" -lt 5 ] && ok "and the capture returns well inside the 5 s bound (${T315} s)" || bad "capture blocked for the bound (${T315} s)"

# #402: the escalation, and the watcher is gone after an early return. Each row has its mutant here,
# built from `declare -f bounded` (bash's own reformatting, so the anchors are bash's, not this
# file's): the KILL escalation removed, the watcher kill removed, and the watcher spawned after
# `set +m` (not its own group, so the kill misses it). The stdio detach alone is not a mutant: the
# watcher kill already ends the capture, so removing only the detach is equivalent (#315 measured
# 0 s), and the prompt-capture row above pins only the both-safeguards-removed form.
# MUTANTS (2026-10-01, #402; re-run for #411): all three killed; the escalation mutant costs about 8 s.
# #411: the watchers are found by their exact `sleep <secs>` text, so every copy of this suite used to
# count and kill every other copy's (a shared literal 47): under 4 parallel copies a mutant row
# failed in 8 runs of 12. B402 is this run's own duration: its PID, which no other live process
# shares, at a fixed 8 digits (10000000 + up to a pid_max of 4194304), so no copy's is a prefix of
# another's.
B402=$(( 10000000 + $$ ))
stray_sleeps() { ps -A -o args= 2>/dev/null | grep -cx "sleep $1"; }
kill_stray() { local p; for p in $(ps -A -o pid=,args= 2>/dev/null | awk -v a="sleep $1" '{ p = $1; sub(/^[ \t]*[0-9]+[ \t]+/, ""); if ($0 == a) print p }'); do kill "$p" 2>/dev/null; done; }
bmut() {  # bmut <name> <awk program over declare -f bounded>: defines <name> as a mutated bounded
  local src; src="$(declare -f bounded | awk "$2")"
  [ "$src" != "$(declare -f bounded)" ] || { echo "bmut: $1 did not apply" >&2; return 1; }
  eval "$(printf '%s\n' "$src" | sed "1s/^bounded /$1 /")"
}
T402="$(date +%s)"; bounded 1 bash -c 'trap "" ALRM; sleep 8' >/dev/null 2>&1; rc=$?; T402="$(( $(date +%s) - T402 ))"
expect "bounded: a command that ignores SIGALRM is escalated to SIGKILL and reads 137 (#402)" 137 "$rc"
[ "$T402" -le 10 ] && ok "and it is stopped within the bound plus the 3 s grace (${T402} s) (#402)" || bad "the SIGALRM-ignoring command ran ${T402} s, past the bound plus grace (#402)"
# #605: a watcher that escapes the early-return kill never goes, so no wait (#402's fixed 1 s,
# #417's 10 s poll) can fix this row, and one call rarely shows an escape that a plain TERM let
# through about once in 370. The row makes 300 calls and reads the survivors at once and 2 s later.
# kill_group removes a survivor by its whole process group: a plain kill of its sleep lets a
# TERM-immune watcher subshell resume and signal the command's old group.
kill_group() { local p g; for p in $(ps -A -o pid=,args= 2>/dev/null | awk -v a="sleep $1" '{ p = $1; sub(/^[ \t]*[0-9]+[ \t]+/, ""); if ($0 == a) print p }'); do g=$(ps -o pgid= -p "$p" 2>/dev/null | tr -d ' '); [ -n "$g" ] && kill -KILL -- -"$g" 2>/dev/null; done; }
for _ in $(seq 300); do bounded "$B402" true >/dev/null 2>&1; done
s="$(stray_sleeps "$B402")"; sleep 2
expect "bounded: no watcher survives an early return (#402)" 0 "$s"
expect "and none is left 2 s later (#605)" 0 "$(stray_sleeps "$B402")"
kill_group "$B402"
# #605, deterministic: a watcher that ignores TERM stands in for one that lost it.
# The twin's watcher creates $RDY605 once its TERM trap is set, and the command (wait_ready)
# returns only then, so the early-return kill never reaches a watcher still without its trap
# (CodeRabbit on #610). sleeps_gone polls up to 5 s, because a KILL is delivered asynchronously.
RDY605="$WORK/rdy605"
wait_ready() { local _; for _ in $(seq 100); do [ -e "$RDY605" ] && return 0; sleep 0.05; done; return 1; }
sleeps_gone() { local _; for _ in $(seq 50); do [ "$(stray_sleeps "$1")" = 0 ] && return 0; sleep 0.1; done; return 1; }
if bmut b_termimm '{ sub(/\( sleep "\$secs";/, "( trap \"\" TERM; : > \"$RDY605\"; sleep \"$secs\";") } 1'; then
  rm -f "$RDY605"; b_termimm "$B402" wait_ready >/dev/null 2>&1; sleep 2
  expect "bounded: the early-return kill ends a watcher that ignores TERM (#605)" 0 "$(stray_sleeps "$B402")"
  kill_group "$B402"
  if bmut b_termcatch "$(printf '%s' '{ sub(/\( sleep "\$secs";/, "( trap \"\" TERM; : > \"$RDY605\"; sleep \"$secs\";") } /^ *kill -KILL -- -"\$w" 2> \/dev\/null;$/ { sub(/-KILL /, "") } 1')"; then
    rm -f "$RDY605"; b_termcatch "$B402" wait_ready >/dev/null 2>&1; sleep 2; s="$(stray_sleeps "$B402")"; kill_group "$B402"
    [ "$s" -ge 1 ] && ok "mutant: with a catchable early-return kill the TERM-immune watcher survives (#605)" || bad "mutant: the catchable-kill twin left no watcher (#605)"
    sleeps_gone "$B402" && ok "and kill_group removes it by its process group (#605)" || bad "kill_group left the TERM-immune watcher alive (#605)"
  else
    bad "#605: the catchable-kill twin did not apply"
  fi
else
  bad "#605: the TERM-immune twin did not apply"
fi
# #414: the escalation kill (rc not 137) is met by a b_noesc that fails before its command, so
# b_kill classifies b_noesc first. The case sends its stderr to /dev/null and leaves no log, so the
# classification is mutant_crash_reason_live on a build file written from `declare -f b_noesc`.
# b_live: the build bounds a plain command, 124 at the bound and 0 on a quick exit, with no stderr.
b_live() {
  local e r
  e="$(b_noesc 1 sleep 5 2>&1 >/dev/null)"; r=$?; printf '%s' "$e" >&2
  [ "$r" = 124 ] && [ -z "$e" ] || return 1
  e="$(b_noesc 5 true 2>&1 >/dev/null)"; r=$?; printf '%s' "$e" >&2
  [ "$r" = 0 ] && [ -z "$e" ]
}
b_kill() {  # b_kill <name>: the escalation case on b_noesc, classified, then its kill
  local rc why bf="$WORK/b-kill-$1.sh"
  b_noesc 1 bash -c 'trap "" ALRM; sleep 8' >/dev/null 2>&1; rc=$?
  declare -f b_noesc > "$bf"
  why=$(mutant_crash_reason_live "$bf" b_live); rm -f "$bf"
  if [ -n "$why" ]; then bad "mutant $1 crashed ($why)"; return; fi
  [ "$rc" != 137 ] && ok "mutant: without the KILL escalation the SIGALRM-ignoring command is not stopped (rc $rc) (#402)" || bad "mutant: the escalation mutant still read 137 (#402)"
}
if bmut b_noesc '{ sub(/kill -s KILL -- -"\$pid" 2> \/dev\/null/, "true") } 1' && bmut b_nowkill '!/^ *kill -KILL -- -"\$w" 2> \/dev\/null;$/' \
   && bmut b_late 'index($0, "set +m;") { next } { print } index($0, "& pid=$!;") { print "    set +m;" }'; then
  b_kill b_noesc
  b_nowkill "$B402" true >/dev/null 2>&1; sleep 1; s="$(stray_sleeps "$B402")"; kill_stray "$B402"
  [ "$s" -ge 1 ] && ok "mutant: without the watcher kill a watcher survives the early return (#402)" || bad "mutant: the watcher-kill mutant left no watcher (#402)"
  b_late "$B402" true >/dev/null 2>&1; sleep 1; s="$(stray_sleeps "$B402")"; kill_stray "$B402"
  [ "$s" -ge 1 ] && ok "mutant: a watcher spawned after set +m survives the early return (#402)" || bad "mutant: the late-spawn mutant left no watcher (#402)"
else
  bad "#402: a bounded() mutant did not apply"
fi
# Crash control (#414): a b_noesc whose first statement fails returns 127 before its command, which
# the != 137 kill would credit. bmut and b_kill run in $( ), so this adds one row, the redefined
# b_noesc stays in the subshell, and the capture is not echoed.
B402_CRASH='NR == 2 { print; print "    boom360;"; print "    return 127;"; next } 1'
crash_ok=1
cmp -s <(declare -f bounded | awk "$B402_CRASH") <(declare -f bounded) && crash_ok=0
cap=$(bmut b_noesc "$B402_CRASH" && b_kill crash-control-402)
case "$cap" in *"is not stopped"*) crash_ok=0 ;; *"FAIL: mutant crash-control-402 crashed ("*) ;; *) crash_ok=0 ;; esac
[ "$crash_ok" = 1 ] && ok "crash control: b_kill reports a crashing bounded() as crashed, never as a kill" \
  || bad "crash control: b_kill credited or missed a crashing bounded()"
# #411: another run's watcher is neither counted nor killed. `${B402}.5` stands in for it: a
# duration no copy can have. The pauses let a just-signalled process exit before `kill -0` asks.
sleep "${B402}.5" & fpid=$!; sleep 1
s="$(stray_sleeps "$B402")"; kill_stray "$B402"; sleep 1
if [ "$s" = 0 ] && kill -0 "$fpid" 2>/dev/null; then ok "#411: another run's watcher is neither counted nor killed"
else bad "#411: a foreign sleep was counted ($s) or killed by kill_stray"; fi
kill_prefix() { local p; for p in $(ps -A -o pid=,args= 2>/dev/null | awk -v a="sleep $1" '{ p = $1; sub(/^[ \t]*[0-9]+[ \t]+/, ""); if (index($0, a) == 1) print p }'); do kill "$p" 2>/dev/null; done; }
kill_prefix "$B402"; sleep 1
if kill -0 "$fpid" 2>/dev/null; then bad "#411: mutant: a prefix-matching kill_stray left the foreign sleep alive"; kill "$fpid" 2>/dev/null
else ok "#411: mutant: a prefix-matching kill_stray kills the foreign sleep, so the row above fails on it"; fi
wait "$fpid" 2>/dev/null
LONG="$WORK/long-spaced.md"; { head -c 1048576 /dev/zero | tr '\0' a; printf ' alice@corp.io\n'; } > "$LONG"
GLUED="$WORK/long-glued.md"; { head -c 262144 /dev/zero | tr '\0' a; printf '@corp.io\n'; } > "$GLUED"
# 1 MB spaced, 256 KB glued: the glued shape is the one that reaches bash, and at 1 MB the FIXED
# scanner needs 5.1 s of a 10 s bound on bash 3.2.57, which is a flake waiting to happen; at
# 256 KB it is 1.3 s and the unfixed split still needs 48 s.
OUT="$(bounded 10 "$SCRIPT" --all "$LONG" 2>/dev/null)"; rc=$?
expect "a 1 MB token followed by an address is reported within the bound (--all)" 1 "$rc"
contains "email: alice@corp.io" "$OUT" "and the address is the evidence"
OUT="$(bounded 10 "$SCRIPT" --all "$GLUED" 2>/dev/null)"; rc=$?
expect "a 256 KB match is split within the bound (--all)" 1 "$rc"
contains "email: a" "$OUT" "and reported"

mkrepo longtoken
cp "$LONG" "$HREPO/long.md"; cp "$GLUED" "$HREPO/glued.md"
( cd "$HREPO" && git add long.md glued.md && git commit -qm long ) >/dev/null 2>&1
OUT="$( cd "$HREPO" && bounded 10 "$SCRIPT" --history --show-evidence 2>/dev/null )"; rc=$?
expect "both shapes are reported within the bound (--history)" 1 "$rc"
contains "long.md@" "$OUT" "the spaced one at its path"
contains ":1: email: alice@corp.io" "$OUT" "on line 1"
contains "glued.md@" "$OUT" "the glued one too"

MUTA="$WORK/mutant-unanchored.sh"
sed "s/^RE_MAIL='(^|\[^A-Za-z0-9._%+-\])/RE_MAIL='/" "$SCRIPT" > "$MUTA"; chmod +x "$MUTA"
# -F, not a BRE: ugrep reads the pattern as an ERE and would report the anchor absent from the
# file that carries it, passing a mutant identical to the scanner.
grep -qF "RE_MAIL='(^|" "$SCRIPT" && ok "the scanner carries the anchor the mutant removes" || bad "the scanner carries the anchor the mutant removes"
grep -qF "RE_MAIL='(^|" "$MUTA" && bad "the mutant no longer carries it" || ok "the mutant no longer carries it"
# #417: killed by the ledger pair above (the scanner carries the RE_MAIL anchor, the mutant does not).

MUTS="$WORK/mutant-split.sh"
sed 's/IFS=@ read -r local_part domain <<< "$addr"/local_part="${addr%%@*}"; domain="${addr#*@}"/' "$SCRIPT" > "$MUTS"; chmod +x "$MUTS"
expect "the scanner splits the address with IFS=@ read" 1 "$(grep -c 'IFS=@ read -r local_part domain' "$SCRIPT")"
expect "the split mutant uses the quadratic expansion instead" 0 "$(grep -c 'IFS=@ read -r local_part domain' "$MUTS")"
# #417: killed by the ledger pair above (the IFS=@ read split is in the scanner, not in the mutant).

# The locale mutant's ledger pair needs no locale (#417), so it runs on every machine, a slim
# container included. It used to sit inside the UTF-8 gate beside its timing row.
MUTL="$WORK/mutant-locale.sh"
sed 's/done < <(LC_ALL=C grep -onE/done < <(grep -onE/' "$SCRIPT" > "$MUTL"; chmod +x "$MUTL"
expect "the scanner pins the tree-mode grep to the C locale" 1 "$(grep -c 'LC_ALL=C grep -onE' "$SCRIPT")"
expect "the locale mutant drops the pin" 0 "$(grep -c 'LC_ALL=C grep -onE' "$MUTL")"
# #417: killed by the ledger pair above (the LC_ALL=C pin is in the scanner, not in the mutant).
# Two different locales are needed, and conflating them skipped half of this for no reason (review
# round 1). The unpinned scanner is slow under ANY UTF-8 locale, C.utf8 included (25 s there against
# 0.098 s pinned), so a slim container still runs the pinned-run row below. The accented-class case needs a
# TERRITORY locale, because C.utf8 does not admit the accented classes either and so cannot tell
# the pin from its absence.
ANYUTF8="$(locale -a 2>/dev/null | grep -i 'utf' | head -1)"
UTF8="$(locale -a 2>/dev/null | grep -i '^[a-z][a-z]_.*utf' | head -1)"
if [ -n "$ANYUTF8" ]; then
  OUT="$(LC_ALL="$ANYUTF8" bounded 10 "$SCRIPT" --all "$LONG" 2>/dev/null)"; rc=$?
  expect "with the pin the same run is reported within the bound" 1 "$rc"
else
  ok "(skipped, no UTF-8 locale on this machine) the pinned run under a UTF-8 locale"
fi

# --- #416: the redaction keeps two WHOLE characters in every locale --------------------------------
# `${#n}` and `${n:0:2}` followed the caller's locale: under C the two kept units were two BYTES, so
# a multibyte home segment printed half a character. redact() now counts UTF-8 lead bytes with the
# locale pinned and cuts at a lead byte, so C and a UTF-8 locale print the same string. The private
# half carries the same fix and the same parity row (maintainer pick 2026-10-08).
echo "== #416: redaction cuts at a character, in every locale =="
CJK3=$'\xe6\x97\xa5\xe6\x9c\xac\xe8\xaa\x9e'; CJKSTAR=$'\xe6\x97\xa5\xe6\x9c\xac*'
locs416="C"; [ -n "$ANYUTF8" ] && locs416="C $ANYUTF8 LANG:$ANYUTF8"
mkrepo cjk416
hcommit c.md '/home/\346\227\245\346\234\254\350\252\236/x\n~/\346\227\245\346\234\254\350\252\236/y\n'
# row416 <script> <locale> [repo] -> the two evidence strings, one per line, as `rc|home-path|home-root`
# (repo defaults to $HREPO, the last mkrepo)
row416() {
  local out rc HREPO="${3:-$HREPO}"
  # `LANG:<loc>` runs with LC_ALL UNSET and the locale in LANG, where redact's `local LC_ALL=C` is
  # not exported to tr, so only tr's own pin holds the byte semantics.
  case "$2" in
    LANG:*) out="$( cd "$HREPO" && env -u LC_ALL LANG="${2#LANG:}" "$1" --history 2>/dev/null )"; rc=$? ;;
    *)      out="$( cd "$HREPO" && LC_ALL=$2 "$1" --history 2>/dev/null )"; rc=$? ;;
  esac
  echo "$rc|$(printf '%s\n' "$out" | sed -n 's/.*:1: home-path: //p')|$(printf '%s\n' "$out" | sed -n 's/.*:2: home-root: //p')"
}
for L in $locs416; do
  expect "a 3-character home segment is cut after two characters under $L" "1|/home/$CJKSTAR/|~/$CJKSTAR/" "$(row416 "$SCRIPT" "$L")"
done
mkrepo jose416
hcommit j.md '/home/jos\303\251/x\n'
for L in $locs416; do
  expect "a 4-character accented segment keeps two characters and masks two under $L" "1|/home/jo**/|" "$(row416 "$SCRIPT" "$L")"
done
mkrepo yy416
hcommit y.md '/home/\303\277\303\277\303\277a/x\n'
for L in $locs416; do   # 0xBF is the top of the continuation range: a boundary edit must change this row
  expect "a segment of 0xBF bytes keeps two characters and masks two under $L" "1|/home/"$'\xc3\xbf\xc3\xbf'"**/|" "$(row416 "$SCRIPT" "$L")"
done
mkrepo emo416
hcommit e.md '/home/\360\237\230\200\360\237\230\200\360\237\230\200x/x\n'
EMO416=$'\xf0\x9f\x98\x80'
for L in $locs416; do   # 0x80 is the bottom of the continuation range (review r2)
  expect "a segment of 4-byte characters keeps two characters and masks two under $L" "1|/home/$EMO416$EMO416**/|" "$(row416 "$SCRIPT" "$L")"
done
# Malformed names (#439): the awk redact in the private --history path is the reference, and the
# bash redact must print what it prints. A leading continuation byte is kept without counting a
# character; a run of any length is kept whole (the old three-byte cap swallowed a real character).
mkrepo lead416
hcommit l.md '/home/\200abc/x\n'
for L in $locs416; do
  expect "a leading continuation byte is kept without counting a character under $L" "1|/home/"$'\x80'"ab*/|" "$(row416 "$SCRIPT" "$L")"
done
mkrepo lead2416
hcommit l.md '/home/\200\200abcd/x\n'
for L in $locs416; do
  expect "two leading continuation bytes are kept and two characters follow under $L" "1|/home/"$'\x80\x80'"ab**/|" "$(row416 "$SCRIPT" "$L")"
done
mkrepo run416
hcommit r.md '/home/a\200\200\200\200\200bcd/x\n'
for L in $locs416; do   # five continuation bytes: the fourth must not turn into a lead byte
  expect "a run of five continuation bytes is kept whole and the next character survives under $L" "1|/home/a"$'\x80\x80\x80\x80\x80'"b**/|" "$(row416 "$SCRIPT" "$L")"
done
mkrepo cjk416
hcommit c.md '/home/\346\227\245\346\234\254\350\252\236/x\n~/\346\227\245\346\234\254\350\252\236/y\n'
if command -v iconv >/dev/null 2>&1; then
  for L in $locs416; do
    case "$L" in LANG:*) continue ;; esac
    ( cd "$HREPO" && LC_ALL=$L "$SCRIPT" --history > "$WORK/o416" 2>&1 )
    iconv -f UTF-8 -t UTF-8 < "$WORK/o416" >/dev/null 2>&1
    expect "the report is valid UTF-8 under $L (no split sequence)" 0 "$?"
  done
fi
# Every row above, on its own repo: row416 reads one repo, so the signature names each (#439).
sig416() {
  local L s="" r
  for L in $locs416; do
    for r in cjk416 jose416 yy416 emo416 lead416 lead2416 run416; do s="$s $(row416 "$1" "$L" "$WORK/hist-$r")"; done
  done
  printf '%s' "$s"
}
GOOD416="$(sig416 "$SCRIPT")"
# The tr pin has no row on a GNU tr, which is bytewise in every locale, so its mutant runs behind a
# stub tr that, like a multibyte-aware one, rejects the byte range unless LC_ALL=C. The redact pin
# changes output on malformed names under a UTF-8 caller (#439), so it has a behavioural mutant.
SHIM416="$WORK/shim416"; mkdir -p "$SHIM416"
printf '%s\n' '#!/bin/sh' "case \"\$*\" in *'\\200-\\277'*) [ \"\${LC_ALL:-}\" = C ] || { echo 'tr: Illegal byte sequence' >&2; exit 1; } ;; esac" "exec $(command -v tr) \"\$@\"" > "$SHIM416/tr"
chmod +x "$SHIM416/tr"
cp "$SCRIPT" "$WORK/lone/m416-good.sh"
expect "the pinned scanner gives the same rows behind the rejecting tr (control)" "$GOOD416" "$(PATH="$SHIM416:$PATH" sig416 "$WORK/lone/m416-good.sh")"
m416() {  # m416 <name> <what it undoes> <sed script> [PATH prefix]: a scratch copy beside the library, killed by a changed row
  local f="$WORK/lone/m416-$1.sh" sig
  sed "$3" "$SCRIPT" > "$f"; chmod +x "$f"
  if cmp -s "$SCRIPT" "$f"; then bad "mutant ledger (#416, $1): the edit changed nothing"; return; fi
  ok "mutant ledger (#416, $1): the scratch copy differs from the scanner"
  sig="$(PATH="${4:+$4:}$PATH" sig416 "$f")"
  case "$sig" in *" 127|"*|*" 126|"*) bad "mutant (#416, $1): the copy did not run ($sig)"; return ;; esac
  if [ "$sig" != "$GOOD416" ]; then ok "mutant (#416, $1): $2 changes a row"; else bad "mutant (#416, $1): $2 survives every row"; fi
}
# The redact mutants edit the regex lines, the way the function now reads (#439).
m416 cut "keeping two bytes" 's|printf .%s%s. "\$p" |printf "%s%s" "${p:0:2}" |'
m416 mask "counting the mask in bytes" 's|k=\$(( CHARS - 2 ))|k=$(( ${#n} - 2 ))|'
if [ -n "$ANYUTF8" ]; then
  m416 tr-pin "an unpinned tr" 's/| LC_ALL=C tr -d/| tr -d/' "$SHIM416"
else
  ok "(skipped, no UTF-8 locale: the stub tr cannot tell a pinned tr from an unpinned one under C alone)"
fi
# A range-edge edit on the class line, a dropped leading-run class, a restored cap, and a dropped
# locale pin each change a row. bash-pin is killed under a UTF-8 caller only (the regex then fails
# closed on a continuation byte and prints stars).
m416 bash-hi "a bash class ending below 0xBF" '/^  c=/s|\\277|\\276|'
m416 bash-lo "a bash class starting above 0x80" '/^  c=/s|\[\\200|[\\201|'
m416 bash-lead "dropping the leading continuation class" 's|re="^\$c\*\$nc|re="^$nc|'
m416 bash-cap "restoring a three-byte continuation cap" 's|re="^\$c\*\$nc\$c\*\$nc\$c\*"|re="^$c*$nc$c{0,3}$nc$c{0,3}"|'
if [ -n "$ANYUTF8" ]; then
  m416 bash-pin "an unpinned redact" 's|local LC_ALL=C n=|local n=|'
else
  ok "(skipped, no UTF-8 locale: the unpinned redact is the same as the pinned one under C alone)"
fi
expect "redact pins the locale (ledger; bash-pin above kills its removal under UTF-8)" 1 "$(grep -cF 'local LC_ALL=C n=' "$SCRIPT")"

# Text ledger and lockstep (#439). The two scanners keep verbatim copies of char_len and redact (the
# tree modes call them without leak-lib.sh), and nothing else ties them together.
PRIV416="$ROOT/plugins/forge-kit-security/skills/leak-guard/assets/check-private-leaks.sh"
expect "the public redact comment claims no verdict (it has none)" 0 "$(grep -cF 'never decides a verdict' "$SCRIPT")"
expect "no char_len comment claims one unit per byte in any locale (public)" 0 "$(grep -cF 'one unit per byte in any locale' "$SCRIPT")"
expect "no char_len comment claims one unit per byte in any locale (private)" 0 "$(grep -cF 'one unit per byte in any locale' "$PRIV416")"
expect "both char_len comments scope the count to C and UTF-8" 2 "$(( $(grep -cF 'verified for C and UTF-8 only' "$SCRIPT") + $(grep -cF 'verified for C and UTF-8 only' "$PRIV416") ))"
# same_fns <a> <b>: prints "identical" or "DIFFERENT" for the extracted char_len and redact
same_fns() {
  if cmp -s <(sed -n '/^char_len() {/,/^}/p;/^redact() {/,/^}/p' "$1") <(sed -n '/^char_len() {/,/^}/p;/^redact() {/,/^}/p' "$2"); then echo identical; else echo DIFFERENT; fi
}
expect "char_len and redact are identical in both scanners" identical "$(same_fns "$SCRIPT" "$PRIV416")"
expect "the extract is not empty (the helper compares something)" 2 "$(sed -n '/^char_len() {/,/^}/p;/^redact() {/,/^}/p' "$SCRIPT" | grep -c '^[a-z_]*() {')"
sed 's|k=\$(( CHARS - 2 ))|k=$(( CHARS - 3 ))|' "$PRIV416" > "$WORK/lone/lockstep416.sh"
expect "a one-line edit in one redact is reported (the lockstep helper's negative)" DIFFERENT "$(same_fns "$SCRIPT" "$WORK/lone/lockstep416.sh")"

# --- #217: the REDACTED --history report is linear too ----------------------------------------
# redact() recounted ${#n} on every pass of a per-character loop, which is O(n) per count under a
# UTF-8 locale and so quadratic, and show_evidence's home arms cut the whole match with
# seg="${e%%/*}", quadratic there too. The default (redacted) run was over 60 times slower than
# --show-evidence at 128 KB. The fix builds the mask by doubling and splits the segment with
# IFS=/ read. The email case keeps `bounded 10`; the two home cases are sized at 1,048,576 bytes
# and take `bounded 20`, because on bash 3.2.57 the FIXED scanner needs 5 to 6 s there, past the
# 5 s line this section applies to a 10 s bound. MEASURED 2026-10-07 (bash 5.2.21 / 3.2.57): fixed
# home cases 1.3 to 1.6 s / 5.1 to 5.9 s; the restored-cut mutants 59 s and 76 s of CPU uncapped on
# bash 5, 57.7 s and 58.5 s on bash 3.2.57. The mutants are not run any more (#417): their ledger
# rows kill them, and on a fast runner the cut mutant beat its bound (16 s under 20).
echo "== #217: redaction keeps a two-unit prefix at every length =="
mkrepo redact217edge
hcommit e.md '/home/a/x\n/home/ab/x\n/home/abc/x\n~/a/x\n'
hrun --history; expect "lengths 1 to 3 are reported" 1 "$RC"
contains ":1: home-path: /home/a/" "$OUT" "length 1 is printed whole (shorter than the prefix), as before"
contains ":2: home-path: /home/ab/" "$OUT" "length 2 is printed whole (exactly the prefix), as before"
contains ":3: home-path: /home/ab*/" "$OUT" "length 3 masks one unit"
contains ":4: home-root: ~/a/" "$OUT" "a length-1 ~/ root is printed whole"
expect "and nothing is written to stderr at lengths 1 and 2 (bash 3.2 errors on a negative slice)" "" "$ERR"
expect "redact guards k <= 0 before slicing" 1 "$(grep -cF 'if [ "$k" -le 0 ]; then printf' "$SCRIPT")"
expect "redact builds its mask by doubling" 1 "$(grep -cF 's="$s$s"' "$SCRIPT")"
expect "no per-character loop remains in redact" 0 "$(sed -n '/^redact() {/,/^}/p' "$SCRIPT" | grep -cE 'for \(\(|out\+=')"
MUTH="$WORK/lone/mutant-hash-mask.sh"
sed "s/ s='\\*'\$/ s='#'/" "$SCRIPT" > "$MUTH"; chmod +x "$MUTH"
expect "the # mask mutant changes exactly the mask seed" 1 "$(grep -c " s='#'\$" "$MUTH")"
mkrepo redact217hash
hcommit three.md '/home/alice/x\n~/secret-clients/y\nalice@corp.io\n'
OUT="$( cd "$HREPO" && "$MUTH" --history 2>/dev/null )"
contains ':3: email: al' "$OUT" "the # mask mutant still reports the address"
if grep -qF ':3: email: al***********' <<< "$OUT"; then bad "the # mask mutant passes the ':3: email: al***********' row"
else ok "the # mask mutant fails the ':3: email: al***********' row by name"; fi

# The home-arm cut mutants (#217) are killed by this ledger, which needs no locale (#417): the
# scanner splits both arms with IFS=/ read -r (2), and each mutant cuts one arm back to the
# quadratic expansion (1). Neither count looks at a clock, so a fast runner cannot lose the kill.
expect "the scanner splits both home arms with IFS=/ read -r" 2 "$(grep -c 'IFS=/ read -r' "$SCRIPT")"
for arm in home-path home-root; do
  MUTC="$WORK/lone/mutant-cut-$arm.sh"
  sed "/^ *$arm)/s|IFS=/ read -r seg _ <<< \"\$e\"|seg=\"\${e%%/*}\"|" "$SCRIPT" > "$MUTC"; chmod +x "$MUTC"
  expect "the $arm cut mutant keeps only the other arm's IFS=/ read -r" 1 "$(grep -c 'IFS=/ read -r' "$MUTC")"
done
if [ -n "$ANYUTF8" ]; then
  mkrepo redact217mb
  hcommit m.md '/home/jos\303\251/x\n'
  OUT="$( cd "$HREPO" && LC_ALL="$ANYUTF8" "$SCRIPT" --history 2>"$WORK/e217" )"; rc=$?
  expect "a multibyte segment is reported" 1 "$rc"
  contains ":1: home-path: /home/jo**/" "$OUT" "the mask counts characters under UTF-8, as before"
  expect "and nothing is written to stderr" "" "$(cat "$WORK/e217")"

  # The extracted evidence is checked with awk and tr, never a bash expansion, which would be the
  # quadratic this section is about.
  echo "== #217: redaction is linear in the match length, under a UTF-8 locale =="
  ev217() { printf '%s\n' "$1" | sed -n "s/.*:1: $2: //p"; }
  mkrepo redact217mail
  cp "$GLUED" "$HREPO/glued.md"; ( cd "$HREPO" && git add glued.md && git commit -qm glued ) >/dev/null 2>&1
  t0="$(date +%s)"; OUT="$( cd "$HREPO" && LC_ALL="$ANYUTF8" bounded 10 "$SCRIPT" --history 2>/dev/null )"; rc=$?; el=$(( $(date +%s) - t0 ))
  expect "a 256 KB address is reported REDACTED within bounded 10 (--history, UTF-8; ${el} s)" 1 "$rc"
  contains "glued.md@" "$OUT" "at its path"
  lacks "corp.io" "$OUT" "with no domain in the report"
  expect "the evidence is aa then only *" "aa" "$(ev217 "$OUT" email | LC_ALL=C tr -d '*')"
  expect "and the mask covers every other byte" 262152 "$(ev217 "$OUT" email | LC_ALL=C awk '{ print length($0) }')"
  OLDR="$(cat <<'EOF'
  local n="$1" out="${1:0:2}" i
  for ((i = 2; i < ${#n}; i++)); do out+='*'; done
  printf '%s' "$out"
EOF
)"
  MUTR="$WORK/lone/mutant-redact-loop.sh"
  inr=0
  while IFS= read -r l; do
    if [ "$l" = 'redact() {' ]; then printf '%s\n%s\n' "$l" "$OLDR"; inr=1
    elif [ "$inr" = 1 ]; then [ "$l" = '}' ] && { printf '}\n'; inr=0; }
    else printf '%s\n' "$l"; fi
  done < "$SCRIPT" > "$MUTR"; chmod +x "$MUTR"
  expect "the loop mutant drops the doubling mask" 0 "$(grep -cF 's="$s$s"' "$MUTR")"
  expect "and the no-loop ledger sees its per-character loop" 1 "$(sed -n '/^redact() {/,/^}/p' "$MUTR" | grep -cE 'for \(\(|out\+=')"
  # #417: killed by the two ledger rows above (no per-character loop, and the doubling mask, in the scanner; both reversed in the mutant).

  HP="$WORK/home-path-1m.md"; { printf '/home/'; head -c 1048576 /dev/zero | tr '\0' a; printf '/\n'; } > "$HP"
  HR="$WORK/home-root-1m.md"; { printf '~/'; head -c 1048576 /dev/zero | tr '\0' a; printf '/\n'; } > "$HR"
  for arm in home-path home-root; do
    if [ "$arm" = home-path ]; then fx="$HP"; pre='/home/aa'; else fx="$HR"; pre='~/aa'; fi
    mkrepo "redact217-$arm"
    cp "$fx" "$HREPO/h.md"; ( cd "$HREPO" && git add h.md && git commit -qm h ) >/dev/null 2>&1
    t0="$(date +%s)"; OUT="$( cd "$HREPO" && LC_ALL="$ANYUTF8" bounded 20 "$SCRIPT" --history 2>/dev/null )"; rc=$?; el=$(( $(date +%s) - t0 ))
    expect "a 1 MB $arm segment is reported REDACTED within bounded 20 (UTF-8; ${el} s)" 1 "$rc"
    expect "the $arm evidence is $pre, then only *, then /" "$pre/" "$(ev217 "$OUT" "$arm" | LC_ALL=C tr -d '*')"
    expect "and the $arm mask covers every other byte" "$(( ${#pre} + 1048574 + 1 ))" "$(ev217 "$OUT" "$arm" | LC_ALL=C awk '{ print length($0) }')"
  done
  # #439: the malformed shape. The rows above use only `a`, which a per-continuation-byte strip or a
  # per-byte walk would pass. 256 KB is enough: on bash 5.2 an uncapped per-byte walk ran past 60 s
  # at 256 KB while the anchored match took under 1 s, and the scanner's own UTF-8 cost on 1 MB
  # (7.9 s against 1.2 s under C) left too thin a margin under the bound. The 20 s bound is UNCHECKED
  # on bash 3.2 and macOS, so this row claims only what was measured: bash 5.2.
  mkrepo redact439run
  { printf '/home/a'; head -c 262144 /dev/zero | LC_ALL=C tr '\0' '\200'; printf 'bcd/\n'; } > "$HREPO/h.md"
  ( cd "$HREPO" && git add h.md && git commit -qm h ) >/dev/null 2>&1
  t0="$(date +%s)"; OUT="$( cd "$HREPO" && LC_ALL="$ANYUTF8" bounded 20 "$SCRIPT" --history 2>/dev/null )"; rc=$?; el=$(( $(date +%s) - t0 ))
  expect "a 256 KB run of continuation bytes in a home segment is reported REDACTED within bounded 20 (${el} s)" 1 "$rc"
  { printf '/home/a'; head -c 262144 /dev/zero | LC_ALL=C tr '\0' '\200'; printf 'b**/\n'; } > "$WORK/run439.want"
  printf '%s\n' "$OUT" | LC_ALL=C sed -n 's/.*:1: home-path: //p' > "$WORK/run439.got"
  cmp -s "$WORK/run439.want" "$WORK/run439.got" && ok "and the evidence is a, the whole run, b, then two stars" || bad "the 256 KB run evidence differs from a + run + b**"
else
  ok "(skipped, no UTF-8 locale on this machine) the #217 multibyte and timing cases"
fi

# --- #239: the tail walk is LINEAR, and the strip stays a strip ------------------------------
# Rules A and B walk a punctuation tail through strip_tail and in_list_stripping. Per byte, both
# were quadratic (bash parameter expansion is O(n) per operation), so a pathological tail took
# minutes and a hook that stalls is a hook that gets --no-verify, which is how this guard gets
# removed (#211 made rule C linear for exactly that reason). The walk is now one anchored match.
echo "== #239: a punctuation tail is walked once, and the compare stays a strip =="
DOTS="$WORK/dot-tail.txt"; printf '/home/alice%s\n' "$(head -c 65536 /dev/zero | tr '\0' .)" > "$DOTS"
OUT="$(bounded 10 "$SCRIPT" "$DOTS" 2>/dev/null)"; rc=$?   # tree mode: the evidence is the raw match, and --show-evidence is a --history flag
expect "a 64 KB punctuation tail after a user is reported within the bound" 1 "$rc"
case "$OUT" in *"home-path: /home/alice."*) ok "and the evidence is the raw match, tail and all" ;; *) bad "evidence shape: ${OUT%%$'\n'*}" ;; esac
# The mutant is the PER-BYTE LOOP the regex replaced, not a dropped `^`: in `^(.*[^C])[C]*$` the
# leading `.*` already spans from the start, so removing the anchor changes neither the result nor
# the cost (measured: 0.15 s either way at 64 KB). The loop is what the anchored match is faster
# than, and it is what a future editor might reach for again.
# An entirely-punctuation segment is a rule A match too (`/home/` then 64 KB of dots), and it is
# the shape that reaches strip_tail's failed-match path. The second anchored match answers it; a
# byte loop there cost 33 s (round 2 of the #239 review).
ALLP="$WORK/all-punct.txt"; printf '/home/%s\n' "$(head -c 65536 /dev/zero | tr '\0' .)" > "$ALLP"
bounded 10 "$SCRIPT" "$ALLP" >/dev/null 2>&1
expect "an entirely-punctuation segment is answered within the bound, not walked" 0 "$?"
expect "the scanner answers a failed tail match with a second anchored match" 1 "$(grep -c '=~ \$_TAIL_ALL' "$SCRIPT")"

MUT239A="$WORK/mutant-byte-loop.sh"
awk '
  /^strip_tail\(\) \{$/ { print; print "  local s=\"$1\" c";
    print "  while [ -n \"$s\" ]; do c=\"${s: -1}\"; case \"$TAIL_PUNCT\" in *\"$c\"*) s=\"${s%?}\" ;; *) break ;; esac; done";
    print "  STRIPPED=\"$s\""; print "}"; skip = 1; next }
  skip && /^\}$/ { skip = 0; next }
  skip { next }
  { print }' "$SCRIPT" > "$MUT239A"; chmod +x "$MUT239A"
grep -qF '=~ $_TAIL_RE' "$SCRIPT" && ok "mutant ledger (#239): the scanner strips the tail with one anchored match" || bad "mutant ledger (#239): the tail regex is not used"
grep -qF '=~ $_TAIL_RE' "$MUT239A" && bad "mutant ledger (#239): the mutant still uses the regex" || ok "mutant ledger (#239): the mutant walks byte by byte instead"
# #417: killed by the mutant ledger (#239) pair above (the scanner strips with one anchored match, the mutant walks bytes).
# --- #243: the segment strip is pinned too ---------------------------------------------------
# `seg="${raw##*/}"` is quadratic in the segment: 6.3 s at 64 KB, 21.6 s at 128 KB, 119 s at 256 KB.
# The 64 KB DOTS fixture above lets it finish inside the bound, so it survived. 262144 bytes under
# `bounded 10` is the size where the scanner (about 1 s unloaded, under 3 s at load 35 on 8 cores)
# is comfortably inside the bound, and it stays the size of the real-scanner row below. The mutant
# itself is no longer run (#417): its ledger pair kills it. NOT 1 MB: that would cost the real
# scanner needless time on bash 3.2. The assertion is on the exit code, never an UPPER bound on
# wall time that a mutant must stay under (#219).
echo "== #243: a 256 KB dot tail after a user, and the strip ledger =="
DOTS256="$WORK/dot-tail-256k.txt"; printf '/home/alice%s\n' "$(head -c 262144 /dev/zero | tr '\0' .)" > "$DOTS256"
OUT="$(bounded 10 "$SCRIPT" "$DOTS256" 2>/dev/null)"; rc=$?
expect "a 256 KB punctuation tail after a user is reported within the bound (exit 1, not 124)" 1 "$rc"
case "$OUT" in *"home-path: /home/alice."*) ok "and the evidence is the raw match, tail and all (256 KB)" ;; *) bad "256 KB evidence shape: ${OUT%%$'\n'*}" ;; esac
MUT243="$WORK/mutant-segment-strip.sh"
sed 's|^\([[:space:]]*\)seg="\${raw#/\*/}"|\1seg="${raw##*/}"|' "$SCRIPT" > "$MUT243"; chmod +x "$MUT243"
# The ledger asserts the EXECUTABLE line only: the comment above it also spells the `##` form.
grep -qE '^[[:space:]]*seg="\$[{]raw#/\*/[}]"' "$SCRIPT" && ok "mutant ledger (#243): the scanner strips the segment with a shortest-match strip" || bad "mutant ledger (#243): the scanner lost its shortest-match strip"
grep -qE '^[[:space:]]*seg="\$[{]raw#/\*/[}]"' "$MUT243" && bad "mutant ledger (#243): the mutant still carries the scanner's strip" || ok "mutant ledger (#243): the mutant no longer carries the scanner's strip"
# #417: killed by the mutant ledger (#243) pair above (the scanner keeps the shortest-match strip, the mutant does not).

# Every TAIL_PUNCT byte is a tail, not only the dot.
while IFS= read -r b; do
  [ -n "$b" ] || continue
  expect "a root ending in [$b] still trips" yes "$(trips "cloned into ~/acme-client$b")"
  expect "a user ending in [$b] still trips" yes "$(trips "see /home/alice$b")"
done <<TAILBYTES
$(printf '%s\n' '.' ',' ';' ':' '!' '?' ')' ']' '}' '"' "'")
TAILBYTES

# THE LOWER BOUND IS THE RULE. in_list_stripping compares by entry length; without the bound
# `${#e} -ge ${#STRIPPED}` it is a prefix match, and every allow entry widens into a suppressor
# for every longer name starting with it. This repository's own allow-file carries two such
# entries, and a false negative is this component's one security failure mode (#239 lens).
printf 'root ~/forge-kit\n' > "$WORK/prefix-root"
expect "an allow entry suppresses its own root" 0 "$(scan_line 'cloned into ~/forge-kit/x' --allow-file "$WORK/prefix-root")"
expect "but NOT a longer root it is a prefix of" 1 "$(scan_line 'cloned into ~/forge-kit-private/x' --allow-file "$WORK/prefix-root")"
# `#` delimits the sed: the pattern holds `||`, and a `|` delimiter left this file EMPTY, so the
# rows below passed vacuously (#453). The one-line row stops a failed build passing again.
MUT239B="$WORK/mutant-prefix-match.sh"
sed 's#^    \[ "\$n" -ge "\$min" \] && ##' "$SCRIPT" > "$MUT239B"; chmod +x "$MUT239B"
expect "mutant ledger (#453): the #239 mutant is a one-line edit" "1 1" "$(onediff "$SCRIPT" "$MUT239B")"
grep -qF '[ "$n" -ge "$min" ]' "$SCRIPT" && ok "mutant ledger (#239): the lower bound exists" || bad "mutant ledger (#239): lower bound not found"
grep -qF '[ "$n" -ge "$min" ]' "$MUT239B" && bad "mutant ledger (#239): the mutant kept the bound" || ok "mutant ledger (#239): the mutant drops the lower bound"
printf 'cloned into ~/forge-kit-private/x\n' > "$WORK/pfx.txt"
"$MUT239B" --allow-file "$WORK/prefix-root" "$WORK/pfx.txt" >/dev/null 2>&1
expect "without the lower bound the entry suppresses the longer root (mutant exits 0)" 0 "$?"

# The locale pin is load-bearing, not hygiene: under a UTF-8 locale a non-UTF-8 byte inside the
# segment makes the anchored regex fail, which the design reads as "entirely punctuation" and
# suppresses. The pin lands in BOTH helpers, so the mutant deletes both.
if [ -n "$ANYUTF8" ]; then
  ACC="$WORK/accented.txt"; printf 'see /home/jos\351. and ~/jos\351.\n' > "$ACC"
  OUT="$(LC_ALL="$ANYUTF8" "$SCRIPT" "$ACC" 2>/dev/null)"; rc=$?
  expect "a non-UTF-8 byte inside the segment is still reported under a UTF-8 locale" 1 "$rc"
  case "$OUT" in *home-path:*) ok "the home-path row survives the locale" ;; *) bad "no home-path row: $OUT" ;; esac
  case "$OUT" in *home-root:*) ok "the home-root row survives the locale" ;; *) bad "no home-root row: $OUT" ;; esac
  # Two things keep a non-UTF-8 byte inside the segment from being read as "entirely punctuation"
  # and silently suppressed: the C pin on both helpers, and strip_tail's byte-loop fallback for a
  # failed match. Either one alone is enough, which is the point of having both, so the mutant that
  # proves them is the one that removes BOTH (review round 1).
  # A regex-only strip_tail, the version without the fallback.
  nofb() { awk '
    /^strip_tail\(\) \{$/ { print; print "  local s=\"$1\" c LC_ALL=C";
      print "  if [[ $s =~ $_TAIL_RE ]]; then STRIPPED=\"${BASH_REMATCH[1]}\"; else STRIPPED=\"\"; fi";
      print "}"; skip = 1; next }
    skip && /^\}$/ { skip = 0; next }
    skip { next }
    { print }' "$1"; }
  MUT239C="$WORK/mutant-tail-nopin.sh"
  sed 's/^\(  local s="\$1" c\) LC_ALL=C$/\1/; s/^\(  local s="\$1" e n min\) LC_ALL=C; shift$/\1; shift/' "$SCRIPT" > "$MUT239C"; chmod +x "$MUT239C"
  expect "the scanner pins both tail helpers to the C locale" 2 "$(grep -c 'local s="$1".*LC_ALL=C' "$SCRIPT" | tr -d ' ')"
  expect "the pin-drop mutant carries neither pin" 0 "$(grep -c 'local s="$1".*LC_ALL=C' "$MUT239C" | tr -d ' ')"
  LC_ALL="$ANYUTF8" "$MUT239C" "$ACC" >/dev/null 2>&1
  expect "with the pin dropped the fallback still reports it" 1 "$?"
  MUT239D="$WORK/mutant-tail-nofallback.sh"; nofb "$SCRIPT" > "$MUT239D"; chmod +x "$MUT239D"
  expect "the fallback-drop mutant keeps the pin" 2 "$(grep -c 'local s="$1".*LC_ALL=C' "$MUT239D" | tr -d ' ')"
  expect "and no longer walks the bytes on a failed match" 0 "$(grep -c 'case "$_TAIL_CLASS" in' "$MUT239D" | tr -d ' ')"
  LC_ALL="$ANYUTF8" "$MUT239D" "$ACC" >/dev/null 2>&1
  expect "with the fallback dropped the pin still reports it" 1 "$?"
  MUT239E="$WORK/mutant-tail-neither.sh"
  sed 's/^\(  local s="\$1" c\) LC_ALL=C$/\1/; s/^\(  local s="\$1" e n min\) LC_ALL=C; shift$/\1; shift/' "$MUT239D" > "$MUT239E"; chmod +x "$MUT239E"
  LC_ALL="$ANYUTF8" "$MUT239E" "$ACC" >/dev/null 2>&1
  expect "with NEITHER the pin nor the fallback the leak is suppressed (mutant exits 0)" 0 "$?"
else
  ok "(skipped, no UTF-8 locale on this machine) the tail-helper locale pin"
fi

# --- #239 part 1: a root entry that could only ever match its own literal is refused ----------
echo "== #239: a root ending in punctuation, or carrying what rule B cannot yield, is refused =="
printf 'x\n' > "$WORK/sample.txt"
for v in 'foo.' '~/foo.' 'acme)' 'name:'; do
  printf 'root %s\n' "$v" > "$WORK/punct-end-root"
  "$SCRIPT" --allow-file "$WORK/punct-end-root" "$WORK/sample.txt" >/dev/null 2>"$WORK/err.txt"
  expect "a root ending in punctuation ($v) refuses the run (#239)" 2 "$?"
  contains "root cannot end in punctuation" "$(cat "$WORK/err.txt")" "and explains why ($v)"
done
for v in '[redacted]' '<redacted>' '***REMOVED***' "o'brien" '.codex' '~/forge-kit'; do
  printf 'root %s\n' "$v" > "$WORK/ok-end-root"
  "$SCRIPT" --allow-file "$WORK/ok-end-root" "$WORK/sample.txt" >/dev/null 2>"$WORK/err.txt"
  expect "an accepted root ($v) still parses (#239)" 0 "$?"
done
printf "root o'brien\n" > "$WORK/quote-root"
expect "and the single quote is a name byte: root o'brien suppresses its row" 0 "$(scan_line "cloned into ~/o'brien/x" --allow-file "$WORK/quote-root")"
printf 'root [redacted]\n' > "$WORK/marker-root"
expect "the one marker that ends in a TAIL_PUNCT byte is exempt and still suppresses" 0 "$(scan_line 'see ~/[redacted]/notes' --allow-file "$WORK/marker-root")"
for v in '~/ foo' 'a b' 'say"hi' 'tick`x'; do
  printf 'root %s\n' "$v" > "$WORK/ws-root"
  "$SCRIPT" --allow-file "$WORK/ws-root" "$WORK/sample.txt" >/dev/null 2>"$WORK/err.txt"
  expect "a root carrying what rule B cannot yield ($v) refuses the run (#239)" 2 "$?"
done
# #400: the root arm's whitespace refusal is a byte list, so its verdict does not follow the
# caller's locale. Every ASCII whitespace byte is still refused, by name in stderr.
for v in "$(printf 'a\tb')" "$(printf 'a\vb')" "$(printf 'a\fb')" "$(printf 'a\rb')"; do
  printf 'root %s\n' "$v" > "$WORK/ws-root"
  "$SCRIPT" --allow-file "$WORK/ws-root" "$WORK/sample.txt" >/dev/null 2>"$WORK/err.txt"; rc=$?
  b="$(printf '%s' "$v" | od -An -c | tr -s ' ' | cut -d' ' -f3)"
  expect "a root carrying the control byte $b refuses the run (#400)" 2 "$rc"
  contains "root cannot contain whitespace, a double quote or a backtick" "$(cat "$WORK/err.txt")" "and names the rule for $b (#400)"
done
printf 'x\n' > "$WORK/sample.txt"
printf 'root ~/a\xe2\x80\x83b\n' > "$WORK/root-emsp"
rc_c=$(LC_ALL=C "$SCRIPT" --allow-file "$WORK/root-emsp" "$WORK/sample.txt" >/dev/null 2>&1; echo $?)
expect "a root holding U+2003 is accepted under LC_ALL=C (#400)" 0 "$rc_c"
if [ -n "$utf8loc" ]; then
  rc_u=$(LC_ALL=$utf8loc "$SCRIPT" --allow-file "$WORK/root-emsp" "$WORK/sample.txt" >/dev/null 2>&1; echo $?)
  expect "and gets the same verdict under $utf8loc (#400)" "$rc_c" "$rc_u"
  EMSP_LINE="$(printf 'see ~/a\xe2\x80\x83b/x here')"
  expect "and suppresses its live row under $utf8loc (#400)" 0 "$(LC_ALL=$utf8loc scan_line "$EMSP_LINE" --allow-file "$WORK/root-emsp")"
  expect "which is reported without the entry, so the entry is live (#400)" 1 "$(LC_ALL=$utf8loc scan_line "$EMSP_LINE")"
  printf 'x\n' > "$WORK/sample.txt"
  M400A="$WORK/mutant-400-class.sh"
  sed "/root cannot contain whitespace/s/\*\[\\$'[^']*'\]\*|/*[[:space:]]*|/" "$SCRIPT" > "$M400A"; chmod +x "$M400A"
  expect "mutant ledger (#400 class): the byte-list pattern is on the root line" 1 "$(grep -c "\*\[\\\$' .*root cannot contain whitespace" "$SCRIPT")"
  cmp -s "$SCRIPT" "$M400A" && bad "mutant ledger (#400 class): the sed did not apply" || ok "mutant ledger (#400 class): the mutant differs"
  LC_ALL=$utf8loc "$M400A" --allow-file "$WORK/root-emsp" "$WORK/sample.txt" >/dev/null 2>&1; rc=$?
  [ "$rc" = 2 ] && ok "mutant (#400 class): with [[:space:]] restored the U+2003 root is refused under $utf8loc (exit $rc)" || bad "mutant (#400 class): the restored class still accepts the U+2003 root (exit $rc)"
else
  ok "no UTF-8 locale installed on this machine: the #400 U+2003 parity, live-row and class-mutant cases were not run"
fi
printf 'x\n' > "$WORK/sample.txt"
M400B="$WORK/mutant-400-space.sh"
sed "/root cannot contain whitespace/s/\*\[\\$'[^']*'\]\*|/*\" \"*|/" "$SCRIPT" > "$M400B"; chmod +x "$M400B"
cmp -s "$SCRIPT" "$M400B" && bad "mutant ledger (#400 space only): the sed did not apply" || ok "mutant ledger (#400 space only): the mutant differs"
printf 'root a b\n' > "$WORK/ws-root"
"$M400B" --allow-file "$WORK/ws-root" "$WORK/sample.txt" >/dev/null 2>&1
expect "mutant (#400 space only): a space alone still refuses (the mutant is otherwise live)" 2 "$?"
printf 'root a\tb\n' > "$WORK/ws-root"
"$M400B" --allow-file "$WORK/ws-root" "$WORK/sample.txt" >/dev/null 2>&1; rc=$?
[ "$rc" = 0 ] && ok "mutant (#400 space only): with only a space tested a tab root is accepted (exit $rc)" || bad "mutant (#400 space only): the tab root is still refused"

# #403: the allow-file line trims and the value trim use the same ASCII byte list, so an EDGE U+2003
# gives every row its LC_ALL=C verdict in a UTF-8 locale too. One mutant per site, each with a row
# that kills it alone.
EMSP=$'\xe2\x80\x83'
EMSP_PAIR="see ~/ab$EMSP/x and ~/ab/y"
# prow <allow line> <script> <locale> <sample line> -> "rc|first stdout line" (stderr in err.txt)
prow() {
  printf '%s\n' "$1" > "$WORK/t403-allow"; printf '%s\n' "$4" > "$WORK/sample.txt"
  local out rc
  out="$(LC_ALL=$3 "$2" --allow-file "$WORK/t403-allow" "$WORK/sample.txt" 2>"$WORK/err.txt")"; rc=$?
  printf '%s|%s' "$rc" "$(printf '%s\n' "$out" | head -n1 | sed 's/^.*: home-/home-/')"
}
BL="[!\$' \\t\\n\\v\\f\\r']"
trim_mutant() {
  local l hits=0
  while IFS= read -r l || [ -n "$l" ]; do
    if [[ "$l" == *"$1"* && "$l" == *"$BL"* ]]; then l="${l//"$BL"/[![:space:]]}"; hits=$((hits+1)); fi
    printf '%s\n' "$l"
  done < "$SCRIPT" > "$2"; chmod +x "$2"; echo "$hits"
}
locs="C"; [ -n "$utf8loc" ] && locs="C $utf8loc"
for L in $locs; do
  expect "allow 'root ~/ab<EMSP>' keeps the character: only ~/ab/ is reported under $L (#403)" "1|home-root: ~/ab/" "$(prow "root ~/ab$EMSP" "$SCRIPT" "$L" "$EMSP_PAIR")"
  expect "allow '<EMSP>root ~/ab' is an unknown key under $L (#403)" "2|" "$(prow "${EMSP}root ~/ab" "$SCRIPT" "$L" "$EMSP_PAIR")"
  contains "unknown key" "$(cat "$WORK/err.txt")" "and names the unknown key under $L (#403)"
  expect "allow 'root <EMSP>~/ab' is not trimmed after the key under $L (#403)" "2|" "$(prow "root $EMSP~/ab" "$SCRIPT" "$L" "$EMSP_PAIR")"
  contains "root must name exactly one segment" "$(cat "$WORK/err.txt")" "and names the rule under $L (#403)"
  expect "allow 'prefix /home/bob<EMSP>' suppresses /home/bob<EMSP>/x under $L (#403)" "0|" "$(prow "prefix /home/bob$EMSP" "$SCRIPT" "$L" "see /home/bob$EMSP/x")"
  expect "an allow line of only <EMSP> has no value under $L (#403)" "2|" "$(prow "$EMSP" "$SCRIPT" "$L" "x")"
  contains "entry has no value" "$(cat "$WORK/err.txt")" "and says so under $L (#403)"
  expect "allow '<EMSP># note' is not a comment under $L (#403)" "2|" "$(prow "$EMSP# note" "$SCRIPT" "$L" "x")"
  expect "an ASCII control row: '<TAB>root ~/ab<SPACE>' still parses under $L (#403)" "1|home-root: ~/ab$EMSP/" "$(prow "$(printf '\troot ~/ab ')" "$SCRIPT" "$L" "$EMSP_PAIR")"
done
M=$WORK/m403
expect "mutant ledger (#403): the leading line trim is one line" 1 "$(trim_mutant 'line="${line#"' "$M-l.sh")"
expect "mutant ledger (#403): the trailing line trim is one line" 1 "$(trim_mutant 'line="${line%"' "$M-t.sh")"
expect "mutant ledger (#403): the value trim is one line" 1 "$(trim_mutant 'val="${val#"' "$M-v.sh")"
if [ -n "$utf8loc" ]; then
  r="$(prow "${EMSP}root ~/ab" "$M-l.sh" "$utf8loc" "$EMSP_PAIR")"
  [ "${r%%|*}" != 2 ] && ok "mutant (#403, leading trim): '<EMSP>root ~/ab' is accepted under $utf8loc (${r%%|*})" || bad "mutant (#403, leading trim) survives"
  expect "mutant (#403, trailing trim): 'root ~/ab<EMSP>' becomes 'root ~/ab' under $utf8loc" "1|home-root: ~/ab$EMSP/" "$(prow "root ~/ab$EMSP" "$M-t.sh" "$utf8loc" "$EMSP_PAIR")"
  r="$(prow "root $EMSP~/ab" "$M-v.sh" "$utf8loc" "$EMSP_PAIR")"
  [ "${r%%|*}" != 2 ] && ok "mutant (#403, value trim): 'root <EMSP>~/ab' is accepted under $utf8loc (${r%%|*})" || bad "mutant (#403, value trim) survives"
else
  ok "no UTF-8 locale installed on this machine: the #403 UTF-8 parity rows and trim mutants were not run"
fi
printf 'x\n' > "$WORK/sample.txt"

echo "== the two shapes rule C deliberately misses, pinned so they are not rediscovered as bugs =="
# Both are stated in the scanner's header. A limit with no case is a limit nobody knows about.
printf 'see /home/alice/alice@corp.io here\n' > "$WORK/glue-path.txt"
OUT="$("$SCRIPT" "$WORK/glue-path.txt" 2>/dev/null)"; rc=$?
expect "an address glued to a home path still trips" 1 "$rc"
contains "home-path: /home/alice/" "$OUT" "as the path row"
lacks "email:" "$OUT" "and NOT as an email: rule A's /? consumes the anchor byte (documented limit)"
printf 'see ~/secret/alice@corp.io here\n' > "$WORK/glue-root.txt"
OUT="$("$SCRIPT" "$WORK/glue-root.txt" 2>/dev/null)"; rc=$?
expect "an address glued to a home root still trips" 1 "$rc"
lacks "email:" "$OUT" "and not as an email either, the same limit in rule B"
printf 'x /home/alice/notes alice@corp.io\n' > "$WORK/glue-sep.txt"
OUT="$("$SCRIPT" "$WORK/glue-sep.txt" 2>/dev/null)"; rc=$?
expect "a separator between the path and the address restores both rows" 1 "$rc"
contains "home-path:" "$OUT" "the path"
contains "email: alice@corp.io" "$OUT" "and the address"
if [ -n "$UTF8" ]; then
  printf 'mail jos\xc3\xa9@corp.io today\n' > "$WORK/accent.txt"
  OUT="$(LC_ALL="$UTF8" "$SCRIPT" "$WORK/accent.txt" 2>/dev/null)"; rc=$?
  expect "an accented local part is SILENT under the C pin (documented limit)" 0 "$rc"
  OUT="$(LC_ALL="$UTF8" "$WORK/mutant-locale.sh" "$WORK/accent.txt" 2>/dev/null)"; rc=$?
  expect "and the pin, not the anchor, is what narrows it (the unpinned copy reports it)" 1 "$rc"
else
  ok "(skipped, no territory UTF-8 locale) the accented-address limit"
fi

echo "== no address shape is lost by the anchor =="
expect "an address at line start trips" yes "$(trips 'alice@corp.io wrote this')"
expect "an address after a space trips" yes "$(trips 'mail alice@corp.io for help')"
expect "an address in brackets trips" yes "$(trips 'contact (alice@corp.io) first')"
expect "an address after a quote trips" yes "$(trips 'author "alice@corp.io"')"
expect "an address after a tab trips" yes "$(trips "$(printf 'owner\talice@corp.io')")"
expect "an address after an equals sign trips" yes "$(trips 'MAIL=alice@corp.io')"
expect "an address after a slash trips" yes "$(trips 'see docs/alice@corp.io')"
expect "an address after a tilde trips" yes "$(trips 'see ~alice@corp.io')"
expect "an address after a multibyte character trips" yes "$(trips "$(printf 'caf\xc3\xa9alice@corp.io')")"
printf 'a@corp.io,b@corp.io\n' > "$WORK/two.txt"
OUT="$("$SCRIPT" "$WORK/two.txt" 2>/dev/null)"
expect "two adjacent addresses are both reported" 2 "$(printf '%s\n' "$OUT" | grep -c 'email:')"
# The ROW, not the exit code: the strip mutant reports `home-path: /alice@corp.io` here and still
# trips, so an exit-code assertion would pass on the mutant it is named for (review round 1).
printf 'see docs/alice@corp.io\n' > "$WORK/slashmail.txt"
OUT="$("$SCRIPT" "$WORK/slashmail.txt" 2>/dev/null)"
contains "email: alice@corp.io" "$OUT" "a slash-preceded address is judged as email, not as a path"
lacks "home-path:" "$OUT" "and no path row is invented from the stripped byte"
OUT="$("$SCRIPT" "$WORK/two.txt" 2>/dev/null)"
contains "email: a@corp.io" "$OUT" "the first whole"
contains "email: b@corp.io" "$OUT" "the second whole"
expect "noreply@ survives" no "$(trips 'from noreply@github.com')"
expect "the git@ SSH clone user survives" no "$(trips 'clone git@github.com:owner/repo.git')"
expect "example.com survives" no "$(trips 'try someone@example.com')"
expect "the .invalid TLD survives" no "$(trips 'try someone@mail.invalid')"
expect "a bare mention survives" no "$(trips 'thanks @agigante80 for the fix')"

echo "== the stripped byte does not bypass redaction =="
mkrepo slashmail
hcommit notes.md 'see docs/alice@corp.io\n'
hrun --history; expect "a slash-preceded address in history is reported" 1 "$RC"
contains "email: al***********" "$OUT" "redacted by default"
lacks "alice@corp.io" "$OUT" "with the whole address absent from the report"
hrun --history --show-evidence; expect "--show-evidence still shows it" 1 "$RC"
contains "email: alice@corp.io" "$OUT" "whole"

echo "== portability, because this ships into other people's repositories =="
# Both leak scanners were the first files in this tree to reach for bash-4-only expansions and GNU
# readlink. macOS still ships bash 3.2 and BSD readlink, which has no -f, and a shipped component
# that dies on a contributor's laptop gets removed rather than reported. Enforced mechanically
# because the failure is invisible on the machine that wrote it.
# Comments are stripped first, so the constructs may still be NAMED in the prose that explains why
# they are avoided. The bash-4 expansion is allowed exactly once, inside the version-gated helper:
# banning it outright would force the slow path onto every platform, and allowing it freely is the
# bug. One occurrence plus a BASH_VERSINFO gate is the shape that means "fast path, guarded".
code() { grep -v '^[[:space:]]*#' "$1"; }
for asset in "$SCRIPT" "$ROOT/plugins/forge-kit-security/skills/leak-guard/assets/check-private-leaks.sh"; do
  a="$(basename "$asset")"
  n="$(code "$asset" | grep -c ',,}')"
  expect "$a uses the bash-4 lowercase expansion exactly once" 1 "$n"
  grep -q 'BASH_VERSINFO' "$asset" \
    && ok "$a gates it on the bash version" || bad "$a gates it on the bash version"
  grep -q 'readlink -f' <<< "$(code "$asset")" \
    && bad "$a avoids GNU-only readlink -f" || ok "$a avoids GNU-only readlink -f"
  grep -q 'pwd -P' "$asset" \
    && ok "$a canonicalises with a POSIX fallback" || bad "$a canonicalises with a POSIX fallback"
done
# The library has no set_lower, so it is held to zero rather than joining the "exactly once" loop.
expect "leak-lib.sh never uses the bash-4 lowercase expansion" 0 "$(code "$LIB" | grep -c ',,}')"
grep -q 'readlink -f' <<< "$(code "$LIB")" \
  && bad "leak-lib.sh avoids GNU-only readlink -f" || ok "leak-lib.sh avoids GNU-only readlink -f"

echo "== no awk -v in the shipped asset, and a backslash TMPDIR still finds a leak (#259) =="
# #405: the zero-`awk -v` rule and the no-operand rule, one definition in scripts/awkv-count.sh.
. "$ROOT/scripts/awkv-count.sh"; awkv_checks check-public-leaks.sh "$SCRIPT" "$WORK"
awkv_checks leak-lib.sh "$LIB" "$WORK"
# The temp paths come from mktemp -d under the caller's TMPDIR. Under -v a TMPDIR named `t\tx`
# (backslash, t) read back with a TAB, every getline failed, and --history reported CLEAN.
mkdir -p "$WORK/tA" "$WORK/t\\tx"
[ -d "$WORK/t\\tx" ] && ok "#259: the backslash TMPDIR fixture exists (fixture sanity)" || bad "#259: no backslash TMPDIR fixture"
mkrepo bs-leak
hcommit note.md 'const p = "/home/alice/notes"\n'
TMPDIR="$WORK/tA" hrun --history; expect "#259: control TMPDIR: the committed home path is reported" 1 "$RC"
TMPDIR="$WORK/t\\tx" hrun --history; expect "#259: backslash TMPDIR: the committed home path is still reported" 1 "$RC"
contains "home-path" "$OUT" "#259: and the finding is the home path"
mkrepo bs-clean
TMPDIR="$WORK/t\\tx" hrun --history; expect "#259: backslash TMPDIR over a clean history exits 0" 0 "$RC"
expect "#259: and reports nothing" "" "$OUT"
# #405: a RELATIVE TMPDIR named name=value. Every temp path then reads `x=y/...`, which awk took for
# an assignment when it came as an operand; through a redirect it is a file like any other.
mkrepo eq-leak
hcommit note.md 'const p = "/home/alice/notes"\n'
TMPDIR="$WORK/tA" hrun --history; abs_rc=$RC; abs_out=$OUT
mkdir -p "$HREPO/x=y"
TMPDIR='x=y' hrun --history
expect "#405: a relative TMPDIR named x=y exits as an absolute one does ($abs_rc)" "$abs_rc" "$RC"
expect "#405: and reports the same rows" "$abs_out" "$OUT"
contains "home-path" "$OUT" "#405: and the finding is reported"

echo "== the marker key: grammar edges, literal-not-glob, per-locale (#391, gate r1) =="
# Each allow line is written to its own file; a refusal exits 2 before any scan, an accepted one
# is run on a clean file so exit 0 means the entry loaded.
mkrun() {  # mkrun <allow-line-bytes>: rc of a run with that one allow line
  printf '%b' "$1" > "$WORK/mk-allow"; "$SCRIPT" --allow-file "$WORK/mk-allow" "$WORK/lk-clean.txt" >/dev/null 2>"$WORK/err.txt"; echo $?
}
expect "marker [\"x] is refused (not a bracketed token)"       2 "$(mkrun 'marker ["x]\n')"
expect "marker [a<backtick>b] is refused"                       2 "$(mkrun 'marker [a`b]\n')"
expect "marker [myco]x is refused (does not end in a bracket)"  2 "$(mkrun 'marker [myco]x\n')"
expect "marker [myco] # note is refused (no trailing comments)" 2 "$(mkrun 'marker [myco] # note\n')"
expect "marker [a]b] is accepted: it is not dead, a segment can hold it" 0 "$(mkrun 'marker [a]b]\n')"
printf 'see /home/[a]b]/x\n' > "$WORK/mk-ab.txt"
printf 'marker [a]b]\n' > "$WORK/mk-allow"
expect "and marker [a]b] silences exactly /home/[a]b]/x"       0 "$("$SCRIPT" --allow-file "$WORK/mk-allow" "$WORK/mk-ab.txt" >/dev/null 2>&1; echo $?)"
expect "marker [redacted] (a built-in) is accepted"             0 "$(mkrun 'marker [redacted]\n')"
expect "CRLF line loads: marker [myco]<CRLF>"                   0 "$(mkrun 'marker [myco]\r\n')"
expect "trailing spaces load: marker [myco]<spaces>"            0 "$(mkrun 'marker [myco]   \n')"
printf 'marker [redacted]\r\nmarker [myco]\r\n' > "$WORK/mk-allow"
expect "two CRLF lines (a built-in and a custom one) load on a clean tree" 0 "$("$SCRIPT" --allow-file "$WORK/mk-allow" "$WORK/lk-clean.txt" >/dev/null 2>"$WORK/err.txt"; echo $?)"
expect "with empty stderr" "" "$(cat "$WORK/err.txt")"
printf 'marker [myco]\n' > "$WORK/mk-allow"
expect "[MYCO] stays reported: a marker is case-sensitive"      1 "$(scan_line 'see /home/[MYCO]/x' --allow-file "$WORK/mk-allow")"
expect "/home/x[myco]/y is still a user"                        1 "$(scan_line 'see /home/x[myco]/y' --allow-file "$WORK/mk-allow")"
expect "/home/[myco]abc/y is still a user"                      1 "$(scan_line 'see /home/[myco]abc/y' --allow-file "$WORK/mk-allow")"
expect "[myco] is a literal: /home/m/x is still a user"         1 "$(scan_line 'see /home/m/x' --allow-file "$WORK/mk-allow")"
expect "[myco] is a literal: ~/c/x is still a root"             1 "$(scan_line 'see ~/c/x' --allow-file "$WORK/mk-allow")"
# A glob in the token must stay a literal even with a matching file in the working directory.
GLOBDIR="$WORK/globdir"; mkdir -p "$GLOBDIR"; : > "$GLOBDIR/q"
printf 'marker [a-z]\n' > "$WORK/mk-glob-allow"
printf 'see /home/q/x\n' > "$WORK/mk-glob-h.txt"; printf 'see ~/q/x\n' > "$WORK/mk-glob-r.txt"
# One file per shape, so a mutant that widens only ONE of the two lists is killed by its own row.
( cd "$GLOBDIR" && "$SCRIPT" --allow-file "$WORK/mk-glob-allow" "$WORK/mk-glob-h.txt" >/dev/null 2>&1 ); expect "marker [a-z] with a file q beside it leaves /home/q/x reported" 1 "$?"
( cd "$GLOBDIR" && "$SCRIPT" --allow-file "$WORK/mk-glob-allow" "$WORK/mk-glob-r.txt" >/dev/null 2>&1 ); expect "marker [a-z] with a file q beside it leaves ~/q/x reported" 1 "$?"
printf 'see /home/[a-z]/x\n' > "$WORK/mk-glob2.txt"
( cd "$GLOBDIR" && "$SCRIPT" --allow-file "$WORK/mk-glob-allow" "$WORK/mk-glob2.txt" >/dev/null 2>&1 ); expect "and silences the literal /home/[a-z]/x" 0 "$?"
mk_mut unqroots 's/^        ALLOW_ROOTS+=("$val"); PLACEHOLDER_USERS+=("$val") ;;/        ALLOW_ROOTS+=($val); PLACEHOLDER_USERS+=("$val") ;;/'
( cd "$GLOBDIR" && "$MKM" --allow-file "$WORK/mk-glob-allow" "$WORK/mk-glob-r.txt" >/dev/null 2>&1 ); expect "mutant (#391): the unquoted roots append makes [a-z] a glob that silences ~/q/x" 0 "$?"
mk_mut unqusers 's/^        ALLOW_ROOTS+=("$val"); PLACEHOLDER_USERS+=("$val") ;;/        ALLOW_ROOTS+=("$val"); PLACEHOLDER_USERS+=($val) ;;/'
( cd "$GLOBDIR" && "$MKM" --allow-file "$WORK/mk-glob-allow" "$WORK/mk-glob-h.txt" >/dev/null 2>&1 ); expect "mutant (#391): the unquoted users append makes [a-z] a glob that silences /home/q/x" 0 "$?"
# The compare in in_list_stripping is a quoted string equality. A token such as [a]*[b] holds a
# real glob (an a, any run, then a b) that a bracket expression alone does not (review r1).
printf 'marker [a]*[b]\n' > "$WORK/mk-star-allow"
printf 'see /home/a1234xb/x\nsee ~/a1234xb/x\n' > "$WORK/mk-star.txt"
"$SCRIPT" --allow-file "$WORK/mk-star-allow" "$WORK/mk-star.txt" >/dev/null 2>&1; expect "marker [a]*[b] is a literal: /home/a1234xb/x and ~/a1234xb/x stay reported" 1 "$?"
mk_mut unqcmp 's/^    \[ "\${s:0:n}" = "\$e" \] || continue/    [[ "${s:0:n}" == $e ]] || continue/'
"$MKM" --allow-file "$WORK/mk-star-allow" "$WORK/mk-star.txt" >/dev/null 2>&1; expect "mutant (#391): an unquoted pattern compare lets [a]*[b] silence both" 0 "$?"
# --history shares judge() with the tree modes (ticket unit-test list, review r1).
mkrepo mk-hist
hcommit note.md 'see /home/[myco]/x and ~/[myco]/y\n'
printf 'marker [myco]\n' > "$WORK/mk-hallow"
hrun --history --allow-file "$WORK/mk-hallow"; expect "--history: marker [myco] silences a one-blob repository (#391)" 0 "$RC"
hrun --history; expect "--history: without the entry the same blob is reported (#391)" 1 "$RC"
printf 'marker []\n' > "$WORK/mk-allow"
"$SCRIPT" --allow-file "$WORK/mk-allow" "$WORK/lk-clean.txt" >/dev/null 2>"$WORK/err.txt"
expect "marker [] exits 2" 2 "$?"
contains "marker cannot be empty" "$(cat "$WORK/err.txt")" "and says the marker is empty"
printf 'marker [a b]\n' > "$WORK/mk-allow"
"$SCRIPT" --allow-file "$WORK/mk-allow" "$WORK/lk-clean.txt" >/dev/null 2>"$WORK/err.txt"
contains "marker cannot contain a slash, whitespace, a double quote or a backtick" "$(cat "$WORK/err.txt")" "and the byte refusal names its class"
contains "mk-allow:1:" "$(cat "$WORK/err.txt")" "and the line number"
printf 'marker [a]*]\n' > "$WORK/mk-star2-allow"
printf 'see /home/abcd]/x\nsee ~/abcd]/x\n' > "$WORK/mk-star2.txt"
"$SCRIPT" --allow-file "$WORK/mk-star2-allow" "$WORK/mk-star2.txt" >/dev/null 2>&1; expect "marker [a]*] is a literal: /home/abcd]/x and ~/abcd]/x stay reported" 1 "$?"
"$MKM" --allow-file "$WORK/mk-star2-allow" "$WORK/mk-star2.txt" >/dev/null 2>&1; expect "mutant (#391): the unquoted compare also lets [a]*] silence both" 0 "$?"
# The single-bracket form `[ x = $e ]` does not pattern match, but $e is still pathname-expanded:
# from a directory holding a file that the glob matches, the mutant silences a finding (review r2).
STARDIR="$WORK/stardir"; mkdir -p "$STARDIR"; : > "$STARDIR/a1234xb"; : > "$STARDIR/abcd]"
( cd "$STARDIR" && "$SCRIPT" --allow-file "$WORK/mk-star-allow" "$WORK/mk-star.txt" >/dev/null 2>&1 ); expect "marker [a]*[b] stays literal from a directory holding a matching file" 1 "$?"
( cd "$STARDIR" && "$SCRIPT" --allow-file "$WORK/mk-star2-allow" "$WORK/mk-star2.txt" >/dev/null 2>&1 ); expect "marker [a]*] stays literal from a directory holding a matching file" 1 "$?"
mk_mut unqcmpsingle 's/^    \[ "\${s:0:n}" = "\$e" \] || continue/    [ "${s:0:n}" = $e ] || continue/'
( cd "$STARDIR" && "$MKM" --allow-file "$WORK/mk-star-allow" "$WORK/mk-star.txt" >/dev/null 2>&1 ); expect "mutant (#391): the single-bracket unquoted compare lets a stray file silence [a]*[b]" 0 "$?"
# U+2003 inside the token: accepted in every locale, as rule A's C-locale class yields it (#400, #403).
for L in $locs; do
  printf 'marker [my%sco]\n' "$EMSP" > "$WORK/mk-allow"
  LC_ALL=$L "$SCRIPT" --allow-file "$WORK/mk-allow" "$WORK/lk-clean.txt" >/dev/null 2>"$WORK/err.txt"
  expect "marker with U+2003 inside the token is accepted under $L (#391)" 0 "$?"
done
printf 'bogus x\n' > "$WORK/mk-allow"
"$SCRIPT" --allow-file "$WORK/mk-allow" "$WORK/lk-clean.txt" >/dev/null 2>"$WORK/err.txt"
expect "the unknown-key message is exact and lists marker" "check-public-leaks: $WORK/mk-allow:1: unknown key 'bogus' (want root, prefix, marker, email or skip)" "$(cat "$WORK/err.txt")"

echo ""
echo "passed: $passed  failed: $failed"
[ "$failed" -eq 0 ]
