// Package affected decides what a set of changed files means for the checks:
// which image folders have to be built and which templates have to be checked.
package affected

import (
	"path"
	"slices"
	"strings"
)

// Change is a set of changed files, repo-relative. Without any file it means
// "unknown", and everything is checked.
type Change struct {
	files []string
}

// Parse reads the comma-separated list the ci-engine passes to the verbs.
func Parse(list string) Change {
	var c Change
	for f := range strings.SplitSeq(list, ",") {
		if f = strings.TrimSpace(f); f != "" {
			c.files = append(c.files, path.Clean(f))
		}
	}
	return c
}

// All reports whether everything has to be checked: the changed files are
// unknown, or the checks themselves changed.
func (c Change) All() bool {
	return len(c.files) == 0 || c.Module()
}

// Module reports whether the CI module changed.
func (c Change) Module() bool {
	return len(c.files) == 0 || slices.ContainsFunc(c.files, func(f string) bool {
		return !isDoc(f) && (f == "dagger.toml" || f == "dagger.lock" || strings.HasPrefix(f, ".m8a/"))
	})
}

// Images returns the folders under images/ that have to be built, in the
// order of all.
func (c Change) Images(all []string) []string {
	return c.folders("images", all)
}

// Templates returns the folders under templates/ that have to be checked, in
// the order of all.
func (c Change) Templates(all []string) []string {
	return c.folders("templates", all)
}

func (c Change) folders(parent string, all []string) []string {
	if c.All() {
		return all
	}
	var hit []string
	for _, name := range all {
		if slices.ContainsFunc(c.files, func(f string) bool {
			return !isDoc(f) && strings.HasPrefix(f, parent+"/"+name+"/")
		}) {
			hit = append(hit, name)
		}
	}
	return hit
}

func isDoc(f string) bool { return strings.HasSuffix(f, ".md") }
