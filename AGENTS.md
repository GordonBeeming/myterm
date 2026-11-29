# MyTerm

## Product design principle

Choose the safest default that keeps the user's workflow seamless and predictable. Preserve their work and keep routine maintenance automatic when MyTerm can verify that it will preserve their state. When safety is uncertain, keep the user's work running and ask for a decision only when it matters.

## Companion testing

Put as much Companion behavior and regression coverage as possible in unit tests. Reserve UI tests for behavior that needs the rendered interface or real interactions. PR and Beta CI run Companion unit tests only. Run the full simulator suite locally when changing those flows or validating a Stable release. See [Companion testing](docs/COMPANION.md#local-dev-installs-and-testflight).

## Agent skills

### Issue tracker

Before creating, claiming or resolving work, read [docs/agents/issue-tracker.md](docs/agents/issue-tracker.md). Use GitHub Issues in `GordonBeeming/myterm`; the existing MyTerm next map and its canonical URL are recorded there.

### Triage labels

When triaging incoming issues, use the role mapping in [docs/agents/triage-labels.md](docs/agents/triage-labels.md). Wayfinder decisions use only their `wayfinder:` labels.

### Domain docs

Before exploring the codebase, read [docs/agents/domain.md](docs/agents/domain.md). This repo uses one root `GLOSSARY.md` and `docs/adr/` for architectural decisions.
