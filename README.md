# kong-blood: Kong's proxy path, rewritten in Blood

**Not a full Kong rewrite.** Kong Gateway is about 114k lines of Lua. This is a DB-less subset of the
request path (`gw/`, about 750 lines of Blood) that reads the same `kong.yml`.

## Results (2026-12-27)

Mean of 2 rounds, 15 s each, `wrk`, keep-alive, 4 workers per gateway. No non-2xx or socket errors.

| Scenario | Conns | Kong 3.9 req/s | Blood req/s | Blood vs Kong | Kong p99 | Blood p99 |
|---|--:|--:|--:|--:|--:|--:|
| plain proxy | 64 | 111,801 | 137,906 | 1.23x | 1.03 ms | 0.70 ms |
| plain proxy | 512 | 106,763 | 152,622 | 1.43x | 8.50 ms | 4.46 ms |
| key-auth | 64 | 85,552 | 131,721 | 1.54x | 1.55 ms | 0.80 ms |
| key-auth | 512 | 96,447 | 150,417 | 1.56x | 10.30 ms | 4.72 ms |
| 6 plugins | 64 | 31,425 | 127,286 | 4.05x | 6.65 ms | 0.79 ms |
| 6 plugins | 512 | 38,600 | 130,426 | 3.38x | 38.89 ms | 5.18 ms |
| load balanced | 64 | 111,133 | 130,010 | 1.17x | 1.04 ms | 0.77 ms |
| load balanced | 512 | 109,765 | 143,413 | 1.31x | 7.97 ms | 4.97 ms |
| TLS, plain proxy | 64 | 94,669 | 84,416 | **0.89x** | 1.46 ms | 1.12 ms |
| TLS, plain proxy | 512 | 86,238 | 84,851 | **0.98x** | 12.96 ms | 8.19 ms |
| TLS, 6 plugins | 64 | 28,550 | 78,362 | 2.74x | 7.40 ms | 1.15 ms |
| TLS, 6 plugins | 512 | 32,963 | 77,127 | 2.34x | 46.61 ms | 8.87 ms |
| new TLS handshake per request | 64 | 4,232 | 3,376 | **0.80x** | 7.06 ms | 13.17 ms |

- **TLS:** Blood loses its lead on the plain TLS proxy (about 40% slower than its own cleartext).
  Both negotiate TLS 1.3, AES-256-GCM, x25519, the same P-256 certificate.
- **Handshake row is inconclusive for capacity:** neither gateway used much more than 1 of 4 cores,
  so something else limited it. Only the latency difference is worth noting.
- **Memory:** Kong about 600 to 640 MiB, Blood 34 to 56 MiB. CPU about 400% for both, except handshakes.
- Upstream alone served about 650k req/s. Raw data: `bench/results.csv`.
- Measured after the parity work below; Blood's throughput stayed within 7% of the earlier run.

"6 plugins" = key-auth, ip-restriction, rate-limiting (local), correlation-id, request- and
response-transformer.

## How much to trust it

- Blood does less per request. Kong runs a general plugin runtime with phases, contexts, a PDK and
  log hooks. Much of the plugin gap is likely that rather than the language.
- One Mac (arm64), Docker Linux VM, no CPU pinning (the runtime ignores `cpuset`), other programs
  running. Treat ratios as indicative and absolute numbers as local.
- Loopback network, tiny responses, HTTP/1.1 only. No large bodies, many routes or reloads.
- Measured against the `kong:3.9` image, not a build of this repo's `master`.
- Blood is pre-alpha and its TLS is unaudited: **not for production**. A runtime trap in a handler
  exits the whole process.

## What is implemented

- Routes by path prefix, method and host; `strip_path`, `preserve_host`, `protocols`,
  `https_redirect_status_code`; global, service and route plugin scopes; `enabled` on plugins and
  services. Paths are normalised as Kong does before matching.
- `key-auth` (`key_names`, `hide_credentials`, `key_in_header`, `key_in_query`, `run_on_preflight`),
  `ip-restriction` (IPv4 and CIDR), `rate-limiting` (`second` to `year`, `limit_by` consumer or ip,
  local policy, `hide_client_headers`, `error_code`, `error_message`), `request-transformer` and
  `response-transformer` (`add.headers` only), `request-termination` (`status_code`, `message`),
  `correlation-id`.
- Client IP, `X-Forwarded-For/Proto/Host/Port/Path/Prefix` and `X-Real-IP`.
- Upstreams with weighted round-robin targets; on a refused or timed-out connection the next target
  is tried (`retries`). `connect_timeout` and `read_timeout`.
- TLS termination (TLS 1.3, one certificate).

**Any other setting is refused at startup**, so a config cannot load with a protection silently
missing. The exceptions are `tags`, `_transform`, `_format_version`, `instance_name`,
`fault_tolerant` and `generator`, which change nothing here.

## Parity

`bench/parity.sh` sends the same requests to both and compares status, body, plugin headers and
sizes: 94 checks, 91 match. The three differences:

| Case | Kong | Blood | Why |
|---|---|---|---|
| Client sends `X-Consumer-Username` to an open route | forwards it | strips it | deliberate |
| Path containing `%2F` | forwards it | 400 | the HTTP library rejects encoded slashes |
| `426` for an https-only route | has `Upgrade` header | no `Upgrade` header | the library drops it |

Known differences the script does not check:

- Request bodies are held in memory and capped at 128 MiB. Kong spills to disk, with no cap.
- Rate counters are never evicted. Kong's local counters expire.
- Retries cover failures to connect only, and only to a different target. Kong also retries the
  same target and on other upstream errors.
- With several `rate-limiting` windows full at once, which one `Retry-After` names follows the order
  `second` to `year`; Kong's follows Lua table order.
- A redirect from an https-only route has an empty body; Kong sends a small HTML page.
- No `Via` header (Kong ran with `headers = off`). Kong's error bodies also carry `request_id`.
- Kong sends `X-Consumer-ID` to your service; Blood does not. A credential with no `id` in the file is
  identified as `<username>-credential`, where Kong generates a UUID.

## What is missing

Admin API, database mode, clustering, other plugins, consumer-scoped plugins, health checks, other
balancing algorithms, TLS to upstreams, SNI certificate selection, TLS 1.2, `trusted_ips`, IPv6,
HTTP/2, gRPC, WebSocket, TCP streams, logging and metrics, regex routes and hosts with wildcards or
ports, header and SNI route matching, Lua custom plugins.

## Library changes

`vendor/http` is Blood's `pkg/http` at `v0.0.25` (MIT) with four changes, all in
`vendor/kong-blood.patch`: the client socket is exposed (`peer_fd`), a proxy may send its own `Host`,
upstream failures answer with Kong's JSON bodies, and failed connections try a fallback request.

## Run

```sh
blood test gw/
cd bench && sh gen-cert.sh && docker compose up -d --build
sh parity.sh                 # same requests to both; exits 1 because of the three differences
./bench.sh > results.csv     # about 30 minutes
docker compose down
```
