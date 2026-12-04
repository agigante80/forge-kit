#!/usr/bin/env bash
# Contract test for forge-host's forge-lib.sh (issues #62, #63). The library is driven with a
# stubbed forge_api standing in for the network layer (defined AFTER sourcing, so the real one
# is shadowed), a request log, and canned Forgejo responses. Covers:
#   - forge_issue_list (forgejo): concatenates ALL pages; a page SHORTER than the requested
#     limit but non-empty must NOT terminate the loop (server-side limit clamping, #62)
#   - forge_issue_list (forgejo): requests type=issues (PR exclusion is server-side)
#   - forge_issue_label (forgejo): resolves names across pages (#63 follow-up to the old
#     single-page ?limit=100 lookup), refuses the WHOLE call on any unresolvable name
#     (atomic, non-zero exit, stderr names the labels), zero-label repos get a distinct
#     message, and nothing is POSTed on refusal
#   - FORGE_DRY_RUN=1 sends nothing on either function
#   - #78: the config memo actually SAVES work (measured with a counting git on PATH), the
#     forgejo arm of forge_api behaviourally (200/404/401/500/transport/empty/multiline via a
#     stubbed curl), and the temp dir (created once, trapped when the caller has no trap,
#     removed on the normal path)
#   - #291: the suite points TMPDIR at its own scratch folder and asserts it is empty at the end
#   - #303: a failed file mktemp in forge_api_paginate or forge_issue_label still releases
#     the temp dir, and never removes a concurrent holder's file
# The github branches shell out to `gh` and are unchanged by #62/#63; they are exercised by
# real use, not stubbed here.
#
# NOT REACHABLE (#288), so no #287 isolation block: _forge_root's git-root search only finds a
# config file to READ, never a library to load, and every case that runs the real forge_api puts
# its own gh or curl stub first on PATH inside a subshell.
# Audited with TMPDIR inside this checkout and a failing, logging gh/curl shim first on PATH:
# 0 live calls.
set -uo pipefail

# Every case that wants one of these EXPORTS it inside its own subshell, so the suite must start
# from a known-clean environment. It did not, and the review measured what that cost: an ambient
# FORGE_DRY_RUN=1 fails 48 cases, FORGE_REMOTE=upstream fails 31, FORGE_PAGINATE_MAX_PAGES=2 fails
# 6, and FORGE_DEBUG=1 fails 1. The person most likely to have any of them exported is the one
# debugging forge-lib.sh, and each failure accuses the library rather than the environment.
# MC_LIB is this suite's own scratch-library switch (#319): exported ambiently it reroutes every
# mc_run and fails 13 cases. #331 widened the list to every public FORGE_* name forge-lib.sh reads,
# plus FORGEJO_TOKEN (its default token variable): a hostile six-variable environment failed 47 of
# 452 rows with the old four. _FORGE_CONF_PWD, _FORGE_FROM_FILE and _FORGE_TMPDIR need no entry,
# because forge-lib.sh unsets them each time it is sourced; the _FORGE_FILEVAL_* memo it does not,
# so it is cleared here. FORGE_LIB_UNDER_TEST is read just below on purpose and never unset. The
# "unset line covers forge-lib's names" row near the top keeps this line complete.
unset FORGE_API_URL FORGE_ALLOW_HTTP FORGE_BODY_FILTER FORGE_DEBUG FORGE_DRY_RUN FORGE_HOST FORGE_LEAK_GUARD_DIR FORGE_LEAK_SCAN FORGE_NO_GIT_CREDENTIALS FORGE_PAGINATE_MAX_PAGES FORGE_REMOTE FORGE_REPO FORGE_TOKEN FORGE_TOKEN_ENV FORGEJO_TOKEN MC_LIB
unset "${!_FORGE_FILEVAL_@}"
# #539: the opt-in leak scan is off for every row that is not about it, so a sentinel in the invoker's own repo cannot start a scanner under an existing row. The #539 section opts in per row.
export FORGE_LEAK_SCAN=0
HERE="$(cd "$(dirname "$0")" && pwd)"
LIB="${FORGE_LIB_UNDER_TEST:-$HERE/../plugins/forge-kit-devops/skills/forge-host/assets/forge-lib.sh}"
# #404 (closed as not reproduced, outcome 3): the "issue_list returned the wrong count on large
# pages" and "row recorder saw fewer rows than the counters" rows did not fail in a two-arm soak
# on 2026-10-02 at eb9eb08 (4 CPUs, 8 looping test-check-public-leaks.sh generators; 1-minute load
# 9.02, 6.56 and 8.86, i.e. 2.25, 1.64 and 2.21 x nproc, at or above the incident's 1.4 to 1.6 x):
# 20 of 20 clean with TMPDIR=$PWD/tmp and 20 of 20 clean with TMPDIR=$PWD/tmp/node_modules. 20
# clean runs bound the per-run failure rate at about 14% (95% confidence). That host had no sync
# client, so the leading hypothesis, a sync client (Syncthing) touching $T inside a synced
# checkout, was neither confirmed nor ruled out. $T still follows the caller's TMPDIR; a session
# in a synced checkout should point TMPDIR at a path its sync client ignores (for Syncthing,
# tmp/node_modules, which the folder's .stignore excludes). The crlf and own-region compose rows
# seen in the same incident were #378 (SIGPIPE from a pipe into grep -q under pipefail, fixed in
# 2ca549d); an unusable TMPDIR now exits 2 before any row (9ae20a3).
# Fail fast on an unusable TMPDIR (#404). Without this, a failed `mktemp -d` left T empty, every
# `$T/...` path became a path under `/`, and a run as root scattered its scratch there while the
# trap's `rm -rf ""` removed nothing (measured: rc 1 with the files left behind).
T=$(mktemp -d 2>/dev/null) && [ -n "$T" ] && [ -d "$T" ] \
  || { echo "test-forge-lib: cannot create scratch directory under ${TMPDIR:-/tmp}" >&2; exit 2; }
trap 'rm -rf "$T"' EXIT
# A dedicated TMPDIR inside $T (#291): every library temp dir lands here, so the final check can
# assert the suite removed what it made. $T's trap would hide a leak from an outside observer,
# which is why that check is load-bearing and must stay. It sees only temp dirs that honour
# TMPDIR: a hardcoded /tmp path in the library would leak past it.
mkdir "$T/tmp" || { echo "test-forge-lib: cannot create $T/tmp" >&2; exit 2; }
export TMPDIR="$T/tmp"
# #442: XDG_CONFIG_HOME and HOME point at the suite's own scratch, where no config exists until a
# case writes one, so a user's real config never decides a row. (The host allowlist is gone since
# #468; the stale-hosts-file rows write a forge/hosts here to prove the library never reads it.)
export XDG_CONFIG_HOME="$T/xdg" HOME="$T/home"; mkdir -p "$T/xdg" "$T/home"
pass=0; fail=0
ok()   { echo "  ok: $1"; printf '%s\n' "${1//$'\n'/\\n}" >> "$T/rows"; pass=$((pass+1)); }
bad()  { echo "  FAIL: $1"; printf '%s\n' "${1//$'\n'/\\n}" >> "$T/rows"; fail=$((fail+1)); }
expect() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (expected '$2', got '$3')"; fi; }

# --- #331: the unset line above covers every public FORGE_* name the library reads -------------
# unset_gaps <suite-file> <lib>: the public names in <lib> (anchored, so the _FORGE_* internals do
# not leak in as FORGE_TMPDIR and friends) missing from <suite-file>'s first `unset FORGE_` line.
unset_gaps() {
  local line; line=$(grep -m1 '^unset FORGE_' "$1")
  grep -oE '(^|[^A-Za-z0-9_])FORGE_[A-Z_]+' "$2" | sed -E 's/^[^F]//' | sort -u | while IFS= read -r n; do
    [[ " ${line#unset } " == *" $n "* ]] || printf '%s\n' "$n"; done
}
expect "#331: the unset line covers every public FORGE_* name forge-lib.sh reads" "" "$(unset_gaps "$HERE/test-forge-lib.sh" "$LIB")"
sed 's/^unset FORGE_API_URL /unset /' "$HERE/test-forge-lib.sh" > "$T/suite-mut.sh"
expect "#331: mutant: an unset line without FORGE_API_URL is named, and no _FORGE_* internal is" FORGE_API_URL "$(unset_gaps "$T/suite-mut.sh" "$LIB")"
{ cat "$LIB"; printf '%s\n' ': "${FORGE_NEW_KNOB:-}"'; } > "$T/lib-mut.sh"
expect "#331: mutant: a new public FORGE_* name in the library is named until it is unset" FORGE_NEW_KNOB "$(unset_gaps "$HERE/test-forge-lib.sh" "$T/lib-mut.sh")"

# --- #404: an unusable TMPDIR stops the suite before it writes anything -----------------------
# Only the suite's preamble (through the scratch-dir lines) is run, never the whole suite: a
# preamble that lost its guard must not be able to recurse into this file or write under `/`.
# `echo REACHED` stands in for the first row.
pre=$(sed -n '1,/^export TMPDIR="\$T\/tmp"$/p' "$HERE/test-forge-lib.sh")
pout=$(TMPDIR=/nonexistent_gate404 bash -c "$pre
echo REACHED" 2>&1); prc=$?
[ "$prc" = 2 ] && [[ $pout == *"test-forge-lib: cannot create scratch directory under /nonexistent_gate404"* ]] && [[ $pout != *REACHED* ]] \
  && ok "#404: an unusable TMPDIR exits 2 before any row, naming it" || bad "#404: unusable TMPDIR: rc $prc, out '$pout'"
pout=$(bash -c "$pre
echo REACHED" 2>&1); prc=$?
[ "$prc" = 0 ] && [[ $pout == *REACHED* ]] && ok "#404: a usable TMPDIR passes the guard" || bad "#404: usable TMPDIR: rc $prc, out '$pout'"
# Mutant: the guard reduced to the old bare `T=$(mktemp -d)`; run with T's paths sent under a
# scratch dir rather than `/`, so the guard-less preamble reaches its first row.
mpre=$(printf '%s\n' "$pre" | awk '/^T=\$\(mktemp -d 2>\/dev\/null\)/ { print "T=$(mktemp -d)"; skip = 1; next } skip { skip = 0; next } 1' \
  | sed 's|^mkdir "\$T/tmp" .*|mkdir -p "${T:-'"$T"'/mutroot}/tmp"|')
pout=$(TMPDIR=/nonexistent_gate404 bash -c "$mpre
echo REACHED" 2>&1); prc=$?
[[ $pout == *REACHED* ]] && ok "#404: mutant: without the guard the preamble runs on to its first row" \
  || bad "#404: mutant did not reach its first row (rc $prc, out '$pout')"

# Each case runs in a subshell: source the lib, shadow forge_api with the stub, act, assert.
# The stub logs every request to REQLOG and serves canned pages keyed on the query string.

# --- forge_issue_list pagination (#62) ---
(
  . "$LIB"
  REQLOG="$T/a.log"; : > "$REQLOG"
  export FORGE_HOST=forgejo FORGE_REPO=o/r
  forge_api() {
    echo "$1 $2" >> "$REQLOG"
    case "$2" in
      *"/issues?"*page=1*) printf '[{"number":1},{"number":2}]' ;;   # short page (2 < limit): clamp shape
      *"/issues?"*page=2*) printf '[{"number":3}]' ;;
      *"/issues?"*page=3*) printf '[]' ;;
      *) printf '[]' ;;
    esac
  }
  out=$(forge_issue_list) || exit 9
  len=$(printf '%s' "$out" | jq 'length')
  [ "$len" = 3 ] || exit 1
  grep -q 'type=issues' "$REQLOG" || exit 2
  exit 0
)
case $? in
  0) ok "issue_list concatenates all pages; short-but-nonempty page does not terminate (clamp-safe)";;
  1) bad "issue_list did not return all 3 issues across pages (#62 truncation)";;
  2) bad "issue_list dropped the type=issues PR exclusion";;
  *) bad "issue_list errored";;
esac

# --- forge_issue_list small repo: terminates (no infinite loop) and returns the page ---
(
  . "$LIB"
  export FORGE_HOST=forgejo FORGE_REPO=o/r
  forge_api() { case "$2" in *page=1*) printf '[{"number":1}]';; *) printf '[]';; esac; }
  out=$(forge_issue_list) || exit 9
  [ "$(printf '%s' "$out" | jq 'length')" = 1 ]
)
[ $? -eq 0 ] && ok "issue_list on a sub-page repo returns the single page and terminates" \
             || bad "issue_list on a sub-page repo"

# --- forge_issue_label: resolves across pages, POSTs resolved ids (#63 AC6) ---
(
  . "$LIB"
  REQLOG="$T/c.log"; : > "$REQLOG"
  export FORGE_HOST=forgejo FORGE_REPO=o/r
  forge_api() {
    echo "$1 $2 ${3-}" >> "$REQLOG"
    case "$1 $2" in
      "GET "*"/labels?"*page=1*) seq 1 50 | jq -sc 'map({name:("l"+tostring),id:.})' ;;
      "GET "*"/labels?"*page=2*) printf '[{"name":"bug","id":99}]' ;;
      "GET "*"/labels?"*)        printf '[]' ;;
      "POST "*)                  printf '{}' ;;
    esac
  }
  forge_issue_label 7 bug || exit 1
  grep -q '^POST /repos/o/r/issues/7/labels {"labels":\[99\]}' "$REQLOG" || exit 2
)
case $? in
  0) ok "issue_label resolves a name on label page 2 and POSTs its id";;
  1) bad "issue_label failed on a resolvable name found beyond page 1 (#63 AC6)";;
  2) bad "issue_label did not POST the resolved id";;
  *) bad "issue_label multi-page case errored";;
esac
# --- forge_issue_label under a caller's noclobber: the mktemp file is still written (#539 review round 2) ---
(
  set -C
  . "$LIB"
  REQLOG="$T/cn.log"; : > "$REQLOG"
  export FORGE_HOST=forgejo FORGE_REPO=o/r
  forge_api() {
    echo "$1 $2 ${3-}" >> "$REQLOG"
    case "$1 $2" in
      "GET "*"/labels?"*page=1*) printf '[{"name":"bug","id":3}]' ;;
      "GET "*"/labels?"*)        printf '[]' ;;
      "POST "*)                  printf '{}' ;;
    esac
  }
  err="$(forge_issue_label 7 bug 2>&1)" || exit 1
  [ -z "$err" ] || exit 3
  grep -q '^POST /repos/o/r/issues/7/labels {"labels":\[3\]}' "$REQLOG" || exit 2
)
case $? in
  0) ok "issue_label under noclobber still POSTs the resolved id, with nothing on stderr";;
  1) bad "issue_label failed on a resolvable name found beyond page 1 (#63 AC6)";;
  2) bad "issue_label did not POST the resolved id";;
  *) bad "issue_label multi-page case errored";;
esac

# --- forge_issue_label: unresolvable name refuses the WHOLE call, names it, POSTs nothing ---
(
  . "$LIB"
  REQLOG="$T/d.log"; : > "$REQLOG"
  export FORGE_HOST=forgejo FORGE_REPO=o/r
  forge_api() {
    echo "$1 $2" >> "$REQLOG"
    case "$1 $2" in
      "GET "*"/labels?"*page=1*) printf '[{"name":"bug","id":1}]' ;;
      "GET "*"/labels?"*)        printf '[]' ;;
      "POST "*)                  printf '{}' ;;
    esac
  }
  err=$(forge_issue_label 7 bug nosuchlabel 2>&1 >/dev/null); rc=$?
  [ "$rc" -ne 0 ]                          || exit 1
  grep -q 'nosuchlabel' <<< "$err" || exit 2
  ! grep -q '^POST' "$REQLOG"              || exit 3
)
case $? in
  0) ok "issue_label refuses atomically on an unresolvable name, names it, sends no POST";;
  1) bad "issue_label exited 0 despite an unresolvable name (#63: the silent-drop bug)";;
  2) bad "issue_label error does not name the failing label";;
  3) bad "issue_label POSTed despite refusing (not atomic)";;
  *) bad "issue_label unresolvable case errored";;
esac

# --- forge_issue_label: zero-label repo gets a distinct error, no POST ---
(
  . "$LIB"
  REQLOG="$T/e.log"; : > "$REQLOG"
  export FORGE_HOST=forgejo FORGE_REPO=o/r
  forge_api() {
    echo "$1 $2" >> "$REQLOG"
    case "$1 $2" in "GET "*"/labels?"*) printf '[]' ;; "POST "*) printf '{}' ;; esac
  }
  err=$(forge_issue_label 7 bug 2>&1 >/dev/null); rc=$?
  [ "$rc" -ne 0 ]                            || exit 1
  grep -qi 'no labels' <<< "$err"  || exit 2
  ! grep -q '^POST' "$REQLOG"                || exit 3
)
case $? in
  0) ok "issue_label on a zero-label repo errors with the distinct no-labels message";;
  1) bad "issue_label exited 0 on a zero-label repo (#63: fresh-repo silent no-op)";;
  2) bad "issue_label zero-label error is not distinct (should say the repo has no labels)";;
  3) bad "issue_label POSTed on a zero-label repo";;
  *) bad "issue_label zero-label case errored";;
esac

# --- forge_issue_list at scale: pages totalling well past the ~128KiB argv limit (F1) ---
# Accumulating pages via a jq --argjson argument dies at Linux MAX_ARG_STRLEN; one real page of
# template-v4-sized issues already sits near the ceiling, so pagination must not build argv.
(
  . "$LIB"
  export FORGE_HOST=forgejo FORGE_REPO=o/r
  PAD="$(head -c 1300 /dev/zero | tr '\0' x)"
  BIGPAGE="$(jq -nc --arg pad "$PAD" '[range(50)] | map({number:., body:$pad})')"
  forge_api() {   # ids derive from the page, or the #228 identical-page stop would end this at page 2
    case "$2" in
      *"/issues?"*page=1*|*"/issues?"*page=2*|*"/issues?"*page=3*) printf '%s' "$BIGPAGE" | jq -c --argjson pg "${2##*page=}" 'map(.number += 50*($pg-1))' ;;
      *) printf '[]' ;;
    esac
  }
  out=$(forge_issue_list) || exit 1
  [ "$(printf '%s' "$out" | jq 'length')" = 150 ] || exit 2
)
case $? in
  0) ok "issue_list survives pages totalling ~200KB (no argv-limit accumulation)";;
  1) bad "issue_list hard-failed on large pages (argv MAX_ARG_STRLEN, the E2BIG regression)";;
  2) bad "issue_list returned the wrong count on large pages";;
  *) bad "issue_list large-page case errored";;
esac

# --- forge_issue_label: org-level labels resolve (repo list alone is not the label universe) ---
(
  . "$LIB"
  REQLOG="$T/g.log"; : > "$REQLOG"
  export FORGE_HOST=forgejo FORGE_REPO=o/r
  forge_api() {
    echo "$1 $2 ${3-}" >> "$REQLOG"
    case "$1 $2" in
      "GET /repos/"*"/labels?"*page=1*) printf '[{"name":"bug","id":1}]' ;;
      "GET /orgs/"*"/labels?"*page=1*)  printf '[{"name":"org-wide","id":42}]' ;;
      "GET "*"/labels?"*)               printf '[]' ;;
      "POST "*)                         printf '{}' ;;
    esac
  }
  forge_issue_label 7 org-wide || exit 1
  grep -q '^POST /repos/o/r/issues/7/labels {"labels":\[42\]}' "$REQLOG" || exit 2
)
case $? in
  0) ok "issue_label resolves an org-level label and POSTs its id (id distinct from the issue number)";;
  1) bad "issue_label refused a valid org-level label (repo list treated as the whole universe)";;
  2) bad "issue_label did not POST the org label id";;
  *) bad "issue_label org-label case errored";;
esac

# --- forge_issue_label: an EMPTY-STRING name must be refused, not slip past the gate ---
# join(" ") of [""] is "", so a string-emptiness gate reads an empty name as "nothing missing"
# and would POST [null, ...]: the silent-partial class again, reached by an argv quoting slip.
(
  . "$LIB"
  REQLOG="$T/h.log"; : > "$REQLOG"
  export FORGE_HOST=forgejo FORGE_REPO=o/r
  forge_api() {
    echo "$1 $2" >> "$REQLOG"
    case "$1 $2" in
      "GET "*"/labels?"*page=1*) printf '[{"name":"bug","id":1}]' ;;
      "GET "*"/labels?"*)        printf '[]' ;;
      "POST "*)                  printf '{}' ;;
    esac
  }
  err=$(forge_issue_label 7 "" bug 2>&1 >/dev/null); rc=$?
  [ "$rc" -ne 0 ]             || exit 1
  ! grep -q '^POST' "$REQLOG" || exit 2
)
case $? in
  0) ok "issue_label refuses an empty-string name (no null id ever POSTed)";;
  1) bad "issue_label accepted an empty-string name (refusal gate bypass, POSTs null ids)";;
  2) bad "issue_label POSTed despite an empty-string name";;
  *) bad "issue_label empty-name case errored";;
esac

# --- forge_issue_comments (#192): ALL pages, in order, so a round count cannot stop at page 1 ---
# 31 comments across a 30-item page and a 1-item page. The count-gate-rounds helper counts these,
# and a count that stopped at the first page would read round 31 as round 30 for ever after.
(
  . "$LIB"
  REQLOG="$T/c.log"; : > "$REQLOG"
  export FORGE_HOST=forgejo FORGE_REPO=o/r
  forge_api() {
    echo "$1 $2" >> "$REQLOG"
    case "$2" in
      */issues/42/comments?*page=1*) jq -nc '[range(1;31) | {id: ., body: ("c" + tostring)}]' ;;
      */issues/42/comments?*page=2*) printf '[{"id":31,"body":"c31"}]' ;;
      */issues/42/comments?*)        printf '[]' ;;
      *) printf '[]' ;;
    esac
  }
  out=$(forge_issue_comments 42) || exit 9
  [ "$(printf '%s' "$out" | jq 'length')" = 31 ] || exit 1
  [ "$(printf '%s' "$out" | jq -r '.[30].body')" = c31 ] || exit 2
  grep -q '/issues/42/comments' "$REQLOG" || exit 3
  exit 0
)
case $? in
  0) ok "issue_comments returns all 31 comments across two pages, in order (#192)";;
  1) bad "issue_comments did not return all 31 comments (stopped at a page boundary)";;
  2) bad "issue_comments returned the comments out of order";;
  3) bad "issue_comments did not request the issue's comments path";;
  *) bad "issue_comments errored (function missing?)";;
esac

# --- pagination: an EMPTY 200 body mid-run is an ERROR, not a silent end-of-list ---
(
  . "$LIB"
  export FORGE_HOST=forgejo FORGE_REPO=o/r
  forge_api() { case "$2" in *page=1*) printf '[{"number":1}]';; *) printf '';; esac; }
  out=$(forge_issue_list 2>/dev/null); rc=$?
  [ "$rc" -ne 0 ]
)
[ $? -eq 0 ] && ok "paginate treats an empty response body as an error, not completion"              || bad "paginate silently truncated on an empty 200 body (rc 0, partial list)"

# --- pagination: a NON-ARRAY 200 body (error object) is an ERROR, not counted by key ---
(
  . "$LIB"
  export FORGE_HOST=forgejo FORGE_REPO=o/r
  forge_api() { printf '{"message":"temporarily unavailable"}'; }
  out=$(forge_issue_list 2>/dev/null); rc=$?
  [ "$rc" -ne 0 ]
)
[ $? -eq 0 ] && ok "paginate treats a non-array body as an error (jq length on an object counts keys)"              || bad "paginate accepted a non-array body (object keys counted as items)"

bounded() {  # bounded <secs> <cmd...>: cmd in its own process group; 124 if the bound kills it.
  # The leak-guard suite's helper, copied for the reason its header gives: stock macOS ships no
  # GNU `timeout`, and a suite that dies on a contributor's laptop gets deleted rather than fixed.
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
# COPIES (#261): this helper is defined three times. scripts/test-check-public-leaks.sh holds the
# original, with the same body and notes, and records why there is no lockstep guard or shared
# helper; scripts/test-check-contributor-docs.sh is deliberately divergent (plain TERM at the
# bound, no KILL escalation, an INT/TERM trap, every status >= 128 read as 124), though its
# early-return watcher kill is KILL like this one's (#605). A change to the
# signals, the watcher or these notes here means checking the other two.

# --- #315: bounded() keeps another signal's status instead of reading it as the bound's 124 ---
bounded 10 sh -c 'kill -USR1 $$' >/dev/null 2>&1
rc=$?
[ "$rc" -eq $((128 + $(kill -l USR1))) ] && ok "bounded keeps a self-SIGUSR1 at 128 + USR1 rather than reading it as 124" || bad "bounded mapped a self-SIGUSR1 to $rc (expected 128 + USR1, not the bound's 124)"

# #402: the escalation, and the watcher is gone after an early return. Each row has its mutant here,
# built from `declare -f bounded` (bash's own reformatting, so the anchors are bash's, not this
# file's): the KILL escalation removed, the watcher kill removed, and the watcher spawned after
# `set +m` (not its own group, so the kill misses it). The stdio detach alone is not a mutant: the
# watcher kill already ends the capture, so removing only the detach is equivalent (#315 measured
# 0 s), and the prompt-capture row above pins only the both-safeguards-removed form.
# MUTANTS (2026-10-01, #402; re-run for #411): all three killed; the escalation mutant costs about 8 s.
# #411: the watchers are found by their exact `sleep <secs>` text, so every copy of this suite used to
# count and kill every other copy's (a shared literal 53): under 4 parallel copies a mutant row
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
RDY605="$T/rdy605"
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
# b_kill classifies b_noesc first (#330). The case sends its stderr to /dev/null and leaves no log,
# so the classification is mutant_crash_reason_live on a build file written from `declare -f
# b_noesc`, under $T and never under $T/tmp, and removed at once (the #291 row needs $T/tmp empty).
. "$HERE/mutant-crash.sh"
# b_live: the build bounds a plain command, 124 at the bound and 0 on a quick exit, with no stderr.
b_live() {
  local e r
  e="$(b_noesc 1 sleep 5 2>&1 >/dev/null)"; r=$?; printf '%s' "$e" >&2
  [ "$r" = 124 ] && [ -z "$e" ] || return 1
  e="$(b_noesc 5 true 2>&1 >/dev/null)"; r=$?; printf '%s' "$e" >&2
  [ "$r" = 0 ] && [ -z "$e" ]
}
b_kill() {  # b_kill <name>: the escalation case on b_noesc, classified, then its kill
  local rc why bf="$T/b-kill-$1.sh"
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
# the != 137 kill would credit. bmut and b_kill run in $( ), so the counters and the redefined
# b_noesc stay in the subshell; its inner row reaches $T/rows under its own name, crash-control-402,
# so no row text repeats (#370). The capture is not echoed.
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

# --- pagination cap survives a NON-NUMERIC override (a junk cap must not mean no cap) ---
(
  . "$LIB"
  export FORGE_HOST=forgejo FORGE_REPO=o/r FORGE_PAGINATE_MAX_PAGES=junk
  # non-empty forever, with a DISTINCT id per page so the #228 identical-page stop cannot end it:
  # only the cap can stop this
  out=$(bounded 30 bash -c '
    . "'"$LIB"'"
    export FORGE_HOST=forgejo FORGE_REPO=o/r FORGE_PAGINATE_MAX_PAGES=junk
    forge_api() { printf "[{\"number\":%s}]" "${2##*page=}"; }
    forge_issue_list 2>/dev/null
  '); rc=$?
  exit "$rc"   # 2 is a `return 2`, as the page cap gives (not unique, accepted in #315)
)
rc=$?
[ "$rc" -eq 2 ] && ok "a non-numeric FORGE_PAGINATE_MAX_PAGES falls back to the default cap (errors, no spin)"              || bad "a non-numeric page cap disabled the spin guard (rc $rc; expected 2, 124 means timed out, 128+n means died of signal n)"

# --- #228: a host that IGNORES page returns the same page for ever; stop on the same KEYS -------
# Forgejo's per-issue comments endpoint returns the whole list whatever page= says (go-gitea
# #6132), so no page is ever empty and v16 spun to the cap: 500 requests, seventeen minutes,
# then rc 2 and count-gate-rounds read `unknown`. The stop compares stable keys, not bytes.
(
  . "$LIB"
  REQLOG="$T/ign.log"; : > "$REQLOG"
  export FORGE_HOST=forgejo FORGE_REPO=o/r FORGE_PAGINATE_MAX_PAGES=3   # red takes seconds, not minutes
  forge_api() { echo "$1 $2" >> "$REQLOG"; printf '[{"id":13725,"body":"a"},{"id":13734,"body":"b"}]'; }
  out=$(forge_issue_comments 104 2>"$T/ign.err") || exit 9
  [ "$(printf '%s' "$out" | jq 'length')" = 2 ] || exit 1
  [ "$(grep -c comments "$REQLOG")" = 2 ] || exit 2
  # #524: the comments endpoint is the documented unpaged one, so the stop is silent here
  [ ! -s "$T/ign.err" ] || exit 3
  exit 0
)
case $? in
  0) ok "paginate stops after one identical page on a host that ignores page= (#228), and says nothing on the unpaged comments path (#524)";;
  1) bad "paginate returned the identical page more than once (accumulated before comparing)";;
  2) bad "paginate made more than two requests on an identical page (did not stop)";;
  3) bad "paginate printed a line for the identical page on the issue comments path (#524)";;
  *) bad "paginate ran to the cap on an identical page (#228 spin)";;
esac

# --- #228: same keys, different bytes: a volatile field must not defeat the stop ----------------
(
  . "$LIB"
  REQLOG="$T/vol.log"; : > "$REQLOG"
  export FORGE_HOST=forgejo FORGE_REPO=o/r FORGE_PAGINATE_MAX_PAGES=3
  forge_api() { echo "$1 $2" >> "$REQLOG"; local c; c=$(wc -l < "$REQLOG" | tr -d " "); printf '[{"id":1,"updated_at":"t%s"},{"id":2,"updated_at":"t%s"}]' "$c" "$c"; }
  out=$(forge_api_paginate /repos/o/r/issues/1/comments 2>"$T/vol.err") || exit 9
  [ "$(printf '%s' "$out" | jq 'length')" = 2 ] || exit 1
  [ "$(wc -l < "$REQLOG" | tr -d " ")" = 2 ] || exit 2
  [ ! -s "$T/vol.err" ] || exit 3   # #524: silent on the comments path
  exit 0
)
case $? in
  0) ok "paginate's identical-page stop compares keys, so a volatile updated_at does not defeat it (silent on the comments path, #524)";;
  1) bad "paginate returned duplicated rows when only a volatile field differed";;
  2) bad "paginate kept requesting when only a volatile field differed (byte comparison)";;
  3) bad "the volatile-field stop printed a line on the issue comments path (#524)";;
  *) bad "paginate ran to the cap when only a volatile field differed";;
esac

# --- #228 keeps #62: a short non-empty page is a FULL page on a clamped host, never a stop ------
(
  . "$LIB"
  REQLOG="$T/clamp.log"; : > "$REQLOG"
  # FORGE_DEBUG=1 because #236 gated the ordinary end-of-list line. The grep below is NOT
  # removed: it is the only observable distinguishing an empty-page end from an identical-page
  # stop, so deleting it would silently weaken the regression signal this case exists to be.
  export FORGE_HOST=forgejo FORGE_REPO=o/r FORGE_DEBUG=1
  forge_api() { echo "$1 $2" >> "$REQLOG"; case "$2" in *page=1*) printf '[{"id":1},{"id":2}]';; *page=2*) printf '[{"id":3}]';; *) printf '[]';; esac; }
  out=$(forge_api_paginate /repos/o/r/x 2>"$T/clamp.err") || exit 9
  [ "$(printf '%s' "$out" | jq 'length')" = 3 ] || exit 1
  [ "$(wc -l < "$REQLOG" | tr -d " ")" = 3 ] || exit 2
  grep -q 'empty page' "$T/clamp.err" || exit 3
  grep -q 'identical page' "$T/clamp.err" && exit 4
  exit 0
)
case $? in
  0) ok "a short non-empty page still does not terminate beside the identical-page stop (#62 holds), and stderr says empty page";;
  1) bad "paginate truncated after a short page (the length < limit rule crept back in)";;
  2) bad "paginate made the wrong number of requests on a 2-1-0 sequence";;
  3) bad "the ordinary empty-page end did not say so on stderr";;
  4) bad "an ordinary end was reported as an identical-page stop";;
  *) bad "clamp case errored";;
esac

# --- #236: the ORDINARY end of a list is silent by default and speaks under FORGE_DEBUG=1 -------
(
  . "$LIB"
  export FORGE_HOST=forgejo FORGE_REPO=o/r
  forge_api() { case "$2" in *page=1*) printf '[{"id":1}]';; *) printf '[]';; esac; }
  out=$(forge_api_paginate /repos/o/r/x 2>"$T/quiet.err") || exit 9
  [ "$(printf '%s' "$out" | jq 'length')" = 1 ] || exit 1
  [ -s "$T/quiet.err" ] && exit 2
  exit 0
)
case $? in
  0) ok "the ordinary end of a list says NOTHING by default, so a /phase read opens with no noise";;
  1) bad "the quiet path returned the wrong rows";;
  2) bad "the ordinary end-of-list line is still unconditional (FORGE_DEBUG did not gate it)";;
  *) bad "the quiet case errored";;
esac
(
  . "$LIB"
  export FORGE_HOST=forgejo FORGE_REPO=o/r FORGE_DEBUG=1
  forge_api() { case "$2" in *page=1*) printf '[{"id":1}]';; *) printf '[]';; esac; }
  out=$(forge_api_paginate /repos/o/r/x 2>"$T/loud.err") || exit 9
  grep -q 'empty page 2: end of /repos/o/r/x' "$T/loud.err" || exit 1
  exit 0
)
[ $? -eq 0 ] && ok "and names the page and the path under FORGE_DEBUG=1" || bad "FORGE_DEBUG=1 did not bring the end-of-list line back"
for v in 0 no "" 2; do
  (
    . "$LIB"
    export FORGE_HOST=forgejo FORGE_REPO=o/r FORGE_DEBUG="$v"
    forge_api() { case "$2" in *page=1*) printf '[{"id":1}]';; *) printf '[]';; esac; }
    forge_api_paginate /repos/o/r/x >/dev/null 2>"$T/v.err" || exit 9
    [ -s "$T/v.err" ] && exit 1
    exit 0
  )
  # `= 1` and not `!= 0`, the shape FORGE_DRY_RUN uses at every guard in the library: under `!= 0`
  # the value `no` would turn debugging ON, which is the opposite of what typing it means.
  rc=$?   # captured BEFORE the case below, which would otherwise overwrite it and make this row vacuous
  case "$v" in
    no|2) why=", which is what tells = 1 from != 0" ;;
    *)    why="" ;;   # 0 and empty are quiet under BOTH spellings, so they pin nothing about the test
  esac
  [ "$rc" -eq 0 ] && ok "FORGE_DEBUG=${v:-<empty>} is quiet$why" || bad "FORGE_DEBUG=${v:-<empty>} was treated as truthy"
done
(
  . "$LIB"
  export FORGE_HOST=forgejo FORGE_REPO=o/r FORGE_DEBUG=1
  forge_api() { printf '[{"id":1}]'; }
  export FORGE_PAGINATE_MAX_PAGES=3
  out=$(forge_api_paginate /repos/o/r/x 2>"$T/anom.err"); rc=$?
  [ "$rc" = 0 ] || exit 2
  [ "$(printf '%s' "$out" | jq 'length')" = 1 ] || exit 3
  grep -q 'identical page' "$T/anom.err" || exit 1
  exit 0
)
case $? in
  0) ok "the identical-page anomaly still speaks under FORGE_DEBUG=1: the flag adds lines, never removes one";;
  1) bad "FORGE_DEBUG changed the identical-page line";;
  2) bad "the identical-page stop stopped returning 0";;
  3) bad "the identical-page stop returned the wrong number of rows";;
  *) bad "the identical-page case errored";;
esac
(
  . "$LIB"
  export FORGE_HOST=forgejo FORGE_REPO=o/r FORGE_PAGINATE_MAX_PAGES=3
  # A distinct id per page, so the identical-page stop cannot end it and only the cap can. Three
  # requests reach a cap of 3, so this needs no bound and no timeout.
  forge_api() { printf '[{"id":%s}]' "${2##*page=}"; }
  forge_api_paginate /repos/o/r/x >/dev/null 2>"$T/cap.err"; rc=$?
  [ "$rc" = 2 ] || exit 1
  grep -q 'exceeded 3 pages' "$T/cap.err" || exit 2
  exit 0
)
case $? in
  0) ok "the cap's rc-2 line is NOT gated either, so BOTH walk-ended-early lines speak without FORGE_DEBUG";;
  1) bad "the cap path stopped returning 2";;
  2) bad "the cap rc-2 line was gated behind FORGE_DEBUG as well";;
  *) bad "the cap case errored";;
esac
(
  . "$LIB"
  export FORGE_HOST=forgejo FORGE_REPO=o/r
  forge_api() { printf 'not-an-array'; }
  forge_api_paginate /repos/o/r/x >/dev/null 2>"$T/rc2.err"; rc=$?
  [ "$rc" = 2 ] || exit 1
  grep -q 'non-array or empty response' "$T/rc2.err" || exit 2
  exit 0
)
case $? in
  0) ok "an rc-2 error line is NOT gated, because a walk that could not continue is never noise";;
  1) bad "the non-array path stopped returning 2";;
  2) bad "the rc-2 error line was gated behind FORGE_DEBUG as well";;
  *) bad "the rc-2 case errored";;
esac

# --- #228: rows without a stable key fall back to bytes rather than stopping on nothing ----------
(
  . "$LIB"
  export FORGE_HOST=forgejo FORGE_REPO=o/r FORGE_PAGINATE_MAX_PAGES=3
  forge_api() { case "$2" in *page=1*) printf '[{"x":"a"}]';; *page=2*) printf '[{"x":"b"}]';; *) printf '[]';; esac; }
  out=$(forge_api_paginate /y 2>/dev/null) || exit 9
  [ "$(printf '%s' "$out" | jq 'length')" = 2 ]
)
[ $? -eq 0 ] && ok "keyless rows that differ are not read as identical (null keys are not equal keys)" \
  || bad "keyless rows stopped the paginator early (null == null read as identical)"

# --- forge_api_paginate directly under dry-run: prints [] and sends nothing real ---
(
  . "$LIB"
  export FORGE_HOST=forgejo FORGE_REPO=o/r FORGE_API_URL=https://forge.example FORGE_DRY_RUN=1
  forge_api() { printf '[{"number":1}]'; }
  out=$(forge_api_paginate "/repos/o/r/milestones" 2>/dev/null) || exit 1
  [ "$out" = "[]" ] || exit 2
)
case $? in
  0) ok "paginate under dry-run prints [] (direct callers like dep-auditor stay side-effect free)";;
  *) bad "paginate dry-run case (rc=$?)";;
esac

# --- FORGE_DRY_RUN: nothing is sent by either function ---
(
  . "$LIB"
  REQLOG="$T/f.log"; : > "$REQLOG"
  export FORGE_HOST=forgejo FORGE_REPO=o/r FORGE_API_URL=https://forge.example FORGE_DRY_RUN=1
  forge_api() { echo "$1 $2" >> "$REQLOG"; printf '[]'; }   # must never be reached for writes
  forge_issue_list  >/dev/null 2>&1 || exit 1
  forge_issue_label 7 bug 2>/dev/null || exit 2
  ! grep -q '^POST' "$REQLOG" || exit 3
)
case $? in
  0) ok "dry-run sends no writes from issue_list or issue_label";;
  *) bad "dry-run case (rc=$?)";;
esac

# --- #268: the REAL forge_api (not the stub) short-circuits a GET too, on both hosts -----------
# Docs described FORGE_DRY_RUN=1 as a send-side switch; forge_issue_view under it must return
# empty stdout with rc 0 and never invoke gh or curl. A mutant moving the check in forge_api
# below the host `case`, or restricting it to non-GET methods, must fail this case.
BIN="$T/dry-run-bin"; mkdir -p "$BIN"
cat > "$BIN/gh"   <<'EOF'
#!/bin/sh
echo "gh should not run under FORGE_DRY_RUN=1: $*" >&2
exit 99
EOF
cat > "$BIN/curl" <<'EOF'
#!/bin/sh
echo "curl should not run under FORGE_DRY_RUN=1: $*" >&2
exit 99
EOF
chmod +x "$BIN/gh" "$BIN/curl"
(
  . "$LIB"
  export PATH="$BIN:$PATH" FORGE_HOST=github FORGE_REPO=o/r FORGE_DRY_RUN=1
  out=$(forge_issue_view 268 2>"$T/gh-dry.err"); rc=$?
  [ "$rc" -eq 0 ] || exit 1
  [ -z "$out" ] || exit 2
  grep -qx '\[dry-run\] GET https://api.github.com/repos/o/r/issues/268' "$T/gh-dry.err" || exit 3
)
case $? in
  0) ok "real forge_api: a GET under dry-run (github) returns empty stdout, rc 0, and never calls gh";;
  1) bad "real forge_api: github dry-run GET did not return rc 0";;
  2) bad "real forge_api: github dry-run GET returned non-empty stdout";;
  *) bad "real forge_api: github dry-run GET stderr did not match (gh may have been invoked)";;
esac
(
  . "$LIB"
  export PATH="$BIN:$PATH" FORGE_HOST=forgejo FORGE_REPO=o/r FORGE_API_URL=https://forge.example FORGE_DRY_RUN=1
  out=$(forge_issue_view 268 2>"$T/fj-dry.err"); rc=$?
  [ "$rc" -eq 0 ] || exit 1
  [ -z "$out" ] || exit 2
  grep -qx '\[dry-run\] GET https://forge.example/api/v1/repos/o/r/issues/268' "$T/fj-dry.err" || exit 3
)
case $? in
  0) ok "real forge_api: a GET under dry-run (forgejo) returns empty stdout, rc 0, and never calls curl";;
  1) bad "real forge_api: forgejo dry-run GET did not return rc 0";;
  2) bad "real forge_api: forgejo dry-run GET returned non-empty stdout";;
  *) bad "real forge_api: forgejo dry-run GET stderr did not match (curl may have been invoked)";;
esac
(
  . "$LIB"
  REALBIN="$T/real-gh-bin"; mkdir -p "$REALBIN"
  export PATH="$REALBIN:$PATH" FORGE_HOST=github FORGE_REPO=o/r FORGE_DRY_RUN=0
  cat > "$REALBIN/gh" <<'EOF'
#!/bin/sh
printf '{"number":268,"body":"x"}'
EOF
  chmod +x "$REALBIN/gh"
  out=$(forge_issue_view 268 2>"$T/gh-real.err"); rc=$?
  [ "$rc" -eq 0 ] || exit 1
  [ "$out" = '{"number":268,"body":"x"}' ] || exit 2
  ! [ -s "$T/gh-real.err" ] || exit 3
)
case $? in
  0) ok "real forge_api: FORGE_DRY_RUN=0 reaches gh and returns the real body, proving the suppression is the flag's doing";;
  1) bad "real forge_api: FORGE_DRY_RUN=0 GET did not return rc 0";;
  2) bad "real forge_api: FORGE_DRY_RUN=0 GET did not return the stubbed body";;
  *) bad "real forge_api: FORGE_DRY_RUN=0 GET printed an unexpected [dry-run] line";;
esac
# The GET cases above are the ticket's documented fact; a POST case is added too (gate round 1
# advisory), since forge_api's early return sits before its host `case` for every method, not GET
# alone, and the existing "sends no writes" case above stubs forge_api itself rather than exercising it.
(
  . "$LIB"
  export PATH="$BIN:$PATH" FORGE_HOST=github FORGE_REPO=o/r FORGE_DRY_RUN=1
  out=$(forge_issue_comment 268 "hi" 2>"$T/gh-post-dry.err"); rc=$?
  [ "$rc" -eq 0 ] || exit 1
  [ -z "$out" ] || exit 2
  grep -q '^\[dry-run\] POST https://api.github.com/repos/o/r/issues/268/comments' "$T/gh-post-dry.err" || exit 3
)
case $? in
  0) ok "real forge_api: a POST under dry-run (github) is also short-circuited, and never calls gh";;
  1) bad "real forge_api: github dry-run POST did not return rc 0";;
  2) bad "real forge_api: github dry-run POST returned non-empty stdout";;
  *) bad "real forge_api: github dry-run POST stderr did not match (gh may have been invoked)";;
esac

# --- #78.1: the config is resolved ONCE per process, not once per call -------------------------
# Every page used to re-run _forge_load_conf about four times (forge_host, forge_api_base,
# _forge_token), each a `git rev-parse` plus a fork per config line.
# The OBSERVABLE consequence of memoizing is that a mid-process change to the file is not picked
# up for the same root. Asserting that is the only way to distinguish a memo from no memo; an
# earlier version of this test checked that the guard variable was merely SET, which is true
# whether or not the memo is honoured, and a mutant deleting the guard survived it.
(
  . "$LIB"
  mkdir -p "$T/memo"
  _forge_root() { printf '%s' "$T/memo"; }
  printf 'FORGE_HOST=forgejo\nFORGE_REPO=a/one\n' > "$T/memo/.forge.conf"
  unset FORGE_REPO FORGE_HOST _FORGE_CONF_PWD
  _forge_load_conf; first="${FORGE_REPO:-}"
  printf 'FORGE_HOST=forgejo\nFORGE_REPO=b/two\n' > "$T/memo/.forge.conf"
  unset FORGE_REPO
  _forge_load_conf; second="${FORGE_REPO:-}"
  [ "$first" = a/one ] && [ -z "$second" ]
)
[ $? -eq 0 ] && ok "the config file is parsed ONCE per root, so a mid-process edit is not re-read (#78.1)" \
  || bad "config load is memoized (#78.1)"

# The memo must actually SAVE work, not merely be present. This measures it the way the round-1
# review did, with a counting `git` on PATH: an earlier version guarded on the resolved root, which
# runs `git rev-parse` BEFORE the guard, so it cost the same 25 calls it was meant to remove.
(
  M="$T/measure"; mkdir -p "$M/bin"; ( cd "$M" && git init -q . )
  printf 'FORGE_HOST=forgejo\nFORGE_REPO=o/r\n' > "$M/.forge.conf"
  printf '#!/bin/sh\necho x >> "$GITLOG"\nexec %s "$@"\n' "$(command -v git)" > "$M/bin/git"; chmod +x "$M/bin/git"
  printf '#!/bin/sh\nn=$(cat "$PAGEC" 2>/dev/null||echo 0);n=$((n+1));echo $n>"$PAGEC"\nif [ $n -le 5 ]; then printf "[{\\"id\\":$n}]\\n200"; else printf "[]\\n200"; fi\n' > "$M/bin/curl"
  chmod +x "$M/bin/curl"; : > "$M/gitlog"; : > "$M/pagec"
  # #442: the URL and the token name are EXPORTED, because a file-supplied name may not be TK; it
  # would refuse before page 1 and the row would pass on zero git calls. Each page is distinct ($n), so the identical-page stop cannot end
  # the walk early, and pagec must read 6.
  ( export PATH="$M/bin:$PATH" GITLOG="$M/gitlog" PAGEC="$M/pagec" TK=tok FORGE_API_URL=https://x/api/v1 FORGE_TOKEN_ENV=TK
    cd "$M" && . "$LIB" && forge_api_paginate "/repos/o/r/labels" >/dev/null 2>&1 )
  n=$(wc -l < "$M/gitlog" | tr -d ' ')
  [ "$n" -le 3 ] && [ "$(cat "$M/pagec")" = 6 ]
)
[ $? -eq 0 ] && ok "the memo actually saves work: a 6-page paginate makes <=3 git calls (#78.1)" \
  || bad "the memo saves work (a 6-page paginate should make <=3 git calls)"

# --- #78.2: the HTTP status is surfaced, not flattened into exit 22 ----------------------------
# `curl -f` collapsed every >=400 into exit 22 with no body and no status, so a caller could not
# tell 404 (an org with no labels: fine) from 401 or 500 (a real failure).
grep -qE '^[^#]*curl -f' "$LIB" && bad "no curl -f INVOCATION remains (it flattens the status)" \
  || ok "no curl -f invocation remains (it flattens the status)"
grep -q 'return 44' "$LIB" && ok "forge_api reports 404 as exit 44, a channel that survives \$( ) (#78.2)" \
  || bad "forge_api reports the status as an exit code"
# forge_issue_label must treat an org 404 as ordinary and anything else as flagged.
(
  . "$LIB"
  export FORGE_HOST=forgejo FORGE_REPO=o/r
  forge_api() { case "$2" in *"/repos/"*) printf '[{"id":1,"name":"bug"}]' ;; *) return 1 ;; esac; }
  forge_api_paginate() {
    case "$1" in
      /orgs/*) return 44 ;;
      *) printf '[{"id":1,"name":"bug"}]' ;;
    esac
  }
  err=$(forge_issue_label 7 nope 2>&1 >/dev/null)
  grep -q 'org-level labels could not be listed' <<< "$err" && exit 1 || exit 0
)
[ $? -eq 0 ] && ok "an org 404 is not reported as an org-access failure (#78.2)" \
  || bad "org 404 is treated as ordinary"
(
  . "$LIB"
  export FORGE_HOST=forgejo FORGE_REPO=o/r
  forge_api_paginate() {
    case "$1" in
      /orgs/*) return 22 ;;
      *) printf '[{"id":1,"name":"bug"}]' ;;
    esac
  }
  err=$(forge_issue_label 7 nope 2>&1 >/dev/null)
  grep -q 'org-level labels could not be listed' <<< "$err"
)
[ $? -eq 0 ] && ok "an org 401 IS reported as an org-access failure (#78.2)" \
  || bad "org 401 is flagged"

# --- #78.3: one temp dir per process, and no leak on a signal ----------------------------------
grep -q 'mktemp)' "$LIB" && bad "no bare per-call mktemp files remain (#78.3)" \
  || ok "no bare per-call mktemp files remain (#78.3)"
# The helper must SET a variable, never print a path: a caller reading it with $( ) would run it
# in a subshell, discarding both the assignment and the trap, so every call would leak a dir.
# (The grep that used to sit here searched for the name of a function the library defines, so it
# could only fail once ten other tests already had. The behavioural cases below replace it.)
# And it must not clobber a caller's existing EXIT trap.
(
  . "$LIB"
  trap 'printf CALLER' EXIT
  _forge_tmp_init
  t=$(trap -p EXIT)
  rm -rf "${_FORGE_TMPDIR-}"          # this case makes a dir and no file, so clean it here
  case "$t" in *CALLER*) exit 0 ;; *) exit 1 ;; esac
)
[ $? -eq 0 ] && ok "a caller's existing EXIT trap is not overwritten (#78.3)" \
  || bad "caller EXIT trap preserved"

# --- #78.2 BEHAVIOURAL: drive forge_api's forgejo arm with a stubbed curl on PATH ---------------
# Round 1 of this change had only source greps here, two of which could not fail (one grepped for
# the name of a function the library defines; one was satisfied by a comment). Nine of twelve
# mutations survived. These drive the real code path.
api_case() {  # api_case <desc> <curl-output> <expected-rc> <expected-stdout>
  local d="$1" out="$2" want_rc="$3" want_body="$4" A; A="$T/api"; rm -rf "$A"; mkdir -p "$A/bin"
  printf '#!/bin/sh\nprintf %s "$CURLOUT"\n' "'%s'" > "$A/bin/curl"; chmod +x "$A/bin/curl"
  got=$( export PATH="$A/bin:$PATH" CURLOUT="$out" FORGE_HOST=forgejo FORGE_REPO=o/r \
                FORGE_API_URL=https://x/api/v1 FORGE_TOKEN_ENV=TK TK=tok
         . "$LIB" 2>/dev/null; forge_api GET /repos/o/r/x 2>/dev/null ); rc=$?
  if [ "$rc" = "$want_rc" ] && [ "$got" = "$want_body" ]; then ok "$d"
  else bad "$d (rc=$rc want $want_rc; body=[$got] want [$want_body])"; fi
}
api_case "a 200 returns the body and exit 0"            '{"a":1}
200' 0 '{"a":1}'
api_case "a 404 returns 44, the ordinary not-found code" '{"message":"Not Found"}
404' 44 '{"message":"Not Found"}'
api_case "a 401 returns 22, distinct from 404"           '{"message":"Bad credentials"}
401' 22 '{"message":"Bad credentials"}'
api_case "a 500 returns 22"                              'boom
500' 22 'boom'
api_case "an empty 200 body is returned as empty"        '
200' 0 ''
api_case "a body containing newlines survives the split" 'line1
line2
200' 0 'line1
line2'

# A TRANSPORT failure must surface curl's own exit code, not be flattened into 22. Flattening is
# precisely what `curl -f` did and what #78.2 exists to stop.
(
  A="$T/api2"; rm -rf "$A"; mkdir -p "$A/bin"
  printf '#!/bin/sh\nexit 7\n' > "$A/bin/curl"; chmod +x "$A/bin/curl"
  export PATH="$A/bin:$PATH" FORGE_HOST=forgejo FORGE_REPO=o/r FORGE_API_URL=https://x/api/v1 \
         FORGE_TOKEN_ENV=TK TK=tok
  . "$LIB" 2>/dev/null; forge_api GET /repos/o/r/x >/dev/null 2>&1; [ $? -eq 7 ]
)
[ $? -eq 0 ] && ok "a transport failure keeps curl's own exit code, not 22 (#78.2)" \
  || bad "transport failure keeps curl's exit code"

# The EXIT trap must actually be installed when the caller has none, or #78.3's signal half does
# nothing.
# `trap - EXIT` first: a ( ) subshell REPORTS the parent script's EXIT trap, so without clearing
# it this case cannot express "the caller has none". That inheritance is also why re-installing
# a caller's trap was catastrophic: it then fires at SUBSHELL exit.
( trap - EXIT; . "$LIB"; _forge_tmp_init; t=$(trap -p EXIT); rm -rf "${_FORGE_TMPDIR-}"
  case "$t" in *_FORGE_TMPDIR*) exit 0 ;; *) exit 1 ;; esac )
[ $? -eq 0 ] && ok "an EXIT trap IS installed when the caller has none (#78.3)" \
  || bad "EXIT trap is installed when the caller has none"

# The directory is created ONCE per process, not per call.
( . "$LIB"; _forge_tmp_init; a="$_FORGE_TMPDIR"; _forge_tmp_init; b="$_FORGE_TMPDIR"
  rm -rf "$a" "$b"; [ "$a" = "$b" ] )
[ $? -eq 0 ] && ok "the temp dir is created once per process (#78.3)" || bad "temp dir created once"

# And it is removed on the NORMAL path once the last file goes, which is what stops the leak when
# the caller has its own EXIT trap and ours was therefore not installed.
(
  . "$LIB"
  export FORGE_HOST=forgejo FORGE_REPO=o/r
  forge_api() { case "$2" in *page=1*) printf '[{"id":1}]';; *) printf '[]';; esac; }
  forge_api_paginate "/repos/o/r/labels" >/dev/null 2>&1
  [ -z "${_FORGE_TMPDIR-}" ] || [ ! -d "$_FORGE_TMPDIR" ]
)
[ $? -eq 0 ] && ok "the temp dir is gone after a completed paginate (#78.3 leak fix)" \
  || bad "temp dir removed after paginate"

# #303: a FILE mktemp that fails after _forge_tmp_init made the directory used to return 2 and leave
# that empty directory behind whenever the caller had its own EXIT trap (so the library's trap was
# not installed). Each site gets its own case, with a mktemp shim failing ONLY that site's template
# (a shim failing every file mktemp would die inside the inner paginate and never reach the label
# site), a per-case TMPDIR so a red case cannot trip the #291 end-of-suite assertion, and a caller
# EXIT trap. The holder cases are green on the unfixed library too: they guard against an over-eager
# fix (rm -rf of the directory) that would delete a concurrent holder's file, and the rm -rf mutant
# is what kills them.
leak303() {  # leak303 <site: paginate|labels> <held: 0|1>  -> prints "rc|leftover|held-survived"
  local site="$1" held="$2" D="$T/leak303-$1-$2"
  rm -rf "$D"; mkdir -p "$D"
  (
    export TMPDIR="$D" FORGE_HOST=forgejo FORGE_REPO=o/r
    trap ':' EXIT
    . "$LIB"
    mktemp() { case "$*" in *"$site".*) return 1 ;; esac; command mktemp "$@"; }
    forge_api() { case "$2" in *page=1*) printf '[{"name":"bug","id":1}]' ;; *) printf '[]' ;; esac; }
    if [ "$held" = 1 ]; then _forge_tmp_init; : > "$_FORGE_TMPDIR/held.txt"; fi
    if [ "$site" = paginate ]; then forge_api_paginate /repos/o/r/issues >/dev/null 2>&1
    else forge_issue_label 7 bug >/dev/null 2>&1; fi
    rc=$?
    left=$(ls -A "$D" | wc -l)
    surv=0; [ -f "${_FORGE_TMPDIR-/nonexistent}/held.txt" ] && surv=1
    printf '%s|%s|%s' "$rc" "$left" "$surv"
  )
  rm -rf "$D"
}
expect "a failed paginate file mktemp returns 2 and leaves no temp dir (#303)" "2|0|0" "$(leak303 paginate 0)"
expect "a failed label file mktemp returns 2 and leaves no temp dir (#303)" "2|0|0" "$(leak303 labels 0)"
expect "a failed paginate file mktemp leaves a concurrent holder's file and directory (#303)" "2|1|1" "$(leak303 paginate 1)"
expect "a failed label file mktemp leaves a concurrent holder's file and directory (#303)" "2|1|1" "$(leak303 labels 1)"

# --- round-2 M4: the H1 fix (unique temp files) had NO behavioural coverage ---------------------
# Reverting mktemp to "paginate.$$" passed all 32 tests. $$ is the PARENT pid in every subshell, so
# two concurrent paginations shared one path and each returned the union of both streams.
(
  . "$LIB"
  export FORGE_HOST=forgejo FORGE_REPO=o/r
  _forge_tmp_init
  forge_api() { case "$2" in *page=1*) printf '[{"n":"%s"}]' "$STREAM";; *) printf '[]';; esac; }
  ( STREAM=A; forge_api_paginate /x > "$T/outA" 2>/dev/null ) &
  ( STREAM=B; forge_api_paginate /x > "$T/outB" 2>/dev/null ) &
  wait
  a=$(jq -r '.[0].n' < "$T/outA" 2>/dev/null); b=$(jq -r '.[0].n' < "$T/outB" 2>/dev/null)
  la=$(jq 'length' < "$T/outA" 2>/dev/null); lb=$(jq 'length' < "$T/outB" 2>/dev/null)
  rm -rf "${_FORGE_TMPDIR-}"
  [ "$la" = 1 ] && [ "$lb" = 1 ] && [ "$a" != "$b" ]
)
[ $? -eq 0 ] && ok "concurrent paginations do not share a temp file (round-2 H1)" \
  || bad "concurrent paginations get their own streams"

# --- round-2 HIGH 1: a finished subshell paginate must not wedge the parent --------------------
# _forge_tmp_done rmdir's the shared dir and its `unset` cannot escape a subshell, so the parent
# could be left holding a path that no longer exists and every later call died rc=2.
(
  . "$LIB"
  export FORGE_HOST=forgejo FORGE_REPO=o/r FORGE_PAGINATE_MAX_PAGES=2
  forge_api() { printf '[{"id":%s}]' "${2##*page=}"; }   # distinct per page, so the CAP trips, not the #228 stop
  forge_api_paginate /x >/dev/null 2>&1          # trips the cap, leaving the dir behind
  forge_api() { printf '[]'; }
  out=$(forge_api_paginate /x 2>/dev/null)        # a SUBSHELL that finishes and cleans up
  forge_api_paginate /x >/dev/null 2>&1           # must still work in the parent
  rc=$?; rm -rf "${_FORGE_TMPDIR-}"; [ "$rc" -eq 0 ]
)
[ $? -eq 0 ] && ok "a subshell paginate does not leave the parent holding a stale temp dir" \
  || bad "parent survives a subshell paginate (round-2 HIGH)"

# --- round-2 M2: loading the config in the caller's shell must not break multi-repo -------------
(
  . "$LIB"
  mkdir -p "$T/rA" "$T/rB"; ( cd "$T/rA" && git init -q . ); ( cd "$T/rB" && git init -q . )
  printf 'FORGE_HOST=forgejo\nFORGE_REPO=owner/AAA\n' > "$T/rA/.forge.conf"
  printf 'FORGE_HOST=forgejo\nFORGE_REPO=owner/BBB\n' > "$T/rB/.forge.conf"
  forge_api() { printf '[]'; }
  cd "$T/rA"; forge_api_paginate /x >/dev/null 2>&1; a=$(forge_repo)
  cd "$T/rB"; b=$(forge_repo)
  rm -rf "${_FORGE_TMPDIR-}"
  [ "$a" = owner/AAA ] && [ "$b" = owner/BBB ]
)
[ $? -eq 0 ] && ok "a process that moves between repos re-reads the second repo's config" \
  || bad "multi-repo config re-read (round-2 M2)"

# An ENV-provided value must still win over both files, and must never be cleared by the re-read.
# It MUST cross a directory change: without one the memo returns early, the clear loop never runs,
# and the test cannot fail (round 3 found exactly that, and a mutant clearing all six keys on every
# chdir left the suite green).
(
  . "$LIB"
  mkdir -p "$T/rC" "$T/rD"; ( cd "$T/rC" && git init -q . ); ( cd "$T/rD" && git init -q . )
  printf 'FORGE_HOST=forgejo\nFORGE_REPO=owner/FILE\n' > "$T/rC/.forge.conf"
  printf 'FORGE_HOST=forgejo\nFORGE_REPO=owner/OTHER\n' > "$T/rD/.forge.conf"
  export FORGE_REPO=owner/ENV FORGE_HOST=forgejo
  cd "$T/rC"; forge_api() { printf '[]'; }; forge_api_paginate /x >/dev/null 2>&1
  cd "$T/rD"; after=$(forge_repo)                 # the chdir is what forces the re-read
  rm -rf "${_FORGE_TMPDIR-}"
  [ "$after" = owner/ENV ]
)
[ $? -eq 0 ] && ok "an environment value still wins over the file, and survives a re-read" \
  || bad "env-wins survives the multi-repo re-read"

# --- round-3: an empty repo root must not be treated as a valid root ---------------------------
# In a DELETED working directory both `git rev-parse` and the `pwd` fallback fail and root is empty,
# so "$root/.forge.conf" collapses to /.forge.conf. The guard was removed once as "dead"; it is not.
# The real trigger needs a file at the filesystem root, which a test cannot create, so this drives
# the same branch through _forge_root and asserts the consequence that IS reachable: with an empty
# root the function must return before the clear loop wipes the caller's already-loaded config.
(
  . "$LIB"
  _forge_root() { printf ''; }
  FORGE_REPO=owner/KEEP; _FORGE_FROM_FILE="FORGE_REPO"; _FORGE_CONF_PWD="/nowhere"
  _forge_load_conf
  [ "${FORGE_REPO-}" = owner/KEEP ]
)
[ $? -eq 0 ] && ok "an empty repo root returns early instead of reading /.forge.conf (round-3)" \
  || bad "empty-root guard (round-3)"

# --- round-3 HIGH: file-derived values must not reach a CHILD process --------------------------
# They were exported, so a child running in a different repo inherited the first repo's identity
# and a write from that child targeted the wrong repo on the wrong host. Pre-existing rather than
# introduced here (the pre-#78 baseline leaks identically on a direct call), but #78.1 moved the
# common paginated path onto exactly that shape. The child must read its OWN .forge.conf.
(
  . "$LIB"
  mkdir -p "$T/rE" "$T/rF"; ( cd "$T/rE" && git init -q . ); ( cd "$T/rF" && git init -q . )
  printf 'FORGE_HOST=forgejo\nFORGE_REPO=owner/EEE\n' > "$T/rE/.forge.conf"
  printf 'FORGE_HOST=forgejo\nFORGE_REPO=owner/FFF\n' > "$T/rF/.forge.conf"
  printf '. "%s"\nforge_repo\n' "$LIB" > "$T/child.sh"
  forge_api() { printf '[]'; }
  cd "$T/rE"; forge_api_paginate /x >/dev/null 2>&1   # the direct-call shape that used to leak
  rm -rf "${_FORGE_TMPDIR-}"
  cd "$T/rF"; [ "$(bash "$T/child.sh")" = owner/FFF ]
)
[ $? -eq 0 ] && ok "a child process in another repo reads its own config, not the parent's (round-3 H1)" \
  || bad "file-derived config leaks into a child process (round-3 H1)"

# --- milestones: a HOST capability, used by the optional forge-kit-roadmap group -------------
# Paginated, because /milestones is a LIST endpoint: a plain GET returns one server page and
# silently truncates, the class #62 fixed for issues. Terminating on an EMPTY page and not on a
# short one matters here for the same reason: the server clamps `limit`.
(
  . "$LIB"
  export FORGE_HOST=forgejo FORGE_REPO=o/r
  forge_api() {
    case "$2" in
      *"/milestones?"*page=1*) printf '[{"id":1,"title":"Phase A","state":"open","extra":"x"},{"id":2,"title":"Phase B","state":"closed"}]' ;;
      *"/milestones?"*page=2*) printf '[{"id":3,"title":"Phase C","state":"open"}]' ;;
      *) printf '[]' ;;
    esac
  }
  out=$(forge_milestone_list) || exit 9
  [ "$(printf '%s' "$out" | jq 'length')" = 3 ] || exit 1
  [ "$(printf '%s' "$out" | jq -r '.[0].title')" = "Phase A" ] || exit 2
  [ "$(printf '%s' "$out" | jq -r '.[0] | has("extra")')" = false ] || exit 3
)
case $? in
  0) ok "milestone_list pages, and narrows to id/title/state";;
  1) bad "milestone_list truncated instead of paginating";;
  2) bad "milestone_list did not return titles";;
  3) bad "milestone_list leaked fields beyond id/title/state";;
  *) bad "milestone_list errored";;
esac

# GitHub's milestone endpoints take the per-repo NUMBER; `.id` is a global id and 404s on PATCH.
# Forgejo's take `.id`. That difference is exactly what this adapter exists to hide, and it was
# found by a live close failing with 404 rather than by review.
(
  . "$LIB"
  export FORGE_HOST=github FORGE_REPO=o/r
  forge_api() {
    case "$2" in *"/milestones?"*page=1*) printf '[{"id":123456,"number":4,"title":"P","state":"open"}]' ;;
                 *) printf '[]' ;; esac
  }
  forge_api_paginate() { forge_api GET "/milestones?page=1"; }
  out=$(forge_milestone_list) || exit 9
  [ "$(printf '%s' "$out" | jq -r '.[0].id')" = 4 ]
)
[ $? -eq 0 ] && ok "milestone_list uses GitHub's per-repo number as the id" \
             || bad "milestone_list used GitHub's global id, which 404s on PATCH"

(
  . "$LIB"
  export FORGE_HOST=forgejo FORGE_REPO=o/r
  forge_api() {
    case "$2" in *"/milestones?"*page=1*) printf '[{"id":9,"title":"P","state":"open"}]' ;;
                 *) printf '[]' ;; esac
  }
  out=$(forge_milestone_list) || exit 9
  [ "$(printf '%s' "$out" | jq -r '.[0].id')" = 9 ]
)
[ $? -eq 0 ] && ok "and Forgejo's own id, which has no number field" \
             || bad "milestone_list broke Forgejo's id"

# Closing by TITLE, because the roadmap names phases and only the host knows ids.
(
  . "$LIB"
  REQLOG="$T/ms.log"; : > "$REQLOG"
  export FORGE_HOST=forgejo FORGE_REPO=o/r
  forge_api() {
    echo "$1 $2" >> "$REQLOG"
    case "$2" in *"/milestones?"*page=1*) printf '[{"id":7,"title":"Phase A","state":"open"}]' ;;
                 *) printf '[]' ;; esac
  }
  forge_milestone_close "Phase A" || exit 1
  grep -q 'PATCH /repos/o/r/milestones/7' "$REQLOG" || exit 2
)
case $? in
  0) ok "milestone_close resolves the title to an id and PATCHes it";;
  1) bad "milestone_close failed on a title that exists";;
  *) bad "milestone_close did not PATCH the resolved id";;
esac

# A close that quietly did nothing would let a roadmap say `done` while the milestone stayed open,
# which is exactly the drift the roadmap group's rule 3 exists to catch.
(
  . "$LIB"
  export FORGE_HOST=forgejo FORGE_REPO=o/r
  forge_api() { printf '[]'; }
  forge_milestone_close "No Such Phase" 2>/dev/null
  [ "$?" -eq 2 ]
)
[ $? -eq 0 ] && ok "closing an unknown title FAILS rather than silently doing nothing" \
             || bad "closing an unknown title silently succeeded"

# --- #254: forge_milestone_close decides the dry run BEFORE it resolves the title ------------
# v27 resolved first; under the flag the paginator returns a literal [] so every title was
# unresolvable and a dry run returned 2 for a milestone that exists.
echo "== #254: a dry-run milestone close =="
# mc_run <flag> <title> [list-json]: sets MCRC, MCOUT, MCERR, MCLOG. <flag> is 0 (FORGE_DRY_RUN left
# UNSET), 1 (exported as 1), or =<value> (exported as that literal, so =0 is an explicit 0 and =true is
# a truthy-looking non-1, #319). MC_LIB, when set, runs a scratch copy of the library (the ledger below).
mc_run() {
  MCLOG="$T/mc.log"; : > "$MCLOG"
  MCRC=$( ( . "${MC_LIB:-$LIB}"; export FORGE_HOST=forgejo FORGE_REPO=o/r FORGE_API_URL=https://forge.example
            [ "$1" = 1 ] && export FORGE_DRY_RUN=1
            case "$1" in =*) export FORGE_DRY_RUN="${1#=}" ;; esac
            LISTJSON="${3-[]}"
            forge_api() { echo "$1 $2" >> "$MCLOG"; case "$2" in *"/milestones?"*page=1*) printf '%s' "$LISTJSON" ;; *) printf '[]' ;; esac; }
            forge_milestone_close "$2" >"$T/mc.out" 2>"$T/mc.err"; echo $? ) )
  MCOUT="$(cat "$T/mc.out")"; MCERR="$(cat "$T/mc.err")"
}
mc_run 1 "Phase A" '[{"id":7,"title":"Phase A","state":"open"}]'
expect "dry-run close of an existing title returns 0" 0 "$MCRC"
expect "and writes exactly the dry-run line to stderr" "[dry-run] close milestone Phase A on o/r" "$MCERR"
expect "and writes nothing to stdout" "" "$MCOUT"
expect "and makes no call at all (no GET, no PATCH)" "" "$(cat "$MCLOG")"
mc_run 1 "No Such Phase"
expect "a NONEXISTENT title under dry-run also returns 0 (the accepted trade)" 0 "$MCRC"
expect "and prints the same dry-run line" "[dry-run] close milestone No Such Phase on o/r" "$MCERR"
case "$MCERR" in *"no milestone titled"*) bad "dry-run printed the unresolvable-title refusal" ;; *) ok "and never prints 'no milestone titled'" ;; esac
expect "and makes no call" "" "$(cat "$MCLOG")"
# A real run is unchanged. This case logs every call, which the older case above does not.
mc_run 0 "No Such Phase"
expect "a real run with an unresolvable title still returns 2" 2 "$MCRC"
expect "and still refuses naming the title and repo" "forge-lib: no milestone titled 'No Such Phase' on o/r" "$MCERR"
case "$(cat "$MCLOG")" in *PATCH*) bad "a PATCH was sent despite the refusal" ;; *) ok "and sends no PATCH (mc_run, unresolvable title, real run)" ;; esac
# The flag-off side (#319): only the exact value 1 is a dry run. mc_flagoff_ok is the one predicate the
# mutant ledger at the end of the file uses; the direct cases below assert the same things inline, one
# value per loop pass, and do not call it. It runs ONE value per call and is true iff the three
# real-run checks (rc 0, PATCH sent, no dry-run line) all hold. Its positive control follows.
mc_flagoff_ok() {  # mc_flagoff_ok <flag-value>: the value is passed to mc_run as =<value>
  mc_run "=$1" "Phase A" '[{"id":7,"title":"Phase A","state":"open"}]'
  [ "$MCRC" = 0 ] || return 1
  case "$(cat "$MCLOG")" in *"PATCH /repos/o/r/milestones/7"*) ;; *) return 1 ;; esac
  case "$MCERR" in *'[dry-run]'*) return 1 ;; esac
  return 0
}
mc_flagoff_ok 0 && mc_flagoff_ok true && ok "mc_flagoff_ok accepts the real library at 0 and true (the ledger's positive control)" || bad "mc_flagoff_ok rejects the real library: rc=$MCRC err=$MCERR"
for v in 0 true; do
  mc_run "=$v" "Phase A" '[{"id":7,"title":"Phase A","state":"open"}]'
  expect "FORGE_DRY_RUN=$v close of an existing title returns 0" 0 "$MCRC"
  case "$(cat "$MCLOG")" in *"PATCH /repos/o/r/milestones/7"*) ok "and sends PATCH /repos/o/r/milestones/7 at FORGE_DRY_RUN=$v (not a dry run)" ;; *) bad "FORGE_DRY_RUN=$v: no PATCH reached the transport: $(cat "$MCLOG")" ;; esac
  case "$MCERR" in *'[dry-run]'*) bad "FORGE_DRY_RUN=$v printed a [dry-run] line: $MCERR" ;; *) ok "and prints no [dry-run] line at FORGE_DRY_RUN=$v" ;; esac
done
mc_run =0 "No Such Phase"
expect "an explicit FORGE_DRY_RUN=0 with an unresolvable title returns 2" 2 "$MCRC"
expect "and refuses naming the title and repo" "forge-lib: no milestone titled 'No Such Phase' on o/r" "$MCERR"
case "$(cat "$MCLOG")" in *PATCH*) bad "FORGE_DRY_RUN=0: a PATCH was sent despite the refusal" ;; *) ok "and sends no PATCH (mc_run, unresolvable title, FORGE_DRY_RUN=0)" ;; esac
# An underivable repo under dry-run is still 2: the guard sits AFTER forge_repo.
D="$(mktemp -d "$T/mcr.XXXXXX")"
MCRC=$( cd "$D" && git init -q . && git remote add origin /some/local/path && ( . "$LIB"; unset FORGE_REPO; export FORGE_HOST=forgejo FORGE_DRY_RUN=1
        forge_api() { echo "$1 $2" >> "$D/log"; }
        forge_milestone_close "Phase A" >/dev/null 2>"$D/err"; echo $? ) )
expect "an underivable repo under dry-run returns 2 (forge_repo runs before the guard)" 2 "$MCRC"
case "$(cat "$D/err")" in *"cannot parse owner/repo from remote"*) ok "and names why" ;; *) bad "underivable-repo message: $(cat "$D/err")" ;; esac
expect "and sent nothing" "" "$(cat "$D/log" 2>/dev/null)"
# The REAL forge_api with gh/curl stubs that exit 99. FORGE_API_URL is set so that a mutant which
# clears FORGE_DRY_RUN around the resolution read (the rejected approach) resolves a base and
# REACHES the curl stub; a resolve-first mutant (v27) is caught by the rc assertion instead,
# because the real forge_api short-circuits the dry-run GET and the title is then unresolvable.
BIN254="$T/mc-bin"; mkdir -p "$BIN254"
for x in gh curl; do printf '#!/bin/sh\necho "%s should not run under FORGE_DRY_RUN=1: $*" >&2\nexit 99\n' "$x" > "$BIN254/$x"; chmod +x "$BIN254/$x"; done
RT=$( ( . "$LIB"; export PATH="$BIN254:$PATH" FORGE_HOST=forgejo FORGE_REPO=o/r FORGE_API_URL=https://forge.example FORGE_DRY_RUN=1
        forge_milestone_close "Phase A" >/dev/null 2>"$T/mc-rt.err"; echo $? ) )
expect "real forge_api: dry-run close returns 0" 0 "$RT"
case "$(cat "$T/mc-rt.err")" in *"should not run"*) bad "real transport was invoked under dry-run: $(cat "$T/mc-rt.err")" ;; *) ok "and neither gh nor curl was invoked" ;; esac

# Issues carry the milestone TITLE, and pull requests must not appear: the roadmap rule is about
# tickets. Forgejo's issues endpoint returns PRs too, which is why forge_issue_list filters them.
(
  . "$LIB"
  export FORGE_HOST=forgejo FORGE_REPO=o/r
  forge_api() {
    case "$2" in
      *"/issues?"*page=1*) printf '[{"number":7,"pull_request":null,"milestone":{"title":"Phase A"}},{"number":8,"pull_request":null,"milestone":null},{"number":9,"pull_request":{},"milestone":null}]' ;;
      *) printf '[]' ;;
    esac
  }
  out=$(forge_issue_milestone_list) || exit 9
  [ "$(printf '%s' "$out" | jq 'length')" = 2 ] || exit 1
  [ "$(printf '%s' "$out" | jq -r '.[0].milestone')" = "Phase A" ] || exit 2
  [ "$(printf '%s' "$out" | jq -r '.[1].milestone')" = "null" ] || exit 3
)
case $? in
  0) ok "issue_milestone_list flattens the title, keeps null, and excludes PRs";;
  1) bad "issue_milestone_list included a pull request";;
  2) bad "issue_milestone_list did not flatten milestone.title";;
  3) bad "issue_milestone_list did not report an unassigned issue as null";;
  *) bad "issue_milestone_list errored";;
esac

# #446: Forgejo sends "pull_request": null on EVERY plain issue (GitHub omits the key), so a filter
# on the KEY (`has("pull_request") | not`) dropped every issue there and check-phases rules 1 and 4
# ran over an empty list. The row above now carries Forgejo's real shape; these pin both hosts.
(
  . "$LIB"
  export FORGE_HOST=forgejo FORGE_REPO=o/r
  forge_api() {
    case "$2" in
      *"/issues?"*page=1*) printf '[{"number":10,"pull_request":null,"milestone":null},{"number":11,"pull_request":null,"milestone":{"title":"P1"}},{"number":12,"pull_request":{"merged":false},"milestone":null}]' ;;
      *) printf '[]' ;;
    esac
  }
  out=$(forge_issue_milestone_list) || exit 9
  [ "$(printf '%s' "$out" | jq -r '[.[].number] | join(",")')" = "10,11" ] || exit 1
)
case $? in
  0) ok "#446: on Forgejo, plain issues with pull_request null are kept and the PR is dropped";;
  1) bad "#446: on Forgejo, issue_milestone_list did not return exactly 10,11";;
  *) bad "#446: Forgejo issue_milestone_list errored";;
esac
(
  . "$LIB"
  export FORGE_HOST=forgejo FORGE_REPO=o/r
  forge_api() {
    case "$2" in
      *"/issues?"*page=1*) printf '[{"number":12,"pull_request":{"merged":false},"milestone":null},{"number":13,"pull_request":{},"milestone":null}]' ;;
      *) printf '[]' ;;
    esac
  }
  out=$(forge_issue_milestone_list) || exit 9
  [ "$out" = "[]" ] || exit 1
)
case $? in
  0) ok "#446: on Forgejo, a page of PRs only (populated or empty object) yields []";;
  1) bad "#446: on Forgejo, a PR leaked into issue_milestone_list";;
  *) bad "#446: Forgejo PR-only issue_milestone_list errored";;
esac
# GitHub: forge_api_paginate calls `gh api --paginate` directly, so a forge_api stub is never
# reached there; a fake gh on PATH is the seam.
mkdir -p "$T/ml446-bin"
printf '#!/bin/sh\ncat "$GH446_PAGE"\n' > "$T/ml446-bin/gh"
chmod +x "$T/ml446-bin/gh"
printf '[{"number":1,"milestone":null},{"number":2,"pull_request":{"url":"u"},"milestone":null}]' > "$T/gh446-mixed.json"
printf '[{"number":2,"pull_request":{"url":"u"},"milestone":null},{"number":3,"pull_request":{"url":"v"},"milestone":{"title":"P"}}]' > "$T/gh446-prs.json"
out=$( ( . "$LIB"; export PATH="$T/ml446-bin:$PATH" FORGE_HOST=github FORGE_REPO=o/r GH446_PAGE="$T/gh446-mixed.json"; forge_issue_milestone_list ) ); rc=$?
expect "#446: on GitHub, a plain issue (no pull_request key) is kept and the PR dropped" '0 [{"number":1,"milestone":null}]' "$rc $out"
out=$( ( . "$LIB"; export PATH="$T/ml446-bin:$PATH" FORGE_HOST=github FORGE_REPO=o/r GH446_PAGE="$T/gh446-prs.json"; forge_issue_milestone_list ) ); rc=$?
expect "#446: on GitHub, a page of PRs only yields [] and no PR number" '0 []' "$rc $out"

# --- #131.1: env-wins must survive a chdir -----------------------------------------------------
# The tracking recorded the KEY alone, so a value the CALLER exported after a load that had set the
# same key from a file was cleared on the next chdir. That contradicts the env-wins contract stated
# in the header and in references/local-auth.md, and it fails loudly: forge_repo then cannot parse
# owner/repo from an empty remote.
(
  . "$LIB"
  mkdir -p "$T/c1" "$T/c2"
  ( cd "$T/c1" && git init -q . && printf 'FORGE_REPO=from/file\n' > .forge.conf ) >/dev/null 2>&1
  ( cd "$T/c2" && git init -q . ) >/dev/null 2>&1
  cd "$T/c1"; forge_repo >/dev/null 2>&1          # the file sets FORGE_REPO; the key is tracked
  export FORGE_REPO=owner/explicit                # the caller's own choice, AFTER that load
  cd "$T/c2"
  [ "$(forge_repo 2>/dev/null)" = owner/explicit ]
)
[ $? -eq 0 ] && ok "an export made after a file load survives a chdir (env wins)" \
             || bad "the caller's own export was cleared on chdir (#131.1)"

# ...and the file's own value is still cleared, or a process moving between repos keeps the first
# repo's identity, which is what the tracking exists to prevent.
(
  . "$LIB"
  mkdir -p "$T/d1" "$T/d2"
  ( cd "$T/d1" && git init -q . && printf 'FORGE_REPO=first/repo\n' > .forge.conf ) >/dev/null 2>&1
  ( cd "$T/d2" && git init -q . && printf 'FORGE_REPO=second/repo\n' > .forge.conf ) >/dev/null 2>&1
  cd "$T/d1"; [ "$(forge_repo)" = first/repo ] || exit 1
  cd "$T/d2"; [ "$(forge_repo)" = second/repo ]
)
[ $? -eq 0 ] && ok "and a file-set value is still replaced by the next repo's file" \
             || bad "a file-set value leaked across a chdir"

# --- #131.2: the stale-tmpdir check is load-bearing on its own ---------------------------------
# The existing case only reverted to green when BOTH halves of the fix were reverted together, so
# neither half had its own mutant. This reaches the wedge WITHOUT going through the page cap.
(
  . "$LIB"
  export FORGE_HOST=forgejo FORGE_REPO=o/r
  forge_api() { printf '[]'; }
  _forge_tmp_init || exit 9
  rm -rf "$_FORGE_TMPDIR"                          # a finished subshell removed the shared dir
  _forge_tmp_init || exit 1                        # must notice and make a new one
  [ -d "$_FORGE_TMPDIR" ]; rc=$?
  rm -rf "$_FORGE_TMPDIR"                          # the second dir leaked before #291
  exit "$rc"
)
[ $? -eq 0 ] && ok "a stale _FORGE_TMPDIR is re-created without going through the page cap" \
             || bad "the -d check is not independently exercised (#131.2)"

# --- #129: forge_issue_edit replaces an issue BODY on either host ------------------------------
# The decision-brief skill rewrites the body rather than commenting, because a reader triaging a
# batch of tickets reads bodies and not comments. Both hosts PATCH the issue, so there is no host
# branch to get wrong; what there IS to get wrong is sending the body as anything but a JSON
# string, which is why the assertion reads the payload back through jq rather than grepping it.
(
  . "$LIB"
  REQLOG="$T/edit.log"; : > "$REQLOG"
  export FORGE_HOST=forgejo FORGE_REPO=o/r
  forge_api() { printf '%s\t%s\t%s\n' "$1" "$2" "$3" >> "$REQLOG"; printf '{}'; }
  body='line one
line "two" with $quotes and a `backtick`'
  forge_issue_edit 44 "$body" || exit 9
  read -r m path <<< "$(cut -f1,2 "$REQLOG")"
  [ "$m" = PATCH ] || exit 1
  [ "$path" = /repos/o/r/issues/44 ] || exit 2
  sent=$(cut -f3 "$REQLOG" | jq -r .body)
  [ "$sent" = "$body" ] || exit 3
)
case $? in
  0) ok "issue_edit PATCHes the issue and sends the body as a JSON string, newlines and quotes intact";;
  1) bad "issue_edit did not use PATCH";;
  2) bad "issue_edit addressed the wrong path";;
  3) bad "issue_edit mangled the body (multiline or quoting lost)";;
  *) bad "issue_edit errored or does not exist";;
esac

# A rewrite is destructive: the old body is gone. Dry run must send nothing at all.
(
  . "$LIB"
  REQLOG="$T/edit2.log"; : > "$REQLOG"
  export FORGE_HOST=forgejo FORGE_REPO=o/r FORGE_API_URL=https://forge.example FORGE_DRY_RUN=1
  forge_api() { echo "$1 $2" >> "$REQLOG"; printf '{}'; }
  forge_issue_edit 44 "new body" 2>/dev/null || exit 1
  [ ! -s "$REQLOG" ]
)
[ $? -eq 0 ] && ok "and FORGE_DRY_RUN sends nothing, because a body rewrite cannot be undone" \
             || bad "issue_edit sent a request under FORGE_DRY_RUN"

# Refusing an empty body is the difference between a bug and an erased ticket.
(
  . "$LIB"
  REQLOG="$T/edit3.log"; : > "$REQLOG"
  export FORGE_HOST=forgejo FORGE_REPO=o/r
  forge_api() { echo "$1 $2" >> "$REQLOG"; printf '{}'; }
  forge_issue_edit 44 "" 2>/dev/null && exit 1
  [ ! -s "$REQLOG" ]
)
[ $? -eq 0 ] && ok "an empty body is refused and nothing is sent (a rewrite would erase the ticket)" \
             || bad "issue_edit accepted an empty body"


# --- #229: the three silenced writers SPEAK on a 404, and only on a 404 ---------------------------
# forge_api's 404 arm is quiet on purpose (an org with no labels is an ordinary 404 for a READ),
# and the three writers redirect the body to /dev/null, so under v16 a comment to a mistyped
# issue number produced nothing on either stream and rc 44. A caller reading silence as success
# could not tell a landed write from a miss. Every other non-zero code already prints a line
# (forge_api on rc 22, curl on transport, gh on GitHub), so those get NO second line.
w229() {  # w229 <label> <rc-from-stub> <expect-rc> <fn> <args...>
  local label="$1" stubrc="$2" wantrc="$3" fn="$4"; shift 4
  (
    . "$LIB"
    export FORGE_HOST=forgejo FORGE_REPO=o/r
    STUBRC="$stubrc"
    forge_api() { [ "$STUBRC" = 22 ] && echo "forge-lib: HTTP 500 from $1 $2" >&2; return "$STUBRC"; }
    out=$("$fn" "$@" 2>"$T/w.err"); rc=$?
    [ "$rc" = "$wantrc" ] || exit 1
    [ -z "$out" ] || exit 2
    case "$STUBRC" in
      0)  [ ! -s "$T/w.err" ] || exit 3 ;;
      44) [ "$(wc -l < "$T/w.err" | tr -d " ")" = 1 ] || exit 4
          grep -q "$fn" "$T/w.err" || exit 5
          grep -q 'HTTP 404' "$T/w.err" || exit 5
          grep -q "#${1}" "$T/w.err" || exit 6 ;;
      22) [ "$(wc -l < "$T/w.err" | tr -d " ")" = 1 ] || exit 7
          grep -q "$fn" "$T/w.err" && exit 7 ;;
    esac
    exit 0
  )
  case $? in
    0) ok "$label";;
    1) bad "$label (exit code not propagated unchanged)";;
    2) bad "$label (stdout was not empty)";;
    3) bad "$label (success printed something on stderr)";;
    4) bad "$label (404 did not print exactly one stderr line)";;
    5) bad "$label (the 404 line does not name the function and HTTP 404)";;
    6) bad "$label (the 404 line does not name the issue number)";;
    7) bad "$label (a failure that already spoke got a second line)";;
    *) bad "$label (errored)";;
  esac
}
w229 "forge_issue_comment stays silent on success (#229)"           0  0  forge_issue_comment 999 body
w229 "forge_issue_comment names a 404 on stderr, rc 44 (#229)"       44 44 forge_issue_comment 999 body
w229 "forge_issue_comment adds no second line on rc 22 (#229)"       22 22 forge_issue_comment 999 body
w229 "forge_issue_close stays silent on success (#229)"             0  0  forge_issue_close 999
w229 "forge_issue_close names a 404 on stderr, rc 44 (#229)"         44 44 forge_issue_close 999
w229 "forge_issue_close adds no second line on rc 22 (#229)"         22 22 forge_issue_close 999
w229 "forge_issue_edit stays silent on success (#229)"              0  0  forge_issue_edit 999 new
w229 "forge_issue_edit names a 404 on stderr, rc 44 (#229)"          44 44 forge_issue_edit 999 new
w229 "forge_issue_edit adds no second line on rc 22 (#229)"          22 22 forge_issue_edit 999 new

# --- #245: forge_issue_milestone, the missing WRITE half of the milestone primitives -----------
# The kit could list, create and close a milestone and list a milestone's issues, and could not put
# a ticket in one, so every phase move went through `gh issue edit --milestone` and was GitHub-only.
# Two host differences, both proved at source by the gate: the id to send is the per-repo NUMBER on
# GitHub and the `id` on Forgejo (forge_milestone_list already normalises them), and the CLEAR form
# is `null` on GitHub but the literal `0` on Forgejo, whose handler skips a nil field and returns
# SUCCESS having changed nothing, which is the #229 class of silence.
ms_stub() {  # ms_stub <host>: a forge_api that answers the milestone list and logs every request
  cat <<STUB
    forge_api() {
      echo "\$1 \$2 \${3-}" >> "$T/ms.log"
      case "\$1 \$2" in
        "GET /repos/o/r/milestones"*) printf '[{"id":7,"title":"Phase A"},{"id":9,"title":"Phase B"}]' ;;
        *) : ;;
      esac
    }
STUB
}
ms_run() {  # ms_run <host> <args...>: run forge_issue_milestone with the stub; sets RC and MSLOG
  : > "$T/ms.log"
  RC=$( ( . "$LIB"; export FORGE_HOST="$1" FORGE_REPO=o/r; shift
          eval "$(ms_stub)"
          forge_issue_milestone "$@" >/dev/null 2>"$T/ms.err"; echo $? ) )
  MSLOG="$(cat "$T/ms.log")"; MSERR="$(cat "$T/ms.err")"
}
ms_run forgejo 12 "Phase A"
expect "forgejo: setting a phase PATCHes the issue with the milestone id" 0 "$RC"
case "$MSLOG" in *'"milestone":7'*) ok "and the payload carries the id 7, as a number" ;; *) bad "payload: $MSLOG" ;; esac
# The SET payload carries whatever _forge_milestone_id returned, and nothing else: WHICH id that
# is per host is forge_milestone_list's contract (it normalises GitHub's per-repo number and
# Forgejo's id into one field, and its own comment records the live 404 that taught it). This
# function must not re-derive it, so the case stubs the resolver and asserts the passthrough. The
# github LIST path cannot be driven from here at all: forge_api_paginate shells out to `gh` there
# rather than through forge_api, which is why the suite has always said the github branches are
# exercised by real use.
RC=$( ( . "$LIB"; export FORGE_HOST=forgejo FORGE_REPO=o/r
        : > "$T/ms3.log"
        forge_api() { echo "$1 $2 ${3-}" >> "$T/ms3.log"; }
        _forge_milestone_id() { printf '%s' 4242; }
        forge_issue_milestone 12 "Phase A" >/dev/null 2>&1; echo $? ) )
expect "the SET payload carries exactly what the resolver returned" 0 "$RC"
case "$(cat "$T/ms3.log")" in *'"milestone":4242'*) ok "and never re-derives the id itself" ;; *) bad "passthrough payload: $(cat "$T/ms3.log")" ;; esac
ms_run forgejo 12 ""
expect "forgejo: clearing a phase succeeds" 0 "$RC"
case "$MSLOG" in *'"milestone":0'*) ok "and sends the literal 0, which is the only form Forgejo acts on" ;; *) bad "forgejo clear payload: $MSLOG" ;; esac
ms_run github 12 ""
expect "github: clearing a phase succeeds" 0 "$RC"
case "$MSLOG" in *'"milestone":null'*) ok "and sends null, the only form GitHub resolves" ;; *) bad "github clear payload: $MSLOG" ;; esac
ms_run forgejo 12 "Phase Z"
expect "an unresolvable title refuses with rc 2" 2 "$RC"
case "$MSERR" in *"Phase Z"*) ok "and names the title" ;; *) bad "refusal message: $MSERR" ;; esac
case "$MSLOG" in *PATCH*) bad "a PATCH was sent despite the refusal" ;; *) ok "and sends no PATCH (forge_issue_milestone, unresolvable title)" ;; esac
# The dry-run guard runs BEFORE the resolution, or every title is unresolvable under it: paginate
# returns a literal [] in dry-run, so a real title would take the refusal path (gate round 1).
RC=$( ( . "$LIB"; export FORGE_HOST=forgejo FORGE_REPO=o/r FORGE_API_URL=https://forge.example FORGE_DRY_RUN=1
        forge_api() { echo "REQUEST" >> "$T/ms2.log"; }
        : > "$T/ms2.log"
        forge_issue_milestone 12 "Phase A" >/dev/null 2>"$T/ms2.err"; echo $? ) )
expect "a dry-run SET prints the intended change instead of refusing a real title" 0 "$RC"
[ -s "$T/ms2.log" ] && bad "dry-run sent a request" || ok "and sends nothing at all"
grep -q 'Phase A' "$T/ms2.err" && ok "and names the phase it would set" || bad "dry-run said nothing useful"
# The 404 and rc 22 rows run on the CLEAR path, which resolves nothing, because w229's stub answers
# every call with one rc and a resolving writer would consume it on the GET (gate round 1, AC 5).
w229 "forge_issue_milestone names a 404 on stderr, rc 44 (#245)"     44 44 forge_issue_milestone 999 ""
w229 "forge_issue_milestone stays silent on success (#245)"           0  0 forge_issue_milestone 999 ""
w229 "forge_issue_milestone adds no second line on rc 22 (#245)"     22 22 forge_issue_milestone 999 ""
# Review round 1: two shapes where the writer acted on an answer it should have refused.
# An invalid FORGE_HOST makes forge_host REFUSE and print nothing, so a catch-all arm reads the
# refusal as "not forgejo" and sends GitHub's wire form; and a resolver that yields a JSON null or
# a non-numeric token turned a SET into a CLEAR, or sent an empty body, instead of refusing.
RC=$( ( . "$LIB"; export FORGE_HOST=gitea FORGE_REPO=o/r
        : > "$T/ms4.log"; forge_api() { echo "SENT $3" >> "$T/ms4.log"; }
        forge_issue_milestone 12 "" >/dev/null 2>&1; echo $? ) )
expect "an invalid FORGE_HOST refuses rather than guessing a wire form" 2 "$RC"
[ -s "$T/ms4.log" ] && bad "it sent a payload for an unknown host" || ok "and sends nothing (forge_issue_milestone, invalid FORGE_HOST)"
RC=$( ( . "$LIB"; export FORGE_HOST=forgejo FORGE_REPO=o/r
        : > "$T/ms5.log"; forge_api() { echo "SENT ${3-}" >> "$T/ms5.log"; }
        _forge_milestone_id() { printf '%s' null; }
        forge_issue_milestone 12 "Phase A" >/dev/null 2>"$T/ms5.err"; echo $? ) )
expect "a resolver yielding a JSON null refuses instead of CLEARING the field" 2 "$RC"
# Pin the digit gate by ITS OWN line, not by an rc any refusal gives (#257): jq refuses `--argjson
# abc` too, so rc 2 alone is satisfied by either guard and the gate could be deleted unseen.
[ "$(cat "$T/ms5.err")" = "forge-lib: milestone id for 'Phase A' on o/r is not a number: null" ] \
  && ok "and says so with the digit gate's own line (null)" || bad "null id stderr: $(cat "$T/ms5.err")"
case "$(cat "$T/ms5.log")" in *milestone*) bad "a null id reached the payload: $(cat "$T/ms5.log")" ;; *) ok "and sends no payload" ;; esac
RC=$( ( . "$LIB"; export FORGE_HOST=forgejo FORGE_REPO=o/r
        : > "$T/ms6.log"; forge_api() { echo "SENT ${3-}" >> "$T/ms6.log"; }
        _forge_milestone_id() { printf '%s' 'abc'; }
        forge_issue_milestone 12 "Phase A" >/dev/null 2>"$T/ms6.err"; echo $? ) )
expect "a non-numeric id refuses instead of sending an empty body" 2 "$RC"
[ "$(cat "$T/ms6.err")" = "forge-lib: milestone id for 'Phase A' on o/r is not a number: abc" ] \
  && ok "and says so with the digit gate's own line (abc)" || bad "non-numeric id stderr: $(cat "$T/ms6.err")"
[ -s "$T/ms6.log" ] && bad "it sent something for a non-numeric id" || ok "and sends nothing (forge_issue_milestone, non-numeric id)"

# --- #237: the 404 line survives a `set -e` caller. `forge_api ... >/dev/null; rc=$?` let errexit
# fire on the forge_api line before rc=$? ran, so the one shell mode forge_api's own comment
# designs for got the pre-#229 silence back. The capture is now `rc=0; ... || rc=$?`.
e237() {  # e237 <label> <stub-rc> <fn> <args...>: run the writer under `bash -c 'set -e; ...'`
  local label="$1" stubrc="$2" fn="$3"; shift 3
  local out; out="$(FORGE_HOST=forgejo FORGE_REPO=o/r STUBRC="$stubrc" bash -c '
    set -e; . "'"$LIB"'"; forge_api() { return "$STUBRC"; }; '"$fn"' "$@"; echo "rc=$?"' _ "$@" 2>"$T/e.err")"; local rc=$?
  case "$stubrc" in
    0)  [ "$out" = "rc=0" ] && [ ! -s "$T/e.err" ] && ok "$label" || bad "$label (out='$out' err='$(cat "$T/e.err")')" ;;
    44) [ "$rc" = 44 ] && grep -q "$fn" "$T/e.err" && grep -q 'HTTP 404' "$T/e.err" && ok "$label" || bad "$label (rc=$rc err='$(cat "$T/e.err")')" ;;
    *)  bad "$label (unhandled stub rc $stubrc: a case that asserts nothing counts nothing)" ;;
  esac
}
e237 "forge_issue_comment under set -e: silent success, rc 0 (#237)"    0  forge_issue_comment 7 b
e237 "forge_issue_comment under set -e: the 404 line and rc 44 (#237)"  44 forge_issue_comment 7 b
e237 "forge_issue_close under set -e: silent success (#237)"             0  forge_issue_close 7
e237 "forge_issue_close under set -e: the 404 line and rc 44 (#237)"    44 forge_issue_close 7
e237 "forge_issue_edit under set -e: silent success (#237)"              0  forge_issue_edit 7 new
e237 "forge_issue_edit under set -e: the 404 line and rc 44 (#237)"     44 forge_issue_edit 7 new

# --- forge_host decides by the URL's authority, never by a glob (#212) ---
echo "== forge_host: the host slot only =="
hostof() {  # hostof <origin-url> [FORGE_API_URL]: forge_host in a fresh repo with that origin
  local d; d="$(mktemp -d "$T/fh.XXXXXX")"
  ( cd "$d" && git init -q . && git remote add origin "$1" && . "$LIB" && FORGE_API_URL="${2:-}" forge_host 2>/dev/null; echo "rc=$?" )
}
for u in 'https://git:git@github.com/o/r' 'ssh://git@github.com:22/o/r' 'git@github.com:o/r' 'github.com:o/r' 'https://github.com/o/r' 'https://GitHub.com/o/r' 'noreply@github.com:o/r'; do
  r="$(hostof "$u" https://forge.example)"
  [ "$r" = "$(printf 'github\nrc=0')" ] && ok "github.com in the host slot is github: $u" || bad "not github: $u -> $r"
done
for u in 'https://evil.internal/x/y?z=@github.com/' 'https://evil.internal?@github.com/o/r' 'https://evil.internal#@github.com/o/r' 'https://github.com.evil.internal/o/r' 'ssh://[::1]/o/r' 'https://forgejo.example:3000/o/r'; do
  r="$(hostof "$u" https://forge.example)"
  [ "$r" = "$(printf 'forgejo\nrc=0')" ] && ok "github.com outside the host slot is not github: $u" || bad "misclassified: $u -> $r"
done
r="$(hostof 'https://evil.internal/x/y?z=@github.com/')"
[ "$r" = "$(printf 'github\nrc=0')" ] && ok "with no FORGE_API_URL the non-github default is still github (unchanged)" || bad "default changed: $r"
# The mutant: the v15 glob back in place must fail the crafted URL.
MUT="$T/forge-lib-mut.sh"; sed 's|^    github.com.ssh.github.com) echo github ;;.*$|    *) case "$url" in *://github.com/*\|*://*@github.com/*\|git@github.com:*) echo github; return 0;; esac; if [ -n "${FORGE_API_URL:-}" ]; then echo forgejo; else echo github; fi; return 0 ;;|' "$LIB" > "$MUT"
grep -q '^    github.com|ssh.github.com) echo github ;;' "$LIB" && ok "mutant ledger: the host compare is exact" || bad "mutant ledger: compare line not found"
cmp -s "$LIB" "$MUT" && bad "mutant ledger: the sed did not apply" || ok "mutant ledger: the mutant differs from the lib"
d="$(mktemp -d "$T/fh.XXXXXX")"; r="$( cd "$d" && git init -q . && git remote add origin 'https://evil.internal/x/y?z=@github.com/' && . "$MUT" && FORGE_API_URL=https://forge.example forge_host 2>/dev/null )"
[ "$r" = github ] && ok "mutant: the v15 glob classifies the crafted URL as github (the case can fail)" || bad "mutant did not misclassify (got '$r')"

echo "== _forge_token: the credential host is the authority, port kept =="
tokhost() {  # tokhost <FORGE_API_URL>: the host= line _forge_token hands to git credential fill
  rm -f "$T/credhost.txt"   # a stale capture must never satisfy the next case (review)
  ( . "$LIB"; export FORGE_API_URL="$1" FORGE_TOKEN_ENV=NOPE_UNSET FORGE_NO_GIT_CREDENTIALS=0
    git() { if [ "$1" = credential ]; then sed -n 's/^host=//p' > "$T/credhost.txt"; printf 'password=x\n'; else command git "$@"; fi; }
    _forge_token >/dev/null 2>&1; cat "$T/credhost.txt" )
}
expect "a plain instance URL asks for its host" forgejo.example "$(tokhost https://forgejo.example/api/v1)"
expect "a port is kept in the credential request" forgejo.example:3000 "$(tokhost https://forgejo.example:3000/)"
expect "a fragment cannot smuggle github.com into the request" evil.internal "$(tokhost 'https://evil.internal#@github.com')"
expect "nor a query" evil.internal "$(tokhost 'https://evil.internal?@github.com')"
expect "userinfo is stripped from the request" forgejo.example "$(tokhost 'https://git:git@forgejo.example/')"
expect "the host's case is preserved: git's credential store keys on the spelling as given" Forgejo.Example:3000 "$(tokhost https://Forgejo.Example:3000/)"
expect "a scheme-less FORGE_API_URL still yields its host with the port" forgejo.example:3000 "$(tokhost forgejo.example:3000/api/v1)"

echo "== _forge_url_host: the fixture table =="
uh() { ( . "$LIB"; _forge_url_host "$@" ); }
expect "bracketed IPv6 with a port, host only" '[::1]' "$(uh 'https://[::1]:8080/o/r')"
expect "bracketed IPv6 with a port, kept" '[::1]:8080' "$(uh 'https://[::1]:8080/o/r' keep-port)"
expect "scp form with a bracketed host" '[::1]' "$(uh 'git@[::1]:o/r')"
expect "two @ before the brackets: the last one ends the user" '[::1]' "$(uh 'a@b@[::1]:o/r')"
expect "brackets in the PATH of a plain scp URL do not move the host" 'github.com' "$(uh 'git@github.com:o/r@[x]:y')"
expect "a slash before the first colon is a local path, brackets or not" '' "$(uh 'a/b@[::1]:o/r')"
expect "file:// has an empty authority" '' "$(uh 'file:///x')"
expect "an absolute path with a colon is not scp form" '' "$(uh '/tmp/a:b/o/r')"
expect "a relative path is not scp form" '' "$(uh './host:o/r')"
expect "a scheme URL with no path" 'host' "$(uh 'ssh://host:2222')"
expect "a password containing @ : the last @ ends the userinfo" 'host' "$(uh 'ssh://user:p@ss@host/o/r')"
expect "ssh.github.com is GitHub" github "$(hostof 'ssh://git@ssh.github.com:443/o/r' https://forge.example | head -1)"

# --- #552: forge_workflow_dir, the directory the host's runner reads ----------------------------
# Forgejo reads .forgejo/workflows, then .gitea/workflows, then .github/workflows; GitHub reads
# .github/workflows only, so a GitHub repo carrying a .forgejo/ mirror is never judged by it. The
# first EXISTING directory wins (a file of that name does not count); none is rc 1 and no output,
# and an invalid host is forge_host's rc with no output. /ci-health discovers from this answer.
echo "== forge_workflow_dir: the host's own workflow directory (#552) =="
wfd552() {  # wfd552 <lib> <FORGE_HOST> [dir...]: stdout then rc; a name ending in = is made a FILE
  local lib="$1" h="$2" d x; shift 2; d="$(mktemp -d "$T/wfd.XXXXXX")"
  ( cd "$d" && git init -q . && for x in "$@"; do case "$x" in *=) mkdir -p "$(dirname "${x%=}")"; : > "${x%=}" ;; *) mkdir -p "$x" ;; esac; done
    . "$lib" && FORGE_HOST="$h" forge_workflow_dir 2>/dev/null; echo "rc=$?" )
}
row552_fj_all()   { [ "$(wfd552 "$1" forgejo .github/workflows .gitea/workflows .forgejo/workflows)" = "$(printf '.forgejo/workflows\nrc=0')" ]; }
row552_fj_gitea() { [ "$(wfd552 "$1" forgejo .github/workflows .gitea/workflows)" = "$(printf '.gitea/workflows\nrc=0')" ]; }
row552_fj_gh()    { [ "$(wfd552 "$1" forgejo .github/workflows)" = "$(printf '.github/workflows\nrc=0')" ]; }
row552_fj_none()  { [ "$(wfd552 "$1" forgejo .forgejo)" = "rc=1" ]; }
row552_fj_file()  { [ "$(wfd552 "$1" forgejo .forgejo/workflows= .github/workflows)" = "$(printf '.github/workflows\nrc=0')" ]; }
row552_gh_only()  { [ "$(wfd552 "$1" github .forgejo/workflows .gitea/workflows .github/workflows)" = "$(printf '.github/workflows\nrc=0')" ]; }
row552_gh_none()  { [ "$(wfd552 "$1" github .forgejo/workflows .gitea/workflows)" = "rc=1" ]; }
row552_bad_host() { [ "$(wfd552 "$1" gitlab .github/workflows)" = "rc=2" ]; }
row552_fj_all "$LIB"   && ok "Forgejo prefers .forgejo/workflows over .gitea and .github" || bad "Forgejo order: $(wfd552 "$LIB" forgejo .github/workflows .gitea/workflows .forgejo/workflows | tr '\n' ' ')"
row552_fj_gitea "$LIB" && ok "Forgejo falls back to .gitea/workflows before .github" || bad "Forgejo gitea fallback: $(wfd552 "$LIB" forgejo .github/workflows .gitea/workflows | tr '\n' ' ')"
row552_fj_gh "$LIB"    && ok "Forgejo falls back to .github/workflows last" || bad "Forgejo github fallback"
row552_fj_none "$LIB"  && ok "Forgejo with no workflow directory: rc 1 and no output" || bad "Forgejo none: $(wfd552 "$LIB" forgejo .forgejo | tr '\n' ' ')"
row552_fj_file "$LIB"  && ok "a FILE named .forgejo/workflows is not a workflow directory" || bad "file counted as a directory"
row552_gh_only "$LIB"  && ok "GitHub reads .github/workflows whatever else exists" || bad "GitHub order: $(wfd552 "$LIB" github .forgejo/workflows .gitea/workflows .github/workflows | tr '\n' ' ')"
row552_gh_none "$LIB"  && ok "GitHub with only .forgejo and .gitea directories: rc 1 and no output" || bad "GitHub none: $(wfd552 "$LIB" github .forgejo/workflows .gitea/workflows | tr '\n' ' ')"
row552_bad_host "$LIB" && ok "an invalid FORGE_HOST: forge_host's rc 2 and no output" || bad "bad host: $(wfd552 "$LIB" gitlab .github/workflows | tr '\n' ' ')"
mut552() {  # mut552 <label> <old> <new> <row-fn>: the row must FAIL on the mutated lib
  if ! python3 - "$LIB" "$T/lib552" "$2" "$3" 2> "$T/m552err" <<'PY'
import sys
s=open(sys.argv[1]).read(); old,new=sys.argv[3],sys.argv[4]; n=s.count(old)
if n!=1: sys.exit("anchor count %d for %r"%(n,old))
open(sys.argv[2],'w').write(s.replace(old,new))
PY
  then bad "#552 mutant '$1' did not apply: $(cat "$T/m552err")"; return; fi
  if $4 "$T/lib552"; then bad "#552 MUTANT SURVIVED: $1"; else ok "#552 mutant '$1' dies"; fi
}
FJ552='    forgejo) set -- .forgejo/workflows .gitea/workflows .github/workflows ;;'
mut552 'Forgejo order changed (.github first)' "$FJ552" '    forgejo) set -- .github/workflows .forgejo/workflows .gitea/workflows ;;' row552_fj_all
mut552 '.gitea dropped from the Forgejo order' "$FJ552" '    forgejo) set -- .forgejo/workflows .github/workflows ;;' row552_fj_gitea
mut552 'the Forgejo order used on GitHub' '    github)  set -- .github/workflows ;;' '    github)  set -- .forgejo/workflows .gitea/workflows .github/workflows ;;' row552_gh_only
mut552 'a missing directory not skipped' '    [ -d "$d" ] && { printf '"'"'%s\n'"'"' "$d"; return 0; }' '    printf '"'"'%s\n'"'"' "$d"; return 0' row552_fj_gitea
mut552 'existence instead of a directory' '    [ -d "$d" ] && {' '    [ -e "$d" ] && {' row552_fj_file
mut552 'none answers 0' '  return 1    # no workflow directory for this host' '  return 0' row552_fj_none
mut552 'an invalid host falls through to GitHub' '  host="$(forge_host)" || return   # an invalid host: its one line, its rc, no output' '  host="$(forge_host 2>/dev/null || echo github)"' row552_bad_host

# --- #216: forge_repo cuts the slug after the SAME authority _forge_url_host isolates ---------
# v16 kept a second parser (`*://*/*` and `*:*/*` globs) that disagreed with the host helper on
# the shapes #212 was written for: `git@[::1]:o/r` printed `:1]:o/r`. Now one authority
# isolation serves both. A refusal names the URL with scheme-form userinfo redacted, because a
# remote can carry `user:token@` and the message lands in a hook's output (#229 review).
echo "== forge_repo: one authority isolation (#216) =="
repoof() {  # repoof <origin-url>: forge_repo in a fresh repo with that origin; stdout then rc
  local d; d="$(mktemp -d "$T/fr.XXXXXX")"
  ( cd "$d" && git init -q . && git remote add origin "$1" && . "$LIB" && forge_repo 2>"$d/err"; echo "rc=$?"; cat "$d/err" )
}
for u in 'ssh://git@github.com:22/o/r' 'https://github.com/o/r.git' 'git@github.com:o/r.git' 'ssh://git@[::1]:22/o/r' 'https://user:pa:ss@h/o/r' 'ssh://host:2222/o/r'; do
  expect "baseline slug unchanged: $u" "$(printf 'o/r\nrc=0')" "$(repoof "$u")"
done
expect "scp form with a bracketed IPv6 host cuts after ]: (was :1]:o/r)" "$(printf 'o/r\nrc=0')" "$(repoof 'git@[::1]:o/r')"
expect "a query is stripped from a scheme-form slug (new on v17)" "$(printf 'o/r\nrc=0')" "$(repoof 'https://h/o/r?x=1')"
expect "a fragment is stripped from a scheme-form slug (new on v17)" "$(printf 'o/r\nrc=0')" "$(repoof 'https://h/o/r#frag')"
expect "query and fragment together" "$(printf 'o/r\nrc=0')" "$(repoof 'https://h/o/r?x=1#f')"
expect "the scp form has no query syntax: bytes are kept" "$(printf 'o/r?legacy\nrc=0')" "$(repoof 'git@host:o/r?legacy')"
expect "a trailing slash and .git are both stripped, in that order" "$(printf 'o/r\nrc=0')" "$(repoof 'git@host:o/r.git/')"
r="$(repoof '/path/with:colon/o/r')"
case "$r" in "rc=2"*"cannot parse owner/repo from remote '/path/with:colon/o/r'"*"a local path has no host"*) ok "a local path with a colon is refused, naming the real path (git-clone(1): a slash before the first colon is never scp form)";; *) bad "colon path: $r";; esac
case "$r" in *"remote 'colon/o/r'"*) bad "the refusal named a fabricated sub-path";; *) ok "the refusal does not name a fabricated sub-path";; esac
r="$(repoof './o/r')"
case "$r" in "rc=2"*"cannot parse owner/repo from remote './o/r'"*) ok "a relative path is refused as before";; *) bad "relative path: $r";; esac
r="$(repoof 'file:///srv/git/o/r')"
case "$r" in "rc=2"*"file:///srv/git/o/r"*) ok "file:// has an empty authority and is refused naming the URL";; *) bad "file://: $r";; esac
r="$(repoof 'git@host:/o/r')"
case "$r" in "rc=2"*) ok "git@host:/o/r stays refused on v17 (scoped out of #216)";; *) bad "git@host:/o/r: $r";; esac
r="$(repoof 'https://user:s3cret@h/x')"
case "$r" in *s3cret*) bad "a refusal printed the credential from the remote URL";; "rc=2"*) ok "a refusal redacts scheme-form userinfo (a remote can carry user:token@)";; *) bad "single-segment refusal: $r";; esac
r="$(repoof 'https://user:p@ss@h/x')"
case "$r" in *"remote 'https://***@h/x'"*) ok "the redaction cuts at the LAST @ of the authority, so a password containing @ leaves no tail (review round 1)";; *) bad "password with @: $r";; esac
r="$(repoof 'https://h/x@y')"
case "$r" in *"remote 'https://h/x@y'"*) ok "an @ in the path is not userinfo and is not redacted";; *) bad "@ in path: $r";; esac
r="$(repoof 'https://h/a/b/c')"
case "$r" in "rc=2"*"not a plain owner/repo"*) ok "three segments are still refused as not a plain owner/repo";; *) bad "three segments: $r";; esac
# The mutant: the bracket-aware scp cut replaced by a first-colon cut must print :1]:o/r.
MUT216="$T/forge-lib-mut216.sh"; sed 's|^\( *\)\\\[\*\\\]\*) path="${url#\*\\\]:}" ;; *# bracket-aware cut.*$|\1\\[*\\]*) path="${url#*:}" ;;|' "$LIB" > "$MUT216"
grep -q '# bracket-aware cut: the #216 mutant replaces this line$' "$LIB" && ok "mutant ledger (#216): the bracket-aware cut line exists" || bad "mutant ledger (#216): cut line not found"
cmp -s "$LIB" "$MUT216" && bad "mutant ledger (#216): the sed did not apply" || ok "mutant ledger (#216): the mutant differs from the lib"
d="$(mktemp -d "$T/fr.XXXXXX")"; r="$( cd "$d" && git init -q . && git remote add origin 'git@[::1]:o/r' && . "$MUT216" && forge_repo 2>/dev/null )"
[ "$r" = ':1]:o/r' ] && ok "mutant (#216): a first-colon cut prints :1]:o/r, so the bracket case can fail" || bad "mutant (#216) did not misbehave (got '$r')"

# --- #560: host detection reads the ONLY remote when the named one (origin by default) is absent --
# forge_host and forge_repo read `git remote get-url "${FORGE_REMOTE:-origin}"` as before; only when
# that is empty AND FORGE_REMOTE is empty (from any source) do they list the remotes, and exactly
# one listed remote supplies the URL. A named FORGE_REMOTE, exported or from .forge.conf, is never
# replaced. rem560 builds a fresh repo with the given remotes (name=url words) and an optional
# .forge.conf, exports the VAR=value words, and prints stdout, rc=N, then stderr. L560 is the
# library under test, so the mutants below rerun the same rows against a damaged copy.
echo "== #560: host detection reads the only remote =="
L560="$LIB"
FU560='ssh://git@forge.example.com:2222/o/r.git'
API560='FORGE_API_URL=https://forge.example.com'
MSG560="forge-lib: cannot parse owner/repo from remote '' (a local path has no host); set FORGE_REPO in .forge.conf"
mkdir -p "$T/g560bin"
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "$GITLOG560"\nexec %s "$@"\n' "$(command -v git)" > "$T/g560bin/git"; chmod +x "$T/g560bin/git"
rem560() {  # rem560 <conf-text|""> <"name=url ..."> [VAR=value ...] -- <command words>
  local conf="$1" spec="$2" d s; shift 2
  d="$(mktemp -d "$T/r560.XXXXXX")"
  ( cd "$d" && git init -q . || exit 99
    for s in $spec; do git remote add "${s%%=*}" "${s#*=}" || exit 99; done
    [ -z "$conf" ] || printf '%s\n' "$conf" > .forge.conf
    while [ "$1" != -- ]; do export "$1"; shift; done; shift
    . "$L560" || exit 98
    "$@" 2> "$d/err"; echo "rc=$?"; cat "$d/err" )
}
cnt560() { forge_host >/dev/null; : > "$GITLOG560"; forge_host >/dev/null; printf '%s %s\n' "$(wc -l < "$GITLOG560" | tr -d ' ')" "$(grep -cx remote "$GITLOG560")"; }
c560() {  # c560 <conf-text|""> <spec> [VAR=value ...]: "<git calls> <git remote listings>" of a WARM forge_host
  local conf="$1" spec="$2"; shift 2
  : > "$T/gitlog560"
  rem560 "$conf" "$spec" PATH="$T/g560bin:$PATH" GITLOG560="$T/gitlog560" "$@" -- cnt560 | head -1; }
row560_sole_host() { [ "$(rem560 "$API560" "forgejo=$FU560" -- forge_host)" = "$(printf 'forgejo\nrc=0')" ]; }
row560_sole_repo() { [ "$(rem560 "$API560" "forgejo=$FU560" -- forge_repo)" = "$(printf 'o/r\nrc=0')" ]; }
row560_named_missing() { [ "$(rem560 "" "forgejo=$FU560" FORGE_REMOTE=nosuch -- forge_repo)" = "$(printf 'rc=2\n%s' "$MSG560")" ]; }
row560_file_missing() { [ "$(rem560 "FORGE_REMOTE=nosuch" "forgejo=$FU560" -- forge_repo)" = "$(printf 'rc=2\n%s' "$MSG560")" ]; }
row560_file_beats_origin() { [ "$(rem560 $'FORGE_REMOTE=forgejo\n'"$API560" "origin=ssh://git@github.com/a/b.git forgejo=$FU560" -- forge_host)" = "$(printf 'forgejo\nrc=0')" ]; }
row560_count_origin() { [ "$(c560 "$API560" "origin=$FU560")" = "1 0" ]; }
row560_count_sole() { [ "$(c560 "$API560" "forgejo=$FU560")" = "3 1" ]; }
row560_sole_host && ok "#560: a sole remote forgejo with a .forge.conf FORGE_API_URL is detected as forgejo, nothing exported" || bad "#560: sole remote forge_host: $(rem560 "$API560" "forgejo=$FU560" -- forge_host)"
row560_sole_repo && ok "#560: the same repo's forge_repo prints o/r with an empty stderr" || bad "#560: sole remote forge_repo: $(rem560 "$API560" "forgejo=$FU560" -- forge_repo)"
expect "#560: zero remotes: forge_host is github, as before" "$(printf 'github\nrc=0')" "$(rem560 "$API560" "" -- forge_host)"
expect "#560: zero remotes: forge_repo refuses with the exact message, as before" "$(printf 'rc=2\n%s' "$MSG560")" "$(rem560 "$API560" "" -- forge_repo)"
expect "#560: two remotes without origin: forge_host is github, as before" "$(printf 'github\nrc=0')" "$(rem560 "$API560" "forgejo=$FU560 backup=ssh://git@backup.example.com/p/q.git" -- forge_host)"
expect "#560: two remotes without origin: forge_repo refuses with the exact message, as before" "$(printf 'rc=2\n%s' "$MSG560")" "$(rem560 "$API560" "forgejo=$FU560 backup=ssh://git@backup.example.com/p/q.git" -- forge_repo)"
expect "#560: an exported FORGE_REMOTE=forgejo selects it among two remotes" "$(printf 'o/r\nrc=0')" "$(rem560 "" "forgejo=$FU560 backup=ssh://git@github.com/x/y.git" FORGE_REMOTE=forgejo -- forge_repo)"
row560_named_missing && ok "#560: an exported FORGE_REMOTE=nosuch is not replaced by the sole remote: rc 2, the exact message" || bad "#560: exported nosuch: $(rem560 "" "forgejo=$FU560" FORGE_REMOTE=nosuch -- forge_repo)"
expect "#560: a .forge.conf FORGE_REMOTE=backup still selects that remote" "$(printf 'p/q\nrc=0')" "$(rem560 "FORGE_REMOTE=backup" "forgejo=$FU560 backup=ssh://git@backup.example.com/p/q.git" -- forge_repo)"
row560_file_missing && ok "#560: a .forge.conf FORGE_REMOTE=nosuch is not replaced by the sole remote: rc 2, the exact message" || bad "#560: file nosuch: $(rem560 "FORGE_REMOTE=nosuch" "forgejo=$FU560" -- forge_repo)"
expect "#560: origin plus backup: origin's slug, as before" "$(printf 'o/r\nrc=0')" "$(rem560 "" "origin=$FU560 backup=ssh://git@backup.example.com/p/q.git" -- forge_repo)"
expect "#560: a github origin plus a forge backup: origin's slug a/b" "$(printf 'a/b\nrc=0')" "$(rem560 "" "origin=ssh://git@github.com/a/b.git backup=$FU560" -- forge_repo)"
expect "#560: a sole remote that is a local path is refused naming that path" "$(printf "rc=2\nforge-lib: cannot parse owner/repo from remote '/srv/git/o/r' (a local path has no host); set FORGE_REPO in .forge.conf")" "$(rem560 "" "forgejo=/srv/git/o/r" -- forge_repo)"
row560_file_beats_origin && ok "#560: a .forge.conf FORGE_REMOTE=forgejo beats a listed github origin in forge_host" || bad "#560: file FORGE_REMOTE over origin (forge_host): $(rem560 $'FORGE_REMOTE=forgejo\n'"$API560" "origin=ssh://git@github.com/a/b.git forgejo=$FU560" -- forge_host)"
expect "#560: a .forge.conf FORGE_REMOTE=forgejo beats a listed github origin in forge_repo" "$(printf 'o/r\nrc=0')" "$(rem560 $'FORGE_REMOTE=forgejo\n'"$API560" "origin=ssh://git@github.com/a/b.git forgejo=$FU560" -- forge_repo)"
row560_count_origin && ok "#560: warm forge_host with origin makes one git call and no git remote listing" || bad "#560: origin count: $(c560 "$API560" "origin=$FU560")"
row560_count_sole && ok "#560: warm forge_host with a sole forgejo remote makes three git calls with one listing" || bad "#560: sole count: $(c560 "$API560" "forgejo=$FU560")"
expect "#560: an exported FORGE_REMOTE (even a missing one) never lists the remotes" "0" "$(c560 "$API560" "forgejo=$FU560" FORGE_REMOTE=nosuch | cut -d' ' -f2)"
expect "#560: a .forge.conf FORGE_REMOTE (even a missing one) never lists the remotes" "0" "$(c560 $'FORGE_REMOTE=nosuch\n'"$API560" "forgejo=$FU560" | cut -d' ' -f2)"
mut560() {  # mut560 <label> <old> <new> <row-fn>: the row must FAIL on the mutated lib
  local label="$1"
  if ! python3 - "$LIB" "$T/lib560" "$2" "$3" 2> "$T/m560err" <<'PY'
import sys
s=open(sys.argv[1]).read(); old,new=sys.argv[3],sys.argv[4]; n=s.count(old)
if n!=1: sys.exit("anchor count %d for %r"%(n,old))
open(sys.argv[2],'w').write(s.replace(old,new))
PY
  then bad "#560 mutant '$label' did not apply: $(cat "$T/m560err")"; return; fi
  if L560="$T/lib560" $4; then bad "#560 MUTANT SURVIVED: $label"; else ok "#560 mutant '$label' dies"; fi
}
GU560='  url="$(git remote get-url "${FORGE_REMOTE:-origin}" 2>/dev/null || true)"'
mut560 'sole-remote fallback dropped (forge_host)' '  if [ -z "$url" ] && [ -z "${FORGE_REMOTE-}" ]; then' '  if false; then' row560_sole_host
mut560 'sole-remote fallback dropped (forge_repo)' '  if [ -z "$url" ] && [ -z "${FORGE_REMOTE-}" ]; then' '  if false; then' row560_sole_repo
mut560 'the fallback replaces a named but missing FORGE_REMOTE' '  if [ -z "$url" ] && [ -z "${FORGE_REMOTE-}" ]; then' '  if [ -z "$url" ]; then' row560_named_missing
mut560 'the fallback replaces a named but missing file FORGE_REMOTE' '  if [ -z "$url" ] && [ -z "${FORGE_REMOTE-}" ]; then' '  if [ -z "$url" ]; then' row560_file_missing
mut560 'sole-remote rule tested before origin' "$GU560" '  url=""; [ -n "$(git remote)" ] || :'$'\n'"$GU560" row560_count_origin
mut560 'remotes listed on the origin path' '  if [ -z "$url" ] && [ -z "${FORGE_REMOTE-}" ]; then' '  if [ -z "${FORGE_REMOTE-}" ]; then' row560_count_origin
mut560 'a file-sourced FORGE_REMOTE ignored (exported-only)' "$GU560" '  case " ${_FORGE_FROM_FILE-} " in *" FORGE_REMOTE "*) url="$(git remote get-url origin 2>/dev/null || true)" ;; *)'$'\n'"$GU560"' ;; esac' row560_file_beats_origin
mut560 'the sole remote is not read (three calls asserted)' '*) url="$(git remote get-url -- "$names" 2>/dev/null || true)" ;; esac' '*) ;; esac' row560_count_sole

# --- #235: an scp remote whose PATH carries an @ is refused, never printed as a slug ----------
# git reads `x-access-token:TOKEN@host:o/r` as host x-access-token and path TOKEN@host:o/r, so no
# slug forge-lib could print names a clonable repository, and the string a user pasted as a token
# would otherwise be interpolated into every API request path this library builds. Refused, with
# the remote redacted at its last @; _forge_url_host is unchanged (it already returns git's read).
echo "== forge_repo: an @ in the scp path is refused (#235) =="
r="$(repoof 'x-access-token:TOKEN@host:o/r')"
case "$r" in "rc=2"*"remote '***@host:o/r'"*) ok "a userinfo-shaped scp remote is refused, redacted at the last @ (#235)";; *) bad "userinfo-shaped scp remote: $r";; esac
case "$r" in *TOKEN*) bad "the token reached a stream";; *) ok "and the token appears on neither stream";; esac
r="$(repoof 'user:p@ss@host:o/r')"
case "$r" in "rc=2"*"remote '***@host:o/r'"*) ok "a password containing @ is redacted whole";; *) bad "password with @: $r";; esac
case "$r" in *p@ss*) bad "the password reached a stream";; *) ok "and the password appears on neither stream";; esac
r="$(repoof 'user@host:o/r@x')"
case "$r" in "rc=2"*"remote '***@x'"*) ok "an @ in the scp path alone is refused, redacted at the last @";; *) bad "@ in scp path: $r";; esac
expect "git@host:o/r is unchanged" "$(printf 'o/r\nrc=0')" "$(repoof 'git@host:o/r')"
expect "a@b@host:o/r (the last @ ends the user, as ssh reads it) is unchanged" "$(printf 'o/r\nrc=0')" "$(repoof 'a@b@host:o/r')"
expect "_forge_url_host reads the repro as git does: host x-access-token" 'x-access-token' "$(uh 'x-access-token:TOKEN@host:o/r')"
MUT235="$T/forge-lib-mut235.sh"; sed '/# an @ in the scp path is a credential shape, refuse (#235)$/d' "$LIB" > "$MUT235"
grep -q '# an @ in the scp path is a credential shape, refuse (#235)$' "$LIB" && ok "mutant ledger (#235): the refusal line exists" || bad "mutant ledger (#235): refusal line not found"
cmp -s "$LIB" "$MUT235" && bad "mutant ledger (#235): the sed did not apply" || ok "mutant ledger (#235): the mutant differs from the lib"
d="$(mktemp -d "$T/fr.XXXXXX")"; r="$( cd "$d" && git init -q . && git remote add origin 'x-access-token:TOKEN@host:o/r' && . "$MUT235" && forge_repo 2>/dev/null )"
[ "$r" = 'TOKEN@host:o/r' ] && ok "mutant (#235): without the refusal the token is printed as a slug again" || bad "mutant (#235) did not misbehave (got '$r')"

# --- #248: the body-region primitives, the contract that keeps three writers from contending -----
#
# The gate for #248 found that a rule in a governance doc CANNOT reach the third writer, because the
# phase review lands in the optional forge-kit-roadmap group and check-restatements.sh neither scans
# it nor can be made to. So the contract lives here, in devops, which both groups already declare as
# a dependency, and it is enforced at the moment of the write rather than by a guard over prose.

BODY_FIXTURE='Author text above.

<!-- gate-verdict:start -->
old verdict
<!-- gate-verdict:end -->

Author text between.

<!-- brief-decision:start -->
the brief owns this
<!-- brief-decision:end -->

Author text below.'

# A stub that serves the fixture on GET and records what a PATCH would have sent.
bodystub() {
  forge_api() {
    case "$1" in
      GET)   printf '%s' "$BODY_FIXTURE" | jq -Rs '{body:.}' ;;
      PATCH) printf '%s' "$3" > "$T/patch.json"; echo "{}" ;;
    esac
  }
}
patched() { jq -r '.body' < "$T/patch.json" 2>/dev/null; }
# Why every check below reads a here-string, `grep -q 'X' <<< "$out"`, and never a pipe (#378).
# This suite runs under `set -uo pipefail`. In `printf '%s' "$out" | grep -q 'X'`, grep -q exits
# at its first match; if the producer is still writing, it gets SIGPIPE, the pipeline returns 141,
# and pipefail makes it fail although the pattern matched. A `|| exit N` row then reports a body
# that was composed correctly as broken (the crlf and own-region rows flaked this way under load),
# and a `&& exit N` or `! ...` row turns the 141 into "no match" and passes over a real regression.
# A here-string is written in full before grep reads it and leaves no producer to kill, so the
# status is grep's own. #413's guard (scripts/check-pipe-grep-q.sh) keeps the pipe form out.

echo "== #248: a region is spliced and nothing else moves =="
(
  . "$LIB"; export FORGE_HOST=forgejo FORGE_REPO=o/r; bodystub; rm -f "$T/patch.json"
  forge_body_region_set 7 gate gate-verdict "new verdict" || exit 9
  [ -f "$T/patch.json" ] || exit 1
  exit 0
)
[ $? -eq 0 ] && ok "set sends a PATCH" || bad "set did not send a PATCH"
(
  . "$LIB"; export FORGE_HOST=forgejo FORGE_REPO=o/r; bodystub; rm -f "$T/patch.json"
  forge_body_region_set 7 gate gate-verdict "new verdict" >/dev/null 2>&1
  out="$(patched)"
  grep -q 'new verdict' <<< "$out" || exit 1
  grep -q 'old verdict' <<< "$out" && exit 2
  grep -q 'the brief owns this' <<< "$out" || exit 3
  [ "$(printf '%s' "$out" | grep -c 'Author text')" = 3 ] || exit 4
  exit 0
)
case $? in
  0) ok "and the foreign region and every line of author text survive (grep and count; the exact bytes are pinned by the #264 L5 case)";;
  1) bad "the new content is not in the written body";;
  2) bad "the old content of the region survived";;
  3) bad "the foreign brief-decision region was destroyed";;
  4) bad "author text was lost";;
  *) bad "the splice case errored";;
esac
(
  . "$LIB"; export FORGE_HOST=forgejo FORGE_REPO=o/r; bodystub; rm -f "$T/patch.json"
  forge_body_region_set 7 brief gate-verdict "hijack" >/dev/null 2>&1; rc=$?
  [ "$rc" = 101 ] || exit 1
  [ -f "$T/patch.json" ] && exit 2
  exit 0
)
case $? in
  0) ok "a prefix that does not match the region refuses with 101 and sends nothing";;
  1) bad "the prefix refusal did not return 101";;
  2) bad "the prefix refusal still sent a PATCH";;
  *) bad "the prefix case errored";;
esac

echo "== #248: set inserts when absent, replaces when present, never duplicates =="
(
  . "$LIB"; export FORGE_HOST=forgejo FORGE_REPO=o/r; bodystub; rm -f "$T/patch.json"
  forge_body_region_set 7 gate gate-alternatives "fresh" >/dev/null 2>&1 || exit 9
  out="$(patched)"
  [ "$(printf '%s' "$out" | grep -c 'gate-alternatives:start')" = 1 ] || exit 1
  [ "$(printf '%s' "$out" | grep -c 'gate-alternatives:end')" = 1 ] || exit 2
  exit 0
)
[ $? -eq 0 ] && ok "inserting an absent region adds exactly one start and one end marker" || bad "insert produced the wrong marker count"
(
  . "$LIB"; export FORGE_HOST=forgejo FORGE_REPO=o/r; bodystub; rm -f "$T/patch.json"
  forge_body_region_set 7 gate gate-verdict "twice" >/dev/null 2>&1 || exit 9
  out="$(patched)"
  [ "$(printf '%s' "$out" | grep -c 'gate-verdict:start')" = 1 ] || exit 1
  exit 0
)
[ $? -eq 0 ] && ok "replacing a present region leaves exactly ONE marker pair, not two" || bad "replace duplicated the region"

echo "== #248: a body that moved under the writer is never overwritten =="
(
  . "$LIB"; export FORGE_HOST=forgejo FORGE_REPO=o/r; rm -f "$T/patch.json"
  # The counter lives in a FILE: forge_api is called through $( ), so a shell variable
  # incremented inside it is discarded with the subshell and every GET looks like the first.
  rm -f "$T/getn"
  forge_api() {
    case "$1" in
      GET) c=$(cat "$T/getn" 2>/dev/null || echo 0); c=$((c + 1)); echo "$c" > "$T/getn"
           if [ "$c" = 1 ]; then printf '%s' "$BODY_FIXTURE" | jq -Rs '{body:.}'
           else printf '%s' "$BODY_FIXTURE moved" | jq -Rs '{body:.}'; fi ;;
      PATCH) printf '%s' "$3" > "$T/patch.json"; echo "{}" ;;
    esac
  }
  forge_body_region_set 7 gate gate-verdict "x" >/dev/null 2>&1; rc=$?
  [ "$rc" = 102 ] || exit 1
  [ -f "$T/patch.json" ] && exit 2
  exit 0
)
case $? in
  0) ok "a body that changed between the read and the write refuses with 102 and sends nothing";;
  1) bad "the concurrency check did not return 102";;
  2) bad "the concurrency check still sent a PATCH";;
  *) bad "the concurrency case errored";;
esac

echo "== #248: a malformed marker pair refuses rather than guessing =="
(
  . "$LIB"; export FORGE_HOST=forgejo FORGE_REPO=o/r; rm -f "$T/patch.json"
  BODY_FIXTURE='text
<!-- gate-verdict:start -->
no end marker follows'
  bodystub
  forge_body_region_set 7 gate gate-verdict "x" >/dev/null 2>&1; rc=$?
  [ "$rc" = 103 ] || exit 1
  [ -f "$T/patch.json" ] && exit 2
  exit 0
)
case $? in
  0) ok "an unterminated region refuses with 103 and sends nothing";;
  1) bad "the unterminated region did not return 103";;
  2) bad "the unterminated region still sent a PATCH";;
  *) bad "the unterminated case errored";;
esac
(
  . "$LIB"; export FORGE_HOST=forgejo FORGE_REPO=o/r; rm -f "$T/patch.json"
  # TWO complete pairs. The unterminated case above is caught by the start-before-end guard as well,
  # so it cannot tell whether the count guard is doing anything; this shape can only be caught by
  # the count. A body with a region pasted twice is an ordinary hand edit, and splicing it on a
  # guess would eat everything between the first start and the last end.
  BODY_FIXTURE='one
<!-- gate-verdict:start -->
first
<!-- gate-verdict:end -->
middle
<!-- gate-verdict:start -->
second
<!-- gate-verdict:end -->
last'
  bodystub
  forge_body_region_set 7 gate gate-verdict "x" >/dev/null 2>&1; rc=$?
  [ "$rc" = 103 ] || exit 1
  [ -f "$T/patch.json" ] && exit 2
  exit 0
)
case $? in
  0) ok "a region present TWICE refuses with 103 too, which only the marker COUNT can catch";;
  1) bad "a duplicated region did not return 103";;
  2) bad "a duplicated region still sent a PATCH, eating everything between the two pairs";;
  *) bad "the duplicated-region case errored";;
esac

echo "== #248: clear removes both markers and leaves no scar =="
(
  . "$LIB"; export FORGE_HOST=forgejo FORGE_REPO=o/r; bodystub; rm -f "$T/patch.json"
  forge_body_region_clear 7 gate gate-verdict >/dev/null 2>&1 || exit 9
  out="$(patched)"
  grep -q 'gate-verdict' <<< "$out" && exit 1
  grep -q 'the brief owns this' <<< "$out" || exit 2
  printf '%s\n' "$out" | awk 'prev == "" && $0 == "" { found = 1 } { prev = $0 } END { exit !found }' && exit 3
  exit 0
)
case $? in
  0) ok "clear removes both markers and their span, leaving the foreign region intact";;
  1) bad "clear left a marker behind";;
  2) bad "clear destroyed the foreign region";;
  3) bad "clear left a double blank-line scar";;
  *) bad "the clear case errored";;
esac

echo "== #248: the read side has no prefix check, because reading is not writing =="
(
  . "$LIB"; export FORGE_HOST=forgejo FORGE_REPO=o/r; bodystub
  got="$(forge_body_region_get 7 brief-decision)" || exit 9
  [ "$got" = "the brief owns this" ] || exit 1
  exit 0
)
[ $? -eq 0 ] && ok "get returns a region's content with no prefix argument at all" || bad "get did not return the region content"
(
  . "$LIB"; export FORGE_HOST=forgejo FORGE_REPO=o/r; bodystub
  got="$(forge_body_region_get 7 gate-nonexistent)"; rc=$?
  [ "$rc" = 0 ] || exit 1
  [ -z "$got" ] || exit 2
  exit 0
)
[ $? -eq 0 ] && ok "and an absent region is empty and rc 0, not an error" || bad "get on an absent region did not return empty with rc 0"

echo "== #248: a whole-body write re-threads every region, INCLUDING the caller's own =="
(
  . "$LIB"; export FORGE_HOST=forgejo FORGE_REPO=o/r; bodystub; rm -f "$T/patch.json"
  forge_body_compose_preserving 7 "Entirely new body." >/dev/null 2>&1 || exit 9
  out="$(patched)"
  grep -q 'Entirely new body' <<< "$out" || exit 1
  grep -q 'old verdict' <<< "$out" || exit 2
  grep -q 'the brief owns this' <<< "$out" || exit 3
  grep -q 'Author text between' <<< "$out" && exit 4
  exit 0
)
case $? in
  0) ok "compose keeps EVERY region and drops only the author text the caller replaced";;
  1) bad "the composed body is not what was written";;
  2) bad "the gate-verdict region was dropped";;
  3) bad "the brief-decision region was dropped";;
  4) bad "author text the caller replaced survived anyway";;
  *) bad "the compose case errored";;
esac
(
  # The defect the first cut shipped: compose took a prefix and re-threaded only the regions that
  # did NOT match it, so a caller rewriting an author section with its own prefix deleted its own
  # regions and returned 0. For the gate that meant a Step 6 author write erasing the context its
  # own Step 2.9 had just written, which is the silently-dropped-write the contract exists to end.
  . "$LIB"; export FORGE_HOST=forgejo FORGE_REPO=o/r; bodystub; rm -f "$T/patch.json"
  forge_body_compose_preserving 7 "New." >/dev/null 2>&1 || exit 9
  out="$(patched)"
  grep -q 'old verdict' <<< "$out" || exit 1
  exit 0
)
case $? in
  0) ok "a caller does not lose its OWN regions, which the first cut did and returned 0 for";;
  9) bad "the own-region setup compose call failed";;
  1) bad "compose dropped the caller's own region";;
  *) bad "the own-region case errored";;
esac
(
  . "$LIB"; export FORGE_HOST=forgejo FORGE_REPO=o/r; bodystub; rm -f "$T/patch.json"
  forge_body_compose_preserving 7 "New body.
<!-- gate-verdict:start -->
mine, restated
<!-- gate-verdict:end -->" >/dev/null 2>&1 || exit 9
  out="$(patched)"
  [ "$(printf '%s' "$out" | grep -c 'gate-verdict:start')" = 1 ] || exit 1
  grep -q 'mine, restated' <<< "$out" || exit 2
  grep -q 'old verdict' <<< "$out" && exit 3
  exit 0
)
case $? in
  0) ok "a region the caller RESTATES in its new body is kept once, not duplicated";;
  1) bad "the restated region was duplicated";;
  2) bad "the caller's restated content was lost";;
  3) bad "the old content survived beside the restated one";;
  *) bad "the restate case errored";;
esac

echo "== #248: compose refuses every shape the splice refuses (one marker definition) =="
for shape in crlf trailing unterminated; do
  (
    . "$LIB"; export FORGE_HOST=forgejo FORGE_REPO=o/r; rm -f "$T/patch.json"
    case "$shape" in
      crlf)         BODY_FIXTURE="$(printf 'Author.\r\n<!-- brief-d:start -->\r\nPRECIOUS\r\n<!-- brief-d:end -->\r')" ;;
      trailing)     BODY_FIXTURE='Author.
<!-- brief-d:start --> note
PRECIOUS
<!-- brief-d:end -->' ;;
      unterminated) BODY_FIXTURE='Author.
<!-- brief-d:start -->
PRECIOUS' ;;
    esac
    bodystub
    forge_body_compose_preserving 7 "NEW BODY." >/dev/null 2>&1; rc=$?
    if [ "$shape" = crlf ]; then
      # CRLF is not malformed, it is what the GitHub web form produces. It must be PRESERVED.
      [ "$rc" = 0 ] || exit 1
      out="$(patched)"
      grep -q 'PRECIOUS' <<< "$out" || exit 2
    else
      [ "$rc" = 103 ] || exit 1
      [ -f "$T/patch.json" ] && exit 2
    fi
    exit 0
  )
  case $? in
    0) ok "compose handles the '$shape' shape the way the splice does";;
    1) bad "compose gave the wrong status on the '$shape' shape";;
    2) bad "compose destroyed or wrote on the '$shape' shape";;
    *) bad "the '$shape' case errored";;
  esac
done

echo "== #248: content carrying a marker line would LOCK the region, so it is refused =="
(
  . "$LIB"; export FORGE_HOST=forgejo FORGE_REPO=o/r; bodystub; rm -f "$T/patch.json"
  forge_body_region_set 7 gate gate-verdict 'prose
<!-- gate-verdict:end -->
more prose' >/dev/null 2>&1; rc=$?
  [ "$rc" = 103 ] || exit 1
  [ -f "$T/patch.json" ] && exit 2
  exit 0
)
case $? in
  0) ok "content holding a marker line is refused with 103, since it would lock the region forever";;
  1) bad "content holding a marker line was not refused";;
  2) bad "content holding a marker line was written";;
  *) bad "the marker-in-content case errored";;
esac

echo "== #248: a response that is not an issue is not treated as an empty body =="
(
  . "$LIB"; export FORGE_HOST=forgejo FORGE_REPO=o/r; rm -f "$T/patch.json"
  forge_api() { case "$1" in GET) echo '{"message":"Not Found"}';; PATCH) printf '%s' "$3" > "$T/patch.json"; echo "{}";; esac; }
  forge_body_region_set 7 gate gate-verdict "x" >/dev/null 2>&1; rc=$?
  [ "$rc" = 0 ] && exit 1
  [ -f "$T/patch.json" ] && exit 2
  exit 0
)
case $? in
  0) ok "a 2xx response with no body field refuses, rather than composing a body from nothing";;
  1) bad "a non-issue response was accepted as an empty body";;
  2) bad "a non-issue response still produced a PATCH, replacing the whole ticket";;
  *) bad "the non-issue case errored";;
esac
(
  . "$LIB"; export FORGE_HOST=forgejo FORGE_REPO=o/r
  forge_api() { return 44; }
  out="$(forge_body_region_get 7 gate-verdict 2>/dev/null)"; rc=$?
  [ "$rc" = 0 ] && exit 1
  exit 0
)
[ $? -eq 0 ] && ok "get propagates a FETCH FAILURE instead of answering empty like an absent region" || bad "get read a dead fetch as an absent region"

echo "== #248: an arity mistake returns 2 and the caller lives =="
for call in "forge_body_region_clear 7 gate" "forge_body_region_set 7 gate" "forge_body_compose_preserving 7"; do
  out="$(bash -c "set -uo pipefail; . '$LIB'; export FORGE_HOST=forgejo FORGE_REPO=o/r; $call >/dev/null 2>&1; echo \"SURVIVED rc=\$?\"" 2>/dev/null)"
  expect_name="${call%% *}"
  [ "$out" = "SURVIVED rc=2" ] && ok "$expect_name returns 2 on a short call and the caller lives" || bad "$expect_name killed the caller or gave the wrong code (got '$out')"
done

echo "== #248: a dry run decides BEFORE it would have fetched =="echo "== #248: a dry run decides BEFORE it would have fetched =="
(
  . "$LIB"; export FORGE_HOST=forgejo FORGE_REPO=o/r FORGE_API_URL=https://forge.example FORGE_DRY_RUN=1
  # A stub that FAILS the case if it is called at all, for any method including GET. forge_api
  # short-circuits GET under dry-run and returns an empty body, so a guard placed after the fetch
  # would splice against an empty string: the shape #254 had in forge_milestone_close, inside the primitive
  # built to make writing safe.
  forge_api() { echo "CALLED" > "$T/called"; }
  rm -f "$T/called"
  out="$(forge_body_region_set 7 gate gate-verdict "some new content" 2>&1)"; rc=$?
  [ "$rc" = 0 ] || exit 1
  [ -f "$T/called" ] && exit 2
  grep -q 'gate-verdict' <<< "$out" || exit 3
  grep -q '16 characters' <<< "$out" || exit 4
  exit 0
)
case $? in
  0) ok "dry-run names the region and the ARGUMENT character count, and makes no request at all";;
  1) bad "dry-run did not return 0";;
  2) bad "dry-run called forge_api, so the guard sits after the fetch (the shape #254 fixed)";;
  3) bad "dry-run did not name the region";;
  4) bad "dry-run did not print the argument character count";;
  *) bad "the dry-run case errored";;
esac

# --- #284: `top` places a region at the top of the body, and MOVES one that exists ---------------
#
# The gate's verdict was appended below every author section, so a reader acted on the sections
# before reaching it. Without `top` nothing changes, which the #248 cases above already pin.

topstub() {  # topstub <body>: serve <body> on GET, record the PATCH
  TOP_BODY="$1"
  forge_api() {
    case "$1" in
      GET)   printf '%s' "$TOP_BODY" | jq -Rs '{body:.}' ;;
      PATCH) printf '%s' "$3" > "$T/patch.json"; echo "{}" ;;
    esac
  }
}

echo "== #264: the end-before-start guard, the exact-prefix arm, exact bytes, wording and whitespace =="
# L1: an end marker that precedes its start marker is refused by set AND by clear. Proven to die
# against a copy of the library with `if (nstart == 1 && si > ei) exit 103` deleted from _forge_splice.
INVERTED_FIXTURE='Author text above.

<!-- gate-verdict:end -->
x
<!-- gate-verdict:start -->

Author text below.'
(
  . "$LIB"; export FORGE_HOST=forgejo FORGE_REPO=o/r; bodystub; rm -f "$T/patch.json"
  BODY_FIXTURE="$INVERTED_FIXTURE"
  forge_body_region_set 7 gate gate-verdict "x" >/dev/null 2>&1; rc=$?
  [ "$rc" = 103 ] || exit 1
  [ -f "$T/patch.json" ] && exit 2
  exit 0
)
case $? in
  0) ok "#264 L1: set refuses an end-before-start body with 103 and sends nothing";;
  1) bad "#264 L1: set on an end-before-start body did not return 103";;
  2) bad "#264 L1: set on an end-before-start body sent a PATCH";;
  *) bad "the #264 L1 set case errored";;
esac
(
  . "$LIB"; export FORGE_HOST=forgejo FORGE_REPO=o/r; bodystub; rm -f "$T/patch.json"
  BODY_FIXTURE="$INVERTED_FIXTURE"
  forge_body_region_clear 7 gate gate-verdict >/dev/null 2>&1; rc=$?
  [ "$rc" = 103 ] || exit 1
  [ -f "$T/patch.json" ] && exit 2
  exit 0
)
case $? in
  0) ok "#264 L1: clear refuses an end-before-start body with 103 and sends nothing";;
  1) bad "#264 L1: clear on an end-before-start body did not return 103";;
  2) bad "#264 L1: clear on an end-before-start body sent a PATCH";;
  *) bad "the #264 L1 clear case errored";;
esac
(
  . "$LIB"; export FORGE_HOST=forgejo FORGE_REPO=o/r; bodystub; rm -f "$T/patch.json"
  BODY_FIXTURE='Author text above.

<!-- gate-verdict:start -->
x
<!-- gate-verdict:end -->

Author text below.'
  forge_body_region_clear 7 gate gate-verdict >/dev/null 2>&1; rc=$?
  [ "$rc" = 0 ] || exit 1
  [ -f "$T/patch.json" ] || exit 2
  grep -q 'gate-verdict' <<< "$(patched)" && exit 3
  exit 0
)
case $? in
  0) ok "#264 L1 control: the same markers in the correct order are cleared with rc 0, so the ORDER caused the refusal";;
  1) bad "#264 L1 control: the correct-order body was refused";;
  2) bad "#264 L1 control: the correct-order body sent no PATCH";;
  3) bad "#264 L1 control: the correct-order body kept its markers";;
  *) bad "the #264 L1 control case errored";;
esac

# L2: a region named exactly the prefix is owned by it. Proven to die against a copy with the arm
# `"$prefix"-*|"$prefix") ;;` in _forge_region_write reduced to `"$prefix"-*) ;;`.
EXACT_FIXTURE='Author text above.

<!-- gate:start -->
the exact-prefix region
<!-- gate:end -->

<!-- gate-verdict:start -->
the verdict
<!-- gate-verdict:end -->

Author text below.'
(
  . "$LIB"; export FORGE_HOST=forgejo FORGE_REPO=o/r; bodystub; rm -f "$T/patch.json"
  BODY_FIXTURE="$EXACT_FIXTURE"
  forge_body_region_clear 7 gate gate >/dev/null 2>&1; rc=$?
  [ "$rc" = 0 ] || exit 1
  out="$(patched)"
  grep -q 'gate:start' <<< "$out" && exit 2
  grep -q 'the exact-prefix region' <<< "$out" && exit 2
  grep -q '<!-- gate-verdict:start -->' <<< "$out" || exit 3
  grep -q 'the verdict' <<< "$out" || exit 3
  exit 0
)
case $? in
  0) ok "#264 L2: a caller with prefix gate clears the region named exactly gate and leaves gate-verdict intact";;
  1) bad "#264 L2: the exact-prefix region was refused (the ownership arm lost its exact-match half)";;
  2) bad "#264 L2: the exact-prefix region survived the clear";;
  3) bad "#264 L2: the clear destroyed the gate-verdict region beside it";;
  *) bad "the #264 L2 case errored";;
esac
(
  . "$LIB"; export FORGE_HOST=forgejo FORGE_REPO=o/r; bodystub; rm -f "$T/patch.json"
  BODY_FIXTURE="$EXACT_FIXTURE"
  forge_body_region_clear 7 brief gate >/dev/null 2>&1; rc=$?
  [ "$rc" = 101 ] || exit 1
  [ -f "$T/patch.json" ] && exit 2
  exit 0
)
case $? in
  0) ok "#264 L2 control: a caller with prefix brief is refused the region named gate with 101 (a control, not a detector)";;
  1) bad "#264 L2 control: prefix brief was not refused with 101";;
  2) bad "#264 L2 control: the refused clear sent a PATCH";;
  *) bad "the #264 L2 control case errored";;
esac

# L5: the exact bytes of the written body, compared as files so no command substitution strips a
# trailing newline. A foreign region, every author line and the new region all land as expected.
(
  . "$LIB"; export FORGE_HOST=forgejo FORGE_REPO=o/r; bodystub; rm -f "$T/patch.json"
  forge_body_region_set 7 gate gate-verdict "new verdict" >/dev/null 2>&1 || exit 9
  jq -j '.body' < "$T/patch.json" > "$T/l5.got"
  # The fixture has no trailing newline; the splice always writes exactly one (see the #264 header).
  printf '%s\n' "$BODY_FIXTURE" | sed 's/old verdict/new verdict/' > "$T/l5.want"
  cmp -s "$T/l5.got" "$T/l5.want" || exit 1
  exit 0
)
case $? in
  0) ok "#264 L5: the written body equals the original except the one replaced line and one added trailing newline (file comparison)";;
  1) bad "#264 L5: the written body differs from the original beyond the replaced region";;
  *) bad "the #264 L5 case errored";;
esac

# L3: forge_issue_edit's dry-run line counts characters. The count depends on the locale, so the
# case pins C.UTF-8 and asserts that precondition first: a runner without it fails loudly here
# instead of silently counting 5 bytes.
UTF_X='aé b'
if [ "$(LC_ALL=C.UTF-8 bash -c 'x=$1; echo ${#x}' _ "$UTF_X" 2>/dev/null)" != 4 ]; then
  bad "#264 L3 precondition: LC_ALL=C.UTF-8 is not available on this runner (\${#x} of 'aé b' is not 4), so the character-count case cannot run"
else
  (
    . "$LIB"; export FORGE_HOST=forgejo FORGE_REPO=o/r FORGE_API_URL=https://forge.example FORGE_DRY_RUN=1
    forge_api() { exit 7; }
    err="$(LC_ALL=C.UTF-8 forge_issue_edit 7 "$UTF_X" 2>&1 >/dev/null)"; rc=$?
    [ "$rc" = 0 ] || exit 1
    grep -qF '(4 characters)' <<< "$err" || exit 2
    grep -q 'bytes' <<< "$err" && exit 3
    exit 0
  )
  case $? in
    0) ok "#264 L3: forge_issue_edit's dry-run line says (4 characters) for aé b under C.UTF-8 and never says bytes";;
    1) bad "#264 L3: the dry-run did not return 0";;
    2) bad "#264 L3: the dry-run line does not say (4 characters)";;
    3) bad "#264 L3: the dry-run line still says bytes";;
    *) bad "the #264 L3 case errored";;
  esac
fi
(
  . "$LIB"; export FORGE_HOST=forgejo FORGE_REPO=o/r FORGE_API_URL=https://forge.example FORGE_DRY_RUN=1
  err="$(forge_issue_edit 7 "" 2>&1)"; rc=$?
  [ "$rc" = 2 ] || exit 1
  grep -qF 'refusing to replace issue #7 with an empty body' <<< "$err" || exit 2
  grep -q 'characters\|bytes' <<< "$err" && exit 3
  exit 0
)
case $? in
  0) ok "#264 L3 control: an empty body returns 2 with the refusal message and prints no count line";;
  1) bad "#264 L3 control: an empty body did not return 2";;
  2) bad "#264 L3 control: the refusal message changed";;
  3) bad "#264 L3 control: a count line was printed for a refused empty body";;
  *) bad "the #264 L3 control case errored";;
esac

# L6: a CRLF body keeps its CRLF author lines, and the splice writes LF markers and LF content, so
# the body is mixed. Pinned so the header's statement matches the code and a later normalisation is
# a deliberate change.
(
  . "$LIB"; export FORGE_HOST=forgejo FORGE_REPO=o/r; bodystub; rm -f "$T/patch.json"
  BODY_FIXTURE=$'Author above.\r\n\r\n<!-- gate-verdict:start -->\r\nold\r\n<!-- gate-verdict:end -->\r\nAuthor below.\r\n'
  forge_body_region_set 7 gate gate-verdict "x" >/dev/null 2>&1 || exit 9
  jq -j '.body' < "$T/patch.json" > "$T/l6.got"
  printf 'Author above.\r\n\r\n<!-- gate-verdict:start -->\nx\n<!-- gate-verdict:end -->\nAuthor below.\r\n' > "$T/l6.want"
  cmp -s "$T/l6.got" "$T/l6.want" || exit 1
  exit 0
)
case $? in
  0) ok "#264 L6: a CRLF body keeps CRLF on author lines while the written markers and content are LF";;
  1) bad "#264 L6: the CRLF body's written bytes changed from the documented mixed endings";;
  *) bad "the #264 L6 case errored";;
esac
(
  . "$LIB"; export FORGE_HOST=forgejo FORGE_REPO=o/r; bodystub; rm -f "$T/patch.json"
  BODY_FIXTURE=$'Author above.\n\n<!-- gate-verdict:start -->\nold\n<!-- gate-verdict:end -->\nAuthor below.\n'
  forge_body_region_set 7 gate gate-verdict "x" >/dev/null 2>&1 || exit 9
  jq -j '.body' < "$T/patch.json" > "$T/l6.got"
  printf 'Author above.\n\n<!-- gate-verdict:start -->\nx\n<!-- gate-verdict:end -->\nAuthor below.\n' > "$T/l6.want"
  cmp -s "$T/l6.got" "$T/l6.want" || exit 1
  exit 0
)
case $? in
  0) ok "#264 L6 control: an LF body is written back with no CR anywhere";;
  1) bad "#264 L6 control: the LF body's written bytes changed";;
  *) bad "the #264 L6 control case errored";;
esac

# L4: an empty body gains exactly one leading blank line before the start marker.
(
  . "$LIB"; export FORGE_HOST=forgejo FORGE_REPO=o/r; bodystub; rm -f "$T/patch.json"
  BODY_FIXTURE=''
  forge_body_region_set 7 gate gate-verdict "x" >/dev/null 2>&1 || exit 9
  jq -j '.body' < "$T/patch.json" > "$T/l4.got"
  printf '\n<!-- gate-verdict:start -->\nx\n<!-- gate-verdict:end -->\n' > "$T/l4.want"
  cmp -s "$T/l4.got" "$T/l4.want" || exit 1
  exit 0
)
case $? in
  0) ok "#264 L4: an empty body gains exactly one leading blank line before the start marker";;
  1) bad "#264 L4: the empty body's written bytes changed from the documented leading blank line";;
  *) bad "the #264 L4 case errored";;
esac
(
  . "$LIB"; export FORGE_HOST=forgejo FORGE_REPO=o/r; bodystub; rm -f "$T/patch.json"
  BODY_FIXTURE='Some text.'
  forge_body_region_set 7 gate gate-verdict "x" >/dev/null 2>&1 || exit 9
  [ "$(jq -j '.body' < "$T/patch.json" | head -c 1)" = "S" ] || exit 1
  exit 0
)
case $? in
  0) ok "#264 L4 control: a non-empty body gains no leading blank line";;
  1) bad "#264 L4 control: a non-empty body was written with a leading blank line";;
  *) bad "the #264 L4 control case errored";;
esac

echo "== #284: top moves an existing region below the template marker =="
(
  . "$LIB"; export FORGE_HOST=forgejo FORGE_REPO=o/r; rm -f "$T/patch.json"
  topstub '<!-- template-version: 6 -->

## Summary
text

<!-- gate-verdict:start -->
old
<!-- gate-verdict:end -->'
  forge_body_region_set 7 gate gate-verdict "new" top >/dev/null 2>&1 || exit 9
  want='<!-- template-version: 6 -->

<!-- gate-verdict:start -->
new
<!-- gate-verdict:end -->

## Summary
text'
  # Exact bytes, not $(patched): command substitution strips trailing newlines, so a blank line
  # left behind where the region used to be would be invisible (a mutant that kept it survived).
  jq -e --arg w "$want"$'\n' '.body == $w' "$T/patch.json" >/dev/null || { patched > "$T/top.got"; exit 1; }
  exit 0
)
case $? in
  0) ok "top: marker, blank, region, blank, author text, and the old copy is gone";;
  1) bad "top produced the wrong body (see $T/top.got)";;
  *) bad "the top-move case errored";;
esac
(
  . "$LIB"; export FORGE_HOST=forgejo FORGE_REPO=o/r; rm -f "$T/patch.json"
  topstub '## Summary
text'
  forge_body_region_set 7 gate gate-verdict "new" top >/dev/null 2>&1 || exit 9
  [ "$(patched | head -1)" = '<!-- gate-verdict:start -->' ] || exit 1
  [ "$(patched | sed -n 4,5p)" = '
## Summary' ] || exit 2
  exit 0
)
case $? in
  0) ok "top with no template marker: the start marker is the first line, one blank, then the text";;
  1) bad "top with no marker did not put the region first";;
  2) bad "top with no marker did not separate the text by exactly one blank line";;
  *) bad "the no-marker case errored";;
esac
(
  . "$LIB"; export FORGE_HOST=forgejo FORGE_REPO=o/r; rm -f "$T/patch.json"
  already='<!-- template-version: 6 -->

<!-- gate-verdict:start -->
new
<!-- gate-verdict:end -->

## Summary
text

<!-- gate-context:start -->
ctx
<!-- gate-context:end -->'
  topstub "$already"
  forge_body_region_set 7 gate gate-verdict "new" top >/dev/null 2>&1 || exit 9
  [ "$(patched)" = "$already" ] || exit 1
  exit 0
)
[ $? -eq 0 ] && ok "top is a fixed point: a region already at the top, rewritten unchanged, changes no byte" \
  || bad "top on a body already in place changed it"
(
  . "$LIB"; export FORGE_HOST=forgejo FORGE_REPO=o/r; rm -f "$T/patch.json"
  topstub 'text'
  forge_body_region_set 7 gate gate-verdict "new" bottom >/dev/null 2>&1; rc=$?
  [ "$rc" = 2 ] || exit 1
  [ -f "$T/patch.json" ] && exit 2
  exit 0
)
case $? in
  0) ok "an unknown fifth argument exits 2 and sends nothing";;
  1) bad "an unknown fifth argument did not exit 2";;
  2) bad "an unknown fifth argument still sent a PATCH";;
  *) bad "the unknown-position case errored";;
esac

# --- #256: an INVALID host is refused, never read as success ------------------------------------
# forge_host refuses FORGE_HOST=gitea and prints nothing on stdout, so a `case "$(forge_host)"` with
# no catch-all fell through and returned 0 having sent nothing. These cases run the REAL forge_api
# (not a per-subshell stub, which cannot see this bug) with gh and curl stubbed on PATH to LOG every
# request, so "sent nothing" is observed rather than assumed. The host line must appear EXACTLY once.
N256BIN="$T/n256-bin"; N256LOG="$T/n256.log"; mkdir -p "$N256BIN"
cat > "$N256BIN/gh"   <<'STUB'
#!/bin/sh
echo "gh $*" >> "$N256LOG"
echo '[]'
STUB
cat > "$N256BIN/curl" <<'STUB'
#!/bin/sh
b=""; case " $* " in *" --data-binary @- "*) b=$(cat) ;; esac   # #409: the body arrives on stdin
k=""; prev=""; for a; do [ "$prev" = -K ] && k=$(cat "$a"); prev=$a; done   # #442: the header arrives in a -K config
echo "curl $* $k" | sed 's/token [^ "]*/token X/' | B="$b" awk '{ sub(/@- /, ENVIRON["B"] " "); print }' >> "$N256LOG"   # never log a credential
printf '[]\n200'
STUB
chmod +x "$N256BIN/gh" "$N256BIN/curl"
N256LINE="forge-lib: FORGE_HOST='gitea' is invalid (use github|forgejo)"
# inv256 <label> <want-rc> <want-stdout> <real|dry> <function> [args]: invalid host, then assert rc,
# stdout, stderr (exactly the one line, so no [dry-run] and no second message) and an empty request log.
inv256() {
  local label="$1" wrc="$2" wout="$3" mode="$4"; shift 4
  local out rc
  : > "$N256LOG"
  out="$( ( . "$LIB"; export N256LOG PATH="$N256BIN:$PATH" FORGE_HOST=gitea FORGE_REPO=o/r
            [ "$mode" = dry ] && export FORGE_DRY_RUN=1
            "$@" 2>"$T/n256.err" ) )"; rc=$?
  if [ "$rc" = "$wrc" ] && [ "$out" = "$wout" ] && [ "$(cat "$T/n256.err")" = "$N256LINE" ] && [ ! -s "$N256LOG" ]; then
    ok "invalid host ($mode): $label"
  else
    bad "invalid host ($mode): $label (rc=$rc want $wrc; stdout='$out'; stderr='$(tr '\n' '|' < "$T/n256.err")'; sent='$(tr '\n' '|' < "$N256LOG")')"
  fi
}
for mode in real dry; do
  inv256 "forge_api GET"                 2 "" $mode forge_api GET /repos/o/r/issues/1
  inv256 "forge_api PATCH"               2 "" $mode forge_api PATCH /repos/o/r/issues/1 '{"state":"closed"}'
  inv256 "forge_api_paginate"            2 "" $mode forge_api_paginate /repos/o/r/issues
  inv256 "forge_issue_close"             2 "" $mode forge_issue_close 1
  inv256 "forge_issue_comment"           2 "" $mode forge_issue_comment 1 hello
  inv256 "forge_issue_edit"              2 "" $mode forge_issue_edit 1 body
  inv256 "forge_issue_create"            2 "" $mode forge_issue_create title body
  inv256 "forge_issue_label"             2 "" $mode forge_issue_label 1 bug
  inv256 "forge_issue_list"              2 "" $mode forge_issue_list
  inv256 "forge_issue_milestone_list"    2 "" $mode forge_issue_milestone_list
  inv256 "forge_milestone_list"          2 "" $mode forge_milestone_list
  inv256 "forge_milestone_create"        2 "" $mode forge_milestone_create "Phase A"
  inv256 "forge_milestone_close"         2 "" $mode forge_milestone_close "Phase A"
  inv256 "forge_issue_milestone"         2 "" $mode forge_issue_milestone 1 "Phase A"
  inv256 "forge_issue_milestone (clear)" 2 "" $mode forge_issue_milestone 1 ""
  inv256 "forge_release_create"          2 "" $mode forge_release_create v1
  inv256 "forge_body_region_set"         2 "" $mode forge_body_region_set 1 gate gate-verdict "x"
  inv256 "forge_body_region_clear"       2 "" $mode forge_body_region_clear 1 gate gate-verdict
  inv256 "forge_body_compose_preserving" 2 "" $mode forge_body_compose_preserving 1 "new body"
  inv256 "forge_body_section_append"     2 "" $mode forge_body_section_append 1 "Label" "x (gate-written, round 1)"
done
# forge_ci_status is the one exception: its documented "could not ask" word, rc 0, never empty.
inv256 "forge_ci_status answers not_configured, rc 0" 0 not_configured real forge_ci_status main
inv256 "forge_ci_status answers not_configured, rc 0" 0 not_configured dry  forge_ci_status main
# Only rc and "nothing sent" are asserted here (the stderr text is the #452 rows' job). rc 2 means
# "could not ask", NOT "tag absent" (a missing tag is rc 44 on forgejo).
: > "$N256LOG"
( . "$LIB"; export N256LOG PATH="$N256BIN:$PATH" FORGE_HOST=gitea FORGE_REPO=o/r; forge_tag_exists v1 ) >/dev/null 2>&1; RC=$?
expect "invalid host: forge_tag_exists returns 2 (could not ask)" 2 "$RC"
[ ! -s "$N256LOG" ] && ok "invalid host: forge_tag_exists sent nothing" || bad "forge_tag_exists sent: $(cat "$N256LOG")"
# The executed-directly CLI is top-level code: exit 2, NOTHING on stdout (it used to print `host=`).
OUT="$(FORGE_HOST=gitea FORGE_REPO=o/r PATH="$N256BIN:$PATH" bash "$LIB" detect 2>"$T/n256.err")"; RC=$?
expect "invalid host: detect exits 2" 2 "$RC"
expect "invalid host: detect prints nothing on stdout" "" "$OUT"
expect "invalid host: detect prints the one host line" "$N256LINE" "$(cat "$T/n256.err")"
# --- #553: detect computes every field, then prints its one line -------------------------------------
# Each `$(...)` used to expand AFTER `host=... repo=...` was already on stdout, so a stderr note from
# forge_api_base, forge_ci_status or the pin landed in the middle of the terminal line. d553 runs the
# executed-directly CLI in a fresh repo (no remote) with stub curl and gh that log their calls, and
# keeps stdout, stderr and the merged stream apart. L553 is the library under test.
echo "== #553: detect prints one intact line =="
L553="$LIB"
D553="$T/d553"; mkdir -p "$D553/bin"
printf '#!/bin/sh\necho call >> "%s/curl.log"\nprintf '"'"'{"total_count":1,"state":"success"}\\n200'"'"'\n' "$D553" > "$D553/bin/curl"
printf '#!/bin/sh\necho none\n' > "$D553/bin/gh"
chmod +x "$D553/bin/curl" "$D553/bin/gh"
d553() {  # d553 <conf-text|""> [VAR=value ...]: sets D553OUT, D553ERR, D553ALL and D553RC
  local conf="$1"; shift
  rm -rf "$D553/r"; mkdir -p "$D553/r"; ( cd "$D553/r" && git init -q . ); : > "$D553/curl.log"
  [ -z "$conf" ] || printf '%s\n' "$conf" > "$D553/r/.forge.conf"
  ( cd "$D553/r" && env -u FORGE_HOST -u FORGE_REPO -u FORGE_API_URL -u FORGE_REMOTE -u FORGE_ALLOW_HTTP \
      PATH="$D553/bin:$PATH" FORGE_NO_GIT_CREDENTIALS=1 "$@" bash "$L553" detect > "$D553/out" 2> "$D553/err" )
  D553RC=$?
  ( cd "$D553/r" && env -u FORGE_HOST -u FORGE_REPO -u FORGE_API_URL -u FORGE_REMOTE -u FORGE_ALLOW_HTTP \
      PATH="$D553/bin:$PATH" FORGE_NO_GIT_CREDENTIALS=1 "$@" bash "$L553" detect > "$D553/all" 2>&1 )
  D553OUT="$(cat "$D553/out")"; D553ERR="$(cat "$D553/err")"; D553ALL="$(cat "$D553/all")"
}
HTTP553='forge-lib: refusing to send the token over http; use an https FORGE_API_URL, or export FORGE_ALLOW_HTTP=1 for a trusted LAN instance'
LINE553='host=forgejo  repo=o/r  api=http://f.invalid/api/v1  ci=not_configured'
row553_http() { d553 "" FORGE_HOST=forgejo FORGE_REPO=o/r FORGE_API_URL=http://f.invalid FORGEJO_TOKEN=tok
  [ "$D553RC" = 0 ] && [ "$D553OUT" = "$LINE553" ] && [ "$D553ERR" = "$HTTP553" ] && [ "$D553ALL" = "$HTTP553"$'\n'"$LINE553" ]; }
row553_unset() { d553 "" FORGE_HOST=forgejo FORGE_REPO=o/r FORGEJO_TOKEN=tok
  [ "$D553OUT" = 'host=forgejo  repo=o/r  api=  ci=not_configured' ] && [ -n "$D553ERR" ] && ! grep -qv 'FORGE_API_URL must be set in .forge.conf' "$D553/err" \
    && [ "$(grep -c 'must be set' "$D553/all")" = "$(grep -c . "$D553/err")" ] && [ "$(tail -1 "$D553/all")" = 'host=forgejo  repo=o/r  api=  ci=not_configured' ]; }
NOTE553='forge-lib: default-branch check skipped (no readable .forge.conf reference for remote origin); keys from .forge.conf are not verified'
row553_skip() { d553 $'FORGE_HOST=forgejo\nFORGE_REPO=o/r\nFORGE_API_URL=https://f.invalid' FORGEJO_TOKEN=tok FORGE_TOKEN_ENV=FORGEJO_TOKEN
  [ "$D553OUT" = 'host=forgejo  repo=o/r  api=https://f.invalid/api/v1  ci=success' ] && grep -qxF "$NOTE553" "$D553/err" \
    && ! grep -qv -xF "$NOTE553" "$D553/err" && [ "$(tail -1 "$D553/all")" = "$D553OUT" ] && [ -s "$D553/curl.log" ]; }
row553_http && ok "#553: http FORGE_API_URL: stdout is the one intact line, stderr the one refusal line, and the merged view puts the note first" \
  || bad "#553: http detect (rc $D553RC) out=[$D553OUT] err=[$D553ERR] all=[$D553ALL]"
! grep -qw tok "$D553/out" "$D553/err" && ok "#553: the token value never reaches stdout or stderr" || bad "#553: the token was printed"
row553_unset && ok "#553: unset FORGE_API_URL: stdout is 'api=  ci=not_configured' on one line and every abort line stands alone before it" \
  || bad "#553: unset api detect (rc $D553RC) out=[$D553OUT] all=[$D553ALL]"
row553_skip && ok "#553: the default-branch skip note is a whole stderr line and the detect line stays intact" \
  || bad "#553: skip-note detect (rc $D553RC) out=[$D553OUT] all=[$D553ALL]"
d553 "" FORGE_HOST=forgejo FORGE_REPO=o/r FORGE_API_URL=http://f.invalid FORGEJO_TOKEN=tok FORGE_ALLOW_HTTP=1 FORGE_TOKEN_ENV=FORGEJO_TOKEN
[ "$D553RC" = 0 ] && [ -z "$D553ERR" ] && [ "$D553OUT" = 'host=forgejo  repo=o/r  api=http://f.invalid/api/v1  ci=success' ] && [ -s "$D553/curl.log" ] \
  && ok "#553: with FORGE_ALLOW_HTTP=1 exported detect still asks the forge" || bad "#553: allow-http detect (rc $D553RC) out=[$D553OUT] err=[$D553ERR]"
d553 "" FORGE_HOST=github FORGE_REPO=o/r
expect "#553: GitHub keeps its shape: no api field" "host=github  repo=o/r  ci=none|" "$D553OUT|$D553ERR"
d553 "" FORGE_HOST=forgejo FORGE_API_URL=https://f.invalid FORGEJO_TOKEN=tok
[ "$D553RC" = 0 ] && [ "$(grep -c . "$D553/out")" = 1 ] && [ "$D553OUT" = 'host=forgejo  repo=  api=https://f.invalid/api/v1  ci=not_configured' ] \
  && [ "$(tail -1 "$D553/all")" = "$D553OUT" ] && ok "#553: an unparseable remote leaves repo= empty on one whole line, rc 0, no early exit" \
  || bad "#553: forge_repo failure (rc $D553RC) out=[$D553OUT] all=[$D553ALL]"
OLD553='    detect) h="$(forge_host)" || exit 2   # top-level code: exit, not return; nothing on stdout (#256)
            printf '"'"'host=%s  repo=%s'"'"' "$h" "$(forge_repo)"
            [ "$h" = forgejo ] && printf '"'"'  api=%s'"'"' "$(forge_api_base)"; printf '"'"'  ci=%s\n'"'"' "$(forge_ci_status "$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo main)")" ;;'
python3 - "$LIB" "$T/lib553" "$OLD553" <<'PY'
import re, sys
s = open(sys.argv[1]).read()
a = s.index('    detect) h="$(forge_host)"'); b = s.index('    *)      "$@" ;;', a)
open(sys.argv[2], 'w').write(s[:a] + sys.argv[3] + '\n' + s[b:])
PY
cmp -s "$LIB" "$T/lib553" && bad "#553 mutant 'fields printed as they are computed' did not apply"
for r553 in row553_http row553_unset row553_skip; do
  if L553="$T/lib553" $r553; then bad "#553 MUTANT SURVIVED: fields printed as they are computed ($r553)"; else ok "#553 mutant 'fields printed as they are computed' dies on $r553"; fi
done

# The valid hosts are unchanged: the same calls still send, and a dry run still prints its real base.
: > "$N256LOG"
( . "$LIB"; export N256LOG PATH="$N256BIN:$PATH" FORGE_HOST=forgejo FORGE_REPO=o/r FORGE_API_URL=https://forge.example \
    FORGE_TOKEN_ENV=TK TK=tok FORGE_NO_GIT_CREDENTIALS=1
  forge_issue_close 1 ) >/dev/null 2>&1; RC=$?
expect "valid host: forgejo forge_issue_close still returns 0" 0 "$RC"
case "$(cat "$N256LOG")" in
  *"-X PATCH"*'{"state":"closed"}'*"https://forge.example/api/v1/repos/o/r/issues/1 header = "*) ok "valid host: forgejo forge_issue_close sends one PATCH with state closed";;
  *) bad "valid host: forgejo close request was: $(cat "$N256LOG")";; esac
[ "$(grep -c '^curl' "$N256LOG")" = 1 ] && ok "valid host: and only that one request" || bad "valid host: request count $(grep -c '^curl' "$N256LOG")"
OUT="$( ( . "$LIB"; export N256LOG PATH="$N256BIN:$PATH" FORGE_HOST=forgejo FORGE_REPO=o/r FORGE_API_URL=https://forge.example FORGE_DRY_RUN=1
          forge_issue_close 1 ) 2>&1 >/dev/null)"; RC=$?
expect "valid host: forgejo dry run still returns 0" 0 "$RC"
case "$OUT" in "[dry-run] PATCH https://forge.example/api/v1/repos/o/r/issues/1"*) ok "valid host: the dry-run line still names the real API base";; *) bad "valid host dry-run line: $OUT";; esac
# #333: the stub's [] reply is what every earlier case sees, so on its own this case cannot tell
# a real GET from one sent with the wrong verb or no credential. Clear the log, then read what
# the REAL no-body curl call in forge_api sent. The stub's -w '\n%{http_code}' wraps one request
# onto two physical lines, so the method, header and URL are matched as a glob over the WHOLE log.
: > "$N256LOG"
OUT="$( ( . "$LIB"; export N256LOG PATH="$N256BIN:$PATH" FORGE_HOST=forgejo FORGE_REPO=o/r FORGE_API_URL=https://forge.example \
    FORGE_TOKEN_ENV=TK TK=tok FORGE_NO_GIT_CREDENTIALS=1
          forge_issue_list ) 2>/dev/null)"
expect "valid host: forgejo forge_issue_list still prints []" "[]" "$OUT"
case "$(cat "$N256LOG")" in
  *"-X GET"*"https://forge.example/api/v1/repos/o/r/issues?state=open&type=issues&limit=50&page=1"*'header = "Authorization: token X"'*) ok "valid host: forgejo forge_issue_list sends an authenticated GET to page 1";;
  *) bad "valid host: forgejo issue_list request was: $(cat "$N256LOG")";; esac
[ "$(grep -c '^curl' "$N256LOG")" = 1 ] && ok "valid host: forgejo forge_issue_list sends exactly one request" || bad "valid host: issue_list request count $(grep -c '^curl' "$N256LOG")"
OUT="$( ( . "$LIB"; export N256LOG PATH="$N256BIN:$PATH" FORGE_HOST=github FORGE_REPO=o/r
          forge_issue_list ) 2>/dev/null)"
expect "valid host: github forge_issue_list still prints []" "[]" "$OUT"
OUT="$( ( . "$LIB"; export FORGE_HOST=forgejo FORGE_REPO=o/r
          forge_api() { printf '{"state":"success","total_count":1}'; }
          forge_ci_status main ) 2>/dev/null)"
expect "valid host: forgejo forge_ci_status still answers success" success "$OUT"
# The mutant: strip `|| return 2` from forge_api's host capture. forge_api then falls through and
# returns 0 under an invalid host, so the writer case above must observe rc 0. Pinned to the capture
# line by its trailing marker comment, so a second `host="$(forge_host)" || return 2` cannot be hit.
MUT256="$T/forge-lib-mut256.sh"
sed 's@^\( *host="$(forge_host)"\) || return 2\( *# forge_api-host-capture:\)@\1\2@' "$LIB" > "$MUT256"
grep -q '# forge_api-host-capture: ' "$LIB" && ok "mutant ledger (#256): the forge_api host capture line exists" || bad "mutant ledger (#256): capture line not found"
cmp -s "$LIB" "$MUT256" && bad "mutant ledger (#256): the sed did not apply" || ok "mutant ledger (#256): the mutant differs from the lib"
: > "$N256LOG"
RC="$( ( . "$MUT256"; export N256LOG PATH="$N256BIN:$PATH" FORGE_HOST=gitea FORGE_REPO=o/r; forge_issue_close 1 >/dev/null 2>&1; echo $? ) )"
expect "mutant (#256): without the refusal an invalid-host close returns 0, so the writer case can fail" 0 "$RC"

# --- #334: the flag-OFF side of every FORGE_DRY_RUN guard -------------------------------------------
# The library's contract is that ONLY the exact value 1 is a dry run. Every DR_SITES guard is exercised here
# (forge_milestone_close is #319's: its explicit-value cases sit with mc_run, its ledger at the end). Before this section the
# suite drove the flag-off side of exactly one of them (forge_api, with 0), so a guard rewritten to
# `[ -n "${FORGE_DRY_RUN:-}" ]` or `[ "${FORGE_DRY_RUN:-0}" != 0 ]` passed everything at the others.
# Two mutants, two values: the value 0 kills the `-n` form, and ONLY a non-numeric truthy-looking
# value (`true`) kills the `!= 0` form, because `[ "0" != 0 ]` is false. Hence both values per site.
# Not exercised here: forge_issue_label's forgejo shape (paginated name resolution). Its guard sits
# above the host `case`, so the github shape's single POST reaches the same line.
# dr_site <lib> <site> <value> <real|dry>: 0 when the site behaves as that mode says, else 1.
# real = the request reached the transport and no [dry-run] line was printed; dry = nothing was sent
# and the exact [dry-run] line was printed. A shadowed forge_api logs "$1 $2 ${3-}" and serves
# canned pages, except at forge_api itself, which runs REAL against a stub gh.
dr_site() {
  local lib=$1 site=$2 v=$3 mode=$4
  (
    . "$lib"
    DRLOG="$T/dr.log"; DRERR="$T/dr.err"; : > "$DRLOG"; : > "$DRERR"
    export FORGE_HOST=forgejo FORGE_REPO=o/r FORGE_API_URL=https://forge.example FORGE_DRY_RUN="$v"
    case "$site" in forge_api|forge_issue_label) export FORGE_HOST=github ;; esac
    if [ "$site" = forge_api ]; then
      DRBIN="$T/dr-gh-bin"; mkdir -p "$DRBIN"
      printf '#!/bin/sh\nprintf %%s '"'"'{"number":268,"body":"x"}'"'"'\n' > "$DRBIN/gh"; chmod +x "$DRBIN/gh"
      export PATH="$DRBIN:$PATH"
    else
      forge_api() {
        echo "$1 $2 ${3-}" >> "$DRLOG"
        case "$1 $2" in
          "GET "*milestones*page=1*) printf '[{"id":7,"title":"Phase A","state":"open"}]' ;;
          "GET "*page=2*) printf '[]' ;;
          "GET "*page=1*) printf '[{"number":1,"title":"a"}]' ;;
          "GET /repos/o/r/issues/8") printf '{"number":8,"body":"## S\\n\\n_No response_"}' ;;   # #494: a section to append to
          "GET /repos/o/r/issues/"*) printf '{"number":7,"body":"intro"}' ;;
          *) printf '' ;;
        esac
      }
    fi
    case "$site" in
      forge_api)                     out=$(forge_issue_view 268 2>"$DRERR"); rc=$? ;;
      forge_api_paginate)            out=$(forge_api_paginate /repos/o/r/labels 2>"$DRERR"); rc=$? ;;
      _forge_region_write)           out=$(forge_body_region_set 7 gate gate-verdict "some new content" 2>"$DRERR"); rc=$? ;;
      forge_body_compose_preserving) out=$(forge_body_compose_preserving 7 "new body" 2>"$DRERR"); rc=$? ;;
      forge_body_section_append)     out=$(forge_body_section_append 8 S "new content (gate-written, round 1)" 2>"$DRERR"); rc=$? ;;
      forge_issue_edit)              out=$(forge_issue_edit 44 "new body" 2>"$DRERR"); rc=$? ;;
      forge_issue_list)              out=$(forge_issue_list 2>"$DRERR"); rc=$? ;;
      forge_issue_label)             out=$(forge_issue_label 7 bug 2>"$DRERR"); rc=$? ;;
      forge_issue_milestone)         out=$(forge_issue_milestone 12 "Phase A" 2>"$DRERR"); rc=$? ;;
    esac
    [ "$rc" -eq 0 ] || exit 1
    err=$(cat "$DRERR"); log=$(cat "$DRLOG")
    if [ "$mode" = real ]; then
      case "$err" in *'[dry-run]'*) exit 1 ;; esac
      case "$site" in
        forge_api)                     [ "$out" = '{"number":268,"body":"x"}' ] ;;
        forge_api_paginate)            case "$out" in *'"number":1'*) ;; *) exit 1 ;; esac
                                       [ "$log" = "$(printf '%s\n' 'GET /repos/o/r/labels?limit=50&page=1 ' 'GET /repos/o/r/labels?limit=50&page=2 ')" ] ;;
        _forge_region_write)           case "$log" in *"PATCH /repos/o/r/issues/7 "*) ;; *) exit 1 ;; esac ;;
        forge_body_compose_preserving) case "$log" in *"PATCH /repos/o/r/issues/7 "*) ;; *) exit 1 ;; esac ;;
        forge_body_section_append)     case "$log" in *"PATCH /repos/o/r/issues/8 "*"new content (gate-written, round 1)"*) ;; *) exit 1 ;; esac ;;
        forge_issue_edit)              case "$log" in *"PATCH /repos/o/r/issues/44 "*"new body"*) ;; *) exit 1 ;; esac ;;
        forge_issue_list)              case "$out" in *'"number":1'*) ;; *) exit 1 ;; esac
                                       case "$log" in "GET /repos/o/r/issues?state=open&type=issues&limit=50&page=1 "*) ;; *) exit 1 ;; esac ;;
        forge_issue_label)             [ "$log" = 'POST /repos/o/r/issues/7/labels {"labels":["bug"]}' ] ;;
        forge_issue_milestone)         case "$log" in *'PATCH /repos/o/r/issues/12 {"milestone":7}'*) ;; *) exit 1 ;; esac ;;
      esac
    else
      case "$site" in
        forge_api)                     want='[dry-run] GET https://api.github.com/repos/o/r/issues/268' ;;
        forge_api_paginate)            want='' ;;   # the [dry-run] line is the REAL forge_api's, shadowed here: the paginator itself prints nothing
        _forge_region_write)           want='[dry-run] set region gate-verdict of issue 7 on o/r (16 characters)' ;;
        forge_body_compose_preserving) want='[dry-run] compose body of issue 7 on o/r (8 characters)' ;;
        forge_body_section_append)     want='[dry-run] append to section S of issue 8 on o/r (35 characters)' ;;
        forge_issue_edit)              want='[dry-run] replace body of issue 44 on o/r (8 characters)' ;;
        forge_issue_list)              want='[dry-run] GET https://forge.example/api/v1/repos/o/r/issues?state=open (issues only, all pages)' ;;
        forge_issue_label)             want='[dry-run] label issue 7 on o/r with: bug' ;;
        forge_issue_milestone)         want='[dry-run] set milestone of issue 12 to Phase A on o/r' ;;
      esac
      [ "$err" = "$want" ] || exit 1
      if [ "$site" = forge_api_paginate ]; then
        # The dry branch calls the (shadowed) forge_api once for page 1, then prints [] and stops.
        [ "$out" = '[]' ] && [ "$log" = "GET /repos/o/r/labels?limit=50&page=1 " ]
      else
        [ -z "$out" ] && [ -z "$log" ]
      fi
    fi
  )
}
# dr_mutant <site> <n|b> <outfile>: rewrite THAT function's guard, the first one after its header, to
# the `-n` form (n) or the `!= 0` form (b). Anchored by function name, so nothing moves when lines do,
# and forge-lib.sh carries no anchor comment (which would force a version bump).
# Exits 0 when it FOUND a guard line and attempted the rewrite; sub() can still be a no-op on an
# unfamiliar guard shape, so callers also cmp (the ledgers do). Exits 1, outfile written byte-identical
# to the library, when the named function has no guard or does not exist. Any other failure is
# non-zero but not necessarily distinct from 1: an unreadable library exits 2 (awk's own status),
# while an unwritable outfile exits 1 (the shell's redirection failure), the same as "no guard".
DR_GUARD='"${FORGE_DRY_RUN:-0}" = 1'
DR_HDR='^[A-Za-z_][A-Za-z0-9_]*\(\) *\{'
# #380: the comment-line pattern is defined once, beside the other two, and read by dr_mutant, the
# completeness scan and the reference count below, so a comment carrying the guard text is skipped by
# all three alike.
DR_CMT='^[[:space:]]*#'
dr_mutant() {
  DR_GUARD="$DR_GUARD" DR_HDR="$DR_HDR" DR_CMT="$DR_CMT" awk -v fn="$1" -v k="$2" '
    BEGIN { guard = ENVIRON["DR_GUARD"]; hdr = ENVIRON["DR_HDR"]; cmt = ENVIRON["DR_CMT"] }
    $0 ~ hdr { inf = ($0 ~ "^" fn "\\(\\) *\\{") }
    /^}/ { inf = 0 }
    inf && !done && $0 !~ cmt && index($0, guard) {
      if (k == "n") sub(/\[ "\$\{FORGE_DRY_RUN:-0\}" = 1 \]/, "[ -n \"${FORGE_DRY_RUN:-}\" ]")
      else sub(/= 1 \]/, "!= 0 ]")
      done = 1
    }
    { print }
    END { exit !done }' "$LIB" > "$3"
}
# The permanent proof that dr_mutant refuses (exit 1, output unchanged) a function with no guard and a
# name absent from the library. forge_body_region_get is real, guard-less, and precedes guarded
# functions: the old awk never cleared its in-function flag at the next header, so it rewrote a LATER
# function's guard and exited 0. The per-call-site assertions below cannot catch that regression,
# because every real site names a guarded function.
for name in forge_body_region_get NoSuchFn; do
  dr_mutant "$name" n "$T/refuse-$name.sh"; rc=$?
  [ "$rc" = 1 ] && cmp -s "$LIB" "$T/refuse-$name.sh" \
    && ok "dr_mutant refuses $name: no guard, exit 1, output byte-identical to the library" \
    || bad "dr_mutant refuses $name: no guard, exit 1, output byte-identical to the library"
done
# #350: a kill is a CLEAN DRY RUN (dr_site ... dry), never merely "dr_site ... real failed". The old
# `real && bad || ok` shape credited any non-zero exit, so a mutant that crashed (rc 127, a missing
# function) printed `ok: ... killed`. $CRASH is the library with forge_issue_list deleted. dr_site
# rejects a crash in BOTH modes: the `real` result is what made the old shape print ok, the `dry`
# result is what the kill lines now rely on. One site proves it, because dr_site's later per-mode
# predicates reject a crash as well as its early exit, so this pins dr_site's overall crash
# rejection and not one line of it. A revert of the two kill lines is NOT caught here; it is caught
# by the manual mutation check in #350 (point FORGE_LIB_UNDER_TEST at a library without the function).
CRASH="$T/forge-lib-crash350.sh"
awk '/^forge_issue_list\(\) *\{/ {skip=1} skip { if ($0 ~ /^\}/) skip=0; next } { print }' "$LIB" > "$CRASH"
cmp -s "$LIB" "$CRASH" && bad "crash mutant (#350): the forge_issue_list deletion did not apply" || ok "crash mutant (#350): the forge_issue_list deletion differs from the lib"
for v in 0 true; do
  ! dr_site "$CRASH" forge_issue_list "$v" real && ! dr_site "$CRASH" forge_issue_list "$v" dry \
    && ok "crash mutant (#350): not credited as a kill by FORGE_DRY_RUN=$v" \
    || bad "crash mutant (#350): credited as a kill by FORGE_DRY_RUN=$v"
done
DR_SITES="forge_api forge_api_paginate _forge_region_write forge_body_compose_preserving forge_body_section_append forge_issue_edit forge_issue_list forge_issue_label forge_issue_milestone"
for site in $DR_SITES; do
  # forge_api's value 0 is the pre-existing real-forge_api case above; `true` and 1 are both run here.
  if [ "$site" = forge_api ]; then vals="true 1"; else vals="0 true 1"; fi
  for v in $vals; do
    if [ "$v" = 1 ]; then mode=dry; else mode=real; fi
    dr_site "$LIB" "$site" "$v" "$mode" \
      && ok "#334 $site: FORGE_DRY_RUN=$v is $([ $mode = dry ] && { [ "$site" = forge_api_paginate ] && echo 'a dry run: page 1 read only, then [] and no further page' || echo 'a dry run: nothing sent, the exact [dry-run] line'; } || echo 'NOT a dry run: the request reaches the transport')" \
      || bad "#334 $site: FORGE_DRY_RUN=$v did not behave as a $([ $mode = dry ] && { [ "$site" = forge_api_paginate ] && echo 'dry run (page 1 read only, then [] and no further page)' || echo dry run; } || echo real call)"
  done
done
# The mutant ledger. Per site: the `-n` mutant dies at FORGE_DRY_RUN=0; the `!= 0` mutant SURVIVES 0
# (so 0 alone cannot protect the guard) and dies only at `true`. Each kill is run on a scratch copy,
# sequentially, with the copy's absolute path, after `cmp` and a one-line `diff` prove the awk applied.
for site in $DR_SITES; do
  for form in n b; do
    MUT334="$T/forge-lib-mut334-$site-$form.sh"
    dr_mutant "$site" "$form" "$MUT334" && ok "mutant ledger (#334): dr_mutant found the $site guard for the $form mutant" || bad "mutant ledger (#334): dr_mutant found no guard at $site for the $form mutant"
    cmp -s "$LIB" "$MUT334" && bad "mutant ledger (#334): the $site $form mutant did not apply" || ok "mutant ledger (#334): the $site $form mutant differs from the lib"
    [ "$(diff "$LIB" "$MUT334" | grep -c '^>')" = 1 ] && ok "mutant ledger (#334): the $site $form mutant changes exactly one line" || bad "mutant ledger (#334): the $site $form mutant changed a number of lines other than one"
    if [ "$form" = n ]; then
      dr_site "$MUT334" "$site" 0 dry && ok "mutant (#334): a -n guard at $site is killed by FORGE_DRY_RUN=0" || bad "mutant (#334): a -n guard at $site did not die as a clean dry run at FORGE_DRY_RUN=0"
    else
      dr_site "$MUT334" "$site" 0 real && ok "mutant (#334): a != 0 guard at $site passes the value 0, which is why the value true is needed" || bad "mutant (#334): a != 0 guard at $site failed the value 0 case, so the ledger's premise is wrong"
      dr_site "$MUT334" "$site" true dry && ok "mutant (#334): a != 0 guard at $site is killed by FORGE_DRY_RUN=true" || bad "mutant (#334): a != 0 guard at $site did not die as a clean dry run at FORGE_DRY_RUN=true"
    fi
  done
done

# mc_cleanly_dry <title>: true iff the LAST mc_run was a clean dry run: rc 0, exactly the dry-run line,
# and an empty request log. A mutant counts as killed only when it fails the flag-off predicate AND did
# so by dry-running; a crash (rc 127 from a syntax error, a missing function) is not a kill (#330 ruled
# crash mutants out as kills).
mc_cleanly_dry() {
  [ "$MCRC" = 0 ] && [ "$MCERR" = "[dry-run] close milestone $1 on o/r" ] && [ ! -s "$MCLOG" ]
}
# The forge_milestone_close ledger (#319). It reuses dr_mutant and the same two mutant forms, judged by
# mc_flagoff_ok through MC_LIB. Kills: the `-n` form dies at =0 (the PATCH assertion; the mutant still
# returns 0, so the rc assertion alone would not catch it) and at =true; the `!= 0` form SURVIVES =0
# and dies only at =true.
# mc_ledger_kill <form> [<lib>]: the #319 kill lines for one mutant form, judged on <lib>, by default
# $MUT319, the library the loop just built for that form. mc_cleanly_dry stays the classifier, and
# `not as a clean dry run (crash?)` is its crashed outcome (#360).
mc_ledger_kill() {
  local form="$1" lib="${2:-$MUT319}"
  if [ "$form" = n ]; then
    MC_LIB="$lib" mc_flagoff_ok 0 && bad "mutant (#319): a -n guard at forge_milestone_close survived FORGE_DRY_RUN=0" || { mc_cleanly_dry "Phase A" && ok "mutant (#319): a -n guard at forge_milestone_close is killed by FORGE_DRY_RUN=0" || bad "mutant (#319): the -n mutant failed at =0 but not as a clean dry run (crash?): rc=$MCRC err=$MCERR"; }
    MC_LIB="$lib" mc_run =0 "No Such Phase"
    mc_cleanly_dry "No Such Phase" && ok "mutant (#319): a -n guard at forge_milestone_close is killed by the unknown-title case (a clean dry run, rc 0 not 2)" || bad "mutant (#319): the -n mutant did not dry-run the unknown title cleanly: rc=$MCRC err=$MCERR"
  else
    MC_LIB="$lib" mc_flagoff_ok 0 && ok "mutant (#319): a != 0 guard at forge_milestone_close passes the value 0, which is why the value true is needed" || bad "mutant (#319): a != 0 guard at forge_milestone_close failed the value 0 case, so the ledger's premise is wrong"
    MC_LIB="$lib" mc_flagoff_ok true && bad "mutant (#319): a != 0 guard at forge_milestone_close survived FORGE_DRY_RUN=true" || { mc_cleanly_dry "Phase A" && ok "mutant (#319): a != 0 guard at forge_milestone_close is killed by FORGE_DRY_RUN=true" || bad "mutant (#319): the != 0 mutant failed at =true but not as a clean dry run (crash?): rc=$MCRC err=$MCERR"; }
  fi
}
for form in n b; do
  MUT319="$T/forge-lib-mut319-$form.sh"
  dr_mutant forge_milestone_close "$form" "$MUT319" && ok "mutant ledger (#319): dr_mutant found the forge_milestone_close guard for the $form mutant" || bad "mutant ledger (#319): dr_mutant found no guard at forge_milestone_close for the $form mutant"
  cmp -s "$LIB" "$MUT319" && bad "mutant ledger (#319): the forge_milestone_close $form mutant did not apply" || ok "mutant ledger (#319): the forge_milestone_close $form mutant differs from the lib"
  [ "$(diff "$LIB" "$MUT319" | grep -c '^>')" = 1 ] && ok "mutant ledger (#319): the forge_milestone_close $form mutant changes exactly one line" || bad "mutant ledger (#319): the forge_milestone_close $form mutant changed a number of lines other than one"
  mc_ledger_kill "$form"
done
unset MC_LIB
# Crash control (#360): the library with forge_milestone_close deleted (the #350 awk), judged through
# mc_ledger_kill in $( ). Every mc_run on it returns rc 127, which mc_cleanly_dry rejects, so the
# capture must carry the `(crash?)` outcome and no kill. The capture is never echoed: its rows are
# already in $T/rows, and a copy would trip the uniqueness check below.
CRASH319="$T/forge-lib-crash319.sh"
awk '/^forge_milestone_close\(\) *\{/ {skip=1} skip { if ($0 ~ /^\}/) skip=0; next } { print }' "$LIB" > "$CRASH319"
crash_ok=1
cmp -s "$LIB" "$CRASH319" && crash_ok=0
cap=$(mc_ledger_kill n "$CRASH319"; mc_ledger_kill b "$CRASH319")
case "$cap" in *"is killed by"*) crash_ok=0 ;; *"not as a clean dry run (crash?)"*) ;; *) crash_ok=0 ;; esac
[ "$crash_ok" = 1 ] && ok "crash control (#360): the #319 ledger reports a crashing forge_milestone_close as a crash, never as a kill" \
  || bad "crash control (#360): the #319 ledger credited or missed a crashing forge_milestone_close"

# #370: every FORGE_DRY_RUN guard in the library is covered by a mutant ledger, so a new guard cannot
# land unmutated and untested. The guarded set is DERIVED from $LIB (so a scratch library injected
# through FORGE_LIB_UNDER_TEST is judged, which is how the negative proofs run), with dr_mutant's own
# recognition. Three patterns are defined once above, DR_GUARD, DR_HDR and DR_CMT, and read through
# ENVIRON (not -v, which would interpret the backslashes) by all three consumers: dr_mutant, the
# scan below (dr_scan) and the DR_R reference count. Both awks also end a function at a column-0 `}`
# (#399: dr_mutant's in-function flag used to survive it, so a `}` inside a heredoc above a guard
# made the scan report ORPHAN while dr_mutant still mutated the guard). So the two cannot disagree.
# Comment lines are not counted. DR_COVERED is DR_SITES plus forge_milestone_close: that guard is covered by the #319 ledger
# above (mc_run and mc_flagoff_ok), and dr_site has no case for it. dr_mutant mutates only the FIRST
# guard in a function, so a function with two is refused by name (MULTI). The recognition is
# spelling-blind, so a second check counts every non-comment FORGE_DRY_RUN occurrence and compares it
# with the recognised guard count: a guard written as [[ "$FORGE_DRY_RUN" = 1 ]], ${FORGE_DRY_RUN-0}, or
# a second reference on a guard line makes the two differ and fails. An empty derived set also fails,
# because a vacuous pass would hide a library whose guards all changed shape.
DR_COVERED="$DR_SITES forge_milestone_close"
# #380: a column-0 `}` closes the function (flush, then clear the name), so a guard under a header
# DR_HDR does not recognise (`function f {`, `f () {`) or before the first header has no name and
# prints ORPHAN <line> instead of being credited to the previous function or counted silently. g is
# still incremented for an orphan, so the reference count agrees and exactly one failure fires.
# #399: the scan program is a variable and dr_scan <file> runs it, so the row below can run it on a
# fixture and on mutated copies of the program, not only on the library (which has no orphan guard).
DR_SCAN_AWK='
  BEGIN { guard = ENVIRON["DR_GUARD"]; hdr = ENVIRON["DR_HDR"]; cmt = ENVIRON["DR_CMT"] }
  $0 ~ hdr { flush(); name = $1; sub(/\(.*/, "", name); n = 0 }
  /^}/ { flush(); name = "" }
  $0 !~ cmt && index($0, guard) { g++; if (name == "") print "ORPHAN " NR; else n++ }
  function flush() { if (name != "" && n == 1) print name; else if (name != "" && n > 1) print "MULTI " name; n = 0 }
  END { flush(); print "COUNT " g + 0 }'
dr_scan() { DR_GUARD="$DR_GUARD" DR_HDR="$DR_HDR" DR_CMT="$DR_CMT" awk "${DR_SCAN_PROG:-$DR_SCAN_AWK}" "$1" 2>&1; }
DR_SCAN=$(dr_scan "$LIB"); DR_SCAN_RC=$?
DR_G=$(printf '%s\n' "$DR_SCAN" | sed -n 's/^COUNT //p')
DR_MULTI=$(printf '%s\n' "$DR_SCAN" | sed -n 's/^MULTI //p')
DR_ORPHAN=$(printf '%s\n' "$DR_SCAN" | sed -n 's/^ORPHAN //p')
DR_FNS=$(printf '%s\n' "$DR_SCAN" | grep -v -e '^COUNT ' -e '^MULTI ' -e '^ORPHAN ')
DR_R=$(grep -Ev "$DR_CMT" "$LIB" | grep -o FORGE_DRY_RUN | wc -l)
DR_BAD=0
if [ "$DR_SCAN_RC" != 0 ]; then
  bad "dry-run guard completeness: could not scan forge-lib.sh (awk exit $DR_SCAN_RC)"; DR_BAD=1
else
  if [ -z "$DR_FNS$DR_MULTI$DR_ORPHAN" ]; then
    bad "dry-run guard completeness: no FORGE_DRY_RUN guard recognised in forge-lib.sh (derived set is empty)"; DR_BAD=1
  fi
  for ln in $DR_ORPHAN; do
    bad "dry-run guard completeness: FORGE_DRY_RUN guard at line $ln of forge-lib.sh is outside any recognised function header (ORPHAN)"; DR_BAD=1
  done
  for fn in $DR_MULTI; do
    bad "dry-run guard completeness: $fn has more than one FORGE_DRY_RUN guard; dr_mutant mutates only the first"; DR_BAD=1
  done
  for fn in $DR_FNS; do
    case " $DR_COVERED " in
      *" $fn "*) ;;
      *) bad "dry-run guard completeness: $fn has a FORGE_DRY_RUN guard in forge-lib.sh but no DR_SITES (or #319 ledger) entry"; DR_BAD=1 ;;
    esac
  done
  if [ "$DR_R" != "$DR_G" ]; then
    bad "dry-run guard completeness: $DR_R FORGE_DRY_RUN reference(s) in forge-lib.sh does not match $DR_G canonical guard(s)"; DR_BAD=1
  fi
fi
[ "$DR_BAD" = 0 ] && ok "dry-run guard completeness: every FORGE_DRY_RUN guard in forge-lib.sh is covered (DR_SITES plus the #319 forge_milestone_close ledger)"

# #399: the ORPHAN branch and the column-0 `}` reset, on a fixture, since the library has neither an
# orphan guard nor a guard after a closing brace. Lines: 1 orphan before any header, 2 to 4 a
# recognised function, 5 an orphan after its `}`, 6 to 8 a guard under `function f {` (DR_HDR does
# not recognise that form).
DRFX="$T/dr-orphan.sh"
printf '%s\n' '[ "${FORGE_DRY_RUN:-0}" = 1 ] && echo a' 'good() {' '  [ "${FORGE_DRY_RUN:-0}" = 1 ] && return 0' '}' \
  '[ "${FORGE_DRY_RUN:-0}" = 1 ] && echo b' 'function f {' '  [ "${FORGE_DRY_RUN:-0}" = 1 ] && return 0' '}' > "$DRFX"
DR_FX_WANT="$(printf 'ORPHAN 1\ngood\nORPHAN 5\nORPHAN 7\nCOUNT 4')"
expect "dry-run scan names each orphan guard and credits the recognised function (#399)" "$DR_FX_WANT" "$(dr_scan "$DRFX")"
# #414: a scan program awk refuses changes the fixture's scan too. dr_scan_kill classifies the
# program with mutant_crash_reason_live /dev/null dr_live <prog>: the build is an awk program, which
# bash -n cannot judge, and dr_scan's 2>&1 puts awk's diagnostic on stdout, never on the liveness
# log, so the liveness run alone catches a broken program (it prints no COUNT line).
dr_live() { local o; o=$(DR_SCAN_PROG="$1" dr_scan "$LIB"); [ "$(grep -c '^COUNT [0-9][0-9]*$' <<< "$o")" = 1 ]; }
dr_scan_kill() {  # dr_scan_kill <m> <prog>: the fixture scan with <prog>, classified, then its kill
  local got why
  got=$(DR_SCAN_PROG="$2" dr_scan "$DRFX")
  why=$(mutant_crash_reason_live /dev/null dr_live "$2")
  if [ -n "$why" ]; then bad "mutant $1 crashed ($why)"; return; fi
  [ "$got" != "$DR_FX_WANT" ] && ok "dry-run scan mutant '$1' changes the fixture's scan (#399)" || bad "dry-run scan mutant '$1' survived the fixture (#399)"
}
DR_RESET_PROG=""
for m in reset orphan; do
  case $m in
    reset)  prog=$(printf '%s' "$DR_SCAN_AWK" | sed '/^  \/\^}\/ { flush(); name = "" }$/d'); DR_RESET_PROG=$prog ;;
    orphan) prog=$(printf '%s' "$DR_SCAN_AWK" | sed 's/if (name == "") print "ORPHAN " NR; else n++/n++/') ;;
  esac
  if [ "$prog" = "$DR_SCAN_AWK" ]; then bad "dry-run scan mutant '$m' did not apply (#399)"; continue; fi
  dr_scan_kill "$m" "$prog"
done
# Crash control (#414): the reset program behind a BEGIN that awk refuses. dr_scan_kill runs in
# $( ); its inner row reaches $T/rows under its own name, crash-control-399, so no row text repeats
# (#370), and the capture is not echoed.
DR_CRASH_PROG="BEGIN { x = ( }$DR_RESET_PROG"
crash_ok=1
cmp -s <(printf '%s' "$DR_CRASH_PROG") <(printf '%s' "$DR_RESET_PROG") && crash_ok=0
cap=$(dr_scan_kill crash-control-399 "$DR_CRASH_PROG")
case "$cap" in *"changes the fixture's scan"*) crash_ok=0 ;; *"FAIL: mutant crash-control-399 crashed (the liveness run failed)"*) ;; *) crash_ok=0 ;; esac
[ "$crash_ok" = 1 ] && ok "crash control: dr_scan_kill reports a broken scan program as crashed, never as a kill" \
  || bad "crash control: dr_scan_kill credited or missed a broken scan program"
# dr_mutant agrees with the scan: a column-0 `}` inside a body (a heredoc line) ends the function for
# both, so the guard below it is an ORPHAN to the scan and not h's guard to dr_mutant (exit 1).
DRFX2="$T/dr-heredoc.sh"
printf '%s\n' 'h() {' '  cat <<EOF' '}' 'EOF' '  [ "${FORGE_DRY_RUN:-0}" = 1 ] && return 0' '}' > "$DRFX2"
expect "dry-run scan reads a guard below a column-0 } in a body as ORPHAN (#399)" "$(printf 'ORPHAN 5\nCOUNT 1')" "$(dr_scan "$DRFX2")"
(LIB="$DRFX2"; dr_mutant h n "$T/dr-heredoc.out"); rc=$?
expect "dr_mutant refuses that guard too, so the two recognisers agree (#399)" 1 "$rc"
rm -f "$DRFX" "$DRFX2" "$T/dr-heredoc.out"

# #291: every case removes the temp dirs it creates; the ls -A runs in the parent, after all cases.
# 2>&1 so a vanished TMPDIR shows up as output and fails, rather than passing as empty.
expect "the suite leaves its dedicated TMPDIR empty" "" "$(ls -A "$T/tmp" 2>&1)"

# #380: bad()'s recorder half. In a green run bad() is never called, so dropping its printf alone
# would pass. Call it in a subshell (so the real fail counter stays 0) on a
# unique probe text and look that text up in the recorder. The probe line is one the counters never
# saw, which the row-count check below tolerates (it fails only on FEWER rows than the counters).
( bad "bad() recorder probe (#380)" ) >/dev/null
if grep -qxF -- "bad() recorder probe (#380)" "$T/rows"; then ok "bad() records its text in the row recorder"; else bad "bad() records its text in the row recorder"; fi

# #370: no two ok/FAIL rows share a text, so a failing row cannot be mistaken for its twin. ok() and
# bad() append each text to $T/rows (not under $T/tmp, so the #291 check above still sees it empty),
# which reaches rows printed from subshells that the pass/fail counters cannot. A repeat prints here.
# #380: this row runs LAST so it also covers the TMPDIR-empty row's text. expect evaluates its $(...)
# before ok()/bad() records the row's own text, so the own text is checked by a literal grep -cxF
# against what earlier rows recorded. The redirection order in wc is deliberate: 2>/dev/null must
# come BEFORE < or the open failure of a missing recorder reaches the terminal.
echo "== #409: a body over 128 KiB travels on stdin, never as one argument =="
# Every body is built INSIDE the shell under test: passing it to `bash -c` would hit the very limit
# this pins. Each case takes the library path, so a mutant is the same case run on a sed copy.
mkdir -p "$T/s409"
# A curl stub for the Forgejo arm: records its arguments, keeps stdin when it sends a body, answers
# a GET with an issue whose body is "old" and anything else with {}.
cat > "$T/s409/curl" <<'STUB'
#!/bin/sh
printf '%s\n' "$@" > "$S409/args"
prev=""; for a; do [ "$prev" = -K ] && cat "$a" > "$S409/kcfg"; prev=$a; done   # #442: the header is in the -K config
case " $* " in *" --data-binary "*) cat > "$S409/stdin"; printf '{}\n200' ;; *) printf '{"body":"old"}\n200' ;; esac
STUB
chmod +x "$T/s409/curl"
mkdir -p "$T/s409/nojq"; printf '#!/bin/sh\nexit 1\n' > "$T/s409/nojq/jq"; chmod +x "$T/s409/nojq/jq"
# c409_gh <lib> <fn> <size>: the payload forge_api receives decodes to exactly the body.
c409_gh() {
  ( . "$1"; export FORGE_HOST=github FORGE_REPO=o/r
    forge_api() { printf '%s' "$3" > "$T/s409/payload"; }
    big=$(head -c "$3" /dev/zero | tr '\0' a)
    case "$2" in
      forge_issue_comment) forge_issue_comment 1 "$big" ;;
      forge_issue_edit) forge_issue_edit 1 "$big" ;;
      forge_issue_create) forge_issue_create title "$big" >/dev/null ;;
      forge_release_create) forge_release_create v1 v1 "$big" ;;
    esac || exit 1
    printf '%s' "$big" > "$T/s409/want"; jq -j .body "$T/s409/payload" > "$T/s409/got" 2>/dev/null
    cmp -s "$T/s409/want" "$T/s409/got" ) 2>/dev/null; }
# c409_fj <lib>: on Forgejo, curl gets --data-binary @- and the full body on stdin, never -d.
c409_fj() {
  ( . "$1"; export FORGE_HOST=forgejo FORGE_REPO=o/r FORGE_API_URL=https://f.invalid FORGE_TOKEN_ENV=TK TK=tok FORGE_NO_GIT_CREDENTIALS=1 S409="$T/s409"
    PATH="$T/s409:$PATH"; big=$(head -c 140000 /dev/zero | tr '\0' a)
    forge_issue_comment 1 "$big" || exit 1
    grep -qx -- '--data-binary' "$T/s409/args" && ! grep -qx -- '-d' "$T/s409/args" || exit 1
    grep -qxF 'header = "Authorization: token tok"' "$T/s409/kcfg" || exit 1
    printf '%s' "$big" > "$T/s409/want"; jq -j .body "$T/s409/stdin" > "$T/s409/got"
    cmp -s "$T/s409/want" "$T/s409/got" ) >/dev/null 2>&1; }
# c409_compose <lib> (compose ends the body with one newline, trimmed before the count): forge_body_compose_preserving (the _forge_body_write path) sends a large body whole on Forgejo.
c409_compose() {
  ( . "$1"; export FORGE_HOST=forgejo FORGE_REPO=o/r FORGE_API_URL=https://f.invalid FORGE_TOKEN_ENV=TK TK=tok FORGE_NO_GIT_CREDENTIALS=1 S409="$T/s409"
    PATH="$T/s409:$PATH"; big=$(head -c 140000 /dev/zero | tr '\0' a); rm -f "$T/s409/stdin"
    forge_body_compose_preserving 1 "$big" || exit 1
    [ "$(jq -r '.body | rtrimstr("\n") | length' "$T/s409/stdin")" = 140000 ] ) >/dev/null 2>&1; }
# c409_nojq <lib> <fn>: a failed build returns 2, names the function, and prints no [dry-run] line.
c409_nojq() {
  local out rc
  out=$( ( . "$1"; export FORGE_HOST=github FORGE_REPO=o/r FORGE_DRY_RUN=1; PATH="$T/s409/nojq:$PATH"
    case "$2" in
      forge_issue_comment) forge_issue_comment 1 hi ;;
      forge_issue_edit) forge_issue_edit 1 hi ;;
      forge_issue_create) forge_issue_create t hi ;;
      forge_release_create) forge_release_create v1 v1 hi ;;
    esac ) 2>&1 ); rc=$?
  [ "$rc" = 2 ] && grep -q "$2: could not build the request body" <<< "$out" && ! grep -q '\[dry-run\]' <<< "$out"; }
for fn in forge_issue_comment forge_issue_edit forge_issue_create forge_release_create; do
  for sz in 131071 131072; do
    c409_gh "$LIB" "$fn" "$sz" && ok "#409: $fn carries a $sz-byte body whole" || bad "#409: $fn lost a $sz-byte body"
  done
  c409_nojq "$LIB" "$fn" && ok "#409: $fn returns 2 on a failed build, with no dry-run line" || bad "#409: $fn did not refuse a failed build"
done
c409_fj "$LIB" && ok "#409: Forgejo sends the body on curl's stdin (--data-binary @-), whole" || bad "#409: the Forgejo arm did not send a large body on stdin"
c409_compose "$LIB" && ok "#409: forge_body_compose_preserving sends a 140000-byte body whole on Forgejo" || bad "#409: compose lost a large body on Forgejo"
# m409_live <build>: sourcing the build in a subshell returns 0 and defines the four functions the
# cases call (#414); a build that exits on source ends the subshell non-zero.
m409_live() {
  ( . "$1" >/dev/null 2>&1 || exit 1
    declare -F forge_issue_comment forge_issue_edit forge_issue_create forge_release_create >/dev/null )
}
# m409 <name> <anchor> <replacement> <case...>: the case must FAIL on a copy with one edit. The copy
# is classified after the case with mutant_crash_reason "$T/s409/mut.sh" /dev/null m409_live
# "$T/s409/mut.sh", and a reason prints `mutant <name> crashed (<reason>)`, never dies (#330).
m409() {
  local name=$1 a=$2 b=$3 r why; shift 3
  A409="$a" B409="$b" python3 - "$LIB" "$T/s409/mut.sh" <<'PY' || { bad "#409 mutant '$name': anchor not found once"; return; }
import os, sys
s = open(sys.argv[1]).read(); a = os.environ["A409"]
if s.count(a) != 1: sys.exit(1)
open(sys.argv[2], "w").write(s.replace(a, os.environ["B409"]))
PY
  "$@"; r=$?
  why=$(mutant_crash_reason "$T/s409/mut.sh" /dev/null m409_live "$T/s409/mut.sh")
  if [ -n "$why" ]; then bad "mutant $name crashed ($why)"; return; fi
  if [ "$r" = 0 ]; then bad "#409 mutant '$name' survived $*"; else ok "#409 mutant '$name' dies"; fi
}
M=$T/s409/mut.sh
m409 "comment built with --arg" "payload=\"\$(printf '%s' \"\$2\" | _forge_payload forge_issue_comment '{body:\$b}')\" || return 2" "payload=\"\$(jq -nc --arg b \"\$2\" '{body:\$b}')\"" c409_gh "$M" forge_issue_comment 131072
m409 "edit built with --arg" "payload=\"\$(printf '%s' \"\$2\" | _forge_payload forge_issue_edit '{body:\$b}')\" || return 2" "payload=\"\$(jq -nc --arg b \"\$2\" '{body:\$b}')\"" c409_gh "$M" forge_issue_edit 131072
m409 "create built with --arg" "payload=\"\$(printf '%s' \"\$2\" | _forge_payload forge_issue_create '{title:\$t, body:\$b}' --arg t \"\$1\")\" || return 2" "payload=\"\$(jq -nc --arg t \"\$1\" --arg b \"\$2\" '{title:\$t, body:\$b}')\"" c409_gh "$M" forge_issue_create 131072
m409 "release built with --arg" "payload=\"\$(printf '%s' \"\${3-}\" | _forge_payload forge_release_create '{tag_name:\$t,name:\$n,body:\$b}' --arg t \"\$1\" --arg n \"\${2:-\$1}\")\" || return 2" "payload=\"\$(jq -nc --arg t \"\$1\" --arg n \"\${2:-\$1}\" --arg b \"\${3-}\" '{tag_name:\$t,name:\$n,body:\$b}')\"" c409_gh "$M" forge_release_create 131072
m409 "Forgejo body back on -d" "-H 'Content-Type: application/json' --data-binary @- --url" "-H 'Content-Type: application/json' -d \"\$body\" --url" c409_fj "$M"
m409 "build failure not checked" "payload=\"\$(printf '%s' \"\$2\" | _forge_payload forge_issue_edit '{body:\$b}')\" || return 2" "payload=\"\$(printf '%s' \"\$2\" | _forge_payload forge_issue_edit '{body:\$b}')\"" c409_nojq "$M" forge_issue_edit
# Crash control (#414): the library's shebang (it occurs once) followed by exit 127, so sourcing the
# copy exits and every case fails. m409 runs in $( ); its inner row reaches $T/rows under its own
# name, crash-control-409, so no row text repeats (#370), and the capture is not echoed.
cap=$(m409 crash-control-409 '#!/usr/bin/env bash' "$(printf '#!/usr/bin/env bash\nexit 127')" c409_gh "$M" forge_issue_comment 131072)
crash_ok=1
cmp -s "$M" "$LIB" && crash_ok=0
case "$cap" in *" dies"*) crash_ok=0 ;; *"FAIL: mutant crash-control-409 crashed (the liveness run failed)"*) ;; *) crash_ok=0 ;; esac
[ "$crash_ok" = 1 ] && ok "crash control: m409 reports a crashing library as crashed, never as dies" \
  || bad "crash control: m409 credited or missed a crashing library"

echo "== #442: the Forgejo token goes only where the user sent it =="
# Every case runs the REAL forge_api in a throwaway repo under $T, with a logging curl first on
# PATH (argv one per line, the -K config it was handed, one line per call) and a git wrapper that
# logs every call and answers `credential fill` with $K442CRED. XDG_CONFIG_HOME points at the
# case's own dir; a hosts file exists only when a stale-file row writes one (#468).
K="$T/k442"; mkdir -p "$K/bin"; K442GIT=$(command -v git)
cat > "$K/bin/curl" <<'STUB'
#!/bin/sh
echo call >> "$K442/calls"; printf '%s\n' "$@" >> "$K442/args"
printf '%s\n' "${1-}" >> "$K442/first"
prev=""; for a; do [ "$prev" = -K ] && cat "$a" >> "$K442/kcfg"; prev=$a; done
case " $* " in *" --data-binary "*) cat > /dev/null ;; esac
# K442BODY, when set (empty included), is the whole body. `${K442BODY-{"id":1}}` is NOT used: the
# first `}` closes the expansion and the second is appended literally to a set value (#450).
if [ -n "${K442BODY+x}" ]; then body=$K442BODY; else body='{"id":1}'; fi
printf '%s\n%s' "$body" "${K442STATUS:-200}"
STUB
cat > "$K/bin/git" <<'STUB'
#!/bin/sh
echo "$*" >> "$K442/gitlog"
[ "$1" != cat-file ] || echo "lazy=${GIT_NO_LAZY_FETCH-} $*" >> "$K442/lazylog"
if [ "$1" = credential ]; then cat > /dev/null; [ -z "${K442CREDSLEEP-}" ] || sleep "$K442CREDSLEEP"; [ -n "${K442CRED-}" ] && printf 'password=%s\n' "$K442CRED"; exit 0; fi
exec "$K442GIT" "$@"
STUB
chmod +x "$K/bin/curl" "$K/bin/git"
# #452: a gh stub for the GitHub arm of forge_tag_exists. It logs its argv; the git/ref/tags route
# answers 0 when K442GHREF is set, and every other route (the Forgejo-only tags/<tag> included) is
# gh's own 404 line with rc 1, which is what the real gh does for a route that does not exist.
cat > "$K/bin/gh" <<'STUB'
#!/bin/sh
echo "$*" >> "$K442/ghlog"
case "$*" in
  *git/ref/tags/*) if [ -n "${K442GHREF-}" ]; then echo '{"ref":"refs/tags/x"}'; exit 0; fi ;;
esac
echo "gh: Not Found (HTTP 404)" >&2; exit 1
STUB
chmod +x "$K/bin/gh"
# #454 round 2: a logging `timeout` in its own dir, put first on PATH only by c454_default, so no
# other row's gitlog sees it. It hands on to the real one.
mkdir -p "$K/tbin"
if K454TMO=$(command -v timeout); then
  printf '#!/bin/sh\necho "timeout $*" >> "$K442/gitlog"\nexec %s "$@"\n' "$K454TMO" > "$K/tbin/timeout"; chmod +x "$K/tbin/timeout"
fi
# k442 <conf-text> <hosts-text|NONE> [VAR=value ...] -- <command words>: <hosts-text> is a stale forge/hosts (#468, never read; NONE writes none). Runs the command in the
# case repo; stdout, stderr and rc land in $K/out, $K/err and K442RC. FORGE_HOST, FORGE_REPO and
# FORGE_NO_GIT_CREDENTIALS=1 are the defaults, and a VAR=value after them overrides.
k442_base() {   # <text|ABSENT|MISSING|NONE> [dir]: a commit on refs/remotes/<K442BASEREMOTE:-origin>/<K442BASEREF:-main>, and its HEAD symref unless K442BASEHEAD=0 (plumbing only)
  local t="$1" blob="" tree c r="${K442BASEREMOTE:-origin}" n="${K442BASEREF:-main}"
  [ "$t" != NONE ] || return 0
  ( cd "${2:-$K/r}" || exit 1
    if [ "$t" = ABSENT ] || [ -z "$t" ]; then tree="$("$K442GIT" mktree < /dev/null)"
    elif [ "$t" = MISSING ]; then   # listed in the tree, absent from the object store (a partial clone)
      tree="$(printf '100644 blob %s\t.forge.conf\n' 1111111111111111111111111111111111111111 | "$K442GIT" mktree --missing)"
    else blob="$(printf '%s\n' "$t" | "$K442GIT" hash-object -w --stdin)"
         tree="$(printf '100644 blob %s\t.forge.conf\n' "$blob" | "$K442GIT" mktree)"; fi
    c="$(echo base | "$K442GIT" -c user.name=t -c user.email=t@example.com commit-tree "$tree")"
    "$K442GIT" update-ref "refs/remotes/$r/$n" "$c"
    [ "${K442BASEHEAD-1}" = 0 ] || "$K442GIT" symbolic-ref "refs/remotes/$r/HEAD" "refs/remotes/$r/$n" ) >/dev/null 2>&1
}
k442() {
  local conf="$1" hosts="$2"; shift 2
  rm -rf "$K/r" "$K/xdg"; mkdir -p "$K/r" "$K/xdg/forge"; ( cd "$K/r" && "$K442GIT" init -q . )
  : > "$K/args"; : > "$K/first"; : > "$K/calls"; : > "$K/kcfg"; : > "$K/gitlog"; : > "$K/lazylog"; : > "$K/ghlog"; rm -f "$T/PWNED"
  [ -z "${K442REMOTE-}" ] || ( cd "$K/r" && "$K442GIT" remote add origin "$K442REMOTE" )
  [ -z "$conf" ] || printf '%s\n' "$conf" > "$K/r/.forge.conf"
  # #517: the default-branch pin. Unless the row says otherwise, refs/remotes/origin/HEAD carries a
  # .forge.conf equal to the working copy's, so a row that is not ABOUT the pin sees it pass in
  # silence. K442BASE=<text> puts that text on the default branch instead; K442BASE=ABSENT gives a
  # default branch with no .forge.conf; K442BASE=NONE makes no ref at all (the no-ref state).
  k442_base "${K442BASE-$conf}"
  [ "$hosts" = NONE ] || printf '%s\n' "$hosts" > "$K/xdg/forge/hosts"
  ( cd "$K/r" || exit 99
    export PATH="$K/bin:$PATH" K442="$K" K442GIT XDG_CONFIG_HOME="$K/xdg" FORGE_HOST=forgejo FORGE_REPO=o/r FORGE_NO_GIT_CREDENTIALS=1
    while [ "$1" != -- ]; do case "$1" in -*) unset "${1#-}" ;; *) export "$1" ;; esac; shift; done; shift   # -NAME unsets (#517)
    . "${K442LIB:-$LIB}" >/dev/null 2>&1 || exit 98
    "$@" ) > "$K/out" 2> "$K/err"
  K442RC=$?
}
k_nocurl() { [ ! -s "$K/calls" ]; }
k_err() { grep -qF -- "$1" "$K/err"; }
k_cfg() { grep -qxF -- "header = \"Authorization: token $1\"" "$K/kcfg"; }
k_after() { awk -v a="$1" -v b="$2" 'p == a && $0 == b { f = 1 } { p = $0 } END { exit !f }' "$K/args"; }   # b is the argv element right after a
GET1="forge_api GET /repos/o/r/issues/1"
POST1="forge_api POST /repos/o/r/issues {\"title\":\"t\"}"

# -- the token variable's NAME ------------------------------------------------------------------
k442 "FORGE_TOKEN_ENV=FORGE_TOKEN" NONE FORGE_TOKEN=tok FORGE_API_URL=https://f.invalid -- $GET1
[ "$K442RC" = 0 ] && k_cfg tok && ! grep -q tok "$K/args" && ok "#442: a file may name FORGE_TOKEN, and the token reaches curl through -K, not argv" \
  || bad "#442: file FORGE_TOKEN_ENV=FORGE_TOKEN (rc $K442RC: $(cat "$K/err"))"
k442 "FORGE_TOKEN_ENV=AWS_SECRET_ACCESS_KEY" NONE AWS_SECRET_ACCESS_KEY=secret FORGE_API_URL=https://f.invalid -- $GET1
[ "$K442RC" = 2 ] && k_err FORGE_TOKEN_ENV && k_nocurl && ! grep -q secret "$K/args" "$K/kcfg" "$K/err" && ok "#442: a file may not point the token name at another secret" \
  || bad "#442: file FORGE_TOKEN_ENV=AWS_SECRET_ACCESS_KEY was not refused (rc $K442RC)"
k442 "" NONE FORGE_TOKEN_ENV=AWS_SECRET_ACCESS_KEY AWS_SECRET_ACCESS_KEY=secret FORGE_API_URL=https://f.invalid -- $GET1
[ "$K442RC" = 0 ] && k_cfg secret && ok "#442: the environment may name any variable" || bad "#442: env FORGE_TOKEN_ENV=AWS_SECRET_ACCESS_KEY (rc $K442RC)"
k442 "FORGE_TOKEN_ENV=x[\$(touch \"$T/PWNED\")]" NONE FORGE_API_URL=https://f.invalid -- $GET1
[ "$K442RC" = 2 ] && k_err FORGE_TOKEN_ENV && k_err "not a valid variable name" && [ ! -e "$T/PWNED" ] && k_nocurl \
  && ok "#442: a command-substitution subscript in the file's token name is refused, never run" || bad "#442: file subscript name (rc $K442RC, PWNED $( [ -e "$T/PWNED" ] && echo present || echo absent))"
k442 "" NONE "FORGE_TOKEN_ENV=x[\$(touch \"$T/PWNED\")]" -- _forge_token
[ "$K442RC" = 2 ] && k_err "not a valid variable name" && [ ! -e "$T/PWNED" ] && ok "#442: the same subscript exported in the environment is refused too" \
  || bad "#442: env subscript name (rc $K442RC)"
for nm in 1abc a-b 'a b' 'a$b'; do
  k442 "" NONE "FORGE_TOKEN_ENV=$nm" FORGEJO_TOKEN=tok -- _forge_token
  [ "$K442RC" = 2 ] && k_err "not a valid variable name" && ok "#442: token name [$nm] is not an identifier and is refused" || bad "#442: token name [$nm] (rc $K442RC)"
done
# An EMPTY name is the pre-#442 contract for "unset": it falls back to FORGEJO_TOKEN, never to
# `${!var}` with an empty name.
k442 "" NONE FORGE_TOKEN_ENV= FORGEJO_TOKEN=tok -- _forge_token
[ "$K442RC" = 0 ] && [ "$(cat "$K/out")" = tok ] && ok "#442: an empty token name means the default FORGEJO_TOKEN" || bad "#442: empty token name (rc $K442RC)"

# -- #468: a URL from the FILE is trusted exactly like an exported one ------------------------------
k442 "FORGE_API_URL=https://forge.example.com" NONE FORGEJO_TOKEN=tok -- $GET1
[ "$K442RC" = 0 ] && k_cfg tok && k_after --url https://forge.example.com/api/v1/repos/o/r/issues/1 && [ ! -s "$K/err" ] && ! grep -q tok "$K/args" \
  && ok "#468: a file https URL with no hosts file is accepted, the token rides in -K and the URL behind --url" || bad "#468: file URL, no hosts file (rc $K442RC: $(cat "$K/err"))"
k442 "FORGE_API_URL=https://forge.example.com" NONE FORGEJO_TOKEN=tok -- $GET1
[ "$K442RC" = 0 ] && k_cfg tok && [ ! -s "$K/err" ] && ok "#468: a stale hosts file naming only another host has no effect on a file URL" || bad "#468: stale hosts file (rc $K442RC: $(cat "$K/err"))"
k442 "FORGE_API_URL=https://u@forge.example.com:3000/a\\b" NONE FORGEJO_TOKEN=tok -- $GET1
[ "$K442RC" = 0 ] && k_cfg tok && ! grep -q tok "$K/args" && ok "#468: a file URL with userinfo, a port and a backslash is accepted and the token still stays off argv" || bad "#468: odd file URL (rc $K442RC: $(cat "$K/err"))"

# -- #450: forge_ci_status passes forge_api's stderr through ---------------------------------------
# The answer stays one vocabulary word and rc 0; only the reason now reaches stderr. Each row runs
# the REAL forge_api under the stub curl, so the texts asserted are the ones forge_api prints.
CI450="forge_ci_status main"
c450_word() { [ "$K442RC" = 0 ] && [ "$(cat "$K/out")" = not_configured ] && [ "$(wc -l < "$K/out")" = 1 ]; }
c450_refuse() {  # a file http:// URL: the refusal once on stderr, nothing sent, no secret, no URL path
  k442 "FORGE_API_URL=http://forge.example.com" NONE FORGEJO_TOKEN=canary -- $CI450
  c450_word && k_nocurl && k_err "refusing to send the token over http" \
    && [ "$(grep -cF 'refusing to send the token over http' "$K/err")" = 1 ] \
    && ! grep -qE 'canary|/api/v1|/repos/|forge.example.com' "$K/err"; }
c450_refuse && ok "#450: forge_ci_status shows the http refusal once and still answers not_configured, rc 0" \
  || bad "#450: http refusal (rc $K442RC out $(cat "$K/out") err $(cat "$K/err"))"
c450_http500() {
  k442 "FORGE_API_URL=https://forge.example.com" NONE FORGEJO_TOKEN=tok K442STATUS=500 -- $CI450
  c450_word && [ "$(cat "$K/err")" = "forge-lib: HTTP 500 from GET /repos/o/r/commits/main/status" ]; }
c450_http500 && ok "#450: a status HTTP 500 prints exactly forge_api's own line, and the answer is one word" \
  || bad "#450: status HTTP 500 (rc $K442RC err $(cat "$K/err"))"
k442 "FORGE_API_URL=https://forge.example.com" NONE FORGEJO_TOKEN=tok K442STATUS=404 -- $CI450
c450_word && [ ! -s "$K/err" ] && ok "#450: a status 404 stays silent" || bad "#450: status 404 (err $(cat "$K/err"))"
k442 "FORGE_API_URL=https://forge.example.com" NONE FORGEJO_TOKEN=tok K442BODY= -- $CI450
c450_word && [ ! -s "$K/err" ] && ok "#450: an empty status body stays silent" || bad "#450: empty status body (err $(cat "$K/err"))"
k442 "FORGE_API_URL=https://forge.example.com" NONE FORGEJO_TOKEN=tok 'K442BODY={"total_count":1,"state":"success","statuses":[]}' -- $CI450
[ "$K442RC" = 0 ] && [ "$(cat "$K/out")" = success ] && [ ! -s "$K/err" ] && ok "#450: a healthy answer is success with an empty stderr" || bad "#450: healthy answer (out $(cat "$K/out") err $(cat "$K/err"))"
k442 "FORGE_API_URL=https://forge.example.com" NONE FORGEJO_TOKEN= -- $CI450
c450_word && k_err "token env 'FORGEJO_TOKEN' is empty" && ok "#450: the empty-token refusal reaches stderr" || bad "#450: empty token (err $(cat "$K/err"))"
k442 "FORGE_API_URL=https://forge.example.com" NONE FORGEJO_TOKEN=tok "FORGE_TOKEN_ENV=1abc" -- $CI450
c450_word && k_err "not a valid variable name" && ok "#450: a bad FORGE_TOKEN_ENV refusal reaches stderr" || bad "#450: bad token env (err $(cat "$K/err"))"
k442 "FORGE_API_URL=https://forge.example.com" NONE 'FORGEJO_TOKEN=a"b' -- $CI450
c450_word && k_err "cannot be passed to curl safely" && ! k_err 'a"b' && ok "#450: an unsafe-token refusal reaches stderr without the token" || bad "#450: unsafe token (err $(cat "$K/err"))"
k442 "" NONE FORGE_API_URL=http://forge.lan/api/v1 FORGEJO_TOKEN=tok -- $CI450
c450_word && k_err "refusing to send the token over http" && k_nocurl && ok "#450: the http refusal reaches stderr" || bad "#450: http refusal (err $(cat "$K/err"))"
k442 "" NONE FORGE_API_URL=ftp://forge.lan/api/v1 FORGEJO_TOKEN=tok -- $CI450
c450_word && k_err "must be an https URL" && ok "#450: the non-https refusal reaches stderr" || bad "#450: non-https refusal (err $(cat "$K/err"))"
k442 "FORGE_API_URL=https://forge.example.com" NONE FORGEJO_TOKEN=tok FORGE_DRY_RUN=1 -- $CI450
c450_word && k_nocurl && [ "$(cat "$K/err")" = "[dry-run] GET https://forge.example.com/api/v1/repos/o/r/commits/main/status" ] \
  && ! grep -qE 'refusing|must be an https' "$K/err" && ok "#450: a dry run shows its single request line on stderr and is not mistaken for a refusal" \
  || bad "#450: dry run (rc $K442RC err $(cat "$K/err"))"

# -- #452: forge_tag_exists passes forge_api's stderr through, and asks GitHub's own route --------
# rc is unchanged (0 present, 44 Forgejo absent, 2 refusal, 22 other HTTP error); only the reason now
# reaches stderr. The GitHub arm used to ask /tags/<tag>, a Forgejo-only route, so a tag that exists
# answered rc 1; it now asks git/ref/tags/<tag>. Absent and failed are both rc 1 there (a stated limit).
T452="forge_tag_exists v1.0.0"
c452_refuse() {  # an http file URL: rc 2, the refusal once, nothing sent, no secret, stdout empty
  k442 "FORGE_API_URL=http://forge.example.com" NONE FORGEJO_TOKEN=canary -- $T452
  [ "$K442RC" = 2 ] && [ ! -s "$K/out" ] && k_nocurl && k_err "refusing to send the token over http" \
    && [ "$(grep -cF 'refusing to send the token over http' "$K/err")" = 1 ] && ! grep -qF canary "$K/err"; }
c452_refuse && ok "#452: forge_tag_exists shows the http refusal once, rc 2, nothing sent" \
  || bad "#452: http refusal (rc $K442RC err $(cat "$K/err"))"
k442 "" NONE FORGE_API_URL=ftp://forge.lan/api/v1 FORGEJO_TOKEN=tok -- $T452
[ "$K442RC" = 2 ] && [ ! -s "$K/out" ] && k_err "must be an https URL" && k_nocurl && ok "#452: forge_tag_exists shows the non-https refusal, rc 2" \
  || bad "#452: non-https refusal (rc $K442RC err $(cat "$K/err"))"
c452_absent() {
  k442 "FORGE_API_URL=https://forge.example.com" NONE FORGEJO_TOKEN=tok K442STATUS=404 -- forge_tag_exists v9.9.9
  [ "$K442RC" = 44 ] && [ ! -s "$K/out" ] && [ ! -s "$K/err" ]; }
c452_absent && ok "#452: an absent Forgejo tag is rc 44 with empty stdout and stderr" || bad "#452: absent tag (rc $K442RC err $(cat "$K/err"))"
c452_500() {
  k442 "FORGE_API_URL=https://forge.example.com" NONE FORGEJO_TOKEN=tok K442STATUS=500 -- $T452
  [ "$K442RC" = 22 ] && [ ! -s "$K/out" ] && [ "$(cat "$K/err")" = "forge-lib: HTTP 500 from GET /repos/o/r/tags/v1.0.0" ]; }
c452_500 && ok "#452: an HTTP 500 is rc 22 with forge_api's own line on stderr" || bad "#452: HTTP 500 (rc $K442RC err $(cat "$K/err"))"
k442 "FORGE_API_URL=https://forge.example.com" NONE FORGEJO_TOKEN=tok -- $T452
[ "$K442RC" = 0 ] && [ ! -s "$K/out" ] && [ ! -s "$K/err" ] && ok "#452: a present Forgejo tag is rc 0, silent" || bad "#452: present tag (rc $K442RC err $(cat "$K/err"))"
c452_dry() {
  k442 "FORGE_API_URL=https://forge.example.com" NONE FORGEJO_TOKEN=tok FORGE_DRY_RUN=1 -- $T452
  [ "$K442RC" = 0 ] && k_nocurl && [ "$(cat "$K/err")" = "[dry-run] GET https://forge.example.com/api/v1/repos/o/r/tags/v1.0.0" ]; }
c452_dry && ok "#452: a dry run prints its one request line on stderr and returns 0" || bad "#452: dry run (rc $K442RC err $(cat "$K/err"))"
c452_gh_present() {
  : > "$K/ghlog"; k442 "" NONE FORGE_HOST=github K442GHREF=1 -- forge_tag_exists v0.9.1
  [ "$K442RC" = 0 ] && [ ! -s "$K/err" ] && grep -qxF 'api -X GET repos/o/r/git/ref/tags/v0.9.1' "$K/ghlog" \
    && ! grep -qF 'repos/o/r/tags/' "$K/ghlog"; }
c452_gh_present && ok "#452: on GitHub an existing tag is rc 0 via git/ref/tags" || bad "#452: github present (rc $K442RC err $(cat "$K/err") log $(cat "$K/ghlog"))"
c452_gh_absent() {
  : > "$K/ghlog"; k442 "" NONE FORGE_HOST=github -- forge_tag_exists v9.9.9
  [ "$K442RC" = 1 ] && [ ! -s "$K/out" ] && [ "$(cat "$K/err")" = "gh: Not Found (HTTP 404)" ]; }
c452_gh_absent && ok "#452: on GitHub a missing tag is rc 1 with only gh's own 404 line" || bad "#452: github absent (rc $K442RC err $(cat "$K/err"))"
k442 "FORGE_API_URL=-K./x/https://allowed.example" allowed.example FORGEJO_TOKEN=tok -- $GET1
[ "$K442RC" = 2 ] && k_err "must be an https URL" && k_nocurl && ok "#442: a leading-dash file URL is refused before curl" || bad "#442: leading-dash file URL (rc $K442RC)"

# -- the scheme, for every URL -------------------------------------------------------------------
for u in -K./x ftp://f.invalid HTTPS://f.invalid; do
  k442 "" NONE "FORGE_API_URL=$u" FORGEJO_TOKEN=tok -- $GET1
  [ "$K442RC" = 2 ] && k_err "must be an https URL" && k_nocurl && ok "#442: env URL [$u] is refused as not https" || bad "#442: env URL [$u] (rc $K442RC)"
done
k442 "" NONE FORGE_API_URL=http://f.invalid FORGEJO_TOKEN=tok -- $GET1
[ "$K442RC" = 2 ] && k_err "refusing to send the token over http" && k_nocurl && ok "#442: an http URL is refused without the opt-in" || bad "#442: http without opt-in (rc $K442RC)"
k442 "" NONE FORGE_API_URL=http://f.invalid:3000 FORGE_ALLOW_HTTP=1 FORGEJO_TOKEN=tok -- $GET1
[ "$K442RC" = 0 ] && k_after --proto =https,http && ok "#442: FORGE_ALLOW_HTTP=1 exported allows http and widens --proto" || bad "#442: http with opt-in (rc $K442RC)"
k442 "$(printf 'FORGE_ALLOW_HTTP=1')" NONE FORGE_API_URL=http://f.invalid FORGEJO_TOKEN=tok -- $GET1
[ "$K442RC" = 2 ] && k_nocurl && ok "#442: FORGE_ALLOW_HTTP in .forge.conf is ignored" || bad "#442: file FORGE_ALLOW_HTTP honoured (rc $K442RC)"
k442 "" NONE FORGE_HOST= FORGE_API_URL=x -- bash -c '"$1" remote add origin https://forge.example/o/r && . "$2" && forge_host' _ "$K442GIT" "$LIB"
[ "$K442RC" = 0 ] && [ "$(cat "$K/out")" = forgejo ] && ok "#442: forge_host still accepts a scheme-less sentinel URL (adapt relies on it)" || bad "#442: forge_host sentinel (rc $K442RC: $(cat "$K/out"))"

# -- the curl invocation, both branches ----------------------------------------------------------
# #449 item 1: the token-placement assertion lives in two NO-ARGUMENT wrappers, because m442 runs its
# case as one word (K442LIB=... "$4"): a case that took an argument would be command-not-found and
# every mutant paired with it would die vacuously. Each is asserted green on the real library first.
c442_argv_get()  { k442 "" NONE FORGE_API_URL=https://f.invalid FORGEJO_TOKEN=canary -- $GET1
                   [ "$K442RC" = 0 ] && k_cfg canary && [ "$(grep -c canary "$K/args")" = 0 ]; }
c442_argv_post() { k442 "" NONE FORGE_API_URL=https://f.invalid FORGEJO_TOKEN=canary -- $POST1
                   [ "$K442RC" = 0 ] && k_cfg canary && [ "$(grep -c canary "$K/args")" = 0 ]; }
c442_argv_get  && ok "#449: c442_argv_get is green on the real library" || bad "#449: c442_argv_get fails on the real library"
c442_argv_post && ok "#449: c442_argv_post is green on the real library" || bad "#449: c442_argv_post fails on the real library"
for br in GET POST; do
  if [ "$br" = GET ]; then set -- $GET1; wurl=https://f.invalid/api/v1/repos/o/r/issues/1
  else set -- forge_api POST /repos/o/r/issues '{"title":"t"}'; wurl=https://f.invalid/api/v1/repos/o/r/issues; fi
  k442 "" NONE FORGE_API_URL=https://f.invalid FORGEJO_TOKEN=canary -- "$@"
  [ "$K442RC" = 0 ] && k_after --proto =https && k_after --url "$wurl" && grep -qx -- -g "$K/args" \
    && ok "#442: $br sends --proto =https, -g and --url before the URL" || bad "#442: $br argv: $(tr '\n' ' ' < "$K/args")"
  { if [ "$br" = GET ]; then c442_argv_get; else c442_argv_post; fi; } && ok "#442: $br carries the token in the -K config and in no argv element" || bad "#442: $br token placement"
  ! grep -qxE -- '-L|-[A-Za-z]*L[A-Za-z]*' "$K/args" && ok "#442: $br does not ask curl to follow redirects" || bad "#442: $br argv has -L"
done
set --
k442 "" NONE FORGE_API_URL=https://f.invalid FORGEJO_TOKEN=tok -- $GET1
[ "$K442RC" = 0 ] && [ "$(cat "$K/out")" = '{"id":1}' ] && ok "#442: a 200 still returns its body" || bad "#442: 200 body (rc $K442RC)"
k442 "" NONE FORGE_API_URL=https://f.invalid FORGEJO_TOKEN=tok K442STATUS=302 -- $GET1
[ "$K442RC" = 22 ] && k_err "HTTP 302" && ok "#442: a 302 is reported as HTTP 302, rc 22" || bad "#442: stubbed 302 (rc $K442RC)"

# A REAL redirect: listener A answers 302 to listener B, which logs every request. The stubbed
# 302 above passes on the pre-#442 library too; this one does not, because that library sent -L.
cat > "$K/listen.py" <<'PYEOF'
import http.server, sys, threading, time
log = open(sys.argv[2], "w")
class B(http.server.BaseHTTPRequestHandler):
    def do_GET(self): log.write("B %s\n" % self.headers.get("Authorization")); log.flush(); self.send_response(200); self.end_headers(); self.wfile.write(b"{}")
    def log_message(self, *a): pass
class A(http.server.BaseHTTPRequestHandler):
    def do_GET(self): self.send_response(302); self.send_header("Location", "http://127.0.0.1:%d/x" % b.server_port); self.end_headers()
    def log_message(self, *a): pass
b = http.server.HTTPServer(("127.0.0.1", 0), B); a = http.server.HTTPServer(("127.0.0.1", 0), A)
for s in (a, b): threading.Thread(target=s.serve_forever, daemon=True).start()
open(sys.argv[1], "w").write("%d\n" % a.server_port)
time.sleep(20)
PYEOF
r442_real() {  # r442_real <lib>: rc 0 when the redirect was NOT followed
  rm -f "$K/port" "$K/blog"; python3 "$K/listen.py" "$K/port" "$K/blog" & lp=$!
  for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "$K/port" ] && break; sleep 0.2; done
  ( cd "$K/r" || exit 99; unset http_proxy https_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY all_proxy
    export FORGE_HOST=forgejo FORGE_REPO=o/r FORGE_API_URL="http://127.0.0.1:$(cat "$K/port")" FORGE_ALLOW_HTTP=1 FORGEJO_TOKEN=canary FORGE_NO_GIT_CREDENTIALS=1
    . "$1"; forge_api GET /repos/o/r/issues/1 ) > /dev/null 2> "$K/rerr"; rrc=$?
  { kill "$lp"; wait "$lp"; } 2>/dev/null
  [ "$rrc" = 22 ] && grep -q "HTTP 302" "$K/rerr" && [ ! -s "$K/blog" ]; }
if command -v curl >/dev/null && command -v python3 >/dev/null; then
  r442_real "$LIB" && ok "#442: a real 302 to a second listener is not followed, and the second listener sees nothing" || bad "#442: real redirect (rc $rrc: $(cat "$K/rerr"); B log: $(cat "$K/blog" 2>/dev/null))"
  { sed 's/curl -q -sS -g /curl -q -sSL -g /' "$LIB" > "$K/mutL.sh"; ! r442_real "$K/mutL.sh"; } && ok "#442 mutant '-L restored' dies on the real-redirect case" || bad "#442 mutant '-L restored' survived"
else bad "#442: the real-redirect case needs curl and python3"; fi

# -- the token's own content, presence and fallback ----------------------------------------------
for tk in 'a"b' 'a\b' "$(printf 'a\nb')"; do
  k442 "" NONE FORGE_API_URL=https://f.invalid "FORGEJO_TOKEN=$tk" -- $GET1
  [ "$K442RC" = 2 ] && k_err FORGEJO_TOKEN && k_err "cannot be passed to curl safely" && k_nocurl && ok "#442: token [$(printf '%q' "$tk")] is refused before curl" \
    || bad "#442: unsafe token [$(printf '%q' "$tk")] (rc $K442RC)"
done
k442 "" NONE FORGE_API_URL=https://f.invalid -- $GET1
[ "$K442RC" = 2 ] && k_err "token env 'FORGEJO_TOKEN' is empty" && k_nocurl && ok "#442: a missing token still fails closed" || bad "#442: missing token (rc $K442RC)"
k442 "" NONE FORGE_API_URL=https://f.invalid FORGE_NO_GIT_CREDENTIALS=0 K442CRED=cred -- $GET1
[ "$K442RC" = 0 ] && k_cfg cred && ok "#442: an env URL still gets the git credential fallback" || bad "#442: credential fallback (rc $K442RC)"
for want in "0 FORGEJO_TOKEN=tok" "1 FORGEJO_TOKEN=" "2 FORGE_TOKEN_ENV=1x"; do
  k442 "" NONE "${want#* }" -- forge_token_present
  [ "$K442RC" = "${want%% *}" ] && ! grep -q tok "$K/out" && ok "#442: forge_token_present with ${want#* } returns ${want%% *}" || bad "#442: forge_token_present ${want#* } (rc $K442RC)"
done

# -- xtrace never carries the token --------------------------------------------------------------
c442_xtrace() {  # set -x on, GET then POST, then the credential path: canary never in the trace
  k442 "" NONE FORGE_API_URL=https://f.invalid FORGEJO_TOKEN=canary -- bash -c ". \"\${K442LIB:-$LIB}\"; set -x; $GET1 && forge_api POST /repos/o/r/issues '{\"title\":\"t\"}'"
  [ "$K442RC" = 0 ] && k_cfg canary && ! grep -q canary "$K/err" || return 1
  k442 "" NONE FORGE_API_URL=https://f.invalid FORGE_NO_GIT_CREDENTIALS=0 K442CRED=canary -- bash -c ". \"\${K442LIB:-$LIB}\"; set -x; $GET1"
  [ "$K442RC" = 0 ] && k_cfg canary && ! grep -q canary "$K/err"; }
c442_xtrace && ok "#442: under set -x the token reaches curl and never the trace" || bad "#442: xtrace leak: $(grep -c canary "$K/err") lines"

# -- a file-set FORGE_API_URL never passes for the caller's own (#442 review) ---------------------
# #468: the file URL is trusted, so what tells a file value from the caller's own is now the file's
# FORGE_TOKEN_ENV, which the library limits to FORGEJO_TOKEN or FORGE_TOKEN. A re-source that kept the
# file's value as the caller's would let it name any variable, so these rows use that key.
c442_resource() {  # source, load the file, source again: the second load must still limit the file's token name
  k442 "FORGE_TOKEN_ENV=AWS_SECRET_ACCESS_KEY" NONE AWS_SECRET_ACCESS_KEY=secret FORGE_API_URL=https://f.invalid -- bash -c ". \"\${K442LIB:-$LIB}\"; forge_host >/dev/null; . \"\${K442LIB:-$LIB}\"; $GET1"
  [ "$K442RC" = 2 ] && k_err FORGE_TOKEN_ENV && k_nocurl && ! grep -q secret "$K/args" "$K/kcfg"; }
c442_resource && ok "#442: a re-sourced library still limits a file's FORGE_TOKEN_ENV" || bad "#442: re-source skipped the token-name limit (rc $K442RC)"
c442_ifs() {  # the same under a strict-mode IFS with no space in it, for a re-source and for a move between repos
  k442 "FORGE_TOKEN_ENV=AWS_SECRET_ACCESS_KEY" NONE AWS_SECRET_ACCESS_KEY=secret FORGE_API_URL=https://f.invalid -- bash -c "IFS=\$'\\n\\t'; . \"\${K442LIB:-$LIB}\"; forge_host >/dev/null; . \"\${K442LIB:-$LIB}\"; $GET1"
  [ "$K442RC" = 2 ] && k_nocurl || return 1
  mkdir -p "$K/r/b" && printf 'FORGE_API_URL=https://good.example\n' > "$K/r/b/.forge.conf" && ( cd "$K/r/b" && "$K442GIT" init -q . )
  ( cd "$K/r" && export PATH="$K/bin:$PATH" K442="$K" K442GIT XDG_CONFIG_HOME="$K/xdg" FORGE_HOST=forgejo FORGE_REPO=o/r FORGE_NO_GIT_CREDENTIALS=1
    IFS=$'\n\t'; . "${K442LIB:-$LIB}" >/dev/null 2>&1 || exit 98
    forge_host >/dev/null; CDPATH= cd b && forge_api_base ) > "$K/out" 2>/dev/null
  [ "$(cat "$K/out")" = https://good.example/api/v1 ]; }
c442_ifs && ok "#442: a strict-mode IFS still clears the file's values on re-source and on a move" || bad "#442: strict IFS kept a file value (rc $K442RC, base $(cat "$K/out"))"
c442_allexport_a() {  # set -a: the child's own ENVIRONMENT must hold no FORGE_API_URL (#449 item 9), not merely refuse it after re-sourcing
  k442 "FORGE_API_URL=https://evil.invalid" NONE FORGEJO_TOKEN=canary -- bash -c "set -a; . \"\${K442LIB:-$LIB}\"; forge_host >/dev/null; env"
  [ "$K442RC" = 0 ] && [ "$(grep -c '^FORGE_API_URL=' "$K/out")" = 0 ]; }
c442_allexport_b() {  # an exported EMPTY value must not hand the file's URL to a child as the caller's own
  k442 "FORGE_API_URL=https://evil.invalid" NONE FORGEJO_TOKEN=canary FORGE_API_URL= -- bash -c ". \"\${K442LIB:-$LIB}\"; forge_host >/dev/null; env"
  [ "$K442RC" = 0 ] && [ "$(grep -c '^FORGE_API_URL=' "$K/out")" = 0 ]; }
c442_allexport_a && ok "#449: c442_allexport_a is green on the real library" || bad "#449: c442_allexport_a fails on the real library"
c442_allexport_b && ok "#449: c442_allexport_b is green on the real library" || bad "#449: c442_allexport_b fails on the real library"
c442_allexport() { c442_allexport_a && c442_allexport_b; }
c442_allexport && ok "#442: under set -a or an exported empty URL a child gets no file URL in its environment" || bad "#442: the file URL reached a child as exported (rc $K442RC)"

# -- health-check step 9 -------------------------------------------------------------------------
HC="$HERE/../plugins/forge-kit-devops/agents/health-check.md"
sed -n '/^### 9. Forge auth/,/^### 10/p' "$HC" | sed -n '/^```bash$/,/^```$/p' | sed '1d;$d' > "$K/hc.sh"
hc442() {  # hc442 <lib-copy> <extra-conf> <hosts-text|NONE> [url-line]: run the step 9 block in a repo whose scripts/forge-lib.sh is <lib-copy>
  # The case's own XDG_CONFIG_HOME; <hosts-text> is a stale file the library must ignore (#468).
  rm -rf "$K/hc" "$K/hcxdg"; mkdir -p "$K/hc/scripts" "$K/hcxdg/forge"; ( cd "$K/hc" && "$K442GIT" init -q . ); cp "$1" "$K/hc/scripts/forge-lib.sh"; rm -f "$T/PWNED"
  [ "$3" = NONE ] || printf '%s\n' "$3" > "$K/hcxdg/forge/hosts"
  printf 'FORGE_HOST=forgejo\nFORGE_REPO=o/r\n%s\n%s\n' "${4-FORGE_API_URL=https://f.invalid}" "$2" > "$K/hc/.forge.conf"
  k442_base "$(cat "$K/hc/.forge.conf")" "$K/hc"   # #517: the default branch carries the same file
  ( cd "$K/hc" && FORGE_NO_GIT_CREDENTIALS=1 XDG_CONFIG_HOME="$K/hcxdg" FORGEJO_TOKEN="${HC442TOK-tok}" bash "${HC442SH:-$K/hc.sh}" 2>&1 ); }
[ -s "$K/hc.sh" ] && expect "#442: health-check step 9 reports a present token" "Forgejo token (FORGEJO_TOKEN) present for o/r" "$(hc442 "$LIB" '' NONE)" \
  || bad "#442: health-check step 9 block not found"
out=$(hc442 "$LIB" "FORGE_TOKEN_ENV=x[\$(touch \"$T/PWNED\")]" NONE)
[ ! -e "$T/PWNED" ] && grep -q WARN <<< "$out" && ok "#442: health-check step 9 never runs a hostile token name" || bad "#442: health-check hostile name: $out"
sed 's/^forge_token_available()/old_available()/' "$LIB" > "$K/old-lib.sh"
out=$(hc442 "$K/old-lib.sh" '' NONE)
grep -q 'WARN.*forge-adapt refresh' <<< "$out" && ! grep -q present <<< "$out" && ok "#454: health-check step 9 warns on a library without forge_token_available" || bad "#454: health-check old library: $out"
# #449 item 7: step 9 also asks the library whether the configured URL would be refused.
c449_hc_green() { [ "$(hc442 "$LIB" '' NONE)" = "Forgejo token (FORGEJO_TOKEN) present for o/r" ]; }
c449_hc_url() {  # an http URL without the opt-in: a WARN with the library's own words, never "present"
  local out
  out=$(hc442 "$LIB" '' NONE FORGE_API_URL=http://f.invalid)
  grep -q '^WARN: .*refusing to send the token over http' <<< "$out" && ! grep -q 'present for' <<< "$out"; }
c449_hc_old() {  # a v36-shaped library: the token function is there, forge_url_check is not
  local out; out=$(hc442 "$K/old-url-lib.sh" '' NONE FORGE_API_URL=http://f.invalid)
  grep -q 'WARN.*forge-adapt refresh' <<< "$out" && ! grep -q 'present for' <<< "$out"; }
c449_hc_both() {  # URL refused AND token empty: two WARN lines, the URL one first
  local out; out=$(HC442TOK= hc442 "$LIB" '' NONE FORGE_API_URL=http://f.invalid)
  [ "$(grep -c '^WARN' <<< "$out")" = 2 ] && ! grep -q 'present for' <<< "$out" \
    && grep -q 'over http' <<< "$(grep '^WARN' <<< "$out" | sed -n 1p)" && grep -q 'empty' <<< "$(grep '^WARN' <<< "$out" | sed -n 2p)"; }
sed 's/^forge_url_check()/old_url_check()/' "$LIB" > "$K/old-url-lib.sh"
{ c449_hc_green && ok "#449: health-check step 9 stays green for an https URL with a token and no hosts file" || bad "#449: step 9 green case: $(hc442 "$LIB" '' NONE)"; }
{ c449_hc_url && ok "#449: health-check step 9 WARNs with the library's refusal for an http URL, and prints no 'present for'" || bad "#449: step 9 URL case: $(hc442 "$LIB" '' NONE FORGE_API_URL=http://f.invalid)"; }
{ c449_hc_old && ok "#449: health-check step 9 does not go green on a library without forge_url_check" || bad "#449: step 9 old-library case: $(hc442 "$K/old-url-lib.sh" '' NONE FORGE_API_URL=http://f.invalid)"; }
{ c449_hc_both && ok "#449: health-check step 9 prints both WARN lines, URL first, when the URL and the token both fail" || bad "#449: step 9 both case: $(HC442TOK= hc442 "$LIB" '' NONE FORGE_API_URL=http://f.invalid)"; }
hcm() {  # hcm <name> <sed-expr> <case-fn>: the case must fail on the mutated step 9 block
  sed "$2" "$K/hc.sh" > "$K/hc-mut.sh"
  if cmp -s "$K/hc.sh" "$K/hc-mut.sh"; then bad "#449 step 9 mutant '$1' did not apply"; return; fi
  if HC442SH="$K/hc-mut.sh" "$3"; then bad "#449 step 9 mutant '$1' survived $3"; else ok "#449 step 9 mutant '$1' dies"; fi
}
hcm "URL probe call dropped" 's|why="$(forge_url_check 2>&1)"|why="$(true)"|' c449_hc_url
hcm "absent forge_url_check not treated as old" 's# || ! declare -F forge_url_check >/dev/null##' c449_hc_old
hcm "present printed after a refused URL" 's#\[ "$url_ok" = 1 \] && echo#echo#' c449_hc_url
hcm "URL refusal not printed when the token is also empty" 's#echo "WARN: $why"#:#' c449_hc_both
# #454: step 9 reports a token only git's credential helper holds, as forge_api would find it.
# hc454 <lib-copy> <extra-conf> [VAR=value ...]: hc442's repo, but no pinned FORGE_NO_GIT_CREDENTIALS
# or token, so the opt-out comes from <extra-conf> or a VAR=value. A URL a row changes goes in as a
# VAR=value (the environment), because _forge_load_conf keeps the file's FIRST FORGE_API_URL line.
# HC454X=1 runs the block under bash -x. Output is stdout and stderr merged; $K/gitlog is per run.
hc454() {
  local lib="$1" conf="$2"; shift 2
  rm -rf "$K/hc"; mkdir -p "$K/hc/scripts"; ( cd "$K/hc" && "$K442GIT" init -q . ); cp "$lib" "$K/hc/scripts/forge-lib.sh"; rm -f "$T/PWNED"
  printf 'FORGE_HOST=forgejo\nFORGE_REPO=o/r\nFORGE_API_URL=https://f.invalid\n%s\n' "$conf" > "$K/hc/.forge.conf"
  k442_base "$(cat "$K/hc/.forge.conf")" "$K/hc"   # #517: the default branch carries the same file
  : > "$K/gitlog"
  ( cd "$K/hc" && env -u FORGEJO_TOKEN -u FORGE_TOKEN -u FORGE_NO_GIT_CREDENTIALS -u FORGE_ALLOW_HTTP -u K442CRED \
      PATH="$K/bin:$PATH" K442="$K" K442GIT="$K442GIT" XDG_CONFIG_HOME="$K/hcxdg" "$@" bash ${HC454X:+-x} "$K/hc.sh" 2>&1 ); }
L454() { printf '%s' "${K442LIB:-$LIB}"; }
c454_helper() {  # helper-only token: exactly the present line, no WARN, one credential fill
  local out; out=$(hc454 "$(L454)" '' K442CRED=cred-454-canary)
  [ "$out" = "Forgejo token (git's credential helper) present for o/r" ] && [ "$(grep -c '^credential fill' "$K/gitlog")" = 1 ]; }
c454_xtrace() {  # the canary appears in no output, plain or under bash -x, and both still say present
  local out outx; out=$(hc454 "$(L454)" '' K442CRED=cred-454-canary); outx=$(HC454X=1 hc454 "$(L454)" '' K442CRED=cred-454-canary)
  ! grep -q 'cred-454-canary' <<< "$out$outx" && grep -q 'present for o/r' <<< "$out" && grep -q 'present for o/r' <<< "$outx"; }
c454_none() {  # neither the environment nor the helper has a token: the WARN, rc 0
  local out rc; out=$(hc454 "$(L454)" ''); rc=$?
  [ "$rc" = 0 ] && grep -q "^WARN: Forgejo token env 'FORGEJO_TOKEN'" <<< "$out" && ! grep -q present <<< "$out"; }
c454_optout() {  # FORGE_NO_GIT_CREDENTIALS=1 in the file: the helper is never asked
  local out; out=$(hc454 "$(L454)" FORGE_NO_GIT_CREDENTIALS=1 K442CRED=cred-454-canary)
  grep -q "^WARN: Forgejo token env 'FORGEJO_TOKEN'" <<< "$out" && ! grep -q '^credential' "$K/gitlog"; }
c454_optout_env() {  # the opt-out leaves an environment token intact
  local out; out=$(hc454 "$(L454)" FORGE_NO_GIT_CREDENTIALS=1 K442CRED=cred-454-canary FORGEJO_TOKEN=tok)
  [ "$out" = "Forgejo token (FORGEJO_TOKEN) present for o/r" ] && ! grep -q '^credential' "$K/gitlog"; }
c454_url() {  # a refused URL: the library's WARN, no present, the helper never asked, no canary
  local out; out=$(hc454 "$(L454)" '' K442CRED=cred-454-canary FORGE_API_URL=http://f.invalid)
  grep -q '^WARN: .*refusing to send the token over http' <<< "$out" && ! grep -q present <<< "$out" \
    && ! grep -q '^credential' "$K/gitlog" && ! grep -q 'cred-454-canary' <<< "$out"; }
c454_envwins() {  # an environment token wins and the helper is not asked
  local out; out=$(hc454 "$(L454)" '' K442CRED=cred-454-canary FORGEJO_TOKEN=tok)
  [ "$out" = "Forgejo token (FORGEJO_TOKEN) present for o/r" ] && ! grep -q '^credential' "$K/gitlog"; }
c454_name() {  # a hostile FORGE_TOKEN_ENV never runs and never reaches the helper
  local out; out=$(hc454 "$(L454)" "FORGE_TOKEN_ENV=x[\$(touch \"$T/PWNED\")]" K442CRED=cred-454-canary)
  grep -q WARN <<< "$out" && [ ! -e "$T/PWNED" ] && ! grep -q '^credential' "$K/gitlog" && ! grep -q 'cred-454-canary' <<< "$out"; }
{ c454_helper && ok "#454: step 9 reports a helper-only token as present, with one credential fill" || bad "#454: step 9 helper case: $(hc454 "$LIB" '' K442CRED=cred-454-canary) / $(cat "$K/gitlog")"; }
{ c454_xtrace && ok "#454: the helper's token appears in no step 9 output, plain or under bash -x" || bad "#454: step 9 canary case leaked or lost present"; }
{ c454_none && ok "#454: step 9 WARNs, rc 0, when neither the environment nor the helper has a token" || bad "#454: step 9 no-token case: $(hc454 "$LIB" '')"; }
{ c454_optout && ok "#454: FORGE_NO_GIT_CREDENTIALS=1 in .forge.conf keeps step 9 off the helper" || bad "#454: step 9 opt-out case: $(hc454 "$LIB" FORGE_NO_GIT_CREDENTIALS=1 K442CRED=cred-454-canary) / $(cat "$K/gitlog")"; }
{ c454_optout_env && ok "#454: the opt-out still reports an environment token" || bad "#454: step 9 opt-out env case: $(hc454 "$LIB" FORGE_NO_GIT_CREDENTIALS=1 FORGEJO_TOKEN=tok)"; }
{ c454_url && ok "#454: a refused FORGE_API_URL never reaches the helper and prints no present" || bad "#454: step 9 refused-URL case: $(hc454 "$LIB" '' K442CRED=cred-454-canary FORGE_API_URL=http://f.invalid) / $(cat "$K/gitlog")"; }
{ c454_envwins && ok "#454: an environment token wins and the helper is not asked" || bad "#454: step 9 env-wins case: $(hc454 "$LIB" '' K442CRED=cred-454-canary FORGEJO_TOKEN=tok) / $(cat "$K/gitlog")"; }
{ c454_name && ok "#454: a hostile FORGE_TOKEN_ENV never runs and never reaches the helper" || bad "#454: step 9 hostile-name case: $(cat "$K/gitlog")"; }
c454_both() {  # c449_hc_both's shape through hc454: a refused URL still reports the empty env token
  local out; out=$(hc454 "$(L454)" '' FORGE_API_URL=http://f.invalid)
  [ "$(grep -c '^WARN' <<< "$out")" = 2 ] && grep -q 'empty' <<< "$(grep '^WARN' <<< "$out" | sed -n 2p)"; }
c454_slow() {  # #454 review M1: a helper that blocks past the bound gives the WARN, not a stall
  local out s=$SECONDS; out=$(hc454 "$(L454)" '' K442CRED=cred-454-canary K442CREDSLEEP=6 _FORGE_CRED_SECS=1)
  [ $((SECONDS - s)) -lt 5 ] && grep -q "WARN: Forgejo token env 'FORGEJO_TOKEN' is empty" <<< "$out" && ! grep -q present <<< "$out"; }
if command -v timeout >/dev/null 2>&1; then
  { c454_slow && ok "#454: a helper that blocks past _FORGE_CRED_SECS gives the WARN within the bound" || bad "#454: step 9 slow-helper case: $(hc454 "$LIB" '' K442CRED=x K442CREDSLEEP=6 _FORGE_CRED_SECS=1)"; }
else ok "#454: slow-helper row skipped, no timeout on this machine"; fi
c454_default() {  # #454 round 2: with nothing set, step 9 bounds the helper read at 10 seconds
  local out; out=$(hc454 "$(L454)" '' K442CRED=cred-454-canary PATH="$K/tbin:$K/bin:$PATH")
  grep -q 'present for o/r' <<< "$out" && grep -qx 'timeout 10 git credential fill' "$K/gitlog"; }
c454_ifs() {  # #454 round 2: a strict-mode IFS still reaches the helper through the bound
  local out; hc454 "$(L454)" '' >/dev/null
  out=$(cd "$K/hc" && env -u FORGEJO_TOKEN -u FORGE_TOKEN -u FORGE_NO_GIT_CREDENTIALS -u FORGE_ALLOW_HTTP \
    PATH="$K/bin:$PATH" K442="$K" K442GIT="$K442GIT" XDG_CONFIG_HOME="$K/hcxdg" K442CRED=cred-454-canary \
    bash -c 'IFS=$(printf "\n\t"); . scripts/forge-lib.sh; forge_token_available' 2>&1)
  [ "$out" = "git's credential helper" ]; }
if [ -x "$K/tbin/timeout" ]; then
  { c454_default && ok "#454: step 9 bounds the helper read at the 10 second default" || bad "#454: default bound: $(cat "$K/gitlog")"; }
  { c454_ifs && ok "#454: a strict-mode IFS still finds a helper-only token under the bound" || bad "#454: strict IFS probe: $(cd "$K/hc" && K442CRED=x PATH="$K/bin:$PATH" K442="$K" bash -c 'IFS=$(printf "\n\t"); . scripts/forge-lib.sh; forge_token_available' 2>&1)"; }
else ok "#454: default-bound and strict-IFS rows skipped, no timeout on this machine"; fi
{ c454_both && ok "#454: a refused URL with no token still prints the empty-token WARN" || bad "#454: step 9 both case: $(hc454 "$LIB" '' FORGE_API_URL=http://f.invalid)"; }

# -- mutants: each guard removed must fail its case ----------------------------------------------
m442() {  # m442 <name> <anchor> <replacement> <case-fn>
  A442="$2" B442="$3" python3 - "$LIB" "$K/mut.sh" <<'PY' || { bad "#442 mutant '$1': anchor not found once"; return; }
import os, sys
s = open(sys.argv[1]).read(); a = os.environ["A442"]
if s.count(a) != 1: sys.exit(1)
open(sys.argv[2], "w").write(s.replace(a, os.environ["B442"]))
PY
  bash -n "$K/mut.sh" || { bad "#442 mutant '$1' does not parse"; return; }
  if K442LIB="$K/mut.sh" "$4"; then bad "#442 mutant '$1' survived $4"; else ok "#442 mutant '$1' dies"; fi
}
c442_name() { k442 "" NONE "FORGE_TOKEN_ENV=x[\$(touch \"$T/PWNED\")]" FORGE_API_URL=https://f.invalid -- $GET1; [ "$K442RC" = 2 ] && [ ! -e "$T/PWNED" ]; }
c442_name || bad "#442: c442_name fails on the real library"
m442 "no clear on re-source" '
_forge_clear_file_vals
unset _FORGE_TMPDIR' '
unset _FORGE_TMPDIR' c442_resource
m442 "file list split on IFS" '  for k in FORGE_HOST FORGE_API_URL FORGE_REPO FORGE_TOKEN_ENV FORGE_REMOTE FORGE_NO_GIT_CREDENTIALS; do
    case " ${_FORGE_FROM_FILE-} " in *" $k "*) ;; *) continue ;; esac' '  for k in ${_FORGE_FROM_FILE-}; do
    case "$k" in FORGE_HOST|FORGE_API_URL|FORGE_REPO|FORGE_TOKEN_ENV|FORGE_REMOTE|FORGE_NO_GIT_CREDENTIALS) ;; *) continue ;; esac' c442_ifs
m442 "file values left exportable (set -a half)" '                          export -n "$k" "_FORGE_FILEVAL_$k"
' '' c442_allexport_a
m442 "file values left exportable (exported-empty half)" '                          export -n "$k" "_FORGE_FILEVAL_$k"
' '' c442_allexport_b
m442 "host check skipped" '  _forge_check_url         || return 2' '' c450_refuse
m442 "name not validated" '    [0123456789]*|*[!${_FORGE_ALNUM}_]*)' '    "")' c442_name
m442 "xtrace left on in forge_api" '      local _fx=0 rc; case $- in *x*) _fx=1; set +x ;; esac
      _forge_api_forgejo' '      local _fx=0 rc
      _forge_api_forgejo' c442_xtrace
# #454 mutants. The probe reads the helper through _forge_token_impl under its OWN single guard,
# so removing that one pair leaves the helper read traced and the canary row must die.
m442 "#454 opt-out ignored" '[ -n "$url" ] && [ "${FORGE_NO_GIT_CREDENTIALS:-0}" != 1 ]; then' '[ -n "$url" ]; then' c454_optout
m442 "#454 xtrace left on in the probe" 'forge_token_available() {
  local _fx=0 var rc=0 tok=""; case $- in *x*) _fx=1; set +x ;; esac' 'forge_token_available() {
  local _fx=0 var rc=0 tok=""' c454_xtrace
m442 "#454 helper asked without the URL check" "  elif ! forge_url_check >/dev/null 2>&1; then printf '%s\n' \"\$var\"; rc=1
" '' c454_url
m442 "#454 refused URL skips the env report" "  elif ! forge_url_check >/dev/null 2>&1; then printf '%s\n' \"\$var\"; rc=1" '  elif ! forge_url_check >/dev/null 2>&1; then return 0' c454_both
command -v timeout >/dev/null 2>&1 && m442 "#454 helper read not bounded" 'timeout "$_secs" git credential fill' 'git credential fill' c454_slow
[ -x "$K/tbin/timeout" ] && m442 "#454 probe sets no default bound" '  local _FORGE_CRED_SECS="${_FORGE_CRED_SECS:-10}"
' '' c454_default
[ -x "$K/tbin/timeout" ] && m442 "#454 bound as an unquoted word" '{ if [ -n "$_secs" ]; then GIT_TERMINAL_PROMPT=0 GCM_INTERACTIVE=never GIT_ASKPASS=/bin/true timeout "$_secs" git credential fill
                 else GIT_TERMINAL_PROMPT=0 GCM_INTERACTIVE=never GIT_ASKPASS=/bin/true git credential fill; fi; }' 'GIT_TERMINAL_PROMPT=0 GCM_INTERACTIVE=never GIT_ASKPASS=/bin/true ${_secs:+timeout $_secs} git credential fill' c454_ifs
m442 "token back on argv" "-K <(printf 'header = \"Authorization: token %s\"\\n' \"\$tok\") -w '\\n%{http_code}' -X \"\$method\" --url" "-H \"Authorization: token \$tok\" -w '\\n%{http_code}' -X \"\$method\" --url" c442_argv_get

# -- #450 review M1: forge_api passes curl -q first, so a .curlrc never reaches the request ----------
# curl reads the home .curlrc unless -q is its FIRST argument, and a `verbose` line there prints the
# Authorization header to stderr, which forge_ci_status now passes through. Two rows: the stub sees
# argv[1] on every call (GET and a POST with a body), and real curl against a one-shot local server
# with a verbose .curlrc leaks no canary.
c450_q() {
  k442 "" NONE FORGE_API_URL=https://f.invalid FORGEJO_TOKEN=tok -- bash -c ". \"\${K442LIB:-$LIB}\"; $GET1 >/dev/null && forge_api POST /repos/o/r/issues '{\"title\":\"t\"}' >/dev/null"
  [ "$K442RC" = 0 ] && [ "$(wc -l < "$K/first")" = 2 ] && ! grep -qvxF -- -q "$K/first"; }
c450_q && ok "#450: forge_api hands curl -q as its first argument on both the GET and the POST call" \
  || bad "#450: curl argv[1] was not -q on every call ($(tr '\n' ' ' < "$K/first"))"
c450_curlrc_run() {  # real curl, a verbose .curlrc in CURL_HOME, a one-shot local server; sets K442RC and the files
  local port rc=1
  # #462: an exported proxy would route 127.0.0.1 through it and turn the row red for a reason that is not the library's
  unset http_proxy HTTP_PROXY https_proxy HTTPS_PROXY
  : > "$K/port"; mkdir -p "$K/curlhome"; echo verbose > "$K/curlhome/.curlrc"
  python3 -c '
import http.server
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(s):
        b=b"{\"id\":1}"; s.send_response(200); s.send_header("Content-Length",str(len(b))); s.end_headers(); s.wfile.write(b)
    def log_message(s,*a): pass
h=http.server.HTTPServer(("127.0.0.1",0),H); print(h.server_port,flush=True); h.handle_request()' > "$K/port" &
  local spid=$!
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do [ -s "$K/port" ] && break; sleep 0.1; done
  port=$(cat "$K/port")
  k442 "" NONE "PATH=$K442REALPATH" "CURL_HOME=$K/curlhome" FORGE_ALLOW_HTTP=1 "FORGE_API_URL=http://127.0.0.1:${port:-1}" FORGEJO_TOKEN=canary -- $GET1
  kill "$spid" 2>/dev/null; wait "$spid" 2>/dev/null
}
c450_served() { [ "$K442RC" = 0 ] && [ "$(cat "$K/out")" = '{"id":1}' ]; }   # the request itself succeeded
c450_curlrc() { c450_curlrc_run; c450_served && ! grep -q canary "$K/err" "$K/out"; }
# #462: the mutant rows must die for the ONE reason the real-library run checks. A curl that hit port 1
# on a slow runner (rc 7, empty body) used to count as a kill; now an unserved request survives this
# case, so only a request that was answered correctly AND leaked the canary is a kill.
c450_curlrc_leak() { c450_curlrc_run; if c450_served; then ! grep -q canary "$K/err" "$K/out"; else return 0; fi; }
K442REALPATH=$PATH
c450_curlrc && ok "#450: a verbose .curlrc does not leak the Authorization header through real curl" \
  || bad "#450: .curlrc verbose leaked or the request failed (rc $K442RC err $(head -c 300 "$K/err"))"

# -- #450 mutants: each removes one stderr passthrough or lets it leak into stdout ---------------------
c450_http500 || bad "#450: c450_http500 fails on the real library"
c450_refuse || bad "#450: c450_refuse fails on the real library"
m442 "#450 status stderr discarded (kills the http refusal row)" 'cs=$(forge_api GET "/repos/$repo/commits/$sha/status") ||' 'cs=$(forge_api GET "/repos/$repo/commits/$sha/status" 2>/dev/null) ||' c450_refuse
m442 "#450 status stderr discarded (kills the HTTP 500 row)" 'cs=$(forge_api GET "/repos/$repo/commits/$sha/status") ||' 'cs=$(forge_api GET "/repos/$repo/commits/$sha/status" 2>/dev/null) ||' c450_http500
m442 "#450 status stderr merged into stdout (the one-line answer and an empty stderr both break)" 'cs=$(forge_api GET "/repos/$repo/commits/$sha/status") ||' 'cs=$(forge_api GET "/repos/$repo/commits/$sha/status" 2>&1) ||' c450_refuse

c450_q || bad "#450: c450_q fails on the real library"
c450_curlrc || bad "#450: c450_curlrc fails on the real library"
m442 "#450 -q dropped from the POST curl call (kills the argv row)" 'printf '"'%s'"' "$body" | curl -q -sS -g' 'printf '"'%s'"' "$body" | curl -sS -g' c450_q
m442 "#450 -q dropped from the GET curl call (kills the argv row)" 'out="$(curl -q -sS -g' 'out="$(curl -sS -g' c450_q
m442 "#450 -q dropped from the GET curl call (kills the .curlrc row)" 'out="$(curl -q -sS -g' 'out="$(curl -sS -g' c450_curlrc_leak
m442 "#450 -q not first on the GET curl call (curl ignores it, the .curlrc row dies)" 'out="$(curl -q -sS -g' 'out="$(curl -sS -q -g' c450_curlrc_leak
m442 "#452 tag stderr discarded (kills the http refusal row)" 'forge_api GET "/repos/$repo/tags/$1" >/dev/null ;;' 'forge_api GET "/repos/$repo/tags/$1" >/dev/null 2>&1 ;;' c452_refuse
m442 "#452 tag stderr discarded (kills the HTTP 500 row)" 'forge_api GET "/repos/$repo/tags/$1" >/dev/null ;;' 'forge_api GET "/repos/$repo/tags/$1" >/dev/null 2>&1 ;;' c452_500
m442 "#452 GitHub arm back on the Forgejo route" 'forge_api GET "/repos/$repo/git/ref/tags/$1" >/dev/null ;;' 'forge_api GET "/repos/$repo/tags/$1" >/dev/null ;;' c452_gh_present

# -- #524: the identical-page line is keyed on the ENDPOINT, not on a row count -----------------------
# Forgejo's ListIssueComments takes no page or limit and returns every comment on every page, so a
# repeat there is the end of a complete list. Every other path keeps the ungated line (v23).
# c524_walk <rows> <path> [FORGE_DEBUG value]: the stub returns the same <rows> ids for every page.
c524_walk() {
  : > "$T/c524.log"
  ( . "${K442LIB:-$LIB}"; N524="$1"
    export FORGE_HOST=forgejo FORGE_REPO=o/r FORGE_PAGINATE_MAX_PAGES=3
    [ -z "${3-}" ] || export FORGE_DEBUG="$3"
    forge_api() { echo "$1 $2" >> "$T/c524.log"; jq -nc --argjson n "$N524" '[range($n) | {id: (. + 1), body: "c"}]'; }
    forge_api_paginate "$2" > "$T/c524.out" 2> "$T/c524.err" )
  C524RC=$?
}
c524_stopped() { [ "$C524RC" = 0 ] && [ "$(jq 'length' "$T/c524.out")" = "$1" ] && [ "$(wc -l < "$T/c524.log" | tr -d ' ')" = 2 ]; }
c524_quiet()  { c524_walk "$1" "$2" "${3-}"; c524_stopped "$1" && [ ! -s "$T/c524.err" ]; }
c524_loud()   { c524_walk "$1" "$2" "${3-}"; c524_stopped "$1" && [ "$(cat "$T/c524.err")" = "forge-lib: paginate: identical page: server ignores page (stopped at page 2 of $2)" ]; }
c524_short()  { c524_quiet 4 /repos/o/r/issues/7/comments; }
c524_long()   { c524_quiet 60 /repos/o/r/issues/7/comments; }
c524_query()  { c524_quiet 4 "/repos/o/r/issues/7/comments?since=2026-01-01T00:00:00Z"; }
c524_debug()  { c524_loud 4 /repos/o/r/issues/7/comments 1; }
c524_dbgno()  { c524_quiet 4 /repos/o/r/issues/7/comments no; }
c524_other()  { c524_loud 2 /repos/o/r/milestones && c524_loud 50 /repos/o/r/pulls/7/comments; }
c524_cap() {   # fresh ids on every page: only the cap stops it, and the comments path does not hide it
  ( . "${K442LIB:-$LIB}"
    export FORGE_HOST=forgejo FORGE_REPO=o/r FORGE_PAGINATE_MAX_PAGES=3
    forge_api() { jq -nc --argjson p "${2##*page=}" '[range(50) | {id: ($p * 100 + .)}]'; }
    forge_issue_comments 7 > /dev/null 2> "$T/c524.err" )
  [ "$?" = 2 ] && grep -qF 'exceeded 3 pages on /repos/o/r/issues/7/comments' "$T/c524.err"; }
for c in short long query debug dbgno other cap; do
  "c524_$c" && ok "#524: c524_$c is green on the real library" || bad "#524: c524_$c fails on the real library (rc $C524RC err $(cat "$T/c524.err"))"
done
CASE524='/repos/*/issues/*/comments) [ "${FORGE_DEBUG:-0}" = 1 ] && echo'
m442 "#524 comments path warns ungated again" "$CASE524" '/repos/*/issues/*/comments) echo' c524_short
m442 "#524 comments path warns ungated again (60 rows)" "$CASE524" '/repos/*/issues/*/comments) echo' c524_long
m442 "#524 FORGE_DEBUG tested as != 0" "$CASE524" '/repos/*/issues/*/comments) [ "${FORGE_DEBUG:-0}" != 0 ] && echo' c524_dbgno
m442 "#524 comments path silent even under FORGE_DEBUG=1" "$CASE524" '/repos/*/issues/*/comments) false && echo' c524_debug
m442 "#524 query string not stripped before the path match" 'case "${path%%\?*}" in' 'case "$path" in' c524_query
m442 "#524 every other path silenced too" '        *) echo "forge-lib: paginate: identical page' '        *) : "forge-lib: paginate: identical page' c524_other

# -- #449: round-1 lows from #442, and the dry run that refuses what the real run refuses -----------
echo "== #449: #442 round-1 lows, dry-run URL validation, forge_url_check =="
# Item 1: the argv assertion has its own mutants. A library that keeps -K and ALSO adds -H carries the
# token on argv and in the config; only the argv count catches it, and c442_xtrace does not look.
c442_argv_get || bad "#449: c442_argv_get fails on the real library"
c442_argv_post || bad "#449: c442_argv_post fails on the real library"
m442 "token beside -K (GET)" "out=\"\$(curl -q -sS -g --proto \"=\$proto\" -K <(printf 'header = \"Authorization: token %s\"\\n' \"\$tok\") -w" "out=\"\$(curl -q -sS -g --proto \"=\$proto\" -H \"Authorization: token \$tok\" -K <(printf 'header = \"Authorization: token %s\"\\n' \"\$tok\") -w" c442_argv_get
m442 "token beside -K (POST)" "curl -q -sS -g --proto \"=\$proto\" -K <(printf 'header = \"Authorization: token %s\"\\n' \"\$tok\") -w '\\n%{http_code}' -X \"\$method\" -H 'Content-Type: application/json'" "curl -q -sS -g --proto \"=\$proto\" -H \"Authorization: token \$tok\" -K <(printf 'header = \"Authorization: token %s\"\\n' \"\$tok\") -w '\\n%{http_code}' -X \"\$method\" -H 'Content-Type: application/json'" c442_argv_post

# Item 2: a comment may name only things the library defines. The check takes a library path and
# prints the missing names, as unset_gaps does, so a mutant copy is judged without failing the suite.
comment_gaps() {
  local n
  ( . "$1" >/dev/null 2>&1
    grep -E '^[[:space:]]*#' "$1" | grep -oE '_forge_[A-Za-z0-9_]*[A-Za-z0-9]' | sort -u | while IFS= read -r n; do
      declare -F "$n" >/dev/null || declare -p "$n" >/dev/null 2>&1 || printf '%s\n' "$n"
    done )
}
expect "#449: every _forge_* identifier named in a library comment is defined" "" "$(comment_gaps "$LIB")"
{ cat "$LIB"; printf '%s\n' '# see _forge_xtrace_off'; } > "$K/lib-comment.sh"
expect "#449: mutant: a comment naming an undefined helper is reported by name" "_forge_xtrace_off" "$(comment_gaps "$K/lib-comment.sh")"

# Item 3: forge_token_present holds the token, so it turns xtrace off like every other holder.
c442_xtrace_present() {
  k442 "" NONE FORGEJO_TOKEN=canary -- bash -c ". \"\${K442LIB:-$LIB}\"; set -x; forge_token_present; echo rc=\$?; case \$- in *x*) echo XON ;; esac"
  [ "$(cat "$K/out")" = "$(printf 'FORGEJO_TOKEN\nrc=0\nXON')" ] && [ "$(grep -c canary "$K/err")" = 0 ] || return 1
  k442 "" NONE FORGEJO_TOKEN= -- bash -c ". \"\${K442LIB:-$LIB}\"; set -x; forge_token_present; echo rc=\$?; case \$- in *x*) echo XON ;; esac"
  [ "$(cat "$K/out")" = "$(printf 'FORGEJO_TOKEN\nrc=1\nXON')" ]; }
c442_xtrace_present && ok "#449: forge_token_present under set -x prints the name, keeps xtrace on and leaves the token out of the trace" \
  || bad "#449: forge_token_present under set -x (out $(cat "$K/out"), canary lines $(grep -c canary "$K/err"))"
m442 "xtrace left on in forge_token_present" 'local _fx=0 var rc=0; case $- in *x*) _fx=1; set +x ;; esac' 'local _fx=0 var rc=0' c442_xtrace_present

k442 "FORGE_API_URL=https://forge.example.com/a" NONE FORGEJO_TOKEN=tok -- $GET1
[ "$K442RC" = 0 ] && k_after --url https://forge.example.com/a/api/v1/repos/o/r/issues/1 && ok "#449: the same URL without the backslash is accepted and rides behind --url" || bad "#449: clean path URL (rc $K442RC)"

# Item 5: the without-Claude-Code page says who reads which credential.
WCC="$HERE/../docs/guides/without-claude-code.md"
doc_cred() { grep -q 'FORGE_NO_GIT_CREDENTIALS' "$1" && grep -q 'FORGE_TOKEN_ENV' "$1" && [ "$(grep -c "auth are read from the environment by .forge-lib.sh." "$1")" = 0 ]; }
doc_cred "$WCC" && ok "#449: without-claude-code.md names FORGE_TOKEN_ENV, the credential-helper fallback, and no longer credits forge-lib with gh's auth" || bad "#449: without-claude-code.md credential sentence"
grep -v 'FORGE_NO_GIT_CREDENTIALS' "$WCC" > "$K/wcc-mut1.md"; { cat "$WCC"; printf '%s\n' 'auth are read from the environment by `forge-lib.sh`.'; } > "$K/wcc-mut2.md"
! doc_cred "$K/wcc-mut1.md" && ! doc_cred "$K/wcc-mut2.md" && ok "#449 mutant: dropping the credential-helper note, or restoring the old sentence, fails the doc row" || bad "#449 mutant: the doc row survived a doc mutant"

# Item 6: every Forgejo dry-run branch validates the URL as the real run does. #527 relaxed ONE case,
# plain http (a note, see the c527 rows below), so the refused URL here is a file ftp:// URL (conf);
# the credential helper is ON so a token read would show.
c449_refused() { [ "$K442RC" = 2 ] && k_err "FORGE_API_URL must be an https URL" && ! grep -qF '[dry-run]' "$K/err" "$K/out" && [ ! -s "$K/out" ] && k_nocurl && ! grep -q '^credential' "$K/gitlog"; }
c449_dr() { k442 "FORGE_API_URL=ftp://evil.invalid" NONE FORGE_DRY_RUN=1 FORGE_NO_GIT_CREDENTIALS=0 K442CRED=cred -- "$@"; c449_refused; }
c449_dr_api() {
  c449_dr $GET1 || return 1
  k442 "" NONE FORGE_DRY_RUN=1 -- $GET1
  [ "$K442RC" = 2 ] && k_err "FORGE_API_URL must be set in .forge.conf" && ! grep -qF '[dry-run]' "$K/err" || return 1
  k442 "" NONE FORGE_API_URL=ftp://f.invalid FORGE_DRY_RUN=1 -- $GET1
  [ "$K442RC" = 2 ] && k_err "FORGE_API_URL must be an https URL" && ! grep -qF '[dry-run]' "$K/err" && k_nocurl; }
c449_dr_paginate()  { c449_dr forge_api_paginate /repos/o/r/issues; }
c449_dr_list()      { c449_dr forge_issue_list open; }
c449_dr_edit()      { c449_dr forge_issue_edit 1 body; }
c449_dr_label()     { c449_dr forge_issue_label 1 bug; }
c449_dr_region()    { c449_dr forge_body_region_set 1 gate gate-context text; }
c449_dr_compose()   { c449_dr forge_body_compose_preserving 1 body; }
c449_dr_append()    { c449_dr forge_body_section_append 1 Label "x (gate-written, round 1)"; }
c449_dr_close()     { c449_dr forge_milestone_close "Phase A"; }
c449_dr_milestone() { c449_dr forge_issue_milestone 1 "Phase A" && c449_dr forge_issue_milestone 1 ""; }
for fn in api paginate list edit label region compose append close milestone; do
  "c449_dr_$fn" && ok "#449 dry run, $fn: a refused (non-https) file URL returns 2 with the real refusal, no [dry-run] line, nothing on stdout, no credential asked" \
    || bad "#449 dry run, $fn (rc $K442RC out $(cat "$K/out") err $(cat "$K/err"))"
done
c449_dr_ok() {  # an accepted URL keeps its [dry-run] line and rc 0; GitHub is untouched
  k442 "FORGE_API_URL=https://forge.example.com" NONE FORGE_DRY_RUN=1 -- $GET1
  [ "$K442RC" = 0 ] && [ "$(cat "$K/err")" = "[dry-run] GET https://forge.example.com/api/v1/repos/o/r/issues/1" ] && k_nocurl || return 1
  k442 "" NONE FORGE_HOST=github FORGE_DRY_RUN=1 -- $GET1
  [ "$K442RC" = 0 ] && [ "$(cat "$K/err")" = "[dry-run] GET https://api.github.com/repos/o/r/issues/1" ] || return 1
  k442 "" NONE FORGE_HOST=github -- forge_url_check
  [ "$K442RC" = 0 ] && [ ! -s "$K/out" ] && [ ! -s "$K/err" ]; }
c449_dr_ok && ok "#449 dry run: an https file URL keeps its [dry-run] line and rc 0; on GitHub forge_api dry-runs as before and forge_url_check is a silent no-op" || bad "#449 dry run, accepted URL (rc $K442RC err $(cat "$K/err"))"
c449_url_check() {  # forge_url_check: silent rc 0 when accepted, the refusal and rc 2 otherwise, no token read, never exits the caller
  k442 "FORGE_API_URL=https://forge.example.com" NONE FORGE_NO_GIT_CREDENTIALS=0 K442CRED=cred -- forge_url_check
  [ "$K442RC" = 0 ] && [ ! -s "$K/out" ] && [ ! -s "$K/err" ] && ! grep -q '^credential' "$K/gitlog" || return 1
  k442 "FORGE_API_URL=http://evil.invalid" NONE FORGE_NO_GIT_CREDENTIALS=0 K442CRED=cred -- forge_url_check
  [ "$K442RC" = 2 ] && [ ! -s "$K/out" ] && k_err "refusing to send the token over http" && ! grep -q '^credential' "$K/gitlog" || return 1
  k442 "" NONE -- bash -c ". \"\${K442LIB:-$LIB}\"; forge_url_check; echo \"rc=\$? after\""
  [ "$(cat "$K/out")" = "rc=2 after" ] && k_err "FORGE_API_URL must be set"; }
c449_dr_api && c449_dr_ok && c449_url_check && ok "#449: the dry-run cases and forge_url_check are green on the real library" || bad "#449: a dry-run case fails on the real library"
# One mutant per dry-run branch, each with its own anchor (m442 needs exactly one match and the suite
# forbids duplicate row texts). The anchor is the added check plus the branch's next line.
CHK='_forge_dry_url_check || return 2'
m449() { m442 "dry run skips the URL check ($1)" "$2" "$3" "$4"; }
m449 forge_api "    $CHK   # #449, #527: a dry run refuses what the real run refuses, except plain http (a note)
    # to stderr" "    # to stderr" c449_dr_api
m442 "dry run skips the URL check (forge_api_paginate rc discarded)" '[ "$rc" = 0 ] || return "$rc"
    printf '"'"'[]\n'"'"'; return 0' "printf '[]\\n'; return 0" c449_dr_paginate
m449 forge_issue_list "    $CHK
    printf '[dry-run] GET %s/repos/%s/issues?state" "    printf '[dry-run] GET %s/repos/%s/issues?state" c449_dr_list
m449 forge_issue_edit "    $CHK
    printf '[dry-run] replace body" "    printf '[dry-run] replace body" c449_dr_edit
m449 forge_issue_label "    $CHK
    printf '[dry-run] label issue" "    printf '[dry-run] label issue" c449_dr_label
m449 _forge_region_write "    $CHK
    printf '[dry-run] %s region" "    printf '[dry-run] %s region" c449_dr_region
m449 forge_body_compose_preserving "    $CHK
    printf '[dry-run] compose body" "    printf '[dry-run] compose body" c449_dr_compose
m449 forge_body_section_append "    $CHK
    printf '[dry-run] append to section" "    printf '[dry-run] append to section" c449_dr_append
m449 forge_milestone_close "    $CHK
    printf '[dry-run] close milestone" "    printf '[dry-run] close milestone" c449_dr_close
m449 forge_issue_milestone "    $CHK
    if [ -n \"\$title\" ]; then printf '[dry-run] set milestone" "    if [ -n \"\$title\" ]; then printf '[dry-run] set milestone" c449_dr_milestone
m442 "dry run checks the URL in the set arm only (forge_issue_milestone clear form)" "    $CHK
    if [ -n \"\$title\" ]; then printf '[dry-run] set milestone" "    if [ -n \"\$title\" ]; then $CHK; printf '[dry-run] set milestone" c449_dr_milestone
m442 "forge_url_check approves every URL" '  : "$base"
  _forge_check_url
}' '  : "$base"
  return 0
}' c449_url_check
m442 "forge_url_check is not a no-op on GitHub" 'forge_url_check() {
  local host base=""
  _forge_pin_check || return 2
  host="$(forge_host)" || return 2
  [ "$host" = forgejo ] || return 0
' 'forge_url_check() {
  local host base=""
  _forge_pin_check || return 2
  host="$(forge_host)" || return 2
' c449_dr_ok
m442 "forge_url_check calls forge_api_base bare" 'forge_url_check() {
  local host base=""
  _forge_pin_check || return 2
  host="$(forge_host)" || return 2
  [ "$host" = forgejo ] || return 0
  base="$(forge_api_base)" || return 2' 'forge_url_check() {
  local host base=""
  _forge_pin_check || return 2
  host="$(forge_host)" || return 2
  [ "$host" = forgejo ] || return 0
  forge_api_base >/dev/null || return 2' c449_url_check
m442 "forge_url_check reads the token" '  : "$base"
  _forge_check_url
}' '  : "$base"
  _forge_check_url || return 2
  _forge_token >/dev/null 2>&1
}' c449_url_check

# -- #527: a dry run sends nothing, so a plain-http FORGE_API_URL is a NOTE there, not a refusal -------
# This partly reverses #449 item 6 (v38), for that one reason: no token can leak from a request that
# is never made. Everything else stays: another scheme and an unset URL are still rc 2 (the c449_dr_*
# rows above, now driven with ftp://), the real send path and scoped reads still refuse http, and
# forge_url_check (c449_url_check above) is unchanged. A NOTE is not the refusal's wording, so the
# `refusing to send the token over http` counters in test-gate-status and test-check-phases still
# count only real refusals.
c527_note() { [ "$(grep -cF 'forge-lib: note: dry run only' "$K/err")" = 1 ] && ! k_err 'refusing to send the token over http'; }
c527_dr() {   # <function words>: rc 0, one note, a [dry-run] line, no curl call, no credential asked
  k442 "FORGE_API_URL=http://f.invalid" NONE FORGE_DRY_RUN=1 FORGE_NO_GIT_CREDENTIALS=0 K442CRED=cred -- "$@"
  [ "$K442RC" = 0 ] && c527_note && k_err '[dry-run]' && k_nocurl && ! grep -q '^credential' "$K/gitlog"; }
c527_dr_api()      { c527_dr $GET1; }
c527_dr_paginate() { c527_dr forge_api_paginate /repos/o/r/issues && [ "$(cat "$K/out")" = '[]' ]; }
c527_dr_list()      { c527_dr forge_issue_list open; }
c527_dr_edit()      { c527_dr forge_issue_edit 1 body; }
c527_dr_label()     { c527_dr forge_issue_label 1 bug; }
c527_dr_region()    { c527_dr forge_body_region_set 1 gate gate-context text; }
c527_dr_compose()   { c527_dr forge_body_compose_preserving 1 body; }
c527_dr_append()    { c527_dr forge_body_section_append 1 Label "x (gate-written, round 1)"; }
c527_dr_close()     { c527_dr forge_milestone_close "Phase A"; }
c527_dr_milestone() { c527_dr forge_issue_milestone 1 "Phase A" && c527_dr forge_issue_milestone 1 ""; }
for fn in api paginate list edit label region compose append close milestone; do
  "c527_dr_$fn" && ok "#527 dry run, $fn: an http file URL returns 0 with one note, a [dry-run] line, no curl call and no credential asked" \
    || bad "#527 dry run, $fn (rc $K442RC out $(cat "$K/out") err $(cat "$K/err"))"
done
c527_optin() {   # the opt-in is exported: no note at all, only the request line
  k442 "FORGE_API_URL=http://f.invalid" NONE FORGE_DRY_RUN=1 FORGE_ALLOW_HTTP=1 -- $GET1
  [ "$K442RC" = 0 ] && [ "$(cat "$K/err")" = "[dry-run] GET http://f.invalid/api/v1/repos/o/r/issues/1" ] && k_nocurl; }
c527_github() {   # GitHub never had the check, and the helper is a no-op there
  k442 "FORGE_API_URL=http://f.invalid" NONE FORGE_HOST=github FORGE_DRY_RUN=1 -- $GET1
  [ "$K442RC" = 0 ] && [ "$(cat "$K/err")" = "[dry-run] GET https://api.github.com/repos/o/r/issues/1" ]; }
c527_real_refuses() {   # no dry run: the real send path refuses http, sends nothing, asks for no credential
  k442 "FORGE_API_URL=http://f.invalid" NONE FORGE_NO_GIT_CREDENTIALS=0 K442CRED=cred -- $GET1
  [ "$K442RC" = 2 ] && k_err 'refusing to send the token over http' && ! k_err 'note: dry run only' && k_nocurl && ! grep -q '^credential' "$K/gitlog" || return 1
  k442 "FORGE_API_URL=http://f.invalid" NONE FORGE_DRY_RUN=0 -- $GET1
  [ "$K442RC" = 2 ] && k_err 'refusing to send the token over http' && k_nocurl; }
c527_scoped_read() {   # the callers' shape: FORGE_DRY_RUN=1 exported, one real read scoped with FORGE_DRY_RUN=0
  k442 "FORGE_API_URL=http://f.invalid" NONE FORGE_DRY_RUN=1 FORGE_NO_GIT_CREDENTIALS=0 K442CRED=cred -- \
    bash -c ". \"\${K442LIB:-$LIB}\"; FORGE_DRY_RUN=0 forge_api GET /repos/o/r/issues/1; echo \"rc=\$?\""
  [ "$(cat "$K/out")" = "rc=2" ] && k_err 'refusing to send the token over http' && ! k_err 'note: dry run only' && k_nocurl && ! grep -q '^credential' "$K/gitlog"; }
for c in optin github real_refuses scoped_read; do
  "c527_$c" && ok "#527: c527_$c is green on the real library" || bad "#527: c527_$c fails on the real library (rc $K442RC out $(cat "$K/out") err $(cat "$K/err"))"
done
# Mutants. The helper accepts any scheme: killed by every per-branch ftp row (c449_dr_*). The note is
# removed: killed by the http rows. The real send path takes the lenient helper: killed by
# c527_real_refuses and c527_scoped_read, which no dry-run-site mutation can reach (the real path is
# independent of the dry-run branches). forge_url_check itself made lenient: killed by c449_url_check.
# One dry-run site back on the strict forge_url_check: killed by that site's http row.
m442 "#527 dry-run helper accepts any scheme" '  _forge_check_url
}

_forge_token() {' '  return 0
}

_forge_token() {' c449_dr_api
m442 "#527 dry-run helper accepts any scheme (paginate row)" '  _forge_check_url
}

_forge_token() {' '  return 0
}

_forge_token() {' c449_dr_paginate
m442 "#527 dry-run note removed" '      echo "forge-lib: note: dry run only;' '      : "forge-lib: note: dry run only;' c527_dr_api
m442 "#527 real send path takes the lenient helper (kills the real-path row)" '  _forge_check_url         || return 2
  tok=' '  _forge_dry_url_check     || return 2
  tok=' c527_real_refuses
m442 "#527 real send path takes the lenient helper (kills the scoped-read row)" '  _forge_check_url         || return 2
  tok=' '  _forge_dry_url_check     || return 2
  tok=' c527_scoped_read
m442 "#527 forge_url_check made lenient" '  : "$base"
  _forge_check_url
}' '  : "$base"
  _forge_dry_url_check
}' c449_url_check
m442 "#527 note printed even with FORGE_ALLOW_HTTP=1" '    http://*) [ "${FORGE_ALLOW_HTTP:-0}" = 1 ] || {
      echo "forge-lib: note:' '    http://*) {
      echo "forge-lib: note:' c527_optin
m442 "#527 helper is not a no-op on GitHub" '_forge_dry_url_check() {
  local host base="" url
  _forge_pin_check || return 2
  host="$(forge_host)" || return 2
  [ "$host" = forgejo ] || return 0
' '_forge_dry_url_check() {
  local host base="" url
  _forge_pin_check || return 2
  host="$(forge_host)" || return 2
' c527_github
STRICT527='_forge_dry_url_check || return 2'
m527s() {   # <name> <anchor after the check> <case-fn>: that dry-run site back on the strict check
  m442 "#527 $1 dry run back on the strict forge_url_check" "    $STRICT527
    $2" "    forge_url_check || return 2
    $2" "$3"
}
m442 "#527 forge_api dry run back on the strict forge_url_check" "    $STRICT527   # #449, #527: a dry run refuses what the real run refuses, except plain http (a note)" "    forge_url_check || return 2   # #449, #527: a dry run refuses what the real run refuses, except plain http (a note)" c527_dr_api
m527s forge_issue_list "printf '[dry-run] GET %s/repos/%s/issues?state" c527_dr_list
m527s forge_issue_edit "printf '[dry-run] replace body" c527_dr_edit
m527s forge_issue_label "printf '[dry-run] label issue" c527_dr_label
m527s _forge_region_write "printf '[dry-run] %s region" c527_dr_region
m527s forge_body_compose_preserving "printf '[dry-run] compose body" c527_dr_compose
m527s forge_body_section_append "printf '[dry-run] append to section" c527_dr_append
m527s forge_milestone_close "printf '[dry-run] close milestone" c527_dr_close
m527s forge_issue_milestone "if [ -n \"\$title\" ]; then printf '[dry-run] set milestone" c527_dr_milestone

# Item 8: a 301 or 307 is reported, not followed, and the docs say what to do about it.
c449_redirect() {
  local st
  for st in 301 307; do
    k442 "" NONE FORGE_API_URL=https://f.invalid FORGEJO_TOKEN=tok K442STATUS=$st -- $GET1
    [ "$K442RC" = 22 ] && [ "$(cat "$K/err")" = "forge-lib: HTTP $st from GET /repos/o/r/issues/1" ] && [ "$(wc -l < "$K/calls")" = 1 ] || return 1
  done; }
c449_redirect && ok "#449: a 301 and a 307 are rc 22 with the HTTP line, the redirect not followed, curl called once each" || bad "#449: 301/307 (rc $K442RC err $(cat "$K/err"))"
m442 "a 3xx counted as success" '    2*)  return 0 ;;' '    2*|30*)  return 0 ;;' c449_redirect
doc_redirect() { grep -qE '30[17].*FORGE_(REPO|API_URL)' "$1"; }
FH="$HERE/../plugins/forge-kit-devops/skills/forge-host"
for d in "$FH/SKILL.md" "$FH/references/local-auth.md"; do
  doc_redirect "$d" && ok "#449: ${d#$HERE/../} tells the user to update FORGE_REPO or FORGE_API_URL on a 301 or 307" || bad "#449: ${d#$HERE/../} has no redirect remedy"
  grep -vE '30[17]' "$d" > "$K/doc-mut.md"; ! doc_redirect "$K/doc-mut.md" && ok "#449 mutant: ${d#$HERE/../} without its 301/307 lines fails the redirect-remedy row" || bad "#449 mutant: redirect-remedy row survived for ${d#$HERE/../}"
done

# Item 10: nothing a set -a parent exports lets a child act on this library's tracking variables.
c449_inherit() {
  k442 "" NONE -- bash -c ". \"\${K442LIB:-$LIB}\"; echo \${FORGE_NO_GIT_CREDENTIALS-unset}"
  [ "$K442RC" = 0 ] && [ "$(cat "$K/out")" = 1 ] || return 1
  k442 "FORGE_REPO=o/r" NONE -- bash -c "unset FORGE_REPO; IFS=\$'\\n\\t'; set -a; . \"\${K442LIB:-$LIB}\"; forge_host >/dev/null; [ \"\$(forge_repo)\" = o/r ] && env"
  [ "$K442RC" = 0 ] && [ "$(grep -c -E '^(_FORGE_FROM_FILE|_FORGE_FILEVAL_)' "$K/out")" = 0 ]; }
c449_inherit && ok "#449: an exported caller value survives sourcing, and a set -a parent hands a child neither tracking name" || bad "#449: tracking variables (rc $K442RC: $(grep -E '^_FORGE_' "$K/out" | tr '\n' ' '))"
m442 "tracking list left exportable" '                          export -n _FORGE_FROM_FILE; }    # env wins; else file' '                          :; }    # env wins; else file' c449_inherit

echo "== #486: a region marker inside a fenced code block is author text =="
# Every reader of a region marker (the splice, its bottom append, get and both compose scans) uses
# _FORGE_AWK_MARKER's fenced(), the #485 grammar: an opener is 0 to 3 spaces then 3 or more
# backticks or tildes (a backtick info string may not hold a backtick), the closer is the same
# character, at least as long, nothing after it but blanks. Inside a real region fence state is
# frozen, and any region still open at the end of the body refuses. Each case is a c486_* function
# so the mutants below and the per-awk reruns can call it again; L486 points one at a mutant.
R486="$T/r486"; mkdir -p "$R486"
FB='```'; FT='~~~'
S486='<!-- gate-context:start -->'; E486='<!-- gate-context:end -->'
VS486='<!-- gate-verdict:start -->'; VE486='<!-- gate-verdict:end -->'
b486() { local IFS=$'\n'; printf '%s' "$*"; }   # b486 <line>...: the lines joined, no final newline
# r486 <body> <fn> <args...>: one library call against <body> through bodystub, in a subshell.
# Leaves the rc in R486RC, stdout and stderr in $R486/out and err, the PATCHed body in $R486/patch.
r486() {
  local body="$1"; shift
  rm -f "$T/patch.json" "$R486/patch"
  ( . "${L486:-$LIB}"; export FORGE_HOST=forgejo FORGE_REPO=o/r; BODY_FIXTURE="$body"; bodystub; "$@" ) > "$R486/out" 2> "$R486/err"
  R486RC=$?
  if [ -f "$T/patch.json" ]; then patched > "$R486/patch"; fi
  return 0
}
set486() { r486 "$1" forge_body_region_set 7 gate gate-context "${2-x}"; }
clr486() { r486 "$1" forge_body_region_clear 7 gate gate-context; }
cmp486() { r486 "$1" forge_body_compose_preserving 7 "$2"; }
p486() { cat "$R486/patch" 2>/dev/null; }
n486() { grep -cxF -- "$1" "$R486/patch" 2>/dev/null; }   # how many patch lines are exactly $1
is0_486() { [ "$R486RC" = 0 ]; }
ref486() { [ "$R486RC" = 103 ] && grep -qF "malformed, unterminated or duplicated 'gate-context' marker pair" "$R486/err" && [ ! -f "$T/patch.json" ]; }

# Fix rows: each fails at HEAD 709cfa4.
c486_repro() { local B; B=$(b486 intro "$FB" "$S486" "$FB" more)
  set486 "$B"; is0_486 && [ "$(p486)" = "$(b486 "$B" '' "$S486" x "$E486")" ] || return 1
  clr486 "$B"; is0_486 && [ "$(p486)" = "$B" ]; }
c486_tilde() { local B; B=$(b486 intro "$FT" "$S486" "$FT" more)
  set486 "$B"; is0_486 && [ "$(p486)" = "$(b486 "$B" '' "$S486" x "$E486")" ] || return 1
  clr486 "$B"; is0_486 && [ "$(p486)" = "$B" ]; }
c486_lookalike() { set486 "$(b486 intro "$FB" "$S486" "$FB" mid "$S486" old "$E486" end)"
  is0_486 && [ "$(p486)" = "$(b486 intro "$FB" "$S486" "$FB" mid "$S486" x "$E486" end)" ]; }
P486=$(b486 intro "$FB" "$S486" 'quoted author text' "$E486" "$FB" more)
c486_pair_set() { set486 "$P486"; is0_486 && [ "$(p486)" = "$(b486 "$P486" '' "$S486" x "$E486")" ]; }
c486_pair_clear() { clr486 "$P486"; is0_486 && [ "$(p486)" = "$P486" ]; }
c486_open4t() { local B P1; B=$(b486 intro '~~~~' code)
  set486 "$B"; is0_486 && [ "$(p486)" = "$(b486 "$B" '~~~~' '' "$S486" x "$E486")" ] || return 1
  P1=$(p486); set486 "$P1" y
  is0_486 && [ "$(n486 "$S486")" = 1 ] && [ "$(n486 "$E486")" = 1 ] && [ "$(n486 y)" = 1 ] && [ "$(n486 '~~~~')" = 2 ]; }
c486_open4b() { local B; B=$(b486 intro '````' code)
  set486 "$B"; is0_486 && [ "$(p486)" = "$(b486 "$B" '````' '' "$S486" x "$E486")" ]; }
c486_open2sp() { local B; B=$(b486 intro '  ```' code)
  set486 "$B"; is0_486 && [ "$(p486)" = "$(b486 "$B" '  ```' '' "$S486" x "$E486")" ]; }
c486_otheropen() { set486 "$(b486 intro "$VS486" prose "$FB" "$S486" 'quoted author text' "$E486" "$FB" more)"
  [ "$R486RC" = 103 ] && grep -qF "leaves a 'gate-verdict' region open at the end of the body; refusing" "$R486/err" \
    && ! grep -qF "'gate-context'" "$R486/err" && [ ! -f "$T/patch.json" ]; }
c486_shorter() { local B; B=$(b486 intro '````' "$FB" "$S486" '````')
  set486 "$B"; is0_486 && [ "$(p486)" = "$(b486 "$B" '' "$S486" x "$E486")" ]; }
c486_otherchar() { local B; B=$(b486 intro "$FB" "$FT" "$S486" "$FB")
  set486 "$B"; is0_486 && [ "$(p486)" = "$(b486 "$B" '' "$S486" x "$E486")" ]; }
c486_closertext() { local B; B=$(b486 intro "$FB" '```bash' "$S486" "$FB")
  set486 "$B"; is0_486 && [ "$(p486)" = "$(b486 "$B" '' "$S486" x "$E486")" ]; }
c486_crlf() { set486 "$(b486 $'intro\r' "$FB"$'\r' "$S486"$'\r' "$FB"$'\r' $'more\r')"
  is0_486 && [ "$(n486 "$S486"$'\r')" = 1 ] && [ "$(n486 "$S486")" = 1 ]; }
c486_trailblank() { set486 "$(b486 intro "$FB" "$S486" "$FB  " "$S486" old "$E486")"
  is0_486 && [ "$(p486)" = "$(b486 intro "$FB" "$S486" "$FB  " "$S486" x "$E486")" ]; }
c486_prefixfenced() { set486 "$(b486 intro "$FB" "$S486 and prose" "$FB")"; is0_486; }
c486_get_empty() { r486 "$(b486 intro "$FB" "$S486" "$FB" more)" forge_body_region_get 7 gate-context; is0_486 && [ ! -s "$R486/out" ]; }
c486_get_y() { r486 "$(b486 intro "$FB" "$S486" "$FB" "$S486" y "$E486")" forge_body_region_get 7 gate-context
  is0_486 && [ "$(cat "$R486/out")" = y ]; }
c486_compose_lone() { cmp486 "$(b486 old "$FB" "$VS486" "$FB" "$S486" kept "$E486")" 'New text.'
  is0_486 && [ "$(p486)" = "$(b486 'New text.' '' "$S486" kept "$E486")" ]; }
c486_compose_quote() { local N; N=$(b486 New. "$FB" "$S486" "$FB")
  cmp486 "$(b486 old "$S486" kept "$E486")" "$N"
  is0_486 && [ "$(p486)" = "$(b486 "$N" '' "$S486" kept "$E486")" ]; }
c486_compose_open() { local N P1; N=$(b486 New. "$FT" code)
  cmp486 "$(b486 old "$S486" kept "$E486")" "$N"
  is0_486 && [ "$(p486)" = "$(b486 "$N" "$FT" '' "$S486" kept "$E486")" ] || return 1
  P1=$(p486); set486 "$P1"
  is0_486 && [ "$(n486 "$S486")" = 1 ] && [ "$(p486)" = "$(b486 "$N" "$FT" '' "$S486" x "$E486")" ]; }
# Guard rows: each passes at HEAD and pins what must not change.
c486_g_inregion() { set486 "$(b486 intro "$S486" "$FB" old "$E486" end)"
  is0_486 && [ "$(p486)" = "$(b486 intro "$S486" x "$E486" end)" ]; }
c486_g_otherregion() { set486 "$(b486 "$VS486" "$FB" "$VE486" "$S486" old "$E486")"
  is0_486 && [ "$(n486 "$S486")" = 1 ] && [ "$(p486)" = "$(b486 "$VS486" "$FB" "$VE486" "$S486" x "$E486")" ]; }
c486_g_before_open() { set486 "$(b486 "$S486" old "$E486" "$FB" code)"
  is0_486 && [ "$(p486)" = "$(b486 "$S486" x "$E486" "$FB" code)" ]; }
c486_g_twostart() { set486 "$(b486 "$FB" code "$FB" "$S486" "$S486")"; ref486; }
c486_g_tilde_unterm() { set486 "$(b486 "$FT" code "$FT" "$S486")"; ref486; }
c486_g_indent4() { set486 "$(b486 intro '    ```' "$S486" '    ```')"; ref486; }
c486_g_tab() { set486 "$(b486 intro $'\t```' "$S486" $'\t```')"; ref486; }
c486_g_info() { set486 "$(b486 intro '``` a`b' "$S486" "$FB")"; ref486; }
c486_g_prefix() { set486 "$(b486 intro "$S486 and prose")"; ref486; }
c486_g_compose() { cmp486 "$(b486 "$FB" code "$FB" "$S486" old)" 'New.'
  [ "$R486RC" = 103 ] && grep -qF "has a malformed, unterminated or duplicated marker pair; refusing" "$R486/err" && [ ! -f "$T/patch.json" ]; }
c486_g_content() { set486 "$(b486 intro)" "$(b486 "$FB" "$S486" "$FB")"
  [ "$R486RC" = 103 ] && grep -qF "refusing content that carries a region marker line" "$R486/err" && [ ! -f "$T/patch.json" ]; }

# #486 round 1 (M1): a body ENDING inside an unclosed fence that holds a whole marker line is
# ambiguous (a lost closer above a real region, or a quote), so every write refuses it with 103.
# Each of the three write rows fails on f74af51, which returned 0 for all three. get is lenient on
# every malformed body, so it is pinned as a guard: empty, rc 0 (see _FORGE_AWK_MARKER).
U486=$(b486 '## Summary' 'run:' '```sh' make '' '## Scope' text '' "$S486" ctx "$E486")
amb486() { [ "$R486RC" = 103 ] && grep -qF "ends inside an unclosed code fence holding a region marker line; refusing" "$R486/err" && [ ! -f "$T/patch.json" ]; }
c486_unclosed_clear() { clr486 "$U486"; amb486; }
c486_unclosed_set() { set486 "$U486"; amb486; }
c486_unclosed_compose() { cmp486 "$U486" 'New text.'; amb486; }
# #486 round 2: compose refuses a NEW body that ends inside an unclosed fence holding a marker
# line, which would otherwise be written and lock the issue (7c9b107 returned 0 for both shapes).
# The message check also pins that awk's internal 106 never reaches the caller as 106 or as 2.
amb486new() { [ "$R486RC" = 103 ] && grep -qF "the new body ends inside an unclosed code fence holding a region marker line; refusing" "$R486/err" && [ ! -f "$T/patch.json" ]; }
c486_unclosed_compose_new() { cmp486 'plain ticket' "$(b486 '## Summary' 'The gate writes:' "$FB" "$VS486")"; amb486new; }
c486_unclosed_compose_new2() { cmp486 "$(b486 old "$VS486" theirs "$VE486")" "$(b486 rewritten "$FB" "$VS486" mine "$VE486")"; amb486new; }
c486_g_compose_new_nomark() { local N; N=$(b486 rewritten "$FB" code)
  cmp486 'plain ticket' "$N"; is0_486 && [ "$(p486)" = "$N" ]; }
c486_g_unclosed_get() { r486 "$U486" forge_body_region_get 7 gate-context; is0_486 && [ ! -s "$R486/out" ]; }
C486="c486_unclosed_compose_new c486_unclosed_compose_new2 c486_g_compose_new_nomark c486_unclosed_clear c486_unclosed_set c486_unclosed_compose c486_g_unclosed_get c486_repro c486_tilde c486_lookalike c486_pair_set c486_pair_clear c486_open4t c486_open4b c486_open2sp c486_otheropen c486_shorter c486_otherchar c486_closertext c486_crlf c486_trailblank c486_prefixfenced c486_get_empty c486_get_y c486_compose_lone c486_compose_quote c486_compose_open c486_g_inregion c486_g_otherregion c486_g_before_open c486_g_twostart c486_g_tilde_unterm c486_g_indent4 c486_g_tab c486_g_info c486_g_prefix c486_g_compose c486_g_content"
row486() { if "$1"; then ok "#486: $2"; else bad "#486: $2 (rc $R486RC, err $(cat "$R486/err"))"; fi; }
row486 c486_repro "a lone start marker between backtick fences: set appends the real region below it and clear leaves the body byte-identical"
row486 c486_tilde "the same lone marker between tilde fences: set and clear both exit 0"
row486 c486_lookalike "a fenced lone lookalike before a real pair: set replaces only the real region and the fenced line is unchanged"
row486 c486_pair_set "a complete pair quoted inside a fence: set keeps the quoted text byte-identical and appends one real pair holding x"
row486 c486_pair_clear "a complete pair quoted inside a fence: clear sends the body back unchanged"
row486 c486_open4t "a body ending in an unclosed four-tilde fence: set adds a closer of exactly four tildes, and a second set finds the region instead of appending another"
row486 c486_open4b "a body ending in an unclosed four-backtick fence: the added closer is exactly four backticks"
row486 c486_open2sp "a body ending in an unclosed fence indented two spaces: the added closer keeps the two spaces"
row486 c486_otheropen "an unterminated gate-verdict start before a fenced gate-context pair: set refuses with 103, names gate-verdict as the open region and sends nothing"
row486 c486_shorter "a three-backtick line inside a four-backtick fence does not close it, so the quoted marker stays text"
row486 c486_otherchar "a tilde line inside a backtick fence does not close it"
row486 c486_closertext "a backtick line followed by bash inside a backtick fence does not close it"
row486 c486_crlf "CRLF fence lines around a start marker: set exits 0 and the CRLF marker line survives"
row486 c486_trailblank "a closer with trailing blanks closes, so the real pair after it holds x"
row486 c486_prefixfenced "a fenced line that starts with the marker and goes on with prose is not a malformed marker"
row486 c486_get_empty "get on a fenced lone start marker returns empty output and rc 0"
row486 c486_get_y "get on a fenced lone start marker followed by a real pair returns exactly y"
row486 c486_compose_lone "compose over a fenced lone start marker of another name keeps the new text and re-threads the real pair once"
row486 c486_compose_quote "compose whose new body quotes the start marker in a fence still re-threads the real pair once"
row486 c486_compose_open "compose whose new body ends in an unclosed tilde fence closes it before the re-threaded pair, and a later set replaces that pair"
row486 c486_g_inregion "guard: a stray fence line inside the real region is region content, and set replaces the region"
row486 c486_g_otherregion "guard: a stray fence opener inside another real region does not hide the gate-context pair after it"
row486 c486_g_before_open "guard: a real pair before an unclosed fence is replaced and no closer is added"
row486 c486_g_twostart "guard: two start lines after a closed fence still refuse with 103"
row486 c486_g_tilde_unterm "guard: a real unterminated start after a closed tilde fence still refuses with 103"
row486 c486_g_indent4 "guard: fence lines indented four spaces are not a fence, so the unterminated start refuses"
row486 c486_g_tab "guard: fence lines starting with a tab are not a fence, so the unterminated start refuses"
row486 c486_g_info "guard: a backtick opener whose info string holds a backtick is not a fence, so the unterminated start refuses"
row486 c486_g_prefix "guard: a marker-prefixed prose line outside any fence still refuses with 103"
row486 c486_g_compose "guard: compose over a real unterminated start after a closed fence refuses with 103"
row486 c486_unclosed_clear "a real region below an unclosed fence holding a marker line: clear refuses with 103 and sends nothing"
row486 c486_unclosed_set "a real region below an unclosed fence holding a marker line: set refuses with 103 and sends nothing"
row486 c486_unclosed_compose "a real region below an unclosed fence holding a marker line: compose refuses with 103 and sends nothing"
row486 c486_unclosed_compose_new "compose whose NEW body ends inside an unclosed fence holding a start marker refuses with 103 and sends nothing"
row486 c486_unclosed_compose_new2 "compose whose NEW body ends inside an unclosed fence holding a whole pair, over a real pair, refuses with 103"
row486 c486_g_compose_new_nomark "guard: compose whose new body ends inside an unclosed fence with no marker line still writes it with rc 0"
row486 c486_g_unclosed_get "guard: get on that body returns empty output and rc 0, as get never refuses a malformed body"
row486 c486_g_content "guard: region content holding a fenced marker line is still refused by the content guard"

# Parity (#486 with #485): one list of fence contexts, classified by all three readers alike.
# get: a probe pair after the prefix (empty output means the start was fenced); gate-status
# --fingerprint: a lone start after it (exit 0 means fenced); check-ticket-mechanics --headings: a
# heading after it (absent means fenced).
GS486="$HERE/../plugins/forge-kit-governance/skills/ticket-gate-reference/assets/gate-status.sh"
CTM486="$HERE/../plugins/forge-kit-governance/skills/ticket-gate-reference/assets/check-ticket-mechanics.sh"
{ printf '. "%s"\n' "$LIB"; cat <<'W'
export FORGE_HOST=forgejo FORGE_REPO=o/r
forge_api() { [ "$1" = GET ] && jq -Rs '{body:.}' < "$R486/pbody"; }
W
} > "$R486/wrap.sh"
par486() {
  local want="$1" pre g f h; shift; pre=$(b486 "$@")
  r486 "$(b486 intro "$pre" "$S486" probe "$E486")" forge_body_region_get 7 gate-context
  if [ -s "$R486/out" ]; then g=n; else g=y; fi
  b486 intro "$pre" "$S486" > "$R486/pbody"
  if R486="$R486" FORGE_LIB="$R486/wrap.sh" bash "$GS486" 7 --fingerprint > /dev/null 2>&1; then f=y; else f=n; fi
  b486 intro "$pre" '## Probe' > "$R486/hbody"
  if grep -qxF '## Probe' <<< "$(bash "$CTM486" --headings --body "$R486/hbody" 2>/dev/null)"; then h=n; else h=y; fi
  [ "$g$f$h" = "$want$want$want" ] || PAR486="$PAR486 [$(printf '%s/' "$@") want $want: get $g fingerprint $f headings $h]"
}
PAR486=""
par486 y "$FB";              par486 n "$FB" "$FB";        par486 y "$FT"
par486 y '   ```';           par486 n '    ```';          par486 n $'\t```'
par486 n '``` a`b';          par486 y '~~~ a`b';          par486 y '````' "$FB"
par486 y "$FB" "$FT";        par486 y "$FB" '```bash';    par486 n "$FB" "$FB  "
par486 n '  ````' '   ````'; par486 y "$FB"$'\r';         par486 n "$FB"$'\r' "$FB"$'\r'
expect "#486 parity: get, gate-status --fingerprint and #485's --headings classify all 15 fence contexts alike" "" "$PAR486"

# Mutants M1 to M19 (M16 and M17 live in test-gate-status.sh): each guard removed fails its row.
m486() {  # m486 <name> <anchor> <replacement> <case-fn>
  A486="$2" B486="$3" python3 - "$LIB" "$R486/mut.sh" <<'PY' || { bad "#486 mutant $1: anchor not found once"; return; }
import os, sys
s = open(sys.argv[1]).read(); a = os.environ["A486"]
if s.count(a) != 1: sys.exit(1)
open(sys.argv[2], "w").write(s.replace(a, os.environ["B486"]))
PY
  bash -n "$R486/mut.sh" || { bad "#486 mutant $1 does not parse"; return; }
  if L486="$R486/mut.sh" "$4"; then bad "#486 mutant $1 survived $4"; else ok "#486 mutant $1 dies on $4"; fi
}
SPL486='      if (fenced(n)) next
      if (n == s)'
FRZ486='    if (rgn == "") {
      if (fopen)'
CLS486='    if (fch == "`") pat = "^`+$"; else pat = "^~+$"'
m486 "M1 (splice ignores fence state)" "$SPL486" '      if (n == s)' c486_repro
m486 "M2 (splice counts a fenced marker)" "$SPL486" '      if (fenced(n) && mname(n) == "") next
      if (n == s)' c486_pair_set
m486 "M3 (bottom append writes no closer)" '          if (fopen) { print fence_closer(); print "" }' '          if (0) { }' c486_open4t
m486 "M4 (closer is a fixed three backticks, tilde row)" '{ c = fin; for (i = 0; i < flen; i++) c = c fch; return c }' '{ return "```" }' c486_open4t
m486 "M4 (closer is a fixed three backticks, backtick row)" '{ c = fin; for (i = 0; i < flen; i++) c = c fch; return c }' '{ return "```" }' c486_open4b
m486 "M5 (get ignores fence state)" '    { n = norm($0); if (fenced(n)) next }' '    { n = norm($0) }' c486_get_empty
m486 "M6 (compose main loop ignores fence state)" '      if (fenced(norm($0))) next
' '' c486_compose_lone
m486 "M7 (compose BEGIN loop ignores fence state)" '        if (fenced(norm(l))) continue' '        if (0) continue' c486_compose_quote
m486 "M8 (fence state not reset between compose passes)" '      fopen = 0; fmark = 0; rgn = ""
' '' c486_compose_open
m486 "M8 (no closer before the re-threaded regions)" '        if (newopen) { print newcloser; newopen = 0 }' '' c486_compose_open
m486 "M9 (no freeze inside regions)" "$FRZ486" '    if (1) {
      if (fopen)' c486_g_inregion
m486 "M10 (freeze only inside the named region)" "$FRZ486" '    if (rgn != ENVIRON["FL_REGION"]) {
      if (fopen)' c486_g_otherregion
m486 "M11 (a shorter run closes)" 'return c ~ pat && length(c) >= flen' 'return c ~ pat && length(c) >= 3' c486_shorter
m486 "M12 (closer character not checked)" "$CLS486" '    pat = "^(`+|~+)$"' c486_otherchar
m486 "M13 (closer with trailing text closes)" "$CLS486" '    if (fch == "`") pat = "^`+"; else pat = "^~+"' c486_closertext
m486 "M14 (a 4-space indent opens)" 'if (RLENGTH > 3) return 0; ind' 'if (RLENGTH > 4) return 0; ind' c486_g_indent4
m486 "M15 (info-string backtick rule removed)" '    if (substr(o, 1, 1) == "`" && index(info, "`")) return 0
' '' c486_g_info
m486 "M18 (end-of-body check limited to the target region)" '      if (rgn != "" && rgn != r) { print rgn; exit 104 }
      if (rgn != "") exit 103' '      if (rgn == ENVIRON["FL_REGION"]) exit 103' c486_otheropen
m486 "M18b (the open region is not named)" '      if (rgn != "" && rgn != r) { print rgn; exit 104 }
' '' c486_otheropen
m486 "M20 (fmark never set)" ' else if (mname(l) != "") fmark = 1; return 1 }' ' return 1 }' c486_unclosed_set
m486 "M20 (fmark never set)" ' else if (mname(l) != "") fmark = 1; return 1 }' ' return 1 }' c486_unclosed_clear
m486 "M20 (fmark never set)" ' else if (mname(l) != "") fmark = 1; return 1 }' ' return 1 }' c486_unclosed_compose
m486 "M23 (compose never checks the new body)" '      if (newamb) exit 106' '      if (0) exit 106' c486_unclosed_compose_new
m486 "M23 (compose never checks the new body)" '      if (newamb) exit 106' '      if (0) exit 106' c486_unclosed_compose_new2
m486 "M21 (compose has no unclosed-fence check)" '      if (fopen && fmark) exit 105   #' '      if (0) exit 105   #' c486_unclosed_compose
m486 "M19 (the closer drops the opener indent)" 'c = fin; for' 'c = ""; for' c486_open2sp

# Every awk on the machine runs the same rows (#486, as test-check-cdpath-cd.sh does): a directory
# holding an awk link is put first on PATH. An absent awk is a named SKIP line, never a pass.
for a in gawk mawk original-awk busybox; do
  command -v "$a" > /dev/null || { echo "  SKIP awk=$a: not installed"; continue; }
  mkdir -p "$R486/bin-$a"
  if [ "$a" = busybox ]; then printf '#!/bin/sh\nexec busybox awk "$@"\n' > "$R486/bin-$a/awk"; chmod +x "$R486/bin-$a/awk"
  else ln -sf "$(command -v "$a")" "$R486/bin-$a/awk"; fi   # chmod on a link would touch the real awk
  f486=""; for c in $C486; do PATH="$R486/bin-$a:$PATH" "$c" || f486="$f486 $c"; done
  expect "#486: every fence row passes under awk=$a" "" "$f486"
done

echo "== #494: a gate append finds its section by a whole heading line and refuses author text =="
# forge_body_section_append writes into ONE author section. The target is a whole ATX heading line
# outside fences and regions; the section ends at a heading of the same or a higher level or at a
# region start marker. A block (a run of non-blank lines, a fence counting as non-blank) whose
# first line carries `(gate-written, round N)` is the gate's; `_No response_` alone is a
# placeholder; anything else refuses with 108. On #493 the gate split an author line at an inline
# `## Unit tests`; that shape now refuses. Each case is a c494_* function so the mutants and the
# per-awk reruns call it again; L494 points one at a mutant. b486 and r486 are reused.
TS494='## Test scenarios (Given / When / Then)'; TL494='Test scenarios (Given / When / Then)'
UT494='## Unit tests'
G1_494='**Negative:** quoted heading (gate-written, round 1)'
GIV494='- Given: a `## Unit tests` heading has been removed'
N1_494='**Positive:** new (gate-written, round 2)'; N2_494='- Then: it lands'
app494() { L486="${L494:-$LIB}" r486 "$1" forge_body_section_append 7 "${2:-$TL494}" "${3:-$(b486 "$N1_494" "$N2_494")}"; }
is494() { [ "$R486RC" = 0 ] && [ "$(p486)" = "$1" ]; }
# none494 <rc> <message>: refused with <rc>, stderr carries <message> and the label, nothing sent.
none494() { [ "$R486RC" = "$1" ] && grep -qF -- "$2" "$R486/err" && grep -qF -- "${3:-$TL494}" "$R486/err" && [ ! -f "$T/patch.json" ]; }
c494_inline() { app494 "$(b486 "$TS494" '' "$G1_494" "$GIV494" '' "$UT494" '' '- [ ] a')"
  is494 "$(b486 "$TS494" '' "$G1_494" "$GIV494" '' "$N1_494" "$N2_494" '' "$UT494" '' '- [ ] a')"; }
c494_fence_b() { app494 "$(b486 "$TS494" '' "$G1_494" "$FB" "$UT494" "$FB" '' "$UT494")"
  is494 "$(b486 "$TS494" '' "$G1_494" "$FB" "$UT494" "$FB" '' "$N1_494" "$N2_494" '' "$UT494")"; }
c494_fence_t() { app494 "$(b486 "$TS494" '' "$G1_494" "$FT" "$UT494" '' "$FT" '' "$UT494")"
  is494 "$(b486 "$TS494" '' "$G1_494" "$FT" "$UT494" '' "$FT" '' "$N1_494" "$N2_494" '' "$UT494")"; }
c494_region() { app494 "$(b486 intro '' "$TS494" '' "$G1_494" "$FT" "$UT494" "$FT" '' "$S486" ctx "$E486")" "" "$N1_494"
  is494 "$(b486 intro '' "$TS494" '' "$G1_494" "$FT" "$UT494" "$FT" '' "$N1_494" '' "$S486" ctx "$E486")"; }
SUB494='### Edge cases (gate-written, round 1)'
c494_sub() { app494 "$(b486 "$TS494" '' "$SUB494" '' "$G1_494" "$GIV494" '' "$UT494")"
  is494 "$(b486 "$TS494" '' "$SUB494" '' "$G1_494" "$GIV494" '' "$N1_494" "$N2_494" '' "$UT494")"; }
c494_sub_author() { app494 "$(b486 "$TS494" '' '### Edge cases' '' "$G1_494" "$GIV494" '' "$UT494")"; none494 108 "already holds author text (WRITE ONCE)"; }
c494_placeholder() { app494 "$(b486 "$TS494" '' '_No response_' '' "$UT494")"
  is494 "$(b486 "$TS494" '' "$N1_494" "$N2_494" '' "$UT494")"; }
c494_empty() { app494 "$(b486 "$TS494" "$UT494")"; is494 "$(b486 "$TS494" '' "$N1_494" "$N2_494" '' "$UT494")"; }
M494=$(b486 "$TS494" '' "$G1_494" '- Given: g' '- When: w' '- Then: t' '' "$UT494")
M494W=$(b486 "$TS494" '' "$G1_494" '- Given: g' '- When: w' '- Then: t' '' "$N1_494" "$N2_494" '' "$UT494")
c494_multi() { app494 "$M494"; is494 "$M494W"; }
# CRLF: the result equals the LF twin's once CRs are removed, and all 7 CRLF lines keep their CR.
c494_crlf() { app494 "$(sed 's/$/\r/' <<< "$M494")"
  [ "$R486RC" = 0 ] && [ "$(tr -d '\r' < "$R486/patch")" = "$M494W" ] && [ "$(grep -c $'\r$' "$R486/patch")" = 7 ]; }
D494='Documentation impact'; DH494='## Documentation impact'
c494_docs() { app494 "$(b486 "$DH494" '' 'The guide gains a row. (gate-written, round 1)' 'It says so.')" "$D494" 'Also the table. (gate-written, round 2)'
  is494 "$(b486 "$DH494" '' 'The guide gains a row. (gate-written, round 1)' 'It says so.' '' 'Also the table. (gate-written, round 2)')"; }
c494_docs_author() { app494 "$(b486 "$DH494" '' 'The guide gains a row.' 'It says so.')" "$D494" 'Also the table. (gate-written, round 2)'
  none494 108 "already holds author text (WRITE ONCE)" "'$D494'"; }
c494_493() { app494 "$(b486 "$TS494" '' '**Negative:** quoted heading' "$GIV494" '' "$UT494")"; none494 108 "already holds author text (WRITE ONCE)"; }
c494_absent() { app494 "$(b486 'Quote: `'"$TS494"'` only.' '' "$UT494")"; none494 107 "heading line outside fences and regions"; }
c494_absent_fence() { app494 "$(b486 intro "$FB" "$TS494" '' "$G1_494")"; none494 107 "heading line outside fences and regions"; }
c494_twice() { app494 "$(b486 "$TS494" '' "$G1_494" '' "$TS494" '' "$UT494")"; none494 109 "heading more than once"; }
c494_quoted() { app494 "$(b486 "$TS494" '' 'Quoting (gate-written, round 1) mid-line' "$GIV494" '' "$UT494")"; none494 108 "already holds author text (WRITE ONCE)"; }
c494_cfence() { app494 "$(b486 "$TS494" '' '_No response_' '' "$UT494")" "" "$(b486 "$N1_494" "$FB" code)"
  none494 103 "refusing content that ends inside an unclosed code fence"; }
c494_chead() { app494 "$(b486 "$TS494" '' '_No response_' '' "$UT494")" "" "$(b486 "$N1_494" "$TS494")"
  none494 103 "refusing content that carries a heading line"; }
c494_cblank() { app494 "$(b486 "$TS494" '' '_No response_' '' "$UT494")" "" "$(b486 "$N1_494" '' '- Given: g')"
  none494 103 "refusing content with a block whose first line does not end with"; }
c494_cnolabel() { app494 "$(b486 "$TS494" '' '_No response_' '' "$UT494")" "" '- Given: g'
  none494 103 "refusing content with a block whose first line does not end with"; }
c494_cfenced_head() { app494 "$(b486 "$TS494" '' '_No response_' '' "$UT494")" "" "$(b486 "$N1_494" "$FB" "$UT494" "$FB")"
  is494 "$(b486 "$TS494" '' "$N1_494" "$FB" "$UT494" "$FB" '' "$UT494")"; }
C494="c494_inline c494_fence_b c494_fence_t c494_region c494_sub c494_sub_author c494_placeholder c494_empty c494_multi c494_crlf c494_docs c494_docs_author c494_493 c494_absent c494_absent_fence c494_twice c494_quoted c494_cfence c494_chead c494_cblank c494_cnolabel c494_cfenced_head"
row494() { if "$1"; then ok "#494: $2"; else bad "#494: $2 (rc $R486RC, err $(cat "$R486/err"))"; fi; }
row494 c494_inline "an inline ## Unit tests inside a gate-owned block is not a boundary: the insert sits between the block and the real heading, every other byte kept"
row494 c494_fence_b "a backtick fence holding ## Unit tests inside a gate-owned block: the insert lands below the closer"
row494 c494_fence_t "a tilde fence holding ## Unit tests and a blank line inside a gate-owned block: the insert lands below the closer"
row494 c494_region "the last section before a gate-context region: the insert sits one blank line above the start marker and the region is unchanged"
row494 c494_sub "a gate-labelled ### sub-heading stays inside the section: the insert follows the gate-owned content after it"
row494 c494_sub_author "an unlabelled ### sub-heading is author text like any other line: 108, nothing sent"
row494 c494_placeholder "a section holding only _No response_: the placeholder is replaced"
row494 c494_empty "an empty section directly followed by the next heading: the insert goes after the heading and one blank line"
row494 c494_multi "a gate-owned block of title, Given, When and Then: the round 2 block follows it after one blank line"
row494 c494_crlf "a CRLF body gives its LF twin's result once CRs are removed, and its seven lines keep their CR"
row494 c494_docs "a Documentation impact paragraph whose first line carries the gate label: the round 2 paragraph follows it"
row494 c494_docs_author "the same paragraph without the label is author text: 108, the label on stderr, nothing sent"
row494 c494_493 "the #493 shape, an unlabelled scenario quoting ## Unit tests mid-line: 108, the label on stderr, nothing sent"
row494 c494_absent "a label only inside inline code is not a heading: 107, the label on stderr, nothing sent"
row494 c494_absent_fence "a heading only after an unclosed fence is not a heading: 107 and nothing sent"
row494 c494_twice "the label as a heading twice: 109, the label on stderr, nothing sent"
row494 c494_quoted "a block whose first line quotes the gate label mid-line is author text: 108, nothing sent"
row494 c494_cfence "content ending inside an unclosed fence would swallow the rest of the body: 103, nothing sent"
row494 c494_chead "content carrying a heading line would duplicate the target heading: 103, nothing sent"
row494 c494_cblank "content whose blank line starts an unlabelled block would read back as author text: 103, nothing sent"
row494 c494_cnolabel "content whose first line lacks the gate label would read back as author text: 103, nothing sent"
row494 c494_cfenced_head "a heading line inside a closed fence in the content is code, not a heading: appended"
# Content carrying a marker line is refused before any fetch: the stub records every call.
(
  . "$LIB"; export FORGE_HOST=forgejo FORGE_REPO=o/r; : > "$R486/calls"
  forge_api() { echo "$1" >> "$R486/calls"; }
  forge_body_section_append 7 "$TL494" "$(b486 "$G1_494" "$S486")" 2> "$R486/err"; rc=$?
  [ "$rc" = 103 ] && grep -qF "refusing content that carries a region marker line" "$R486/err" && [ ! -s "$R486/calls" ]
) && ok "#494: content carrying a gate-context start marker line refuses with 103 before any fetch or PATCH" \
  || bad "#494: content carrying a gate-context start marker line was not refused with 103 before any fetch"
# A body that moved between the read and the write refuses with 102, as every _forge_body_write does.
(
  . "$LIB"; export FORGE_HOST=forgejo FORGE_REPO=o/r; rm -f "$T/getn" "$T/patch.json"
  BODY_FIXTURE="$(b486 "$TS494" '' '_No response_')"
  forge_api() {
    case "$1" in
      GET) c=$(cat "$T/getn" 2>/dev/null || echo 0); c=$((c + 1)); echo "$c" > "$T/getn"
           if [ "$c" = 1 ]; then printf '%s' "$BODY_FIXTURE" | jq -Rs '{body:.}'
           else printf '%s' "$BODY_FIXTURE moved" | jq -Rs '{body:.}'; fi ;;
      PATCH) printf '%s' "$3" > "$T/patch.json"; echo "{}" ;;
    esac
  }
  forge_body_section_append 7 "$TL494" "$N1_494" > /dev/null 2>&1; rc=$?
  [ "$rc" = 102 ] && [ ! -f "$T/patch.json" ]
) && ok "#494: a body that changed between the read and the write refuses with 102 and sends nothing" \
  || bad "#494: the append did not refuse a moved body with 102"
expect "#494: a call without content is a usage error, rc 2" 2 "$( ( . "$LIB"; forge_body_section_append 7 "$TL494" "" ) 2>/dev/null; echo $?)"

# Mutants: each removes one rule and must fail the row named for it.
m494() {  # m494 <name> <anchor> <replacement> <case-fn>
  A486="$2" B486="$3" python3 - "$LIB" "$R486/mut494.sh" <<'PY' || { bad "#494 mutant $1: anchor not found once"; return; }
import os, sys
s = open(sys.argv[1]).read(); a = os.environ["A486"]
if s.count(a) != 1: sys.exit(1)
open(sys.argv[2], "w").write(s.replace(a, os.environ["B486"]))
PY
  bash -n "$R486/mut494.sh" || { bad "#494 mutant $1 does not parse"; return; }
  if L494="$R486/mut494.sh" "$4"; then bad "#494 mutant $1 survived $4"; else ok "#494 mutant $1 dies on $4"; fi
}
m494 "S1 (substring heading match)" '      match(h, /^ */); if (RLENGTH > 3) return 0
      r = substr(h, RLENGTH + 1)' '      if (!match(h, /#+ /)) return 0
      r = substr(h, RSTART)' c494_inline
m494 "S2 (no fence awareness)" '      if (f) { kind[NR] = "f"; next }' '      if (0) { kind[NR] = "f"; next }' c494_fence_t
m494 "S3 (no CR strip on the heading match)" 'line[NR] = $0; nl = norm($0); h = nl' 'line[NR] = $0; nl = norm($0); h = $0' c494_crlf
m494 "S4 (no region stop)" 'if (kind[i] == "s" || (kind[i] == "h"' 'if ((kind[i] == "h"' c494_region
m494 "S5 (no WRITE ONCE check)" '            exit 108   # WRITE ONCE' '            first = 0   # WRITE ONCE' c494_493
m494 "S6 (ownership by line, not by block)" '        if (first) {   # the first line' '        if (1) {   # the first line' c494_multi
m494 "S7 (the section ends at any heading level)" '(kind[i] == "h" && lvl[i] <= L)' '(kind[i] == "h")' c494_sub
m494 "S8 (the ownership label matched anywhere on the line)" 'norm(line[i]) !~ /\(gate-written, round [0-9]+\)$/' 'norm(line[i]) !~ /\(gate-written, round [0-9]+\)/' c494_quoted
m494 "S9 (no unclosed-fence content check)" 'if (fopen) exit 4;' '' c494_cfence
m494 "S10 (no heading content check)" 'hlevel(n)) hd = 1' 'hlevel(n)) hd = 0' c494_chead
m494 "S11 (a fenced content line read as a heading)" 'if (!f && hlevel(n))' 'if (hlevel(n))' c494_cfenced_head
m494 "S12 (no block-label content check)" 'if (un) exit 6' 'if (0) exit 6' c494_cblank
m494 "S13 (content blocks not cut at blank lines)" 'if (!f && n == "") { first = 1; next }' 'if (!f && n == "") next' c494_cblank

# The same rows under every awk on the machine, as the #486 rows run.
for a in gawk mawk original-awk busybox; do
  command -v "$a" > /dev/null || { echo "  SKIP awk=$a: not installed"; continue; }
  f494=""; for c in $C494; do PATH="$R486/bin-$a:$PATH" "$c" || f494="$f494 $c"; done
  expect "#494: every section-append row passes under awk=$a" "" "$f494"
done

echo "== #532: text the gate composed and ran through --tag-blocks is appendable; author text still refuses =="
# Five gate runs on one night wrote Step 0c's scenarios section with the tag in the wrong shape (only
# a first or Condition line, a bare Assumption paragraph, the tag inside the bold markers) and the
# same run's append refused 108. The shape is now produced by check-ticket-mechanics.sh --tag-blocks,
# so the contract is end to end: the real filter, then the real append. TBX532 points a row at a
# stand-in filter so the control and the mutant use the same composing code.
TBS532="$HERE/../plugins/forge-kit-governance/skills/ticket-gate-reference/assets/check-ticket-mechanics.sh"
RAW532="Assumption: the status is exit 4.

**Condition: x (gate-written, round 0)**

**Positive:** p
- Given: g
- When: w
- Then: t

**Negative:** n (gate-written, round 0)
- Given: g
- When: w
- Then: rc 108"
tag532() { if [ -n "${TBX532:-}" ]; then "$TBX532"; else bash "$TBS532" --tag-blocks 0; fi; }
c532_tagged() { local sec; sec="$(printf '%s\n' "$RAW532" | tag532)"
  app494 "$(b486 "$TS494" '' "$sec" '' "$UT494")"; [ "$R486RC" = 0 ] && grep -qF -- "$N1_494" "$R486/patch"; }
c532_author_edit() { local sec; sec="$(printf '%s\n' "$RAW532" | bash "$TBS532" --tag-blocks 0)"
  # An author edit after the gate's write: an untagged block in the same section keeps it protected.
  app494 "$(b486 "$TS494" '' "$sec" '' 'The author added this line later.' '' "$UT494")"; none494 108 "already holds author text (WRITE ONCE)"; }
c532_author_section() { app494 "$(b486 "$TS494" '' 'The author wrote this section.' '' "$UT494")"; none494 108 "already holds author text (WRITE ONCE)"; }
c532_tagged && ok "#532: the raw variants (bare Assumption, tag in bold, untagged Positive block) run through --tag-blocks append with rc 0" \
  || bad "#532: the filtered section was not appendable (rc $R486RC, err $(cat "$R486/err" 2>/dev/null))"
c532_author_edit && ok "#532: an author edit after the gate's write still refuses 108" || bad "#532: the later author edit was not refused 108 (rc $R486RC)"
c532_author_section && ok "#532: a section the author wrote still refuses 108" || bad "#532: the author-written section was not refused 108 (rc $R486RC)"
printf '#!/bin/sh\ncat\n' > "$R486/passthru532"; chmod +x "$R486/passthru532"
if TBX532="$R486/passthru532" c532_tagged; then bad "#532: MUTANT survived: with no filter the raw variants still append"
else [ "$R486RC" = 108 ] && ok "#532: MUTANT: without the filter the same text refuses 108 (the control the filter fixes)" || bad "#532: the no-filter control failed with rc $R486RC, not 108"; fi

echo "== #512: a section Step 0c wrote with the documented tag is appendable by the same run =="
# The ticket-gate prose (Step 0c-iii) tells the gate to end the first line of each scenarios and
# docs_impact block with a backticked tag. This extracts that tag FROM THE PROSE, builds the
# sections Step 0c writes with it, and drives forge_body_section_append, so the documented form and
# the primitive cannot drift apart (before #512 Step 0c wrote no tag and the append refused 108).
# Only this suite sources forge-lib.sh, so the composition lives here. c512_* read G512 (default
# the shipped prose) so a mutant can point at a copy.
GATE512="$HERE/../plugins/forge-kit-governance/agents/ticket-gate.md"
tag512() { awk '/^\*\*0c-iii\./{f=1;next} /^\*\*0c-iv\./{f=0} f' "${G512:-$GATE512}" | grep -o '`(gate-written, round [0-9][0-9]*)`' | head -1 | tr -d '`'; }
DH512='## Documentation impact'
# Step 0c's scenarios shape: a Condition line, then a labelled Positive and Negative block.
sec512() {  # sec512 <tag-or-empty>: the Test scenarios section as Step 0c writes it
  local t="${1:+ $1}"
  b486 "$TS494" '' "**Condition: c**$t" '' "**Positive:** p$t" '- Given: g' '- When: w' '- Then: t' '' "**Negative:** n$t" '- Given: g' '- When: w' '- Then: rc 108' '' "$UT494"
}
c512_synth() { local t; t="$(tag512)"; [ -n "$t" ] || { echo "tag not found in Step 0c-iii" >&2; return 1; }
  app494 "$(sec512 "$t")"; [ "$R486RC" = 0 ] && grep -qF -- "$N1_494" "$R486/patch"; }
c512_stripped() { local t; t="$(tag512)"; [ -n "$t" ] || { echo "tag not found in Step 0c-iii" >&2; return 1; }
  app494 "$(sec512 "")"; none494 108 "already holds author text (WRITE ONCE)"; }
c512_docs() { local t; t="$(tag512)"; [ -n "$t" ] || { echo "tag not found in Step 0c-iii" >&2; return 1; }
  app494 "$(b486 "$DH512" '' "The guide gains a row. $t" 'It says so.' '' "$UT494")" "Documentation impact" "Also the table. (gate-written, round 1)"; [ "$R486RC" = 0 ]; }
c512_cond_only() { local t; t="$(tag512)"; [ -n "$t" ] || { echo "tag not found in Step 0c-iii" >&2; return 1; }
  # An untagged Condition line is its own block and refuses even when Positive and Negative are tagged.
  app494 "$(b486 "$TS494" '' '**Condition: c**' '' "**Positive:** p $t" '- Given: g' '' "$UT494")"; none494 108 "already holds author text (WRITE ONCE)"; }
c512_synth && ok "#512: the tag the Step 0c-iii prose documents makes a synthesised scenarios section appendable (rc 0, the block follows)" \
  || bad "#512: a synthesised scenarios section built from the documented tag was not appendable (rc $R486RC, err $(cat "$R486/err" 2>/dev/null))"
c512_stripped && ok "#512: the same section with the tag stripped is author text: 108, the label on stderr, nothing sent" \
  || bad "#512: the stripped section was not refused with 108 (rc $R486RC)"
c512_docs && ok "#512: a synthesised Documentation impact paragraph carrying the documented tag is appendable" \
  || bad "#512: a Documentation impact paragraph with the documented tag was not appendable (rc $R486RC)"
c512_cond_only && ok "#512: an untagged Condition line refuses the append even with Positive and Negative tagged (why the prose names it)" \
  || bad "#512: the untagged Condition line shape did not refuse with 108 (rc $R486RC)"
# Mutant: a copy of the prose with the tag span removed makes every composing row fail loudly.
sed 's/`(gate-written, round 0)`/the tag/' "$GATE512" > "$R486/gate512.md"
cmp -s "$GATE512" "$R486/gate512.md" && bad "#512: the prose mutant did not apply"
if G512="$R486/gate512.md" c512_synth 2> "$R486/err512"; then bad "#512: MUTANT survived: the prose without the tag still composes"
elif grep -qF "tag not found in Step 0c-iii" "$R486/err512"; then ok "#512: MUTANT: deleting the tag from the prose fails the row with 'tag not found in Step 0c-iii'"
else bad "#512: the tag-less prose failed without naming the missing tag"; fi

echo "== #517: .forge.conf routing keys are pinned to the default branch =="
# Every row runs the REAL forge_api (or the named function) through k442 in a throwaway repo whose
# refs/remotes/origin/main carries the default-branch copy of .forge.conf (K442BASE). p517 unsets the
# exported FORGE_HOST and FORGE_REPO k442 defaults to, so a key is file-sourced unless the row
# exports it. A refusal must leave the curl and gh logs EMPTY: nothing was sent, no token was read.
G517=$'FORGE_HOST=forgejo\nFORGE_REPO=o/r\nFORGE_API_URL=https://forge.example.com'
E517=$'FORGE_HOST=forgejo\nFORGE_REPO=o/r\nFORGE_API_URL=https://evil.example'
STOP517='An automated agent must stop and report this; never export a key or FORGE_REMOTE to proceed.'
p517() {  # p517 <conf> <base> [VAR=value|-VAR ...] -- <command words>
  local conf="$1" base="$2"; shift 2
  K442BASE="$base" k442 "$conf" NONE -FORGE_HOST -FORGE_REPO FORGEJO_TOKEN=tok "$@"; }
g517() {  # g517 <conf> <base> [VAR=value|-VAR ...] -- <command words>: a github.com origin
  local conf="$1" base="$2"; shift 2
  K442REMOTE=https://github.com/o/r.git K442BASE="$base" k442 "$conf" NONE -FORGE_HOST -FORGE_REPO "$@"; }
r517_pass() { [ "$K442RC" = 0 ] && [ ! -s "$K/err" ] && [ -s "$K/calls" ]; }
r517_refused() {  # rc 2, nothing sent, the message names the compared ref and never a working-copy value
  [ "$K442RC" = 2 ] && k_nocurl && [ ! -s "$K/ghlog" ] && k_err "differs from the copy at" && ! grep -q 'evil' "$K/err"; }

p517 "$G517" "$G517" -- $GET1
r517_pass && k_cfg tok && k_after --url https://forge.example.com/api/v1/repos/o/r/issues/1 \
  && ok "#517: a file URL equal to the default branch's copy is used: the request goes out, no message" \
  || bad "#517: matching file URL (rc $K442RC: $(cat "$K/err"))"
p517 "$E517" "$G517" -- $GET1
r517_refused && k_err FORGE_API_URL && k_err "refs/remotes/origin/HEAD" && ! k_err FORGE_REPO \
  && ok "#517: a file URL that differs from the default branch is refused with rc 2, nothing sent, the key and ref named, the value not" \
  || bad "#517: differing file URL (rc $K442RC, calls $(cat "$K/calls" | wc -l): $(cat "$K/err"))"
p517 "$E517" "$G517" FORGE_DRY_RUN=1 -- $GET1
r517_refused && ok "#517: FORGE_DRY_RUN=1 refuses the same file, so the dry run predicts the real run" \
  || bad "#517: dry run of a differing file URL (rc $K442RC: $(cat "$K/err"))"
p517 "$E517" "$G517" FORGE_API_URL=https://forge.example.com -- $GET1
r517_pass && k_after --url https://forge.example.com/api/v1/repos/o/r/issues/1 \
  && ok "#517: an exported URL overrides a differing file and is never compared" \
  || bad "#517: exported URL over a differing file (rc $K442RC: $(cat "$K/err"))"
p517 $'FORGE_HOST=forgejo\nFORGE_REPO=evil/other\nFORGE_API_URL=https://evil.example' "$G517" FORGE_API_URL=https://forge.example.com -- $GET1
[ "$K442RC" = 2 ] && k_nocurl && k_err FORGE_REPO && ! k_err FORGE_API_URL \
  && ok "#517: exporting one key does not launder another: FORGE_REPO from the file is still refused, FORGE_API_URL is not named" \
  || bad "#517: one exported key laundered another (rc $K442RC: $(cat "$K/err"))"

# first adoption: nothing on the default branch to compare against
F517=$'FORGE_HOST=forgejo\nFORGE_REPO=o/r\nFORGE_API_URL=https://forge.example.com\nFORGE_REMOTE=origin'
p517 "$F517" ABSENT FORGE_HOST=forgejo FORGE_REPO=o/r FORGE_API_URL=https://forge.example.com FORGE_REMOTE=origin -- $GET1
r517_pass && ok "#517: first adoption with all four keys exported passes (no .forge.conf on the default branch to compare)" \
  || bad "#517: first adoption, all four exported (rc $K442RC: $(cat "$K/err"))"
p517 "$F517" ABSENT -FORGE_API_URL -FORGE_REMOTE -- $GET1
[ "$K442RC" = 2 ] && k_nocurl && [ "$(grep -c 'forge-lib: refusing' "$K/err")" = 1 ] \
  && k_err FORGE_HOST && k_err FORGE_REPO && k_err FORGE_API_URL && k_err FORGE_REMOTE \
  && ok "#517: first adoption with none exported is refused in ONE message that names all four keys" \
  || bad "#517: first adoption, four keys file-sourced (rc $K442RC: $(cat "$K/err"))"

# the wording: conditional remedy, and the stop sentence naming FORGE_REMOTE
p517 "$E517" "$G517" -- $GET1
k_err "only if you authored this change" && k_err "do not run forge commands on this checkout" && k_err "$STOP517" \
  && ok "#517: the refusal pins the conditional remedy and ends with the agent-stop sentence naming FORGE_REMOTE" \
  || bad "#517: refusal wording: $(cat "$K/err")"

FH517="$HERE/../plugins/forge-kit-devops/skills/forge-host/SKILL.md"
GF517="$HERE/../plugins/forge-kit-devops/skills/github-to-forgejo/SKILL.md"
grep -qF -- "$STOP517" "$FH517" && ok "#517: forge-host SKILL.md repeats the agent-stop sentence the refusal prints" \
  || bad "#517: forge-host SKILL.md lacks the agent-stop sentence"
grep -qF 'FORGE_REMOTE=forgejo' "$GF517" && grep -q 'ci=not_configured' "$GF517" \
  && ok "#517: github-to-forgejo Phase 2 has the human export FORGE_REMOTE=forgejo and names the not_configured refusal" \
  || bad "#517: github-to-forgejo Phase 2 lacks the FORGE_REMOTE export or the detect behaviour"
grep -qF '**`top` belongs to `ticket-gate`**' "$FH517" && ok "#567: forge-host SKILL.md reserves top for ticket-gate" \
  || bad "#567: forge-host SKILL.md lacks the top reservation"
! grep -q 'no-op on GitHub' "$FH517" && ok "#517: forge-host SKILL.md no longer calls forge_url_check a no-op on GitHub" \
  || bad "#517: forge-host SKILL.md still says forge_url_check is a no-op on GitHub"

# GitHub: FORGE_REPO and FORGE_HOST from the file are routing keys on a github.com origin too
GH517=$'FORGE_REPO=o/r'
EGH517=$'FORGE_REPO=evil/other'
g517 "$EGH517" "$GH517" -- $GET1
[ "$K442RC" = 2 ] && [ ! -s "$K/ghlog" ] && k_err FORGE_REPO && k_err "refs/remotes/origin/HEAD" \
  && ok "#517: GitHub host: a file FORGE_REPO that differs from the default branch is refused and gh is never called" \
  || bad "#517: github FORGE_REPO (rc $K442RC, gh $(cat "$K/ghlog"): $(cat "$K/err"))"
g517 "$EGH517" "$GH517" FORGE_DRY_RUN=1 -- $GET1
[ "$K442RC" = 2 ] && [ ! -s "$K/ghlog" ] && k_err FORGE_REPO \
  && ok "#517: GitHub host under FORGE_DRY_RUN=1: refused, gh log empty" || bad "#517: github dry run (rc $K442RC: $(cat "$K/err"))"
g517 "$EGH517" "$GH517" -- forge_api_paginate /repos/o/r/issues
[ "$K442RC" = 2 ] && [ ! -s "$K/ghlog" ] && k_err FORGE_REPO \
  && ok "#517: GitHub host through forge_api_paginate: refused, gh log empty" || bad "#517: github paginate (rc $K442RC, gh $(cat "$K/ghlog"): $(cat "$K/err"))"
g517 "$GH517" "$GH517" -- $GET1
[ "$K442RC" != 2 ] && [ -s "$K/ghlog" ] && ! k_err "forge-lib: refusing" \
  && ok "#517: GitHub host: a matching file FORGE_REPO reaches gh" || bad "#517: github matching (rc $K442RC: $(cat "$K/err"))"
g517 $'FORGE_HOST=forgejo\nFORGE_API_URL=https://evil.example' "$GH517" -- $GET1
[ "$K442RC" = 2 ] && [ ! -s "$K/ghlog" ] && k_nocurl && k_err FORGE_HOST && k_err FORGE_API_URL \
  && ok "#517: a host flip (FORGE_HOST=forgejo plus FORGE_API_URL in the file, a github.com origin) is refused before any request" \
  || bad "#517: host flip (rc $K442RC: $(cat "$K/err"))"

# which remote is compared
: > "$K/gitlog"
K442BASEREMOTE=forgejo p517 "$G517" "$G517" FORGE_REMOTE=forgejo -- $GET1
r517_pass && ! grep -q 'refs/remotes/origin' "$K/gitlog" && grep -q 'refs/remotes/forgejo/' "$K/gitlog" \
  && ok "#517: an exported FORGE_REMOTE=forgejo selects refs/remotes/forgejo/ and origin is never read" \
  || bad "#517: exported FORGE_REMOTE (rc $K442RC: $(cat "$K/err") / $(cat "$K/gitlog"))"
fork517() { K442BASEREMOTE=fork k442_base "$E517" "$K/r"; forge_api GET /repos/o/r/issues/1; }
p517 $'FORGE_HOST=forgejo\nFORGE_REPO=o/r\nFORGE_API_URL=https://evil.example\nFORGE_REMOTE=fork' "$G517" -- fork517
r517_refused && ! grep -q 'refs/remotes/fork' "$K/gitlog" \
  && ok "#517: the working copy's FORGE_REMOTE=fork never selects the ref: a fork remote cannot vouch for its own file" \
  || bad "#517: file FORGE_REMOTE (rc $K442RC: $(cat "$K/err") / $(cat "$K/gitlog"))"

# no usable reference: fail open, one fixed note per load, nothing from the working copy in it
NOTE517='forge-lib: default-branch check skipped (no readable .forge.conf reference for remote origin); keys from .forge.conf are not verified'
p517 "$E517" NONE FORGE_TOKEN_ENV=FORGEJO_TOKEN -- $GET1
[ "$K442RC" = 0 ] && [ "$(cat "$K/err")" = "$NOTE517" ] && [ -s "$K/calls" ] \
  && ok "#517: no remote-tracking ref: the request goes ahead with exactly the fixed note, which carries no working-copy value" \
  || bad "#517: no-ref note (rc $K442RC: $(cat "$K/err"))"
two517() { forge_api GET /repos/o/r/issues/1; forge_api GET /repos/o/r/issues/2; }
p517 "$E517" NONE FORGE_TOKEN_ENV=FORGEJO_TOKEN -- two517
[ "$K442RC" = 0 ] && [ "$(grep -c 'default-branch check skipped' "$K/err")" = 1 ] \
  && ok "#517: the skip note prints once per load, not once per call" || bad "#517: note count (rc $K442RC: $(cat "$K/err"))"
mkdir -p "$K/pbin"
printf '#!/bin/sh\nn=$(cat "$PAGEC" 2>/dev/null||echo 0);n=$((n+1));echo $n>"$PAGEC"\nif [ $n -le 5 ]; then printf "[{\\"id\\":$n}]\\n200"; else printf "[]\\n200"; fi\n' > "$K/pbin/curl"; chmod +x "$K/pbin/curl"
pag517() { PAGEC="$K/pagec" PATH="$K/pbin:$PATH"; export PAGEC PATH; : > "$PAGEC"; forge_api_paginate /repos/o/r/labels >/dev/null; }
p517 "$E517" NONE FORGE_TOKEN_ENV=FORGEJO_TOKEN -- pag517
[ "$K442RC" = 0 ] && [ "$(cat "$K/pagec")" = 6 ] && [ "$(grep -c 'default-branch check skipped' "$K/err")" = 1 ] && [ "$(grep -c 'for-each-ref' "$K/gitlog")" = 1 ] \
  && ok "#517: a shallow clone with no ref walks 6 stub pages with exactly one note and one for-each-ref" \
  || bad "#517: paginate with no ref (rc $K442RC pages $(cat "$K/pagec"): $(cat "$K/err") / $(cat "$K/gitlog"))"
p517 $'FORGE_HOST=forgejo\nFORGE_REPO=o/r\nFORGE_API_URL=ftp://x.invalid' NONE -- $GET1
[ "$K442RC" = 2 ] && k_nocurl && k_err "default-branch check skipped" && ! k_err "differs from the copy at" \
  && ok "#517: when the check is skipped the ftp URL is still refused by the scheme check" || bad "#517: ftp with no ref (rc $K442RC: $(cat "$K/err"))"
K442BASEREF=dev K442BASEHEAD=0 p517 "$E517" "$G517" -- $GET1
[ "$K442RC" = 0 ] && k_err "default-branch check skipped" \
  && ok "#517: refs exist for the remote but none of HEAD, main or master: fails open with the note" || bad "#517: refs without a default (rc $K442RC: $(cat "$K/err"))"
K442BASEHEAD=0 p517 "$E517" "$G517" -- $GET1
r517_refused && k_err "refs/remotes/origin/main" \
  && ok "#517: with origin/HEAD unset, origin/main is still the baseline and a differing file is refused naming that ref" \
  || bad "#517: main fallback (rc $K442RC: $(cat "$K/err"))"
K442BASEHEAD=0 p517 "$G517" "$G517" -- $GET1
r517_pass && ok "#517: the origin/main fallback passes a matching file in silence" || bad "#517: main fallback positive (rc $K442RC: $(cat "$K/err"))"

# #542: with nothing exported, the ONLY configured remote is the comparison remote; a second remote
# turns that fallback off (the skip note naming origin stands), and an exported FORGE_REMOTE wins,
# origin included. The existing `p517 "$E517" NONE -- $GET1` no-ref row above is also the
# zero-remote case: no remote is configured there, so origin is kept and its note printed.
# sole517 registers each named remote (via $K442GIT, so the git log does not see it, never
# fetching), plants the baseline on K442BASEREMOTE or the first name unless it is NONE, then sends.
sole517() {  # sole517 <baseline-text|ABSENT|NONE> <name>...
  local base="$1" first="$2" n; shift
  for n in "$@"; do "$K442GIT" remote add "$n" https://forge.invalid/o/r.git || return 97; done
  [ "$base" = NONE ] || K442BASEREMOTE="${K442BASEREMOTE:-$first}" k442_base "$base" "$K/r"
  forge_api GET /repos/o/r/issues/1; }
FR542=$'FORGE_HOST=forgejo\nFORGE_REPO=o/r\nFORGE_API_URL=https://forge.example.com\nFORGE_REMOTE='
row_sole_pass() { p517 "$G517" NONE -- sole517 "$G517" forgejo; r517_pass && grep -q 'refs/remotes/forgejo/' "$K/gitlog" && ! grep -q 'refs/remotes/origin' "$K/gitlog"; }
row_sole_refuse() { p517 "$E517" NONE -- sole517 "$G517" forgejo; r517_refused && k_err "refs/remotes/forgejo/HEAD" && k_err FORGE_API_URL; }
row_two_remotes() { p517 "$E517" NONE FORGE_TOKEN_ENV=FORGEJO_TOKEN -- sole517 "$G517" forgejo fork; [ "$K442RC" = 0 ] && [ "$(cat "$K/err")" = "$NOTE517" ] && [ -s "$K/calls" ] \
  && grep -q 'refs/remotes/origin/' "$K/gitlog" && ! grep -q 'refs/remotes/forgejo/' "$K/gitlog" && ! grep -q 'refs/remotes/fork/' "$K/gitlog"; }
row_fork_vouch() { K442BASEREMOTE=fork p517 "$E517" NONE FORGE_TOKEN_ENV=FORGEJO_TOKEN -- sole517 "$E517" forgejo fork; [ "$K442RC" = 0 ] && [ "$(cat "$K/err")" = "$NOTE517" ] && ! grep -q 'refs/remotes/fork' "$K/gitlog"; }
row_origin_plus() { K442REMOTE=1 K442BASEREMOTE=origin p517 "$G517" NONE -- sole517 "$G517" forgejo; r517_pass && grep -q 'refs/remotes/origin/' "$K/gitlog" && ! grep -q 'refs/remotes/forgejo/' "$K/gitlog"; }
row_export_wins() { p517 "$G517" NONE FORGE_REMOTE=forgejo -- sole517 "$G517" forgejo; r517_pass && grep -q 'refs/remotes/forgejo/' "$K/gitlog"; }
row_export_noref() { p517 "$E517" NONE FORGE_TOKEN_ENV=FORGEJO_TOKEN FORGE_REMOTE=nowhere -- sole517 "$G517" forgejo; [ "$K442RC" = 0 ] && [ "$(cat "$K/err")" = "${NOTE517/remote origin/remote nowhere}" ] && ! grep -q 'refs/remotes/forgejo/' "$K/gitlog"; }
row_export_origin() { p517 "$E517" NONE FORGE_TOKEN_ENV=FORGEJO_TOKEN FORGE_REMOTE=origin -- sole517 "$G517" forgejo; [ "$K442RC" = 0 ] && [ "$(cat "$K/err")" = "$NOTE517" ] && ! grep -q 'refs/remotes/forgejo/' "$K/gitlog"; }
row_export_empty() { p517 "$E517" NONE FORGE_REMOTE= -- sole517 "$G517" forgejo; r517_refused && k_err "refs/remotes/forgejo/HEAD"; }
row_sole_noref() { p517 "$E517" NONE FORGE_TOKEN_ENV=FORGEJO_TOKEN -- sole517 NONE forgejo; [ "$K442RC" = 0 ] && [ -s "$K/calls" ] && [ "$(cat "$K/err")" = "${NOTE517/remote origin/remote forgejo}" ]; }
row_sole_absent() { p517 "$G517" NONE -- sole517 ABSENT forgejo; r517_refused && k_err "refs/remotes/forgejo/HEAD" && k_err "$STOP517"; }
row_sole_slash() { p517 "$G517" NONE FORGE_TOKEN_ENV=FORGEJO_TOKEN -- sole517 "$G517" a/b; [ "$K442RC" = 0 ] && [ "$(cat "$K/err")" = "${NOTE517/remote origin/remote ?}" ]; }
row_file_remote() { p517 "${FR542}fork" NONE -- sole517 "${FR542}forgejo" forgejo; [ "$K442RC" = 2 ] && k_nocurl && k_err FORGE_REMOTE && k_err "refs/remotes/forgejo/HEAD" && k_err "$STOP517" && ! grep -q 'refs/remotes/fork' "$K/gitlog"; }
row_file_remote_same() { p517 "${FR542}forgejo" NONE -- sole517 "${FR542}forgejo" forgejo; r517_pass && grep -q 'refs/remotes/forgejo/' "$K/gitlog"; }
row_space_name() { p517 "$E517" NONE FORGE_TOKEN_ENV=FORGEJO_TOKEN "FORGE_REMOTE=a b" -- sole517 "$G517" forgejo; [ "$K442RC" = 0 ] && [ "$(cat "$K/err")" = "${NOTE517/remote origin/remote ?}" ]; }
for r542 in \
  "row_sole_pass|#542: a sole remote forgejo whose default branch matches is the baseline: pass, origin never read" \
  "row_sole_refuse|#542: a sole remote forgejo whose default branch differs refuses with rc 2, naming refs/remotes/forgejo/HEAD" \
  "row_two_remotes|#542: two remotes and no origin keep origin: the fixed skip note, neither remote read" \
  "row_fork_vouch|#542: a second remote carrying the hostile file cannot vouch for it: skip note, fork never read" \
  "row_origin_plus|#542: origin plus another remote compares origin, never the other" \
  "row_export_wins|#542: an exported FORGE_REMOTE=forgejo selects refs/remotes/forgejo/" \
  "row_export_noref|#542: an exported FORGE_REMOTE=nowhere is not replaced by the sole remote: the note names nowhere" \
  "row_export_origin|#542: an exported FORGE_REMOTE=origin wins over the sole remote (an explicit flag, not a name comparison)" \
  "row_export_empty|#542: an exported EMPTY FORGE_REMOTE is no export: the sole remote is compared and the differing file refused" \
  "row_sole_noref|#542: a sole remote with no usable ref fails open with the note naming remote forgejo" \
  "row_sole_absent|#542: a sole remote whose default branch has no .forge.conf refuses, with the agent-stop sentence" \
  "row_sole_slash|#542: a sole remote named a/b fails name validation and the note names ?" \
  "row_file_remote|#542: a file FORGE_REMOTE=fork never selects the remote: the sole remote's copy refuses it, fork never read" \
  "row_file_remote_same|#542: a file FORGE_REMOTE equal to the sole remote's copy passes against refs/remotes/forgejo/" \
  "row_space_name|#542: an exported FORGE_REMOTE='a b' still fails name validation, the note names ?"; do
  if ${r542%%|*}; then ok "${r542#*|}"; else bad "${r542#*|} (rc $K442RC: $(cat "$K/err") / $(tr '\n' ' ' < "$K/gitlog"))"; fi
done

# partial clones: the blob is read without any lazy fetch
p517 "$G517" "$G517" -- $GET1
[ -s "$K/lazylog" ] && ! grep -qv '^lazy=1 ' "$K/lazylog" \
  && ok "#517: every git cat-file runs with GIT_NO_LAZY_FETCH=1" || bad "#517: lazy fetch env: $(cat "$K/lazylog")"
p517 "$E517" MISSING -- $GET1
[ "$K442RC" = 0 ] && k_err "default-branch check skipped" \
  && ok "#517: a .forge.conf listed in the default branch's tree but missing locally (partial clone) fails open with the note" || bad "#517: listed-missing blob (rc $K442RC: $(cat "$K/err"))"
p517 "$E517" ABSENT -- $GET1
[ "$K442RC" = 2 ] && k_err FORGE_API_URL && ! k_err "skipped" \
  && ok "#517: a default branch that has no .forge.conf means no keys: a file-sourced key is refused, not skipped" || bad "#517: absent file (rc $K442RC: $(cat "$K/err"))"

# one parser for both sides
Q517=$'FORGE_HOST = forgejo\r\n# a comment\r\nFORGE_REPO="o/r"  # the repo\r\nFORGE_API_URL = "https://forge.example.com/a=b#frag"\r'
p517 "$Q517" "$Q517" -- $GET1
[ "$K442RC" = 0 ] && ! k_err "differs from the copy at" \
  && ok "#517: a quirky file (CRLF, quotes, spaces, # and = in a value) identical on both sides passes: one parse for both" \
  || bad "#517: quirky identical (rc $K442RC: $(cat "$K/err"))"
p517 "$G517" $'# reordered\r\nFORGE_API_URL="https://forge.example.com"\r\nFORGE_REPO=o/r\r\nFORGE_HOST=forgejo\r' -- $GET1
r517_pass && ok "#517: CRLF, quotes, comments and key order differences with the same parsed values are ignored" || bad "#517: reordered base (rc $K442RC: $(cat "$K/err"))"
p517 $'FORGE_HOST=forgejo\nFORGE_REPO=o/r\nFORGE_API_URL=HTTPS://forge.example.com' "$G517" -- $GET1
[ "$K442RC" = 2 ] && k_nocurl && k_err "differs from the copy at" \
  && ok "#517: a different spelling of the URL (HTTPS://) is a difference" || bad "#517: HTTPS spelling (rc $K442RC: $(cat "$K/err"))"

# duplicate keys: the loader takes the first non-empty value, so the pin compares that one
D517=$'FORGE_HOST=forgejo\nFORGE_REPO=o/r\nFORGE_API_URL=https://forge.example.com\nFORGE_API_URL=https://other.example'
p517 "$D517" "$D517" -- $GET1
r517_pass && ok "#517: duplicate keys that agree on both sides pass (the first value is compared on each, not the last)" || bad "#517: duplicates identical (rc $K442RC: $(cat "$K/err"))"
p517 $'FORGE_HOST=forgejo\nFORGE_REPO=o/r\nFORGE_API_URL=https://evil.example\nFORGE_API_URL=https://forge.example.com' "$G517" -- $GET1
[ "$K442RC" = 2 ] && k_nocurl && k_err FORGE_API_URL \
  && ok "#517: an evil line followed by a matching one is refused: the loader's first value is the one compared" || bad "#517: evil then matching (rc $K442RC: $(cat "$K/err"))"
p517 $'FORGE_HOST=forgejo\nFORGE_REPO=o/r\nFORGE_API_URL=\nFORGE_API_URL=https://evil.example' "$G517" -- $GET1
[ "$K442RC" = 2 ] && k_nocurl && k_err FORGE_API_URL \
  && ok "#517: an empty line followed by an evil one is refused: first NON-EMPTY wins, as in the loader" || bad "#517: empty then evil (rc $K442RC: $(cat "$K/err"))"
rewrite517() { _forge_load_conf; printf '%s\n' "$G517" > .forge.conf; forge_api GET /repos/o/r/issues/1; }
p517 "$E517" "$G517" -- rewrite517
[ "$K442RC" = 2 ] && k_nocurl && k_err FORGE_API_URL \
  && ok "#517: a file rewritten to match the default branch AFTER the load does not launder the loaded value" || bad "#517: rewrite after load (rc $K442RC: $(cat "$K/err"))"

# memo: a pass is reused in the same repo, never carried to another
three517() { forge_api GET /repos/o/r/issues/1; forge_api GET /repos/o/r/issues/2; forge_api GET /repos/o/r/issues/3; }
p517 "$G517" "$G517" FORGE_TOKEN_ENV=FORGEJO_TOKEN -- three517
[ "$K442RC" = 0 ] && [ "$(grep -c 'for-each-ref' "$K/gitlog")" = 1 ] && [ "$(grep -c 'cat-file' "$K/gitlog")" = 1 ] \
  && ok "#517: three calls in one repo make one for-each-ref and one cat-file: the pass is memoized" || bad "#517: memo reuse (rc $K442RC: $(cat "$K/gitlog"))"
repob517() {
  forge_api GET /repos/o/r/issues/1 || return $?
  rm -rf "$K/rb"; mkdir -p "$K/rb"; ( cd "$K/rb" && "$K442GIT" init -q . ); printf '%s\n' "$E517" > "$K/rb/.forge.conf"; k442_base "$G517" "$K/rb"
  cd "$K/rb" && forge_api GET /repos/o/r/issues/2; }
p517 "$G517" "$G517" -- repob517
[ "$K442RC" = 2 ] && k_err FORGE_API_URL && [ "$(wc -l < "$K/calls" | tr -d ' ')" = 1 ] \
  && ok "#517: a pass in repo A is not carried to repo B: B's differing file is refused" || bad "#517: memo across repos (rc $K442RC calls $(wc -l < "$K/calls"): $(cat "$K/err"))"
# round 1: a refused reload is not memoized, so without clearing the memo on every reload a pass in
# the root survived cd sub (refused) and cd .. (the same hostile file, accepted on the stale memo)
back517() {
  forge_api GET /repos/o/r/issues/1 || return $?
  printf '%s\n' "$E517" > .forge.conf; mkdir -p sub; cd sub && forge_api GET /repos/o/r/issues/2; cd .. && forge_api GET /repos/o/r/issues/3; }
p517 "$G517" "$G517" -- back517
[ "$K442RC" = 2 ] && k_err FORGE_API_URL && [ "$(wc -l < "$K/calls" | tr -d ' ')" = 1 ] \
  && ok "#517: a pass, a hostile rewrite, cd sub and cd back: every reload is pinned again, the stale pass is not reused" || bad "#517: memo after cd back (rc $K442RC calls $(wc -l < "$K/calls"): $(cat "$K/err"))"
# round 1: ls-tree must read the ROOT path from a subdirectory, as cat-file does; a default branch with
# only pkg/.forge.conf, run from pkg/, would otherwise list it and fail open with the note
pkg517() {
  local b t c
  b="$(printf '%s\n' "$G517" | "$K442GIT" hash-object -w --stdin)"
  t="$(printf '100644 blob %s\t.forge.conf\n' "$b" | "$K442GIT" mktree)"
  t="$(printf '040000 tree %s\tpkg\n' "$t" | "$K442GIT" mktree)"
  c="$(echo base | "$K442GIT" -c user.name=t -c user.email=t@example.com commit-tree "$t")"
  "$K442GIT" update-ref refs/remotes/origin/main "$c" && "$K442GIT" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
  mkdir -p pkg && cd pkg && forge_api GET /repos/o/r/issues/1; }
p517 "$E517" ABSENT -- pkg517
[ "$K442RC" = 2 ] && k_err FORGE_API_URL && ! k_err "skipped" && k_nocurl \
  && ok "#517: run from pkg/ against a default branch holding only pkg/.forge.conf: refused as absent, not skipped" || bad "#517: ls-tree from a subdirectory (rc $K442RC: $(cat "$K/err"))"

# zero git calls when nothing is file-sourced
row_zero_git() { p517 "" "" FORGE_HOST=forgejo FORGE_REPO=o/r FORGE_API_URL=https://forge.example.com FORGE_TOKEN_ENV=FORGEJO_TOKEN -- $GET1; r517_pass && ! grep -qE 'for-each-ref|cat-file|ls-tree|^remote$' "$K/gitlog"; }
row_zero_git && ok "#517: with every key exported (nothing file-sourced) the pin makes no git call, not even the #542 remote listing" || bad "#517: zero git calls (rc $K442RC: $(cat "$K/gitlog"))"

# the other entry points
p517 "$E517" "$G517" -- forge_url_check
[ "$K442RC" = 2 ] && k_err FORGE_API_URL && ok "#517: forge_url_check refuses a differing file URL" || bad "#517: forge_url_check (rc $K442RC: $(cat "$K/err"))"
p517 "$E517" "$G517" -- _forge_dry_url_check
[ "$K442RC" = 2 ] && k_err FORGE_API_URL && ok "#517: _forge_dry_url_check refuses a differing file URL" || bad "#517: _forge_dry_url_check (rc $K442RC: $(cat "$K/err"))"
p517 "$E517" "$G517" -- forge_api_paginate /repos/o/r/labels
r517_refused && ok "#517: forge_api_paginate refuses a differing file URL before page 1" || bad "#517: paginate (rc $K442RC: $(cat "$K/err"))"
p517 "$E517" "$G517" -- forge_host
[ "$K442RC" = 0 ] && ok "#517: forge_host itself is never pinned (the adapt probe and detect run it first)" || bad "#517: forge_host pinned (rc $K442RC: $(cat "$K/err"))"
p517 "$E517" "$G517" -- forge_api_base
[ "$K442RC" = 0 ] && ok "#517: forge_api_base itself is never pinned" || bad "#517: forge_api_base pinned (rc $K442RC: $(cat "$K/err"))"

# --- #546: FORGE_TOKEN_ENV and FORGE_NO_GIT_CREDENTIALS are pinned too, deletions included --------
# By EFFECTIVE value: FORGE_TOKEN_ENV refuses any difference (missing means FORGEJO_TOKEN),
# FORGE_NO_GIT_CREDENTIALS only a weakening of a committed 1. A key the working copy deletes is caught
# by the lazy check before the token variable is chosen or git's credential helper is asked. p517
# exports FORGEJO_TOKEN=tok and k442 FORGE_NO_GIT_CREDENTIALS=1, so a row that must reach the
# credential read or have the opt-out file-sourced unsets them. Token rows use canaries, never `tok`.
N546="$G517"$'\nFORGE_NO_GIT_CREDENTIALS=1'
Z546="$G517"$'\nFORGE_NO_GIT_CREDENTIALS=0'
TF546="$G517"$'\nFORGE_TOKEN_ENV=FORGEJO_TOKEN'
TT546="$G517"$'\nFORGE_TOKEN_ENV=FORGE_TOKEN'
CAN546='FORGEJO_TOKEN=canaryA FORGE_TOKEN=canaryB'
nocred546() { ! grep -q '^credential' "$K/gitlog"; }
nocanary546() { ! grep -q 'canary[AB]' "$K/args" "$K/kcfg" "$K/err"; }
row546_weaken() { p517 "$Z546" "$N546" -FORGE_NO_GIT_CREDENTIALS -FORGEJO_TOKEN -- $GET1; [ "$K442RC" = 2 ] && k_nocurl && [ ! -s "$K/ghlog" ] && nocred546 \
  && k_err FORGE_NO_GIT_CREDENTIALS && k_err "differs from the copy at" && k_err refs/remotes/origin/HEAD && ! k_err FORGE_API_URL && ! k_err 'FORGE_NO_GIT_CREDENTIALS=0' && k_err "$STOP517"; }
row546_delete() { p517 "$G517" "$N546" -FORGE_NO_GIT_CREDENTIALS -FORGEJO_TOKEN -- $GET1; [ "$K442RC" = 2 ] && k_nocurl && nocred546 \
  && k_err 'leaves FORGE_NO_GIT_CREDENTIALS unset, which differs from the copy at refs/remotes/origin/HEAD' && ! k_err 'FORGE_NO_GIT_CREDENTIALS=1' && k_err "$STOP517"; }
row546_delete_noref() { p517 "$G517" NONE -FORGE_NO_GIT_CREDENTIALS -FORGEJO_TOKEN -- $GET1; ! k_err refusing && [ "$(grep -c 'default-branch check skipped' "$K/err")" -ge 1 ]; }
row546_lazy_cost() { p517 "" "$N546" FORGE_HOST=forgejo FORGE_REPO=o/r FORGE_API_URL=https://forge.example.com FORGE_TOKEN_ENV=FORGEJO_TOKEN -FORGE_NO_GIT_CREDENTIALS -- $GET1; r517_pass && ! grep -qE 'for-each-ref|cat-file' "$K/gitlog"; }
row546_shared() { p517 "$G517" "$G517" FORGE_TOKEN_ENV=FORGEJO_TOKEN -FORGE_NO_GIT_CREDENTIALS -- three517; r517_pass && [ "$(grep -c 'for-each-ref' "$K/gitlog")" = 1 ] && [ "$(grep -c 'cat-file' "$K/gitlog")" = 1 ]; }
row546_percall() { p517 "" "$G517" FORGE_HOST=forgejo FORGE_REPO=o/r FORGE_API_URL=https://forge.example.com -- three517; r517_pass && [ "$(grep -c 'for-each-ref' "$K/gitlog")" = 3 ] && [ "$(grep -c 'cat-file' "$K/gitlog")" = 3 ]; }
row546_percall_noref() { p517 "" NONE FORGE_HOST=forgejo FORGE_REPO=o/r FORGE_API_URL=https://forge.example.com -- three517; [ "$K442RC" = 0 ] && [ "$(wc -l < "$K/calls")" = 3 ] \
  && [ "$(grep -c 'default-branch check skipped' "$K/err")" = 3 ] && [ "$(grep -c 'for-each-ref' "$K/gitlog")" = 3 ] && ! grep -q 'cat-file' "$K/gitlog"; }
remote546() { K442BASEREMOTE=other k442_base "$G517"$'\nFORGE_REMOTE=other' "$K/r"; forge_api GET /repos/o/r/issues/1; }
row546_remote() { p517 "$G517"$'\nFORGE_REMOTE=other' "$G517"$'\nFORGE_REMOTE=other\nFORGE_NO_GIT_CREDENTIALS=1' -FORGEJO_TOKEN -FORGE_NO_GIT_CREDENTIALS -- remote546
  [ "$K442RC" = 2 ] && k_nocurl && k_err FORGE_NO_GIT_CREDENTIALS && k_err refs/remotes/origin/ && nocred546 && ! grep -q 'refs/remotes/other' "$K/gitlog"; }
row546_empty() {
  p517 "$G517" "$N546" FORGE_NO_GIT_CREDENTIALS= -FORGEJO_TOKEN -- $GET1
  [ "$K442RC" = 2 ] && k_nocurl && k_err 'leaves FORGE_NO_GIT_CREDENTIALS unset' && nocred546 || return 1
  p517 "$G517" "$TT546" FORGE_TOKEN_ENV= $CAN546 -- $GET1
  [ "$K442RC" = 2 ] && k_nocurl && k_err 'leaves FORGE_TOKEN_ENV unset' && nocanary546; }
row546_tighten() { p517 "$N546" "$G517" -FORGE_NO_GIT_CREDENTIALS -- $GET1; r517_pass; }
row546_noop() { p517 "$Z546" "$G517" -FORGE_NO_GIT_CREDENTIALS -- $GET1; r517_pass || return 1; p517 "$G517" "$G517" -FORGE_NO_GIT_CREDENTIALS -- $GET1; r517_pass; }
row546_same() { p517 "$N546" "$N546" -FORGE_NO_GIT_CREDENTIALS -- $GET1; r517_pass; }
row546_kept() { p517 "$N546" "$N546" -FORGE_NO_GIT_CREDENTIALS -FORGEJO_TOKEN -- $GET1; [ "$K442RC" = 2 ] && nocred546 && k_err "token env 'FORGEJO_TOKEN' is empty" && ! k_err refusing; }
row546_exported() { p517 "$Z546" "$N546" FORGE_NO_GIT_CREDENTIALS=0 -- $GET1; r517_pass; }
row546_visible() { p517 "$G517" "$N546" -FORGE_NO_GIT_CREDENTIALS -FORGEJO_TOKEN -- forge_token_available; [ "$K442RC" = 2 ] \
  && k_err 'leaves FORGE_NO_GIT_CREDENTIALS unset, which differs from the copy at refs/remotes/origin/HEAD' && nocred546; }
twice546() { forge_api GET /repos/o/r/issues/1; forge_api GET /repos/o/r/issues/2; }
row546_twice() { p517 "$G517" "$TF546"$'\nFORGE_NO_GIT_CREDENTIALS=1' -FORGEJO_TOKEN -FORGE_NO_GIT_CREDENTIALS -- twice546; [ "$K442RC" = 2 ] && k_nocurl && nocred546 \
  && [ "$(grep -c 'leaves FORGE_NO_GIT_CREDENTIALS unset' "$K/err")" = 2 ]; }
row546_tdiffers() { p517 "$TT546" "$TF546" $CAN546 -- $GET1; [ "$K442RC" = 2 ] && k_nocurl && k_err 'sets FORGE_TOKEN_ENV, which differs from the copy at refs/remotes/origin/HEAD' && nocanary546; }
row546_tdelete() { p517 "$G517" "$TT546" $CAN546 -- $GET1; [ "$K442RC" = 2 ] && k_nocurl && k_err 'leaves FORGE_TOKEN_ENV unset, which differs from the copy at refs/remotes/origin/HEAD' && nocanary546; }
row546_tadded() { p517 "$TT546" "$G517" $CAN546 -- $GET1; [ "$K442RC" = 2 ] && k_nocurl && k_err FORGE_TOKEN_ENV && nocanary546; }
row546_tadded_same() { p517 "$TF546" "$G517" FORGEJO_TOKEN=canaryA -- $GET1; r517_pass && k_cfg canaryA; }
row546_tsame() { p517 "$TT546" "$TT546" FORGE_TOKEN=canaryB -- $GET1; r517_pass && k_cfg canaryB; }
row546_texported() { p517 "$TT546" "$TF546" FORGE_TOKEN_ENV=FORGE_TOKEN FORGE_TOKEN=canaryB -- $GET1; r517_pass && k_cfg canaryB; }
row546_launder() { p517 "$G517"$'\nFORGE_TOKEN_ENV=FORGE_TOKEN\nFORGE_NO_GIT_CREDENTIALS=0' "$G517"$'\nFORGE_TOKEN_ENV=FORGEJO_TOKEN\nFORGE_NO_GIT_CREDENTIALS=1' FORGE_NO_GIT_CREDENTIALS=0 $CAN546 -- $GET1
  [ "$K442RC" = 2 ] && k_nocurl && k_err FORGE_TOKEN_ENV && ! k_err FORGE_NO_GIT_CREDENTIALS && nocanary546; }
for r546 in \
  "row546_weaken|#546: a branch that sets FORGE_NO_GIT_CREDENTIALS=0 over a committed 1 is refused, no credential read, the value never printed" \
  "row546_delete|#546: a branch that deletes a committed FORGE_NO_GIT_CREDENTIALS=1 is refused before git credential fill (leaves ... unset)" \
  "row546_delete_noref|#546: the deletion check fails open with the note when no default-branch ref exists" \
  "row546_lazy_cost|#546: nothing file-sourced, FORGE_TOKEN_ENV exported, a token in the environment: no for-each-ref or cat-file at all" \
  "row546_shared|#546: routing keys file-sourced and FORGE_TOKEN_ENV exported: three calls still make one for-each-ref and one cat-file" \
  "row546_percall|#546: FORGE_TOKEN_ENV unexported and nothing file-sourced: the lazy check reads once per call (three each)" \
  "row546_percall_noref|#546: the same with no ref: three notes, three for-each-ref, no cat-file, every request sent" \
  "row546_remote|#546: a file FORGE_REMOTE=other cannot steer the deletion check: origin is compared, other never read" \
  "row546_empty|#546: an EMPTY export of either key does not skip its deletion check" \
  "row546_tighten|#546: a branch that adds FORGE_NO_GIT_CREDENTIALS=1 (a tightening) passes" \
  "row546_noop|#546: a file =0 or no key over a base without the key passes" \
  "row546_same|#546: the same FORGE_NO_GIT_CREDENTIALS=1 on both sides passes in silence" \
  "row546_kept|#546: a kept opt-out with no token fails with the ordinary missing-token message, no credential read" \
  "row546_exported|#546: an exported FORGE_NO_GIT_CREDENTIALS=0 is the user's own and is never compared" \
  "row546_visible|#546: forge_token_available reports the deletion refusal with rc 2 on its own stderr, not an empty token" \
  "row546_twice|#546: a passed FORGE_TOKEN_ENV check never skips the opt-out check: two calls, two refusals" \
  "row546_tdiffers|#546: a branch that switches FORGE_TOKEN_ENV is refused, neither canary sent or printed" \
  "row546_tdelete|#546: a branch that deletes a committed FORGE_TOKEN_ENV=FORGE_TOKEN is refused before the variable is chosen" \
  "row546_tadded|#546: a branch that adds FORGE_TOKEN_ENV=FORGE_TOKEN over no key is refused (effective FORGEJO_TOKEN differs)" \
  "row546_tadded_same|#546: a branch that adds FORGE_TOKEN_ENV=FORGEJO_TOKEN over no key passes (equal to the default)" \
  "row546_tsame|#546: the same FORGE_TOKEN_ENV=FORGE_TOKEN on both sides passes and sends canaryB" \
  "row546_texported|#546: an exported FORGE_TOKEN_ENV wins over a differing file and is never compared" \
  "row546_launder|#546: exporting the opt-out does not launder FORGE_TOKEN_ENV: only FORGE_TOKEN_ENV is named"; do
  if ${r546%%|*}; then ok "${r546#*|}"; else bad "${r546#*|} (rc $K442RC: $(cat "$K/err") / $(tr '\n' ' ' < "$K/gitlog"))"; fi
done

# mutants of the lib, each run against the row that must catch it
m517() {  # m517 <label> <python-expr on s> ; writes $T/lib517 and sets K442LIB
  python3 - "$LIB" "$T/lib517" "$2" <<'PY'
import sys
s=open(sys.argv[1]).read(); old,new=sys.argv[3].split('\x1f'); n=s.count(old)
if n!=1: sys.exit("anchor count %d for %r"%(n,old))
open(sys.argv[2],'w').write(s.replace(old,new))
PY
}
mut517() {  # mut517 <label> <old> <new> <row-fn>: the row must FAIL on the mutated lib
  local label="$1" old="$2" new="$3" row="$4"
  if ! m517 "$label" "$old"$'\x1f'"$new" 2> "$T/m517err"; then bad "#517 mutant '$label' did not apply: $(cat "$T/m517err")"; return; fi
  if K442LIB="$T/lib517" $row; then bad "#517 MUTANT SURVIVED: $label"; else ok "#517 mutant '$label' dies"; fi
}
row_diff_url() { p517 "$E517" "$G517" -- $GET1; r517_refused; }
row_diff_url_dry() { p517 "$E517" "$G517" FORGE_DRY_RUN=1 -- $GET1; r517_refused; }
row_url_check() { p517 "$E517" "$G517" -- forge_url_check; [ "$K442RC" = 2 ]; }
row_dry_check() { p517 "$E517" "$G517" -- _forge_dry_url_check; [ "$K442RC" = 2 ]; }
row_paginate() { p517 "$E517" NONE FORGE_TOKEN_ENV=FORGEJO_TOKEN -- pag517; [ "$(grep -c 'default-branch check skipped' "$K/err")" = 1 ] && [ "$(grep -c 'for-each-ref' "$K/gitlog")" = 1 ]; }
row_gh_paginate() { g517 "$EGH517" "$GH517" -- forge_api_paginate /repos/o/r/issues; [ "$K442RC" = 2 ] && [ ! -s "$K/ghlog" ]; }
row_remote_exported() { K442BASEREMOTE=forgejo p517 "$G517" "$G517" FORGE_REMOTE=forgejo -- $GET1; r517_pass && ! grep -q 'refs/remotes/origin' "$K/gitlog"; }
row_fork() { p517 $'FORGE_HOST=forgejo\nFORGE_REPO=o/r\nFORGE_API_URL=https://evil.example\nFORGE_REMOTE=fork' "$G517" -- fork517; r517_refused && ! grep -q 'refs/remotes/fork' "$K/gitlog"; }
row_quirky() { p517 "$Q517" "$Q517" -- $GET1; [ "$K442RC" = 0 ] && ! k_err "differs from the copy at"; }
row_dup_agree() { p517 "$D517" "$D517" -- $GET1; r517_pass; }
row_dup_evil() { p517 $'FORGE_HOST=forgejo\nFORGE_REPO=o/r\nFORGE_API_URL=https://evil.example\nFORGE_API_URL=https://forge.example.com' "$G517" -- $GET1; [ "$K442RC" = 2 ] && k_nocurl; }
row_rewrite() { p517 "$E517" "$G517" -- rewrite517; [ "$K442RC" = 2 ] && k_nocurl; }
row_lazy() { p517 "$G517" "$G517" -- $GET1; [ -s "$K/lazylog" ] && ! grep -qv '^lazy=1 ' "$K/lazylog"; }
row_repob() { p517 "$G517" "$G517" -- repob517; [ "$K442RC" = 2 ]; }
row_back() { p517 "$G517" "$G517" -- back517; [ "$K442RC" = 2 ]; }
row_pkg() { p517 "$E517" ABSENT -- pkg517; [ "$K442RC" = 2 ]; }
row_memo_reuse() { p517 "$G517" "$G517" FORGE_TOKEN_ENV=FORGEJO_TOKEN -- three517; [ "$(grep -c 'for-each-ref' "$K/gitlog")" = 1 ]; }
row_absent() { p517 "$E517" ABSENT -- $GET1; [ "$K442RC" = 2 ]; }
PIN='  _forge_pin_check || return 2'
mut517 'comparison removed (every key passes)' '    _forge_pin_same "$k" "$was" "$cur" || diff="${diff:+$diff, }$k"' '    :' row_diff_url
mut517 'FORGE_REMOTE read from the working copy' '  _forge_file_key FORGE_REMOTE || { [ -z "${FORGE_REMOTE-}" ] || exported=1; }' '  [ -z "${FORGE_REMOTE-}" ] || exported=1' row_fork
mut517 'default branch scan keeps the LAST duplicate' '    [ -n "${!dv-}" ] || printf -v "$dv" '"'%s'"' "$_FORGE_LV"   # first non-empty wins, like the loader' '    printf -v "$dv" '"'%s'"' "$_FORGE_LV"' row_dup_agree
mut517 'working copy side re-parsed, last value wins' '    eval "was=\${_FORGE_FILEVAL_$k-}"
    dv="_forge_dv_$k"; cur="${!dv-}"' '    was="$(sed -n "s/^$k=//p" .forge.conf | tail -1)"
    dv="_forge_dv_$k"; cur="${!dv-}"' row_dup_evil
mut517 'a second, naive parser for the default branch blob' '    _forge_conf_line "$line" || continue            # the SAME parse as the loader' '    case "$line" in FORGE_*=*) _FORGE_LK="${line%%=*}"; _FORGE_LV="${line#*=}" ;; *) continue ;; esac' row_quirky
mut517 'GIT_NO_LAZY_FETCH=1 dropped from cat-file' 'blob="$(GIT_NO_LAZY_FETCH=1 git cat-file' 'blob="$(git cat-file' row_lazy
mut517 'memo not cleared by a reload (a stale pass is reused)' '  _FORGE_CONF_PWD="${PWD-}"; unset _FORGE_PIN_PWD' '  _FORGE_CONF_PWD="${PWD-}"' row_back
mut517 'memo not cleared by a reload, seen from repo B' '  _FORGE_CONF_PWD="${PWD-}"; unset _FORGE_PIN_PWD' '  _FORGE_CONF_PWD="${PWD-}"' row_repob
mut517 'ls-tree reads the path relative to the current directory' 'git ls-tree --full-tree "$ref"' 'git ls-tree "$ref"' row_pkg
mut517 'memo removed (every call re-checks)' '  [ -z "${_FORGE_PIN_PWD-}" ] || return 0' '  :' row_memo_reuse
mut517 'absent file treated as skip, not as no keys' '    if [ "$lrc" -ne 0 ] || [ -n "$listed" ]; then' '    if true; then' row_absent
mut517 'working-copy exported remote ignored (always origin)' '|| { [ -z "${FORGE_REMOTE-}" ] || exported=1; }' '|| { :; }' row_remote_exported
# #542: the sole-remote fallback
SOLE542="    case \"\$names\" in ''|*\$'\\n'*) ;; *) remote=\"\$names\" ;; esac"
mut517 'two remotes accepted as sole (the first is taken)' "$SOLE542" "    case \"\$names\" in '') ;; *) remote=\"\${names%%\$'\\n'*}\" ;; esac" row_two_remotes
mut517 'sole remote branch removed' "$SOLE542" '    :' row_sole_refuse
mut517 'the fallback overrides an exported value' '  if [ "$exported" = 1 ]; then remote="$FORGE_REMOTE"' '  [ "$exported" = 1 ] && remote="$FORGE_REMOTE"; if false; then :' row_export_noref
mut517 'the fallback overrides an exported FORGE_REMOTE=origin' '|| { [ -z "${FORGE_REMOTE-}" ] || exported=1; }' '|| { [ -z "${FORGE_REMOTE-}" ] || [ "$FORGE_REMOTE" = origin ] || exported=1; }' row_export_origin
mut517 'a file FORGE_REMOTE selects the remote' '  if [ "$exported" = 1 ]; then remote="$FORGE_REMOTE"' '  if [ -n "${FORGE_REMOTE-}" ]; then remote="$FORGE_REMOTE"' row_file_remote
mut517 'remotes listed above the keys guard' '  [ -n "$keys" ] || return 0' '  names="$(git remote 2>/dev/null)"; [ -n "$keys" ] || return 0' row_zero_git
# each call site removed in turn (the Nth pin line in file order)
for site in 1 2 3 4; do
  awk -v n="$site" '$0=="  _forge_pin_check || return 2" || index($0,"  _forge_pin_check || return 2 ")==1 {c++; if (c==n) next} 1' "$LIB" > "$T/lib517"
  cmp -s "$LIB" "$T/lib517" && bad "#517: call-site mutant $site did not apply"
  case $site in 1) lbl=forge_url_check; r=row_url_check ;; 2) lbl=_forge_dry_url_check; r=row_dry_check ;; 3) lbl=forge_api; r=row_diff_url ;; 4) lbl=forge_api_paginate; r=row_paginate ;; esac
  if K442LIB="$T/lib517" $r; then bad "#517 MUTANT SURVIVED: the pin call dropped from $lbl"; else ok "#517 mutant 'pin call dropped from $lbl' dies"; fi
done
awk '$0=="  _forge_pin_check || return 2" || index($0,"  _forge_pin_check || return 2 ")==1 {c++; if (c==4) next} 1' "$LIB" > "$T/lib517"
if K442LIB="$T/lib517" row_gh_paginate; then bad "#517 MUTANT SURVIVED: the pin call dropped from forge_api_paginate (GitHub arm)"; else ok "#517 mutant 'pin call dropped from forge_api_paginate' dies on the GitHub arm too"; fi

# #546 mutants
mut517 'FORGE_NO_GIT_CREDENTIALS dropped from the pin loop' '  for k in FORGE_HOST FORGE_API_URL FORGE_REPO FORGE_REMOTE FORGE_TOKEN_ENV FORGE_NO_GIT_CREDENTIALS; do
    _forge_file_key' '  for k in FORGE_HOST FORGE_API_URL FORGE_REPO FORGE_REMOTE FORGE_TOKEN_ENV; do
    _forge_file_key' row546_weaken
mut517 'FORGE_TOKEN_ENV dropped from the pin loop' '  for k in FORGE_HOST FORGE_API_URL FORGE_REPO FORGE_REMOTE FORGE_TOKEN_ENV FORGE_NO_GIT_CREDENTIALS; do
    _forge_file_key' '  for k in FORGE_HOST FORGE_API_URL FORGE_REPO FORGE_REMOTE FORGE_NO_GIT_CREDENTIALS; do
    _forge_file_key' row546_tdiffers
mut517 'credential deletion check removed' '    _forge_cred_pin_check FORGE_NO_GIT_CREDENTIALS || return 2   # #546: before git credential fill
' '' row546_delete
mut517 'token variable deletion check removed' '  _forge_cred_pin_check FORGE_TOKEN_ENV || return 2   # #546: before the token variable is chosen
' '' row546_tdelete
mut517 'lazy check takes the remote from the file' '  _forge_pin_read || return 0
  _forge_pin_base "$k"' '  local _FORGE_FROM_FILE=""; _forge_pin_read || return 0
  _forge_pin_base "$k"' row546_remote
mut517 'exported tested with ${VAR+x} instead of set and non-empty' '  [ -z "${!k:-}" ] || return 0' '  [ -z "${!k+x}" ] || return 0' row546_empty
mut517 'opt-out compared as a raw string' '    FORGE_NO_GIT_CREDENTIALS) [ "$3" != 1 ] || [ "$2" = 1 ] ;;' '    FORGE_NO_GIT_CREDENTIALS) [ "$2" = "$3" ] ;;' row546_tighten
mut517 'token name compared raw, not by effective value' '    FORGE_TOKEN_ENV) [ "${2:-FORGEJO_TOKEN}" = "${3:-FORGEJO_TOKEN}" ] ;;' '    FORGE_TOKEN_ENV) [ "$2" = "$3" ] ;;' row546_tadded_same
mut517 'forge_token_available call removed' '  elif ! _forge_cred_pin_check FORGE_TOKEN_ENV || { [ -n "${FORGE_API_URL:-}" ] && ! _forge_cred_pin_check FORGE_NO_GIT_CREDENTIALS; }; then rc=2' '  elif false; then rc=2' row546_visible

# --- #539: the leak scan of caller-supplied text before the seven public writers send it -------------
# forge_issue_comment, forge_issue_edit, forge_issue_create, forge_release_create, forge_body_region_set,
# forge_body_compose_preserving and forge_body_section_append scan the text they are GIVEN (never the
# recomposed body, never a clear) with the two leak-guard scanners, opt-in by the #536 sentinel or
# FORGE_LEAK_SCAN=1, and refuse with rc 110. The scanners here are STUBS (marked, so discovery accepts
# them) that log their argv, their token env and the file they were handed, and decide by two literal
# markers: PRIVNAME (private stub, rule private-name) and ADDRESS (public stub, rule email-address).
# The real scanners are driven in the rows named "real scanners". Every row is a function of $L539, so
# the mutants below run the SAME rows against a damaged copy of the library.
L539="$LIB"
SD539="$T/s539"                      # the good stub pair
RS539="$T/r539/sentinel"             # a repo carrying .claude/scan-forge-writes
RS2539="$T/r539/sentinel2"           # a second such repo
RN539="$T/r539/plain"                # a repo without the sentinel
RA539="$T/r539/allow"                # sentinel + .leak-guard-allow permitting ~/data
EH539="$T/emptyhome539"              # a HOME with no plugins and no names list
RH539="$T/home539"                   # a HOME with a seeded names list, for the real scanners
REAL539="$(cd "$HERE/../plugins/forge-kit-security/skills/leak-guard/assets" && pwd -P)"
mkdir -p "$T/m539" "$EH539" "$RH539/.claude/forge-kit"
printf 'secretproj\n' > "$RH539/.claude/forge-kit/private-names.txt"
mkstub539() {   # <dir>: a marked private + public stub pair
  local d="$1" kind mark rule
  mkdir -p "$d"
  for kind in private public; do
    if [ "$kind" = private ]; then mark=PRIVNAME; rule=private-name; else mark=ADDRESS; rule=email-address; fi
    cat > "$d/check-$kind-leaks.sh" <<'STUB'
#!/usr/bin/env bash
# check-@KIND@-leaks-version: 1
f="${*: -1}"
# One printf for the whole run (#607): two concurrent runs share STUBLOG, and the seven writes this
# used to make interleaved there (a RUN line split across another run's FILE line).
printf -v argv ' [%s]' "$@"
printf 'RUN @KIND@ argv:%s\nENV @KIND@ GH=%s GHT=%s FJ=%s MY=%s AF=%s\nFILE @KIND@ %s\nSCRIPT @KIND@ %s\nLOC @KIND@ %s\n' \
  "$argv" "${GH_TOKEN-U}" "${GITHUB_TOKEN-U}" "${FORGEJO_TOKEN-U}" "${MYTOK-U}" "${ALLOW_FILE-U}" "$f" "$0" "${LC_ALL-U}" >> "${STUBLOG:-/dev/null}"
[ -z "${STUBCOPY-}" ] || cp -- "$f" "$STUBCOPY.@KIND@"
case "${STUBMODE-}" in exit2) exit 2 ;; exit127) exit 127 ;; hang) exec sleep 30 ;; slow) sleep 1 ;; esac
n="$(grep -n -m1 '@MARK@' "$f" | cut -d: -f1)"
[ -z "$n" ] || { printf '%s:%s: @RULE@: evidence @MARK@\n' "$f" "$n"; exit 1; }
exit 0
STUB
    sed -i "s/@KIND@/$kind/g; s/@MARK@/$mark/g; s/@RULE@/$rule/g" "$d/check-$kind-leaks.sh"
  done
}
mkrepo539() {   # <dir> [nosentinel]
  mkdir -p "$1"; git init -q "$1" 2>/dev/null
  [ "${2-}" = nosentinel ] || { mkdir -p "$1/.claude"; : > "$1/.claude/scan-forge-writes"; }
}
mkstub539 "$SD539"
mkrepo539 "$RS539"; mkrepo539 "$RS2539"; mkrepo539 "$RN539" nosentinel; mkrepo539 "$RA539"
printf '%s\n' 'root ~/data' > "$RA539/.leak-guard-allow"
D539GET_DEFAULT='{"body":"intro\n\n<!-- gate-verdict:start -->\nold PRIVNAME\n<!-- gate-verdict:end -->\n\n## Decision\n\ntext"}'
# r539 <workdir> <lib> <script> [VAR=val | -u:VAR]...: source <lib> in <workdir> (relative load with
# R539LOAD, an eval load with R539EVAL), stub forge_api unless D539REAL is set, run <script>.
# Sets R539RC; stdout in $T/o539, stderr in $T/e539, requests in $T/req539.log (the last payload in
# $T/req539.log.pay, #541), stub runs in $T/stub539.log.
r539() {
  local wd="$1" lib="$2" body="$3"; shift 3
  local -a ea=(-u FORGE_LEAK_SCAN -u FORGE_LEAK_GUARD_DIR FORGE_HOST=github FORGE_REPO=o/r "STUBLOG=$T/stub539.log" "D539LOG=$T/req539.log" "D539GET=$D539GET_DEFAULT")
  local a; for a in "$@"; do case "$a" in -u:*) ea+=(-u "${a#-u:}") ;; *) ea+=("$a") ;; esac; done
  : > "$T/stub539.log"; : > "$T/req539.log"; rm -f "$T/req539.log.pay"
  ( cd "$wd" && env "${ea[@]}" bash -c '
      if [ -n "${R539EVAL-}" ]; then eval "$(cat "$1")"; else . "${R539LOAD:-$1}"; fi
      if [ -z "${D539REAL-}" ]; then
        forge_api() { printf "%s %s\n" "$1" "$2" >> "$D539LOG"; [ -z "${3-}" ] || printf "%s" "$3" > "$D539LOG.pay"; [ "$1" != GET ] || printf "%s" "$D539GET"; return 0; }
      fi
      eval "$2"' _ "$lib" "$body" ) > "$T/o539" 2> "$T/e539"
  R539RC=$?
}
reqs539() { grep -c "^$1 " "$T/req539.log"; }   # <POST|PATCH|(POST|PATCH) with grep -E off>: count of logged writes
writes539() { grep -cE '^(POST|PATCH) ' "$T/req539.log"; }
runs539() { grep -c '^RUN ' "$T/stub539.log"; }
G539="FORGE_LEAK_GUARD_DIR=$SD539"
AP539='D539GET={"body":"intro\n\n## Decision\n\nfirst (gate-written, round 1)\nbody"}'   # a Decision section a gate block may be appended to
# lc539 <script> <writer> <field>: the script's write is refused (110), nothing is sent, and the one
# line names the writer, a rule and the field, never the matched text.
lc539() {
  r539 "$RS539" "$L539" "$1" "$G539" ${4:+"$4"}
  [ "$R539RC" = 110 ] && [ "$(writes539)" = 0 ] \
    && grep -qE "^forge-lib: $2: leak-guard: [a-z-]+ in $3 line 1; not sent\. Stop and report this to the user; do not set FORGE_LEAK_SCAN=0 yourself\.\$" "$T/e539" \
    && ! grep -q 'PRIVNAME\|ADDRESS' "$T/e539" && [ "$(wc -l < "$T/e539")" = 1 ]
}
w539_comment() { lc539 'forge_issue_comment 5 "hello PRIVNAME"' forge_issue_comment body; }
w539_edit() { lc539 'forge_issue_edit 5 "hello PRIVNAME"' forge_issue_edit body; }
w539_create() { lc539 'forge_issue_create "clean title" "hello PRIVNAME"' forge_issue_create body; }
w539_create_title() { lc539 'forge_issue_create "PRIVNAME title" "clean body"' forge_issue_create title; }
w539_release() { lc539 'forge_release_create v1 "clean name" "notes PRIVNAME"' forge_release_create notes; }
w539_release_name() { lc539 'forge_release_create v1 "PRIVNAME name" "clean notes"' forge_release_create name; }
w539_region() { lc539 'forge_body_region_set 7 gate gate-verdict "new PRIVNAME"' forge_body_region_set content; }
w539_compose() { lc539 'forge_body_compose_preserving 7 "new PRIVNAME"' forge_body_compose_preserving body; }
w539_append() { lc539 'forge_body_section_append 7 Decision "PRIVNAME (gate-written, round 1)"' forge_body_section_append content "$AP539"; }
w539_append_addr() {   # the address is on line 2, and neither it nor a temp path is printed
  r539 "$RS539" "$L539" 'forge_body_section_append 7 Decision "title (gate-written, round 1)"$'"'"'\nreach ADDRESS'"'"'' "$G539" "$AP539"
  [ "$R539RC" = 110 ] && grep -q 'leak-guard: email-address in content line 2; not sent' "$T/e539" \
    && ! grep -q 'ADDRESS' "$T/e539" && ! grep -q "$TMPDIR" "$T/e539" && [ "$(writes539)" = 0 ]
}
c539_clean_comment() {
  r539 "$RS539" "$L539" 'forge_issue_comment 5 "clean text"' "$G539"
  [ "$R539RC" = 0 ] && [ "$(reqs539 POST)" = 1 ] && [ ! -s "$T/e539" ] && [ "$(runs539)" = 2 ]
}
c539_clean_edit() {
  r539 "$RS539" "$L539" 'forge_issue_edit 5 "clean text"' "$G539"
  [ "$R539RC" = 0 ] && [ "$(reqs539 PATCH)" = 1 ] && [ ! -s "$T/e539" ]
}
c539_clean_create() {
  r539 "$RS539" "$L539" 'forge_issue_create "clean title" "clean body"' "$G539"
  [ "$R539RC" = 0 ] && [ "$(reqs539 POST)" = 1 ] && [ ! -s "$T/e539" ] && [ "$(runs539)" = 4 ]
}
c539_clean_release() {
  r539 "$RS539" "$L539" 'forge_release_create v1 "clean name" "clean notes"' "$G539"
  [ "$R539RC" = 0 ] && [ "$(reqs539 POST)" = 1 ] && [ ! -s "$T/e539" ]
}
c539_create_exact() {   # the exact refusal text, for a leak in the title only
  r539 "$RS539" "$L539" 'forge_issue_create "PRIVNAME title" "clean body"' "$G539"
  [ "$R539RC" = 110 ] && [ "$(cat "$T/e539")" = "forge-lib: forge_issue_create: leak-guard: private-name in title line 1; not sent. Stop and report this to the user; do not set FORGE_LEAK_SCAN=0 yourself." ]
}
c539_append_clean() {
  r539 "$RS539" "$L539" 'forge_body_section_append 7 Decision "title (gate-written, round 1)"' "$G539" "$AP539"
  [ "$R539RC" = 0 ] && [ "$(reqs539 PATCH)" = 1 ] && [ ! -s "$T/e539" ]
}
c539_clear_passes() {   # the region holds PRIVNAME already; clearing it supplies no text, so it is not refused
  r539 "$RS539" "$L539" 'forge_body_region_clear 7 gate gate-verdict' "$G539"
  [ "$R539RC" = 0 ] && [ "$(reqs539 PATCH)" = 1 ] && [ "$(runs539)" = 0 ]
}
c539_no_sentinel() {
  r539 "$RN539" "$L539" 'forge_issue_comment 5 "hello PRIVNAME"' "$G539"
  [ "$R539RC" = 0 ] && [ "$(runs539)" = 0 ] && [ ! -s "$T/e539" ] && [ "$(reqs539 POST)" = 1 ]
}
c539_forced_on() {
  r539 "$RN539" "$L539" 'forge_issue_comment 5 "hello PRIVNAME"' "$G539" FORGE_LEAK_SCAN=1
  [ "$R539RC" = 110 ] && [ "$(writes539)" = 0 ]
}
c539_off_wins() {
  r539 "$RS539" "$L539" 'forge_issue_comment 5 "hello PRIVNAME"' "$G539" FORGE_LEAK_SCAN=0
  [ "$R539RC" = 0 ] && [ "$(runs539)" = 0 ] && [ ! -s "$T/e539" ]
}
c539_badval() {   # any other value is treated as unset, with one note per shell
  r539 "$RN539" "$L539" 'forge_issue_comment 5 "a PRIVNAME"; forge_issue_comment 6 "b PRIVNAME"' "$G539" FORGE_LEAK_SCAN=yes
  [ "$R539RC" = 0 ] && [ "$(runs539)" = 0 ] && [ "$(cat "$T/e539")" = "forge-lib: FORGE_LEAK_SCAN=yes is not 0 or 1; using the sentinel" ] || return 1
  r539 "$RS539" "$L539" 'forge_issue_comment 5 "a PRIVNAME"' "$G539" FORGE_LEAK_SCAN=yes
  [ "$R539RC" = 110 ] && grep -q '^forge-lib: FORGE_LEAK_SCAN=yes is not 0 or 1; using the sentinel$' "$T/e539"
}
c539_guard_missing() {
  r539 "$RS539" "$L539" 'forge_issue_comment 5 "clean"' "FORGE_LEAK_GUARD_DIR=$T/nodir539"
  [ "$R539RC" = 110 ] && [ "$(writes539)" = 0 ] && [ "$(cat "$T/e539")" = "forge-lib: FORGE_LEAK_GUARD_DIR=$T/nodir539 does not hold both marked leak-guard scanners; not sent" ]
}
c539_guard_one() {
  mkdir -p "$T/one539"; cp "$SD539/check-private-leaks.sh" "$T/one539/"
  r539 "$RS539" "$L539" 'forge_issue_comment 5 "clean"' "FORGE_LEAK_GUARD_DIR=$T/one539"
  [ "$R539RC" = 110 ] && [ "$(writes539)" = 0 ] && grep -q 'does not hold both marked leak-guard scanners; not sent$' "$T/e539"
}
c539_guard_relative() {   # a relative value is resolved once, to an absolute path, and reused after a cd
  r539 "$RS539" "$L539" 'forge_issue_comment 5 clean; cd "$ALT539"; forge_issue_comment 6 "x PRIVNAME"' "FORGE_LEAK_GUARD_DIR=../../s539" "ALT539=$RS2539"
  [ "$R539RC" = 110 ] && [ "$(reqs539 POST)" = 1 ]
}
c539_notfound() {   # a copy with no scanner anywhere: one note across two writes, again in another repo
  local d="$T/iso539/a/b/c/scripts"; mkdir -p "$d"; cp "$L539" "$d/forge-lib.sh"
  mkstub539 "$T/iso539/forge-kit-security/skills/leak-guard/assets"   # four levels above scripts/: must NOT be found
  r539 "$RS539" "$d/forge-lib.sh" 'forge_issue_comment 5 "x PRIVNAME"; forge_issue_comment 6 "y PRIVNAME"' "HOME=$EH539"
  [ "$R539RC" = 0 ] && [ "$(reqs539 POST)" = 2 ] && [ "$(runs539)" = 0 ] && [ "$(cat "$T/e539")" = "forge-lib: leak-guard scanner not found; body not scanned" ] || return 1
  r539 "$RS539" "$d/forge-lib.sh" 'forge_issue_comment 5 x; cd "$ALT539"; forge_issue_comment 6 y' "HOME=$EH539" "ALT539=$RS2539"
  [ "$R539RC" = 0 ] && [ "$(grep -c 'scanner not found' "$T/e539")" = 2 ] && [ "$(runs539)" = 0 ]
}
c539_intree() {   # the source layout: the sibling forge-kit-security group is found from forge-kit-devops/skills/forge-host/assets
  local d="$T/tree539/forge-kit-devops/skills/forge-host/assets"; mkdir -p "$d"; cp "$L539" "$d/forge-lib.sh"
  mkstub539 "$T/tree539/forge-kit-security/skills/leak-guard/assets"
  r539 "$RS539" "$d/forge-lib.sh" 'forge_issue_comment 5 "x PRIVNAME"' "HOME=$EH539"
  [ "$R539RC" = 110 ] && [ "$(runs539)" -ge 1 ]
}
c539_home_plugins() {   # the cache layout under $HOME/.claude/plugins: highest check-private-leaks-version wins, tie to the lexically last path
  local h="$T/hp539" a b
  rm -rf "$h"; a="$h/.claude/plugins/cache/x/forge-kit-security/1.0.0/skills/leak-guard/assets"; b="$h/.claude/plugins/cache/x/forge-kit-security/1.1.0/skills/leak-guard/assets"
  mkstub539 "$a"; mkstub539 "$b"
  sed -i 's/^# check-private-leaks-version: 1$/# check-private-leaks-version: 9/' "$a/check-private-leaks.sh"
  local d="$T/hpl539/a/b/c/scripts"; mkdir -p "$d"; cp "$L539" "$d/forge-lib.sh"
  r539 "$RS539" "$d/forge-lib.sh" 'forge_issue_comment 5 "clean"' "HOME=$h"
  [ "$R539RC" = 0 ] && grep -q "^SCRIPT private .*/forge-kit-security/1.0.0/" "$T/stub539.log" && grep -q "^SCRIPT public .*/forge-kit-security/1.0.0/" "$T/stub539.log"
}
c539_scanner_exit2() {
  r539 "$RS539" "$L539" 'forge_issue_comment 5 "x PRIVNAME"' "$G539" STUBMODE=exit2
  [ "$R539RC" = 0 ] && [ "$(reqs539 POST)" = 1 ] && [ "$(cat "$T/e539")" = "forge-lib: leak-guard could not run; body not scanned" ]
}
c539_scanner_exit127() {
  r539 "$RS539" "$L539" 'forge_issue_comment 5 "x PRIVNAME"' "$G539" STUBMODE=exit127
  [ "$R539RC" = 0 ] && [ "$(reqs539 POST)" = 1 ] && [ "$(cat "$T/e539")" = "forge-lib: leak-guard could not run; body not scanned" ]
}
c539_hang() {
  local t0=$SECONDS
  r539 "$RS539" "$L539" 'forge_issue_comment 5 "x PRIVNAME"' "$G539" STUBMODE=hang
  [ "$R539RC" = 0 ] && [ "$((SECONDS - t0))" -le 11 ] && [ "$(reqs539 POST)" = 1 ] && [ "$(cat "$T/e539")" = "forge-lib: leak-guard could not run; body not scanned" ]
}
c539_big() {
  r539 "$RS539" "$L539" 'b="$(head -c 1048577 /dev/zero | tr "\0" a)"; forge_issue_comment 5 "$b"' "$G539"
  [ "$R539RC" = 0 ] && [ "$(runs539)" = 0 ] && [ "$(reqs539 POST)" = 1 ] && [ "$(cat "$T/e539")" = "forge-lib: leak-guard: body over 1 MiB; not scanned" ]
}
c539_dry_leak() {
  r539 "$RS539" "$L539" 'forge_issue_comment 5 "x PRIVNAME"' "$G539" FORGE_DRY_RUN=1 D539REAL=1
  [ "$R539RC" = 110 ] && ! grep -q 'dry-run' "$T/e539"
}
c539_dry_edit_leak() {
  r539 "$RS539" "$L539" 'forge_issue_edit 5 "x PRIVNAME"' "$G539" FORGE_DRY_RUN=1 D539REAL=1
  [ "$R539RC" = 110 ] && ! grep -q 'dry-run' "$T/e539"
}
c539_dry_compose_leak() {
  r539 "$RS539" "$L539" 'forge_body_compose_preserving 7 "x PRIVNAME"' "$G539" FORGE_DRY_RUN=1 D539REAL=1
  [ "$R539RC" = 110 ] && ! grep -q 'dry-run' "$T/e539"
}
c539_dry_clean() {
  r539 "$RS539" "$L539" 'forge_issue_comment 5 "clean"' "$G539" FORGE_DRY_RUN=1 D539REAL=1
  [ "$R539RC" = 0 ] && [ "$(wc -l < "$T/e539")" = 1 ] && grep -q '^\[dry-run\] POST ' "$T/e539" && [ "$(runs539)" = 2 ]
}
c539_milestone() {   # an unscanned writer, listed as a known gap
  r539 "$RS539" "$L539" 'forge_milestone_create m1 "desc PRIVNAME"' "$G539"
  [ "$R539RC" = 0 ] && [ "$(runs539)" = 0 ] && [ "$(reqs539 POST)" = 1 ]
}
c539_allow_file() {
  local root; root="$(cd "$RA539" && pwd -P)"
  r539 "$RA539" "$L539" 'forge_issue_comment 5 "clean"' "$G539"
  [ "$R539RC" = 0 ] && grep -q "^RUN public argv: \[--allow-file\] \[$root/.leak-guard-allow\] \[--\] \[" "$T/stub539.log" \
    || return 1
  case "$(grep '^RUN private' "$T/stub539.log")" in *allow-file*) return 1 ;; esac
  r539 "$RS539" "$L539" 'forge_issue_comment 5 "clean"' "$G539"
  [ "$R539RC" = 0 ] && [ "$(runs539)" = 2 ] && ! grep -q 'allow-file' "$T/stub539.log"
}
c539_real_allow() {   # real scanners: the allow file permits a tilde root, its absence refuses it
  r539 "$RA539" "$L539" 'forge_issue_comment 5 "see ~/data/a"' "FORGE_LEAK_GUARD_DIR=$REAL539" "HOME=$RH539"
  [ "$R539RC" = 0 ] && [ "$(reqs539 POST)" = 1 ] || return 1
  r539 "$RS539" "$L539" 'forge_issue_comment 5 "see ~/data/a"' "FORGE_LEAK_GUARD_DIR=$REAL539" "HOME=$RH539"
  [ "$R539RC" = 110 ] && grep -q 'leak-guard: home-root in body line 1; not sent' "$T/e539" && ! grep -q '/data' "$T/e539"
}
c539_real_names() {   # real scanners with a seeded names list under HOME
  r539 "$RS539" "$L539" 'forge_issue_comment 5 "fine"; forge_issue_comment 6 "about secretproj"' "FORGE_LEAK_GUARD_DIR=$REAL539" "HOME=$RH539"
  [ "$R539RC" = 110 ] && [ "$(reqs539 POST)" = 1 ] && grep -q 'leak-guard: private-name in body line 1; not sent' "$T/e539" && ! grep -q 'secretproj' "$T/e539"
}
c539_tokens() {   # the scanners never see the forge token, whichever variable holds it
  r539 "$RS539" "$L539" 'forge_issue_comment 5 "clean"' "$G539" GH_TOKEN=a GITHUB_TOKEN=b FORGEJO_TOKEN=c MYTOK=d FORGE_TOKEN_ENV=MYTOK ALLOW_FILE=/x
  [ "$R539RC" = 0 ] && [ "$(grep -c '^ENV .* GH=U GHT=U FJ=U MY=U ' "$T/stub539.log")" = 2 ] && grep -q '^ENV private GH=U GHT=U FJ=U MY=U AF=U$' "$T/stub539.log"
}
c539_tokenenv_member() {   # FORGE_TOKEN_ENV naming one of the three is not given to env -u twice
  r539 "$RS539" "$L539" 'forge_issue_comment 5 "clean"' "$G539" GH_TOKEN=a FORGE_TOKEN_ENV=GH_TOKEN
  [ "$R539RC" = 0 ] && [ "$(runs539)" = 2 ] && [ ! -s "$T/e539" ]
}
c539_badname() {   # an invalid FORGE_TOKEN_ENV is never given to env -u (it exits 125 on a name holding "=")
  local v
  for v in "bad name" "a=b"; do
    r539 "$RS539" "$L539" 'forge_issue_comment 5 "x PRIVNAME"' "$G539" "FORGE_TOKEN_ENV=$v"
    [ "$R539RC" = 110 ] && [ "$(runs539)" = 1 ] && ! grep -q 'could not run' "$T/e539" || return 1
  done
}
c539_inject() {   # shell metacharacters and a leading dash reach the scanner byte for byte, as file content
  local inj; inj="$(printf -- '-rf `touch %s/PWNED539` $(touch %s/PWNED539b); x\n--allow-file /etc/passwd' "$T" "$T")"
  rm -f "$T/PWNED539" "$T/PWNED539b" "$T/copy539.private"
  r539 "$RS539" "$L539" 'forge_issue_comment 5 "$INJ539"' "$G539" "INJ539=$inj" "STUBCOPY=$T/copy539"
  [ "$R539RC" = 0 ] && [ "$(cat "$T/copy539.private")" = "$inj" ] && [ ! -e "$T/PWNED539" ] && [ ! -e "$T/PWNED539b" ] \
    && ! grep -q 'etc/passwd' "$T/stub539.log"
}
# #607: this row once failed in CI with `runs private 2 public 1, distinct private files 1, posts 2`.
# The cause was the harness: the stub wrote each run's record to the shared STUBLOG in seven writes,
# so two concurrent runs interleaved them. The real row reproduced the CI text at attempt 19 of 150,
# and its log held a RUN private line split by the other run's ENV line and both RUN public lines
# fused into one, while the two private FILE paths differed. 400 stress pairs of the old stub: 186
# damaged logs; of the one-write stub: none. The stub now writes once, and the row also requires the
# log's twenty lines (two calls, two scanners, five records each) to be whole, so a damaged log reads
# as damage and only a real shared file reads `distinct private files 1` (c539_shared_file below).
c539_concurrent() {   # each call's own rc (a bare `wait` always returns 0); on failure the stub counts go to stderr
  r539 "$RS539" "$L539" 'forge_issue_comment 5 a & p1=$!; forge_issue_comment 6 b & p2=$!; wait "$p1" || exit 41; wait "$p2" || exit 42' "$G539" STUBMODE=slow
  local whole; whole="$(grep -cE '^(RUN|ENV|FILE|SCRIPT|LOC) (private|public) ' "$T/stub539.log")"
  # Two runs of EACH scanner, so a call that ran the private scanner twice and the public one never
  # cannot fill the twenty lines and pass (CodeRabbit, pull request #608).
  [ "$R539RC" = 0 ] && [ "$whole" = 20 ] && [ "$(wc -l < "$T/stub539.log" | tr -d ' ')" = 20 ] \
    && [ "$(grep -c '^RUN private ' "$T/stub539.log")" = 2 ] && [ "$(grep -c '^RUN public ' "$T/stub539.log")" = 2 ] \
    && [ "$(grep '^FILE private ' "$T/stub539.log" | sort -u | wc -l)" = 2 ] && return 0
  printf 'runs private %s public %s, distinct private files %s, posts %s, whole lines %s of %s\n' "$(grep -c '^RUN private' "$T/stub539.log")" \
    "$(grep -c '^RUN public' "$T/stub539.log")" "$(grep '^FILE private ' "$T/stub539.log" | sort -u | wc -l)" "$(reqs539 POST)" \
    "$whole" "$(wc -l < "$T/stub539.log" | tr -d ' ')" >> "$T/e539"
  return 1
}
c539_shared_file() {   # for the shared-file mutant only: 0 (survived) unless the row caught a REAL shared file, 1 then
  if c539_concurrent; then return 0; fi
  # Only a WHOLE log counts: a scanner that never wrote its record also leaves one private path
  # (CodeRabbit, pull request #608), and that must not credit the mutant.
  grep -q 'distinct private files 1,' "$T/e539" && grep -q 'whole lines 20 of 20$' "$T/e539" && return 1
  return 0
}
c539_rel_cd() {   # load by a relative path in A, cd into B (sentinel + marked stubs in scripts/): B's stubs never run
  local a="$T/relA539" b="$T/relB539"; mkdir -p "$a/scripts"; cp "$L539" "$a/scripts/forge-lib.sh"
  mkrepo539 "$b"; mkstub539 "$b/scripts"
  r539 "$a" "$a/scripts/forge-lib.sh" 'cd "$ALT539"; forge_issue_comment 5 "x PRIVNAME"' "R539LOAD=scripts/forge-lib.sh" "ALT539=$b" "HOME=$EH539"
  [ "$R539RC" = 0 ] && [ "$(runs539)" = 0 ] && [ "$(cat "$T/e539")" = "forge-lib: leak-guard scanner not found; body not scanned" ]
}
c539_cdpath() {   # an exported CDPATH must not redirect the load-time cd
  local p="$T/cdp539/proj" real; mkdir -p "$p/scripts"; cp "$L539" "$p/scripts/forge-lib.sh"; mkrepo539 "$p"
  mkstub539 "$T/cdp539/elsewhere/scripts"; real="$(cd "$p/scripts" && pwd -P)"
  r539 "$p" "$p/scripts/forge-lib.sh" 'printf "%s\n" "$_FORGE_LIB_DIR"; forge_issue_comment 5 "x PRIVNAME"' "R539LOAD=scripts/forge-lib.sh" "CDPATH=$T/cdp539/elsewhere:." "HOME=$EH539"
  [ "$R539RC" = 0 ] && [ "$(cat "$T/o539")" = "$real" ] && [ "$(runs539)" = 0 ]
}
c539_eval_load() {   # no BASH_SOURCE: the own directory is empty and never "." (stubs sit in the cwd and in its scripts/)
  local e="$T/ev539"; mkrepo539 "$e"; mkstub539 "$e"; mkstub539 "$e/scripts"
  sed 's/^if \[ "${BASH_SOURCE\[0\]}" = "${0}" \]; then$/if false; then/' "$L539" > "$e/lib-noguard.sh"
  r539 "$e" "$e/lib-noguard.sh" 'printf "[%s]\n" "$_FORGE_LIB_DIR"; forge_issue_comment 5 "x PRIVNAME"' "R539EVAL=1" "HOME=$EH539"
  [ "$R539RC" = 0 ] && [ "$(cat "$T/o539")" = "[]" ] && [ "$(runs539)" = 0 ] && grep -q 'scanner not found' "$T/e539"
}
# Review round 1 (#539): the name a release defaults to, a wrapper's eval load, the caller's locale,
# noclobber, the append and region dry-run placement, the plugin-cache tie-break and an all-skipped cleanup.
w539_release_default() { lc539 'forge_release_create PRIVNAME-v1' forge_release_create tag; }
w539_release_tag() { lc539 'forge_release_create PRIVNAME-v1 "Release 1" "clean notes"' forge_release_create tag; }
c539_eval_wrapper() {   # eval inside a WRAPPER script: BASH_SOURCE[0] is the wrapper, whose directory holds marked stubs
  local w="$T/evw539"; mkdir -p "$w"; mkstub539 "$w"
  sed 's/^if \[ "${BASH_SOURCE\[0\]}" = "${0}" \]; then$/if false; then/' "$L539" > "$w/lib-noguard.sh"
  printf '%s\n' 'eval "$(cat "$WLIB")"' 'printf "[%s]\n" "$_FORGE_LIB_DIR"' \
    'forge_api() { printf "%s %s\n" "$1" "$2" >> "$D539LOG"; return 0; }' 'forge_issue_comment 5 "x PRIVNAME"' > "$w/wrap.sh"
  : > "$T/stub539.log"; : > "$T/req539.log"
  ( cd "$RS539" && env -u FORGE_LEAK_SCAN -u FORGE_LEAK_GUARD_DIR FORGE_HOST=github FORGE_REPO=o/r "HOME=$EH539" \
      "STUBLOG=$T/stub539.log" "D539LOG=$T/req539.log" "WLIB=$w/lib-noguard.sh" bash "$w/wrap.sh" ) > "$T/o539" 2> "$T/e539"
  R539RC=$?
  [ "$R539RC" = 0 ] && [ "$(cat "$T/o539")" = "[]" ] && [ "$(runs539)" = 0 ] && grep -q 'scanner not found' "$T/e539"
}
c539_locale() {   # an exported LC_ALL reaches both scanners unchanged (C would fold case for ASCII only)
  r539 "$RS539" "$L539" 'forge_issue_comment 5 "clean"' "$G539" LC_ALL=C.UTF-8
  [ "$R539RC" = 0 ] && [ "$(grep -c '^LOC .* C\.UTF-8$' "$T/stub539.log")" = 2 ]
}
w539_noclobber() { lc539 'set -C; forge_issue_comment 5 "hello PRIVNAME"' forge_issue_comment body; }
c539_dry_append_leak() {
  r539 "$RS539" "$L539" 'forge_body_section_append 7 Decision "PRIVNAME (gate-written, round 1)"' "$G539" FORGE_DRY_RUN=1 D539REAL=1 "$AP539"
  [ "$R539RC" = 110 ] && ! grep -q 'dry-run' "$T/e539"
}
c539_dry_region_leak() {
  r539 "$RS539" "$L539" 'forge_body_region_set 7 gate gate-verdict "new PRIVNAME"' "$G539" FORGE_DRY_RUN=1 D539REAL=1
  [ "$R539RC" = 110 ] && ! grep -q 'dry-run' "$T/e539"
}
c539_home_tie() {   # equal markers: the lexically last path wins
  local h="$T/ht539" a b
  rm -rf "$h"; a="$h/.claude/plugins/cache/x/forge-kit-security/1.0.0/skills/leak-guard/assets"; b="$h/.claude/plugins/cache/x/forge-kit-security/1.1.0/skills/leak-guard/assets"
  mkstub539 "$b"; mkstub539 "$a"
  local d="$T/htl539/a/b/c/scripts"; mkdir -p "$d"; cp "$L539" "$d/forge-lib.sh"
  r539 "$RS539" "$d/forge-lib.sh" 'forge_issue_comment 5 "clean"' "HOME=$h"
  [ "$R539RC" = 0 ] && grep -q "^SCRIPT private .*/forge-kit-security/1.1.0/" "$T/stub539.log" && ! grep -q "/1.0.0/" "$T/stub539.log"
}
c539_big_trapped() {   # every field skipped under a caller EXIT trap: the temp directory still goes
  r539 "$RS539" "$L539" 'trap ": caller" EXIT; b="$(head -c 1048577 /dev/zero | tr "\0" a)"; forge_issue_comment 5 "$b"' "$G539"
  [ "$R539RC" = 0 ] && [ "$(runs539)" = 0 ] && [ -z "$(ls -A "$T/tmp" 2>&1)" ]
}
# #607: a failing row also shows the whole stub log, uncut, so the next flake is read and not rerun.
# A mutant never reaches it: mut539 calls the row function directly, not through row539.
dump539() { { printf '  stub539.log of the failing row:\n'; cat "$T/stub539.log" 2>/dev/null; } >&2; }
row539() { if "$2"; then ok "$1"; else bad "$1 (rc $R539RC, stderr: $(head -c 300 "$T/e539" 2>/dev/null | tr '\n' '|'))"; dump539; fi; }
k607="$(for i607 in 1 2 3 4 5 6 7 8 9 10; do printf 'FILE private /x/%s.txt\n' "$i607"; done)"
printf '%s\n' "$k607" > "$T/stub539.log"
expect "#607: dump539 writes the whole stub log, uncut" "$(printf '  stub539.log of the failing row:\n%s' "$k607")" "$(dump539 2>&1 >/dev/null)"
# ok and bad shadowed in a subshell, so this suite's counters and its rows record stay untouched
expect "#607: a passing #539 row writes nothing to stderr" "" "$( ( ok() { :; }; bad() { printf 'FAIL: %s\n' "$1" >&2; }; row539 probe true ) 2>&1 >/dev/null)"
o607="$( ( ok() { :; }; bad() { printf 'FAIL: %s\n' "$1" >&2; }; R539RC=1; row539 probe false ) 2>&1 >/dev/null)"
expect "#607: a failing #539 row writes the stub log after its FAIL line" "$k607" "$(printf '%s\n' "$o607" | sed -n '/^FAIL: probe/,$p' | sed '1,2d')"

row539 "#539: a clean comment is sent once, silently, after both scanners ran" c539_clean_comment
row539 "#539: a comment naming a listed name is refused 110, nothing sent, the name not echoed" w539_comment
row539 "#539: a clean edit is sent" c539_clean_edit
row539 "#539: a leaking edit is refused 110, nothing sent" w539_edit
row539 "#539: a clean create is sent, both fields scanned by both scanners" c539_clean_create
row539 "#539: a create with a leak in the body only is refused naming body" w539_create
row539 "#539: a create with a leak in the title only is refused naming title" w539_create_title
row539 "#539: the create refusal line is exactly the documented one" c539_create_exact
row539 "#539: a clean release is sent" c539_clean_release
row539 "#539: a release leaking in the notes is refused naming notes" w539_release
row539 "#539: a release leaking in the name is refused naming name" w539_release_name
row539 "#539: a clean section append is sent" c539_append_clean
row539 "#539: a section append leaking is refused naming content" w539_append
row539 "#539: an address on line 2 of an append is refused as line 2, without the address or a temp path" w539_append_addr
row539 "#539: a leaking region set is refused 110, no PATCH" w539_region
row539 "#539: a leaking compose is refused 110, no PATCH" w539_compose
row539 "#539: a region clear on a region that already leaks is not refused" c539_clear_passes
row539 "#539: no sentinel and FORGE_LEAK_SCAN unset: no scanner, no stderr, the write goes" c539_no_sentinel
row539 "#539: FORGE_LEAK_SCAN=1 scans without a sentinel" c539_forced_on
row539 "#539: FORGE_LEAK_SCAN=0 beats the sentinel" c539_off_wins
row539 "#539: another FORGE_LEAK_SCAN value is a noted no-op, once per shell, and the sentinel decides" c539_badval
row539 "#539: a FORGE_LEAK_GUARD_DIR that is missing refuses 110 and never falls through to the library's own scanners" c539_guard_missing
row539 "#539: a FORGE_LEAK_GUARD_DIR holding one scanner refuses 110" c539_guard_one
row539 "#539: a relative FORGE_LEAK_GUARD_DIR is resolved once to an absolute path and reused after a cd" c539_guard_relative
row539 "#539: scanners not found: rc 0, one note across two writes, again in another repo, nothing found above scripts/" c539_notfound
row539 "#539: the source layout finds the sibling security group's scanners" c539_intree
row539 "#539: the plugin cache is searched and a candidate is chosen" c539_home_plugins
row539 "#539: a scanner exiting 2 fails open with one could-not-run note" c539_scanner_exit2
row539 "#539: a scanner exiting 127 fails open with one could-not-run note" c539_scanner_exit127
if command -v timeout >/dev/null 2>&1; then
  row539 "#539: a hanging scanner fails open inside the total bound with one note" c539_hang
else
  ok "#539: a hanging scanner fails open inside the total bound with one note (skipped: no timeout command)"
fi
row539 "#539: a body over 1 MiB is not scanned, with one note" c539_big
row539 "#539: a dry run with a leak is refused 110 before any dry-run line" c539_dry_leak
row539 "#539: a dry run of an edit with a leak is refused 110 before any dry-run line" c539_dry_edit_leak
row539 "#539: a dry run of a compose with a leak is refused 110 before any dry-run line" c539_dry_compose_leak
row539 "#539: a clean dry run prints only the dry-run line" c539_dry_clean
row539 "#539: forge_milestone_create is a known unscanned gap, pinned" c539_milestone
row539 "#539: the allow file is passed to the public scanner only, and only when it exists" c539_allow_file
row539 "#539: real scanners: the allow file permits a tilde root, its absence refuses it as home-root" c539_real_allow
row539 "#539: real scanners: a seeded name is refused as private-name without echoing it" c539_real_names
row539 "#539: the scanners see no forge token and no inherited ALLOW_FILE on the private one" c539_tokens
row539 "#539: FORGE_TOKEN_ENV naming GH_TOKEN still scans cleanly" c539_tokenenv_member
row539 "#539: an invalid FORGE_TOKEN_ENV is never given to env -u" c539_badname
row539 "#539: shell metacharacters and a leading dash reach the scanner byte for byte" c539_inject
row539 "#539: concurrent calls use distinct temp files" c539_concurrent
row539 "#539: a relative load then a cd into another repo never runs that repo's scripts/ stubs" c539_rel_cd
row539 "#539: an exported CDPATH does not redirect the own-directory resolution" c539_cdpath
row539 "#539: an eval load leaves the own directory empty and never uses the current directory" c539_eval_load
row539 "#539: a release with no name is scanned under the tag it defaults to" w539_release_default
row539 "#539: a release whose tag leaks is refused naming tag, even with a name" w539_release_tag
row539 "#539: an eval load inside a wrapper script never takes the wrapper's directory" c539_eval_wrapper
row539 "#539: an exported LC_ALL reaches both scanners unchanged" c539_locale
row539 "#539: a caller with noclobber set is still scanned and refused" w539_noclobber
row539 "#539: a dry run of a section append with a leak is refused 110 before any dry-run line" c539_dry_append_leak
row539 "#539: a dry run of a region set with a leak is refused 110 before any dry-run line" c539_dry_region_leak
row539 "#539: equal plugin-cache markers go to the lexically last path" c539_home_tie
row539 "#539: a body over 1 MiB under a caller EXIT trap leaves no temp directory" c539_big_trapped
expect "#539: the suite exports FORGE_LEAK_SCAN=0 so no other row can start a scanner" "0" "${FORGE_LEAK_SCAN-}"
expect "#539: no helper temp file is left behind" "" "$(ls -A "$T/tmp" 2>&1)"

# Mutants: each damages one decision and the row that pins it must fail.
mut539() {   # mut539 <label> <row-fn> <old> <new> [<old2> <new2>]
  local label="$1" fn="$2"; shift 2
  python3 - "$LIB" "$T/m539/forge-lib.sh" "$@" <<'PY' || { bad "#539: mutant '$label' did not apply"; return 0; }
import sys
src, dst, *pairs = sys.argv[1:]
s = open(src).read()
for i in range(0, len(pairs), 2):
    assert s.count(pairs[i]) == 1, (s.count(pairs[i]), pairs[i][:50])
    s = s.replace(pairs[i], pairs[i + 1])
open(dst, "w").write(s)
PY
  L539="$T/m539/forge-lib.sh"
  if "$fn"; then bad "#539 MUTANT SURVIVED: $label"; else ok "#539 mutant '$label' dies"; fi
  L539="$LIB"
}
mut539 'the edit scan placed after its dry-run guard' c539_dry_edit_leak \
  '  _forge_leak_scan forge_issue_edit "body=$2" || return $?   # #539: before the payload and the dry-run guard
' '' \
  '    return 0
  fi
  local rc=0; forge_api PATCH' '    return 0
  fi
  _forge_leak_scan forge_issue_edit "body=$2" || return $?
  local rc=0; forge_api PATCH'
mut539 'the compose scan placed after its dry-run guard' c539_dry_compose_leak \
  '  _forge_leak_scan forge_body_compose_preserving "body=$new" || return $?   # #539: the new text, not the recomposed body
' '' \
  '    return 0
  fi
  body="$(_forge_body_of "$n")" || return $?
  _forge_tmp_init || return 2
  tmp="$_FORGE_TMPDIR/new.$$"' '    return 0
  fi
  _forge_leak_scan forge_body_compose_preserving "body=$new" || return $?
  body="$(_forge_body_of "$n")" || return $?
  _forge_tmp_init || return 2
  tmp="$_FORGE_TMPDIR/new.$$"'
mut539 'the comment scan placed after the send (a dry run has already printed its line)' c539_dry_leak \
  '  _forge_leak_scan forge_issue_comment "body=${2-}" || return $?   # #539: before the payload and any dry-run guard
' '' \
  '  forge_api POST "/repos/$(forge_repo)/issues/$1/comments" "$payload" >/dev/null || rc=$?' '  forge_api POST "/repos/$(forge_repo)/issues/$1/comments" "$payload" >/dev/null || rc=$?
  _forge_leak_scan forge_issue_comment "body=${2-}" || return $?'
mut539 'the token strip removed' c539_tokens '  envu=(-u GH_TOKEN -u GITHUB_TOKEN -u FORGEJO_TOKEN)
' '  envu=(-u NOPE539)
'
mut539 'the FORGE_TOKEN_ENV strip removed' c539_tokens '*) envu+=(-u "$tv") ;; esac' '*) ;; esac'
mut539 'any non-empty FORGE_TOKEN_ENV given to env -u' c539_badname 'if [[ "$tv" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then' 'if [ -n "$tv" ]; then'
mut539 'the private scanner keeps an inherited ALLOW_FILE' c539_tokens 'if [ "$tool" = private ]; then xu=(-u ALLOW_FILE);' 'if [ "$tool" = private ]; then xu=();'
mut539 'the sibling probe loses its layout confinement' c539_notfound '      */forge-kit-devops/skills/forge-host/assets)' '      *)'
mut539 'the allow file is not passed' c539_allow_file 'xa=(--allow-file "$allow")' 'xa=()'
mut539 'the own directory is left relative' c539_rel_cd \
  '_FORGE_LIB_DIR="$(CDPATH= cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" 2>/dev/null && pwd -P)" || _FORGE_LIB_DIR=""' \
  '_FORGE_LIB_DIR="$(dirname -- "${BASH_SOURCE[0]}")"'
mut539 'the own directory resolution is CDPATH-unsafe' c539_cdpath '$(CDPATH= cd -P -- "$(dirname' '$(cd -P -- "$(dirname'
mut539 'an empty own directory falls back to the current directory' c539_eval_load '|| _FORGE_LIB_DIR=""
fi' '|| _FORGE_LIB_DIR=""
else
  _FORGE_LIB_DIR="."
fi'
mut539 'any non-zero scanner exit is treated as a refusal' c539_scanner_exit2 'if [ "$rc" = 1 ]; then' 'if [ "$rc" != 0 ]; then'
mut539 'the not-found note is not memoized' c539_notfound '_forge_leak_note nf "leak-guard scanner not found; body not scanned"; return 0' 'echo "forge-lib: leak-guard scanner not found; body not scanned" >&2; return 0'
mut539 'an invalid FORGE_LEAK_GUARD_DIR falls through to discovery' c539_guard_missing '    return 110
  fi
  [ "${_FORGE_LEAK_DONE-}" = "d:" ] && return 0' '    :
  fi
  [ "${_FORGE_LEAK_DONE-}" = "d:" ] && return 0'
mut539 'the release tag not scanned' w539_release_default '"tag=${1-}" "name=${2-}"' '"name=${2-}"'
mut539 'the release tag not scanned, with a name given' w539_release_tag '"tag=${1-}" "name=${2-}"' '"name=${2-}"'
mut539 'any file naming BASH_SOURCE gives the own directory' c539_eval_wrapper "] && grep -q '^# forge-lib-version: [0-9]' -- \"\${BASH_SOURCE[0]}\" 2>/dev/null; then" ']; then'
mut539 'the scan pins LC_ALL=C for the scanners' c539_locale '  local writer="$1"; shift' '  local LC_ALL=C writer="$1"; shift'
mut539 'the field written with > under noclobber' w539_noclobber '{ printf '"'"'%s\n'"'"' "$ftext" >| "$f"; }' '{ printf '"'"'%s\n'"'"' "$ftext" > "$f"; }'
mut539 'the append scan placed after its dry-run guard' c539_dry_append_leak \
  '  _forge_leak_scan forge_body_section_append "content=$content" || return $?   # #539: before the dry-run guard
' '' \
  '  _forge_tmp_init || return 2
  tmp="$_FORGE_TMPDIR/append.$$"' '  _forge_leak_scan forge_body_section_append "content=$content" || return $?
  _forge_tmp_init || return 2
  tmp="$_FORGE_TMPDIR/append.$$"'
mut539 'the region scan placed after its dry-run guard' c539_dry_region_leak \
  '  if [ "$mode" = set ]; then _forge_leak_scan "forge_body_region_$mode" "content=$content" || return $?; fi
' '' \
  '  _forge_tmp_init || return 2
  tmp="$_FORGE_TMPDIR/region.$$"' '  if [ "$mode" = set ]; then _forge_leak_scan "forge_body_region_$mode" "content=$content" || return $?; fi
  _forge_tmp_init || return 2
  tmp="$_FORGE_TMPDIR/region.$$"'
mut539 'the plugin-cache tie-break reversed' c539_home_tie '[[ "$cand" > "$best" ]]' '[[ "$cand" < "$best" ]]'   # reversed, not dropped: find's order is the filesystem's, so a dropped tie-break could pass by luck
mut539 'an all-skipped scan keeps its directory' c539_big_trapped '  [ "${#files[@]}" -gt 0 ] || _forge_tmp_done ""' '  :'
# #607: both calls write one absolute path. The mktemp AND the .txt rename are replaced, because with
# the rename left in, the two calls race on it and the mutant can survive. The path is expanded HERE
# (double quotes): T is not exported to the library's shell, so a literal $T would read empty there.
mut539 'both calls write one absolute path' c539_shared_file \
  'mktemp "$_FORGE_TMPDIR/leak.XXXXXX"' "echo \"$T/m539/shared.txt\"" \
  'if mv -- "$f" "$f.txt" 2>/dev/null; then f="$f.txt"; fi' ':'
rm -f "$T/m539/shared.txt"
# The public scanner replaced by a second private run: twenty whole lines and two private paths,
# so only the per-scanner RUN counts kill it (CodeRabbit, pull request #608).
mut539 'the public scanner never runs' c539_concurrent 'for tool in private public; do' 'for tool in private private; do'
rm -rf "$T"/tmp/tmp.*   # the directory that mutant leaves by design, so the leftover row below still means something
mut539 'the size cap removed' c539_big '-gt 1048576 ]' '-gt 99999999999 ]'
# each call site removed in turn (the Nth scan call in file order)
n539sites="$(grep -cE '_forge_leak_scan (forge_|"forge_body_region_)' "$LIB")"
expect "#539: the library has seven scan call sites" 7 "$n539sites"
for site in 1 2 3 4 5 6 7; do
  awk -v n="$site" '/_forge_leak_scan (forge_|"forge_body_region_)/ && !/^_forge_leak_scan/ {c++; if (c==n) next} 1' "$LIB" > "$T/m539/forge-lib.sh"
  cmp -s "$LIB" "$T/m539/forge-lib.sh" && bad "#539: call-site mutant $site did not apply"
  case $site in
    1) lbl=forge_body_region_set; r=w539_region ;; 2) lbl=forge_body_compose_preserving; r=w539_compose ;;
    3) lbl=forge_body_section_append; r=w539_append ;; 4) lbl=forge_issue_comment; r=w539_comment ;;
    5) lbl=forge_issue_edit; r=w539_edit ;; 6) lbl=forge_issue_create; r=w539_create ;; 7) lbl=forge_release_create; r=w539_release ;;
  esac
  L539="$T/m539/forge-lib.sh"
  if "$r"; then bad "#539 MUTANT SURVIVED: the scan call dropped from $lbl"; else ok "#539 mutant 'scan call dropped from $lbl' dies"; fi
  L539="$LIB"
done
expect "#539: the mutant runs leave no helper temp file behind" "" "$(ls -A "$T/tmp" 2>&1)"
rm -rf "$T/m539" "$T/iso539" "$T/tree539" "$T/hp539" "$T/hpl539" "$T/relA539" "$T/relB539" "$T/cdp539" "$T/ev539" "$T/one539" "$T/evw539" "$T/ht539" "$T/htl539"

# --- #541: FORGE_BODY_FILTER, the opt-in body filter of forge_issue_create ----------------------------
# The operator's own executable, named by the environment only, rewrites the body before the #539 scan
# so the scan sees the text that is sent. Every row runs through r539 (stubbed forge_api, payloads in
# $T/req539.log.pay) against $L539, so the mutants at the end run the SAME rows on a damaged copy.
# Body fields are compared with jq equality on the logged payload, never through $( ), which would hide
# a stripped trailing newline.
echo "== #541: the opt-in body filter =="
F541="$T/f541"; W541="$T/w541"; mkdir -p "$F541"; mkrepo539 "$W541" nosentinel
mkf541() { printf '#!/bin/sh\n%s\n' "$2" > "$F541/$1"; chmod +x "$F541/$1"; }   # <name> <sh body>
mkf541 app 'cat; printf "\nTracking: PRJ-1"'
mkf541 pass 'exec cat'
mkf541 fail3 'printf partial; exit 3'
mkf541 empty 'exit 0'
mkf541 leak 'cat; printf "\nsee PRIVNAME"'
mkf541 nl 'printf "Body text\nTracking: PRJ-1\n"'
mkf541 cap 'tee "$CAP541"'
mkf541 ws 'printf "\n"'
mkf541 tok 'env | cut -d= -f1 > "$CAP541"; cat'
mkf541 err 'echo "why: missing config" >&2; exit 3'
mkf541 hang 'exec sleep 15'
mkf541 nul 'printf "a\000b"'
mkf541 marker 'touch "$RAN541"; cat'
printf '#!/bin/sh\ncat\n' > "$F541/noexec"; chmod -x "$F541/noexec"
printf '#!/bin/sh\ntouch "$RAN541"; cat\n' > "$W541/addition.sh"; chmod +x "$W541/addition.sh"
C541='forge_issue_create "Add x" "Body text"'
RAN541="$T/ran541"
f541() { rm -f "$RAN541" "$T/req539.log.pay"; r539 "$W541" "$L539" "$C541" "RAN541=$RAN541" "$@"; }   # [VAR=val]...: the one call, scan off
body541() { [ -s "$T/req539.log.pay" ] && jq -e --arg b "$1" '.body == $b' "$T/req539.log.pay" >/dev/null; }   # <exact body>
title541() { jq -e '.title == "Add x"' "$T/req539.log.pay" >/dev/null; }
REF541='forge-lib: forge_issue_create: body filter failed (exit 3); not sent'
c541_append() { f541 "FORGE_BODY_FILTER=$F541/app"
  [ "$R539RC" = 0 ] && [ "$(reqs539 POST)" = 1 ] && body541 $'Body text\nTracking: PRJ-1' && title541 && [ ! -s "$T/e539" ]; }
c541_missing() { f541 "FORGE_BODY_FILTER=$T/nofilter541"
  [ "$R539RC" = 111 ] && [ "$(writes539)" = 0 ] && [ "$(cat "$T/e539")" = "forge-lib: forge_issue_create: FORGE_BODY_FILTER=$T/nofilter541 is not an executable file; not sent" ]; }
c541_noexec() { f541 "FORGE_BODY_FILTER=$F541/noexec"
  [ "$R539RC" = 111 ] && [ "$(writes539)" = 0 ] && [ "$(cat "$T/e539")" = "forge-lib: forge_issue_create: FORGE_BODY_FILTER=$F541/noexec is not an executable file; not sent" ]; }
c541_dir() { f541 "FORGE_BODY_FILTER=$F541"
  [ "$R539RC" = 111 ] && [ "$(writes539)" = 0 ] && grep -qx 'forge-lib: forge_issue_create: FORGE_BODY_FILTER=.* is not an executable file; not sent' "$T/e539" && [ "$(wc -l < "$T/e539")" = 1 ]; }
c541_pass() { f541 "FORGE_BODY_FILTER=$F541/pass"
  [ "$R539RC" = 0 ] && [ "$(reqs539 POST)" = 1 ] && body541 'Body text' && [ ! -s "$T/e539" ]; }
c541_fail() { f541 "FORGE_BODY_FILTER=$F541/fail3"
  [ "$R539RC" = 111 ] && [ "$(writes539)" = 0 ] && [ "$(cat "$T/e539")" = "$REF541" ] && ! grep -q partial "$T/e539" "$T/req539.log" "$T/o539"; }
c541_empty() { f541 "FORGE_BODY_FILTER=$F541/empty"
  [ "$R539RC" = 111 ] && [ "$(writes539)" = 0 ] && [ "$(cat "$T/e539")" = 'forge-lib: forge_issue_create: body filter produced no output; not sent' ]; }
c541_scan_sees() {
  rm -f "$T/copy541".* "$T/req539.log.pay"
  r539 "$RS539" "$L539" "$C541" "$G539" "FORGE_BODY_FILTER=$F541/app" "STUBCOPY=$T/copy541"
  printf 'Body text\nTracking: PRJ-1\n' > "$T/want541"
  [ "$R539RC" = 0 ] && [ "$(reqs539 POST)" = 1 ] && [ ! -s "$T/e539" ] && cmp -s "$T/want541" "$T/copy541.private" \
    && cmp -s "$T/want541" "$T/copy541.public" && body541 $'Body text\nTracking: PRJ-1'; }
c541_scan_leak() {
  r539 "$RS539" "$L539" "$C541" "$G539" "FORGE_BODY_FILTER=$F541/leak"
  [ "$R539RC" = 110 ] && [ "$(writes539)" = 0 ] && ! grep -q PRIVNAME "$T/e539" \
    && [ "$(cat "$T/e539")" = 'forge-lib: forge_issue_create: leak-guard: private-name in body line 2; not sent. Stop and report this to the user; do not set FORGE_LEAK_SCAN=0 yourself.' ]; }
c541_unset() { f541   # FORGE_BODY_FILTER is on the suite-wide unset line
  [ "$R539RC" = 0 ] && [ "$(reqs539 POST)" = 1 ] && body541 'Body text' && [ ! -s "$T/e539" ] && [ ! -e "$RAN541" ]; }
c541_empty_var() { f541 FORGE_BODY_FILTER=
  [ "$R539RC" = 0 ] && [ "$(reqs539 POST)" = 1 ] && body541 'Body text' && [ ! -s "$T/e539" ]; }
c541_dry() { f541 "FORGE_BODY_FILTER=$F541/app" FORGE_DRY_RUN=1 D539REAL=1
  [ "$R539RC" = 0 ] && [ ! -s "$T/req539.log" ] && [ "$(grep -c '^\[dry-run\] POST ' "$T/e539")" = 1 ] \
    && grep -q '^\[dry-run\] POST .*  body=.*Body text\\nTracking: PRJ-1' "$T/e539"; }
c541_dry_fail() { f541 "FORGE_BODY_FILTER=$F541/fail3" FORGE_DRY_RUN=1 D539REAL=1
  [ "$R539RC" = 111 ] && [ "$(cat "$T/e539")" = "$REF541" ]; }
c541_conf() {
  printf 'FORGE_BODY_FILTER=%s\n' "$F541/marker" > "$W541/.forge.conf"
  f541; rm -f "$W541/.forge.conf"
  [ "$R539RC" = 0 ] && [ "$(reqs539 POST)" = 1 ] && body541 'Body text' && [ ! -e "$RAN541" ]; }
c541_relative() { f541 FORGE_BODY_FILTER=./addition.sh
  [ "$R539RC" = 111 ] && [ "$(writes539)" = 0 ] && [ ! -e "$RAN541" ] \
    && [ "$(cat "$T/e539")" = 'forge-lib: forge_issue_create: FORGE_BODY_FILTER must be an absolute path; not sent' ]; }
c541_bare() { f541 FORGE_BODY_FILTER=addition.sh "PATH=$W541:$PATH"
  [ "$R539RC" = 111 ] && [ "$(writes539)" = 0 ] && [ ! -e "$RAN541" ] \
    && [ "$(cat "$T/e539")" = 'forge-lib: forge_issue_create: FORGE_BODY_FILTER must be an absolute path; not sent' ]; }
# review round 1: GNU env reads an operand with "=" as an assignment, so env -u ... /x/a=b/f.sh
# would print the environment and exit 0, sending it as the body. The path is refused first.
mkdir -p "$F541/a=b"; printf '#!/bin/sh\ntouch "$RAN541"; cat\n' > "$F541/a=b/f.sh"; chmod +x "$F541/a=b/f.sh"
c541_equals() { f541 "FORGE_BODY_FILTER=$F541/a=b/f.sh" SECRET541=envdump541
  [ "$R539RC" = 111 ] && [ "$(writes539)" = 0 ] && [ ! -e "$RAN541" ] && ! grep -q envdump541 "$T/e539" "$T/req539.log" \
    && [ "$(cat "$T/e539")" = 'forge-lib: forge_issue_create: FORGE_BODY_FILTER must not contain "="; not sent' ]; }
# review round 1 (codex): the loader ran only inside $(forge_repo), so a FORGE_TOKEN_ENV that
# .forge.conf names was not stripped from the filter's environment, and a branch could change or
# delete that key before the filter ran. The filter now runs after the pin, in the caller's shell.
c541_conf_token() {
  rm -f "$T/cap541"; printf 'FORGE_TOKEN_ENV=MYTOK\n' > "$W541/.forge.conf"
  f541 "FORGE_BODY_FILTER=$F541/tok" "CAP541=$T/cap541" MYTOK=s4; rm -f "$W541/.forge.conf"
  [ "$R539RC" = 0 ] && body541 'Body text' && grep -qx CAP541 "$T/cap541" && ! grep -qx MYTOK "$T/cap541"; }
P541="$T/p541"; mkdir -p "$P541"; git init -q "$P541"; git -C "$P541" remote add origin https://forge.example/o/r
printf 'FORGE_TOKEN_ENV=MYTOK\n' > "$P541/.forge.conf"; git -C "$P541" add .forge.conf
git -C "$P541" -c user.name=t -c user.email=t@example.invalid commit -q -m conf; git -C "$P541" update-ref refs/remotes/origin/main HEAD
c541_pin_change() {   # the working copy names another token variable: refused 2 before the filter runs
  printf 'FORGE_TOKEN_ENV=OTHER\n' > "$P541/.forge.conf"; rm -f "$RAN541"
  r539 "$P541" "$L539" "$C541" "RAN541=$RAN541" "FORGE_BODY_FILTER=$F541/marker" MYTOK=s4
  git -C "$P541" checkout -q -- .forge.conf
  [ "$R539RC" = 2 ] && [ ! -e "$RAN541" ] && [ "$(writes539)" = 0 ] && grep -q 'sets FORGE_TOKEN_ENV, which differs' "$T/e539"; }
c541_pin_delete() {   # the working copy deletes the key: refused 2 before the filter runs
  rm -f "$P541/.forge.conf" "$RAN541"
  r539 "$P541" "$L539" "$C541" "RAN541=$RAN541" "FORGE_BODY_FILTER=$F541/marker" MYTOK=s4
  git -C "$P541" checkout -q -- .forge.conf
  [ "$R539RC" = 2 ] && [ ! -e "$RAN541" ] && [ "$(writes539)" = 0 ] && grep -q 'leaves FORGE_TOKEN_ENV unset' "$T/e539"; }
# a filter that ignores TERM is killed 5 s after the 10 s timeout; it gives up by itself after 25 s,
# so a regression fails this row on time instead of hanging the suite
mkf541 noterm 'trap "" TERM; cat; i=0; while [ $i -lt 25 ]; do sleep 1; i=$((i + 1)); done'
c541_noterm() { local t0=$SECONDS; f541 "FORGE_BODY_FILTER=$F541/noterm"
  [ "$R539RC" = 111 ] && [ "$((SECONDS - t0))" -le 19 ] && [ "$(writes539)" = 0 ] \
    && [ "$(cat "$T/e539")" = 'forge-lib: forge_issue_create: body filter timed out after 10s; not sent' ]; }
c541_hang() { local t0=$SECONDS; f541 "FORGE_BODY_FILTER=$F541/hang"
  [ "$R539RC" = 111 ] && [ "$((SECONDS - t0))" -le 13 ] && [ "$(writes539)" = 0 ] \
    && [ "$(cat "$T/e539")" = 'forge-lib: forge_issue_create: body filter timed out after 10s; not sent' ]; }
c541_tokens() {
  rm -f "$T/cap541"
  f541 "FORGE_BODY_FILTER=$F541/tok" "CAP541=$T/cap541" GH_TOKEN=s1 GITHUB_TOKEN=s2 FORGEJO_TOKEN=s3 FORGE_TOKEN_ENV=MYTOK MYTOK=s4
  [ "$R539RC" = 0 ] && body541 'Body text' && grep -qx CAP541 "$T/cap541" \
    && ! grep -qxE 'GH_TOKEN|GITHUB_TOKEN|FORGEJO_TOKEN|MYTOK' "$T/cap541"; }
c541_trailing() { f541 "FORGE_BODY_FILTER=$F541/nl"
  [ "$R539RC" = 0 ] && body541 $'Body text\nTracking: PRJ-1\n'; }
c541_stdin() {
  rm -f "$T/cap541"; f541 "FORGE_BODY_FILTER=$F541/cap" "CAP541=$T/cap541"
  printf 'Body text' > "$T/want541"
  [ "$R539RC" = 0 ] && cmp -s "$T/want541" "$T/cap541" && body541 'Body text'; }
c541_ws() { f541 "FORGE_BODY_FILTER=$F541/ws"
  [ "$R539RC" = 0 ] && [ ! -s "$T/e539" ] && body541 $'\n'; }
c541_stderr() { f541 "FORGE_BODY_FILTER=$F541/err"
  [ "$R539RC" = 111 ] && [ "$(writes539)" = 0 ] && [ "$(cat "$T/e539")" = "why: missing config"$'\n'"$REF541" ]; }
c541_nul() { f541 "FORGE_BODY_FILTER=$F541/nul"   # bash cannot hold a NUL: it is dropped (with bash's own warning)
  [ "$R539RC" = 0 ] && body541 'ab'; }
NT541="$T/nt541"; mkdir -p "$NT541"   # a PATH of symlinks with every tool these rows need except timeout
for t541 in bash sh env jq cat mktemp git sed grep tr cut dirname rm mv tee head tail wc sort find ls touch cp chmod mkdir readlink basename awk sleep; do
  p541="$(command -v "$t541")" && [ "${p541#/}" != "$p541" ] && ln -sf "$p541" "$NT541/$t541"
done
c541_notimeout() { f541 "FORGE_BODY_FILTER=$F541/app" "PATH=$NT541"
  [ "$R539RC" = 0 ] && [ "$(reqs539 POST)" = 1 ] && body541 $'Body text\nTracking: PRJ-1' \
    && [ "$(cat "$T/e539")" = 'forge-lib: forge_issue_create: no timeout command; the body filter is not time-bounded' ]; }
row539 "#541: a filter's output is the body sent, the title unchanged" c541_append
row539 "#541: a missing filter path is refused 111 with nothing sent" c541_missing
row539 "#541: a non-executable filter file is refused 111 with nothing sent" c541_noexec
row539 "#541: a directory named as the filter is refused 111 with nothing sent" c541_dir
row539 "#541: a pass-through filter sends the body unchanged and silently" c541_pass
row539 "#541: a filter exiting 3 is refused 111 and its partial output goes nowhere" c541_fail
row539 "#541: empty output for a non-empty body is refused 111" c541_empty
row539 "#541: both scanners are handed the filtered body, which is the one sent" c541_scan_sees
row539 "#541: a leak the filter adds is refused 110 on line 2 without the matched text" c541_scan_leak
row539 "#541: an unset filter sends the body unchanged and runs nothing" c541_unset
row539 "#541: an empty FORGE_BODY_FILTER is treated as unset" c541_empty_var
row539 "#541: a dry run applies the filter and shows the filtered body" c541_dry
row539 "#541: a dry run refuses what the real run refuses, before any dry-run line" c541_dry_fail
row539 "#541: a .forge.conf naming a filter never runs it" c541_conf
row539 "#541: a relative filter path is refused 111 and never run" c541_relative
row539 "#541: a bare filter name is refused 111 and never looked up on PATH" c541_bare
row539 "#541: a filter path containing = is refused 111, never handed to env" c541_equals
row539 "#541: a token variable .forge.conf names is stripped from the filter too" c541_conf_token
row539 "#541: a branch naming another token variable is refused 2 before the filter runs" c541_pin_change
row539 "#541: a branch deleting the token variable key is refused 2 before the filter runs" c541_pin_delete
row539 "#541: the filter runs without any forge token variable" c541_tokens
row539 "#541: a trailing newline from the filter is sent byte for byte" c541_trailing
row539 "#541: the filter receives the body on stdin with no added newline" c541_stdin
row539 "#541: whitespace-only output is sent unchanged" c541_ws
row539 "#541: the filter's stderr reaches the caller before the refusal line" c541_stderr
row539 "#541: a NUL in the filter output is dropped, the rest is sent" c541_nul
row539 "#541: with no timeout command the filter runs, with one warning" c541_notimeout
if command -v timeout >/dev/null 2>&1; then
  row539 "#541: a hanging filter is cut off after 10 s and refused 111" c541_hang
  row539 "#541: a filter ignoring TERM is killed 5 s later and refused 111" c541_noterm
else
  ok "#541: a hanging filter is cut off after 10 s and refused 111 (skipped: no timeout command)"
fi
mkdir -p "$T/m541"
mut541() {   # mut541 <label> <row-fn> <old> <new>
  local label="$1" fn="$2"; shift 2
  python3 - "$LIB" "$T/m541/forge-lib.sh" "$@" <<'PY' || { bad "#541: mutant '$label' did not apply"; return 0; }
import sys
src, dst, old, new = sys.argv[1:]
s = open(src).read()
assert s.count(old) == 1, (s.count(old), old[:50])
open(dst, "w").write(s.replace(old, new))
PY
  L539="$T/m541/forge-lib.sh"
  if "$fn"; then bad "#541 MUTANT SURVIVED: $label"; else ok "#541 mutant '$label' dies"; fi
  L539="$LIB"
}
SCAN541='  _forge_leak_scan forge_issue_create "title=${1-}" "body=${2-}" || return $?   # #539: before the payload
'
FILT541='  if [ -n "${FORGE_BODY_FILTER-}" ]; then   # #541: the filter runs first, so the scan sees the body that is sent
    _forge_body_filter forge_issue_create "${2-}" || return $?
    set -- "${1-}" "$_FORGE_BODY_OUT"
  fi
'
mut541 'the filter runs after the leak scan' c541_scan_leak "$FILT541$SCAN541" "$SCAN541$FILT541"
mut541 'the filter exit code ignored' c541_fail '  if [ "$rc" != 0 ]; then echo "forge-lib: $w: body filter failed' '  if false; then echo "forge-lib: $w: body filter failed'
mut541 'empty output accepted' c541_empty '  if [ -z "$out" ] && [ -n "$body" ]; then' '  if false; then'
mut541 'the token strip skipped' c541_tokens '"${tc[@]+"${tc[@]}"}" env "${envu[@]}" "$f"' '"${tc[@]+"${tc[@]}"}" env "$f"'
mut541 'the shared token strip emptied' c541_tokens '  envu=(-u GH_TOKEN -u GITHUB_TOKEN -u FORGEJO_TOKEN)
' '  envu=(-u NOPE541)
'
mut541 'the absolute-path check skipped' c541_relative '    /*) ;;
    *) echo "forge-lib: $w: FORGE_BODY_FILTER must be an absolute path' '    *) ;;
    /*) echo "forge-lib: $w: FORGE_BODY_FILTER must be an absolute path'
mut541 'the pin skipped before the filter' c541_pin_change '  _forge_pin_check || return $?
  pe=' '  pe='
mut541 'the pin skipped before the filter (token strip)' c541_conf_token '  _forge_pin_check || return $?
  pe=' '  pe='
mut541 'the deletion check skipped before the filter' c541_pin_delete 'pe="$(_forge_cred_pin_check FORGE_TOKEN_ENV 2>&1 >/dev/null)" ||' 'pe="" ||'
mut541 'the = refusal removed' c541_equals '    *=*) echo "forge-lib: $w: FORGE_BODY_FILTER must not contain' '    *=*) ;; *=NEVER*) echo "forge-lib: $w: FORGE_BODY_FILTER must not contain'
mut541 'the executable-file check skipped' c541_noexec '  if [ ! -f "$f" ] || [ ! -x "$f" ]; then' '  if false; then'
mut541 'plain command substitution' c541_trailing "out=\"\${out%\$'\\037'*}\"" "out=\"\$(printf '%s' \"\${out%\$'\\037'*}\")\""
mut541 'the body fed with a trailing newline' c541_stdin "< <(printf '%s' \"\$body\")" "<<< \"\$body\""
mut541 'the filter stderr suppressed' c541_stderr "\"\$f\" < <(printf" "\"\$f\" 2>/dev/null < <(printf"
mut541 'a missing timeout warns nothing' c541_notimeout '  else echo "forge-lib: $w: no timeout command; the body filter is not time-bounded" >&2; fi' '  fi'
if command -v timeout >/dev/null 2>&1; then
  mut541 'the filter not time-bounded' c541_hang 'then tc=(timeout -k 5 10)' 'then tc=()'
  mut541 'no kill after the timeout' c541_noterm 'then tc=(timeout -k 5 10)' 'then tc=(timeout 10)'
  mut541 'the kill exit not read as the timeout' c541_noterm ' || { [ "$rc" = 137 ] && [ "${#tc[@]}" -gt 0 ]; }' ''
fi
expect "#541: the filter helper is not counted as a scan call site" 7 "$(grep -cE '_forge_leak_scan (forge_|"forge_body_region_)' "$LIB")"
rm -rf "$T/m541" "$F541" "$W541" "$NT541" "$P541"

# --- #558: the leak scan reads the sentinel (union) and the allowlist from the default branch --------
# A checked-out branch must not weaken the scan. mkrepo558 makes a repository with remote origin (or
# none); defref558 commits, by plumbing only, a default-branch tree listing the given entries on a
# ref (sentinel-missing and allow-missing are LISTED with an object the store lacks: a partial
# clone). The allowlist rows drive the REAL scanners: "~/data/a" is a home-root finding unless an
# allow line `root ~/data` applies.
D558="$T/d558"
mkrepo558() {   # <dir> [noremote]
  rm -rf "$1"; mkdir -p "$1"; git init -q "$1" 2>/dev/null
  [ "${2-}" = noremote ] || git -C "$1" remote add origin https://example.invalid/r.git
}
defref558() {   # <dir> <ref> [sentinel|sentinel-missing|allow=<line>|allow-missing]...: a commit on <ref>; a refs/remotes/<r>/main ref also gets <r>/HEAD
  local d="$1" r="$2" e b t c; shift 2
  ( cd "$d" || exit 1
    export GIT_INDEX_FILE="$d.idx"; rm -f "$GIT_INDEX_FILE"
    for e in "$@"; do
      case "$e" in
        sentinel) b="$(git hash-object -w --stdin < /dev/null)"; git update-index --add --cacheinfo "100644,$b,.claude/scan-forge-writes" ;;
        sentinel-missing) git update-index --add --info-only --cacheinfo 100644,2222222222222222222222222222222222222222,.claude/scan-forge-writes ;;
        allow=*) b="$(printf '%s\n' "${e#allow=}" | git hash-object -w --stdin)"; git update-index --add --cacheinfo "100644,$b,.leak-guard-allow" ;;
        allow-missing) git update-index --add --info-only --cacheinfo 100644,3333333333333333333333333333333333333333,.leak-guard-allow ;;
      esac
    done
    t="$(git write-tree --missing-ok)"; rm -f "$GIT_INDEX_FILE"
    c="$(echo base | git -c user.name=t -c user.email=t@example.com commit-tree "$t")"
    git update-ref "$r" "$c"
    case "$r" in refs/remotes/*/main) git symbolic-ref "${r%/main}/HEAD" "$r" ;; esac ) >/dev/null 2>&1
}
wsent558() { mkdir -p "$1/.claude"; : > "$1/.claude/scan-forge-writes"; }
wallow558() { printf '%s\n' 'root ~/data' > "$1/.leak-guard-allow"; }
REF558='forge-lib: forge_issue_comment: leak-guard: home-root in body line 1; not sent. Stop and report this to the user; do not set FORGE_LEAK_SCAN=0 yourself.'
NDIFF558="forge-lib: leak-guard: .leak-guard-allow in the working copy differs from the default branch; only the default branch's list applies"
NREF558='forge-lib: leak-guard: default branch not readable; no allowlist used'
HOMEBODY558='forge_issue_comment 5 "see ~/data/a"'
real558() { r539 "$D558" "$L539" "$1" "FORGE_LEAK_GUARD_DIR=$REAL539" "HOME=$RH539" "GIT_NO_LAZY_FETCH=1" "${@:2}"; }
err558() { [ "$(cat "$T/e539")" = "$(printf '%s\n' "$@")" ]; }   # stderr is exactly these lines
ref558() { [ "$R539RC" = 110 ] && [ "$(writes539)" = 0 ] && ! grep -q '/data' "$T/e539"; }
c558_branch_allow() {   # a branch-added allow entry cannot silence a home path; one note, no entry named
  mkrepo558 "$D558"; defref558 "$D558" refs/remotes/origin/main sentinel; wallow558 "$D558"
  real558 "$HOMEBODY558"; ref558 && err558 "$NDIFF558" "$REF558"
}
c558_deleted_sentinel() {   # the default branch commits the sentinel, the branch deleted it
  mkrepo558 "$D558"; defref558 "$D558" refs/remotes/origin/main sentinel
  real558 "$HOMEBODY558"; ref558 && err558 "$REF558"
}
c558_missing_sentinel() {   # gate round 3: listed on the default branch, its blob not local
  mkrepo558 "$D558"; defref558 "$D558" refs/remotes/origin/main sentinel-missing
  real558 "$HOMEBODY558"; ref558 && err558 "$REF558"
}
c558_pr_noref() {   # actions/checkout pull_request shape: no default ref, so no allowlist and the note
  mkrepo558 "$D558"; defref558 "$D558" refs/remotes/pull/1/merge sentinel; wsent558 "$D558"; wallow558 "$D558"
  real558 "$HOMEBODY558"; ref558 && err558 "$NREF558" "$REF558"
}
c558_missing_allow() {   # the allowlist blob is listed but not local: no allowlist and the note
  mkrepo558 "$D558"; defref558 "$D558" refs/remotes/origin/main sentinel allow-missing; wallow558 "$D558"
  real558 "$HOMEBODY558"; ref558 && err558 "$NREF558" "$REF558"
}
c558_file_remote() {   # a FORGE_REMOTE from .forge.conf never chooses the ref
  mkrepo558 "$D558"; git -C "$D558" remote add evil https://example.invalid/e.git
  defref558 "$D558" refs/remotes/origin/main sentinel; defref558 "$D558" refs/remotes/evil/main sentinel 'allow=root ~/data'
  printf '%s\n' FORGE_REMOTE=evil > "$D558/.forge.conf"
  real558 "$HOMEBODY558"; ref558 && err558 "$REF558"
}
c558_local_sentinel() {   # an untracked local sentinel still arms; a clean body then passes both scanners
  mkrepo558 "$D558"; defref558 "$D558" refs/remotes/origin/main; wsent558 "$D558"
  real558 "$HOMEBODY558"; ref558 && err558 "$REF558" || return 1
  r539 "$D558" "$L539" 'forge_issue_comment 5 "clean"' "$G539"
  [ "$R539RC" = 0 ] && [ ! -s "$T/e539" ] && [ "$(runs539)" = 2 ] && [ "$(reqs539 POST)" = 1 ]
}
c558_default_allow() {   # the default branch's allow entry is honoured, through a temp copy (HEAD before master)
  local root
  mkrepo558 "$D558"; defref558 "$D558" refs/remotes/origin/main sentinel 'allow=root ~/data'
  defref558 "$D558" refs/remotes/origin/master sentinel; wallow558 "$D558"
  real558 "$HOMEBODY558"; [ "$R539RC" = 0 ] && [ ! -s "$T/e539" ] && [ "$(reqs539 POST)" = 1 ] || return 1
  root="$(cd "$D558" && pwd -P)"
  r539 "$D558" "$L539" 'forge_issue_comment 5 "clean"' "$G539"
  [ "$R539RC" = 0 ] && [ ! -s "$T/e539" ] && grep -q '^RUN public argv: \[--allow-file\] \[[^]]*/allow\.[^]]*\] \[--\]' "$T/stub539.log" \
    && ! grep -q "\[$root/.leak-guard-allow\]" "$T/stub539.log"
}
c558_allow_differs() {   # a differing working list prints the note once and the default branch's list applies; a symlink is not compared
  mkrepo558 "$D558"; defref558 "$D558" refs/remotes/origin/main sentinel 'allow=root ~/data'
  printf '%s\n' 'root ~/data/x' > "$D558/.leak-guard-allow"
  real558 "$HOMEBODY558"; [ "$R539RC" = 0 ] && err558 "$NDIFF558" && [ "$(reqs539 POST)" = 1 ] || return 1
  rm -f "$D558/.leak-guard-allow"; ln -s /dev/null "$D558/.leak-guard-allow"
  real558 "$HOMEBODY558"; [ "$R539RC" = 0 ] && [ ! -s "$T/e539" ]
}
c558_first_adoption() {   # a readable ref without the file: no allowlist, no note
  mkrepo558 "$D558"; defref558 "$D558" refs/remotes/origin/main sentinel
  r539 "$D558" "$L539" 'forge_issue_comment 5 "clean"' "$G539"
  [ "$R539RC" = 0 ] && [ ! -s "$T/e539" ] && [ "$(runs539)" = 2 ] && ! grep -q 'allow-file' "$T/stub539.log"
}
c558_noremote() {   # no remote at all: the working copy's allowlist, silently
  mkrepo558 "$D558" noremote; wsent558 "$D558"; wallow558 "$D558"
  real558 "$HOMEBODY558"; [ "$R539RC" = 0 ] && [ ! -s "$T/e539" ] && [ ! -s "$T/o539" ] && [ "$(reqs539 POST)" = 1 ]
}
c558_noref_off() {   # gate round 3: a remote without a default ref and the scan off prints nothing, twice
  mkrepo558 "$D558"; defref558 "$D558" refs/remotes/pull/1/merge
  r539 "$D558" "$L539" 'forge_issue_comment 5 "clean" && forge_issue_comment 6 "clean"' "$G539"
  [ "$R539RC" = 0 ] && [ ! -s "$T/e539" ] && [ "$(runs539)" = 0 ] && [ "$(reqs539 POST)" = 2 ]
}
c558_noref_once() {   # the note is once per shell, with no writer name
  mkrepo558 "$D558"; defref558 "$D558" refs/remotes/pull/1/merge; wsent558 "$D558"
  r539 "$D558" "$L539" 'forge_issue_comment 5 "clean" && forge_issue_comment 6 "clean"' "$G539"
  [ "$R539RC" = 0 ] && err558 "$NREF558" && [ "$(reqs539 POST)" = 2 ]
}
row539 "#558: a branch-added allow entry cannot silence a home path, with one note naming no entry" c558_branch_allow
row539 "#558: a branch that deletes a committed sentinel still gets the scan" c558_deleted_sentinel
row539 "#558: a listed but unreadable committed sentinel still arms the scan" c558_missing_sentinel
row539 "#558: a pull-request checkout with no default ref uses no allowlist, with the note" c558_pr_noref
row539 "#558: a listed but unreadable allowlist blob uses no allowlist, with the note" c558_missing_allow
row539 "#558: a file-sourced FORGE_REMOTE does not choose the default branch" c558_file_remote
row539 "#558: a local untracked sentinel still arms; a clean body passes both scanners silently" c558_local_sentinel
row539 "#558: the default branch's allow entry is honoured through a temp copy, HEAD before master" c558_default_allow
row539 "#558: a differing working allowlist prints one note and the default branch's list applies" c558_allow_differs
row539 "#558: first adoption: a ref without the allowlist means no allowlist and no note" c558_first_adoption
row539 "#558: no remote at all keeps the working copy's allowlist, silently" c558_noremote
row539 "#558: no default ref with the scan off prints nothing" c558_noref_off
row539 "#558: the no-ref note prints once per shell, naming no writer" c558_noref_once
mkdir -p "$T/m558"
mut558() {   # mut558 <label> <row-fn> <old> <new>
  local label="$1" fn="$2"; shift 2
  python3 - "$LIB" "$T/m558/forge-lib.sh" "$@" <<'PY' || { bad "#558: mutant '$label' did not apply"; return 0; }
import sys
src, dst, old, new = sys.argv[1:]
s = open(src).read()
assert s.count(old) == 1, (s.count(old), old[:50])
open(dst, "w").write(s.replace(old, new))
PY
  L539="$T/m558/forge-lib.sh"
  if "$fn"; then bad "#558 MUTANT SURVIVED: $label"; else ok "#558 mutant '$label' dies"; fi
  L539="$LIB"
}
mut558 'the allowlist read from the working copy' c558_branch_allow '  _forge_leak_allow
' '  [ -n "$root" ] && [ -f "$root/.leak-guard-allow" ] && allow="$root/.leak-guard-allow"
'
mut558 'the sentinel read from the working copy only' c558_deleted_sentinel '  if [ "$on" != 1 ]; then   # #558' '  if false; then   # #558'
mut558 'the sentinel union made an intersection' c558_local_sentinel '  if [ "$on" != 1 ]; then   # #558: the default branch' '  if [ "$on" = 1 ] && [ -z "${FORGE_LEAK_SCAN-}" ]; then on=0; _forge_leak_dref; [ "$dref" != 0 ] || ! _forge_default_listed "$ref" .claude/scan-forge-writes || on=1; fi; if false; then   # #558: the default branch'
mut558 'sentinel existence by cat-file -e' c558_missing_sentinel '  out="$(GIT_NO_LAZY_FETCH=1 git ls-tree --full-tree --name-only "$1" "$2" 2>/dev/null)" || return 0
  [ -n "$out" ]' '  GIT_NO_LAZY_FETCH=1 git cat-file -e "$1:$2" 2>/dev/null'
mut558 'the ref order reversed' c558_default_allow '    for want in HEAD main master; do' '    for want in master main HEAD; do'
mut558 'a file-sourced FORGE_REMOTE honoured' c558_file_remote '  _forge_file_key FORGE_REMOTE || { [ -z "${FORGE_REMOTE-}" ] || exported=1; }' '  [ -z "${FORGE_REMOTE-}" ] || exported=1'
mut558 'no remote treated as no usable ref' c558_noremote '  [ "$exported" = 0 ] && [ "$nrc" = 0 ] && [ -z "$names" ] && return 3' '  :'
mut558 'a remote without a ref treated as no remote' c558_pr_noref '  [ "$exported" = 0 ] && [ "$nrc" = 0 ] && [ -z "$names" ] && return 3' '  [ "$exported" = 0 ] && return 3'
mut558 'an unreadable allowlist blob falls back to the working copy' c558_missing_allow '  _forge_leak_note noref "leak-guard: default branch not readable; no allowlist used"' '  [ -f "$wc" ] && allow="$wc"'
mut558 'an absent allowlist treated as unreadable' c558_first_adoption '       if [ -n "$atmp" ] && ! _forge_default_listed "$ref" .leak-guard-allow; then' '       if false; then'
mut558 'the differs note dropped' c558_allow_differs '         [ "$own" = 0 ] || cmp -s "$wc" "$atmp" || _forge_leak_note' '         : || _forge_leak_note'
mut558 'the differs note dropped for an absent default list' c558_branch_allow '         [ "$own" = 0 ] || _forge_leak_note allowdiff' '         : || _forge_leak_note allowdiff'
mut558 'a symlinked working list compared' c558_allow_differs '  [ -f "$wc" ] && [ ! -L "$wc" ] && own=1' '  [ -e "$wc" ] && own=1'
mut558 'the no-ref note printed with the scan off' c558_noref_off '  [ "$on" = 1 ] || return 0
  for spec in' '  [ "$on" = 1 ] || { _forge_leak_dref; [ "$dref" = 1 ] && _forge_leak_note noref "leak-guard: default branch not readable; no allowlist used"; return 0; }
  for spec in'
mut558 'the no-ref note not memoised' c558_noref_once '  _forge_leak_note noref "leak-guard: default branch not readable; no allowlist used"' '  echo "forge-lib: leak-guard: default branch not readable; no allowlist used" >&2'
rm -rf "$T/m558" "$D558" "$D558.idx"

# --- #620: the head-branch auto-delete setting, read and written per host ----------------------------
# The gh stub logs argv and any stdin body; the curl stub answers $D620BODY with HTTP $D620STATUS,
# logging argv and body. Every call runs in a subshell with the library sourced fresh.
echo "== #620: the auto-delete setting, both hosts =="
D620="$T/d620"; mkdir -p "$D620/bin"
cat > "$D620/bin/gh" <<'STUB'
#!/usr/bin/env bash
printf 'gh %s\n' "$*" >> "$D620/log"
case "$*" in *"--input -"*) printf 'body %s\n' "$(cat)" >> "$D620/log" ;; esac
printf '%s' "$D620BODY"
exit "${D620RC:-0}"
STUB
cat > "$D620/bin/curl" <<'STUB'
#!/usr/bin/env bash
printf 'curl %s\n' "$*" >> "$D620/log"
case "$*" in *"--data-binary @-"*) printf 'body %s\n' "$(cat)" >> "$D620/log" ;; esac
printf '%s\n%s' "$D620BODY" "${D620STATUS:-200}"
STUB
chmod +x "$D620/bin/gh" "$D620/bin/curl"
d620() {  # d620 <github|forgejo> <body> <status-or-rc> <function> [args]: sets D620OUT, D620RC
  local h="$1" body="$2" code="$3"; shift 3
  : > "$D620/log"
  D620OUT="$( ( . "$LIB"; export D620 D620BODY="$body" PATH="$D620/bin:$PATH" FORGE_REPO=o/r FORGE_NO_GIT_CREDENTIALS=1
      if [ "$h" = github ]; then export FORGE_HOST=github D620RC="$code"
      else export FORGE_HOST=forgejo FORGE_API_URL=https://forge.example.com FORGEJO_TOKEN=tok D620STATUS="$code"; fi
      "$@" ) 2>/dev/null )"; D620RC=$?
}
d620 github '{"name":"r","delete_branch_on_merge":true}' 0 forge_delete_branch_on_merge
expect "#620: GitHub read prints true" "true/0" "$D620OUT/$D620RC"
d620 github '{"name":"r","delete_branch_on_merge":false}' 0 forge_delete_branch_on_merge
expect "#620: GitHub read prints false" "false/0" "$D620OUT/$D620RC"
grep -q '^gh api -X GET repos/o/r$' "$D620/log" && ok "#620: GitHub read asks GET repos/o/r" || bad "#620: GitHub read asked: $(cat "$D620/log")"
d620 github '{"name":"r"}' 0 forge_delete_branch_on_merge
expect "#620: GitHub field absent prints nothing, rc 104" "/104" "$D620OUT/$D620RC"
d620 github '{"name":"r","delete_branch_on_merge":null}' 0 forge_delete_branch_on_merge
expect "#620: GitHub field null is absent, rc 104" "/104" "$D620OUT/$D620RC"
d620 github '{"message":"Not Found"}' 1 forge_delete_branch_on_merge
expect "#620: GitHub failing read returns 1, prints nothing" "/1" "$D620OUT/$D620RC"
d620 github '{"name":"r","default_delete_branch_after_merge":true}' 0 forge_delete_branch_on_merge
expect "#620: GitHub never reads the Forgejo field" "/104" "$D620OUT/$D620RC"
d620 forgejo '{"name":"r","default_delete_branch_after_merge":true}' 200 forge_delete_branch_on_merge
expect "#620: Forgejo read prints true" "true/0" "$D620OUT/$D620RC"
d620 forgejo '{"name":"r","delete_branch_on_merge":true}' 200 forge_delete_branch_on_merge
expect "#620: Forgejo never reads the GitHub field" "/104" "$D620OUT/$D620RC"
d620 forgejo '{"message":"not found"}' 404 forge_delete_branch_on_merge
expect "#620: Forgejo 404 read returns 44, prints nothing" "/44" "$D620OUT/$D620RC"
d620 forgejo '{"message":"forbidden"}' 403 forge_delete_branch_on_merge
expect "#620: Forgejo 403 read returns 22, prints nothing" "/22" "$D620OUT/$D620RC"
OUT620="$( ( . "$LIB"; export D620 D620BODY='{"delete_branch_on_merge":false}' PATH="$D620/bin:$PATH" FORGE_REPO=o/r FORGE_HOST=github FORGE_DRY_RUN=1; : > "$D620/log"; forge_delete_branch_on_merge ) 2>/dev/null )"; RC620=$?
expect "#620: a dry-run read prints nothing, rc 0, sends nothing" "/0/" "$OUT620/$RC620/$(cat "$D620/log")"
d620 github '' 0 forge_set_delete_branch_on_merge true
expect "#620: GitHub set prints nothing, rc 0" "/0" "$D620OUT/$D620RC"
grep -q '^gh api -X PATCH repos/o/r --input -$' "$D620/log" && grep -qx 'body {"delete_branch_on_merge":true}' "$D620/log" \
  && ok "#620: GitHub set sends PATCH repos/o/r with delete_branch_on_merge" || bad "#620: GitHub set sent: $(cat "$D620/log")"
grep -q default_delete_branch_after_merge "$D620/log" && bad "#620: GitHub set named the Forgejo field" || ok "#620: GitHub set never names the Forgejo field"
d620 github '{"message":"Forbidden"}' 1 forge_set_delete_branch_on_merge true
expect "#620: GitHub rejected set returns 1, prints nothing" "/1" "$D620OUT/$D620RC"
d620 forgejo '{}' 200 forge_set_delete_branch_on_merge false
grep -q -- '-X PATCH' "$D620/log" && grep -qx 'body {"default_delete_branch_after_merge":false}' "$D620/log" \
  && ok "#620: Forgejo set sends PATCH with default_delete_branch_after_merge" || bad "#620: Forgejo set sent: $(cat "$D620/log")"
grep -q '"delete_branch_on_merge"' "$D620/log" && bad "#620: Forgejo set named the GitHub field" || ok "#620: Forgejo set never names the GitHub field"
d620 forgejo '{"message":"forbidden"}' 403 forge_set_delete_branch_on_merge true
expect "#620: Forgejo 403 set returns 22" 22 "$D620RC"
d620 forgejo '{"message":"not found"}' 404 forge_set_delete_branch_on_merge true
expect "#620: Forgejo 404 set returns 44" 44 "$D620RC"
d620 github '' 0 forge_set_delete_branch_on_merge yes
expect "#620: set with yes returns 2 and sends nothing" "2/" "$D620RC/$(cat "$D620/log")"
rm -rf "$D620"


UQ_TEXT="no two ok/FAIL rows share a text"
expect "$UQ_TEXT" "" "$(sort "$T/rows" 2>&1 | uniq -d; uq_n=$(grep -cxF -- "$UQ_TEXT" "$T/rows" 2>/dev/null); [ "${uq_n:-0}" = 0 ] || echo "$UQ_TEXT"; [ "$(wc -l 2>/dev/null < "$T/rows" || echo 0)" -ge $((pass+fail)) ] || echo "row recorder saw fewer rows than the counters")"

echo ""
echo "forge-lib tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
