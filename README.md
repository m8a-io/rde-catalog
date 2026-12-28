# rde-catalog

The m8a catalog of remote development environments (RDEs): the base images and the Coder templates that use them. (Formerly `foundation-images`.)

## Layout

| Path | What |
|---|---|
| `images/go`, `images/node` | Foundational images. Targets `prod` (minimal runtime) and `dev-build` (Mise + build toolchain), published as `foundational-go[-prod]` and `foundational-node[-prod]`. |
| `images/rde` | The RDE image `m8aio/rde`: Mise, both build toolchains, dev tools and the m8a CLI. One image for every language. |
| `templates/` | Coder workspace templates (`m8a-go`, `m8a-node`). |
| `.m8a/ci-cd/` | Dagger module: the checks the ci-engine runs on every push. |

## How images work

Per ADR-INF-007 (`decisions/infrastructure/INF-007-mise-universal-tool-version-management.md` in the m8a docs repository) no image contains a language runtime. Mise installs the versions a repository declares in its `mise.toml`. Images are published to `docker.io/m8aio`, tagged `<VERSION>-<shortSHA>` from `images/<name>/VERSION`. Signing is on hold.

## CI

```
m8a ci pipeline      # all checks, on your uncommitted files
```

| Verb | Checks |
|---|---|
| `lint` | Templates: `terraform fmt`, provider lock file, `terraform validate` |
| `test` | Images: smoke tests. The module's own unit tests when the module changed |
| `build` | Images: they build |
| `analyze` | Images: Trivy. Critical vulnerabilities and secrets fail it |

The ci-engine passes the changed files, and only the image folders and templates they belong to are checked. A change to `.m8a/` or `dagger.json` checks everything.

- **New image:** add it to the list in `.m8a/ci-cd/main.go`. A folder under `images/` that is missing there fails the checks.
- **Dagger version:** `engineVersion` in `dagger.json` must be the version of the cluster's Dagger engine, so Renovate does not change it. After changing it, run `m8a ci develop` and commit `.m8a/ci-cd/go.mod` and `go.sum`; do not bump those by hand.
- **Terraform version:** `terraformImage` in `.m8a/ci-cd/verify.go` is the version Coder runs the templates with. Change it when Coder is upgraded.

## Publishing

Images and templates are still published by hand.

To publish one image by hand, run the command in the image's folder, because that folder is the build context:

```
cd images/rde && m8a publish image Dockerfile --image rde:<VERSION>-<shortSHA> --registry docker.io/m8aio
```

Push a template with `coder templates push <name> --directory templates/<name>`. The plan for both is in the m8a docs repository: `platform/services/rde/rde-catalog-cicd-plan.md`.
