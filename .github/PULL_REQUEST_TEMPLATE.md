<!--
If you are using AI to make this PR, fill in the below fields.
If purely human authored, use model-id `human`, no effort/prompt needed.

NOTE: please use "frontier" LLMs at high effort only. If you don't you cause the
maintainers more work having to review/redo. Report an issue instead if you
don't have access to these.
-->

model-id: unspecified
effort: low
prompt: describe your task

## Description

Provide a concise summary of the change and its architectural rationale. Link any related specs or subsystems below.

Fixes # (issue)

## Type of change

<!-- Remove unchecked -->

- [ ] Bug fix (non-breaking change which fixes an issue)
- [ ] New feature (non-breaking change which adds functionality)
- [ ] Breaking change (fix or feature that breaks backwards compatibility)
- [ ] Performance improvement
- [ ] Refactoring (no functional changes)
- [ ] Documentation update

## Checklist

- [ ] Diagnostics, tests, and `wasm32` verification pass (`just check`, `just test`, `just wasm-check`)
- [ ] Differential oracle passes in release and debug modes (`just oracle` and `just oracle-debug`)
- [ ] Modified `.goose` files are formatted (`just fmt-check`)
- [ ] Acyclic import DAG and zero-allocation codec/DSP/media invariants maintained
- [ ] Commits follow Conventional Commits (`feat:`, `fix:`, `refactor:`, `perf:`, `chore:`) with a linear Git history
- [ ] SPDX Apache-2.0 and Copyright headers are present in all new files (`just license-check` and `just lint`)

## How has this been tested?

List the verification commands executed and their results:

```bash
just fmt-check
just license-check
just lint
just check
just test
just wasm-check
just oracle
```
