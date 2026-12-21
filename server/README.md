# skein-opns

The OpNS host as one program: the skein host (skein's `gohost/host`) with the stock `skein run` flags and
nothing of its own. The OpNS instance runs three apps from one image (`../image`, assembled as
`../deploy/README.md` says): the chain app (skein-chain), the overlay app (skein-overlay) and the OpNS
app `opns` (this repository: the topic manager `tm_opns`, the lookup service `ls_opns`).

```
skein-opns run [-home DIR] [-network N] [-listen ADDR] [-headers URL] [-arc URL -arc-events URL] [-image NAME=FOLDER …] [flags]
skein-opns version
```

`run` takes the stock `skein run` flags, registered from skein's `gohost/hostflags` as the stock binary
registers them (`skein-opns run -h` lists them). The home defaults to `SKEIN_HOME`, else `~/.skein-opns`; a
deployment names its network's folder under it (`-home ~/.skein-opns/mainnet`). `-headers` names the
chaintracks service the chain's headers come from; `-arc` and `-arc-events` the Arcade every transaction
the chain holds unproven is sent to and its status stream. No libp2p unless `-p2p-listen` is given.

There is no `create`: the instance is made by signed requests to the HOST INSTANCE (skein
`docs/HOST.md`, "Making instances"), which a new home's first `run` boots as `host`, beside the chain
instance `chain`. Both are born unclaimed: the first signed caller of each one's `/kernel/claim` is its
root.

## Standing it up, in order

1. `skein-opns run -home H -network N -image opns=<image> …`: the first run makes the home (`store/`,
   `master.key`), its chain on network `N` (`main`, `test` or `regtest`: a new home must name it; later
   runs may leave it out) and the two instances. The image folder is read only when the instance is
   made.
2. With your wallet (for example `1sat authfetch`), claim both instances, `POST
   http://host.localhost:<port>/kernel/claim` and `POST http://chain.localhost:<port>/kernel/claim` (body
   dag-cbor `{}`, hex `a0`), then `POST http://host.localhost:<port>/host/create` with `{"handle":
   "opns", "image": "opns"}`.
3. Register the topic and the lookup with the overlay: `POST http://opns.localhost:<port>/overlay/register`
   and `/overlay/registerLookup`, signed by the same wallet (`../deploy/README.md` gives the bodies).

**Root.** Your wallet's key is root of `host` and `chain` (by the claims) and of `opns` (by the create).
Claim both before the host can be reached by anyone else (`run` listens on 127.0.0.1 by default).

## Build and test

The module takes skein's `gohost` by a local `replace` line (`../../wt-skein-next/gohost`): nothing of
skein next is published.

```sh
go build ./...                                   # CGO_ENABLED=0 builds
go vet ./...
SKEIN_OVERLAY_DIR=<skein-overlay> go test -count=1 -timeout 20m ./...
```

`TestBinaryOpNS` builds the binary and stands an OpNS host up as `../deploy/README.md` tells an operator,
against a stand-in chaintracks service and a stand-in Arcade (skein's `gohost/testsupport`): the image
assembled, both instances claimed, the instance created, the creator root (a second claim and another
key's registration refused), the topic and the lookup registered; the mainnet genesis and the first mint
(this repository's `src/fixtures/opns`, their parents proven by test blocks the follower takes) admitted,
the mint broadcast, the lookup's reads answered (name, mine, the bulk spender), the outpoint route
`GET /opns/output/<outpoint>` answered (the origin's `{name, origin}`, a mine's 404); a restart and the
reads again; the facts counted in the home.
It needs `SKEIN_OVERLAY_DIR` (a skein-overlay folder; unset: skipped), and this repository's
`zig-out/dist/opns` (`zig build dist`). The chain app is `SKEIN_CHAIN_DIR` when set, else skein's
committed copy.
