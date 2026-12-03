# Progress

## Current

Status: done
Task: CAC-V1.1.0-PUBLISH: promote v1.1.0-rc2 (82c624a, homologated in ia-search-jobs and affiliate-status-bot; owner GO on 2026-12-03) to stable v1.1.0. The release commit points the Stable Quickstart at v1.1.0 in both READMEs, the install.sh usage comment and tests/install.bats. No installer behavior, directive, mechanism, host config, policy, timeout, trust, authority or consumer change.
Risk: high

## Scope

- tests/**
- .claude/hooks/**
- .codex/hooks/**
- .githooks/**
- .agent-md/bin/**
- install.sh
- AGENT.md
- CLAUDE.md
- README.md
- memory/progress.md

## Next

- Release delta 82c624a..release commit: README.md, README.pt-BR.md, install.sh (comments only), tests/install.bats, memory/progress.md. Directives, mechanism, authority programs, policy, timeouts and trust material are unchanged.
- This release commit needs its own CI, exact-SHA attestation and final verify.sh before the tag. v1.1.0 is annotated, stable and Latest. v1.0.2, v1.1.0-rc1, v1.1.0-rc2 and every existing tag stay untouched.
- Consumers converge on v1.1.0 in a separate step after publication. install-provenance.json enters the receipt snapshot, so affiliate-status-bot needs a new receipt after converging. Upgrades from v1.0.2 change the mechanism files: reinstall, review the Codex hooks and reapprove local authority.
- Post-1.0 backlog is unchanged from GB-4 (see docs/golden-baseline.md Accepted Limitations).

## Blockers

None

## Recently Completed

- CAC-V1.1.0-READINESS: v1.1.0-rc2 homologated in the two required consumers. ia-search-jobs ran a linked-worktree canary. affiliate-status-bot at d46809c reached Codex HOST_HOOKS_READY after owner activation. Real Codex and Claude host sessions produced identical CAC codes on allow and deny. Receipts 247 and 249 are current and d46809c has an exact-SHA attestation. CAC-001 to CAC-004 dogfood PASS. Owner GO for stable on 2026-12-03. WAHA is EXCLUDED_BY_OWNER.
- Published v1.1.0-rc2 (pre-release): PR #6 merge 82c624a08112464ab85adceec34df0fe7636713d (CI 46772932281, exact-SHA attestation), annotated tag 4fb5dc93a1ead35fa0037e063a445011160a4886. v1.1.0-rc1 is at 45cc131 (CI 46589443432).
- Published v1.0.2 (stable): release commit e0da28103f8d1bcaebad8383eb915486f78a2cf8 (CI 43569526357), annotated tag f4287fedfafb718cd4e1906c19eb60d0d4275ba8.
- CAC-V1.0.2-READINESS: v1.0.2-rc1 ready to promote, no RC2; rolled out to ia-search-jobs 704a978 (CI 42481999429, exact-SHA attestation), waha-operacional-tm2 c616991 (verify 50 -> 4 parses, Stop 56 -> 6) and affiliate-status-bot 6383530 (authority reinstalled and reapproved, receipt 206 reusable); outputs, strict parser and core/authority parity unchanged on 12 edge cases; clean install and reinstall idempotent.
- Published v1.0.2-rc1 (pre-release): release commit 17c8c9d6d9f5eea8caa75d3a47af6b9c31573a78 (CI 42454453010, exact-SHA attestation), annotated tag c5bffde26a17457a9e720b9ec83ebac58b901493.
