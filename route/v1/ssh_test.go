package v1

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"net"
	"net/http"
	"net/http/httptest"
	"os/exec"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/gorilla/websocket"
	"github.com/labstack/echo/v4"
	"golang.org/x/crypto/ssh"
)

// stub sshd that refuses every password; counts connections.
func stubSshd(t *testing.T) (port string, conns *atomic.Int32) {
	t.Helper()
	key, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	signer, err := ssh.NewSignerFromKey(key)
	if err != nil {
		t.Fatal(err)
	}
	cfg := &ssh.ServerConfig{PasswordCallback: func(ssh.ConnMetadata, []byte) (*ssh.Permissions, error) {
		return nil, ssh.ErrNoAuth
	}}
	cfg.AddHostKey(signer)
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { l.Close() })
	conns = new(atomic.Int32)
	go func() {
		for {
			c, err := l.Accept()
			if err != nil {
				return
			}
			conns.Add(1)
			go func() { defer c.Close(); ssh.NewServerConn(c, cfg) }()
		}
	}()
	return strings.Split(l.Addr().String(), ":")[1], conns
}

func dialWsSsh(t *testing.T, query string) *websocket.Conn {
	t.Helper()
	e := echo.New()
	e.GET("/wsssh", WsSsh)
	srv := httptest.NewServer(e)
	t.Cleanup(srv.Close)
	c, _, err := websocket.DefaultDialer.Dial("ws"+strings.TrimPrefix(srv.URL, "http")+"/wsssh?"+query, http.Header{})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { c.Close() })
	return c
}

// read until the server closes; returns the text it sent and the close code.
func drain(t *testing.T, c *websocket.Conn) (text string, code int) {
	t.Helper()
	c.SetReadDeadline(time.Now().Add(5 * time.Second))
	for {
		_, p, err := c.ReadMessage()
		if err != nil {
			if ce, ok := err.(*websocket.CloseError); ok {
				return text, ce.Code
			}
			t.Fatalf("socket not closed by the server (retry loop?): %v after %q", err, text)
		}
		text += string(p)
	}
}

// A failed login used to be retried for ever (no sleep, no exit): sshd was hit in a tight loop and the browser
// received the same error over and over.
func TestWsSshWrongPasswordFailsOnce(t *testing.T) {
	if _, err := exec.LookPath("ssh"); err != nil {
		t.Skip("WsSsh answers before upgrading when ssh is not installed")
	}
	port, conns := stubSshd(t)
	c := dialWsSsh(t, "username=root&password=wrong&port="+port)
	text, code := drain(t, c)
	if !strings.Contains(text, "unable to authenticate") {
		t.Fatalf("no clear failure message: %q", text)
	}
	if code != websocket.ClosePolicyViolation {
		t.Fatalf("close code %d, want %d", code, websocket.ClosePolicyViolation)
	}
	time.Sleep(300 * time.Millisecond)
	if n := conns.Load(); n != 1 {
		t.Fatalf("sshd saw %d connections, want 1", n)
	}
}

func TestWsSshMissingParamsAndRefusedPort(t *testing.T) {
	if _, err := exec.LookPath("ssh"); err != nil {
		t.Skip("WsSsh answers before upgrading when ssh is not installed")
	}
	l, _ := net.Listen("tcp", "127.0.0.1:0")
	closed := strings.Split(l.Addr().String(), ":")[1]
	l.Close()
	for q, want := range map[string]string{
		"username=root&password=&port=22":         "empty",
		"username=root&password=x&port=" + closed: "refused",
		"username=root&password=x&port=notaport":  "port",
	} {
		text, code := drain(t, dialWsSsh(t, q))
		if !strings.Contains(text, want) || code != websocket.ClosePolicyViolation {
			t.Errorf("%s: got %q code %d", q, text, code)
		}
	}
}
