# Agents

## Legal & commits

- All contributions must be compatible with the Apache 2.0 license (no GPL, AGPL, or LGPL code).
- Only human beings may be credited in commit messages or sign the Developer Certificate of Origin (`Signed-off-by`). Never add AI tool names in `Author`, `Assisted-by`, `Co-Authored-By`, or `Signed-off-by` trailers (`.github/workflows/commits.yml` checks for AI-provider names in those trailers; `.claude/settings.json` disables generated attribution).
- Keep commit messages short, conventional (`feat(os2): ...`, `fix(os2): ...`, `docs: ...`), and focused on what changed and why.

## Code style

- Keep code comments concise (one line unless covering complex non-obvious logic).
- In Go (`incus-osd/`), split variable definition and `if` checks across two lines instead of inline `if x := ...; ...`.
- Run `shellcheck` on any modified shell scripts.

## Validation

- **Arca OS 2 (`os2/`, `scripts/arca-os2/`):** run `scripts/arca-os2/test/validate-os2.sh` and `shellcheck` on touched scripts.
- **Go code (`incus-osd/`):** run `make static-analysis` and `(cd incus-osd && go test -v ./...)`.
- **Legacy IncusOS patch stack (`scripts/arca/`):** check upstream diff boundaries with `scripts/arca/check-patch-stack.sh <base-ref>`.
- Extend existing system/validation tests where appropriate rather than adding redundant unit tests.
