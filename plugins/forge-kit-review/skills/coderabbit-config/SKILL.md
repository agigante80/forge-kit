---
name: coderabbit-config
description: |
  A hardened `.coderabbit.yaml` template and a checker that fails when a pinned key is loosened,
  removed or renamed by the vendor, for a project that fills the independent reviewer slot with the
  CodeRabbit pull request app. Use when installing or auditing CodeRabbit on a repository, when
  asked whether the CodeRabbit bot can push, approve or block a merge, or when
  check-coderabbit-config.sh reports a finding.
---

<!-- coderabbit-config-version: 7 -->

# CodeRabbit config

The CodeRabbit pull request app is one adapter of the independent reviewer slot (`coderabbit-pr`).
It is installed with write access, and its vendor defaults let anyone with write access to the
repository ask it, in a comment, to commit to a branch. This skill ships two files that keep it
advisory: a template with those features pinned off, and a checker that fails when a pin is
loosened.

It ships no reviewer and states no rule about the review itself. How the one outside review joins
round 1, how long it is waited for, how its findings are triaged and what an unattended run does
are the contract in `forge-kit-review:independent-reviewer`; read that skill and declare
`Independent reviewer: coderabbit-pr` as it says. No benefit rate has been measured, so quote none.

## Before installing the app

- **It needs pull requests.** The app reviews a pull request and nothing else. A project that
  lands work by direct commit gets nothing from it: use a local adapter of the slot instead
  (`codex-local`, `coderabbit-local`).
- **It costs time.** The one project that trialled it measured 24 to 58 minutes added per ticket
  by the pull request and the wait. That is one project's number, not a forecast.
- **Hosts, plan, what the vendor receives and keeps:** the `coderabbit-pr` pointer in the
  `independent-reviewer` skill's `references/adapters.md` holds them with dated sources. A project
  with private or regulated code reads that pointer and decides before the app is installed,
  because the app reads the whole repository, commit author names and emails included.
- **The config limits features, not the vendor.** The app keeps its write permission whatever this
  file says. No key here protects against a compromise on the vendor's side. Three limits on the
  project's side do, and the config replaces none of them:
  1. install the app on selected repositories only, never the whole account;
  2. protect the default and the integration branch, so a push from the app cannot land there;
  3. never make its status a required check. It is advisory, and a required check turns a vendor
     outage into a blocked merge.
- **Who the pins guard against.** The commands that commit each require write access to the
  repository (vendor command reference, read 2026-11-27), so the pins do not stop an outside
  commenter: the vendor already does. They stop a collaborator's request, and a tidy-up of the
  file, from switching a pushing feature on.
- **Three things the file cannot pin** (vendor "Enforce settings", "Global overrides" and
  "Configure one pull request" pages, read 2026-11-27). The checker sees none of them.
  1. A comment `@coderabbitai review --with-config` followed by a YAML block REPLACES the
     resolved configuration for that one review: unless the block sets `inheritance: true`,
     every key it leaves out takes the vendor default, not this file's value. The vendor locks
     only `allow_author_approval`, the approval risk limits and `overrides`, the risk
     instructions, and a wider knowledge base scope; `auto_approvals.enabled` is not on that
     list. Beyond the write access the pushing commands need, the one stated limit on who the bot
     answers is `chat.allow_non_org_members: false` (default true), in a repository an
     organization owns.
  2. A global override, set by an organization admin, beats this file whatever `inheritance`
     says.
  3. A `@coderabbitai configuration override` block in the description of a trusted pull request
     from a branch in the same repository adds `reviews.path_instructions` for that pull request.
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
  file" page, read 2026-11-27). This checker types the pinned keys and their parents, never the
  rest of the file, and not the elements of a pinned list beyond what its row states
  (`base_branches: ["develop", 7]` passes). So it passes a file the app drops for a wrong type on
  another key, or for a rule the published schema does not state. The vendor validator below and
  the reading in "When the config file changes" are the checks for that.
- **Some writing stays on.** The review itself, its summary in the pull request description
  (`reviews.high_level_summary`) and the label of the vendor's low-quality pull request detection
  (`reviews.slop_detection`) are not pinned, nor are `reviews.auto_title_placeholder` and
  `chat.integrations` (issue trackers): they write to the pull request or a tracker, never to
  the code.

## Install

1. Copy [assets/coderabbit.yaml](assets/coderabbit.yaml) to `.coderabbit.yaml` at the repository
   root.
2. Replace `<integration-branch>` with the branch pull requests target (each entry is read by the
   vendor as a regex), and adjust the bot list to the dependency bots the project uses. Only bot
   accounts belong there: a person listed in `ignore_usernames` silently loses their review.
   The checker accepts a login ending in `[bot]`, GitHub's form for an app account; on another
   host, pass each bot's login with `--allow-ignored <login>`.
3. Copy [assets/check-coderabbit-config.sh](assets/check-coderabbit-config.sh) to `scripts/` and
   run it. Wire it into CI on the paths that can change the config, so a later edit cannot loosen
   a pin unseen.

```bash
bash scripts/check-coderabbit-config.sh --branch <integration-branch>
```

4. Install the app, open one pull request, and confirm five things once: one advisory review
   arrives, and it applied this file (the Run configuration block reads as the next section
   says for File, Commit and Layers, and the summary carries no `has a parsing error`
   warning); a comment asking the bot to fix
   something is declined; a comment by someone other than the author asking it to approve gets
   no approval (the bot reports that approval is disabled and may still resolve its own
   threads); the app pushed no commit and opened no branch.

## When the config file changes

A pull request from a branch in the same repository, by an author the vendor trusts, is reviewed
with the config at its OWN head, so a pull request that edits `.coderabbit.yaml` is the first
place the edit applies and the place to check it. A fork's edit is read from the base commit and
applies only once merged (vendor "Choose the configuration branch" page, read 2026-11-27).

On the first pull request, and on every later one that changes the file, read the review's
**Review info** section and open **Run configuration**:

- **File** is the config file and **Commit** is the pull request head;
- **Layers** names the repository file and no inherited layer. One real review, seen
  2026-11-27, read `Layers: Repository YAML`; the vendor page shows an inherited layer as a
  second label such as `Organization UI (inherited)`;
- the block has no **Enforced overrides** line, which is where a global override shows;
- the summary does not start with `<file> has a parsing error` and lists no unrecognized property
  (vendor troubleshooting page, read 2026-11-27).

The first three are a positive sign that the file was applied and nothing overrode it. The
parsing warning is the vendor's stated sign that the file was dropped; an unrecognized property
does not drop the file, it marks a key the app ignores, a renamed pin for instance. Nobody here
has seen what the block shows for a dropped file, so read all four. The checker pins `reviews.review_info` on, because the block is printed only then.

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
| Scope | `reviews.auto_review.base_branches` | present, a non-empty list, the placeholder replaced, one entry matching `--branch` when given |
| | `reviews.auto_review.ignore_usernames` | every entry ends in `[bot]` or was passed with `--allow-ignored` |
| | `reviews.auto_review.drafts` | false or absent |
| | `reviews.auto_review.auto_incremental_review` | present and false |
| Quiet | `reviews.auto_apply_labels`, `reviews.auto_assign_reviewers`, `issue_enrichment.auto_enrich.enabled`, `issue_enrichment.labeling.auto_apply_labels` | false or absent |
| | `issue_enrichment.planning.enabled`, `issue_enrichment.planning.auto_planning.enabled`, `chat.auto_reply` | present and false |
| One source of rules | `reviews.path_instructions` | empty or absent |
| | `knowledge_base.code_guidelines.enabled` | true or absent |

"Absent" means the key is not written. A key written with no value (a bare `inheritance:`) is
null and fails its pin, and a parent of a pinned key that is written must be a mapping
(`knowledge_base: 7` fails). The vendor drops a file with a wrong value type; that a key with no
value counts as one is the checker's reading of that sentence, which nobody here has tried on a
pull request.
"Present" is deliberate. Several of these are on by vendor default, so a deleted key turns the
feature on, and a key that matches today's default is still written out because a default can
change. `--branch` applies each entry as a regex anchored at both ends, so a pass holds under a
looser reading too. The vendor's `docstrings` finishing touch is retired and has no effect,
so it is not pinned. The template writes no `overrides` entry: with `auto_approvals.enabled` false an approve command
gets no approval (vendor command reference, read 2026-11-27). The vendor says each entry needs
`teams`, `paths` or both, a rule its published schema does not state, and on one public pull
request an entry with neither was reported as a validation error; nobody here has reproduced it.
The template shipped such an entry before `coderabbit-config-version: 4`; a config copied from it
must drop the entry. `version: 3` selects a different vendor schema these pins were not read
from, so it fails. The last group keeps review rules out of the FILE itself: the app reads its own
default guideline files (`AGENTS.md`, `CLAUDE.md`, `.cursorrules`, `GEMINI.md` and more) plus any
`knowledge_base.code_guidelines.filePatterns`, which adds to those defaults and never narrows them, so
it is not pinned and a project may list its `docs/coding-standards.md` there.

`auto_incremental_review` is the key that keeps the app to one review per pull request, as the
`independent-reviewer` contract's item 3 requires (the vendor default is true: every push to an
open pull request is reviewed again). It stops only the automatic review of a push: a
`@coderabbitai review` comment still runs one, and the vendor may still weigh a later push
against its earlier findings when one runs. A project that wants re-review edits its copy of the
checker and says why, as for any pin. The V3 schema names the key `incremental_review`.
`chat.allow_non_org_members` is not pinned: it does nothing outside a repository an organization
owns, and what it leaves open there (an outsider asking for a review or adding learnings) is
advisory output, never a commit, an approval or a status.

The pin list was read from the vendor's schema on 2026-11-26, and three keys were added from it
on 2026-11-27 (`early_access`, `review_info`, `approve_on_skipped_review`) and one on 2026-11-28
(`auto_incremental_review`, from the V2 schema). A project that loosens a pin on
purpose edits its copy of the checker and says why in the config, so the next reader finds the
decision next to the key.

## The vendor's own validator

`coderabbit config validate [path]` (vendor CLI 0.7.1 or later) checks a file against the V2
schema. Run it too when the CLI is at hand, knowing two limits: it fails a file that sets
`version`, which the app accepts, and nothing says it applies the rules the schema leaves out.
What a real review reports (the section "When the config file changes") is the confirmed signal.

## When the vendor changes its schema

A renamed key stays in the file and means nothing. `--schema` catches that: it fails on every
pinned key path that a copy of the vendor's schema no longer defines. The checker never touches
the network, so the caller fetches the copy:

```bash
curl -fsSL https://coderabbit.ai/integrations/schema.v2.json -o coderabbit-schema.json
bash scripts/check-coderabbit-config.sh --schema coderabbit-schema.json
```

Run it when the vendor announces a config change, or on a schedule the project owns. It reports
keys that disappeared. It cannot report a NEW key that pushes or approves: read the vendor's
changelog for those, and report one to forge-kit so the pin list gains it.
