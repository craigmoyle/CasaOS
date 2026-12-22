package service

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/IceWhaleTech/CasaOS-Common/utils/logger"
	"github.com/IceWhaleTech/CasaOS/model"
)

func runOperate(t *testing.T, op model.FileOperate) model.FileOperate {
	t.Helper()
	logger.LogInitConsoleOnly()
	FileQueue.Store("k", op)
	t.Cleanup(func() { FileQueue.Delete("k") })
	FileOperate("k")
	v, _ := FileQueue.Load("k")
	return v.(model.FileOperate)
}

func put(t *testing.T, path, content string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}
}

func TestFileOperateMoveFailureKeepsSourceAndReportsError(t *testing.T) {
	d := t.TempDir()
	put(t, d+"/r1/photo.bin", "PHOTO")
	put(t, d+"/album/f.bin", "F")
	put(t, d+"/album/sub/x.txt", "X")
	put(t, d+"/r3/doc.txt", "DOC")

	cases := map[string]model.FileOperate{
		"missing destination":     {Type: "move", To: d + "/nope", Style: "skip", Item: []model.FileItem{{From: d + "/r1/photo.bin"}}},
		"into its own subfolder":  {Type: "move", To: d + "/album/sub", Style: "overwrite", Item: []model.FileItem{{From: d + "/album"}}},
		"same folder, slash":      {Type: "move", To: d + "/r3/", Style: "overwrite", Item: []model.FileItem{{From: d + "/r3/doc.txt"}}},
		"copy into own subfolder": {Type: "copy", To: d + "/album/sub", Style: "overwrite", Item: []model.FileItem{{From: d + "/album"}}},
		"copy to the same folder": {Type: "copy", To: d + "/r3/", Style: "overwrite", Item: []model.FileItem{{From: d + "/r3/doc.txt"}}},
	}
	for name, op := range cases {
		t.Run(name, func(t *testing.T) {
			got := runOperate(t, op)
			if !got.Finished || got.Error == "" || got.Item[0].Error == "" {
				t.Fatalf("want a finished operation with an error, got %+v", got)
			}
			for p, want := range map[string]string{d + "/r1/photo.bin": "PHOTO", d + "/album/f.bin": "F", d + "/album/sub/x.txt": "X", d + "/r3/doc.txt": "DOC"} {
				if b, err := os.ReadFile(p); err != nil || string(b) != want {
					t.Fatalf("%s damaged: %q %v", p, b, err)
				}
			}
			if _, err := os.Stat(d + "/nope"); err == nil {
				t.Fatal("destination folder must not be created")
			}
		})
	}
}

func TestFileOperateMoveWorksAndSecondItemFailureDoesNotStopTheFirst(t *testing.T) {
	d := t.TempDir()
	put(t, d+"/src/a.txt", "A")
	put(t, d+"/src/b.txt", "B")
	put(t, d+"/dst/b.txt", "OLD-B")
	os.MkdirAll(d+"/dst", 0o755)

	got := runOperate(t, model.FileOperate{Type: "move", To: d + "/dst", Style: "", Item: []model.FileItem{{From: d + "/src/a.txt"}, {From: d + "/src/b.txt"}}})
	if b, _ := os.ReadFile(d + "/dst/a.txt"); string(b) != "A" {
		t.Fatal("first item was not moved")
	}
	if b, _ := os.ReadFile(d + "/dst/b.txt"); string(b) != "OLD-B" {
		t.Fatal("existing destination replaced without style=overwrite")
	}
	if b, _ := os.ReadFile(d + "/src/b.txt"); string(b) != "B" {
		t.Fatal("source of a conflicting item lost")
	}
	if got.Item[0].Error != "" || !strings.Contains(got.Item[1].Error, "already exists") || !got.Finished || got.Error == "" {
		t.Fatalf("unexpected result %+v", got)
	}
}
