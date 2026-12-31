// CI for the m8a catalog of remote development environments (RDEs): checks the
// images (ADR-INF-007) and the Coder templates.
//
// The verbs the ci-engine calls are in verify.go. The contract is described in
// m8a-docs, platform/services/ci-engine/interface-specification.md.
//
// Images contain no language runtime. Mise installs the versions a repository
// declares, so there is no version matrix here: one image per target, tagged
// <VERSION>-<shortSHA> from the image's VERSION file.

package main

import (
	"context"
	"dagger/m-8-a/internal/dagger"
	"fmt"
	"strings"
)

type M8A struct{}

// trivyImage is pinned by digest: the scanner sees the content of every image,
// and its releases were compromised once (GHSA-69fq-xp46-6x23).
const trivyImage = "aquasec/trivy:0.77.0@sha256:6c905f47039ccead7e05e9c452b9a880e02d5a410d7eb6b70fa71fd9f7f54a36"

// imageSpec is one published image: a Dockerfile directory under images/, the
// Dockerfile target (empty for the last stage) and the Docker Hub repository.
type imageSpec struct {
	dir    string
	target string
	repo   string
}

// The images, in build order. Go and Node publish a prod layer (minimal
// runtime) and a dev-build layer (Mise + build toolchain); rde is the
// workspace image.
var images = []imageSpec{
	{dir: "go", target: "prod", repo: "foundational-go-prod"},
	{dir: "go", target: "dev-build", repo: "foundational-go"},
	{dir: "node", target: "prod", repo: "foundational-node-prod"},
	{dir: "node", target: "dev-build", repo: "foundational-node"},
	{dir: "rde", target: "", repo: "rde"},
}

// Toolchains the smoke test has Mise install, per image directory. Loose
// versions on purpose: the test proves the mechanism, not a version.
var testTools = map[string][][2]string{
	"go":   {{"go", "1.25"}},
	"node": {{"node", "24"}},
	"rde":  {{"go", "1.25"}, {"node", "24"}},
}

// image builds one image from images/<dir>/Dockerfile (target optional).
func (m *M8A) image(src *dagger.Directory, dir, target string) *dagger.Container {
	return src.Directory("images/" + dir).DockerBuild(dagger.DirectoryDockerBuildOpts{Target: target})
}

// smokeTest checks one image: the ADR-INF-007 contract.
//
//   - no image contains a language runtime
//   - prod has no Mise; dev-build and rde have it
//   - Mise installs a declared toolchain, and (for prod) that toolchain runs
//     when copied into the prod layer
//   - rde has the dev user, its tools and the m8a CLI
func (m *M8A) smokeTest(ctx context.Context, src *dagger.Directory, dir, target string) error {
	ctr := m.image(src, dir, target)

	// Surface a failed image build as such, not as a failed check below.
	if _, err := ctr.Sync(ctx); err != nil {
		return fmt.Errorf("build failed: %w", err)
	}

	// No language runtime in any image.
	for _, bin := range []string{"go", "node"} {
		if _, err := ctr.WithExec([]string{"sh", "-c", "! command -v " + bin}).Sync(ctx); err != nil {
			return fmt.Errorf("image contains a %s runtime", bin)
		}
	}

	if target == "prod" {
		if _, err := ctr.WithExec([]string{"sh", "-c", "! command -v mise && test -f /etc/ssl/certs/ca-certificates.crt"}).Sync(ctx); err != nil {
			return fmt.Errorf("prod layer must have CA certificates and no mise: %w", err)
		}
		// The toolchain Mise installs in the matching dev-build layer must run in prod.
		dev := m.image(src, dir, "dev-build")
		return m.runToolchainsInProd(ctx, ctr, dev, dir)
	}

	// dev-build and rde: Mise works and installs the declared toolchains.
	if _, err := ctr.WithExec([]string{"mise", "--version"}).Sync(ctx); err != nil {
		return fmt.Errorf("mise missing: %w", err)
	}
	if _, err := m.installTools(ctr, dir).Sync(ctx); err != nil {
		return fmt.Errorf("mise install of the test toolchains failed: %w", err)
	}

	for _, tool := range []string{"git", "curl", "make", "bash"} {
		if _, err := ctr.WithExec([]string{"sh", "-c", "command -v " + tool}).Sync(ctx); err != nil {
			return fmt.Errorf("missing tool %s", tool)
		}
	}

	if dir == "rde" {
		checks := map[string]string{
			"dev user (uid 1001)": `test "$(id -u)" = 1001 && test "$(id -un)" = dev`,
			"interactive tools":   `command -v zsh && command -v vim && command -v jq && command -v sudo && command -v gh`,
			"m8a CLI":             `m8a --version`,
			// VS Code Remote-SSH checks these on the host: the glibc version from
			// `ldd --version`, and libstdc++ through ldconfig.
			"VS Code Server prerequisites": `ldd --version | head -1 && ldconfig -p | grep -q 'libstdc++\.so\.6'`,
			// Prebuilt programs in VS Code load OpenSSL 3; the system itself uses version 4.
			"OpenSSL 3 next to 4":          `ldconfig -p | grep -q 'libssl\.so\.3' && ldconfig -p | grep -q 'libcrypto\.so\.3' && ldconfig -p | grep -q 'libssl\.so\.4'`,
			"Claude Code local memory off": `jq -e ".autoMemoryEnabled == false" /etc/claude-code/managed-settings.json`,
			"mise data dir":                `test "$MISE_DATA_DIR" = /home/dev/.local/share/mise`,
		}
		for name, script := range checks {
			if _, err := ctr.WithExec([]string{"sh", "-c", script}).Sync(ctx); err != nil {
				return fmt.Errorf("rde check failed (%s): %w", name, err)
			}
		}
	}

	return nil
}

// installTools has Mise install the test toolchains for an image directory.
func (m *M8A) installTools(ctr *dagger.Container, dir string) *dagger.Container {
	var cfg strings.Builder
	cfg.WriteString("[tools]\n")
	for _, t := range testTools[dir] {
		fmt.Fprintf(&cfg, "%s = %q\n", t[0], t[1])
	}
	return ctr.
		WithNewFile("/tmp/mise-test/mise.toml", cfg.String()).
		WithWorkdir("/tmp/mise-test").
		WithEnvVariable("MISE_YES", "1").
		WithExec([]string{"mise", "trust", "/tmp/mise-test/mise.toml"}).
		WithExec([]string{"mise", "install"})
}

// runToolchainsInProd installs the test toolchains in the dev-build layer,
// copies each install into the prod layer and runs it there. This is what an
// app Dockerfile does (build in dev-build, ship on prod), and it catches
// missing runtime libraries such as libstdc++.
func (m *M8A) runToolchainsInProd(ctx context.Context, prod, dev *dagger.Container, dir string) error {
	installed := m.installTools(dev, dir)
	for _, t := range testTools[dir] {
		tool := t[0]
		root, err := installed.WithExec([]string{"mise", "where", tool}).Stdout(ctx)
		if err != nil {
			return fmt.Errorf("mise where %s: %w", tool, err)
		}
		root = strings.TrimSpace(root)

		flag := "--version"
		if tool == "go" {
			flag = "version"
		}
		_, err = prod.
			WithDirectory(root, installed.Directory(root)).
			WithExec([]string{root + "/bin/" + tool, flag}).
			Sync(ctx)
		if err != nil {
			return fmt.Errorf("%s from dev-build does not run in the prod layer: %w", tool, err)
		}
	}
	return nil
}

// scan runs Trivy on the file system of an image and fails on critical
// vulnerabilities and on secrets.
func (m *M8A) scan(ctx context.Context, ctr *dagger.Container) error {
	_, err := dag.Container().From(trivyImage).
		WithMountedDirectory("/tmp/scan", ctr.Rootfs()).
		WithExec([]string{
			"trivy", "fs",
			"--exit-code", "1",
			"--severity", "CRITICAL",
			"--scanners", "vuln,secret",
			"/tmp/scan",
		}).
		Sync(ctx)
	return err
}
