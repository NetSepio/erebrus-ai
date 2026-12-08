# Erebrus Quantum: AI inventory and plan review

Step 0 of `docs/PQ_PLAN.md`, taken on branch `feat/pq-ready` from `main` at
`9fbe29d` (2026-12-06). There is no `erebrus-mcp` surface in this repo.

## Inventory

### 1. Connections to model servers

| Where | What | Notes |
|---|---|---|
| `NetworkInferenceService._sendWithRetry` (`lib/services/network_inference_service.dart`) | `POST …/chat/completions`, SSE streaming, for discovered nodes and saved connections | One retry when the server closed a pooled connection before headers. Used by `generate` and the agent loop `generateWithTools`. |
| `ConnectionService._getJson` / `_postJson` (`lib/services/connection_service.dart`) | Model lists, load and unload, Ollama `/api/ps`, LM Studio REST, llama-server router probe | Also the connection form's "fetch models" probe before a connection is saved. |
| `NodeDiscoveryService._loadModels` (`lib/services/node_discovery_service.dart`) | `GET /v1/models` on each mDNS-discovered node | Inline `HttpClient`, sends the node's `ere_lan_` token. |
| `TurboQuantBackend` (`lib/services/turbo_quant_backend.dart`) | The app's own sidecar on `127.0.0.1` | Always loopback; not routed through the selector. |

Not model servers, so out of scope: web tools (`lib/services/tools/web_tools.dart`),
the model catalogue and downloads, and the gateway auth client.

### 2. Discovery, pairing and credentials

- mDNS type `_erebrusai._tcp` (`lib/services/mdns_config.dart`). The docs and
  the plan say `_erebrus-ai._tcp`; the code has always used `_erebrusai._tcp`.
  `docs/ARCHITECTURE.md` is corrected on this branch.
- The TXT record carries the node id, protocol version and an `ere_lan_`
  access token (`kMdnsAccessTokenAttribute`), generated per server start. Any
  device that can see the advertisement gets a working token, so before this
  branch discovery **was** authorisation.
- The pairing sheet (`lib/screens/settings/pair_sheet.dart`) shows a QR code
  with `{url, key}`, but nothing in the app scans it.
- The real explicit pairing is **Settings → Connections**: the user saves a
  base URL (discovered nodes have an "Add" button that prefills it) and an
  API key. Connections live in `SharedPreferences` (`model_connections_v1`),
  keys in secure storage (`connection_api_key_<id>`).
- No gateway token or workspace credential is ever sent to a model server.
  Hosted-provider keys (OpenAI, Anthropic, OpenRouter) were sent to whatever
  base URL the connection had, including `http://` ones.

### 3. Local server bind address

`LocalServerService.start` bound `InternetAddress.anyIPv4:11434` on every
platform. `_guessUrl` advertised the first non-loopback IPv4 address, which
can be a VPN interface rather than the LAN. On this branch the advertised URL
is the address actually bound, so `_guessUrl` is gone.

### 4. VPN state

None. Erebrus AI is a separate app from Erebrus VPN and reads no tunnel state,
subnet or label. See "Decisions needed".

### 5. Agent, SDK and MCP surface

No SDK and no MCP server. The agent surface is the in-app tool loop
(`NetworkInferenceService.generateWithTools`) whose result is a `ChatMessage`
(`lib/services/chat_service.dart`); that is where the status field goes. The
local server's OpenAI-compatible API serves this device's models to others and
makes no outbound model requests, so it has no path to report.

## What this branch does

| Work order | Change |
|---|---|
| A1 | `selectPath` (`lib/services/path/quantum_path.dart`) implements the table. `PathSelectingClient` resolves the host once, decides on each answer under the policy read after the lookup, dials only allowed addresses (staggered 250 ms apart as dart:io does, the first to connect wins), decides that address again once connected, never pools connections, re-decides every redirect and refuses an https→http one, and verifies TLS against the URL host. It is the default client for all three call sites in inventory 1. Policy comes from `quantum_policy` in `GET /api/v2/account/profile`, cached across restarts and loaded before the first request (the startup model refresh included), with `POLICY_STALE` when a refresh fails or the profile omits the policy. It is fetched again on resume, every 5 minutes while the app is open and after accepting an invite, and forgotten at sign-out or an account switch. `revalidate()` ends open streams whose path changed when the policy or paired set changes. |
| A2 | The local server listens on loopback unless the user picks an interface ("Listen on" in Settings → Local server); it never binds all interfaces, and mDNS is advertised only when it listens on a network. Hosted-provider keys are sent over https only, and never to this device (`localhost`, `*.localhost`, a loopback or local address), which is `local_plaintext` even over https. A saved key is dropped when its connection moves to another origin. Settings and the sidebar say "Serving on this device only" unless the server listens on a network. |
| A3 | `ChatMessage.pathStatus` (`path_status` in storage): `{path, policy_satisfied, reason, policy_version}` for the connection the answer used, or the refusal, taken from that turn's own decision (never from another request on the shared client). The one-paragraph claim boundary is in `docs/ARCHITECTURE.md`. |

"Paired" means a saved, enabled connection's `host:port`. An mDNS-discovered
node that is not saved is refused with `NOT_PAIRED`, and its token is not sent.

## Plan review

- **Contract.** No changes. Labels and reason codes are the C4 and C5
  strings.
- **HTTPS to a LAN host** is `public_tls` (blocked under `required`): pairing
  governs plaintext only, and the table has no TLS row for paired hosts.
- **Address classes** (RFC 1918, link-local, CGNAT `100.64/10`, ULA) are used
  only to refuse plaintext to a public address (a paired name that now
  resolves publicly is `INSECURE_TRANSPORT`) and to choose between
  `NOT_PAIRED` and `INSECURE_TRANSPORT`. They never authorise a host.
- **`required` is fail-closed today.** With no VPN state, no address is ever
  `pq_tunnel`, so under `required` only loopback and paired local hosts work.
- **Time to first token** on loopback, 300 requests per run after warm-up
  (`persistentConnection: false`, as the chat path already uses): baseline
  `http.Client` median 0.72–0.88 ms, `PathSelectingClient` median 0.75–0.81 ms.
  The difference is noise. No real-model run was made.

## Behaviour changes users will notice

1. Discovered LAN nodes show `NOT_PAIRED` until added in Settings →
   Connections.
2. "Serve on local network" listens on this device only until a network is
   chosen under "Listen on".
3. A connection to a public `http://` server is refused (`INSECURE_TRANSPORT`).
4. A hosted provider configured with an `http://` base URL, or pointed at this
   device, gets no API key.

## Separate issues (not on this branch)

1. CORS on the local server allows any origin (`access-control-allow-origin: *`).
2. The rate limit keys on `x-forwarded-for`, which any client can set.
3. The mDNS TXT record broadcasts the `ere_lan_` token.
4. `/health` is unauthenticated and reports version and loaded model.
5. DNS rebinding: the local server does not check the `Host` header.

## Decisions needed

1. **VPN state source.** Remote inference under `required` stays blocked
   until AI can read the VPN label and tunnel subnet (`PathServices.vpnState`
   is the seam).
2. **Pairing UX.** Today "pair" means "save as a connection". The unused QR
   pairing sheet could become a proper pairing flow later.
