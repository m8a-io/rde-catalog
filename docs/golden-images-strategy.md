# Foundation Images Strategy (superseded)

This older copy described language-baked "golden" images (`go-base`, `node-base`, `ARG GO_VERSION`, language versions in tags). It is superseded by ADR-INF-007 (Approved): images carry Mise and no language runtime, and each repository declares its versions in `mise.toml`.

The maintained document, with the two-track model and promotion flow that still applies, is `platform/architecture/golden-images-strategy.md` in the m8a docs repository. ADR-INF-007 is `decisions/infrastructure/INF-007-mise-universal-tool-version-management.md` there.
