# skein-opns

The OpNS overlay as an app on skein next: a topic manager (`tm_opns`) and a lookup service (`ls_opns`)
over skein-overlay's engine, for the one mainnet OpNS tree (genesis
`58b7558ea379f24266c7e2f5fe321992ad9a724fd7a87423ba412677179ccb25_0`). Plan:
agent-env `plans/opns-overlay/plan-opns-app-2.md`.

LOCAL ONLY on `next`: no remote; skein-overlay is a path dependency (`../wt-skein-overlay-next`).

- `zig build test` — the native tests; also checks that `bin/overlay.wasm` is skein-overlay's committed
  engine (copy it again when skein-overlay's changes).
- `zig build bin` — the app's programs into `bin/` (committed; a fresh build leaves the tree clean).
- `zig build dist` — `zig-out/dist/opns/`: `etc/app.json` and `bin/*.wasm` only, the clean folder an image's
  `etc/apps.json` installs (the Go host hashes every file of an install entry and refuses a symlink).
- `src/contract.zig` — the tree's constants (genesis, difficulty, contract prefix), all in one place.
- `src/opns_topic.zig` (`tm_opns`), `src/opns_lookup.zig` (`ls_opns`; reads `/opns/origin/<name>`,
  `/opns/mine/<name>`, `POST /opns/origins`), `etc/app.json` (skein-overlay's rows in this app's name).
- `src/fixtures/opns/` — 33 mainnet transactions (see its `SOURCE`).

## A working instance with skein's binary (skein `next` gohost, as built)

`image/` is the instance's image: the default image's rows (`etc/routes.json`, `etc/config.json`: the
kernel's operations and the claim row, copied from skein `images/default`) and `etc/apps.json`
installing `../zig-out/dist/opns` (the clean folder `zig build dist` writes). The chain node is another
instance, made from a node image whose `etc/apps.json` installs a clean skein-chain folder (`etc/` and
`bin/chain.wasm` only; skein-chain now ships one: its `image/` and `zig build dist`).

```
zig build dist                                   # here: zig-out/dist/opns
(cd <skein>/gohost && CGO_ENABLED=0 go build -o ~/bin/skein ./cmd/skein)
mkdir -p /tmp/node/etc && cp <skein>/images/default/etc/*.json /tmp/node/etc/
echo '{"install": ["/abs/path/to/a/clean/skein-chain"]}' > /tmp/node/etc/apps.json
skein run -home ~/.skein-opns/regtest -node-image /tmp/node &   # listens on 127.0.0.1:8080
skein create -home ~/.skein-opns/regtest opns "$PWD/image"
curl http://127.0.0.1:8080/@opns/opns/mine/b
curl -H 'Host: opns.localhost' http://127.0.0.1:8080/opns/mine/b
```

That is the stock binary on regtest, fed headers by hand. The OpNS host for a real network is
`skein-opns` below.

## The OpNS host: `skein-opns`

`server/` is the Go module of the OpNS host, `server/cmd/skein-opns`: skein's host with the chain
node, the `opns` instance, a header follower (go-chaintracks' client against a chaintracks service)
and an importer (go-overlay-services' sync client against an existing Go overlay, a 1sat stack).
`deploy/README.md` says how an admin stands it up for a network (the home `~/.skein-opns/<network>`,
the two images with root granted to the host's own key, the header and import sources).
`cd server && go test ./...` with `SKEIN_CHAIN_DIR` (a skein-chain folder after `zig build dist`) and
`SKEIN_OPNS_DIR` (this folder after `zig build dist`) runs `TestBinaryOpNS` against the built binary.
