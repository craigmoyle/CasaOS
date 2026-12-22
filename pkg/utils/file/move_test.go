package file

import (
	"crypto/sha256"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"syscall"
	"testing"
)

func write(t *testing.T, path, content string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}
}

func read(t *testing.T, path string) string {
	t.Helper()
	b, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	return string(b)
}

func exists(path string) bool { _, err := os.Lstat(path); return err == nil }

// snapshot lists every entry under dir with its type and a checksum of regular files.
func snapshot(t *testing.T, dir string) string {
	t.Helper()
	var out []string
	err := filepath.Walk(dir, func(p string, fi os.FileInfo, err error) error {
		if err != nil {
			return err
		}
		rel, _ := filepath.Rel(dir, p)
		switch {
		case fi.Mode()&os.ModeSymlink != 0:
			l, _ := os.Readlink(p)
			out = append(out, rel+" -> "+l)
		case fi.IsDir():
			out = append(out, rel+"/")
		case fi.Mode().IsRegular():
			f, _ := os.Open(p)
			h := sha256.New()
			io.Copy(h, f)
			f.Close()
			out = append(out, fmt.Sprintf("%s %x", rel, h.Sum(nil)[:6]))
		default:
			out = append(out, rel+" (special)")
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	sort.Strings(out)
	return strings.Join(out, "\n")
}

// forceCopy makes every rename fail with EXDEV (a move across filesystems) for the duration of the test.
func forceCopy(t *testing.T) {
	t.Helper()
	old := rename
	rename = func(o, n string) error { return &os.LinkError{Op: "rename", Old: o, New: n, Err: syscall.EXDEV} }
	t.Cleanup(func() { rename = old })
}

func TestMoveIntoSameFilesystemRenames(t *testing.T) {
	d := t.TempDir()
	write(t, d+"/src/a.txt", "AAA")
	before, _ := os.Stat(d + "/src/a.txt")
	os.Mkdir(d+"/dst", 0o755)

	moved, err := MoveInto(d+"/src/a.txt", d+"/dst", "skip")
	if err != nil || !moved {
		t.Fatalf("moved=%v err=%v", moved, err)
	}
	after, _ := os.Stat(d + "/dst/a.txt")
	if !os.SameFile(before, after) {
		t.Fatal("same-filesystem move must be a rename (same inode)")
	}
	if exists(d + "/src/a.txt") {
		t.Fatal("source still there")
	}
}

func TestMoveIntoDestinationMissingKeepsSource(t *testing.T) {
	d := t.TempDir()
	write(t, d+"/src/a.txt", "AAA")
	for _, dst := range []string{d + "/nope", d + "/src/a.txt"} { // missing, and "a file, not a folder"
		if _, err := MoveInto(d+"/src/a.txt", dst, "overwrite"); err == nil {
			t.Fatalf("dest %s: want error", dst)
		}
		if read(t, d+"/src/a.txt") != "AAA" {
			t.Fatal("source damaged")
		}
	}
	if exists(d + "/nope") {
		t.Fatal("must not create the destination folder")
	}
}

func TestMoveIntoSourceIsDestinationFolder(t *testing.T) {
	d := t.TempDir()
	write(t, d+"/dir/doc.txt", "precious")
	os.Symlink(d+"/dir", d+"/alias")
	for _, dst := range []string{d + "/dir", d + "/dir/", d + "/dir/../dir", d + "/alias"} {
		for _, style := range []string{"overwrite", "skip", ""} {
			if _, err := MoveInto(d+"/dir/doc.txt", dst, style); !errors.Is(err, ErrSameFolder) {
				t.Fatalf("to=%q style=%q: err=%v, want ErrSameFolder", dst, style, err)
			}
			if read(t, d+"/dir/doc.txt") != "precious" {
				t.Fatalf("to=%q style=%q: source lost", dst, style)
			}
		}
	}
}

func TestMoveIntoOwnDescendant(t *testing.T) {
	d := t.TempDir()
	write(t, d+"/album/f.bin", "F")
	write(t, d+"/album/sub/x.txt", "X")
	os.Symlink(d+"/album/sub", d+"/link-to-sub")
	want := snapshot(t, d+"/album")
	for _, dst := range []string{d + "/album/sub", d + "/album/sub/", d + "/link-to-sub"} {
		if _, err := MoveInto(d+"/album", dst, "overwrite"); !errors.Is(err, ErrIntoItself) {
			t.Fatalf("to=%q: err=%v, want ErrIntoItself", dst, err)
		}
		if got := snapshot(t, d+"/album"); got != want {
			t.Fatalf("to=%q: tree changed:\n%s\nwant\n%s", dst, got, want)
		}
	}
	// into the folder itself
	if _, err := MoveInto(d+"/album", d+"/album", "overwrite"); err == nil {
		t.Fatal("moving a folder into itself must fail")
	}
}

func TestMoveIntoExistingDestination(t *testing.T) {
	d := t.TempDir()
	write(t, d+"/src/f.txt", "SRC")
	write(t, d+"/dst/f.txt", "DST")

	// skip: nothing happens, nothing is lost
	moved, err := MoveInto(d+"/src/f.txt", d+"/dst", "skip")
	if err != nil || moved || read(t, d+"/src/f.txt") != "SRC" || read(t, d+"/dst/f.txt") != "DST" {
		t.Fatalf("skip: moved=%v err=%v", moved, err)
	}
	// anything but "overwrite" (the API default is an empty style) never replaces
	if _, err := MoveInto(d+"/src/f.txt", d+"/dst", ""); !errors.Is(err, ErrExists) {
		t.Fatalf("empty style: err=%v, want ErrExists", err)
	}
	if read(t, d+"/src/f.txt") != "SRC" || read(t, d+"/dst/f.txt") != "DST" {
		t.Fatal("empty style changed something")
	}
	// overwrite: the destination file is replaced
	if moved, err := MoveInto(d+"/src/f.txt", d+"/dst", "overwrite"); err != nil || !moved {
		t.Fatalf("overwrite: moved=%v err=%v", moved, err)
	}
	if read(t, d+"/dst/f.txt") != "SRC" || exists(d+"/src/f.txt") {
		t.Fatal("overwrite did not replace")
	}
}

func TestMoveIntoOverwriteFolderMergesAndKeepsOthers(t *testing.T) {
	for _, cross := range []bool{false, true} {
		t.Run(fmt.Sprintf("cross-device=%v", cross), func(t *testing.T) {
			if cross {
				forceCopy(t)
			}
			d := t.TempDir()
			write(t, d+"/src/proj/a.txt", "new-a")
			write(t, d+"/src/proj/sub/s.txt", "new-s")
			write(t, d+"/dst/proj/a.txt", "OLD-a")
			write(t, d+"/dst/proj/unrelated.txt", "keep me")

			if moved, err := MoveInto(d+"/src/proj", d+"/dst", "overwrite"); err != nil || !moved {
				t.Fatalf("moved=%v err=%v", moved, err)
			}
			if read(t, d+"/dst/proj/a.txt") != "new-a" || read(t, d+"/dst/proj/sub/s.txt") != "new-s" {
				t.Fatal("source content not at destination")
			}
			if read(t, d+"/dst/proj/unrelated.txt") != "keep me" {
				t.Fatal("overwrite deleted an unrelated destination file")
			}
			if exists(d + "/src/proj") {
				t.Fatal("source folder should be gone once everything moved")
			}
		})
	}
}

func TestMoveIntoSkipFolderKeepsSkippedSourceFiles(t *testing.T) {
	d := t.TempDir()
	write(t, d+"/src/proj/a.txt", "new-a")
	write(t, d+"/src/proj/b.txt", "new-b")
	write(t, d+"/dst/proj/a.txt", "OLD-a")
	// top-level folder exists: skip means skip (before: the source was deleted anyway)
	moved, err := MoveInto(d+"/src/proj", d+"/dst", "skip")
	if err != nil || moved {
		t.Fatalf("moved=%v err=%v", moved, err)
	}
	if read(t, d+"/src/proj/a.txt") != "new-a" || read(t, d+"/src/proj/b.txt") != "new-b" || read(t, d+"/dst/proj/a.txt") != "OLD-a" {
		t.Fatal("skip must not change either side")
	}
}

func TestMoveIntoTypeMismatchIsRefused(t *testing.T) {
	d := t.TempDir()
	write(t, d+"/src/x/in.txt", "IN")
	write(t, d+"/dst/x", "I am a file")
	if _, err := MoveInto(d+"/src/x", d+"/dst", "overwrite"); !errors.Is(err, ErrExists) {
		t.Fatalf("err=%v", err)
	}
	if read(t, d+"/src/x/in.txt") != "IN" || read(t, d+"/dst/x") != "I am a file" {
		t.Fatal("something was lost")
	}
	write(t, d+"/src/y", "I am a file")
	write(t, d+"/dst/y/keep.txt", "KEEP")
	if _, err := MoveInto(d+"/src/y", d+"/dst", "overwrite"); !errors.Is(err, ErrExists) {
		t.Fatalf("err=%v", err)
	}
	if read(t, d+"/dst/y/keep.txt") != "KEEP" || read(t, d+"/src/y") != "I am a file" {
		t.Fatal("something was lost")
	}
}

func buildTree(t *testing.T, root string) {
	write(t, root+"/tree/top.txt", "top")
	write(t, root+"/tree/a/b/c.bin", strings.Repeat("0123456789", 100000)) // 1 MB
	write(t, root+"/tree/a/empty-sibling/.keep", "")
	os.Mkdir(root+"/tree/emptydir", 0o755)
	os.Symlink("top.txt", root+"/tree/link")
	os.Symlink("/does/not/exist", root+"/tree/dangling")
}

func TestMoveIntoAcrossDevicesCopiesVerifiesThenDeletes(t *testing.T) {
	forceCopy(t)
	d := t.TempDir()
	buildTree(t, d+"/src")
	want := snapshot(t, d+"/src/tree")
	os.Mkdir(d+"/dst", 0o755)

	if moved, err := MoveInto(d+"/src/tree", d+"/dst", "skip"); err != nil || !moved {
		t.Fatalf("moved=%v err=%v", moved, err)
	}
	if got := snapshot(t, d+"/dst/tree"); got != want {
		t.Fatalf("destination differs:\n%s\nwant\n%s", got, want)
	}
	if l, _ := os.Readlink(d + "/dst/tree/link"); l != "top.txt" {
		t.Fatalf("symlink not preserved: %q", l)
	}
	if exists(d + "/src/tree") {
		t.Fatal("source should be removed after a verified copy")
	}
	ents, _ := os.ReadDir(d + "/dst")
	if len(ents) != 1 {
		t.Fatalf("staging leftovers in destination: %v", ents)
	}
}

func TestMoveIntoCopyFailureLeavesSourceIntact(t *testing.T) {
	forceCopy(t)
	d := t.TempDir()
	buildTree(t, d+"/src")
	// a FIFO cannot be copied: the copy fails part way, whoever runs the test (even root)
	if err := syscall.Mkfifo(d+"/src/tree/a/zz-pipe", 0o644); err != nil {
		t.Skip("mkfifo:", err)
	}
	want := snapshot(t, d+"/src")
	os.Mkdir(d+"/dst", 0o755)

	moved, err := MoveInto(d+"/src/tree", d+"/dst", "overwrite")
	if err == nil || moved {
		t.Fatalf("want an error, got moved=%v err=%v", moved, err)
	}
	if got := snapshot(t, d+"/src"); got != want {
		t.Fatalf("source changed after a failed move:\n%s\nwant\n%s", got, want)
	}
	ents, _ := os.ReadDir(d + "/dst")
	if len(ents) != 0 {
		t.Fatalf("partial copy left in destination: %v", ents)
	}
}

func TestMoveIntoCrossDeviceOverwriteIsAtomicOnFailure(t *testing.T) {
	forceCopy(t)
	d := t.TempDir()
	write(t, d+"/dst/tree", "existing file stays if the copy fails")
	buildTree(t, d+"/src")
	// file replaced by a folder is refused up front, nothing touched
	if _, err := MoveInto(d+"/src/tree", d+"/dst", "overwrite"); err == nil {
		t.Fatal("want error")
	}
	if read(t, d+"/dst/tree") != "existing file stays if the copy fails" {
		t.Fatal("destination file lost")
	}
	// file over file across devices: replaced only after the copy is complete
	write(t, d+"/s/f.txt", "NEW")
	write(t, d+"/dst/f.txt", "OLD")
	if _, err := MoveInto(d+"/s/f.txt", d+"/dst", "overwrite"); err != nil {
		t.Fatal(err)
	}
	if read(t, d+"/dst/f.txt") != "NEW" || exists(d+"/s/f.txt") {
		t.Fatal("overwrite across devices failed")
	}
}

func TestMoveIntoRenameErrorOtherThanEXDEVDoesNotCopyOrDelete(t *testing.T) {
	old := rename
	rename = func(o, n string) error { return &os.LinkError{Op: "rename", Old: o, New: n, Err: syscall.EACCES} }
	t.Cleanup(func() { rename = old })
	d := t.TempDir()
	write(t, d+"/src/a.txt", "AAA")
	os.Mkdir(d+"/dst", 0o755)
	if _, err := MoveInto(d+"/src/a.txt", d+"/dst", "skip"); err == nil {
		t.Fatal("want error")
	}
	if read(t, d+"/src/a.txt") != "AAA" || exists(d+"/dst/a.txt") {
		t.Fatal("unexpected side effects")
	}
}

func TestMoveIntoSymlinkIsMovedNotFollowed(t *testing.T) {
	for _, cross := range []bool{false, true} {
		t.Run(fmt.Sprintf("cross-device=%v", cross), func(t *testing.T) {
			if cross {
				forceCopy(t)
			}
			d := t.TempDir()
			write(t, d+"/target/data.txt", "DATA")
			os.MkdirAll(d+"/src", 0o755)
			os.Symlink(d+"/target", d+"/src/dirlink")
			os.Mkdir(d+"/dst", 0o755)
			if _, err := MoveInto(d+"/src/dirlink", d+"/dst", "skip"); err != nil {
				t.Fatal(err)
			}
			if l, err := os.Readlink(d + "/dst/dirlink"); err != nil || l != d+"/target" {
				t.Fatalf("link not preserved: %q %v", l, err)
			}
			if read(t, d+"/target/data.txt") != "DATA" || exists(d+"/src/dirlink") {
				t.Fatal("the link target must be untouched and the link moved")
			}
		})
	}
}

func TestCheckTransferUsedByCopyToo(t *testing.T) {
	d := t.TempDir()
	write(t, d+"/album/f.txt", "F")
	write(t, d+"/album/sub/x.txt", "X")
	if err := CheckTransfer(d+"/album", d+"/album/sub"); !errors.Is(err, ErrIntoItself) {
		t.Fatalf("err=%v", err)
	}
	if err := CheckTransfer(d+"/album/f.txt", d+"/album/"); !errors.Is(err, ErrSameFolder) {
		t.Fatalf("err=%v", err)
	}
	if err := CheckTransfer(d+"/album/f.txt", d+"/album/sub"); err != nil {
		t.Fatal(err)
	}
	if err := CheckTransfer(d+"/missing", d+"/album"); err == nil {
		t.Fatal("missing source must be an error")
	}
	if err := CheckTransfer("/", d+"/album"); err == nil {
		t.Fatal("root cannot be moved")
	}
}

func TestCopyDirReportsErrors(t *testing.T) {
	d := t.TempDir()
	write(t, d+"/src/a.txt", "AAA")
	// destination folder does not exist: used to print the error and return nil
	if err := CopyDir(d+"/src/a.txt", d+"/nope", "overwrite"); err == nil {
		t.Fatal("single file copy into a missing folder must fail")
	}
	// one entry cannot be written (a non-empty folder sits where the file must go): the rest is still
	// copied and the error comes back (it used to be printed and swallowed)
	write(t, d+"/tree/ok.txt", "OK")
	write(t, d+"/tree/clash", "file")
	write(t, d+"/dst/tree/clash/inner.txt", "x")
	if err := CopyDir(d+"/tree", d+"/dst", "overwrite"); err == nil {
		t.Fatal("want the copy error")
	}
	if read(t, d+"/dst/tree/ok.txt") != "OK" || read(t, d+"/tree/clash") != "file" {
		t.Fatal("copy must carry on with the other entries and never touch the source")
	}
}
