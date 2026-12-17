# dsh-lan-bridge

Dedicated phone↔desktop channel for DSH. One isolated TLS listener on the desktop
app, separate from the GUI listener, carrying only the `/bridge/*` routes.

## Why a second listener

The GUI listener stays on loopback with its browser Cookie. Widening it would
expose the application's whole Remote surface — including `shell/run` — to the
LAN behind a single process token. The bridge instead binds its own concrete
interface, terminates its own TLS, and treats a paired device as a device, so
revocation is per device instead of all-or-nothing.

Cordis `webServer` isolation keeps them apart: bridge request and upgrade events
do not reach GUI listeners, and each instance owns its own `host`/`port`/`tls`.

## Routes

| Route | Purpose |
|---|---|
| `POST /bridge/pair` | Record a device's ed25519 public key (only inside a deliberate-open window) |
| `POST /bridge/auth` | Challenge (nonce), then signature, then a 15-minute ticket |
| `POST /bridge/rpc` | One whitelisted unary Remote call |
| `POST /bridge/import` | Import a phone session log as a native desktop session |
| `WS /bridge/mux` | Mounted stream carrier, frame-compatible with `/api/remote.mux` |

Wire details are in [`notes/LAN-BRIDGE-WIRE.md`](../notes/LAN-BRIDGE-WIRE.md).

## Pairing is deliberate

Pairing is **shut by default**. An open `POST /bridge/pair` accepts any host on the
LAN that can mint an ed25519 key, and a paired device then reaches the default-allow
Remote surface below — so enrolment has to be something a human on this desktop
chooses, not something that happens because a port is reachable.

- `pairingEnabled: false` (the shipped value). Pairing answers `403 pairing-disabled`.
- `pairingEnabled: true` opens **one** window at start up for an attended first run,
  bounded by `pairingWindowMs` (default 5 minutes, a hard ceiling — a larger request
  is clamped, a negative one opens nothing).
- The running app can open a window on demand through the `lanBridgePairing` service
  (`openWindow({ durationMs })` / `closeWindow()` / `isOpen()`).

Inside a window, attempts are throttled per source address (5 failures, 10-minute
decay), and a `deviceId` that already exists is refused with `409 already-paired` —
pairing is insert-only, so a host cannot overwrite a paired device's public key, and
a revoked device cannot be resurrected by pairing again. Revocation is permanent.

### One-time six-digit code (code review 1.9.21 high #2, closed end to end)

Every open window mints **one** six-digit code (`createPairingCode`, 000000-999999,
leading zeros kept) and `POST /bridge/pair` must carry it as `code`:

| Property | Where | How |
|---|---|---|
| Shown on the desktop | `lanBridgePairing.currentCode()`; also logged as `code XXXXXX` when the window opens | `index.js` `announce()` |
| Expires with the window | `PairingGate.currentCode()` returns nothing once `isOpen()` is false | `pairing.js` |
| Single use | the first successful pairing calls `closeWindow()`, so a replayed code finds the window shut | `recordSuccess` |
| Guessing throttled | wrong/missing code answers `429 pairing-code-invalid` and charges the source address | `admit` |

The phone types the code in Settings → 桥接 → 配对 (cell `bridge-pair-code`), and the
kernel sends it as the `code` field of `bridge/pair`. `openWindow({ code })` still
accepts an explicit override for tests or an out-of-band token.

Residual limitation: the window itself is still opened by the desktop operator (config
`pairingEnabled` at boot, or the `lanBridgePairing` service), and whoever can read the
desktop log sees the code — the code proves possession of a desktop-shown secret, not
a per-device approval dialog.

## Policy

Default allow: session read/continue/fork, `fs/readFile`, `fs/listTree`,
workspace list/create, `settings/describe`, commands list/execute.

Refused regardless of `policy.json`: `shell/*`, `fs/writeFile`, `fs/delete`,
`plugin/*`, `settings/update`, `settings/replace`, `settings/mutate`,
`directoryPicker/*`. Those are remote execution or remote reconfiguration; a
broad `allow` entry cannot pull them in.

## Files under the DSH home

`<home>/lan-bridge/`: `peers.json` (pairings, revoked rows retained),
`policy.json` (optional allow/deny override).

## Session import (A: phone → desktop)

`src/convert/phone-to-v4.js` translates a phone `.jsonl` log into a v4 draft
(`{header, events}`). The desktop side then creates the session through
`ctx.sessionPersistence` and appends the events; this package never writes the
v4 container itself.

The measured differences it reconciles:

| Aspect | Phone | Desktop v4 |
|---|---|---|
| Container | plain `.jsonl` | `session.v4.jsonl.zstd`, multi-frame |
| Header | none | `{"type":"session","version":4,...}` |
| `user/message` data | `{message:{...}, source}` | `{content, source, role, id}` |
| `assistant/message` data | `{turn, step, message}` | adds `usage`, `stream` |
| config events | absent | `permission/preset`/`sandbox/mode`/`approval/policy` |
| turn numbering | restarts at 1 each turn | counts up across the session |

Turn structure is carried, not invented: the phone log already records
`turn/start`, `step/start`, `step/end`, and `turn/end`. Only `seq` is
renumbered and turn numbers are normalized.

`src/import-session.js` drives the desktop sequence: `create(header)` →
`handle.append(events)` → `handle.flush()` → `handle.close()`. The imported
session takes a fresh id, because `create` refuses an occupied one.

`POST /bridge/import` exposes that sequence: the device sends its raw `.jsonl`
text plus the target cwd, and receives the new session id. The device never needs
to know how the desktop stores sessions.

## Generating TLS material

```sh
node tools/make-cert.mjs .lan-bridge-tls 192.168.1.114
```

The phone pins this certificate at pairing. No public authority can issue for a
private LAN address.

## Verification

```sh
node tools/link-deps.mjs   # junction the desktop app's @deepseek-ai packages
node tools/run-tests.mjs
```

| Suite | Proves |
|---|---|
| `s0-isolation` | Two WebServer instances coexist; bridge routes are invisible to the GUI instance; disposal removes them |
| `s1-identity` | ed25519 pairing keys, nonce signatures, ticket freshness and binding |
| `s1-policy` | Default allow list, hard denial, `deny` precedence |
| `s1-state` | `peers.json` persistence, revocation retention, nonce single use |
| `s1-bridge-e2e` | Real TLS listener: pair → sign → ticket → forward → refuse → revoke |
| `s1-mux-e2e` | Real TLS listener: `wss` mux with a ticket → 3 items + end, `open-failed` for a refused endpoint, 401 handshake, cancel and disconnect both stop the upstream iterators |
| `s2-apply` | The plugin's own `apply` beside a live GUI listener: routes land on the isolated instance and the GUI port exposes none of them |
| `s2-host-simulation` | A real Cordis host with stubbed gateway/persistence: wrong code refused → code from the live window pairs → auth → rpc → mux → import |
| `s3-convert` | A real 12-event phone capture converts into a balanced v4 draft |
| `s3-import` | The import sequence — create → append → flush → close — against a contract-enforcing stub |

Current result: 10/10 suites pass.

## Testing without a desktop restart

The desktop app loads this plugin only at boot, so `tools/stand-in-desktop.mjs`
boots the same plugin inside a real Cordis context over real TLS and prints the
device id and ticket the phone should be configured with. It is the desktop half
without the desktop: identical routes, identical policy, stub gateway and
persistence.

```sh
node tools/stand-in-desktop.mjs 18600 .standdesk-tls emulator-phone
```

Start it, push the printed `cert.pem` to the device as `/data/local/tmp/bridge-ca.pem`,
`adb reverse tcp:18600 tcp:18600`, then point the phone's 电脑连接 settings at
`127.0.0.1:18600`. Imported sessions log to stdout instead of being written to a
desktop store.

## Known limitations

- The phone kernel now has a WebSocket client (`dsh-core-cpp/include/dsh/net/ws_client.h`)
  that completes a mux handshake and exchanges frames. What is not yet wired is the
  long-lived stream pump on that client: no UI path opens a mux stream and forwards
  items into the conversation.
- The phone UI has no "move to desktop" entry yet; `POST /bridge/import` is reachable
  only from the kernel/probe side.
- Pairing is gated by a desktop-shown one-time six-digit code **and** a deliberate window; there is no per-device confirmation dialog. The operator still opens the window (`pairingEnabled` at boot or the `lanBridgePairing` service), and anyone reading the desktop log can read the code.
- No mDNS discovery: the device is configured with an explicit address.
- Reverse import (desktop → phone) is not implemented; a v4 log carries request
  bodies and replay state the phone kernel does not model, so a reverse converter
  would produce a transcript that looks complete but is not.