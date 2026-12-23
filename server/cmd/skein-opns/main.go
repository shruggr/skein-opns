// Command skein-opns: the OpNS host as one program — the skein host (gohost/host) with the stock
// `skein run` flags (skein's gohost/hostflags) and one host-side service beside the front:
// skein-messagebox's live channel (the Socket.IO endpoint the stock @bsv/message-box-client gets new
// deliveries from), as the 1sat accounts host wires it. The OpNS instance runs the chain app, the overlay
// app, the OpNS app and the handles app (this repository's), the signer app and the messagebox app, from
// the image this repository's deploy/README.md assembles.
//
//	skein-opns run [-home DIR] [-network N] [-listen ADDR] [-headers URL] [-arc URL -arc-events URL] [-image NAME=FOLDER …] [flags]
//	skein-opns version                         what this binary is
//
// The instance is made by signed requests to the host instance (skein docs/HOST.md, "Making
// instances"), which a new home's first start boots (`host`, beside the chain instance `chain`; both
// born unclaimed): run with -image opns=<image>, then, with the operator's wallet, claim both (POST
// http://host.localhost:<port>/kernel/claim, POST http://chain.localhost:<port>/kernel/claim) and ask
// POST /host/create {"handle": "opns", "image": "opns"}. The key that signed the create is root of the
// instance; root registers tm_opns and ls_opns with the overlay (deploy/README.md).
package main

import (
	"context"
	"flag"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/http"
	"os"
	"os/signal"
	"runtime"
	"runtime/debug"
	"syscall"
	"time"

	"github.com/shruggr/skein/gohost/engine/wazero"
	"github.com/shruggr/skein/gohost/host"
	"github.com/shruggr/skein/gohost/hostflags"
	"github.com/shruggr/skein/gohost/kernelwasm"

	"github.com/shruggr/skein-messagebox/server/live"
)

// stopGrace: how long a stop lets requests in flight finish before their connections are closed.
const stopGrace = 10 * time.Second

const usage = `usage:
  skein-opns run [-home DIR] [flags]           serve this home (skein-opns run -h for the flags)
  skein-opns version                           print what this binary is
make the instance: run with -image opns=<folder>, claim the host instance and the chain instance, and
POST /host/create {"handle": "opns", "image": "opns"} to the host instance with a wallet
(http://host.localhost:<port>); then register tm_opns and ls_opns (deploy/README.md)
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
	case "version":
		return version(stdout)
	case "-h", "-help", "--help", "help":
		fmt.Fprint(stdout, usage)
		return 0
	}
	fmt.Fprintf(stderr, "skein-opns: unknown command %q\n%s", args[0], usage)
	return 2
}

// defaultHome: SKEIN_HOME, else ~/.skein-opns: this app's own home directory. A deployment is started
// with its network's folder under it (-home ~/.skein-opns/mainnet); the folder's name is never read as
// the network: a new home's first run names it (-network), and from then on the home's chain says it.
func defaultHome() string { return hostflags.DefaultHome(".skein-opns") }

// run: the stock `skein run` (skein's gohost/cmd/skein/main.go run): the flags, the broadcaster, libp2p
// (none without -p2p-listen), the host, the header follower; and the live channel. The mux and the stop
// order are the accounts host's (1sat-accounts server/cmd/skein-accounts run): the host starts without a
// listener, and this binary serves the live channel at /socket.io/ beside the front on the host's own
// http.Server, at -listen.
func run(args []string, stderr io.Writer) int {
	fl := flag.NewFlagSet("run", flag.ContinueOnError)
	fl.SetOutput(stderr)
	r := hostflags.Register(fl, defaultHome())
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
	bc, err := r.Broadcast(log)
	if err != nil {
		log.Error("not started: the broadcaster", "error", err)
		return 1
	}
	peers, err := r.P2P(log)
	if err != nil {
		log.Error("not started: libp2p", "error", err)
		return 1
	}
	// The live channel, registered as a host service, follows only rooms joined after its Start: what
	// it is told before that wakes no one.
	svc := live.New(live.Config{Log: log})
	cfg := r.Config(log)
	cfg.Listen = "" // this binary serves its own listener
	cfg.Services = append(cfg.Services, svc.Service())
	if bc != nil {
		cfg.Services = append(cfg.Services, bc.Service())
	}
	h, err := host.Start(ctx, cfg)
	close(starting)
	if err != nil {
		log.Error("not started", "error", err)
		return 1
	}
	// closeAll: what was started beside the host, in the stop order.
	var follower interface{ Close() }
	closeAll := func() {
		if follower != nil {
			follower.Close()
		}
		if peers != nil {
			peers.Close()
		}
		if bc != nil {
			bc.Close()
		}
	}
	if bc != nil {
		if err := bc.Start(h); err != nil {
			log.Error("not started: the broadcaster", "error", err)
			stopHost(h, log)
			return 1
		}
		log.Info("broadcast: sending to " + r.Arc + ", status from " + r.ArcEvents)
	}
	if peers != nil {
		if err := peers.Start(h); err != nil {
			log.Error("not started: libp2p", "error", err)
			if bc != nil {
				bc.Close()
			}
			stopHost(h, log)
			return 1
		}
	}
	hf, err := r.StartHeaders(ctx, h, log)
	if err != nil {
		log.Error("not started: the header follower", "error", err)
		closeAll()
		stopHost(h, log)
		return 1
	}
	if hf != nil {
		follower = hf
	}
	sockets, err := svc.Start(h)
	if err != nil {
		log.Error("not started: the live channel", "error", err)
		closeAll()
		stopHost(h, log)
		return 1
	}
	mux := http.NewServeMux()
	mux.Handle(live.Path, sockets)
	mux.Handle("/", h.Front())
	srv := h.Server(mux)
	l, err := net.Listen("tcp", r.Listen)
	if err != nil {
		log.Error("not started: listening", "addr", r.Listen, "error", err)
		svc.Close()
		closeAll()
		stopHost(h, log)
		return 1
	}
	go srv.Serve(l)
	log.Info("listening", "addr", l.Addr().String(), "home", r.Home, "live", live.Path)

	<-sig
	log.Info("stopping (a second signal exits at once)")
	go func() {
		<-sig
		log.Warn("second signal: exiting now; the next start finishes what was half-done")
		os.Exit(1)
	}()
	sctx, scancel := context.WithTimeout(context.Background(), stopGrace)
	defer scancel()
	// The stop order: the sockets (the server's Shutdown does not track upgraded connections) and
	// the followers; the front's waits; the HTTP server; what was started beside the host; the host.
	svc.Close()
	h.Front().Stopping()
	if err := srv.Shutdown(sctx); err != nil {
		log.Warn("the grace ended with requests in flight; closing their connections", "error", err)
		srv.Close()
	}
	closeAll()
	if err := h.Stop(sctx); err != nil {
		log.Error("stopped with an error", "error", err)
		return 1
	}
	return 0
}

func stopHost(h *host.Host, log *slog.Logger) {
	sctx, scancel := context.WithTimeout(context.Background(), stopGrace)
	defer scancel()
	if err := h.Stop(sctx); err != nil {
		log.Error("stopped with an error", "error", err)
	}
}

// version: as the stock binary's (gohost/cmd/skein/main.go version).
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
