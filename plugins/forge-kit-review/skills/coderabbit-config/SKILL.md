---
name: coderabbit-config
description: |
  A hardened `.coderabbit.yaml` template and a checker that fails when a pinned key is loosened,
  removed or renamed by the vendor, for a project that fills the independent reviewer slot with the
  CodeRabbit pull request app. Use when installing or auditing CodeRabbit on a repository, when
  asked whether the CodeRabbit bot can push, approve or block a merge, or when
  check-coderabbit-config.sh reports a finding.
---

<!-- coderabbit-config-version: 15 -->

# CodeRabbit config

The CodeRabbit pull request app is one adapter of the independent reviewer slot (`coderabbit-pr`).
It is installed with write access, and its vendor defaults let anyone with write access to the
repository ask it, in a comment, to commit to a branch. This skill ships three files: a template with
those features pinned off, a checker that fails when a pin is loosened, and a check that the app
applied the file.

It ships no reviewer and states no rule about the review itself. How the one outside review joins
round 1, how long it is waited for, how its findings are triaged and what an unattended run does
are the contract in `forge-kit-review:independent-reviewer`; read that skill and declare
`Independent reviewer: coderabbit-pr` as it says. No benefit rate has been measured, so quote none.

## Before installing the app

- **It needs pull requests.** The app reviews a pull request and nothing else. A project that
  lands work by direct commit gets nothing from it: use a local adapter of the slot instead
  (`codex-local`, `coderabbit-local`).
- **It costs time.** One project measured 24 to 58 minutes added per ticket by the pull request
  and the wait: one project's number, not a forecast.
- **Hosts, plan, what the vendor receives and keeps:** the `coderabbit-pr` pointer in the
  `independent-reviewer` skill's `references/adapters.md` holds them with dated sources. Private or
  regulated code: read it before installing, because the app reads the whole repository, commit
  author names and emails included.
- **The config limits features, not the vendor.** The app keeps its write permission whatever this
  file says. No key here protects against a compromise on the vendor's side. Three limits on the
  project's side do, and the config replaces none of them:
  1. install the app on selected repositories only, never the whole account;
  2. protect the default and the integration branch, so a push from the app cannot land there,
     with the project's own pushing workflows exempted as
     [references/outside-the-file.md](references/outside-the-file.md) says;
  3. never make its status a required check. It is advisory, and a required check turns a vendor
     outage into a blocked merge.
- **Who the pins guard against.** The commands that commit each require write access to the
  repository (vendor command reference, read 2026-11-27), so the pins do not stop an outside
  commenter: the vendor already does. They stop a collaborator's request, and a tidy-up of the
  file, from switching a pushing feature on. Learnings are the exception: anyone can add one, and it
  steers later reviews silently and for good, so `knowledge_base.opt_out` closes them for every
  review that reads the file. It also turns off issue and pull request context and
  cross-repository `filePatterns`, and on CodeRabbit Cloud erases stored learnings and pull
  request history after the next default-branch merge (vendor knowledge base page, read
  2026-11-29). Local guideline files such as `AGENTS.md` and the custom pre-merge checks keep
  working (vendor code guidelines page, read 2026-11-30; seen on a pull request elsewhere, the
  same day). One-off steering stays visible: the diff, and a `--with-config` block, which takes
  the default `opt_out: false`.
- **Three things the file cannot pin** (a `--with-config` comment, a global override, a
  description block), and what a repository a user owns adds to the first: see
  [references/outside-the-file.md](references/outside-the-file.md). The checker sees none of them.
- **The file is one of several places settings live.** The vendor's web interface and an
  organisation-level config can set the same keys, and the checker sees neither. The template sets
  `inheritance: false` so an inherited layer fills nothing in. One setting ignores that: with the
  vendor's **Use workspace settings as defaults** on, workspace settings fill every key the file
  leaves out, the "false or absent" pins included (vendor troubleshooting page, read
  2026-11-27). Check the web interface settings by hand at install, or comment `@coderabbitai configuration` on a pull request: the reply is the
  resolved YAML with a `# Source:` comment on each value.
- **A file the app rejects is dropped whole.** When the file fails to parse or holds a wrong
  value type, the app ignores all of it for that review and uses the next layers: central
  configuration, web interface settings, then vendor defaults, which leave the pushing features
  on. The pull request summary then opens with a parsing warning (vendor "Configuration
  file" page, read 2026-11-27). The checker types only the pinned keys, their parents and the
  list elements its rows name, so it passes a file the app drops for another key; the vendor
  validator and the applied check below catch that.
- **Some writing stays on.** The review, its summary (`reviews.high_level_summary`), the
  low-quality label (`reviews.slop_detection`), `reviews.auto_title_placeholder` and
  `chat.integrations` are not pinned: they write to the pull request or a tracker, never the code.

## Install

1. Copy [assets/coderabbit.yaml](assets/coderabbit.yaml) to `.coderabbit.yaml` at the repository
   root.
2. Replace `<integration-branch>` with the branch pull requests target (each entry is read by the
   vendor as a regex). Pull requests into the default branch are reviewed whatever the list holds,
   so a release pull request from the integration branch is a second review: skip it with a
   `!<label>` entry in `reviews.auto_review.labels`, labelled when opened. Never
   `ignore_title_keywords`: it matches any title containing the word, and the author writes the
   title. Adjust the bot list to the dependency bots the project uses. Only bot
   accounts belong there: a person listed in `ignore_usernames` silently loses their review.
   The checker accepts a login ending in `[bot]`, GitHub's form for an app account; on another
   host, pass each bot's login with `--allow-ignored <login>`.
3. Copy [assets/check-coderabbit-config.sh](assets/check-coderabbit-config.sh) to `scripts/` and
   run it. Wire it into CI on the paths that can change the config, so a later edit cannot loosen
   a pin unseen. A runner may lack PyYAML, and its system Python may refuse `pip`, so install it
   first: `python3 -c 'import yaml' 2>/dev/null || { sudo apt-get update -qq && sudo apt-get install -y -qq python3-yaml; }`.
   A job that runs `actions/setup-python` gets an interpreter apt does not reach: `pip install pyyaml` into it.
   On a runner without `sudo` (a container running as root), drop it.

```bash
bash scripts/check-coderabbit-config.sh --branch <integration-branch>
```

4. Install the app, open one pull request, and confirm five things once: the bot's advisory review
   or its Walkthrough summary arrives, and it applied this file
   (`assets/check-coderabbit-applied.sh --pr <N>` passes, reading File, Commit, Layers and the
   parsing warning as the next section says); a comment asking the bot to fix something is
   declined; a comment by someone other than the author asking it to approve gets
   no approval (it may still resolve its own threads); the bot posted no changes-requested review; the app pushed no commit and opened no
   branch. Exit 5 means the app skipped the pull request; see "Reviews that never start" in
   [references/outside-the-file.md](references/outside-the-file.md).
5. On a public repository, read the star count (`gh api repos/<owner>/<repo> --jq '.private, .stargazers_count'`).
   Under 10 stars the app may skip automatic reviews; add the manual trigger rule that section gives.

## When the config file changes

A pull request from a branch in the same repository, by an author the vendor trusts, is reviewed
with the config at its OWN head, so a pull request that edits `.coderabbit.yaml` is the first
place the edit applies and the place to check it. A fork's edit is read from the base commit and
applies only once merged (vendor "Choose the configuration branch" page, read 2026-11-27).

On the first pull request, and on every later one that changes the file, find the **Run
configuration** block (under **Review info**). It sits in the bot's review bodies and in its
Walkthrough, the earliest bot issue comment carrying the hidden line `summarize by coderabbit.ai`.
Read the newest whose Commit is the head; an older block is no evidence. Observed 2026-11-29: with
no review the block was only in the Walkthrough, and the review's block named the first commit
while the Walkthrough's followed the head. Read no other bot issue comment, a mention reply
included <!-- rule: independent-reviewer v1 -->, and never triage the Walkthrough. This narrows
the route, not closes it: with no Walkthrough posted, a steered reply can be the earliest.

- **File** is the config file and **Commit** is the pull request head;
- **Layers** names the repository file and no inherited layer. Real reviews, seen 2026-11-27 to
  2026-11-29, read `Layers: Repository YAML`; the vendor page shows an inherited layer as a
  second label such as `Organization UI (inherited)`;
- the block has no **Enforced overrides** line, which is where a global override shows;
- the summary does not start with `<file> has a parsing error` and lists no unrecognized property
  (vendor troubleshooting page, read 2026-11-27).

The parsing warning is the vendor's stated sign that the file was dropped; an unrecognized
property marks a key the app ignores, a renamed pin for instance. The checker pins
`reviews.review_info` on, because the block is printed only then.

`check-coderabbit-applied.sh --pr <N> [--repo <owner/repo>] [--head <sha>] [--file <path>]`
(GitHub, `gh` and `jq`) makes the first four readings by these rules and posts nothing. Exit 0
passes, 1 lists findings, 2 is usage or no `jq`, 3 a failed `gh` call, 4 no bot text yet (wait,
rerun), 5 the app skipped the pull request (stderr gives its reason). Unrecognized properties stay a manual reading. It is no CI job: the review comes after CI.
A pass names the file read, not its pins: on a pull request that edits the file, its head must
pass `check-coderabbit-config.sh` before anyone asks the bot for anything.

## What the checker pins

`check-coderabbit-config.sh [--file <path>] [--branch <name>] [--allow-ignored <login>]... [--schema <file>]`
reads `.coderabbit.yaml` (the vendor reads other file names too; pass `--file` for one) and exits
0 only when every pin holds in that file. Exit 1 lists every broken pin as
`<file>: <key path>: <what is wrong>`. Exit 2 means it could not answer: a usage error, a missing
file, or `cannot parse`. Treat exit 2 as a failure, never as a pass.

It needs `jq` and `python3` with PyYAML, and has no other parser on purpose. Its read is stricter
than PyYAML's own, so it never reads a key more kindly than another parser would: a duplicate key
is `cannot parse`, so are a tag, a merge key (`<<`) and a line break only some parsers honour
(U+0085, U+2028, U+2029), and
only `true` and `false` are booleans, so `enabled: no` fails its pin. Write `false`.

| Group | Keys | Rule |
|---|---|---|
| The file itself | `inheritance`, `early_access` | false or absent |
| | `reviews.review_info` | true or absent |
| | `version` | absent or the number `2` |
| Nothing may push | `reviews.finishing_touches.{unit_tests,simplify,autofix,fix_ci,resolve_merge_conflict}.enabled` | present and false |
| | `reviews.finishing_touches.custom`, `reviews.post_merge_actions` | present and empty |
| Never a gate | `reviews.auto_approvals.enabled`, `.allow_author_approval`, `reviews.fail_commit_status` | present and false |
| | `reviews.auto_approvals.approve_on_skipped_review`, and the legacy aliases `reviews.request_changes_workflow`, `reviews.allow_author_approval` | false or absent |
| | `reviews.auto_approvals.overrides` | absent or an empty list; otherwise every entry sets `enabled: false` and names a non-empty `paths` or `teams` list |
| | every `mode` under `reviews.pre_merge_checks`, custom checks included | a string, never `error`; every custom check is a mapping |
| Scope | `reviews.auto_review.enabled` | true or absent |
| | `reviews.auto_review.base_branches` | present, a non-empty list of non-empty strings, the placeholder replaced, one entry matching `--branch` when given |
| | `reviews.auto_review.ignore_usernames` | every entry ends in `[bot]` or was passed with `--allow-ignored` |
| | `reviews.auto_review.drafts` | false or absent |
| | `reviews.auto_review.auto_incremental_review` | present and false |
| Quiet | `reviews.auto_apply_labels`, `reviews.auto_assign_reviewers`, `issue_enrichment.auto_enrich.enabled`, `issue_enrichment.labeling.auto_apply_labels` | false or absent |
| | `issue_enrichment.planning.enabled`, `issue_enrichment.planning.auto_planning.enabled`, `chat.auto_reply` | present and false |
| One source of rules | `reviews.path_instructions` | empty or absent |
| | `knowledge_base.code_guidelines.enabled` | true or absent |
| | `knowledge_base.opt_out` (learnings off) | present and true |

"Absent" means the key is not written. A key written with no value (a bare `inheritance:`) is
null and fails its pin, and a parent of a pinned key that is written must be a mapping
(`knowledge_base: 7` fails). That the vendor drops such a file as a wrong value type is the
checker's reading, untried on a pull request.
"Present" is deliberate. Several of these are on by vendor default, so a deleted key turns the
feature on, and a key that matches today's default is still written out because a default can
change. `--branch` applies each entry as a regex anchored at both ends, so a pass holds under a
looser reading too. The retired `docstrings` finishing touch has no effect, so it
is not pinned. The template writes no `overrides` entry: with `auto_approvals.enabled` false an approve command
gets no approval (vendor command reference, read 2026-11-27). The vendor says each entry needs
`teams`, `paths` or both, a rule its published schema omits; a config copied from the template
before `coderabbit-config-version: 4` must drop its entry with neither. `version: 3` selects a different vendor schema these pins were not read
from, so it fails. The last group keeps review rules out of the FILE itself: the app reads its own
default guideline files (`AGENTS.md`, `CLAUDE.md`, `.cursorrules`, `GEMINI.md` and more) plus any
`knowledge_base.code_guidelines.filePatterns`, which adds to those defaults and never narrows them, so
it is not pinned. It reads only what the repository holds: a file `git check-ignore -q` matches is
never read. A string entry governs only its own directory and below, so for rules that apply
everywhere write `- files: "docs/coding-standards.md"` with `applyTo: "**"` (vendor code
guidelines page, read 2026-12-01), naming a path in this repository.

`auto_incremental_review` is the key that keeps the app to one review per pull request, as the
`independent-reviewer` contract's item 3 requires (the vendor default is true: every push to an
open pull request is reviewed again). It stops only the automatic review of a push: a
`@coderabbitai review` comment still runs one. The V3 schema names the key `incremental_review`.
A project that loosens a pin on purpose edits its copy of the checker and says why next to the key.

## The vendor's own validator

`coderabbit config validate [path]` (vendor CLI 0.7.1 or later) checks a file against the V2
schema. Run it too when at hand. It fails a file that sets `version`, which the app accepts,
and nothing says it applies the rules the schema omits, so what a real review reports is the
confirmed signal.

## When the vendor changes its schema

A renamed key stays in the file and means nothing. `--schema` catches that: it fails on every
pinned key path that a copy of the vendor's schema no longer defines. The checker never touches
the network, so the caller fetches the copy:

```bash
curl -fsSL https://coderabbit.ai/integrations/schema.v2.json -o coderabbit-schema.json
bash scripts/check-coderabbit-config.sh --schema coderabbit-schema.json
```

Run it when the vendor announces a config change, or on a schedule. It cannot report a NEW key
that pushes or approves: read the vendor's changelog, and report one to forge-kit.
