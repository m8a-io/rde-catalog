# rde-catalog

The m8a catalog of remote development environments (RDEs): the base images and the Coder templates that use them. (Formerly `foundation-images`.)

## Layout

| Path | What |
|---|---|
| `images/go`, `images/node` | Foundational images. Targets `prod` (minimal runtime) and `dev-build` (Mise + build toolchain), published as `foundational-go[-prod]` and `foundational-node[-prod]`. |
| `images/rde` | The RDE image `m8aio/rde`: Mise, both build toolchains, dev tools and the m8a CLI. One image for every language. |
| `templates/` | Coder workspace templates (`m8a-go`, `m8a-node`). |
| `ci/` | Dagger module: build, test, scan and publish the images. |

## How images work

Per ADR-INF-007 (`decisions/infrastructure/INF-007-mise-universal-tool-version-management.md` in the m8a docs repository) no image contains a language runtime. Mise installs the versions a repository declares in its `mise.toml`. Images are published to `docker.io/m8aio`, tagged `<VERSION>-<shortSHA>` from `images/<name>/VERSION`. Signing is on hold.

## CI

```
m8a ci run verify src=.      # build, smoke-test and scan every image
```

To publish one image by hand, run the command in the image's folder, because that folder is the build context:

```
cd images/rde && m8a publish image Dockerfile --image rde:<VERSION>-<shortSHA> --registry docker.io/m8aio
```

`ci/go.mod` is the Dagger SDK's dependency set, owned by `engineVersion` in `dagger.json`; do not bump it by hand (`dagger develop` regenerates it).
