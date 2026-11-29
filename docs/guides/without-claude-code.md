# Using forge-kit without Claude Code

forge-kit is two layers. The automation layer (agents, skills, slash commands, hooks) is supported
and tested only in Claude Code. Its skills follow the open Agent Skills format and may work in other
agents, but that is unsupported, and the agents, commands and hooks are Claude Code formats. The
**governance layer** is plain YAML, markdown and POSIX-ish shell, and it works for any team and any
agent, including none.

This page is for that case. Four questions, in the order you will ask them.

## 1. What are the rules?

**[`docs/guides/ticket-standards.md`](ticket-standards.md).** One file, and the
thing that makes it usable is that it is **canonical rather than a summary**: forge-kit's own ticket
gate is only permitted to restate it in a short list of enumerated places, and
`scripts/check-restatements.sh` fails the build if the two ever disagree. So an agent reading that
document is reading the same rules the Claude Code gate enforces, not a paraphrase of them.

Point your agent at it directly. It needs no forge-kit vocabulary to be followed.

Two smaller documents support it: [`labels.md`](labels.md) for what each label means and what it
routes, and [`template-versioning.md`](template-versioning.md) for how a ticket filed against an
older template gets brought forward.

## 2. What do I install?

Five things, and it is a copy rather than an installer. Fetch the kit once:

```bash
git clone https://github.com/agigante80/forge-kit /tmp/forge-kit
```

Copy the work templates by name, never the whole `ISSUE_TEMPLATE/` directory: forge-kit's
`config.yml` sends security reports to forge-kit's own private advisory form, and
`contribution.yml` proposes components to forge-kit, so either one copied into your repository
misroutes your reporters. If you want a private security link in your issue chooser, write your own
`config.yml` pointing at your repository.

**In a new repository**, with no `.github/` or `docs/guides/` of its own yet:

```bash
mkdir -p .github docs/guides
mkdir -p .github/ISSUE_TEMPLATE
for t in feature bug security infrastructure design; do
  cp /tmp/forge-kit/.github/ISSUE_TEMPLATE/$t.yml .github/ISSUE_TEMPLATE/
done
cp    /tmp/forge-kit/.github/labels.yml      .github/
cp    /tmp/forge-kit/docs/guides/ticket-standards.md docs/guides/
cp    /tmp/forge-kit/docs/guides/labels.md   docs/guides/
```

**In an existing repository**, the same copy replaces any issue template, `labels.yml` or guide of
the same name. Start from a clean working tree, copy, then read what changed before you commit
anything:

```bash
git status --short                 # must print nothing before you start
mkdir -p .github docs/guides
mkdir -p .github/ISSUE_TEMPLATE
for t in feature bug security infrastructure design; do
  cp /tmp/forge-kit/.github/ISSUE_TEMPLATE/$t.yml .github/ISSUE_TEMPLATE/
done
cp    /tmp/forge-kit/.github/labels.yml      .github/
cp    /tmp/forge-kit/docs/guides/ticket-standards.md docs/guides/
cp    /tmp/forge-kit/docs/guides/labels.md   docs/guides/
git status --short -uall           # new files show as ??, replaced ones as M
git diff                           # what forge-kit would replace in your own files
```

`git diff` shows only the files it replaced; read each `??` file directly, since a new file has no
diff (`-uall` lists each file inside a new directory, so `rm` gets a
file rather than a directory). Keep what you want and merge your own labels or templates back by hand. Undo a replaced file
with `git restore <file>` and a new one with `rm <file>`: `git restore` does not touch untracked
files. Nothing is committed until you commit it.

| What | Why |
|---|---|
| `.github/ISSUE_TEMPLATE/` | Work issue forms carrying GWT scenarios, unit and E2E test specs, personal-data handling, a security checklist and documentation impact |
| `.github/labels.yml` | The label taxonomy that routes issues |
| `docs/guides/labels.md` | The area table the mechanical checks read (`--labels-doc`); edit its rows to declare your own areas, and the gate judges against them rather than forge-kit's nine |
| `docs/guides/ticket-standards.md` | The rules the templates encode |
| the shell assets below | The checks you can actually run |

There is deliberately no bootstrap script. Copying five things is `cp`, and a script for it would be
one more thing to keep working.

## 3. What can I run?

All of these are shell. None of them invokes an AI, and none needs Claude Code installed. Each
`cp` below writes into your `scripts/` directory and replaces a file of the same name, so in an
existing repository check `git status --short` and `git diff` after copying, as above.

**Put the labels on the host**, so the taxonomy is real rather than declared:

```bash
mkdir -p scripts
cp /tmp/forge-kit/plugins/forge-kit-devops/skills/forge-host/assets/forge-lib.sh   scripts/
cp /tmp/forge-kit/plugins/forge-kit-devops/skills/forge-host/assets/sync-labels.sh scripts/
bash scripts/sync-labels.sh --check    # report only
bash scripts/sync-labels.sh            # create missing, update drifted, delete nothing
```

**Keep the templates and the rules in lockstep**, so a template edit cannot silently diverge from
the document your agent is reading:

```bash
cp /tmp/forge-kit/plugins/forge-kit-adapt/skills/adapt/assets/check-template-lockstep.sh scripts/
bash scripts/check-template-lockstep.sh
```

**Run the mechanical half of the ticket gate** against a live issue:

```bash
cp /tmp/forge-kit/plugins/forge-kit-governance/skills/ticket-gate-reference/assets/check-ticket-mechanics.sh scripts/
cp /tmp/forge-kit/plugins/forge-kit-governance/skills/ticket-gate-reference/assets/gate-env.sh             scripts/   # the agent's gate sources it
cp /tmp/forge-kit/plugins/forge-kit-governance/skills/ticket-gate-reference/assets/forge-gate-mechanics.sh   scripts/
bash scripts/forge-gate-mechanics.sh 182
```

Real output, from this repository, against its own issue #182 (re-measured 2026-09-11, after
#190):

```
template_version           fail      no template-version marker in body (current: v6)
labels                     fail      no area label (one of: api, privacy, web, mobile, backend, database, components, tooling, governance)
sections                   fail      heading absent: Summary; Priority; Area(s) affected; Files to create/modify; Rollback plan; ...
gwt                        fail      needs at least one Positive and one Negative block (found 0 positive, 0 negative)
unit_tests                 referred  no section matched unit tests; the critic must judge section "Unit test specs" unaided
e2e_tests                  referred  no section matched E2E; the critic must judge section "E2E test specs" unaided
docs_impact                pass      CLAUDE.md's validation list and the shipped-executables section. ...

forge-gate-mechanics: issue #182 against .github/ISSUE_TEMPLATE/infrastructure.yml (ticket vnone, current v6)
  1 pass, 4 fail, 0 warn, 0 n/a, 2 REFERRED
```

Three things to read from that, because they are the whole shape of this tool:

- **`referred` is not a pass.** It means the check could not rule mechanically, so a person or an
  agent still has to. The heuristics here are deliberately narrower than the rules in
  `ticket-standards.md`, because a check that guessed would reject compliant tickets.
- **It prints no verdict.** There is no PASS at the bottom, by design. This is the mechanical half
  of the gate; the reading-and-judging half has not run.
- **That ticket really does fail, and for its own reasons.** It was filed with `gh issue create
  --body-file`, so it carries no `template-version` marker and its headings are the author's own
  `##` lines. The checker reads a template section at `##` or `###` (#190), so the sections it
  does carry are READ: its documentation impact passes on content, its GWT fails on content
  (no Positive and Negative blocks), and the sections row names only the headings that are
  genuinely absent. A body none of whose headings is a template label gets a `never
  template-shaped` notice once, above the rows, and exits 0, because that shape is not a defect
  in the ticket. The full
  gate handles both cases at its Step 0c by synthesising the sections it can write and writing the
  enriched body back to the forge before the checks run (author-supplied sections stay absent); this script does not synthesise, because
  that step generates prose and needs a model. If your team files tickets by hand, take the
  `referred` rows and the named absences as the useful signal.

**No issue templates installed** is its own status, not a crash. `forge-gate-mechanics.sh` exits
**4** and prints `NO_TEMPLATES` with the directory it found (or that it found none) when no work
template in the first existing template directory carries a `template-version` marker. Exit 2 still
means the checks could not run for another reason, including versioned templates present but none
for the ticket's type. The remedy is `forge-adapt templates` in Claude Code; without it, copy the
work templates from forge-kit's `.github/ISSUE_TEMPLATE` into yours. The first existing directory
wins, so an empty `.forgejo/ISSUE_TEMPLATE` shadows a populated `.github/ISSUE_TEMPLATE`, which is
why the message names the directory.

**Count the gate rounds a ticket has had**, which is the number a bounded review loop stops on:

```bash
cp /tmp/forge-kit/plugins/forge-kit-governance/skills/ticket-gate-reference/assets/count-gate-rounds.sh scripts/
bash scripts/count-gate-rounds.sh 182
```

It prints the round the NEXT run would be: the highest `Gate verdict` or `Gate review` round
heading in the body's gate regions, or the number of legacy `## Ticket Readiness Review` comments if
higher, plus one (#581: the gate posts no comment now). An author who deletes the gate regions on a
ticket with no legacy comments resets the count to round 1; one stderr line warns when the body
still shows gate output but no round heading. A count that cannot run exits 2 and prints nothing,
so it can never be mistaken for round 1.

`bash scripts/count-gate-rounds.sh 182 --memory` restores the prior blocking items instead: the
unchecked lines of the body's `gate-required-changes` region, else the latest legacy review comment's
checklist. It exits 0 with one item per line (empty stdout on a PASS round) or exits 3 with nothing
on stdout when no machine-readable checklist can be found.

**Ask whether a ticket's gate verdict still describes it** (#284):

```bash
cp /tmp/forge-kit/plugins/forge-kit-governance/skills/ticket-gate-reference/assets/gate-status.sh scripts/
bash scripts/gate-status.sh 182
```

It prints `ungated`, `unrecorded round <R>`, `current round <R> <VERDICT>` or
`stale round <R> <VERDICT>`. The gate records a fingerprint of the body outside every marker
region when it writes its verdict, so an edit to the non-blank text of any author section afterwards
reads as `stale`. The stamp is `Judged body: sha256:<16 hex> (fp11).` (older stamps also end `Full review: <url>.`); a stamp
whose `(fpN)` tag names another fingerprint algorithm reads `stale round <R> <VERDICT> (fingerprint
<old>, now <current>)`, and a stamp without a tag (written by an older copy) is compared by its
hash alone, as before.
`--mark-stale` writes that into the verdict's heading, which is what this repository's
`gate-staleness.yml` workflow runs on every issue edit. The block is a display: the fingerprint is
a hash of public text, not a signature, so treat the body's `gate-review` region as the record.
`--tick-box`, run after the verdict is written and before `--stamp`, sets the gate's own checkbox
(a task-list line naming `**ticket-gate**` or `/gate-ticket` that says it returns PASS) to `[x]` on
PASS and `[ ]` otherwise, so the stamp certifies the ticked body; `--unstamp` clears it (#597).

**Check that your contributor docs are true for a clone** (#294):

```bash
cp /tmp/forge-kit/plugins/forge-kit-governance/skills/contributor-docs/assets/check-contributor-docs.sh scripts/
bash scripts/check-contributor-docs.sh
```

It needs git, and `jq` only once it resolves an npm or pnpm script. It fails when `AGENTS.md` is
untracked or ignored, when `AGENTS.md`, `CONTRIBUTING.md` or a PR template names an `npm run` or
`pnpm run` script, a make or just target, or a relative link that the tracked tree does not have,
and marks `referred` whatever it cannot settle. Per-harness copies such as `CLAUDE.md`, `GEMINI.md`
or `.github/copilot-instructions.md` are `referred` when they do not reach `AGENTS.md`, never failed.
It reads tracked files from the git index, so it answers for a fresh clone rather than for your
machine. Exit 0, 1, or 2 when it could not run.

`gh` reads its own auth. The Forgejo token comes from the variable `FORGE_TOKEN_ENV` names (default
`FORGEJO_TOKEN`); when that is empty `forge-lib.sh` falls back to git's credential helper, which
`FORGE_NO_GIT_CREDENTIALS=1` turns off. The token is never written to a file by any of these
scripts, and you should not put it in one.

## 4. What do you NOT get?

This is the honest part, and it is why the rest of the page can be trusted.

| Not available | Why |
|---|---|
| The critic (Step 3B of the gate) | It is an agent reading the ticket and arguing with it. There is no shell equivalent, and the mechanical half does not approximate it. |
| The verdict | PASS / NEEDS-WORK / BLOCKED comes from the critic, so nothing here produces one. |
| Auto-synthesis of missing sections | The gate rewrites an older ticket into the current template. That is generation, and it needs a model. |
| The hooks | `block-dashes`, the overnight guard, the overnight loop, `no-poll-loops`, `masked-exit-advisory`, `scan-forge-writes` and `forge-write-consent` are Claude Code hook processes. |
| The size budget and drift detection | They govern Claude Code components, which you do not have. |
| forge-adapt | It is a Claude Code skill whose entire job is reading your project and choosing components. |

So: **the rules are portable and the mechanical checks are portable. The judgement is not.** A team
using another agent can hold every ticket to one written standard and check the machine-checkable
part of it automatically, which is most of the value and not all of it.

**One thing you will not find in a clone, and should not go looking for.** This repository's own
assistant instructions (`CLAUDE.md`) are local working state and are not published, so these
guards have nothing to check here: `scripts/update-suite-counts.py`, which verifies the test counts
that file states, and the `plugin-groups` region of `scripts/update-component-index.py`. Both skip
with a notice rather than failing, and `.githooks/pre-push` runs them where a copy exists. Nothing
you need is in that file: the rules are in `docs/guides/ticket-standards.md`, the component
inventory is generated into `docs/components.md`, and both are checked by CI.

## The governance layer without Claude Code

Four artifacts here are portable, and they are the ones that carry the rules:

| Artifact | What it gives you |
|---|---|
| `.github/ISSUE_TEMPLATE/` | The work templates (`feature`, `bug`, `security`, `infrastructure`, `design`), carrying GWT scenarios, unit and E2E test specs, personal-data handling, a security checklist and documentation impact. Copy them by name: `config.yml` and `contribution.yml` belong to forge-kit and would send your reporters to it |
| `.github/labels.yml` | The label taxonomy that routes issues, applied by `sync-labels.sh`, which never deletes a label it does not recognise |
| `docs/guides/ticket-standards.md` | **The canonical rules**, not a summary. The gate is only allowed to restate it in enumerated places, and `check-restatements.sh` fails the build if the two disagree. Any agent that can read markdown can hold a ticket to it. |
| The shell assets | Every one bash 3.2 compatible with no package manager, so they run in any CI, with two exceptions: `check-coderabbit-config.sh` reads YAML and needs `python3` with PyYAML besides `jq`, and exits 2 saying so where either is missing; `check-coderabbit-applied.sh` reads a GitHub pull request and needs `gh` (logged in) and `jq`, exiting 2 without `jq` and 3 without `gh`. The leak guard's `--history` mode is written for macOS (bash 3.2, Apple's awk) and verified against Apple's awk source and bash 3.2 built on Linux, not on a Mac; a report from one is a ticket, not a surprise. `scripts/build-mac-shell-harness.sh` rebuilds that bash and awk from pinned sources on a Linux machine with a compiler, and its `--help` holds the command that runs both leak suites under them |

Copy those into your project and any AI, or none, can work to the same standard.

**Be clear about what you do not get.** Nothing enforces any of it for you. The gate, the hooks, the
size budget and the drift detection are Claude Code components, and there is no adapter for another
CLI. "AI-agnostic at the governance layer" means the YAML and the markdown are not Claude-specific,
which is a property of file formats rather than a feature. The governance layer takes no dependency
on the `claude` CLI, deliberately and by rule, which is what keeps that door open.

## If you have no AI CLI at all

The same author maintains [vibe-coding-prompts](https://github.com/agigante80/vibe-coding-prompts):
14 versioned meta-prompts you paste into any assistant, covering documentation, testing, CI/CD,
security audits and logging. It needs no installation and no CLI, which is the case this page's
governance layer does not cover. It is a different mechanism from forge-kit, not a port of it: no
guard runs, and nothing fails a build.

## Contributing back

If you extend the governance layer, the same repository takes issues and pull requests. Its
`CONTRIBUTING.md` holds the conventions and the checks to run, which are a different subject from
this page.
