# Erebrus Quantum: AI work order (`feat/pq-plan`)

Repo: the repository that holds the Erebrus AI client and local inference serving (and `erebrus-mcp` if agent tooling lives there). Save this file as `docs/PQ_PLAN.md`.
Companion work orders on the same branch name: `erebrus` (node), `erebrus-gateway`, `erebrus-vpn`, the Drop client repo.

## Goal

Local inference keeps working offline with no TLS and no gateway round trip. Remote inference picks one of four labelled paths before any prompt leaves the device, and blocks when workspace policy is not met. Agents can read the same decision. This is a path selector and a status field. It adds no cryptography, runtime, proxy or listener.

## Decisions (not open for redesign)

1. **Local stays as it is.** Loopback and paired LAN hosts use the existing HTTP protocol and `_erebrus-ai._tcp` discovery. No certificates.
2. **"Local" means paired, not private-looking.** Plaintext is allowed only to loopback or to a host the user has explicitly paired. An RFC1918 address, a `.local` name or an mDNS advertisement is a hint, never authorisation. There is no network classifier.
3. **`required` means tunnel or local.** Under `quantum_mode: required`, remote inference goes only through a WireGuard tunnel the VPN component reports as `pq_psk`. Public HTTPS inference is blocked in that mode. This removes any need to inspect TLS key exchange in the client.
4. **Decide in the transport layer.** The check runs in the client code that opens the connection, for every request and every reconnect. A model prompt, a tool response or a server capability flag is never the source of the decision.
5. **No downgrade.** HTTPS never falls back to HTTP. A redirect to a different scheme or host is a new path decision.

## Step 0. Inventory (read-only; write `docs/PQ_INVENTORY.md`, then stop and report)

1. Every place the client opens a connection to a model server: plain requests, streaming (SSE or WebSocket), reconnect and retry code.
2. How local hosts are discovered, paired and stored, and what credential is sent to them.
3. What address the local server binds to, on each platform.
4. How the app reads VPN state today, and whether the active tunnel's subnet and service-discovery entries are available.
5. Whether an SDK, API or MCP surface exists for agents, and where a status field would fit.

## Shared contract (identical in all five work orders)

Keys, signatures and sealed blobs are standard base64 with padding unless stated. WireGuard keys use the same encoding as a WireGuard config file.

**C1. Node PQ capability.** Sent as `capabilities.pq` in the node `hello`, served unchanged in the gateway's node record, and shown in node `/api/v2/status`:

```json
"pq": {
  "v": 1,
  "psk_recipient": "age1pq1...",
  "psk_recipient_sig": "<Ed25519 signature>",
  "api_tls_spki_sha256": "<lowercase hex>"
}
```

- The signature is plain Ed25519 by the node's libp2p identity key (the key embedded in `node_id`) over the UTF-8 bytes of `"erebrus-pq-v1\n" + node_id + "\n" + node_wg_public_key + "\n" + psk_recipient`.
- A node is **PQ-capable** when `psk_recipient` is present and `psk_recipient_sig` verifies. The gateway and the client each verify it.
- `api_tls_spki_sha256` is the SHA-256 of the node API certificate's SubjectPublicKeyInfo. It is independent of PQ capability and may appear without the recipient fields.

**C2. Sealed PSK.** One additive field in the existing peer upsert body, relayed unchanged client → gateway → node:

```json
"wg_psk_sealed": "<an age v1 binary file encrypted to psk_recipient only>"
```

The plaintext inside the age file is exactly this JSON:

```json
{"v":1,"psk":"<32 bytes>","client_wg_public_key":"...","node_wg_public_key":"...","node_id":"...","exp":1765584000}
```

- The client generates `psk` from the OS CSPRNG, one per upsert, and sets `exp` to now + 5 minutes (Unix seconds). The node accepts an `exp` that is in the future and at most 10 minutes ahead.
- `wg_psk_sealed` and `wg_preshared_key` are mutually exclusive. `wg_preshared_key` keeps its current behaviour.
- The gateway forwards `wg_psk_sealed` only to a PQ-capable node. Otherwise it returns `PQ_UNAVAILABLE`.
- The node rejects any mismatch or expiry. For a sealed peer it never returns the PSK, and the bundle carries `wireguard.psk_mode: "sealed"`. The field is absent for other peers.
- A completed WireGuard handshake is the confirmation that both ends hold the PSK.
- The node reports its count of sealed peers as `load.wg_peers_pq` in `heartbeat`.

**C3. Workspace policy** (gateway → clients):

```json
{"policy_version":1,"quantum_mode":"preferred","require_sealed_drop":false,"allow_local_plaintext":true}
```

- `quantum_mode` is `preferred` (default) or `required`.
- Under `required`: VPN peers must use a sealed PSK; new Drop sends and uploads must be `hybrid_sealed`; remote AI requests go only over a `pq_tunnel` path. Anything else is blocked, never downgraded.
- `require_sealed_drop` applies the Drop rule on its own, in either mode.
- `allow_local_plaintext` governs unsealed content to an explicitly paired device on the local network: AI requests, and Drop sends that are not sealed. Loopback is always allowed. When false, those are blocked with `LOCAL_PLAINTEXT_DISABLED`.
- A client that cannot refresh policy keeps enforcing its cached copy and reports `POLICY_STALE`. Stale never means weaker.

**C4. Labels.** The only strings used in UIs, logs and exports:

- VPN: `pq_psk`, `classical`, `blocked`
- Drop object: `hybrid_sealed`, `legacy_encrypted`, `plaintext`. Drop uploads declare one of these as `object_protection`.
- Path: `pq_tunnel`, `tunnel` (classical WireGuard), `public_tls`, `local_plaintext`, `blocked`

**C5. Reason codes.**

- `PQ_UNAVAILABLE`: a PQ-protected path is required or requested, and the node, tunnel or platform cannot provide it.
- `SEALED_REQUIRED`: policy requires a sealed PSK or a sealed Drop object, and the request is not sealed.
- `LOCAL_PLAINTEXT_DISABLED`: policy forbids unsealed content to local devices.
- `NOT_PAIRED`: the local device is not explicitly paired, or its pinned key changed.
- `INSECURE_TRANSPORT`: plain HTTP to a non-local destination, or a redirect that downgrades the scheme.
- `POLICY_STALE`: policy could not be refreshed; the cached copy is being enforced.

**C6. Claim boundary.** Key delivery is post-quantum; authentication (WireGuard keys, node identity, TLS certificates) is classical. The gateway is trusted to name the right node. `pq_tunnel` describes this device's hop to the node; the exit node and the inference host see plaintext. File names and sizes of sealed Drop objects stay visible. No FIPS claim.

**C7. Order across repos.**

1. Gateway G1, G2, G3.
2. Node N1, N2, N3.
3. VPN V1, V2. Drop D1 to D3 can start once the V1 bridge exists.
4. Gateway G4, then VPN V3, AI A1 to A3, Drop D4.
5. Gateway G5, node N4, VPN V4.

## Work, in order

### A1. Path selector

One function, called before every connection and reconnect:

```
selectPath(destination, policy, vpnState, pairedHosts) -> { path, allowed, reason }
```

| Destination | `path` | `preferred` | `required` |
| --- | --- | --- | --- |
| Loopback | `local_plaintext` | allowed | allowed |
| Paired LAN host, `allow_local_plaintext` true | `local_plaintext` | allowed | allowed |
| Paired LAN host, `allow_local_plaintext` false | `blocked` | `LOCAL_PLAINTEXT_DISABLED` | `LOCAL_PLAINTEXT_DISABLED` |
| Unpaired LAN host | `blocked` | `NOT_PAIRED` | `NOT_PAIRED` |
| Address inside the active tunnel's subnet, VPN label `pq_psk` | `pq_tunnel` | allowed | allowed |
| Address inside the active tunnel's subnet, VPN label `classical` | `tunnel` | allowed | `PQ_UNAVAILABLE` |
| Public HTTPS endpoint | `public_tls` | allowed | `PQ_UNAVAILABLE` |
| Public HTTP endpoint, or a redirect to one | `blocked` | `INSECURE_TRANSPORT` | `INSECURE_TRANSPORT` |

- Read the VPN label and tunnel subnet from the VPN component's live state.
- If the tunnel drops mid-stream, cancel the stream. Do not resume on another path without a new decision.
- If policy is `required` and cannot be refreshed, keep enforcing the cached copy and surface `POLICY_STALE`.
- Unit-test the table exhaustively, including IPv6, redirects and DNS answers that change between decision and connect (decide on the resolved address that is actually dialled).

Accept: offline LAN inference and streaming work with no TLS and no gateway; an unpaired host is refused; `required` sends no request bytes on a failed check; a VPN drop cancels the stream; time-to-first-token on local paths is unchanged.

### A2. Local server and credential hygiene

Only what the path selector depends on:

- Bind the local server to loopback, or to the interface the user selected. Not to all interfaces by default.
- Never send a gateway token, workspace credential or third-party model API key to a `local_plaintext` destination. Use the existing pairing credential, scoped to that host.

Accept: a port scan from another network shows the port closed; a captured local request contains no gateway or workspace credential.

File anything else found in Step 0 (CORS, DNS rebinding, request limits) as separate issues. It is not part of this branch.

### A3. Agent-readable status

- Add the `selectPath` result to the existing SDK or API response metadata, and to MCP only if an MCP surface already exists: `{ "path": "...", "policy_satisfied": true, "reason": null, "policy_version": 1 }`.
- The value is computed for the connection actually used and is recomputed on reconnect.
- Document in one paragraph that this is connection evidence from the client, not attestation of the inference host.

Accept: an agent receives `PQ_UNAVAILABLE` and no payload is sent when policy is `required` and no `pq_psk` tunnel is up.

## Out of scope

TLS for local inference, reading TLS key-exchange groups, a new proxy or sidecar, a trusted-network list, hardware attestation, a new agent platform or RAG service, changes to the inference runtime, model catalogue or OpenAI-compatible endpoints.

## Report back per PR

Files changed, test commands and output per platform, baseline vs new time-to-first-token on a local model, unresolved risks. Stop and ask before changing the shared contract.
