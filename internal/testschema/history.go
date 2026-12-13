// Package testschema loads historical upgrade fixtures for integration tests.
// Application binaries use only the current embedded schema.
package testschema

import (
	"archive/tar"
	"bytes"
	"fmt"
	"io"
	"io/fs"
	"os/exec"
	"strings"
	"sync"
	"testing/fstest"
)

const revision = "7c014c940202e2ecdc597c1a04b1637f44bf4c33"

var load = sync.OnceValues(func() (fstest.MapFS, error) {
	root, err := exec.Command("git", "rev-parse", "--show-toplevel").Output()
	if err != nil {
		return nil, fmt.Errorf("historical tests require the scrm-server Git checkout: %w", err)
	}
	data, err := exec.Command("git", "-C", strings.TrimSpace(string(root)), "archive", "--format=tar", revision+":migrations").Output()
	if err != nil {
		return nil, fmt.Errorf("historical tests require scrm-server commit %s: %w", revision, err)
	}
	files := fstest.MapFS{}
	r := tar.NewReader(bytes.NewReader(data))
	for {
		h, err := r.Next()
		if err == io.EOF {
			return files, nil
		}
		if err != nil {
			return nil, err
		}
		if !strings.HasSuffix(h.Name, ".sql") {
			continue
		}
		sql, err := io.ReadAll(r)
		if err != nil {
			return nil, err
		}
		files[h.Name] = &fstest.MapFile{Data: sql}
	}
})

type history struct{}

var Files history

func (history) Open(name string) (fs.File, error) {
	f, err := load()
	if err != nil {
		return nil, err
	}
	return f.Open(name)
}

func (history) ReadFile(name string) ([]byte, error) {
	f, err := load()
	if err != nil {
		return nil, err
	}
	return f.ReadFile(name)
}

func (history) ReadDir(name string) ([]fs.DirEntry, error) {
	f, err := load()
	if err != nil {
		return nil, err
	}
	return f.ReadDir(name)
}
