package main

// The home the binary is started on: a new one with no image named, and one made the old way (by skein's
// stock host: a `host` instance, and `opns` created through it).

import (
	"context"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/shruggr/skein/gohost/host"
	"github.com/shruggr/skein/gohost/store"
	"github.com/shruggr/skein/gohost/store/pebble"
)

// noImage: a run on home with no image named ends at once with the usage error naming the flag.
func noImage(t *testing.T, home string) {
	t.Helper()
	var out, errs strings.Builder
	if code := cli([]string{"run", "-home", home, "-network", "regtest", "-listen", "127.0.0.1:0"}, &out, &errs); code != 2 ||
		!strings.Contains(errs.String(), "-image opns=<folder>") {
		t.Fatalf("a run with no image: exit %d\n%s", code, errs.String())
	}
}

func TestNewHomeNeedsTheImage(t *testing.T) {
	home := filepath.Join(t.TempDir(), "home")
	noImage(t, home)
	if _, err := os.Stat(home); !os.IsNotExist(err) {
		t.Fatalf("the refused start made the home: %v", err)
	}
	// A home whose store holds no names instance (here: only the stock host's own) is as new.
	h, err := host.Start(context.Background(), host.Config{Home: home, Network: "regtest", Log: slog.New(slog.NewTextHandler(io.Discard, nil))})
	if err != nil {
		t.Fatal(err)
	}
	stopIt(t, h)
	noImage(t, home)
}

func stopIt(t *testing.T, h *host.Host) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	if err := h.Stop(ctx); err != nil {
		t.Fatalf("stop: %v", err)
	}
}

func status(t *testing.T, addr, handle string) (int, string) {
	t.Helper()
	req, _ := http.NewRequest("GET", "http://"+addr+"/@"+handle+"/.well-known/skein", nil)
	return do(t, req)
}

// setKeys: every key of the instance handle's set in the home (its host stopped).
func setKeys(t *testing.T, home, handle string) string {
	t.Helper()
	st, err := pebble.Open(filepath.Join(home, host.StoreDir), pebble.Options{})
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	v, err := st.View(handle)
	if err != nil {
		t.Fatal(err)
	}
	defer v.Close()
	if made, err := store.Made(v); err != nil || !made {
		t.Fatalf("%s is not in the store: %v", handle, err)
	}
	kvs, err := v.Keys([]byte{0}, []byte{0xff}, 0, false)
	if err != nil {
		t.Fatal(err)
	}
	return fmt.Sprintf("%q", kvs)
}

// TestOldHome: a home made the old way starts under the new start line, with the image named and without:
// opns answers as it did, its root is still root and it cannot be claimed; host is not served, its data
// unchanged.
func TestOldHome(t *testing.T) {
	apps := sixApps(t)
	dir := t.TempDir()
	const origin = "http://{handle}.x.test"
	img, home, root := filepath.Join(dir, "image"), filepath.Join(dir, "home"), newKey(t)
	assembleImage(t, img, apps)

	h, err := host.Start(context.Background(), host.Config{Home: home, Network: "regtest", Listen: "127.0.0.1:0", InstanceOrigin: origin,
		Images: map[string]string{instance: img}, Log: slog.New(slog.NewTextHandler(io.Discard, nil))})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { h.Stop(context.Background()) }) // safe a second time
	old, rc := h.Addr().String(), goClient(root, h.Addr().String())
	if st, body := signed(t, rc, old, "POST", host.DefaultHostInstance, "/kernel/claim", "application/octet-stream", claimBody); st != 200 {
		t.Fatalf("the claim of host: %d %s", st, body)
	}
	if st, body := signed(t, rc, old, "POST", host.DefaultHostInstance, "/host/create", "application/json", []byte(`{"handle":"opns","image":"opns"}`)); st != 200 {
		t.Fatalf("the create: %d %s", st, body)
	}
	var card string
	for end := time.Now().Add(30 * time.Second); ; time.Sleep(20 * time.Millisecond) {
		st, body := status(t, old, instance)
		if st == 200 {
			card = body
			break
		}
		if time.Now().After(end) {
			t.Fatalf("opns not made within 30 s: %d %s", st, body)
		}
	}
	if st, _ := status(t, old, host.DefaultHostInstance); st != 200 {
		t.Fatalf("host under the stock host: %d", st)
	}
	stopIt(t, h)
	before := setKeys(t, home, host.DefaultHostInstance)

	addr := freeAddr(t)
	o := &opnsHost{bin: buildBinary(t, dir), home: home, addr: addr, root: root}
	o.runArgs = []string{"run", "-home", home, "-listen", addr, "-instance-origin", origin}
	o.proc = start(t, o.bin, append(o.runArgs, "-network", "regtest", "-image", "opns="+img)...)
	o.listening(t, addr)
	check := func() {
		t.Helper()
		if st, body := status(t, addr, instance); st != 200 || body != card {
			t.Fatalf("the card of opns: %d %s, was %s\n%s", st, body, card, o.logs())
		}
		if st, body := status(t, addr, host.DefaultHostInstance); st != 404 {
			t.Fatalf("/@host/ is served: %d %s", st, body)
		}
		claimerIsRoot(t, addr)
	}
	check()
	registerBoth(t, goClient(root, addr), addr, o.logs)
	o.restart(t) // no image named
	check()
	o.stop(t)
	if after := setKeys(t, home, host.DefaultHostInstance); after != before {
		t.Fatal("the host instance's data changed")
	}
}
