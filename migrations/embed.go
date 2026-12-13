// Package migrations embeds the baseline and subsequent SQL migrations.
package migrations

import (
	"embed"
	"fmt"
	"strings"
)

const Baseline = "0001_init.sql"

//go:embed *.sql
var Files embed.FS

// IndexStatements reuses the baseline's idempotent indexes for model sync.
// An empty group selects all groups. Tests can select just their model subset.
func IndexStatements(group string) ([]string, error) {
	sql, err := Files.ReadFile(Baseline)
	if err != nil {
		return nil, err
	}
	var result []string
	for _, block := range strings.Split(string(sql), "\n-- indexes: ")[1:] {
		name, ddl, _ := strings.Cut(block, "\n")
		if group != "" && group != name {
			continue
		}
		if name == "explicit_model_indexes" {
			result = append(result, "CREATE EXTENSION IF NOT EXISTS btree_gin")
		}
		for _, line := range strings.Split(strings.TrimSpace(ddl), "\n") {
			if !strings.HasPrefix(line, "CREATE INDEX IF NOT EXISTS ") && !strings.HasPrefix(line, "CREATE UNIQUE INDEX IF NOT EXISTS ") {
				return nil, fmt.Errorf("invalid baseline index in %s: %s", name, line)
			}
			result = append(result, line)
		}
	}
	if len(result) == 0 {
		return nil, fmt.Errorf("missing baseline indexes: %q", group)
	}
	return result, nil
}
