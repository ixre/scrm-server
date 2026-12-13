package conf

import (
	"os"
	"strings"
)

func Standalone() bool             { return os.Getenv("SCRM_EDITION") == "standalone" }
func StandaloneTenantCode() string { return strings.TrimSpace(os.Getenv("SCRM_TENANT_CODE")) }
