// CI for the m8a image catalog: builds, tests, scans and publishes the
// foundational images and the RDE image (ADR-INF-007).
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

// Verify builds, tests and scans every image without publishing.
func (m *M8A) Verify(
	ctx context.Context,
	// The source directory containing the 'images' folder
	src *dagger.Directory,
) (string, error) {
	return m.PublishAll(ctx, src, "", "", nil, "", "", true)
}

// PublishAll builds, tests, scans and publishes all images. Signing is on hold
// (ADR-INF-007 §3.10): images are published unsigned.
func (m *M8A) PublishAll(
	ctx context.Context,
	// The source directory containing the 'images' folder
	src *dagger.Directory,
	// Registry address
	// +optional
	// +default="docker.io"
	registryAddress string,
	// Registry username
	// +optional
	registryUsername string,
	// Registry password
	// +optional
	registrySecret *dagger.Secret,
	// Registry namespace
	// +optional
	// +default="m8aio"
	registryProject string,
	// Short commit SHA for the tag (required unless dry run)
	// +optional
	commit string,
	// Dry run mode (build and test only, do not publish)
	// +optional
	dryRun bool,
) (string, error) {
	var outputs []string

	if !dryRun && (commit == "" || registrySecret == nil) {
		return "", fmt.Errorf("publishing needs commit and registrySecret")
	}

	for _, spec := range images {
		name := spec.repo
		fmt.Printf("Processing %s\n", name)

		ctr := m.Build(src, spec.dir, spec.target)

		if err := m.Test(ctx, src, spec.dir, spec.target); err != nil {
			return "", fmt.Errorf("failed test for %s: %w", name, err)
		}

		if err := m.Scan(ctx, ctr); err != nil {
			return "", fmt.Errorf("failed scan for %s: %w", name, err)
		}

		if dryRun {
			outputs = append(outputs, fmt.Sprintf("Built & verified %s (dry run)", name))
			continue
		}

		version, err := m.version(ctx, src, spec.dir)
		if err != nil {
			return "", err
		}
		ref := fmt.Sprintf("%s/%s/%s:%s-%s", registryAddress, registryProject, spec.repo, version, commit)
		addr, err := ctr.WithRegistryAuth(registryAddress, registryUsername, registrySecret).Publish(ctx, ref)
		if err != nil {
			return "", fmt.Errorf("failed publish for %s: %w", name, err)
		}
		outputs = append(outputs, fmt.Sprintf("Published %s", addr))
	}

	return fmt.Sprintf("Success:\n%s", strings.Join(outputs, "\n")), nil
}

// version reads images/<dir>/VERSION.
func (m *M8A) version(ctx context.Context, src *dagger.Directory, dir string) (string, error) {
	v, err := src.File("images/" + dir + "/VERSION").Contents(ctx)
	if err != nil {
		return "", fmt.Errorf("read VERSION for %s: %w", dir, err)
	}
	v = strings.TrimSpace(v)
	if v == "" {
		return "", fmt.Errorf("empty VERSION for %s", dir)
	}
	return v, nil
}

// Build creates one image from images/<dir>/Dockerfile (target optional).
func (m *M8A) Build(src *dagger.Directory, dir, target string) *dagger.Container {
	return src.Directory("images/" + dir).DockerBuild(dagger.DirectoryDockerBuildOpts{Target: target})
}

// Test runs the smoke tests for one image: the ADR-INF-007 contract.
//
//   - no image contains a language runtime
//   - prod has no Mise; dev-build and rde have it
//   - Mise installs a declared toolchain, and (for prod) that toolchain runs
//     when copied into the prod layer
//   - rde has the dev user, its tools and the m8a CLI
func (m *M8A) Test(ctx context.Context, src *dagger.Directory, dir, target string) error {
	ctr := m.Build(src, dir, target)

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
		dev := m.Build(src, dir, "dev-build")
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

// Scan runs Trivy on the container filesystem
func (m *M8A) Scan(ctx context.Context, ctr *dagger.Container) error {
	scanCtr := dag.Container().From(trivyImage)

	// Trivy `fs` on the exported rootfs is faster than an `image` scan.
	_, err := scanCtr.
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
