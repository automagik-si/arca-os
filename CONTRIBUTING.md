# Contributing

## Pull requests

Propose changes as pull requests against `main` at [`https://github.com/automagik-si/arca-os`](https://github.com/automagik-si/arca-os).

- **Arca OS 2 (`os2/`, `scripts/arca-os2/`):** validate with `scripts/arca-os2/test/validate-os2.sh` and `shellcheck` on modified scripts.
- **Go code (`incus-osd/`, including `incus-osd/cmd/os2-update/`):** validate with `make static-analysis` and `(cd incus-osd && go test -v ./...)`.
- **Legacy IncusOS patch stack (`scripts/arca/`):** also check upstream diff boundaries with `scripts/arca/check-patch-stack.sh <base-ref>`.

## License and copyright

Contributions to this project are made under the Apache 2.0 license. The author retains copyright over their contribution (no copyright assignment). Do not include code licensed under GPL, AGPL, or LGPL.

## AI tooling and commit policy

Contributors remain fully responsible for every change they submit and must be able to explain and verify it.

- Do not list AI tools as author, co-author, or in `Assisted-by` or `Signed-off-by` trailers (`.github/workflows/commits.yml` checks for AI-provider names in those trailers when GitHub Actions is enabled).
- Keep commits and pull requests concise and focused.

## Security

Do not publish details of open security vulnerabilities in public issues or pull requests. Contact the maintainers privately through [automagik.si](https://automagik.si).

## Developer Certificate of Origin

Human contributors submitting pull requests certify their changes under [DCO 1.1](https://developercertificate.org/) by signing off commits with `git commit -s` (`Signed-off-by: Real Name <email>`), which `.github/workflows/commits.yml` checks when GitHub Actions is enabled. Only human beings may sign off under DCO; never generate AI sign-offs.
