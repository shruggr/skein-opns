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
