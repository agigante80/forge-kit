---
name: forge-host
description: Make governance components forge-host-aware (GitHub or self-hosted Forgejo/Gitea) instead of GitHub-only, through `forge-lib.sh` and its host-agnostic `forge_*` operations. Use when a project is migrating repos from GitHub to a self-hosted Forgejo, when a component shells out to `gh` but the repo may be on Forgejo, or when you need deterministic per-repo host detection.
---

<!-- forge-host-version: 60 -->

# forge-host: host-aware forge operations

Several forge-kit components assume GitHub: they shell out to `gh`, hit `api.github.com`, read
`.github/workflows/`, or carry a `{{GITHUB_REPO}}` placeholder. When a repo moves to a self-hosted
**Forgejo** (or Gitea) instance, those stop working. This skill makes the forge operations
**host-aware** behind one adapter, so the same governance logic runs on either host.

> **One adapter, not two skills.** Closing an issue, cutting a release, or checking CI is the *same
> contract* with a *different transport*, an adapter concern. A single `forge-lib.sh` (the analogue
> of `release-automation`'s `version-lib.sh`) keeps the contract in one place; per-host quirks live
> in `references/`, not a second skill.

## The model

- **Detect the host per-repo** (never assume GitHub), deterministically, so it works unattended in
  CI/hooks, not just interactively.
- **Abstract the operations** the components need (issues, comments, releases/tags, CI status)
  behind `forge_*` functions with two backends: **GitHub (`gh`)** and **Forgejo (`curl` + REST)**.
- **Additive:** a repo with no `.forge.conf` defaults to GitHub and behaves exactly as today.

Both backends speak **REST** (GitHub via `gh api`, Forgejo via `curl`), *not* `gh`'s porcelain,
because Forgejo's API is the Gitea API, whose JSON shapes for issues/releases/comments closely
match GitHub's REST, so callers' `jq` parsing stays identical across hosts.

## Host detection (first match wins, deterministic)

1. `$FORGE_HOST` env var: explicit override (e.g. in CI).
2. A committed **`.forge.conf`** at the repo root (`assets/forge.conf.example`).
3. The git remote URL (`FORGE_REMOTE`, else `origin`, else the only remote when exactly one exists, #560): an authority host of `github.com` (or `ssh.github.com`) → github, decided
   by URL form and never by a glob (#212); otherwise forgejo **iff** a Forgejo API URL is
   configured, else github.

The committed `.forge.conf` is the canonical answer for a repo that has **both** remotes during
migration: detection must not "ask" in automation. A GitHub-only repo needs no config.

**The default-branch pin (v50, #517).** `FORGE_HOST`, `FORGE_API_URL`, `FORGE_REPO` and `FORGE_REMOTE` choose where the token goes, and a checked-out pull request branch can edit the file. Since v59 (#546) `FORGE_TOKEN_ENV` and `FORGE_NO_GIT_CREDENTIALS` join them, as they choose which token or credential is sent. So each of those six that comes FROM `.forge.conf` must equal the file on the default branch (`refs/remotes/<remote>/HEAD`, else `main`, else `master`; the remote is an EXPORTED `FORGE_REMOTE`, else the only remote when exactly one exists, else `origin`, never the file's own, #542). A difference is refused, rc 2, before any request, `gh` call or token read, on either host and under `FORGE_DRY_RUN=1`, in `forge_api`, `forge_api_paginate`, `forge_url_check` and `_forge_dry_url_check` (not in `forge_host`, so the adapt probe and `detect` still run). An exported value is yours and is never compared, so exporting is the override: do it only if you wrote the change. If no reference is readable (a shallow CI clone) the check is skipped with one note, and the unverified keys stay unverified. **An automated agent must stop and report this; never export a key or FORGE_REMOTE to proceed.** Values compare as effective values (an unset `FORGE_TOKEN_ENV` is `FORGEJO_TOKEN`; dropping an opt-out the default branch sets is refused, adding one is not), and deleting the token keys from the working copy is refused too, lazily, just before the token or `git credential` is read. A first adoption with no `.forge.conf` on the default branch needs the human to export the keys it sets.

## The adapter (`assets/forge-lib.sh`)

Source it; call `forge_*` instead of `gh` directly:

| Function | Purpose |
|---|---|
| `forge_host` / `forge_repo` / `forge_api_base` | detection + identity |
| `forge_api <METHOD> <path> [body]` | authenticated REST call (the low-level primitive) |
| `forge_issue_view <n>` / `forge_issue_list [state]` | read issues |
| `forge_issue_comment <n> <body>` / `forge_issue_close <n>` / `forge_issue_edit <n> <body>` | act on issues (edit REPLACES the body and refuses an empty one). A body of any size travels on stdin, never as one argument (#409), and a body that cannot be built returns 2, dry run included. Silent on success; on a Forgejo 404 each prints one stderr line naming the function and the issue and returns 44 (#229; on GitHub `gh` prints its own line and the code is `gh`'s), so check the exit code, never the silence |
| `forge_issue_create <title> <body>` | open an issue (labels omitted, added with the next op; an exported `FORGE_BODY_FILTER` rewrites the body first, rc 111 on refusal, #541) |
| `forge_issue_label <n> <name…>` | add labels by name (Forgejo: resolves names→IDs against repo AND org labels, all pages; REFUSE-ALL contract: any unresolvable name fails the whole call non-zero and applies nothing, so check the exit and create missing labels first) |
| `forge_api_paginate <path>` | GET every page of a LIST endpoint as one JSON array (github: `gh api --paginate`; forgejo: page/limit loop, clamp-proof empty-page termination, and a stop on a page whose ids repeat the last page's, since Gitea's per-issue comments endpoint ignores `page`, #228). Use it for ANY list endpoint (`/milestones`, `/labels`, ...): a plain `forge_api GET` returns one server page and silently truncates |
| `forge_body_region_get <n> <region>` | the current content of one marker-delimited region of an issue body, empty and rc 0 when absent. NO prefix check: reading another component's region is not a write |
| `forge_body_region_set <n> <prefix> <region> <content> [top]` / `forge_body_region_clear <n> <prefix> <region>` | splice exactly one region, preserving every other byte; `top` places or MOVES it to the top of the body, below a first-line template marker (v27), and is reserved for `ticket-gate` (below). Refuses a region not owned by `<prefix>` (101), a body changed since read (102), and a malformed, unterminated or DUPLICATED marker pair (103). A bottom append below an unclosed fence closes it first, unless the fence holds a marker line: that refuses (103, #486) |
| `forge_body_section_append <n> <label> <content>` | append to ONE author section, found by a whole `#` heading line outside fences and regions (v47, #494). Refuses a section holding author text (108; a block whose first line does not end with `(gate-written, round N)` and is not `_No response_`), an absent heading (107), a duplicated one (109), content carrying a marker or heading line, a block whose first line does not end with that label, or an open fence (103) and a moved body (102) |
| `forge_body_compose_preserving <n> <new-body>` | a WHOLE-body write that re-threads EVERY region, the caller's own included, so an author-section rewrite cannot drop a region anyone wrote. A region restated in the new body is kept once, not duplicated |
| `forge_milestone_list` / `forge_milestone_create <title> [desc]` / `forge_milestone_close <title>` | milestones, with the host's id normalised: GitHub addresses one by its per-repo NUMBER, Forgejo by its `id`, and the list flattens both into one field so no caller has to know |
| `forge_issue_milestone_list` | EVERY open issue as `{number, milestone}`, the milestone being its title or `null`; it takes no argument, so filter by title yourself. PRs excluded on both hosts (Forgejo sends `"pull_request": null` on a plain issue, #446) |
| `forge_issue_milestone <n> <title\|"">` | put a ticket in a milestone, or take it out (#245). Refuses an unresolvable title rather than clearing the field. The CLEAR form is host-specific and the wrong one is SILENT: GitHub takes `null`, Forgejo takes the literal `0` and treats a `null` as "no change" while returning success |
| `forge_url_check` | silent rc 0 if the file-sourced keys match the default branch (the pin, below) and `FORGE_API_URL` would be accepted (https), else the refusal and rc 2. On GitHub only the pin runs, so it is not a no-op there. Reads no token (v38, #449; pin v50, #517) |
| `forge_delete_branch_on_merge` | `true` or `false`: whether the host deletes a pull request's head branch on merge (GitHub `delete_branch_on_merge`, Forgejo `default_delete_branch_after_merge`). rc 104 when the field is absent or not a boolean, which GitHub does for a caller without push access; `forge_api`'s rc on a failed read. Contract: `references/adopting-forge-lib.md` (v63, #620) |
| `forge_set_delete_branch_on_merge true\|false` | write that setting (a PATCH of the repository); any other argument is rc 2 and no request. Protect long-lived branches first (#620) |
| `forge_tag_exists <tag>` / `forge_release_create <tag> [title] [notes]` | releases/tags; `forge_tag_exists` shows `forge_api`'s stderr (a refusal says why, v48, #452) and on GitHub asks `git/ref/tags/<tag>` |
| `forge_workflow_dir` | the workflow directory the host's runner reads, relative to the current directory: on Forgejo the first existing of `.forgejo/workflows`, `.gitea/workflows`, `.github/workflows`; on GitHub `.github/workflows` only. None is rc 1 and no output; an invalid `FORGE_HOST` is `forge_host`'s line and rc (v61, #552) |
| `forge_ci_status <branch>` | `success\|failure\|cancelled\|pending\|none\|not_configured` on either host (Forgejo via the combined commit-status API; github via `gh run list`, also passing other raw GH conclusions like `timed_out` through). `cancelled` = superseded, not broken; `none` = asked, no run; `not_configured` = could not ask; an invalid `FORGE_HOST` also answers `not_configured` with rc 0, after the one host line on stderr (v29); on Forgejo, `forge_api`'s stderr passes through untouched (v37, #450), so a refusal such as an unlisted host says why instead of a bare `not_configured` (stdout is still one word, rc 0; a real HTTP failure prints its line, and `FORGE_DRY_RUN=1` its `[dry-run]` line) |

**Leak scan of caller-supplied text (v53, #539; rc 110).** `forge_issue_comment`, `forge_issue_edit`, `forge_issue_create`, `forge_release_create`, `forge_body_region_set`, `forge_body_compose_preserving` and `forge_body_section_append` run the leak-guard scanners over the text they are given, before any dry-run guard, when the project opted in (`.claude/scan-forge-writes` in the working copy or on the default branch, #558) or `FORGE_LEAK_SCAN=1`; the allowlist is the default branch's; a finding returns 110 and sends nothing. An agent that sees 110 stops and reports it, and never sets `FORGE_LEAK_SCAN=0` itself. Everything else fails open with one stderr note. Discovery, notes and the known gaps are in `references/adopting-forge-lib.md` and leak-guard's `references/forge-writes.md`.

**`forge_api` on an invalid host (v29, either host):** returns 2 with the one `forge_host` line on stderr and sends nothing, under `FORGE_DRY_RUN=1` too. Every writer and reader that goes through it inherits this; `forge_tag_exists` returns 2 then, meaning *could not ask*, not *tag absent*.

**`forge_api` exit codes (forgejo path, v5+):** 0 for 2xx, **44 for 404**, 22 for any other
non-2xx (including any 3xx: since v36 redirects are never followed; on a 301 or 307 update `FORGE_REPO` or `FORGE_API_URL` to the new location), and curl's own code for a transport failure. A
caller that treats every non-zero as fatal will now reject the ordinary "this owner is a user,
so it has no org labels" case; branch on 44. The status is NOT published as a variable,
because callers read the body with `$(...)` and a variable set in that subshell is discarded.

`FORGE_DRY_RUN=1` prints would-be requests (to stderr) instead of sending them, and that includes
GET: `forge_api` short-circuits on every method, so a read under the flag returns empty stdout with
rc 0 rather than the real body, not only a suppressed write. The one exception: a `FORGE_API_URL`
that is not http(s), or is unset, makes the read return rc 2, because the dry run validates the URL the real run would. A plain
`http://` URL without `FORGE_ALLOW_HTTP=1` is the one relaxation (v49, #527): a dry run sends nothing, so it prints one
`note: dry run only` line and carries on, where v38 refused. Scope it to the write step alone, or
clear it around a read that must see the host. Run `bash forge-lib.sh detect` for a one-line
host/repo/api/ci diagnostic.

**The body-region primitives are the write-authority contract, enforced rather than stated (#248).**
Three components edit a ticket body, and `forge_issue_edit` replaces the whole thing. The rule that
kept two of them apart was a sentence of prose, and a rule in a governance doc could not have
reached the third at all, because it ships in an OPTIONAL group the governance guard neither scans
nor can be made to scan. Every group that needs this already depends on this one, so the contract
lives here and fires at the write. Every reader follows #485's fence rule: a marker line inside a
fenced code block is text, and fence state is frozen inside a real region. The writes refuse
(103) a region left open at the body's end, which the freeze needs, and a body ending in an
unclosed fence holding a marker line; get refuses neither (v41, #486).

Two limits are stated rather than implied. It enforces DISJOINTNESS, not ownership: nothing stops a
caller declaring a prefix it does not own, which is acceptable because the failure prevented is a
full-body overwrite by a buggy component rather than impersonation by a hostile one. And
last-writer-wins is structural, since GitHub offers no `If-Match` on an issue-body PATCH, so the
re-read before the write narrows the window and cannot close it.

**`top` belongs to `ticket-gate`** (its `gate-verdict` region, through `gate-status.sh --stamp`), so
the verdict reads first. Any other writer, a project's own region included, passes `top` at most on
its first write and refreshes in place without it: two writers that both pass `top` swap places on
every write, and a region that claims to supersede "anything lower in the body" then misses the
verdict above it (#567).

`FORGE_DRY_RUN=1` decides BEFORE the fetch, not before the PATCH, and prints the CHARACTER count
of the argument. That placement is load-bearing: `forge_api` short-circuits every method including GET, so
a guard placed later would splice against an empty string and report success.

**`FORGE_DEBUG=1` makes the one routine explanation speak, and nothing else changes (#236).**
`forge_api_paginate` writes four kinds of line to stderr. Three are never gated: the identical-page
stop, which says the server is ignoring `page`, and the two failures that end the walk with rc 2. A
caller needs those whether or not it asked for them. One narrowing (v49, #524): on the issue comments
path (`/repos/*/issues/*/comments`) the identical-page line needs `FORGE_DEBUG=1`, because Forgejo's
`ListIssueComments` takes no `page` or `limit` and returns every comment on every page, so a repeat
there is the end of a complete list. The rule keys on the endpoint, never on a row count (a 60-comment
issue is as complete as a 4-comment one, and `rows < limit` is the inference #62 rejected); every other
path still warns ungated. The fourth, the ordinary end of a list, was
unconditional in v18 and printed once per list call, so a `/phase` read of a milestone opened with a
line per ticket before it said anything. It is quiet by default from v23 and returns under
`FORGE_DEBUG=1`. The test is `= 1`, the same shape `FORGE_DRY_RUN` uses, so `FORGE_DEBUG=no` is off.

**CI status degrades gracefully, and the vocabulary is honest (#193).** `not_configured` is
RESERVED for "could not ask" (unparseable remote, API error), and only then does a caller fall back
to a local gate (e.g. `make test`). "Asked and found nothing" is `none`, on both hosts, which
invites you to wait or to confirm there is no CI; it is not a licence to skip it. **The Forgejo
branch is implemented** via the combined commit-status endpoint (`/commits/{sha}/status`): Forgejo
Actions writes a commit status per job, so one call yields `success`/`failure`/`pending`. Two
things that endpoint gets wrong are corrected from what it already returns: a superseded run is
flattened to `failure`, and the per-job `description` ("Has been cancelled") turns it back into
`cancelled`, an unknown string falling to `failure` rather than to a false green; and `total_count:
0` means no status row YET, not no CI, so one page of `/actions/tasks` decides `pending` (a task for
the sha) or `none`. **Live-verified end to end**: a real runner executed a `.forgejo/workflows/`
job and the combined status flipped `pending` then `success`, with `forge_ci_status` returning
`success` for both SHA and branch refs (`references/forgejo-ci.md`). GitHub's combined status
does NOT reflect Actions (those are Checks), so the github path stays on `gh run list`.

## Install (what forge-adapt does)

1. Copy `assets/forge-lib.sh` into the project (e.g. `scripts/forge-lib.sh`), `chmod +x`,
   preserving its `# forge-lib-version: N` marker verbatim: the marker is what makes the
   installed copy visible to forge-adapt's `drift`/`refresh` (issue #64). A copy without a
   marker predates v1 and reports as `unversioned`.
2. For a **Forgejo** repo (or a dual-remote repo mid-migration), copy `assets/forge.conf.example`
   to `.forge.conf`, fill it in, and commit it. Export the token in the runtime env (never commit
   it). A GitHub-only repo needs neither.
3. Copy `assets/sync-labels.sh` alongside it, preserving its `# sync-labels-version: N` marker,
   and run it once so the project's `.github/labels.yml` is actually ON the host. Labels are a
   `forge_*` concern (issue #63) and this reads the same config: `sync-labels.sh` creates the
   missing labels and updates drifted ones, `--check` reports without writing, and neither ever
   deletes an undeclared label. Do not tell the user to run `gh label create` by hand: a
   declarative taxonomy nobody applies is exactly how forge-kit itself ended up with 18 labels
   declared and 4 present (issue #104).
4. Components adopt the adapter by replacing direct `gh` calls with `forge_*`; see
   `references/adopting-forge-lib.md` for the per-component swaps, and `references/forgejo.md`
   for the API differences that adapter accounts for (PR-versus-issue, pagination, auth header).

## Supplying the token locally

**The trust boundary (v36, #442; v40, #468).** A `FORGE_API_URL` read from the committed
`.forge.conf` is trusted exactly like one you export: there is no host allowlist and no per-machine
file (v36 to v39 had one; a stale `forge/hosts` is never read). The residual risk is accepted: a
cloned repository's `.forge.conf` can name the server that receives your token, so run forge-kit
commands only in repositories you trust. Since v50 (#517, widened by #546) the keys a pull request branch
changes are refused until they match the default branch (see the pin above), so the accepted risk
narrows to a repository whose default branch is itself hostile. The URL must be https unless YOU export `FORGE_ALLOW_HTTP=1` (the file
cannot), redirects are never followed, and the token reaches curl through `-K`, never argv. In
the file, `FORGE_TOKEN_ENV` may name only `FORGEJO_TOKEN` or `FORGE_TOKEN`. A name you
export yourself is trusted as-is. `forge_token_present` reports whether the token variable is
set, never printing it; `forge_token_available` (#454) also counts git's credential helper.
On Forgejo every dry-run branch runs the URL check first (`_forge_dry_url_check`), so `FORGE_DRY_RUN=1` refuses what a real run refuses (rc 2) except plain http, which prints a note instead (v49, #527); `forge_api_paginate` callers see that rc.

`.forge.conf` names the env var (`FORGE_TOKEN_ENV`, default `FORGEJO_TOKEN`); how the token
gets INTO it depends on the context, detailed in `references/local-auth.md`:

- **Humans:** store the PAT in the OS keyring or `pass`, surface it via shell profile or a
  gitignored direnv `.envrc` (`export FORGEJO_TOKEN=$(secret-tool lookup ...)`).
- **Claude Code sessions:** a settings `env` block reaches every Bash call and hook the
  session spawns: `~/.claude/settings.json` (user-global, set once for ALL projects on the
  machine; the right default for one-instance setups) or the auto-gitignored
  `.claude/settings.local.json` (per-project override, e.g. a narrower-scoped token).
- **CI:** a repository/org Actions secret mapped to the env var in the workflow.
- **Fallback (built in):** if the env var is empty, `_forge_token` asks git's credential
  helper for the instance host (`git credential fill`, non-interactive, read-only) before
  erroring, so a machine whose `git push` already works over HTTPS needs no extra setup.

Mint the most restrictive token that works (`write:issue, write:repository`, repo-scoped);
Forgejo PATs never expire, so rotate manually. Don't use `fj`/`tea` config files as the
canonical store (both are plaintext).

## Scope (phase 1 vs later)

This skill is the **foundation**: detection + the marker + the adapter contract, with the
runner-free operations (issues, comments, releases/tags) implemented for both hosts. Adopting it
across the GitHub-coupled components (`ci-health`, `release`/`release-automation`, `ticket-gate`,
`gate-ticket`, `dep-auditor`, `health-check`, `full-review`'s Completion ticket filing, forge-adapt's `templates` mode) is the follow-on
work; the CI/Actions backend (and porting `release-automation`'s GitHub-App-token lanes) is gated
on a Forgejo runner, designed in `references/forgejo-ci.md`. See `references/adopting-forge-lib.md`
for the per-component swaps. (The invoked `release` skill is already host-aware for its tag/release/
ticket-close steps; only its remote-CI-green check is runner-gated and reads `none` until a runner exists.)

## Notes for forge-adapt

- Detect the host from the remote during analysis; if a non-GitHub remote has no `.forge.conf`,
  offer to create one (don't silently assume GitHub for a clearly-Forgejo remote).
- Preserve the `<!-- forge-host-version: N -->` marker when adapting.
- `forge-lib.sh` is stack-agnostic: copy it verbatim like a hook, don't rewrite it.
