# Standing up the OpNS host

`skein-opns` (`server/cmd/skein-opns`) is the OpNS host as one program: the skein host (skein `next`'s
`gohost`) running the install's chain node and the `opns` instance (this repository's app), with two
services beside it:

- the **header follower**: reads raw block headers from a chaintracks service (go-chaintracks' client)
  and hands them to the host's header holder; the kernel checks every header itself (its work and its
  link back to the network's genesis) and keeps the heavier branch. The source is trusted for nothing.
- the **importer**: reads the OpNS tree from an existing Go overlay (a 1sat stack: go-overlay-services'
  sync list for `tm_opns`, and `/beef/<txid>` for each transaction) and submits each transaction to
  the instance's own `/opns/submit`, parents first. The chain node checks every merkle path against
  this host's headers and the app's topic judges every mint. Every `-import-every` it takes what the
  Go overlay admitted since (its place is kept in `<home>/import.opns`).

## The home

One home per network, named for the project: `~/.skein-opns/<network>` (`~/.skein-opns/main`,
`~/.skein-opns/test`). Give it with `-home`. The first start writes the network into
`<home>/network`; every later start reads it and refuses another `-network`. The home also holds
`master.key` (the host's own key), `store/` and `host.sock` (the admin socket, mode 0600: an admin on
the box administers the host; nobody off the box does).

## Root of the instances: the host's own key

A host that can be reached from off the box never keeps the open claim row (the first signed
`/kernel/claim` would take root of the instance and could change its rows). Both images grant `root`
to the host's own key in their `etc/config.json`; the kernel then drops the claim row when it makes
the instance. `skein-opns run` refuses an image that grants root to no key.

`skein-opns root-key -home H` prints that key (the public key of `H/master.key`, compressed, hex). It
makes `H` and its `master.key` when they do not exist yet, so it is the first command on a new home.

## The two images

- **The node image** comes from skein-chain: its `image/` (the default rows) and the clean install
  folder `zig build dist` writes (`zig-out/dist/chain`: `etc/app.json`, `bin/chain.wasm`).
- **The OpNS image** comes from this repository: `image/` (the default rows) and `zig build dist`'s
  `zig-out/dist/opns` (`etc/app.json`, `bin/*.wasm`).

Each is assembled as a folder of real files (the host hashes every file of an install entry and refuses
a symbolic link), the app copied in, `etc/apps.json` naming the copy, `etc/config.json` granting root.

## Standing the host up, from nothing

The values below are mainnet's. `H` is the home, `P` the listen
port, `CT` the chaintracks service (the URL under which `/v2/...` is served: an Arcade's chaintracks,
e.g. `http://127.0.0.1:3014/chaintracks`), `S` the 1sat stack's base (under which `/opns/overlay/...`
and `/beef/<txid>` are served, e.g. `http://127.0.0.1:<port>/1sat`). The module takes skein's `gohost`
by a local path: skein's `next` at `../wt-skein-next`, beside this repository.

1. Build the apps: in skein-chain `zig build dist`; here `zig build dist`.
2. Build the binary: `cd server && CGO_ENABLED=0 go build -o skein-opns ./cmd/skein-opns`.
3. The host's own key: `K=$(skein-opns root-key -home H)`.
4. Assemble the images:
   ```sh
   NI=~/opns-images/node OI=~/opns-images/opns          # any two new folders
   mkdir -p "$NI/apps" "$OI/apps"
   cp -r <skein-chain>/image/etc "$NI/" && cp -r <skein-chain>/zig-out/dist/chain "$NI/apps/chain"
   cp -r image/etc "$OI/" && cp -r zig-out/dist/opns "$OI/apps/opns"
   echo '{"install": ["apps/chain"]}' > "$NI/etc/apps.json"
   echo '{"install": ["apps/opns"]}' > "$OI/etc/apps.json"
   for d in "$NI" "$OI"; do jq -n --arg k "$K" '{grants: {root: [$k]}}' > "$d/etc/config.json"; done
   ```
5. Start it, once with everything:
   ```sh
   skein-opns run -home H -network main -listen 127.0.0.1:P \
     -node-image "$NI" -image "$OI" -headers CT -import S
   ```
   On this new home it makes the node and the `opns` instance, follows `CT` from height 0 (every header
   up to the tip: minutes; see agent-env `plans/opns-overlay/build-real-chain-1.md` for the measured
   rate), then imports the tree from `S`, parents first, and keeps taking what `S` admits. Later starts
   need no `-node-image`, `-image` or `-network` (the home has them); `-headers` and `-import` are
   given on every start that should follow and import.
6. Check: `curl http://127.0.0.1:P/@opns/opns/origin/<name>` and `…/opns/mine/<name>`; by host name,
   `curl -H 'Host: opns.<domain>' http://127.0.0.1:P/opns/origin/<name>`.
7. In front: TLS for `opns.<domain>` to `127.0.0.1:P`, the `Host` header kept. Run the binary under a
   supervisor with the flags of step 5; it stops cleanly on SIGTERM.

## What this host does not do yet

It broadcasts nothing (a transaction the node records unproven is logged, not sent) and takes no
merkle proof from Arcade: an OpNS mint still unmined when it is imported stays unproven at the node
until that step is built (agent-env `plans/opns-overlay/plan-real-chain.md`, step 2). It issues no
handle certificates and maps no handles to names.

`server/cmd/skein-opns` `TestBinaryOpNS` assembles its images the same way and proves the whole command
against the built binary.
