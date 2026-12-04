# What the config file cannot pin

The checker reads one file. What follows happens outside it, so no pin and no checker exit
covers it: each item is a project-side setting, read once at install and again when the
repository's rules change.

## Three things the file cannot pin

Vendor "Enforce settings", "Global overrides" and "Configure one pull request" pages, read
2026-11-27.

1. A comment `@coderabbitai review --with-config` followed by a YAML block REPLACES the resolved
   configuration for that one review: unless the block sets `inheritance: true`, every key it
   leaves out takes the vendor default, not this file's value. The vendor locks only
   `allow_author_approval`, the approval risk limits and `overrides`, the risk instructions, and a
   wider knowledge base scope; `auto_approvals.enabled` is not on that list. Beyond the write
   access the pushing commands need, the one stated limit on who the bot answers is
   `chat.allow_non_org_members: false` (default true), in a repository an organization owns.
2. A global override, set by an organization admin, beats this file whatever `inheritance` says.
3. A `@coderabbitai configuration override` block in the description of a trusted pull request
   from a branch in the same repository adds `reviews.path_instructions` for that pull request.

## Reviews that never start

On the open source plan, a public repository with fewer than 10 stars gets reviews only when
someone triggers them by hand: the **Trigger review** box in the bot's status comment, or a comment
`@coderabbitai review` (vendor Plans page, docs.coderabbit.ai/management/plans, read 2026-12-04).
The rule was seen applied unevenly: a repository with 0 stars was reviewed on one pull request and
skipped on the next, so neither outcome can be relied on. The bot's Walkthrough then reads "Review
skipped" and "This repository does not receive automatic reviews because it has fewer than 10
stars.", and `check-coderabbit-applied.sh` exits 5 with that reason. The same notice, with another
reason, covers a draft, an ignored label or incremental reviews turned off.

The kit never posts the trigger: the adapter posts no reply, and an automatic trigger would also
override a deliberate skip. Who triggers is the project's choice, so at install, write the rule
only for a public repository under 10 stars, into `CONTRIBUTING.md` when the file exists;
otherwise print it for the user to place and write nothing. At 10 stars or more, on a private
repository, or when the count cannot be read, write nothing. The rule:

> If the CodeRabbit skip notice says the repository has fewer than 10 stars, comment
> `@coderabbitai review` on the pull request.

A "Review limit reached" notice is not read: the wait runs to its bound and ends as `timeout`.

## A repository a user owns

`chat.allow_non_org_members` has no effect there, so nothing limits who can send the first item's
comment. Its block can set `auto_approvals.enabled`, which the vendor schema describes as
"Request changes for blocking findings. Automatically approve when ..." (V2 schema, read
2026-12-01): one outsider's comment can make the bot approve, or request changes.

Make both gate nothing: no rule a merge needs may be satisfied by the bot's approval or blocked
by its change request. Where no human approval is required, set required approvals to 0 or keep
no pull request review rule; where a human approval is required, keep it. How a bot's review
counts under either rule is not confirmed here, so test it on the first pull request: the merge
must not wait on, or be unlocked by, the bot, and a required human approval must still be needed.

## Protecting branches without breaking the project's own pushes

Limit 2 in the skill protects the default and the integration branch. A ruleset there, or on
release tags, also refuses every workflow that already pushes to them: a release workflow that
commits a version bump, a dependency or badge update, `gh release create <tag>` creating a tag.

GitHub rulesets exempt an ACTOR (a role, a team or a GitHub App), never a workflow file
(rulesets documentation, read 2026-12-01). So:

1. List each workflow that pushes a branch or tag a ruleset covers, and the credential it pushes
   with. A workflow whose `contents: write` only uploads assets to an existing release pushes
   nothing a branch ruleset covers and needs no exemption.
2. Push with a GitHub App created for that purpose, never the CodeRabbit app, and put that app in
   the bypass list. Whether `github-actions[bot]`, the `GITHUB_TOKEN` actor, can be listed is not
   confirmed (community reports say not), and a repository a user owns has no teams, so a
   dedicated app is the route that works everywhere. Install it on this one repository only,
   with Contents write as its only write permission, plus Pull requests write only if the same
   app opens the pull request it lands through. A workflow that pushes directly needs the
   "Always" bypass mode; one that lands through a pull request needs only "For pull requests".
   A ruleset with a bypass list cannot be the deletion guard: with head-branch auto-delete on,
   the deletion runs as the actor who merged, so keep the deletion rule in a separate ruleset
   with no bypass (forge-adapt's branch-deletion scan, #620).
3. Store that app's key as an environment secret whose deployment rule is "Selected branches and
   tags", naming each protected branch (`main`, `develop`) and, for a workflow a release or tag
   push starts, only the release tag pattern, itself covered by a tag ruleset. Not "Protected
   branches only": GitHub documents it for branch protection rules, and a branch protected only
   by a ruleset may not count. A repository secret is readable by every writer from a workflow on any branch, which
   would extend the exemption to all of them (deployments and environments documentation, read
   2026-12-01). No `pull_request_target` workflow that checks out pull request code may use that
   environment: GitHub evaluates the environment's branch rule for that trigger against the
   default branch, so a rule limited to `main` lets it in (GitHub changelog, 2025-11-07). The
   same holds for `workflow_run` and `schedule`, whose ref is the default branch: a
   `workflow_run` job that uses the environment runs only when
   `github.event.workflow_run.event == 'push'` and the head repository is this one, and checks
   out the default branch, never the triggering run's `head_sha` or its artifacts.
4. Never put a role such as Write or Maintain in the bypass list: it exempts everyone who holds
   it. The maintainer's own admin bypass is a separate, deliberate choice.
5. Keep the CodeRabbit app out of every bypass list.
