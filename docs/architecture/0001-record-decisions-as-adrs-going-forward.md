# 0001. Record design and architecture decisions as ADRs going forward, with no backfill

- Status: accepted
- Date: 2026-11-29

## Context

forge-kit ships an ADR route (the `architecture-standards-auditor` agent in
`plugins/forge-kit-review/agents/` and the `weighing-options` skill in
`plugins/forge-kit-governance/skills/`), and `ticket-gate` reads `docs/architecture/` to cite an
accepted ADR that a plan contradicts. Until now the repository had no ADR folder: its decisions
lived in ticket bodies and in a `CLAUDE.md` that is gitignored and therefore not published.

## Options considered

- **(A) No ADR folder:** keep decisions in ticket bodies and the gitignored `CLAUDE.md`.
  - Pros: no new place for decisions; nothing to sync.
  - Cons: `CLAUDE.md` is not published, so its decisions are not public; the kit's own ADR route
    (`architecture-standards-auditor`, `weighing-options`) is never exercised on the repository that
    ships it; the ticket gate has no ADRs to read.
- **(B) Bootstrap `docs/architecture/` and record design choices going forward.**
  - Pros: dogfoods the shipped ADR route; gives tracked, public records; cheap.
  - Cons: one more place decisions live; some overlap with `CLAUDE.md`.
- **(C) B plus a backfill of standing decisions** (the superpowers boundary #69, the `develop` to
  `main` pull request as review surface #603, gating every new ticket #184).
  - Pros: a complete log from day one.
  - Cons: more work now, and a retrospective write-up risks restating a decision differently from
    where it already lives.

## Decision

Option B. forge-kit records its design and architecture decisions as ADRs in `docs/architecture/`,
from 2026-11-29 forward, with no backfill. A standing earlier decision gets an ADR only when a
ticket next touches it.

## Consequences

Not stated.

## Sources

- https://engineering.atspotify.com/when-should-i-write-an-architecture-decision-record (checked 2026-11-29)
- https://www.infoq.com/articles/architectural-decision-record-purpose (checked 2026-11-29)
- https://learn.microsoft.com/en-us/azure/well-architected/architect-role/architecture-decision-record (checked 2026-11-29)
- https://redhat.com/en/blog/architecture-decision-records (checked 2026-11-29)

## Revisit when

Deferred: the backfill of a standing decision, triggered when a ticket next touches that decision.
