package main

// THE PROOF of the binary, against the BUILT skein-opns (CGO_ENABLED=0), standing an OpNS host up the way
// deploy/README.md tells an operator: the image assembled from this repository's template image/etc
// (skein's default rows; installs apps/chain, apps/overlay, apps/opns, apps/signer, apps/handles,
// apps/messagebox) and the six apps copied in, the handles app's and the messagebox's config written; the
// binary run with -image opns=<image>, following a stand-in chaintracks service (-headers) and
// broadcasting to a stand-in Arcade (-arc, -arc-events), both skein's gohost/testsupport; the host
// instance and the chain instance claimed and the instance `opns` created by go-sdk's BRC-104 client over
// the test's root key (the creator is root: a second claim and another key's registration are refused);
// tm_opns and ls_opns registered with the overlay by the hex bodies deploy/README.md gives.
//
// Then the OpNS base end to end: the mainnet genesis (58b7558e) and the first mint's funding (0be75a1c),
// this repository's fixtures, each proven by a regtest block whose header only the binary's follower
// hands the host; the genesis admitted (output 0); the first mint (935e2a47) submitted unproven, its
// covenant run by the chain's check against its two proven parents, admitted (outputs 0, 1, 2, the mine
// retained) and broadcast; the reads answered through /overlay/lookup (name, mine, the bulk spender);
// the outpoint route GET /opns/output/<outpoint>; the page (a stand-in www) served at the instance's
// root. A stop and a start on the same
// home (no -network), the reads again. After the stop, the home is opened here: the facts counted.
//
// Variables (unset: SKIPPED naming it; set but unusable: FAILED):
//   SKEIN_OVERLAY_DIR: a skein-overlay folder (etc/app.json, bin/overlay.wasm, bin/beef.wasm).
//   SKEIN_SIGNER_DIR: a skein-signer folder (etc/app.json, bin/signer.wasm).
//   SKEIN_MESSAGEBOX_DIR: a skein-messagebox folder with zig-out/dist/messagebox.
//   SKEIN_CHAIN_DIR (optional): a skein-chain folder; unset, skein's committed copy of the chain app.
// This repository must hold zig-out/dist/{opns,handles} (zig build dist): else FAILED naming the command.

import (
	"bytes"
	"context"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	authhttp "github.com/bsv-blockchain/go-sdk/auth/clients/authhttp"
	ec "github.com/bsv-blockchain/go-sdk/primitives/ec"
	"github.com/bsv-blockchain/go-sdk/transaction"
	"github.com/bsv-blockchain/go-sdk/wallet"

	"github.com/shruggr/skein/gohost/dagcbor"
	"github.com/shruggr/skein/gohost/host"
	"github.com/shruggr/skein/gohost/kernelwasm"
	"github.com/shruggr/skein/gohost/store"
	"github.com/shruggr/skein/gohost/testsupport/apptest"
	"github.com/shruggr/skein/gohost/testsupport/arctest"
	"github.com/shruggr/skein/gohost/testsupport/chaintest"
	"github.com/shruggr/skein/gohost/testsupport/fixture"
)

// The handles: the instance the operator creates, and the two the host makes at a new home's first start.
const (
	instance      = "opns"
	hostInstance  = host.DefaultHostInstance
	chainInstance = "chain"
)

// The registrations' bodies as deploy/README.md gives them (dag-cbor hex): {topic: tm_opns, program:
// opns.topic} and {service: ls_opns, program: opns.lookup}.
const (
	registerHex       = "a265746f70696367746d5f6f706e736770726f6772616d6a6f706e732e746f706963"
	registerLookupHex = "a26770726f6772616d6b6f706e732e6c6f6f6b75706773657276696365676c735f6f706e73"
)

// The mainnet fixtures: the genesis, the first mint's funding, the first mint (root → s).
const (
	genesisTxid = "58b7558ea379f24266c7e2f5fe321992ad9a724fd7a87423ba412677179ccb25"
	fundingTxid = "0be75a1ccf2ac13375bc0fdbb0512dd2c283c9996ea74cb905fac4e6d03b8b1b"
	mintTxid    = "935e2a477bda8709874c548fda2d504d490891ccfa5f8443705a8b6a3f403fda"
)

// claimBody: the kernel claim's body, dag-cbor {} (hex a0).
var claimBody = dagcbor.MustEncode(map[string]any{})

// repoRoot: this repository (image/, zig-out/dist/opns, src/fixtures/opns).
func repoRoot(t *testing.T) string {
	t.Helper()
	r, err := filepath.Abs(filepath.Join("..", "..", ".."))
	if err != nil {
		t.Fatal(err)
	}
	return r
}

// fixtureTx: a mainnet transaction of this repository's src/fixtures/opns.
func fixtureTx(t *testing.T, txid string) *transaction.Transaction {
	t.Helper()
	return fixtureIn(t, "opns", txid)
}

// fixtureIn: a transaction of this repository's src/fixtures/<folder>.
func fixtureIn(t *testing.T, folder, txid string) *transaction.Transaction {
	t.Helper()
	b, err := os.ReadFile(filepath.Join(repoRoot(t), "src", "fixtures", folder, txid+".hex"))
	if err != nil {
		t.Fatal(err)
	}
	tx, err := transaction.NewTransactionFromHex(strings.TrimSpace(string(b)))
	if err != nil {
		t.Fatalf("the fixture %s: %v", txid, err)
	}
	return tx
}

// The configuration step 3 of deploy/README.md writes into the image's copies: the site's domain, and
// the fact the messagebox reads a hosted key from.
const (
	domain = "x.test"
	hosted = "handles/key"
)

// assembleImage: the image folder img as deploy/README.md tells an operator to assemble it: a copy of
// the template image/ (etc/routes.json, etc/apps.json), each app's etc/ and bin/ as apps/<app>, the two
// configurations written into the copies, and the page in apps/opns/www (here a stand-in, standInPage, for
// 1sat-name's built frontend); real files only (the boot refuses symbolic links).
func assembleImage(t *testing.T, img string, apps map[string]string) {
	t.Helper()
	if err := os.CopyFS(img, os.DirFS(filepath.Join(repoRoot(t), "image"))); err != nil {
		t.Fatal(err)
	}
	for name, from := range apps {
		for _, d := range []string{"etc", "bin"} {
			if err := os.CopyFS(filepath.Join(img, "apps", name, d), os.DirFS(filepath.Join(from, d))); err != nil {
				t.Fatal(err)
			}
		}
	}
	configure(t, filepath.Join(img, "apps", "handles"), "handles", map[string]any{"domain": domain, "name": "X"})
	configure(t, filepath.Join(img, "apps", "messagebox"), "messagebox", map[string]any{"hosted": hosted})
	for name, body := range standInPage {
		f := filepath.Join(img, "apps", "opns", "www", filepath.FromSlash(name))
		if err := os.MkdirAll(filepath.Dir(f), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(f, []byte(body), 0o644); err != nil {
			t.Fatal(err)
		}
	}
}

// configure: members set in config.<key> of an app copy's etc/app.json (the README's jq lines).
func configure(t *testing.T, app, key string, set map[string]any) {
	t.Helper()
	f := filepath.Join(app, "etc", "app.json")
	b, err := os.ReadFile(f)
	if err != nil {
		t.Fatal(err)
	}
	var m map[string]any
	if err := json.Unmarshal(b, &m); err != nil {
		t.Fatal(err)
	}
	c, _ := m["config"].(map[string]any)
	section, _ := c[key].(map[string]any)
	if section == nil {
		t.Fatalf("%s: no config.%s", f, key)
	}
	for k, v := range set {
		section[k] = v
	}
	if b, err = json.MarshalIndent(m, "", "  "); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(f, b, 0o644); err != nil {
		t.Fatal(err)
	}
}

// standInPage: the stand-in for the built page in apps/opns/www (path under www → bytes).
var standInPage = map[string]string{
	"index.html":    `<!doctype html><title>1sat.name</title><script type="module" src="./assets/a.js"></script>`,
	"assets/a.js":   `console.log("1sat.name")`,
	"manifest.json": `{"name":"1Sat.name","metanet":{"groupPermissions":{"description":"the page's"}}}`,
}

// distOf: this repository's zig-out/dist/<app> — or FAIL naming the command.
func distOf(t *testing.T, app string, want ...string) string {
	t.Helper()
	dist := filepath.Join(repoRoot(t), "zig-out", "dist", app)
	for _, f := range append([]string{"etc/app.json"}, want...) {
		if _, err := os.Stat(filepath.Join(dist, f)); err != nil {
			t.Fatalf("no %s in %s: run `zig build dist` there: %v", f, dist, err)
		}
	}
	return dist
}

// sixApps: the image's apps by name, each an install folder — or skip / fail (the header's variables).
func sixApps(t *testing.T) map[string]string {
	t.Helper()
	overlay, signer := apptest.Overlay(t), apptest.Signer(t)
	mb := os.Getenv("SKEIN_MESSAGEBOX_DIR")
	if mb == "" {
		t.Skip("SKEIN_MESSAGEBOX_DIR is not set: set it to a skein-messagebox folder with zig-out/dist/messagebox to run this test")
	}
	mb = filepath.Join(mb, "zig-out", "dist", "messagebox")
	if _, err := os.Stat(filepath.Join(mb, "bin", "messagebox.wasm")); err != nil {
		t.Fatalf("SKEIN_MESSAGEBOX_DIR: run `zig build dist` there: %v", err)
	}
	return map[string]string{
		"chain": fixture.Chain(), "overlay": overlay, "signer": signer, "messagebox": mb,
		"opns":    distOf(t, "opns", "bin/topic.wasm", "bin/lookup.wasm", "bin/page.wasm", "bin/profile.wasm"),
		"handles": distOf(t, "handles", "bin/handles.wasm", "bin/key.wasm"),
	}
}

// opnsHost: a host stood up as deploy/README.md says, running.
type opnsHost struct {
	*proc
	bin, home, addr string
	runArgs         []string // without -network: a later start's
	arc             *arctest.Arcade
	root            *ec.PrivateKey
}

// restart: a stop and a start on the same home (its chain names the network).
func (o *opnsHost) restart(t *testing.T) {
	t.Helper()
	o.stop(t)
	o.proc = start(t, o.bin, o.runArgs...)
	o.listening(t, o.addr)
}

// standUp: the binary built and run with the assembled image in the operator's order (deploy/README.md):
// the first start (naming the network), the claims of the host instance and the chain instance, the
// create, the two registrations. blocks: the transactions the chain proves, one regtest block each.
func standUp(t *testing.T, blocks ...*transaction.Transaction) *opnsHost {
	t.Helper()
	apps := sixApps(t)
	dir := t.TempDir()
	bin := filepath.Join(dir, "skein-opns")
	build := exec.Command("go", "build", "-o", bin, ".")
	build.Env = append(os.Environ(), "CGO_ENABLED=0")
	if out, err := build.CombinedOutput(); err != nil {
		t.Fatalf("go build: %v\n%s", err, out)
	}
	if out, err := exec.Command(bin, "version").Output(); err != nil || !strings.HasPrefix(string(out), "skein-opns ") ||
		!strings.Contains(string(out), kernelwasm.SHA256()) || !strings.Contains(string(out), "wazero") {
		t.Fatalf("version: %v %s", err, out)
	}

	// The chain the follower reads.
	c := chaintest.New(t)
	tracks := chaintest.NewTracks(t)
	for i, tx := range blocks {
		tracks.Put(uint32(i+1), c.Mine(tx))
	}
	arc := arctest.New(t)

	img := filepath.Join(dir, "image")
	assembleImage(t, img, apps)

	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	addr := ln.Addr().String()
	ln.Close()
	o := &opnsHost{bin: bin, home: filepath.Join(dir, "home"), addr: addr, arc: arc, root: newKey(t)}
	o.runArgs = []string{"run", "-home", o.home, "-listen", addr, "-headers", tracks.URL(),
		"-arc", arc.API.URL, "-arc-events", arc.Events.URL, "-image", "opns=" + img}

	p := start(t, bin, append(o.runArgs, "-network", "regtest")...)
	o.proc = p
	p.listening(t, addr)
	p.headersAt(t, len(blocks))
	rc := goClient(o.root, addr)
	for _, h := range []string{hostInstance, chainInstance} {
		if st, body := signed(t, rc, addr, "POST", h, "/kernel/claim", "application/octet-stream", claimBody); st != 200 {
			t.Fatalf("the claim of %s: %d %s\n%s", h, st, body, p.logs())
		}
	}
	if st, body := signed(t, rc, addr, "POST", hostInstance, "/host/create", "application/json", []byte(fmt.Sprintf(`{"handle":%q,"image":"opns"}`, instance))); st != 200 || !strings.Contains(body, `"running"`) {
		t.Fatalf("create: %d %s\n%s", st, body, p.logs())
	}
	madeOrFail(t, addr, p)
	creatorIsRoot(t, addr)

	for i, want := range []string{registerHex, registerLookupHex} {
		if got := hex.EncodeToString(dagcbor.MustEncode(apptest.OpnsRegistrations[i].Body)); got != want {
			t.Fatalf("the README's body of %s: %s, the encoder's %s", apptest.OpnsRegistrations[i].Path, want, got)
		}
		b, _ := hex.DecodeString(want)
		if st, body := signed(t, rc, addr, "POST", instance, apptest.OpnsRegistrations[i].Path, "application/octet-stream", b); st != 200 {
			t.Fatalf("%s: %d %x\n%s", apptest.OpnsRegistrations[i].Path, st, body, p.logs())
		}
	}
	return o
}

func TestBinaryOpNS(t *testing.T) {
	// The genesis and the funding, each in a regtest block of its own.
	g, f, m := fixtureTx(t, genesisTxid), fixtureTx(t, fundingTxid), fixtureTx(t, mintTxid)
	p := standUp(t, g, f)
	addr, home, arc := p.addr, p.home, p.arc

	// The genesis, proven; the first mint, unproven, its parents proven: the chain runs its covenant.
	if st, body := submit(t, addr, chaintest.BEEF(t, g)); st != 200 || body != `{"tm_opns":{"outputsToAdmit":[0],"coinsToRetain":[],"coinsRemoved":[]}}` {
		t.Fatalf("the genesis: %d %s\n%s", st, body, p.logs())
	}
	m.Inputs[0].SourceTransaction = g
	m.Inputs[1].SourceTransaction = f
	if st, body := submit(t, addr, chaintest.BEEF(t, m)); st != 200 || body != `{"tm_opns":{"outputsToAdmit":[0,1,2],"coinsToRetain":[0],"coinsRemoved":[]}}` {
		t.Fatalf("the mint: %d %s\n%s", st, body, p.logs())
	}
	for end := time.Now().Add(30 * time.Second); len(arc.PostsOf(mintTxid)) == 0; time.Sleep(50 * time.Millisecond) {
		if time.Now().After(end) {
			t.Fatalf("the mint was not broadcast within 30 s\n%s", p.logs())
		}
	}
	if n := len(arc.PostsOf(genesisTxid)); n != 0 {
		t.Fatalf("the proven genesis was broadcast %d times", n)
	}

	// A lookup's BEEF is built from what the instance holds: the parents' proofs come after the
	// submit, by the chain's proof messages.
	for end := time.Now().Add(30 * time.Second); !lookupAnswers(t, addr); time.Sleep(50 * time.Millisecond) {
		if time.Now().After(end) {
			t.Fatalf("the lookup did not answer within 30 s\n%s", p.logs())
		}
	}
	reads(t, addr)
	p.restart(t)
	reads(t, addr)
	p.stop(t)

	// The home: the lookup's facts (the root mine twice: the genesis's output 0, then the mint's) and the
	// registrations.
	countFacts(t, home, mintTxid, []factCount{
		{"opns/name/s", 1}, {"opns/mine/s", 1}, {"opns/mine", 2},
		{"overlay/topic/registered/tm_opns", 1}, {"overlay/lookup/registered/ls_opns", 1},
	})
}

// submit: POST beef to the instance's /overlay/submit naming tm_opns (unsigned): the status and the
// STEAK.
func submit(t *testing.T, addr string, beef []byte) (int, string) {
	t.Helper()
	req, err := http.NewRequest("POST", "http://"+addr+"/@"+instance+"/overlay/submit", bytes.NewReader(beef))
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("content-type", "application/octet-stream")
	req.Header.Set("x-topics", "tm_opns")
	return do(t, req)
}

// reads: the page at the instance's root (the image's row, opns.page.get over apps/opns/www): the index,
// an asset, a missing file 404; the topic listed; the reads through /overlay/lookup (BRC-24): the name
// s at the mint's output 2; an unminted name's mine (sx: the mine s, output 1, context "s"; b: the root,
// output 0, context empty); the minted name's own output for a mine read; the spender of the name's
// origin and the listings (none: unspent and unlisted here). The outpoint route (the app's row /opns/output/, opns.page.output, which
// wins over the root row): the origin answers {name, origin}; the mint's output 0 (a mine) 404.
func reads(t *testing.T, addr string) {
	t.Helper()
	for _, p := range []struct{ path, typ, body string }{
		{"/", "text/html", standInPage["index.html"]},
		{"/assets/a.js", "text/javascript", standInPage["assets/a.js"]},
	} {
		resp, err := http.Get("http://" + addr + "/@" + instance + p.path)
		if err != nil {
			t.Fatal(err)
		}
		b, _ := io.ReadAll(resp.Body)
		resp.Body.Close()
		if resp.StatusCode != 200 || !strings.HasPrefix(resp.Header.Get("content-type"), p.typ) || string(b) != p.body {
			t.Fatalf("the page %s: %d %q %s", p.path, resp.StatusCode, resp.Header.Get("content-type"), b)
		}
	}
	missing, _ := http.NewRequest("GET", "http://"+addr+"/@"+instance+"/missing", nil)
	if st, body := do(t, missing); st != 404 {
		t.Fatalf("the page /missing: %d %s", st, body)
	}
	req, _ := http.NewRequest("GET", "http://"+addr+"/@"+instance+"/overlay/listTopicManagers", nil)
	if st, body := do(t, req); st != 200 || !strings.Contains(body, "tm_opns") {
		t.Fatalf("listTopicManagers: %d %s", st, body)
	}
	for _, q := range []struct{ query, want string }{
		{`{"type":"name","name":"s"}`, `"outputIndex":2`},
		{`{"type":"mine","name":"sx"}`, `"outputIndex":1,"context":[115]`},
		{`{"type":"mine","name":"s"}`, `"outputIndex":2`},
		{`{"type":"mine","name":"b"}`, `"outputIndex":0,"context":[]`},
	} {
		req, _ := http.NewRequest("POST", "http://"+addr+"/@"+instance+"/overlay/lookup", strings.NewReader(`{"service":"ls_opns","query":`+q.query+`}`))
		req.Header.Set("content-type", "application/json")
		if st, body := do(t, req); st != 200 || !strings.Contains(body, `"type":"output-list"`) || !strings.Contains(body, q.want) {
			t.Fatalf("lookup %s: %d %s", q.query, st, body)
		}
	}
	for _, q := range []string{`{"type":"spender","outpoints":["` + mintTxid + `.2"]}`, `{"type":"listed","limit":20}`} {
		req, _ := http.NewRequest("POST", "http://"+addr+"/@"+instance+"/overlay/lookup", strings.NewReader(`{"service":"ls_opns","query":`+q+`}`))
		req.Header.Set("content-type", "application/json")
		if st, body := do(t, req); st != 200 || body != `{"type":"output-list","outputs":[]}` {
			t.Fatalf("lookup %s: %d %s", q, st, body)
		}
	}
	for _, o := range []struct {
		vout   int
		status int
		body   string
	}{
		{2, 200, `{"name":"s","origin":"` + mintTxid + `.2"}`},
		{0, 404, `{"status":"error","message":"no name at ` + mintTxid + `.0"}`},
	} {
		resp, err := http.Get(fmt.Sprintf("http://%s/@%s/opns/output/%s.%d", addr, instance, mintTxid, o.vout))
		if err != nil {
			t.Fatal(err)
		}
		b, _ := io.ReadAll(resp.Body)
		resp.Body.Close()
		if resp.StatusCode != o.status || resp.Header.Get("content-type") != "application/json" || string(b) != o.body {
			t.Fatalf("GET /opns/output/%s.%d: %d %q %s", mintTxid, o.vout, resp.StatusCode, resp.Header.Get("content-type"), b)
		}
	}
}

// lookupAnswers: the name s's lookup answers 200 (its BEEF can be built).
func lookupAnswers(t *testing.T, addr string) bool {
	t.Helper()
	req, _ := http.NewRequest("POST", "http://"+addr+"/@"+instance+"/overlay/lookup", strings.NewReader(`{"service":"ls_opns","query":{"type":"name","name":"s"}}`))
	req.Header.Set("content-type", "application/json")
	st, _ := do(t, req)
	return st == 200
}

func do(t *testing.T, req *http.Request) (int, string) {
	t.Helper()
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	b, _ := io.ReadAll(resp.Body)
	return resp.StatusCode, string(b)
}

// madeOrFail: the instance made, waited for until its card answers.
func madeOrFail(t *testing.T, addr string, p *proc) {
	t.Helper()
	for end := time.Now().Add(30 * time.Second); ; time.Sleep(20 * time.Millisecond) {
		resp, err := http.Get("http://" + addr + "/@" + instance + "/.well-known/skein")
		if err == nil {
			resp.Body.Close()
			if resp.StatusCode == 200 {
				return
			}
		}
		if time.Now().After(end) {
			t.Fatalf("%s not made within 30 s\n%s", instance, p.logs())
		}
	}
}

// creatorIsRoot: after the claims and the create by root — another key's claim of the host instance
// and of the chain instance finds no claim row (plain 404: the claim removed its own row), and another
// key's registration at `opns` is refused by the role (plain 403): the image grants no root, the creator
// is root only by the create.
func creatorIsRoot(t *testing.T, addr string) {
	t.Helper()
	oc := goClient(newKey(t), addr)
	for _, h := range []string{hostInstance, chainInstance} {
		if st, body, plain := plainAnswer(t, oc, addr, "POST", h, "/kernel/claim", "application/octet-stream", claimBody); !plain || st != 404 || !strings.Contains(body, "ERR_NOT_FOUND") {
			t.Fatalf("a second claim of %s: %d %s (plain %v)", h, st, body, plain)
		}
	}
	b, _ := hex.DecodeString(registerHex)
	if st, body, plain := plainAnswer(t, oc, addr, "POST", instance, "/overlay/register", "application/octet-stream", b); !plain || st != 403 {
		t.Fatalf("another key's registration: %d %s (plain %v)", st, body, plain)
	}
}

type factCount struct {
	name string
	want int
}

// countFacts: the instance's facts in the home (its host stopped): each name's versions as wanted, and
// opns/name/s's content the mint's output 2 ({txid: 32 bytes, internal order; vout}).
func countFacts(t *testing.T, home, mint string, cs []factCount) {
	t.Helper()
	h, err := host.Start(context.Background(), host.Config{Home: home, Log: slog.New(slog.NewTextHandler(io.Discard, nil))})
	if err != nil {
		t.Fatal(err)
	}
	defer func() {
		sctx, scancel := context.WithTimeout(context.Background(), 30*time.Second)
		defer scancel()
		if err := h.Stop(sctx); err != nil {
			t.Errorf("stop: %v", err)
		}
	}()
	if err := h.Pool().View(context.Background(), instance, func(v store.View) error {
		for _, c := range cs {
			vs, err := versionsOf(v, c.name)
			if err != nil {
				return err
			}
			if len(vs) != c.want {
				t.Errorf("%s: %d versions, want %d", c.name, len(vs), c.want)
			}
		}
		f, ok, err := store.Latest(v, "opns/name/s")
		if err != nil || !ok {
			return fmt.Errorf("opns/name/s: %v %v", ok, err)
		}
		b, ok, err := v.Get(f.Record.Bytes())
		if err != nil || !ok {
			return fmt.Errorf("opns/name/s's record: %v %v", ok, err)
		}
		rec, err := dagcbor.Map(b)
		if err != nil {
			return err
		}
		want, _ := hex.DecodeString(mint)
		for i, j := 0, len(want)-1; i < j; i, j = i+1, j-1 {
			want[i], want[j] = want[j], want[i]
		}
		if got, _ := rec["txid"].([]byte); len(rec) != 2 || !bytes.Equal(got, want) || fmt.Sprint(rec["vout"]) != "2" {
			t.Errorf("opns/name/s: %v", rec)
		}
		return nil
	}); err != nil {
		t.Fatal(err)
	}
}

// versionsOf: every version of the one fact name, oldest first.
func versionsOf(v store.View, name string) ([]store.FactAt, error) {
	all, err := store.Under(v, name)
	if err != nil {
		return nil, err
	}
	var out []store.FactAt
	for _, f := range all {
		if f.Name == name {
			out = append(out, f)
		}
	}
	return out, nil
}

func newKey(t *testing.T) *ec.PrivateKey {
	t.Helper()
	k, err := ec.NewPrivateKey()
	if err != nil {
		t.Fatal(err)
	}
	return k
}

// goClient: go-sdk's BRC-104 client (authhttp over a ProtoWallet of key) whose every connection goes to
// addr, so a URL may name an instance by its host name (http://<handle>.localhost:<port>: the client
// shakes hands at the URL's origin). As 1sat-accounts' server test goClient.
func goClient(key *ec.PrivateKey, addr string) *authhttp.AuthFetch {
	w, _ := wallet.NewCompletedProtoWallet(key)
	tr := &http.Transport{DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, "tcp", addr)
	}}
	return authhttp.New(w, authhttp.WithHttpClientTransport(tr), authhttp.WithoutLogging())
}

// signed: a signed request by af (a POST carries body, of content type ctype) to path at the instance
// handle of the binary at addr, by its host name; the status and the body.
func signed(t *testing.T, af *authhttp.AuthFetch, addr, method, handle, path, ctype string, body []byte) (int, string) {
	t.Helper()
	_, port, _ := net.SplitHostPort(addr)
	o := &authhttp.SimplifiedFetchRequestOptions{Method: method}
	if body != nil {
		o.Headers, o.Body = map[string]string{"content-type": ctype}, body
	}
	resp, err := af.Fetch(context.Background(), "http://"+handle+".localhost:"+port+path, o)
	if err != nil {
		t.Fatalf("%s %s %s: %v", method, handle, path, err)
	}
	defer resp.Body.Close()
	b, _ := io.ReadAll(resp.Body)
	return resp.StatusCode, string(b)
}

// plainAnswer: a request whose answer comes back PLAIN (a refusal before any handler, a path with no
// row), which go-sdk's client does not accept as an answer: its status and body, read from the client's
// error ("… (status <n>): <body>"); ok false when it was answered signed or failed otherwise.
var plainForm = regexp.MustCompile(`\(status (\d+)\): (.*)$`)

func plainAnswer(t *testing.T, af *authhttp.AuthFetch, addr, method, handle, path, ctype string, body []byte) (int, string, bool) {
	t.Helper()
	_, port, _ := net.SplitHostPort(addr)
	o := &authhttp.SimplifiedFetchRequestOptions{Method: method}
	if body != nil {
		o.Headers, o.Body = map[string]string{"content-type": ctype}, body
	}
	resp, err := af.Fetch(context.Background(), "http://"+handle+".localhost:"+port+path, o)
	if err == nil {
		b, _ := io.ReadAll(resp.Body)
		resp.Body.Close()
		t.Logf("%s %s %s answered signed: %d %s", method, handle, path, resp.StatusCode, b)
		return 0, "", false
	}
	m := plainForm.FindStringSubmatch(err.Error())
	if m == nil {
		t.Logf("%s %s %s: %v", method, handle, path, err)
		return 0, "", false
	}
	st, _ := strconv.Atoi(m[1])
	return st, m[2], true
}

// proc: a started binary, its output kept.
type proc struct {
	cmd  *exec.Cmd
	mu   sync.Mutex
	log  strings.Builder
	done chan error
}

func (p *proc) Write(b []byte) (int, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.log.Write(b)
}

func (p *proc) logs() string {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.log.String()
}

func start(t *testing.T, bin string, args ...string) *proc {
	t.Helper()
	p := &proc{cmd: exec.Command(bin, args...), done: make(chan error, 1)}
	p.cmd.Stdout, p.cmd.Stderr = p, p
	if err := p.cmd.Start(); err != nil {
		t.Fatal(err)
	}
	go func() { p.done <- p.cmd.Wait() }()
	t.Cleanup(func() {
		if p.cmd.ProcessState == nil {
			p.cmd.Process.Kill()
			<-p.done
		}
	})
	return p
}

// listening: wait until addr takes connections.
func (p *proc) listening(t *testing.T, addr string) {
	t.Helper()
	for deadline := time.Now().Add(60 * time.Second); ; time.Sleep(50 * time.Millisecond) {
		if c, err := net.Dial("tcp", addr); err == nil {
			c.Close()
			return
		}
		select {
		case err := <-p.done:
			p.done <- err
			t.Fatalf("the binary exited before it listened: %v\n%s", err, p.logs())
		default:
		}
		if time.Now().After(deadline) {
			t.Fatalf("the binary did not listen\n%s", p.logs())
		}
	}
}

// headersAt: wait until the binary's header follower logs a fill reaching height (its log line
// `headers: filled … tip=<height>`: the binary shows its catch-up only in its log).
func (p *proc) headersAt(t *testing.T, height int) {
	t.Helper()
	want := fmt.Sprintf(`msg="headers: filled" tip=%d `, height)
	for deadline := time.Now().Add(60 * time.Second); !strings.Contains(p.logs(), want); time.Sleep(50 * time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatalf("the follower did not reach height %d\n%s", height, p.logs())
		}
	}
}

// stop: SIGTERM, then the exit code (0 wanted).
func (p *proc) stop(t *testing.T) {
	t.Helper()
	p.cmd.Process.Signal(syscall.SIGTERM)
	select {
	case err := <-p.done:
		code := 0
		if ee, ok := err.(*exec.ExitError); ok {
			code = ee.ExitCode()
		} else if err != nil {
			t.Fatal(err)
		}
		if code != 0 {
			t.Fatalf("exit %d\n%s", code, p.logs())
		}
	case <-time.After(30 * time.Second):
		t.Fatalf("the binary did not stop\n%s", p.logs())
	}
}
