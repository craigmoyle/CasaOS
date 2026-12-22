package file

import (
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"syscall"
)

// rename is a variable so tests can simulate a move across filesystems (EXDEV).
var rename = os.Rename

var (
	ErrExists     = errors.New("destination already exists")
	ErrSameFolder = errors.New("source and destination are the same folder")
	ErrIntoItself = errors.New("cannot move or copy a folder into itself")
)

// CheckTransfer refuses a move/copy of src into the folder dstDir that could destroy data:
// missing source or destination, destination == the folder the source is already in, or a folder into itself or
// one of its descendants. Symlinks in the paths are resolved, so an alias of the same folder is caught too.
func CheckTransfer(src, dstDir string) error {
	src = filepath.Clean(src)
	base := filepath.Base(src)
	if base == "/" || base == "." || base == ".." {
		return fmt.Errorf("invalid source %q", src)
	}
	si, err := os.Lstat(src)
	if err != nil {
		return err
	}
	if di, err := os.Stat(dstDir); err != nil {
		return err
	} else if !di.IsDir() {
		return fmt.Errorf("destination is not a folder: %s", dstDir)
	}
	realDst, err := filepath.EvalSymlinks(dstDir)
	if err != nil {
		return err
	}
	realParent, err := filepath.EvalSymlinks(filepath.Dir(src))
	if err != nil {
		return err
	}
	if realDst == realParent {
		return fmt.Errorf("%w: %s", ErrSameFolder, dstDir)
	}
	realSrc := filepath.Join(realParent, base)
	if si.IsDir() && (realDst == realSrc || len(realDst) > len(realSrc) && realDst[:len(realSrc)+1] == realSrc+"/") {
		return fmt.Errorf("%w: %s into %s", ErrIntoItself, src, dstDir)
	}
	return nil
}

// MoveInto moves src to dstDir/<base of src>. style: "skip" leaves an existing destination alone, "overwrite"
// replaces files (folders are merged, files that only exist at the destination are kept); anything else fails if the
// destination exists. It tries a rename first (instant, atomic, same filesystem) and only on EXDEV copies, verifies
// and then deletes the source: the source is never removed unless the destination is complete. moved is false when
// something was skipped. On error nothing that was not already moved is lost.
func MoveInto(src, dstDir, style string) (moved bool, err error) {
	if err := CheckTransfer(src, dstDir); err != nil {
		return false, err
	}
	src = filepath.Clean(src)
	return move(src, filepath.Join(dstDir, filepath.Base(src)), style)
}

func move(src, target, style string) (bool, error) {
	si, err := os.Lstat(src)
	if err != nil {
		return false, err
	}
	switch ti, err := os.Lstat(target); {
	case err == nil:
		if style == "skip" {
			return false, nil
		}
		if style != "overwrite" {
			return false, fmt.Errorf("%w: %s", ErrExists, target)
		}
		if si.IsDir() != ti.IsDir() {
			return false, fmt.Errorf("%w (a folder and a file cannot replace each other): %s", ErrExists, target)
		}
		if si.IsDir() {
			return mergeDir(src, target, style)
		}
	case !os.IsNotExist(err):
		return false, err
	}

	err = rename(src, target)
	if err == nil {
		return true, nil
	}
	if !errors.Is(err, syscall.EXDEV) {
		return false, err
	}
	if err := copyThenRemove(src, target); err != nil {
		return false, err
	}
	return true, nil
}

// mergeDir moves every entry of src into the existing folder target, then removes src if it is empty.
func mergeDir(src, target, style string) (bool, error) {
	entries, err := os.ReadDir(src)
	if err != nil {
		return false, err
	}
	all := true
	for _, e := range entries {
		done, err := move(filepath.Join(src, e.Name()), filepath.Join(target, e.Name()), style)
		if err != nil {
			return false, err
		}
		all = all && done
	}
	if !all {
		return false, nil
	}
	if err := os.Remove(src); err != nil {
		return false, err
	}
	return true, nil
}

// copyThenRemove copies src next to target under a temporary name, renames it into place (atomic, replaces a file)
// and only then deletes src.
func copyThenRemove(src, target string) error {
	tmp, err := os.MkdirTemp(filepath.Dir(target), ".casaos-move-*")
	if err != nil {
		return err
	}
	defer os.RemoveAll(tmp) // our own staging folder: partial copy on failure, empty afterwards
	staged := filepath.Join(tmp, filepath.Base(target))
	if err := copyTree(src, staged); err != nil {
		return err
	}
	if err := os.Rename(staged, target); err != nil {
		return err
	}
	if err := os.RemoveAll(src); err != nil {
		return fmt.Errorf("copied to %s but could not remove the source: %w", target, err)
	}
	return nil
}

// copyTree copies a file, symlink (as a link) or folder; any other type is an error. Regular files are synced and
// their size is checked, so a short or failed write is an error here and never after the source is deleted.
func copyTree(src, dst string) error {
	si, err := os.Lstat(src)
	if err != nil {
		return err
	}
	switch m := si.Mode(); {
	case m&os.ModeSymlink != 0:
		l, err := os.Readlink(src)
		if err != nil {
			return err
		}
		return os.Symlink(l, dst)
	case m.IsDir():
		if err := os.Mkdir(dst, 0o700); err != nil {
			return err
		}
		entries, err := os.ReadDir(src)
		if err != nil {
			return err
		}
		for _, e := range entries {
			if err := copyTree(filepath.Join(src, e.Name()), filepath.Join(dst, e.Name())); err != nil {
				return err
			}
		}
		if err := os.Chmod(dst, m); err != nil {
			return err
		}
		return os.Chtimes(dst, si.ModTime(), si.ModTime())
	case m.IsRegular():
		return copyRegular(src, dst, si)
	default:
		return fmt.Errorf("unsupported file type (%s): %s", m.Type(), src)
	}
}

func copyRegular(src, dst string, si os.FileInfo) error {
	in, err := os.Open(src)
	if err != nil {
		return err
	}
	defer in.Close()
	out, err := os.OpenFile(dst, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return err
	}
	n, err := io.Copy(out, in)
	if err == nil {
		err = out.Sync()
	}
	if cerr := out.Close(); err == nil {
		err = cerr
	}
	if err != nil {
		return err
	}
	if fi, err := in.Stat(); err != nil || fi.Size() != n || si.Size() != n {
		return fmt.Errorf("%s changed while it was being copied", src)
	}
	if di, err := os.Stat(dst); err != nil || di.Size() != n {
		return fmt.Errorf("copy of %s is incomplete", src)
	}
	if err := os.Chmod(dst, si.Mode()); err != nil {
		return err
	}
	return os.Chtimes(dst, si.ModTime(), si.ModTime())
}
