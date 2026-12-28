package main

import (
	"context"
	"dagger/m-8-a/affected"
	"dagger/m-8-a/internal/dagger"
	"errors"
	"fmt"
	"strings"
	"sync"
)

const (
	// terraformImage is the Terraform version Coder runs the templates with
	// (provisioner/terraform/install.go in coder/coder).
	terraformImage = "hashicorp/terraform:1.16.7@sha256:c9c77f5b9820832cbc7b88d16df406ac6e75fee5a9077e5437db0c54e5ff33e3"
	// goImage runs the unit tests of this module.
	goImage = "golang:1.26.12-alpine@sha256:4d2cf55d41880773be5cf6ad35fbdd53d3555d44e476a7892594482eac973bbe"
)

// Lint checks the Coder templates: formatting, provider lock file, validity.
func (m *M8A) Lint(
	ctx context.Context,
	// +defaultPath="/"
	src *dagger.Directory,
	// Comma-separated changed files (repo-relative); empty means check everything.
	// +optional
	changedFiles string,
) (string, error) {
	all, err := folders(ctx, src, "templates")
	if err != nil {
		return "", err
	}
	return each(affected.Parse(changedFiles).Templates(all), "lint: no template changed", func(name string) (string, error) {
		_, err := dag.Container().From(terraformImage).
			WithDirectory("/template", src.Directory("templates/"+name)).
			WithWorkdir("/template").
			WithExec([]string{"terraform", "fmt", "-check", "-diff"}).
			WithExec([]string{"terraform", "init", "-backend=false", "-input=false", "-lockfile=readonly"}).
			WithExec([]string{"terraform", "validate"}).
			Sync(ctx)
		return "template " + name + ": valid", err
	})
}

// Test runs the smoke tests of the affected images, and this module's own unit
// tests when the module changed.
func (m *M8A) Test(
	ctx context.Context,
	// +defaultPath="/"
	src *dagger.Directory,
	// Comma-separated changed files (repo-relative); empty means test everything.
	// +optional
	changedFiles string,
) (string, error) {
	change := affected.Parse(changedFiles)
	if change.Module() {
		if _, err := dag.Container().From(goImage).
			WithDirectory("/src", src.Directory(".m8a/ci-cd/affected")).
			WithWorkdir("/src").
			WithExec([]string{"go", "mod", "init", "affected"}).
			WithExec([]string{"go", "test", "./..."}).
			Sync(ctx); err != nil {
			return "", fmt.Errorf("unit tests of the CI module: %w", err)
		}
	}
	return m.eachImage(ctx, src, change, "test", func(spec imageSpec) error {
		return m.smokeTest(ctx, src, spec.dir, spec.target)
	})
}

// Build builds the affected images.
func (m *M8A) Build(
	ctx context.Context,
	// +defaultPath="/"
	src *dagger.Directory,
	// Part of the verb contract; the images carry no version.
	// +optional
	version string,
	// Part of the verb contract; the images carry no commit.
	// +optional
	commit string,
	// Comma-separated changed files (repo-relative); empty means build everything.
	// +optional
	changedFiles string,
) (string, error) {
	return m.eachImage(ctx, src, affected.Parse(changedFiles), "build", func(spec imageSpec) error {
		_, err := m.image(src, spec.dir, spec.target).Sync(ctx)
		return err
	})
}

// Analyze scans the affected images. Critical vulnerabilities and secrets fail it.
func (m *M8A) Analyze(
	ctx context.Context,
	// +defaultPath="/"
	src *dagger.Directory,
	// Comma-separated changed files (repo-relative); empty means scan everything.
	// +optional
	changedFiles string,
) (string, error) {
	return m.eachImage(ctx, src, affected.Parse(changedFiles), "analyze", func(spec imageSpec) error {
		return m.scan(ctx, m.image(src, spec.dir, spec.target))
	})
}

// eachImage runs check for every image of the affected folders.
func (m *M8A) eachImage(ctx context.Context, src *dagger.Directory, change affected.Change, verb string, check func(imageSpec) error) (string, error) {
	all, err := folders(ctx, src, "images")
	if err != nil {
		return "", err
	}
	if err := knownImages(all); err != nil {
		return "", err
	}
	return each(change.Images(all), verb+": no image changed", func(dir string) (string, error) {
		var done []string
		for _, spec := range images {
			if spec.dir != dir {
				continue
			}
			if err := check(spec); err != nil {
				return "", fmt.Errorf("%s: %w", spec.repo, err)
			}
			done = append(done, verb+" "+spec.repo+": ok")
		}
		return strings.Join(done, "\n"), nil
	})
}

// knownImages fails when a folder under images/ is missing from the list in
// main.go, so a new image cannot go unchecked.
func knownImages(dirs []string) error {
	known := map[string]bool{}
	for _, spec := range images {
		known[spec.dir] = true
	}
	for _, dir := range dirs {
		if !known[dir] {
			return fmt.Errorf("images/%s is not in the list of images in .m8a/ci-cd/main.go", dir)
		}
	}
	return nil
}

// folders lists the folders directly below parent.
func folders(ctx context.Context, src *dagger.Directory, parent string) ([]string, error) {
	entries, err := src.Directory(parent).Entries(ctx)
	if err != nil {
		return nil, fmt.Errorf("list %s: %w", parent, err)
	}
	var names []string
	for _, e := range entries {
		if name, isDir := strings.CutSuffix(e, "/"); isDir {
			names = append(names, name)
		}
	}
	return names, nil
}

// each runs check for all names at the same time and reports every failure,
// not only the first.
func each(names []string, nothing string, check func(string) (string, error)) (string, error) {
	if len(names) == 0 {
		return nothing, nil
	}
	out := make([]string, len(names))
	errs := make([]error, len(names))
	var wg sync.WaitGroup
	for i, name := range names {
		wg.Go(func() {
			if out[i], errs[i] = check(name); errs[i] != nil {
				errs[i] = fmt.Errorf("%s: %w", name, errs[i])
			}
		})
	}
	wg.Wait()
	if err := errors.Join(errs...); err != nil {
		return "", err
	}
	return strings.Join(out, "\n"), nil
}
