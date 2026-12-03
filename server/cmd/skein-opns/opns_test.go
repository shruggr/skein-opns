package main

// THE PROOF of the binary (agent-env plans/opns-overlay/build-real-chain-1.md, 1b), against the BUILT
// skein-opns (CGO_ENABLED=0): one command on a new home makes the chain node from skein-chain's node
// image and the `opns` instance from this repository's image (each copied as deploy/README.md says,
// root granted to the key `skein-opns root-key` prints), follows a chaintracks service, and imports the
// tree from a go-overlay source; the mints then answer through the app's reads. Then: a mint the source
// admits later is taken by the next pass; a stop and a start on the same home; the start refusals (a
// new home with no -network, a home started for another network, an image that keeps the claim row).
//
// The services are stand-ins over httptest, in this file: a chaintracks speaking go-chaintracks' /v2
// paths and a go-overlay node answering requestSyncResponse with go-overlay-services' own gasp types
// and /beef/<txid> with go-sdk Atomic BEEF. The transactions are the app's mainnet fixtures; each is
// put in a regtest block made here (go-sdk headers mined to regtest's target), whose header only the
// binary's follower hands the host. Test code only; nothing here judges a header or a transaction.
//
// Variables (unset: SKIPPED naming it; set but unusable: FAILED):
//   SKEIN_CHAIN_DIR: a skein-chain folder with image/ and zig-out/dist/chain (zig build dist).
//   SKEIN_OPNS_DIR: this repository (image/, zig-out/dist/opns, src/fixtures/opns).

import (
	"bufio"
	"bytes"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"math/big"
	"net/http"
	"net/http/httptest"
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

	"github.com/bsv-blockchain/go-chaintracks/chaintracks"
	"github.com/bsv-blockchain/go-overlay-services/pkg/core/gasp"
	"github.com/bsv-blockchain/go-sdk/block"
	"github.com/bsv-blockchain/go-sdk/chainhash"
	"github.com/bsv-blockchain/go-sdk/transaction"
)

const (
	chainEnv = "SKEIN_CHAIN_DIR"
	opnsEnv  = "SKEIN_OPNS_DIR"
	// the regtest genesis header (height 0)
	regtestGenesis = "0100000000000000000000000000000000000000000000000000000000000000000000003ba3edfd7a7b12b27ac72c3e67768f617fc81bc3888a51323a9fb8aa4b1e5e4adae5494dffff7f2002000000"
)

// dirFrom: the folder env names, holding want (relative); unset → skip, unusable → fail.
func dirFrom(t *testing.T, env string, want ...string) string {
	t.Helper()
	dir := os.Getenv(env)
	if dir == "" {
		t.Skipf("%s is not set", env)
	}
	for _, w := range want {
		if _, err := os.Stat(filepath.Join(dir, w)); err != nil {
			t.Fatalf("%s=%s: %s: %v", env, dir, w, err)
		}
	}
	return dir
}

func tmp(t *testing.T) string {
	t.Helper()
	root := os.Getenv("TMPDIR")
	if root == "" {
		root = "/var/tmp"
	}
	d, err := os.MkdirTemp(root, "skein-opns-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(d) })
	return d
}

// copyDir: every regular file under from into to (no symlinks: the host refuses them in an image).
func copyDir(t *testing.T, from, to string) {
	t.Helper()
	err := filepath.Walk(from, func(p string, info os.FileInfo, err error) error {
		if err != nil {
			return err
		}
		rel, _ := filepath.Rel(from, p)
		dst := filepath.Join(to, rel)
		if info.IsDir() {
			return os.MkdirAll(dst, 0o755)
		}
		b, err := os.ReadFile(p)
		if err != nil {
			return err
		}
		return os.WriteFile(dst, b, 0o644)
	})
	if err != nil {
		t.Fatal(err)
	}
}

// assemble: deploy/README.md's image: the repository's image/etc, the app's dist folder copied in as
// apps/<name> (apps.json naming it), root granted to key ("" → the config as shipped).
func assemble(t *testing.T, imageDir, dist, name, key string) string {
	t.Helper()
	out := filepath.Join(tmp(t), name+"-image")
	copyDir(t, filepath.Join(imageDir, "etc"), filepath.Join(out, "etc"))
	copyDir(t, dist, filepath.Join(out, "apps", name))
	if err := os.WriteFile(filepath.Join(out, "etc", "apps.json"), []byte(`{"install": ["apps/`+name+`"]}`+"\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if key != "" {
		b, _ := json.Marshal(map[string]any{"grants": map[string][]string{"root": {key}}})
		if err := os.WriteFile(filepath.Join(out, "etc", "config.json"), b, 0o644); err != nil {
			t.Fatal(err)
		}
	}
	return out
}

// ------------------------------------------------------------------ the stand-in services

// chain: regtest headers made here (go-sdk), each block holding at most one transaction of ours.
type chain struct {
	mu   sync.Mutex
	raws [][]byte // index = height
}

func newChain() *chain {
	g, _ := hex.DecodeString(regtestGenesis)
	return &chain{raws: [][]byte{g}}
}

var regtestTarget = new(big.Int).Lsh(big.NewInt(0x7fffff), 8*(0x20-3))

// mine: the next block, holding tx at offset 1 (its merkle path set).
func (c *chain) mine(t *testing.T, tx *transaction.Transaction) {
	t.Helper()
	c.mu.Lock()
	defer c.mu.Unlock()
	height := uint32(len(c.raws))
	var first chainhash.Hash
	rand.Read(first[:])
	yes := true
	mp := transaction.NewMerklePath(height, [][]*transaction.PathElement{{{Offset: 0, Hash: &first}, {Offset: 1, Hash: tx.TxID(), Txid: &yes}}})
	root, err := mp.ComputeRoot(tx.TxID())
	if err != nil {
		t.Fatal(err)
	}
	tx.MerklePath = mp
	prev, _ := block.NewHeaderFromBytes(c.raws[height-1])
	h := block.Header{Version: 1, PrevHash: prev.Hash(), MerkleRoot: *root, Timestamp: 1296688602 + 600*height, Bits: 0x207fffff}
	for {
		hash := h.Hash()
		if n, _ := new(big.Int).SetString(hash.String(), 16); n.Cmp(regtestTarget) <= 0 {
			break
		}
		h.Nonce++
	}
	c.raws = append(c.raws, h.Bytes())
}

func (c *chain) tip() *chaintracks.BlockHeader {
	c.mu.Lock()
	defer c.mu.Unlock()
	h, _ := block.NewHeaderFromBytes(c.raws[len(c.raws)-1])
	return &chaintracks.BlockHeader{Header: h, Height: uint32(len(c.raws) - 1), Hash: h.Hash()}
}

// source: a go-overlay node's list for one topic, and each listed transaction's Atomic BEEF.
type source struct {
	mu    sync.Mutex
	list  []*gasp.Output
	beefs map[string][]byte
	score float64
}

func (s *source) add(t *testing.T, tx *transaction.Transaction) {
	t.Helper()
	b, err := tx.AtomicBEEF(false)
	if err != nil {
		t.Fatal(err)
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	s.score += 1
	s.beefs[tx.TxID().String()] = b
	s.list = append(s.list, &gasp.Output{Txid: *tx.TxID(), OutputIndex: 0, Score: s.score})
}

// services: one httptest server: /chaintracks/v2/… and /1sat/{opns/overlay/requestSyncResponse,beef/<txid>}.
func services(t *testing.T, c *chain, s *source) *httptest.Server {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /chaintracks/v2/headers", func(w http.ResponseWriter, r *http.Request) {
		height, _ := strconv.Atoi(r.URL.Query().Get("height"))
		count, _ := strconv.Atoi(r.URL.Query().Get("count"))
		c.mu.Lock()
		var out []byte
		for h := height; h < height+count && h < len(c.raws); h++ {
			out = append(out, c.raws[h]...)
		}
		c.mu.Unlock()
		w.Write(out)
	})
	mux.HandleFunc("GET /chaintracks/v2/tip", func(w http.ResponseWriter, _ *http.Request) { json.NewEncoder(w).Encode(c.tip()) })
	stream := func(w http.ResponseWriter, r *http.Request) { // the tip on connect, then nothing (the follower's interval does the rest)
		w.Header().Set("Content-Type", "text/event-stream")
		if strings.HasSuffix(r.URL.Path, "/tip/stream") {
			b, _ := json.Marshal(c.tip())
			fmt.Fprintf(w, "data: %s\n\n", b)
		}
		w.(http.Flusher).Flush()
		<-r.Context().Done()
	}
	mux.HandleFunc("GET /chaintracks/v2/tip/stream", stream)
	mux.HandleFunc("GET /chaintracks/v2/reorg/stream", stream)
	mux.HandleFunc("POST /1sat/opns/overlay/requestSyncResponse", func(w http.ResponseWriter, r *http.Request) {
		var req gasp.InitialRequest
		if r.Header.Get("X-BSV-Topic") != "tm_opns" || json.NewDecoder(r.Body).Decode(&req) != nil {
			http.Error(w, "bad request", http.StatusBadRequest)
			return
		}
		s.mu.Lock()
		out := []*gasp.Output{}
		for _, o := range s.list {
			if o.Score > req.Since && (req.Limit == 0 || uint32(len(out)) < req.Limit) {
				out = append(out, o)
			}
		}
		s.mu.Unlock()
		json.NewEncoder(w).Encode(&gasp.InitialResponse{UTXOList: out, Since: req.Since})
	})
	mux.HandleFunc("GET /1sat/beef/{txid}", func(w http.ResponseWriter, r *http.Request) {
		s.mu.Lock()
		b, ok := s.beefs[r.PathValue("txid")]
		s.mu.Unlock()
		if !ok {
			http.Error(w, `{"error":"not found"}`, http.StatusNotFound)
			return
		}
		w.Write(b)
	})
	srv := httptest.NewServer(mux)
	t.Cleanup(func() { srv.CloseClientConnections(); srv.Close() })
	return srv
}

// fixtures: the app's mainnet transactions by txid prefix.
func fixtures(t *testing.T, dir string) func(string) *transaction.Transaction {
	t.Helper()
	ents, err := os.ReadDir(filepath.Join(dir, "src", "fixtures", "opns"))
	if err != nil {
		t.Fatal(err)
	}
	byID := map[string]*transaction.Transaction{}
	for _, e := range ents {
		if !strings.HasSuffix(e.Name(), ".hex") {
			continue
		}
		b, _ := os.ReadFile(filepath.Join(dir, "src", "fixtures", "opns", e.Name()))
		tx, err := transaction.NewTransactionFromHex(strings.TrimSpace(string(b)))
		if err != nil {
			t.Fatal(err)
		}
		byID[tx.TxID().String()] = tx
	}
	return func(p string) *transaction.Transaction {
		for id, tx := range byID {
			if strings.HasPrefix(id, p) {
				return tx
			}
		}
		t.Fatalf("no fixture %s", p)
		return nil
	}
}

// ------------------------------------------------------------------ the binary

type proc struct {
	cmd  *exec.Cmd
	mu   sync.Mutex
	log  bytes.Buffer
	addr chan string
	done chan error
}

var listening = regexp.MustCompile(`msg=listening addr=(\S+)`)

func (p *proc) logs() string { p.mu.Lock(); defer p.mu.Unlock(); return p.log.String() }

func start(t *testing.T, bin string, args ...string) *proc {
	t.Helper()
	cmd := exec.Command(bin, args...)
	stderr, err := cmd.StderrPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	p := &proc{cmd: cmd, addr: make(chan string, 1), done: make(chan error, 1)}
	go func() {
		sc := bufio.NewScanner(stderr)
		for sc.Scan() {
			p.mu.Lock()
			p.log.WriteString(sc.Text() + "\n")
			p.mu.Unlock()
			if m := listening.FindStringSubmatch(sc.Text()); m != nil {
				select {
				case p.addr <- m[1]:
				default:
				}
			}
		}
		p.done <- cmd.Wait()
	}()
	t.Cleanup(func() {
		if cmd.ProcessState == nil {
			cmd.Process.Kill()
		}
	})
	return p
}

func (p *proc) listen(t *testing.T) string {
	t.Helper()
	select {
	case a := <-p.addr:
		return a
	case err := <-p.done:
		t.Fatalf("the binary ended: %v\n%s", err, p.logs())
	case <-time.After(2 * time.Minute):
		t.Fatalf("no listening line\n%s", p.logs())
	}
	return ""
}

// stop: SIGTERM; the exit must be 0.
func (p *proc) stop(t *testing.T) {
	t.Helper()
	p.cmd.Process.Signal(syscall.SIGTERM)
	select {
	case err := <-p.done:
		if err != nil {
			t.Fatalf("the stop: %v\n%s", err, p.logs())
		}
	case <-time.After(time.Minute):
		t.Fatalf("no exit after SIGTERM\n%s", p.logs())
	}
}

// exits: the command's exit code and output (it must end within a minute).
func exits(t *testing.T, bin string, args ...string) (int, string) {
	t.Helper()
	cmd := exec.Command(bin, args...)
	out, err := cmd.CombinedOutput()
	if err != nil {
		if ee, ok := err.(*exec.ExitError); ok {
			return ee.ExitCode(), string(out)
		}
		t.Fatal(err)
	}
	return 0, string(out)
}

// eventually: GET url until it answers 200 with body (within d).
func eventually(t *testing.T, url, body string, d time.Duration, p *proc) {
	t.Helper()
	end := time.Now().Add(d)
	var last string
	for time.Now().Before(end) {
		if resp, err := http.Get(url); err == nil {
			b, _ := io.ReadAll(resp.Body)
			resp.Body.Close()
			last = fmt.Sprintf("%d %s", resp.StatusCode, b)
			if resp.StatusCode == 200 && string(b) == body {
				return
			}
		}
		time.Sleep(100 * time.Millisecond)
	}
	t.Fatalf("GET %s: %s, want 200 %s\n%s", url, last, body, p.logs())
}

func TestBinaryOpNS(t *testing.T) {
	chainDir := dirFrom(t, chainEnv, "image/etc/routes.json", "zig-out/dist/chain/bin/chain.wasm")
	opnsDir := dirFrom(t, opnsEnv, "image/etc/routes.json", "zig-out/dist/opns/etc/app.json", "src/fixtures/opns")
	dir := tmp(t)
	bin := filepath.Join(dir, "skein-opns")
	build := exec.Command("go", "build", "-o", bin, ".")
	build.Env = append(os.Environ(), "CGO_ENABLED=0")
	if out, err := build.CombinedOutput(); err != nil {
		t.Fatalf("go build: %v\n%s", err, out)
	}
	home := filepath.Join(dir, "home", "regtest")

	// The key to grant: the home's own (root-key makes the home and its master.key).
	code, out := exits(t, bin, "root-key", "-home", home)
	key := strings.TrimSpace(out)
	if code != 0 || len(key) != 66 {
		t.Fatalf("root-key: %d %s", code, out)
	}
	if code, out2 := exits(t, bin, "root-key", "-home", home); code != 0 || strings.TrimSpace(out2) != key {
		t.Fatalf("root-key again: %d %s", code, out2)
	}
	nodeImage := assemble(t, filepath.Join(chainDir, "image"), filepath.Join(chainDir, "zig-out", "dist", "chain"), "chain", key)
	opnsImage := assemble(t, filepath.Join(opnsDir, "image"), filepath.Join(opnsDir, "zig-out", "dist", "opns"), "opns", key)
	openImage := assemble(t, filepath.Join(opnsDir, "image"), filepath.Join(opnsDir, "zig-out", "dist", "opns"), "opns", "")

	// The chain and the source: the genesis, `s` (935e2a47), `j` (2b00ff12) mined; the list names j
	// before its parent s.
	fx := fixtures(t, opnsDir)
	c, src := newChain(), &source{beefs: map[string][]byte{}}
	g, s, j, sh := fx("58b7558e"), fx("935e2a47"), fx("2b00ff12"), fx("29ad92e0")
	for _, tx := range []*transaction.Transaction{g, s, j} {
		c.mine(t, tx)
	}
	src.add(t, g)
	src.add(t, j)
	src.add(t, s)
	srv := services(t, c, src)

	// Refusals before anything runs: a new home with no -network; an image that keeps the claim row.
	if code, out := exits(t, bin, "run", "-home", filepath.Join(dir, "other"), "-listen", "127.0.0.1:0"); code != 2 || !strings.Contains(out, "-network") {
		t.Fatalf("a new home without -network: %d %s", code, out)
	}
	if code, out := exits(t, bin, "run", "-home", home, "-network", "regtest", "-listen", "127.0.0.1:0", "-image", openImage); code != 2 || !strings.Contains(out, "claim row") {
		t.Fatalf("an image keeping the claim row: %d %s", code, out)
	}

	// ONE COMMAND: the node, the instance, the follower, the import.
	args := []string{"run", "-home", home, "-network", "regtest", "-listen", "127.0.0.1:0", "-kernels", "2",
		"-node-image", nodeImage, "-image", opnsImage, "-headers", srv.URL + "/chaintracks",
		"-import", srv.URL + "/1sat", "-import-every", "200ms"}
	p := start(t, bin, args...)
	base := "http://" + p.listen(t)
	eventually(t, base+"/@opns/opns/origin/s", `{"name":"s","outpoint":"`+s.TxID().String()+`.2"}`, time.Minute, p)
	eventually(t, base+"/@opns/opns/origin/j", `{"name":"j","outpoint":"`+j.TxID().String()+`.2"}`, time.Minute, p)
	// The same read by host name.
	req, _ := http.NewRequest("GET", base+"/opns/origin/s", nil)
	req.Host = "opns.localhost"
	if resp, err := http.DefaultClient.Do(req); err != nil || resp.StatusCode != 200 {
		t.Fatalf("by host name: %v %v", resp, err)
	}

	// A mint the source admits later (`sh`, 29ad92e0, mined in a new block): the next pass takes it.
	c.mine(t, sh)
	src.add(t, sh)
	eventually(t, base+"/@opns/opns/origin/sh", `{"name":"sh","outpoint":"`+sh.TxID().String()+`.2"}`, time.Minute, p)
	p.stop(t)
	if b, err := os.ReadFile(filepath.Join(home, "network")); err != nil || string(b) != "regtest\n" {
		t.Fatalf("the home's network file: %q %v", b, err)
	}
	if b, err := os.ReadFile(filepath.Join(home, "import.opns")); err != nil || strings.TrimSpace(string(b)) != "4" {
		t.Fatalf("the import marker: %q %v", b, err)
	}

	// A start for another network is refused; a start with none uses the home's; the reads stand.
	if code, out := exits(t, bin, "run", "-home", home, "-network", "main", "-listen", "127.0.0.1:0"); code != 1 || !strings.Contains(out, "is for regtest") {
		t.Fatalf("a regtest home started for main: %d %s", code, out)
	}
	p = start(t, bin, "run", "-home", home, "-listen", "127.0.0.1:0", "-kernels", "2", "-headers", srv.URL+"/chaintracks", "-import", srv.URL+"/1sat")
	base = "http://" + p.listen(t)
	eventually(t, base+"/@opns/opns/origin/sh", `{"name":"sh","outpoint":"`+sh.TxID().String()+`.2"}`, 30*time.Second, p)
	p.stop(t)
	t.Logf("the binary's log of the restart:\n%s", p.logs())
}
