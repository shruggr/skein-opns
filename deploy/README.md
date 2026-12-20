# Standing an OpNS host up

The OpNS host is one binary, `skein-opns` (`../server`), and one image, `opns`, assembled from this
repository's template `../image/etc`:

- `routes.json`: skein's default kernel rows (`images/default/etc/routes.json`): root's kernel operations
  (door `kernel.brc104`), the claim row, and the session handshake row (`POST /.well-known/auth`, role
  `anyone`, `kernel.session`).
- `apps.json`: three installs, folders INSIDE the image: `apps/chain` (the chain app, skein-chain),
  `apps/overlay` (the overlay app, skein-overlay) and `apps/opns` (this repository's app). The chain app
  comes first: the overlay's submit row names its check `chain.beef`. One row of the image's own: the
  page at the instance's root, `{kind: read, path: /, prefix: true, role: anyone, handler:
  opns.page.get, root: www}` (the overlay's exact rows win over it).
- No `etc/config.json`: the image grants nothing, and no `root`.

The values below are mainnet's on the operator's server. `P` is the listen port (`8082` below), `I` the
image folder, `H` the home.

## 1. Build (on a build machine)

The repositories take each other by local paths: skein's `next` at `../wt-skein-next`, skein-sdk's at
`../wt-skein-sdk-next`, skein-overlay's at `../wt-skein-overlay-next`, skein-chain's at
`../wt-skein-chain-next`, all beside this repository.

1. The three apps, each its repository's install folder (`zig-out/dist/<app>`):
   ```sh
   (cd <skein-chain>   && zig build dist)    # zig-out/dist/chain
   (cd <skein-overlay> && zig build dist)    # zig-out/dist/overlay
   zig build dist                            # here: zig-out/dist/opns
   ```
   The page, 1sat-name's `frontend` (Bun), built to its `dist/`:
   ```sh
   (cd <1sat-name>/frontend && bun install --frozen-lockfile && bun run build)
   ```
2. The binary, static:
   ```sh
   cd server && CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath -o skein-opns ./cmd/skein-opns
   ./skein-opns version
   ```
3. The image `I`:
   ```sh
   cp -r image I
   mkdir -p I/apps
   cp -r <skein-chain>/zig-out/dist/chain     I/apps/chain
   cp -r <skein-overlay>/zig-out/dist/overlay I/apps/overlay
   cp -r zig-out/dist/opns                    I/apps/opns
   mkdir -p I/apps/opns/www && cp -r <1sat-name>/frontend/dist/. I/apps/opns/www/
   ```
   No file of the three app repositories is edited. The copies are real files (the host refuses symbolic
   links inside an image). Nothing key-derived is written.

## 2. On the server

4. Copy the binary and `I` next to each other: `~/skein-opns/skein-opns`, `~/skein-opns/image`.
5. The home needs nothing before the first start. The first start makes `H` (`store/`, and `master.key`,
   mode 0600: every instance's key is derived from it; back it up as a wallet, never copy it anywhere
   else), the chain on network `main`, and two instances, `host` and `chain`, both unclaimed. Start it
   (by hand the first time, or with the unit in section 3):
   ```sh
   ~/skein-opns/skein-opns run -home ~/.skein-opns/mainnet -network main -listen 127.0.0.1:8082 \
     -headers http://127.0.0.1:3011 -arc https://arcade.1sat.app -arc-events https://arcade.1sat.app \
     -image opns=$HOME/skein-opns/image
   ```
   - `-headers`: a chaintracks service, the URL under which its `/v2/...` paths are served. The follower
     fills the chain's headers from block 0, then follows the tip; it logs `headers: filled … tip=<height>`.
   - `-arc` and `-arc-events`: the Arcade every transaction the chain holds unproven is sent to, and its
     status stream; they go together. The callback token is derived from `master.key` (`-arc-token`
     names one instead).
   - No `-p2p-*` flag: no libp2p.
6. Claim both instances with the operator's wallet, on the box, before anything in front points at the
   host (the first claimant of each is its root). With 1sat-sdk's CLI wallet (the claim's body is
   dag-cbor `{}`, hex `a0`):
   ```sh
   1sat authfetch POST http://host.localhost:8082/kernel/claim  --body-hex a0
   1sat authfetch POST http://chain.localhost:8082/kernel/claim --body-hex a0
   ```
   Each answer is 200, dag-cbor `{done: {root: <the wallet's key>}}` (printed as hex). Any later claim is
   refused. The chain instance turns the broadcaster's rejection of a transaction into one signed
   statement every following instance takes; its root may grant who hands it rejections.
7. Make the instance, with the same wallet:
   ```sh
   1sat authfetch POST http://host.localhost:8082/host/create --body '{"handle":"opns","image":"opns"}'
   ```
   The answer is 200 `{"handle":"opns","state":"running"}`: the wallet's key is root of `opns`. A client
   names an instance by its host name (`<handle>.localhost`): the wallet's client shakes hands at the
   URL's origin.
8. Register the topic manager and the lookup service with the overlay, with the same wallet. The bodies
   are dag-cbor `{topic: "tm_opns", program: "opns.topic"}` and `{service: "ls_opns", program:
   "opns.lookup"}`:
   ```sh
   1sat authfetch POST http://opns.localhost:8082/overlay/register \
     --body-hex a265746f70696367746d5f6f706e736770726f6772616d6a6f706e732e746f706963
   1sat authfetch POST http://opns.localhost:8082/overlay/registerLookup \
     --body-hex a26770726f6772616d6b6f706e732e6c6f6f6b75706773657276696365676c735f6f706e73
   ```
   Each answer is 200, dag-cbor `{fn, result: {…, active: true}}`. A registration is a fact of the
   instance: it is made once, and a restart keeps it.
9. Check it:
   ```sh
   curl -s http://127.0.0.1:8082/@opns/overlay/listTopicManagers
   curl -s -X POST -H 'content-type: application/json' http://127.0.0.1:8082/@opns/overlay/lookup \
     -d '{"service":"ls_opns","query":{"type":"mine","name":"b"}}'
   curl -s http://127.0.0.1:8082/@opns/
   ```
   The first lists `tm_opns`. The third answers the page (its `index.html`). The second answers `{"type":"output-list","outputs":[]}` until the tree is
   populated: the instance holds nothing until the genesis and the mints are submitted to
   `POST /overlay/submit` (header `x-topics: tm_opns`, body a BEEF).
10. The front is the operator's: TLS for the public host name to `127.0.0.1:8082`, the `Host` header kept.
    A host name whose first label is `opns` reaches the instance; another name needs
    `-host-name <name>=opns` on the run. A path `/@<handle>/…` names any instance whatever the host name.

## 3. A systemd user unit

`~/.config/systemd/user/skein-opns.service`:

```ini
[Unit]
Description=skein-opns: the OpNS overlay host (mainnet)
After=network-online.target

[Service]
Type=simple
ExecStart=%h/skein-opns/skein-opns run -home %h/.skein-opns/mainnet -network main -listen 127.0.0.1:8082 -headers http://127.0.0.1:3011 -arc https://arcade.1sat.app -arc-events https://arcade.1sat.app -image opns=%h/skein-opns/image
Restart=on-failure
TimeoutStopSec=30

[Install]
WantedBy=default.target
```

`systemctl --user daemon-reload && systemctl --user enable --now skein-opns`. `-network main` names a new
home's network; on a home with a chain it must be that chain's (it is). The binary stops cleanly on
SIGTERM (a second signal exits at once).

`server/cmd/skein-opns` `TestBinaryOpNS` stands a host up the same way (the image assembled as in step 3,
both claims, the create, the two registration bodies above) against a stand-in chaintracks service and a
stand-in Arcade, and proves the genesis and the first mint admitted, the mint broadcast, both reads and
the page served at the root (a stand-in `www`).
