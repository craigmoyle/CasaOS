/*
 * @Author: LinkLeong link@icewhale.com
 * @Date: 2021-12-20 14:15:46
 * @LastEditors: LinkLeong
 * @LastEditTime: 2022-07-04 16:18:23
 * @FilePath: /CasaOS/service/file.go
 * @Description:
 * @Website: https://www.casaos.io
 * Copyright (c) 2022 by icewhale, All Rights Reserved.
 */
package service

import (
	"context"
	"io"
	"path/filepath"
	"sync"
	"time"

	"github.com/IceWhaleTech/CasaOS-Common/utils/logger"
	"github.com/IceWhaleTech/CasaOS/model"
	"github.com/IceWhaleTech/CasaOS/pkg/utils/file"
	"github.com/moby/sys/mountinfo"
	"go.uber.org/zap"
)

var FileQueue sync.Map

var OpStrArr []string

type reader struct {
	ctx context.Context
	r   io.Reader
}

// NewReader wraps an io.Reader to handle context cancellation.
//
// Context state is checked BEFORE every Read.
func NewReader(ctx context.Context, r io.Reader) io.Reader {
	if r, ok := r.(*reader); ok && ctx == r.ctx {
		return r
	}
	return &reader{ctx: ctx, r: r}
}

func (r *reader) Read(p []byte) (n int, err error) {
	select {
	case <-r.ctx.Done():
		return 0, r.ctx.Err()
	default:
		return r.r.Read(p)
	}
}

type writer struct {
	ctx context.Context
	w   io.Writer
}

type copier struct {
	writer
}

func NewWriter(ctx context.Context, w io.Writer) io.Writer {
	if w, ok := w.(*copier); ok && ctx == w.ctx {
		return w
	}
	return &copier{writer{ctx: ctx, w: w}}
}

// Write implements io.Writer, but with context awareness.
func (w *writer) Write(p []byte) (n int, err error) {
	select {
	case <-w.ctx.Done():
		return 0, w.ctx.Err()
	default:
		return w.w.Write(p)
	}
}

func FileOperate(k string) {
	list, ok := FileQueue.Load(k)
	if !ok {
		return
	}

	temp := list.(model.FileOperate)
	if temp.ProcessedSize > 0 {
		return
	}
	for i := 0; i < len(temp.Item); i++ {
		v := temp.Item[i]
		var err error
		switch temp.Type {
		case "move":
			// file.MoveInto never deletes the source before the destination is complete, never replaces an
			// existing destination unless style is "overwrite" and refuses unsafe targets (itself, same folder).
			_, err = file.MoveInto(v.From, temp.To, temp.Style)
		case "copy":
			if err = file.CheckTransfer(v.From, temp.To); err == nil {
				err = file.CopyDir(v.From, temp.To, temp.Style)
			}
		default:
			continue
		}
		if err != nil {
			logger.Error("file operation failed", zap.String("type", temp.Type), zap.String("from", v.From), zap.String("to", temp.To), zap.Error(err))
			temp.Item[i].Error = err.Error()
			if temp.Error == "" {
				temp.Error = v.From + ": " + err.Error()
			}
		}
		temp.Item[i].Finished = true
	}
	// Fresh read-modify-write: the progress loop may have stored its own copy meanwhile (see updateFileQueue).
	updateFileQueue(k, func(o *model.FileOperate) {
		o.Finished = true
		o.Error = temp.Error
	})
}

var fileQueueMu sync.Mutex

// updateFileQueue changes the operation k in place under a lock, on its current value, and does nothing when it was
// removed (cancelled) meanwhile. FileOperate and CheckFileStatus both write the queue entry; storing a copy read earlier
// lost the other one's update (Finished, Error), which left skipped/failed operations in the queue forever.
func updateFileQueue(k string, change func(*model.FileOperate)) {
	fileQueueMu.Lock()
	defer fileQueueMu.Unlock()
	if v, ok := FileQueue.Load(k); ok {
		o := v.(model.FileOperate)
		change(&o)
		FileQueue.Store(k, o)
	}
}

func ExecOpFile() {
	len := len(OpStrArr)
	if len == 0 {
		return
	}
	if len > 1 {
		len = 1
	}
	for i := 0; i < len; i++ {
		go FileOperate(OpStrArr[i])
	}
}

// file move or copy and send notify
func CheckFileStatus() {
	for {
		if len(OpStrArr) == 0 {
			return
		}
		for _, v := range OpStrArr {
			var total int64 = 0
			item, ok := FileQueue.Load(v)
			if !ok {
				continue
			}
			temp := item.(model.FileOperate)
			for i := 0; i < len(temp.Item); i++ {
				if !temp.Item[i].Finished {
					size, err := file.GetFileOrDirSize(temp.To + "/" + filepath.Base(temp.Item[i].From))
					if err != nil {
						continue
					}
					temp.Item[i].ProcessedSize = size
					if size == temp.Item[i].Size {
						temp.Item[i].Finished = true
					}
					total += size
				} else {
					total += temp.Item[i].ProcessedSize
				}
			}
			updateFileQueue(v, func(o *model.FileOperate) { o.ProcessedSize = total })
		}
		time.Sleep(time.Second * 3)
	}
}
func IsMounted(path string) bool {
	mounted, _ := mountinfo.Mounted(path)
	if mounted {
		return true
	}
	connections := MyService.Connections().GetConnectionsList()
	for _, v := range connections {
		if v.MountPoint == path {
			return true
		}
	}
	return false
}
