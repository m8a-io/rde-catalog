package affected

import (
	"slices"
	"testing"
)

func TestSelection(t *testing.T) {
	images := []string{"go", "node", "rde"}
	templates := []string{"m8a-go", "m8a-node"}
	for name, tc := range map[string]struct {
		files             string
		images, templates []string
		module            bool
	}{
		"unknown":              {"", images, templates, true},
		"only separators":      {" , ", images, templates, true},
		"module":               {".m8a/ci-cd/main.go", images, templates, true},
		"dagger workspace":     {"dagger.toml", images, templates, true},
		"dagger lock file":     {"dagger.lock", images, templates, true},
		"module documentation": {".m8a/README.md", nil, nil, false},
		"documentation":        {"README.md,docs/x.md,images/rde/README.md", nil, nil, false},
		"other settings":       {"renovate.json", nil, nil, false},
		"one image":            {"images/rde/Dockerfile", []string{"rde"}, nil, false},
		"image version":        {"images/go/VERSION", []string{"go"}, nil, false},
		"two images, unsorted": {"images/rde/VERSION, images/go/VERSION", []string{"go", "rde"}, nil, false},
		"template":             {"templates/m8a-node/main.tf", nil, []string{"m8a-node"}, false},
		"image and template":   {"images/node/Dockerfile,templates/m8a-go/main.tf", []string{"node"}, []string{"m8a-go"}, false},
		"similar name":         {"images/rde-old/Dockerfile", nil, nil, false},
	} {
		t.Run(name, func(t *testing.T) {
			c := Parse(tc.files)
			if got := c.Images(images); !slices.Equal(got, tc.images) {
				t.Errorf("images: got %v, want %v", got, tc.images)
			}
			if got := c.Templates(templates); !slices.Equal(got, tc.templates) {
				t.Errorf("templates: got %v, want %v", got, tc.templates)
			}
			if got := c.Module(); got != tc.module {
				t.Errorf("module: got %v, want %v", got, tc.module)
			}
		})
	}
}
