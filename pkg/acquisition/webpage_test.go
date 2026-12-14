package acquisition

import (
	"context"
	"net"
	"testing"
)

func TestWebpageRejectsPrivateNetwork(t *testing.T) {
	for _, address := range []string{"http://127.0.0.1/", "http://169.254.169.254/latest/meta-data", "http://[::1]/", "http://192.168.1.2/", "http://example.com:8080/", "file:///etc/passwd", "http://user:pass@example.com/"} {
		if _, err := ReadWebpage(context.Background(), address); err == nil {
			t.Fatal("unsafe URL accepted", address)
		}
	}
	for _, s := range []string{"100.64.0.1", "198.18.0.1", "::ffff:127.0.0.1", "fc00::1", "0.0.0.0"} {
		if publicIP(net.ParseIP(s)) {
			t.Fatal("nonpublic IP allowed", s)
		}
	}
	if !publicIP(net.ParseIP("8.8.8.8")) {
		t.Fatal("public rejected")
	}
	if validateAddresses([]net.IPAddr{{IP: net.ParseIP("8.8.8.8")}, {IP: net.ParseIP("127.0.0.1")}}) == nil {
		t.Fatal("mixed DNS accepted")
	}
}
