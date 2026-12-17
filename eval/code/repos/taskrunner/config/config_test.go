package config

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestDefaults(t *testing.T) {
	cfg := Defaults()
	if cfg.MaxRetries != 3 {
		t.Errorf("MaxRetries = %d, want 3", cfg.MaxRetries)
	}
	if cfg.Timeout != 60 {
		t.Errorf("Timeout = %d, want 60", cfg.Timeout)
	}
	if cfg.VerboseLogging != false {
		t.Errorf("VerboseLogging = %v, want false", cfg.VerboseLogging)
	}
	if cfg.Workers != 4 {
		t.Errorf("Workers = %d, want 4", cfg.Workers)
	}
}

func TestLoad(t *testing.T) {
	content := `max_retries: 5
timeout: 120
verbose_logging: true
workers: 8
`
	dir := t.TempDir()
	path := filepath.Join(dir, "config.yaml")
	if err := os.WriteFile(path, []byte(content), 0644); err != nil {
		t.Fatal(err)
	}

	cfg, err := Load(path)
	if err != nil {
		t.Fatal(err)
	}

	if cfg.MaxRetries != 5 {
		t.Errorf("MaxRetries = %d, want 5", cfg.MaxRetries)
	}
	if cfg.Timeout != 120 {
		t.Errorf("Timeout = %d, want 120", cfg.Timeout)
	}
	if cfg.VerboseLogging != true {
		t.Errorf("VerboseLogging = %v, want true", cfg.VerboseLogging)
	}
	if cfg.Workers != 8 {
		t.Errorf("Workers = %d, want 8", cfg.Workers)
	}
}

func TestLoadPartial(t *testing.T) {
	content := `timeout: 30
`
	dir := t.TempDir()
	path := filepath.Join(dir, "config.yaml")
	if err := os.WriteFile(path, []byte(content), 0644); err != nil {
		t.Fatal(err)
	}

	cfg, err := Load(path)
	if err != nil {
		t.Fatal(err)
	}

	if cfg.MaxRetries != 3 {
		t.Errorf("MaxRetries = %d, want 3 (default)", cfg.MaxRetries)
	}
	if cfg.Timeout != 30 {
		t.Errorf("Timeout = %d, want 30", cfg.Timeout)
	}
	if cfg.VerboseLogging != false {
		t.Errorf("VerboseLogging = %v, want false (default)", cfg.VerboseLogging)
	}
	if cfg.Workers != 4 {
		t.Errorf("Workers = %d, want 4 (default)", cfg.Workers)
	}
}

// Each line must be a flat `key: value` (see README.md): a key with a
// hyphen fails, and so does the parent line of a nested block.
func TestLoadMalformedLine(t *testing.T) {
	for _, content := range []string{
		"not a valid line\n",
		"max-retries: 5\n",
		"runner:\n  workers: 2\n",
	} {
		dir := t.TempDir()
		path := filepath.Join(dir, "config.yaml")
		if err := os.WriteFile(path, []byte(content), 0644); err != nil {
			t.Fatal(err)
		}
		_, err := Load(path)
		if err == nil || !strings.Contains(err.Error(), "malformed YAML") {
			t.Errorf("Load(%q) error = %v, want a malformed YAML error", content, err)
		}
	}
}

func TestLoadUnknownKey(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "config.yaml")
	if err := os.WriteFile(path, []byte("bogus_key: 1\n"), 0644); err != nil {
		t.Fatal(err)
	}
	_, err := Load(path)
	if err == nil || !strings.Contains(err.Error(), "unknown config key: bogus_key") {
		t.Errorf("Load() error = %v, want unknown config key: bogus_key", err)
	}
}
