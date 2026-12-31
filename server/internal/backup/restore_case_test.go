package backup

import (
	"os"
	"path/filepath"
	"testing"
)

func TestDifferentialRestoreCaseOnlyRename(t *testing.T) {
	ctx := t.Context()
	src := filepath.Join(t.TempDir(), "site")
	oldName := filepath.Join(src, "note.txt")
	newName := filepath.Join(src, "Note.txt")
	diffWrite(t, oldName, "before")
	task := TaskSpec{Name: "site", Type: "file", SourcePath: src, TempDir: t.TempDir()}
	runner := NewFileRunner()
	full, err := runner.Run(ctx, task, NopLogWriter{})
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Rename(oldName, newName); err != nil {
		t.Fatal(err)
	}
	diffWrite(t, newName, "after")
	task.Differential, task.BaseManifest = true, *full.Manifest
	diff, err := runner.Run(ctx, task, NopLogWriter{})
	if err != nil {
		t.Fatal(err)
	}
	task.RestoreTargetPath = t.TempDir()
	if err := runner.RestoreFiles(ctx, task, []string{full.ArtifactPath, diff.ArtifactPath}, NopLogWriter{}); err != nil {
		t.Fatal(err)
	}
	restored := filepath.Join(task.RestoreTargetPath, "site")
	files, err := os.ReadDir(restored)
	if err != nil || len(files) != 1 || files[0].Name() != "Note.txt" {
		t.Fatalf("expected only Note.txt after merge: %v, %v", files, err)
	}
	diffAssertContent(t, filepath.Join(restored, "Note.txt"), "after")
}
