# Architecture

forge-kit's architecture record: a short overview of the tracked tree, then the index of
architecture decision records (ADRs) in this folder. `ticket-gate` reads this folder, and its critic
cites an accepted ADR that a plan contradicts. An accepted ADR is never edited, with one exception:
a changed decision gets a new ADR carrying `Supersedes: NNNN`, and the old ADR's status becomes
`superseded` with a `Superseded by:` line, so the gate no longer reads it as accepted.

## Overview

forge-kit is a template and governance kit, not a buildable application: there is no build step,
package manager or application test runner (`README.md`, `.github/workflows/validate.yml`).

**Components and entry points.**

- **Plugin groups** live under `plugins/<group>/`: `forge-kit-adapt`, `forge-kit-devops`,
  `forge-kit-governance`, `forge-kit-review`, `forge-kit-roadmap`, `forge-kit-security`,
  `forge-kit-testing`. Each is one installable unit, listed with its local source path in
  `.claude-plugin/marketplace.json`; `docs/plugins.md` and `docs/components.md` are the generated
  inventory.
- **Inside a group:** agents (`agents/*.md`), slash commands (`commands/*.md`: `gate-ticket`,
  `full-review`, `ci-health`, `phase`), skills (`skills/*/SKILL.md`, with `assets/`, `references/`
  or `scripts/`), Python hooks (`hooks/*.py`, wired by `hooks/hooks.json`), and shell assets
  (`skills/*/assets/*.sh`), the shipped executables (`plugins/`).
- **The install entry point** is the `forge-adapt` skill in
  `plugins/forge-kit-adapt/skills/adapt/` (`docs/install-and-upgrade.md`).
- **The ticket gate** is `/gate-ticket` (`plugins/forge-kit-governance/commands/gate-ticket.md`),
  enforcing the rules in `docs/guides/ticket-standards.md`, which is version-locked to the five work
  templates in `.github/ISSUE_TEMPLATE/` (`docs/guides/template-versioning.md`).

**Data stores.** No database. State is files in the tree and issues on the host:

- `docs/roadmap.md` owns which phases exist and their state; `docs/plans/<phase>.md` holds each
  phase's plan, written when it opens (`docs/roadmap.md`, `docs/plans/README.md`).
- `docs/superpowers/specs/` and `docs/superpowers/plans/` are the design paper trail of shipped
  components (`docs/superpowers/README.md`).
- Rule and guard data: `scripts/rules.tsv`, `docs/neighbours.tsv` (`scripts/`, `docs/`).

**External integrations.**

- The forge host (GitHub, or Forgejo through the `forge_*` adapter in
  `plugins/forge-kit-devops/skills/forge-host/assets/forge-lib.sh`): issues, labels, milestones,
  CI runs.
- The Claude Code plugin marketplace, through `.claude-plugin/marketplace.json`.
- The superpowers plugin as a neighbour that owns the inner loop (`README.md`, `docs/neighbours.md`).

**Deployment shape.** Nothing is deployed. Users install plugin groups from the marketplace, or
copy components into a project with `forge-adapt` (`docs/install-and-upgrade.md`). The only CI is
the governance `Validate` workflow, which runs the structural guards in `scripts/check-*.sh` and
every `scripts/test-*` contract suite (`.github/workflows/validate.yml`), plus `Gate staleness`
(`.github/workflows/gate-staleness.yml`).

## Index

| ADR | Title | Status | Decision (one line) |
|---|---|---|---|
| [0001](0001-record-decisions-as-adrs-going-forward.md) | Record design and architecture decisions as ADRs going forward, with no backfill | accepted | ADRs in docs/architecture/ from 2026-11-29 forward; a standing decision gets one only when a ticket next touches it |
