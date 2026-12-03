// Command skein-opns: the OpNS host as one program — the skein host (gohost/host) running the install's
// chain node and the `opns` instance (this repository's app), with two host-side services beside it:
// the header follower (gohost/headers, over go-chaintracks' client) and the importer (gohost/importer,
// over go-overlay-services' GASP client), which brings the OpNS tree from an existing Go overlay (a
// 1sat stack) and, every -import-every, what it admitted since (agent-env
// plans/opns-overlay/plan-real-chain.md section 5; build-real-chain-1.md).
//
//	skein-opns run -network main|test|regtest [-home DIR] [-headers URL] [-import URL] [-image DIR] [flags]
//	skein-opns root-key [-home DIR]   the host's own key (hex), for the images' root grant
//	skein-opns version                what this binary is
//
// The home is per network: ~/.skein-opns/<network> (-home names it; SKEIN_HOME likewise). A new home
// needs -network (written into <home>/network; every later start checks it). On a home without them,
// `run` makes the chain node from -node-image and the instance from -image. Both images must grant
// root (etc/config.json {"grants": {"root": ["<key>"]}}): a host anyone can reach never keeps the open
// claim row; `root-key` prints the key to grant (the home's own; it makes the home's master.key when
// there is none). deploy/README.md: standing a host up.
package main

import (
	"context"
	"encoding/hex"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"os"
	"os/signal"
	"path/filepath"
	"runtime"
	"runtime/debug"
	"strings"
	"syscall"
	"time"

	"github.com/shruggr/skein/gohost/engine/wazero"
	"github.com/shruggr/skein/gohost/headers"
	"github.com/shruggr/skein/gohost/host"
	"github.com/shruggr/skein/gohost/hostflags"
	"github.com/shruggr/skein/gohost/importer"
	"github.com/shruggr/skein/gohost/kernelwasm"
	"github.com/shruggr/skein/gohost/keys"
)

// The OpNS app's names (etc/app.json: its submit row; config.overlay.topics).
const (
	submitPath = "/opns/submit"
	topic      = "tm_opns"
	homeDir    = ".skein-opns"
	stopGrace  = 10 * time.Second
)

const usage = `usage:
  skein-opns run -network main|test|regtest [-home DIR] [flags]   serve this home (skein-opns run -h for the flags)
  skein-opns root-key [-home DIR]                                  print the host's own key (hex): the images' root grant
  skein-opns version                                               print what this binary is
`

func main() { os.Exit(cli(os.Args[1:], os.Stdout, os.Stderr)) }

func cli(args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 {
		fmt.Fprint(stderr, usage)
		return 2
	}
	switch args[0] {
	case "run":
		return run(args[1:], stderr)
	case "root-key":
		return rootKey(args[1:], stdout, stderr)
	case "version":
		return version(stdout)
	case "-h", "-help", "--help", "help":
		fmt.Fprint(stdout, usage)
		return 0
	}
	fmt.Fprintf(stderr, "skein-opns: unknown command %q\n%s", args[0], usage)
	return 2
}

func run(args []string, stderr io.Writer) int {
	fl := flag.NewFlagSet("run", flag.ContinueOnError)
	fl.SetOutput(stderr)
	r := hostflags.Register(fl, hostflags.DefaultHome(homeDir))
	image := fl.String("image", "", "on a home with no OpNS instance: the image it is made from (etc/apps.json installs the opns app; etc/config.json grants root)")
	handle := fl.String("handle", "opns", "the OpNS instance's handle (its host name's first label: opns.<domain>)")
	imp := fl.String("import", "", "a 1sat stack the OpNS tree is imported from: the base under which /opns/overlay (go-overlay-services' routes) and /beef/<txid> are served, e.g. http://127.0.0.1:8080/1sat; none: no import")
	every := fl.Duration("import-every", time.Minute, "the wait between import passes (after the first)")
	if err := fl.Parse(args); err != nil {
		return 2
	}
	if fl.NArg() > 0 {
		fmt.Fprintf(stderr, "skein-opns run: unexpected %q\n", fl.Arg(0))
		return 2
	}
	if err := r.Check(); err != nil {
		fmt.Fprintf(stderr, "skein-opns run: %v\n", err)
		return 2
	}
	if _, ok, err := host.HomeNetwork(r.Home); err != nil {
		fmt.Fprintf(stderr, "skein-opns run: %v\n", err)
		return 1
	} else if !ok && r.Network == "" {
		fmt.Fprintf(stderr, "skein-opns run: %s has no network yet: give -network main, test or regtest\n", r.Home)
		return 2
	}
	if *imp != "" && r.Headers == "" {
		fmt.Fprint(stderr, "skein-opns run: -import needs -headers (no imported transaction's merkle path can be checked without the headers)\n")
		return 2
	}
	for _, img := range []string{r.NodeImage, *image} {
		if img == "" {
			continue
		}
		if err := grantsRoot(img); err != nil {
			fmt.Fprintf(stderr, "skein-opns run: %v\n", err)
			return 2
		}
	}
	log, err := r.Logger(stderr)
	if err != nil {
		fmt.Fprintf(stderr, "skein-opns run: %v\n", err)
		return 2
	}

	sig := make(chan os.Signal, 2)
	signal.Notify(sig, os.Interrupt, syscall.SIGTERM)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	starting := make(chan struct{})
	go func() { // a signal during the start ends it
		select {
		case <-sig:
			log.Info("a signal during the start: stopping it")
			cancel()
		case <-starting:
		}
	}()
	h, err := host.Start(ctx, r.Config(log))
	if err != nil {
		close(starting)
		log.Error("not started", "error", err)
		return 1
	}
	fail := func(what string, err error) int {
		close(starting)
		log.Error("not started: "+what, "error", err)
		stopHost(h)
		return 1
	}
	// The OpNS instance, made on a home that has none.
	if _, ok, err := h.Maker().Get(*handle); err != nil {
		return fail("reading the instance "+*handle, err)
	} else if !ok {
		if *image == "" {
			return fail("the instance", fmt.Errorf("the home has no instance %q: give -image <the OpNS image> to make it", *handle))
		}
		abs, err := filepath.Abs(*image)
		if err != nil {
			return fail("the image", err)
		}
		in, err := h.Maker().Create(ctx, *handle, abs)
		if err != nil {
			return fail("making the instance "+*handle, err)
		}
		log.Info("the instance made", "handle", *handle, "image", abs, "genesis", in.Genesis)
	}
	follower, err := r.StartHeaders(ctx, h, log)
	if err != nil {
		return fail("the header follower", err)
	}
	var im *importer.Importer
	if *imp != "" {
		base := strings.TrimSuffix(*imp, "/")
		im, err = importer.New(importer.Config{Front: h.Front(), Handle: *handle, Path: submitPath,
			Endpoint: base + "/opns/overlay", Topic: topic, BEEF: base + "/beef/",
			Marker: filepath.Join(r.Home, "import."+*handle), Interval: *every, Log: log,
			Ready: waitHeaders(follower, log)})
		if err != nil {
			follower.Close()
			return fail("the importer", err)
		}
		im.Follow(ctx)
		log.Info("importer: following", "source", base, "topic", topic, "every", *every)
	}
	close(starting)

	<-sig
	log.Info("stopping (a second signal exits at once)")
	go func() {
		<-sig
		log.Warn("second signal: exiting now; the next start finishes what was half-done")
		os.Exit(1)
	}()
	cancel()
	if im != nil {
		im.Close()
	}
	if follower != nil {
		follower.Close()
	}
	if err := stopHost(h); err != nil {
		log.Error("stopped with an error", "error", err)
		return 1
	}
	return 0
}

// waitHeaders: an import pass waits for the follower's first complete fill (logged once).
func waitHeaders(f *headers.Follower, log interface{ Info(string, ...any) }) func(context.Context) error {
	return func(ctx context.Context) error {
		select {
		case <-f.CaughtUp():
			return nil
		default:
		}
		log.Info("importer: waiting for the header follower to reach the source's tip")
		return f.WaitCaughtUp(ctx)
	}
}

func stopHost(h *host.Host) error {
	ctx, cancel := context.WithTimeout(context.Background(), stopGrace)
	defer cancel()
	return h.Stop(ctx)
}

// grantsRoot: the image's etc/config.json grants root to at least one key (the kernel then drops the
// claim row, so nobody off the box can take the instance).
func grantsRoot(image string) error {
	b, err := os.ReadFile(filepath.Join(image, "etc", "config.json"))
	if err != nil {
		return fmt.Errorf("the image %s: %v", image, err)
	}
	var c struct {
		Grants map[string][]string `json:"grants"`
	}
	if err := json.Unmarshal(b, &c); err != nil {
		return fmt.Errorf("the image %s: etc/config.json: %v", image, err)
	}
	if len(c.Grants["root"]) == 0 {
		return fmt.Errorf("the image %s grants root to no key: this host would keep the open claim row (grant root to `skein-opns root-key`'s key in its etc/config.json)", image)
	}
	return nil
}

// rootKey: the home's own key, compressed, hex — the key the images grant root. The home and its
// master.key are made when absent (the host's first start would make the same).
func rootKey(args []string, stdout, stderr io.Writer) int {
	fl := flag.NewFlagSet("root-key", flag.ContinueOnError)
	fl.SetOutput(stderr)
	home := fl.String("home", hostflags.DefaultHome(homeDir), "the home whose master.key it is (SKEIN_HOME)")
	if err := fl.Parse(args); err != nil {
		return 2
	}
	if fl.NArg() > 0 {
		fmt.Fprintf(stderr, "skein-opns root-key: unexpected %q\n", fl.Arg(0))
		return 2
	}
	if err := os.MkdirAll(*home, 0o700); err != nil {
		fmt.Fprintf(stderr, "skein-opns root-key: %v\n", err)
		return 1
	}
	k, err := keys.MasterKeyFile(*home)
	if err != nil {
		fmt.Fprintf(stderr, "skein-opns root-key: %v\n", err)
		return 1
	}
	fmt.Fprintln(stdout, hex.EncodeToString(k.PubKey().Compressed()))
	return 0
}

// version: as the stock binary's.
func version(stdout io.Writer) int {
	rev, modified := "(devel)", ""
	if bi, ok := debug.ReadBuildInfo(); ok {
		for _, s := range bi.Settings {
			switch s.Key {
			case "vcs.revision":
				rev = s.Value
			case "vcs.modified":
				if s.Value == "true" {
					modified = " (modified)"
				}
			}
		}
	}
	rt := wazero.New(wazero.Options{})
	name := rt.Name()
	rt.Close()
	fmt.Fprintf(stdout, "skein-opns %s%s\nkernel sha256 %s\nengine %s\n%s %s/%s\n", rev, modified, kernelwasm.SHA256(), name, runtime.Version(), runtime.GOOS, runtime.GOARCH)
	return 0
}
