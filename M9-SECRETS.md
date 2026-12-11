# M9: secret substitution

Goal: an API key given to forkd never exists inside a sandbox (disk, memory, environment, snapshots), yet an agent in the sandbox can use it. This is what README's "Secret substitution" row and the Security table already promise; LIMITS.md says "API keys passed into a sandbox are visible inside it". It also makes setup snapshots safe to keep between Harbor jobs, which is the reason to build it now (HARBOR.md step 7).

## Why not a base URL or a hash

- A hash can't authenticate: the API needs the real key, and a hash the server accepted would itself be a key.
- Pointing the agent at a plain-HTTP base URL that forkd upgrades to HTTPS was tested (2026-12-11, Claude Code 2.1.336, fake key, local listener): with `ANTHROPIC_BASE_URL=http://...` and the guest's proxy variables set, Claude Code still opened `CONNECT api.anthropic.com:443` tunnels for its other calls, which forkd can't see into. Any secret-bearing call over a tunnel would need the real key inside the VM.
- So forkd terminates TLS, but only for hosts named with a secret, and swaps the key in on the way out.

## Design

1. **CA on the host.** `forkd` creates a CA once (`~/.forkd/ca/`, key mode 0600, never shared into a VM) with `/usr/bin/openssl` (LibreSSL, ships with macOS; no new dependency). Leaf certificates per secret host, signed by it, made on demand and cached.
2. **Secrets live in the daemon's memory only.** `forkd create ... --secret NAME[=host]` (default host from a small built-in table: `ANTHROPIC_API_KEY` -> `api.anthropic.com`, `OPENAI_API_KEY` -> `api.openai.com`) reads the value from the caller's environment and hands it to the daemon over its socket (mode 0600). The daemon keeps `{sandbox: [(name, host, placeholder, value)]}` in memory; nothing is written to `meta` but the name and host. The placeholder is random per sandbox (`forkd-ph-<32 hex>`), made by the daemon. Forks get fresh placeholders. A daemon restart forgets every secret: sandboxes must be re-created or re-registered (stated in LIMITS.md). Secrets need the daemon; a cold run refuses a sandbox with secrets.
3. **The value never reaches the guest.**
   - `forkd run --env K=V`: if V equals a registered secret's value for that sandbox, forkd sends the placeholder instead (this covers Harbor, which passes the key from `--env-file` in every exec's environment). The sandbox's environment gets `NAME=<placeholder>` by default.
   - The host side never writes the value to `network.log`, `console.log` or any file.
4. **TLS termination for secret hosts only.** A `CONNECT host:443` for a host with a secret in that sandbox is not tunneled: the proxy completes TLS with the guest itself using the leaf certificate (Network.framework TLS listener on loopback, ALPN `http/1.1` only so requests stay parseable), opens its own verified TLS connection to the real host, and relays HTTP/1.1 requests one by one. In each request's **headers only** (`x-api-key`, `authorization`), the placeholder is replaced by the value. Bodies are never rewritten: a key substituted into a body could be echoed back by the model into the VM. Every other host stays an untouched tunnel. All existing checks (allowlist, public address, request shape, smuggling rules) apply before any of this.
5. **The guest trusts the CA.** At boot, `init` adds the CA certificate (only the certificate) to the guest's trust store and sets `SSL_CERT_FILE`, `NODE_EXTRA_CA_CERTS` and `REQUESTS_CA_BUNDLE` for commands, when the sandbox has secrets.
6. **Spending limit.** Optional per-sandbox cap on requests through a secret (`--secret-max-requests`), so a runaway or prompt-injected agent can't spend without bound.

## Harbor

`forkd_env.py` creates sandboxes with `--secret ANTHROPIC_API_KEY`; Harbor keeps passing the real key in exec environments and forkd swaps it at the boundary. Setup snapshots then hold only a placeholder that died with its sandbox, so they can outlive the job: cross-job reuse (keyed by task image + agent config + installed agent version) is the next step after this one, not part of it.

## Done when (each is a test that fails before the change)

- The real key appears nowhere in a sandbox after a real Claude Code run through Harbor: byte scan of `root.img`, the workspace, `network.log`, `console.log`, and the guest's `/proc/*/environ`.
- A request with the placeholder to the secret host reaches the server with the real key (test server with a test CA in `tests/escape`), and the guest sees the placeholder in any echoed header.
- The placeholder sent to any other host is not substituted; a body containing the placeholder is not substituted; a wrong or old placeholder is not substituted; a fork's placeholder is not the parent's.
- A `CONNECT` to a secret host on a port other than 443, or after the allowlist forbids it, is refused as before.
- A guest can't get the CA private key (not in any shared path; scan as above).
- All existing escape tests pass; `make test`, `image-test`, `mcp-test`, `keep-test` pass.
- A real Claude Code trial through Harbor passes with `--secret` (Haiku, about $0.01).

## Order

1. CA + leaf certificates, daemon secret registry, `--secret` and the `--env` swap (no TLS yet): test that no value reaches the guest.
2. TLS termination and header substitution against a local test server: substitution and refusal tests.
3. Guest trust (`init`), then the Harbor run and the byte scans.
4. README/LIMITS updates (M9 checked, the visible-keys limit closed, new limits: daemon restart forgets secrets, HTTP/1.1 only to secret hosts, header-only substitution).

## Risks

- forkd gains a TLS server and a CA: a leaked CA key would let someone intercept a guest's TLS to any host. Mitigations: key 0600 under `~/.forkd/ca`, never in a shared path, the guest trusts the CA only when the sandbox has secrets, and termination happens only for secret hosts.
- Clients that pin certificates or speak only HTTP/2 to the secret host will fail through the proxy (fail closed, not open).
- New code in the proxy, the most security-sensitive part of forkd: review it line by line and run the escape suite with and without secrets.

## Status: built (2026-12-11)

Steps 1 to 4 and the docs are done and tested (`tests/escape/secrets.sh`, run by `make escape-test`, 100 checks; the Ubuntu and Debian image checks are in `tests/image/run.sh`).

**Real trial, 2026-12-11:** Claude Code (Haiku 5.5) on `regex-log` through Harbor with `--secret ANTHROPIC_API_KEY`, build `b682389`: reward 1.0, $0.0067. `network.log`: every api.anthropic.com connection `TLS terminated for secret ANTHROPIC_API_KEY`, one header substitution per request. A byte scan for the real key (`tests/scan.py`, counts only; a planted copy in a control file is found) found 0 occurrences in the sandbox's 10 GB root image, its workspace, `network.log`, `console.log`, `meta`, every guest process's environment (where `ANTHROPIC_API_KEY` held a `forkd-ph-` placeholder), the daemon log, the Harbor job directory and the whole `FORKD_HOME`.

**Review:** an adversarial review (Opus, attacks run against the test and shipped builds) found secrets surviving `forkd rm` and coming back under a reused name (High, proven), scrub gaps for compressed and split echoes, a daemon crash on non-UTF-8 input, a racing local client on the loopback TLS listener, overlapping values, and dropped pipelined bytes. All fixed with regression tests (`e30cc84`..`bbd00ef`): secrets are bound to a random `secretid` in meta, so a re-created name or a lost drop gets nothing. A second review of the fixes confirmed them and found three more (a response withheld when its last byte could start a value, the listener port filter beatable by address reuse, a checkpoint fork picking up a re-created source's secrets), fixed in `399e280`..`97bffef`. The real trial then found that the guest's CA bundle was built once, before Harbor installs `ca-certificates`, leaving it without public roots; it is now rebuilt when the system bundle changes (`b682389`).

What differed from the plan:

- **The CA reaches the guest with each command, not at boot.** A warm VM boots before any sandbox is assigned to it, so `init` can't know at boot. The client sends the CA certificate as `FORKD_CA_PEM` in the exec payload, and `init` installs it and removes the variable. The effect is the one planned: only sandboxes with secrets get the CA and the three variables (plus `CURL_CA_BUNDLE`).
- **The CA is bundled, not merged into the system store.** `init` writes `/etc/forkd/ca-bundle.pem` (system bundle plus the CA) and points the variables at it. Programs that read only the system store fail closed.
- **RSA, not EC, for the CA and leaves.** LibreSSL's EC keys carry explicit curve parameters that guest OpenSSL rejects, its default digest is SHA-1, and Security.framework aborts importing an EC key from a LibreSSL PKCS#12.
- **Placeholders are as long as the value** (`forkd-ph-` plus random hex), not a fixed 32 hex. That lets the proxy turn an echoed value in a response back into the placeholder without changing any length. Values must be 32 to 4096 printable characters.
- **The swap covers argv and `--cwd` as well as `--env`**, and replaces the value anywhere inside a string (`Bearer <value>` works).
- **The swap is a daemon round trip.** The client asks the daemon (`swap`) because only the daemon holds values; the same line protocol carries `secret`, `secretfork` and `secretdrop`. `forkd rm` drops a sandbox's secrets from memory.
- **Responses are scrubbed**, which the plan implied ("the guest sees the placeholder in any echoed header") but didn't spell out.
- **The upstream connects to the address that passed the public-address check**, with the host name only for certificate verification, so a second DNS answer can't redirect it.
- **Test-only upstream:** a `-DFORKD_TESTING` build reads `FORKD_TEST_UPSTREAM` and `FORKD_TEST_CA`; the shipped binary has neither.
- **Not built:** the spending limit (`--secret-max-requests`), which the plan marked optional.
