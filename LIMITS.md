# Known limits

Everything forkd can't do yet, or does in a simple way that will need replacing. Each item says why it matters and the likely fix. Tick an item when it's fixed, and note the commit.

Last updated 2027-01-01 (CI and the example agent added); on 2026-12-30 every entry was read against the code, and the ones it no longer matches ticked or reworded. All of "Fix first" is done.

## Fix first

These block real use or are already broken:

1. ~~**Guest build is broken on a fresh clone.**~~ Fixed: the kernel package is downloaded by a pinned version and checksum (it was first looked up in Alpine's package index).
2. ~~**The VM only has busybox.**~~ Fixed: a read-only root disk with Node, npm, git, Python, bash.
3. ~~**`diff` and `merge` ignore `.gitignore`.**~~ Fixed: both sides are snapshotted with `git add -A`, which applies ignore rules.
4. ~~**Two `run`s on the same sandbox at once aren't prevented.**~~ Fixed: per-sandbox and store-wide `flock` locks.
5. ~~**Nothing is ever deleted.**~~ Fixed in M4 step 5: `forkd rm` and `forkd gc`.

---

## Guest build (`build-guest.sh`, M2)

- [ ] **The MIT license (2026-12-30) covers forkd's own code, not the guest** that `make guest` builds on your Mac: the Linux kernel, Debian's packages and Node keep their licenses. Nothing from them is in the repo; shipping a built guest would mean shipping their notices and sources too.
- [ ] **The pinned kernel package can disappear.** Alpine drops old builds, and a fresh clone then needs `KERNEL_VERSION` and `KERNEL_SHA256` bumped in `build-guest.sh` (it says so). For a while the version was read from Alpine's index instead; it has been pinned again since 2026-12-12 (78727cd). A package already in `guest/` is reused.
  *Fix:* host the exact package we tested (e.g. as a GitHub release asset), or build our own kernel (below).
- [x] **Builds followed whatever Alpine published.** Fixed 2026-12-12 (78727cd): the kernel is pinned by checksum, the Docker images by digest, apt by snapshot date and Node by checksum. What `apk add` installs to compile `init` and copy busybox still follows Alpine 3.24, and rebuilds aren't byte-identical (see "Guest root").
- [x] **Downloads weren't verified.** Fixed 2026-12-12 (78727cd): the kernel package and Node are checked against SHA-256 checksums in `build-guest.sh`, and the build stops on a mismatch.
- [ ] **Alpine `v3.24` is hard-coded.** When it reaches end of life it stops getting kernel updates. (The root disk is Debian since 2026-12-12; this is about the kernel and busybox.)
  *Fix:* move with Alpine releases, or our own kernel.
- [ ] **Needs Docker Desktop running** to compile `init` and fetch busybox.
  *Fix:* cross-compile with `zig cc` or a musl cross toolchain; download the busybox package directly like the kernel.
- [ ] **Generic Alpine kernel, not a minimal one.** It's 35 MB uncompressed and needs 14 modules loaded at every boot (vsock ×3, fuse, virtiofs, virtio_blk, ext4 + jbd2, mbcache, crc16, overlay, rng-core, virtio-rng, loop).
  *Fix:* custom kernel config with exactly the needed virtio drivers built in, no modules. Should also cut boot time.
- [ ] **Guest files must sit next to the `forkd` binary** (`guest/Image`, `guest/initrd`, `guest/rootfs.img`). Moving or installing the binary elsewhere breaks it.
  *Fix:* an install location (e.g. `~/.forkd/guest`) or embed paths at build time.
- [ ] **The root image is rebuilt only when its Dockerfile in `build-guest.sh` changes**, and that fixes apt to a snapshot date, so Debian's security updates come in only when someone moves the date (see "The pins age").
- [ ] **Module dependency resolution is a shell/awk loop** reading `modules.dep`. Fine for 14 modules; fragile if the list grows.
  *Fix:* goes away with a custom kernel that has these built in.

## Guest (`init/init.c`, M2–M3)

- [x] **Only busybox inside the VM.** Fixed: `guest/rootfs.img` (Alpine + Node, npm, git, Python, bash, coreutils, make) is attached read-only to every VM; `init` layers an in-memory overlay on top and switches into it. (Since then the root is Debian, 78727cd, and the overlay writes to the sandbox's own image, 2da307a.)
- [ ] **No compiler.** gcc isn't in the root image, so npm packages with native code and Python C extensions can't build.
  *Fix:* add `build-essential`, or per-project images.
- [ ] **Fixed tool set.** Every VM starts from the same packages; installs are per sandbox (below).
- [x] **Installs outside `/workspace` didn't persist.** They went into an in-memory overlay and were gone when the VM stopped. Fixed 2026-12-21: the root overlay's writable layer is the sandbox's own ext4 image (`deps/root-upper.img`, a clone of a sparse 4 GB template from `build-guest.sh`), loop-mounted at the first command, so `npm i -g`, `apt-get install`, `/tmp` and the home folder survive a VM stop, go with a fork or checkpoint, and go away with `rm` (`tests/persist`).
- [ ] **Writes outside `/workspace` still hold VM memory while the VM runs.** They now land on the sandbox's image, but the VM keeps the pages it touched: 200 MB written to `/var/tmp` leaves an idle VM at 342 MB, against 335 MB with the old RAM layer (PERF.md, "Root writes on a per-sandbox image"). Stopping the VM gives it back without losing the files.
- [ ] **A sandbox's root image only grows.** Deleting files frees space inside the image but not on the Mac; it's at most 4 GB per sandbox, and a write past that fails with "no space".
  *Fix:* mount the image with `discard`, if a loop device over virtio-fs passes it on (see "Disk limit").
- [ ] **git's ownership check is turned off** (`safe.directory = *` in the image), because the workspace appears owned by root inside the VM. Fine inside a sandbox, but worth knowing.
- [ ] **Commands run as root**, with `HOME=/root` and Debian's usual `PATH`.
  *Fix:* run as an unprivileged user.
- [x] **No way to pass environment variables or a working directory.** Fixed: `forkd run`/`shell` take `--cwd DIR` and `--env KEY=VALUE` (repeatable), applied after init's own environment so they win over image `ENV` and `WORKDIR`. A bad `--cwd` fails the command with exit 127. They apply to that command only. Gaps: `forkd mcp`'s `forkd_run` has no cwd or env arguments; the whole command line, env included, is capped at the 64 KB frame size and 256 entries.
- [ ] **`run` has no stdin.** The command's stdin is `/dev/null`, so `forkd run a1 -- cat < file` reads nothing.
  *Fix:* forward host stdin with `MSG_STDIN` (already exists for `shell`) plus an end-of-input message.
- [ ] **Background processes hang `run`.** `sh -c 'sleep 100 &'` keeps the output pipes open, so `run` waits for it.
  *Fix:* stop reading when the main process exits. The command has its own process group, but that is only killed when the client goes away. Until then, redirect its output (see "One VM per sandbox").
- [x] **No zombie reaping.** Fixed 2026-11-24 (4bd17b5): `init` reaps orphans each time round its main loop, so between commands.
- [ ] **One command at a time in a VM.** `init` keeps up to 32 connections open (60be08b) but runs one command and then the next, so a second command waits.
  *Fix:* `fork` per command.
- [ ] **stdout and stderr can reorder** relative to each other in `run`, because they travel through separate pipes. The Python API's `step()` joins them inside the VM instead.
  *Fix:* timestamps or sequence numbers if anything ever depends on exact order.

## Protocol (`proto.h`, M2)

- [ ] **No version or handshake.** A host and guest built from different commits could silently misread each other.
  *Fix:* a `MSG_HELLO` with a protocol version as the first frame.
- [ ] **Native byte order.** Works because host and guest are both little-endian ARM.
  *Fix:* fixed little-endian encoding if a different guest architecture is ever added.
- [ ] **64 KB command limit.** The whole `argv` of a command must fit in one frame.
  *Fix:* fine for now; split across frames if it ever matters.

## Host and VM lifecycle (`forkd.m`, M2–M3)

- [x] **Every `run` cold-boots a fresh VM.** Fixed when `forkd daemon` is running: it keeps booted VMs ready and hands one over per `run`/`shell` (30–60 ms end to end vs ~250 ms cold). Without a daemon, `run` still cold-boots.
- [x] **Fixed VM size.** Fixed: `forkd create --cpus N --memory MB` stores the size in `meta`; both are checked against what Virtualization.framework allows on this Mac. Gaps: the size is fixed at create (no resize), and a sandbox with a non-default size gets a dedicated VM like an image sandbox: no warm pool (~250 ms first run, then kept). `fork` and `checkpoint` carry the size since 2026-12-04 (d777dd6).
- [x] **Blocking I/O on the main thread** kept VM callbacks from firing until `run` ended. Fixed 2026-11-24 (dee6609): a `run` without the daemon has its VM on a queue of its own, and the daemon only hands connections over and never streams.
- [ ] **Hard-coded 5 s connect timeout** (50 tries × 100 ms) while waiting for the guest to listen; the daemon has the same 5 s (100 tries × 50 ms).
  *Fix:* make it configurable, or have the guest connect to the host when ready.
- [ ] **`console.log` is overwritten each time a VM boots for the sandbox**, which without the daemon is every run. A VM from the pool logs to `~/.forkd/pool` instead (see "Daemon and warm pool").
  *Fix:* per-boot logs, or append with a header.
- [x] **No network at all.** Fixed in M5: HTTPS to allowlisted hosts through forkd's proxy.

## Network (M5)

- [x] **HTTPS only.** Partly fixed: the proxy now also forwards plain HTTP (`METHOD http://host/path`, as `apt` and `curl` send it) to an allowlisted host, under the same allowlist, public-address check and `network.log`. `--allow-host '*'` allows any public host; localhost and private addresses are still refused. Still refused: SSH (so `git@github.com:` remotes), UDP, and ports other than 443 (CONNECT) and 80 (HTTP). HTTP keeps one upstream connection per client connection while the requests stay on the same host (the `Host` header is rewritten to the checked host, and each request head is capped at 64 KB). A request for a different host on that connection isn't forwarded: the proxy lets the server finish the earlier responses (for at most 30 s), closes, and the client must reconnect, which goes through the full check. To keep the proxy and the server agreeing on where each request ends, request bodies must use `Content-Length`: `Transfer-Encoding` (so chunked uploads), repeated or malformed `Content-Length`, and headers with a bare CR/LF or a space before the colon are refused with 400. Plain HTTP is unencrypted on the host's network; allowing a host allows both schemes.
  *Fix for the rest:* the userspace network stack in M8, with per-protocol rules.
- [ ] **Programs must honour `HTTPS_PROXY`.** curl, git, npm, pip, Node (`NODE_USE_ENV_PROXY=1` is set) and Claude Code do. A program that ignores it simply can't connect (fails closed, not a leak).
  *Fix:* M8 gives the VM a real (filtered) network interface, so no proxy settings are needed.
- [ ] **An allowlisted host can still receive data.** Allowing a host allows anything sent to it; an agent could exfiltrate through an allowlisted API. This is in the README's threat model, but worth repeating.
- [ ] **Private addresses are always refused**, even if you'd want them (a company-internal registry, a dev server on your Mac). There's no opt-in.
  *Fix:* an explicit `--allow-private <host>`.
- [ ] **No upstream proxy support.** forkd connects directly, so it won't work behind a corporate proxy.
- [ ] **`FORKD_HTTP_CACHE=host:port` (off by default) sends plain-HTTP requests to a cache.** Set in the environment of `forkd daemon` (or `forkd run`), it makes the proxy connect to that address instead of the target for plain HTTP, and forward the request as `GET http://host/path` so the cache can serve it. Every check still runs first: allowlist, port 80, malformed-header refusal, and the target must still resolve to a public address (so localhost and private targets are refused, not sent to the cache). The cache address is the one private destination allowed, and only because the operator set it. HTTPS (CONNECT) is unchanged and bypasses the cache. What it allows: any sandbox whose allowlist permits a host can make plain-HTTP requests that the cache fetches on its behalf, from wherever the cache can reach. This is safe only with a cache restricted to fixed mirrors, like `bench/harbor/aptcache` (apt-cacher-ng with `ForceManaged: 1`, remap rules for three Ubuntu/Debian hosts, no `PassThroughPattern`). A general forward proxy there would let a sandbox reach the host's LAN through the cache. Cached files are shared between sandboxes. A malformed value makes forkd exit at startup.
- [ ] **No connect timeout or limits.** A slow upstream holds a thread until the OS gives up (~75 s); every open connection holds a thread blocked in `poll`; there's no bandwidth or connection-count limit.
  *Fix:* non-blocking relay on one queue, timeouts, per-sandbox limits.
- [ ] **`*.example.com` doesn't match `example.com` itself.** Add both if you need both.
- [ ] **No command to change a sandbox's allowlist** after `create` except editing `allow=` in its `meta` file; `run --allow-host` only adds for one run.
  *Fix:* `forkd allow <sandbox> <host>` / `--remove`.
- [ ] **`network.log` grows forever.**
  *Fix:* rotate it, or let `gc` trim it.
- [x] **API keys passed into a sandbox are visible inside it.** Fixed in M9: `forkd create --secret NAME[=host]` keeps the value in the daemon's memory, the sandbox gets a random placeholder as long as the key, and the proxy ends TLS for that host only to swap it into the `x-api-key` and `authorization` headers. Gaps are listed under "Secrets (M9)" below.

## Secrets (M9)

- [ ] **A daemon restart forgets every secret.** Values live only in the daemon's memory, so a sandbox created with `--secret` is refused (`run` says to create it again) until it is re-created. Nothing is written to disk on purpose; the cost is that setup snapshots hold only a placeholder that died with its daemon.
  *Fix:* a `forkd secret <sandbox>` command that re-registers from the caller's environment.
- [ ] **Secrets need the daemon.** `create --secret` and every `run` of a sandbox with secrets are refused without one: a cold run would have nowhere safe to keep the value.
- [ ] **Only HTTP/1.1 reaches a secret host.** The proxy offers ALPN `http/1.1` only; a client that speaks only HTTP/2 to that host fails the handshake (closed, not open). Requests with `Transfer-Encoding` (chunked bodies) or `Upgrade` (WebSocket) are refused inside the tunnel, under the same smuggling rules as plain HTTP.
- [ ] **Substitution is headers only.** The placeholder becomes the value in `x-api-key` and `authorization` and nowhere else: not in other headers, the URL, or a body. A client that puts its key in a body or query string is not served. Bodies are never rewritten on purpose, so the model can't be handed the value by echoing it.
- [ ] **Clients that pin certificates, or ignore `SSL_CERT_FILE`, `REQUESTS_CA_BUNDLE`, `CURL_CA_BUNDLE` and `NODE_EXTRA_CA_CERTS`, fail closed** to a secret host (the handshake with forkd's certificate fails and `network.log` says so). The CA is installed as a bundle next to the system one, not in it, so a program that reads only the system store won't trust it.
- [ ] **Response scrubbing is a best-effort backstop, not a guarantee.** A plain copy of the value in a response (a server that echoes headers) is turned back into the placeholder, including when a read ends partway through it: forkd sends `Accept-Encoding: identity` to secret hosts and holds back any trailing bytes that could start the value for up to 200 ms. A server that pauses mid-value for longer than that sends the first part through unscrubbed. It can't see through a re-encoding: base64, or chunked transfer framing inside the value, or a server that compresses anyway. `--secret` must only name hosts that don't reflect credentials; the default table stays at `api.anthropic.com` and `api.openai.com`.
  *Fix:* none that is reliable; the real defence is the host not echoing the key.
- [ ] **The scrub's hold is a timing signal.** Bytes that match the start of the value are delayed by up to 200 ms (or until the next read), so a hostile server could tell from the delay whether a prefix of the real value was sent. It would have to already know the value.
- [ ] **Only `forkd run`/`shell` arguments, `--env` and `--cwd` are swapped.** A value you write into the workspace yourself, or pipe in, is not recognised. Values must be 32 to 4096 printable characters with no spaces.
- [ ] **The guest holds the CA certificate and the placeholder.** Anything in the VM can use the placeholder against that host while the sandbox lives; the cap on that spend (`--secret-max-requests`) isn't built. A secret host must also be in the sandbox's allowlist or it is refused as before.
- [ ] **One CA for every sandbox, unconstrained, on your disk.** `~/.forkd/ca/ca.key` is mode 0600 in a 0700 directory and never shared into a VM, but anyone who can read it can make certificates the guests trust. Guests trust it only when their sandbox has secrets.
- [ ] **Network.framework can't serve TLS on an fd we already hold**, so each terminated connection goes through a one-shot listener on 127.0.0.1 and a relay thread. The relay socket connects with a port the kernel picks at that moment and the listener keeps only a connection from exactly that port, so another local process can't pose as it and anything else is cancelled. A process of the same user can still find the listener's port (`lsof`) and fill its backlog or connect to it before the proxy does; the proxy's connect or the guest's handshake then fails and the guest is refused (fails closed, nothing is relayed to the intruder).
- [ ] **A checkpoint's secrets need its source to still be the same registration.** Forking a checkpoint copies the secrets only while a live sandbox with the source's name still holds the registration the checkpoint was made under; after `rm` and a re-create under that name, or for a checkpoint made before this check existed, the fork has no secrets and its runs are refused.
- [ ] **Test-only upstream switch.** `FORKD_TEST_UPSTREAM` and `FORKD_TEST_CA` exist only in a binary built with `-DFORKD_TESTING` (see `tests/escape/secrets.sh`); the shipped `forkd-core` contains neither.

## Escape tests (M5)

- [x] **The suite leaned on api.github.com**, which allows 60 unauthenticated requests an hour, so a third run in an hour failed. Fixed 2026-12-12 (9ba21f7): it uses example.com and www.cloudflare.com.
- [ ] **Run by hand** with `make escape-test`, not on every commit. CI needs an Apple silicon Mac with virtualization, and the controls need internet access.
- [ ] **Not covered yet:** resource exhaustion (fork bomb, using all memory; filling the disk is in `tests/disk`), a hostile guest sending malformed vsock frames to the host, and the daemon socket. Secret substitution has its own tests (`tests/escape/secrets.sh`, run by `make escape-test`).

## MCP server (`forkd mcp`, M6)

- [ ] **One request at a time.** If Claude Code calls several tools in parallel, `forkd mcp` handles them one after another, so a long `forkd_run` delays the others.
  *Fix:* handle each `tools/call` on its own thread and write responses as they finish.
- [ ] **No progress while a command runs.** `forkd_run` returns only when the command finishes (or times out); the model sees nothing in between.
  *Fix:* MCP progress notifications with partial output.
- [ ] **Output is capped** at 100 KB per stream and files at 1 MB, to protect the model's context. Truncation is marked in the result.
- [ ] **No interactive shell and no stdin** through MCP; commands run with `sh -c`.
- [ ] **`forkd_write_file` writes text only** (UTF-8) and needs the folder to exist.
- [ ] **File tools can race a running VM.** The path is resolved and checked, then opened with `O_NOFOLLOW` on the last component; a VM swapping a parent folder for a symlink in between could slip past.
  *Fix:* walk the path one component at a time with `openat(..., O_NOFOLLOW)`, or take the sandbox lock.
- [ ] **Only the `tools` capability.** No MCP resources or prompts, and the server accepts whatever `protocolVersion` the client asks for without checking it.

## Daemon and warm pool (M4)

- [ ] **Started by hand.** `forkd daemon` runs in the foreground; nothing starts it at login or restarts it after a crash.
  *Fix:* a launchd agent (`forkd daemon --install`).
- [x] **Warm VMs were single-use:** every `run` got a fresh VM that was destroyed afterwards. Fixed 2026-11-24 (bad01a4): a sandbox keeps its VM between commands (see "One VM per sandbox"). `/tmp` outlasts the VM too since 2026-12-21 (2da307a).
- [ ] **Idle memory cost:** about 140 MB `phys_footprint` per warm VM at the 2 vCPU / 1 GB default (8 idle: 1,119 MB; 989 MB at the old 1 vCPU / 512 MB), and up to 1 GB each once busy.
  *Fix:* shrink the guest (custom kernel, smaller RAM), memory balloon, or scale the pool down when idle.
- [ ] **The pool's size is fixed, and a bigger burst waits for boots.** Since 2026-12-18 (dc2b000) the daemon boots one VM for every waiting client at once, not `--pool` at a time, but each of them still waits for its boot. The pool doesn't learn from demand or shrink when idle.
  *Fix:* grow on sustained demand, shrink when idle.
- [ ] **Pooled VMs log to `~/.forkd/pool/vm-N.log`** (4 files per `--pool` VM, reused in turn), not the sandbox's `console.log`, and nothing says which one a sandbox got.
  *Fix:* include the log path in the hand-off reply.
- [ ] **Changing guest files needs a daemon restart.** Warm VMs were booted from the old `Image`/`initrd`/`rootfs.img`, so after `make guest` the pool serves stale VMs until restarted.
  *Fix:* watch the guest files and recycle the pool when they change.
- [ ] **A silent client can stall the daemon for 5 s.** It reads each request with a blocking read on its only thread, which gives up after 5 s (since 2026-12-11, 151fa7c; before, never). Only your own user can connect (socket is mode 0600).
  *Fix:* non-blocking reads.
- [ ] **A warm VM's first command can wait up to 5 s for its workspace.** The daemon gives a warm VM its workspace share just before the first command, and the share can arrive after the guest mounts `/workspace` (seen in about 1 of 2,500 first commands, more often on a busy host). The guest then mounts again every 10 ms until the share is there; if it isn't after 5 s, the command is refused with exit 127 and says so, rather than running without `/workspace`. Before 2026-12-18 such a command ran in `/` with `/workspace` unreadable ("Connection refused"). `make handoff-test` forces the late share with a test build.
  *Fix:* hand the share over with a reply from the guest once it's mounted, if the framework ever reports when a share change takes effect.
- [ ] **No retry when VMs fail to boot.** If a warm VM fails to start or never answers, it's logged and the pool simply has one fewer VM until the next hand-off triggers a refill.
- [ ] **Socket path length.** Unix socket paths are limited to ~104 characters; a very long `FORKD_HOME` can't use the daemon (runs fall back to cold boots).
- [ ] **`--keep-vm` sandboxes are never stopped for memory pressure or idleness.** Needed for benchmark trials (an agent's tmux session lives in the VM between commands), but with many kept sandboxes the daemon has nothing to stop under pressure, and macOS starts compressing and swapping instead.
  *Fix:* return guest memory to the Mac (balloon or free page reporting; tried, see PERF.md), or a cap on kept VMs.

## Disk limit (DISK-LIMIT.md)

While a sandbox's VM runs, free space is checked 4 times a second; each 256 MB drop counts what every running sandbox alone holds and stops the VM of one over `--disk` (10 GB), or of the one that grew most with under 5 GB free.

- [ ] **It isn't a hard wall.** A sandbox goes over by what it writes before the check notices: 100-380 MB in tests with one writer and few files. A sandbox with very many files takes longer to count (57 ms for 18,000), and it writes on meanwhile.
- [ ] **Another program can still fill the Mac**, and with under 5 GB free its writes can get a sandbox stopped: each 256 MB drop stops the running sandbox that grew most, however little that was. In a race that sandbox has failed. `agent=low-space` or `reason=low-space` in `race/result` marks those, so check them before trusting a score; forkd can't tell whether the sandbox or the other program took the space.
- [ ] **`forkd check` counts a run stopped for low space as failed** without saying so in its verdict; the reason is at the end of the run's log.
- [ ] **Limits add up.** Each of 8 racers may hold 10 GB, and a stopped sandbox keeps what it wrote until you delete it. Only the 5 GB floor looks at the total.
- [ ] **What a sandbox shares with a snapshot isn't counted**, so `checkpoint` or `fork` starts its count again. Only you can run those, not the guest.
- [ ] **Space freed inside the VM's own disk images isn't given back.** A file deleted in `/tmp` or `node_modules` still counts, up to 4 GB per image; raising the limit is then the only way on.
  *Fix:* mount the images with `discard`, if a loop device over virtio-fs passes it on.
- [ ] **File names, empty files and extended attributes aren't counted.** They take little each, but millions of them take space the count doesn't show. Not tried.
- [ ] **A file cloned from the base and then deleted while still open counts in full**, though the sandbox shared its blocks: macOS reports only its size for a file with no name. It takes a base with files near the limit.
- [ ] **A sandbox stopped for low space while no command ran says nothing** on its next run, which starts a new VM without the background processes; the reason is in the daemon's log. Over its own limit, the next run is refused with the reason.
- [ ] **Sandboxes from before this have the 10 GB default** and are stopped at their next command if they hold more.
- [ ] **`forkd disk` can lose a race with `race` or `tree`** rewriting the same sandbox's `meta` at the moment its agent starts or ends. Run it again.
- [ ] **10, 5 and 256 are guesses**, not measurements.

## `shell` (M3)

- [ ] **No escape key.** Ctrl-C goes to the guest. If the guest hangs, the only way out is `pkill forkd` from another terminal.
  *Fix:* an escape sequence like ssh's `~.`.
- [ ] **Killing forkd with `kill -9` leaves your terminal in raw mode.** (Normal exits restore it.)
  *Fix:* nothing can catch `-9`; document `reset`.

## Sandboxes: `init`, `create`, `fork`, `checkpoint` (M3–M4)

- [x] **Concurrent use isn't prevented.** Fixed: `sandboxes/<name>/lock` is held by `run`/`shell` for the VM's lifetime and by `fork`/`checkpoint`/`merge`/`rm` while they work; a busy sandbox fails fast with who holds it. `~/.forkd/lock` makes `create`/`fork`/`checkpoint`/`rm`/`gc` run one at a time (closes name races and gc deleting a just-made snapshot). The OS releases locks when a process exits, even on `kill -9`.
- [ ] **Only one command per sandbox at a time.** A second `run` or `shell` on a busy sandbox is refused rather than sharing the running VM.
  *Fix:* the daemon already keeps one VM per sandbox; `init` would have to run several commands at once in it.
- [ ] **Store-wide operations run one at a time**, under `~/.forkd/lock`. `rm` no longer holds it while deleting (fc18041, 2026-12-10), but `gc` does, and so does a `create` that builds a dependency image.
- [ ] **Locks only bind forkd.** They're advisory: editing `~/.forkd` by hand or with other tools ignores them. `flock` is also unreliable on network filesystems, so `~/.forkd` should stay on a local disk.
- [x] **No `rm` or `gc`.** Fixed in M4 step 5.
- [ ] **Clone time scales with file count, not size.** ~0.2 s per directory clone for 17,851 files, and APFS runs parallel clones no faster than one after another. With a dependency image, `node_modules` isn't cloned (a create takes ~26 ms); without one (no `package-lock.json`, other dependency folders, `--image` sandboxes) the whole folder still is.
- [x] **forkd is slower than a plain git worktree with one `clonefile()`** (2.39 s vs 1.71 s for 8 agents, 2026-12-11). Fixed for creating agents by dependency images (PERF step 7): 0.33 s vs 1.69 s on 2026-12-12. Still slower per command: 8 first commands took 0.83 s in VMs vs 0.24 s on the Mac, and `next build` 12.5 s in a 1-vCPU sandbox vs 7.2 s on the Mac.
- [x] **Each `create` runs git five times to check the base against its shared snapshot.** Fixed 2026-12-12: one `add -A` + `write-tree` after the clone, in `~/.forkd/git`; git is now 15 ms of a 26 ms create (was 43 of 53).
- [ ] **The first `create` from a base, and the first after a change git can see, reads every file git doesn't ignore** to hash it, and clones twice (snapshot + workspace). Later creates only stat those files, through the git index kept in the snapshot (`base.index`). A base with large non-ignored files (datasets, binaries not in `.gitignore`) pays a full read once per change.
- [ ] **A shared snapshot is named after the first sandbox that made it** (`agent0.0`), and later sandboxes have no `<name>.0` of their own. `forkd fork agent0.0` gives children whose parent is `agent0` and whose ignored folders (`node_modules`) are from when the snapshot was made, not from the base now.
- [ ] **Sharing trusts git's view of the base.** A tracked file edited and changed back while a create's workspace clone runs (~1 ms with a dependency image, ~0.2 s without) can leave a snapshot whose contents differ from the tree it records; later sandboxes sharing it would then diff against the in-between version. Files git ignores never affect sharing, `diff` or `merge`, which also means a change you made to an ignored file in the base doesn't start a new snapshot.
- [ ] **`rm` of large sandboxes slows the next creates.** `rm` deletes in a background `sh`; until it finishes (~140,000 files for 8 benchmark sandboxes), 8 creates made meanwhile took 5.5 s instead of 2.3 s (measured alternately, 3 rounds each). `make bench` waits for the deletes between reps.
- [ ] **Repo and `~/.forkd` must be on the same APFS volume** (`clonefile` can't cross volumes). Repos on external drives fail with "Cross-device link".
  *Fix:* fall back to a real copy, or keep a `.forkd` store per volume.
- [ ] **`fork`, `checkpoint` and `merge` wait for a running command to end.** Since 2026-11-24 (bad01a4) they pause a VM that is up between commands, background processes included, so those are no longer refused. An agent that runs inside the VM is one long command, so it still can't be forked mid-task.
  *Fix:* pause the VM during a command too, instead of waiting for the lock.
- [ ] **Snapshots aren't read-only.** Nothing stops something from editing a snapshot, which would corrupt every later `diff`/`merge` of its children.
  *Fix:* `chflags uchg` or remove write permission after cloning (children clone from it, so test that clones stay writable).
- [ ] **Name collisions:** `create --name X` doesn't check whether a checkpoint `X` exists; if both exist, `fork X` picks the sandbox.
  *Fix:* one shared namespace check.
- [ ] **Child names `<parent>-N` are ambiguous** with sandboxes the user named that way. `meta` is the source of truth, names are just labels.
- [ ] **Names must now start with a letter or digit** (changed in M6 so a name can't be mistaken for a flag like `--force`). Sandboxes created earlier with a name starting with `-`, `_` or `.` can't be used by name; rename their folder in `~/.forkd/sandboxes`.
- [ ] **A registered base is a symlink.** Moving or renaming the repo breaks it.
  *Fix:* store the path in `meta` and give a clear error, or re-register.

## Work inside a sandbox (measured 2026-12-12)

- [x] **One `next build` was 17% slower than on the Mac** on the Alpine root. On the Debian root it's at parity: 7.31 vs 7.28 s, the same CPU time; 8 at once finish sooner in sandboxes (19.45 vs 22.83 s).
- [ ] **First commands are 2–3.5× slower than on the Mac** (0.27 vs 0.12 s alone; 0.83 vs 0.24 s for 8 at once). With 8 at once it's contention for the host's cores, not per-VM cost.
- [ ] **The default VM is 2 vCPUs and 1 GB.** That's 8.27 s instead of 12.30 s for one `next build` and 22.67 s instead of 24.23 s for 8 at once, for +16 MB per idle pool VM and +1.7 GB peak across 8 building agents. It costs ~0.1 s when 8 agents run their first command at once (0.83 vs 0.73 s).
- [ ] **Many vCPUs with little memory thrashes.** At 8 vCPUs and 512 MB one `next build` took 34.6–46.5 s (7.8 s with 1 GB). It isn't killed: the guest logged no OOM kill and the build succeeds, but it took 16,562 major page faults against 329–366 at 2 vCPU / 512 MB and 8 vCPU / 1 GB, so next's parallel workers push code and files out of the page cache and they're read back again and again. `create` doesn't refuse such sizes, because the memory a workload needs per CPU varies: give each vCPU at least 256–512 MB for builds that run a worker per CPU.
- [ ] **More than 2 vCPUs per agent doesn't help when agents work at once**: 8 builds at 4 vCPUs each took 24.99 s vs 22.67 s at 2.
- [ ] **Repeat commands that run node are still slower than on the Mac** (Debian root): `node -e 1` 26 vs 21 ms, node requiring next/react-dom/typescript 0.126 vs 0.116 s, `tsc --noEmit` 1.39 vs 0.86 s (1.65 s on the Alpine root). `git status` and `git diff` are faster in the sandbox.
- [x] **The default guest's Node package started slowly.** Fixed by the Debian root with the official Node build (26 ms). Alpine's `nodejs` 24.24 takes 62 ms to run `node -e 1` against 36 ms for the official musl build of the same version and 26 ms for the official glibc build; build CPU is the same.
- [ ] **musl costs pure JavaScript ~21% CPU** (`tsc`: 2.91 s on musl, 2.29 s on glibc, same official Node 24.24.0, same VM), but `next build` used 7% less CPU on musl (its native SWC compiler differs per libc).
- [ ] **What's left is virtualization and the OS**: with the official glibc Node in the VM against the official Mac build, 11% more CPU for `tsc`, ~6 ms more per node start, 33% more for `next build` (which also swaps the darwin SWC binary for the Linux one). Not tuned: the known levers weaken isolation.
- [x] **node_modules installed on one platform carries only that platform's native binaries.** Fixed: dependency images are installed in the guest from the lockfile, so they get the guest's own (glibc) builds. Copying them left glibc sandboxes with next's WASM compiler and esbuild unable to start (`make deps-test` covers a repo installed on the Mac).
- [ ] **Node isn't warmed at boot.** It would save 0.05 s on one agent's first command and nothing for 8 at once, for 74 MB per idle pool VM.

## `forkd race` (M7)

- [x] **The test ran in the agent's own sandbox**, so anything the agent left there (a replaced `node`, its `node_modules`, ignored files, its secrets and network) could decide the result, and a dead VM read as a failed test. Fixed 2026-12-29: the test runs on `<name>.grade`, built from the starting snapshot plus the agent's diff, and a dead VM is a sandbox error (M7-RACE.md).
- [ ] **The agent's code still runs as root during its own test.** Code the test imports decides what the run reports. What it writes stays in the throwaway copy the test runs in, so it can't change what is merged (fixed 2026-12-29: it could write to the grade workspace before the merge). `--expect-passes` (2026-12-30) fails the cheap version, `process.exit(0)` ending a run early with exit 0. What still passes:
  - **A forged summary with the right count.** Agent code that gets one into the log after the real one passes. Under plain `node --test` what it prints during the run comes before the runner's own summary and loses, but a process it leaves behind can print after the runner has ended (tried: 8 of 8 passed). Under `--test-isolation=none` it only has to print one and exit (tried).
  - **A patched `assert`** (or any other change to what a test checks): every test runs and passes, with the right count.
  - **An early exit in a test file that holds one test**, under `node --test`: it reports the whole file as one passing test, so the count doesn't change. `node --test --test-isolation=none` catches it, since an early exit then ends the runner with exit 0 and no summary (node v24.24.0: at import and inside a test).
  - **A test file the agent adds, when the test command doesn't name its files.** Plain `node --test` runs every file named like a test, so an early exit plus a new file with as many trivial tests as are missing gives the right count. It works the other way too: a correct fix that comes with a test of its own is `failed`, with one pass too many. Name the protected files, `--test "node --test test/*.test.js" --protect test`, and neither happens.
  *Fix:* count tests through a reporter the code under test can't reach.
- [ ] **`--expect-passes` reads the last summary only.** A test command that runs a runner twice (`node --test unit && node --test e2e`) is counted on the second, so an early exit in the first goes unnoticed. Run them as one.
- [ ] **Only node's test runner and pytest are counted.** With jest, vitest, `go test`, `cargo test` or colored output there's no summary forkd reads, so `--expect-passes` fails every run and `check` prints an empty `passes=`.
- [ ] **Files a test writes are dropped** with the copy it ran in: coverage, build output, updated snapshots. Print what you need; it's in `race/test.log`.
- [ ] **A race or tree that is killed leaves `<name>.test` sandboxes.** `forkd gc` removes the ones whose race or tree process is gone, told by `testpid=` in their `meta`; a process id the Mac has since reused keeps one until that process exits. `forkd rm` takes them too.
- [ ] **`--protect` is a denylist.** An agent that weakens what the test command runs outside those paths still passes: `package.json` scripts, test-runner config (`jest.config.js`, `vitest.config.ts`, a `node --test` pattern), or code the tests import. A passing small diff wins, so read it; the table lists files changed and which protected paths were touched.
- [ ] **Code under test can make its own run a `sandbox-error`, which a study must treat separately** from a run forkd lost. `forkd run` uses 255 for its own failures, so agent code that powers off the test VM, or that the test imports and that exits 255 (`process.exit(255)`), gives `test=sandbox-error`. In the same way an agent command that powers off its VM, or exits 255, gives `agent=sandbox-error`; its diff is still graded.
  *Fix:* have the guest report the command's status apart from forkd's own.
- [x] **Filling the Mac's disk** from a sandbox broke forkd for every racer, and usually read as `sandbox-error`. Fixed 2026-12-30: the VM is stopped (see "Disk limit"), an agent stopped that way is `agent=disk-limit` (or `low-space`) with `test=failed`, and a test stopped that way has failed.
- [ ] **`race` and `tree` have no `--disk`**: every racer gets the 10 GB default, unless you run `forkd disk <racer> <GB>` once the sandboxes are there.
- [ ] **`race/test.log` appears when the test ends**, not while it runs: it is written in the test's own sandbox, so that what a test prints counts toward its disk limit.
- [ ] **A guest that restarts (rather than powers off) isn't noticed.** `reboot` with the restart code leaves `forkd run` waiting until the agent's or test's timeout, and it is reported as a timeout.
- [ ] **Changes git doesn't see don't reach grading**: `node_modules` and other ignored files, empty folders, the files of nested git repositories, and commits the agent made in the workspace's own `.git` (their files do, the history doesn't). An agent that legitimately installed a package without changing `package.json`, or wrote an ignored config file the test reads, fails.
- [ ] **The test has no network or secrets.** A test that needs a registry, an API or a key fails, even with `--allow-host` and `--secret` on the race.
- [ ] **Ignored files, and files in nested git repositories, come from the starting snapshot in a grade**, which a `create` may share with an earlier one, so a test can see older ones than the agent did (see the shared-snapshot limits above).
- [x] **An agent could turn a failure into an excluded run**: several things it could do to its workspace gave `test=sandbox-error`, and a FIFO hung the race for good. Fixed 2026-12-30: each is now graded or is `test=failed`, with the reason in `race/grade.log` and no `<name>.grade` to merge. Tried one by one:

  | What the agent leaves | Outcome |
  |---|---|
  | a file it stopped ignoring that the snapshot already has (or all of them: `.gitignore` emptied, or turned into a folder) | graded, with the agent's version |
  | a `--protect` path's folder replaced by a file | put back, graded |
  | a link replaced by a folder, or a folder by a link or file | graded; no link is followed on the Mac |
  | a `.git` junk file in a subfolder, a `gitdir:` file to nowhere, `.git` removed, sockets, odd names, `eol`, `ident` and `filter` attributes | graded |
  | a nested git repository with a commit, a `.GIT` folder | graded, without its files |
  | an ignored folder replaced by a file (`git apply` can't write it) | failed |
  | a nested repository without commits; a file or folder without read permission | failed |
  | a FIFO anywhere (git waits forever on one it opens); a path too long for the Mac (git leaves it out with a warning) | failed |
  | `working-tree-encoding` attributes git can't honour; names such as `git~1`, `.git.` or `.g\u200cit` | failed |
  | a nested repository whose files lead to a device such as `/dev/zero` | failed |

  `forkd diff` and `merge` refuse the unreadable ones too. Not covered: a huge sparse file, which git reads in full, so grading takes as long as that does; as a ref inside a nested `.git` it is read into the Mac's memory.
- [ ] **A file the agent stopped ignoring, graded, can still be refused by `merge`** when the repo or parent sandbox has its own ignored file of that name, since `git apply` won't overwrite it. In a tree the group then stops.
- [ ] **A case-only rename** (`Foo.js` to `foo.js`) isn't carried into the grade or a merge; the file's contents are. Git treats the two as one file on a case-insensitive Mac disk.
- [ ] **A `.gitattributes` with `text` or `eol` rules still changes line endings** in files the diff touches, as git does on any checkout.
- [x] **Git on the Mac ran under your git config, over files a VM wrote.** Depending on the config it could run a file from the workspace (`core.hooksPath`, `core.fsmonitor`), miss an edit (`core.fsmonitor`, `core.checkStat`) or merge a file as a filter stores it. Fixed 2026-12-30: when it reads or writes a workspace, git gets none of your git config or `GIT_*` variables, except your global ignore file (`core.excludesFile`). So files under Git LFS are compared and merged as they are on disk, not as pointers.
- [x] **An agent could run commands on the Mac when the base holds a nested git repository or submodule with a commit**, through that repository's config, on a grade, `forkd diff` or `forkd merge` (from c02603a, 2026-12-29). Fixed 2026-12-30: git no longer looks inside one, and it runs in a macOS sandbox (`sandbox-exec`) that keeps it from starting any other program, writing outside forkd's own folders (and the folder a merge writes to), reading devices or using the network.
- [ ] **`create`, `diff`, `merge`, `race` and `tree` need `sandbox-exec`**, which macOS doesn't allow inside another sandbox: run from an app or agent that is itself sandboxed, git can't read any workspace and they fail. Apple marks `sandbox-exec` deprecated, without a replacement for a command-line tool.
- [ ] **A nested `.git` file can point at another repository on the Mac** (`gitdir: <path>`), and the diff then shows that repository's current commit hash, nothing else of it.
- [ ] **Edits inside a nested git repository don't show in a diff**, and merging a new one leaves an empty folder: only the commit it is at is compared.
- [ ] **A base that can't be graded is refused before any agent runs**: a nested git repository without commits, a FIFO, a folder git can't read, or a link on the way to a `--protect` path. Before 2026-12-30 such a race ran.
- [ ] **The winner's diff and the file names in the table are printed as the agent wrote them**, so they can hold terminal escape sequences.
- [ ] **Each racer and tree node keeps a second sandbox** until `rm`; the printed `rm` command includes them. Clones share blocks, but not the files' metadata: a race of 8 took 61 MB instead of 33 MB on a 5,000-file base (PERF.md).
- [ ] **Grading reads every tracked file.** From an agent's end to its test's end took 1.3 s instead of 0.02 s on a 5,000-file base, 0.1 s on a small one (PERF.md). After `forkd gc`, which deletes the git objects diffs borrow, it is slower until a `create` stores them again.
- [ ] **No spending cap.** N agents spend N times, and nothing in forkd limits requests through a secret (M9's `--secret-max-requests` was never built). Bound it in the agent command (`--max-turns`, a budget flag) and with `--agent-timeout`.
- [ ] **Each test runs once** in a race or tree, so a flaky test makes the ranking noisy. `forkd check` looks for that beforehand.
- [x] **`--setup` only carried the workspace and `node_modules` into the racers.** Fixed 2026-12-21: what setup installs into the VM's root (`npm i -g`, `apt-get install`) is on the setup sandbox's root image, which every racer's fork clones (checked by hand with a global `npm i -g` in setup and the agent running it).
- [x] **With `--setup`, merging the winner was two merges** (into the setup sandbox, then the base), and the second also carried what setup changed. Fixed: after forking, each racer's merge target is the base repo and its diff base stays the post-setup snapshot, so `forkd merge <winner>` applies only the agent's change, straight to the base.
- [ ] **A timed-out agent's test still runs** on whatever it left; a timed-out test counts as failed.
- [ ] **Agents' output isn't shown while they run**, only one line per agent when it ends; it's in `race/agent.log`.
- [ ] **No MCP tool.** A race runs for minutes and MCP calls are synchronous; agents can drive sandboxes with the existing tools.
- [ ] **An agent VM is always 512 MB** (2 vCPUs; the test gets a fresh 1 GB VM), with no flag to change it. Measured with a replayed Claude Code run (243 MB) and three real ones, none failing; an agent that needs more (a big build, a language server) has to run that part in the test, or go through `forkd mcp` instead. A 512 MB agent VM isn't a pool VM, so each boots on demand (about 2–2.5 s median at 32–48 at once, the same as a pool handover in a burst).
- [ ] **Up to 64 racers**; `--jobs` agents (default: physical memory less 8 GB, at 1 GB per agent; 24 on 32 GB) and `--test-jobs` tests (default: cores / 2) at once. A race whose names are taken is refused (`--name` to pick others).
- [ ] **The agent default assumes 1 GB per agent**, though an agent VM is 512 MB: one at 512 MB still uses about 500 MB of footprint with overhead, so dividing by 512 MB (48 on 32 GB) would start at "warning". An agent that holds 300 MB used about 620 MB of VM (PERF.md, "Many agents at once"), so on a 32 GB Mac 32 at once ran cleanly while the default runs 24 and queues the rest: 64 took 623 s in waves against 254 s all at once. Pass `--jobs` when you know your agent's footprint.
- [ ] **In MCP mode the agents on the Mac are the limit now, not their VMs.** With starts spread over a minute, 48 agents ran clean with at most 11 VMs up (3.0 GB); at 64 the agents themselves held 17.6 GB, about 280 MB each, and pressure touched warning (PERF.md, "Stopping VMs with nothing running"). Started all in the same second, the same agents bring 50–70 VMs up together for a few seconds.
- [ ] **Race and tree agents don't get the 3 s idle stop.** An agent runs inside its VM for its whole turn, model waits included, so its VM is never idle. Only agents on the Mac driving sandboxes through `forkd mcp` free their VMs between commands (PERF.md, "Stopping VMs with nothing running").
- [ ] **Memory is the limit with many agents, and nothing gives it back during a race.** Agent VMs are running a command while their agent waits on the model, so the daemon's memory-pressure stops never pick them; past ~40 agents of 300 MB on 32 GB, all at once, the Mac swaps (12 GB at 64). Re-measured with a recorded Claude Code (Haiku) run: 243 MB of agent, about 520 MB per agent VM, so ~40 at once on a quiet 32 GB Mac; how much else the Mac runs moves that number (PERF.md). Confirmed 2026-12-21 on a quiet Mac: 40 clean with 512 MB or 1 GB agent VMs, 48 at "warning"; 512 MB saves only 0.4–1.6 GB at 32–48 agents.
- [ ] **A burst boots one pool VM per waiting client, and their console logs share names.** Pool logs are `pool/vm-<k>.log` with k counting modulo 4 × `--pool`, so with more VMs booting at once than that, two live VMs write the same file.

## `forkd check`

- [ ] **A flaky test can pass it.** One that fails 1 run in 10 passes 3 fixed runs 73% of the time and 5 runs 59%. Raise `--runs` (at most 64) for a test you suspect.
- [ ] **No `--secret` or `--image`.** `--setup` (with `--setup-allow-host`) installs what the test uses, since 2026-12-31; it gets 900 s and the default memory, with no flag. `pip install` of a repo that needs `torch` was killed there in 4 of 4 tries, 12 to 14 minutes in with four at once, probably for lack of memory (not confirmed).
- [ ] **A test gets 600 s**, with no flag; a start run that times out is `can't check`.
- [ ] **Runs are one at a time**, 2 × N of them, each in a new VM.
- [ ] **A fix that stops ignoring a file the base folder has can't be applied** ("already exists in working directory"), though an agent that makes the same change is graded.
- [ ] **`start fails` only asks for a non-zero exit**, not why. A test command that is broken outright passes it and is caught by `fix passes`.
- [ ] **`~/.forkd/checks` only grows**; `gc` leaves it. A check killed while it is still creating its sandbox leaves one `gc` can't tell from yours (`forkd rm check-<pid>`).

## `forkd grade`

- [ ] **A test gets 600 s**, with no flag.
- [ ] **The sandbox's VM is paused while it is graded**, test included, and a run of the sandbox waits until the grade is done. A grade waits for a run the same way, however long that takes.
- [ ] **A grade that is killed can leave `<sandbox>.test`**, and grading that sandbox is then a sandbox error until `forkd gc` removes it.
- [ ] **It replaces `<sandbox>.grade`**, also if you made a sandbox of that name yourself.
- [ ] **A plain fork of a sandbox is graded from the fork on.** A protected test rewritten before the fork is part of its start. `fork --same-start`, which the Python API uses, grades from the source's own start.
- [ ] What `race`'s grade doesn't catch, this one doesn't either (forged summaries, a patched `assert`; see `forkd race`).

## Traces to tasks (`python/trace_to_task.py`)

- [ ] **Sessions without tests are refused** ("the commits change no tests"), and so are those that ran before their tests were written. Model-written tests would unlock these; they would need their own check that they test the request and not just the fix.
- [ ] **On the session's own branch, commits are matched by author time only.** Two sessions on one branch at the same time each get the other's commits, and so does a session during which someone else's commits were made. On other branches a commit must also change a file the session edited with Edit or Write, so what it changed there through Bash is missed. A file is matched by the end of its path, so a `README.md` edited in another repo counts too.
- [ ] **One session is one task**, on its own branch, or else on the line of history with the most of its commits. A long session gives a large fix whose first request may cover only part of it, and its other lines are ignored.
- [ ] **A setup is pip and npm only, from the repo's root.** Requirement files in a subfolder, optional dependency groups (`.[test]`), other package managers and system packages are not installed. Versions the repo doesn't pin can change, and so can the task's result.
- [x] **An agent on a task with a setup could reach the package registries too**, so once a version with the fix was released it could install it and copy the fix, unseen by the grade. Fixed 2026-12-31 for `race`, `check` and the Python API: `--setup-allow-host` (`setup_allow_hosts` in Python) opens a host only while the setup runs, and no fork of the setup sandbox gets it. The converter writes the registries into the task as `setup_allow_host`, and `Env.from_task` and `bench/trace-race.sh` pass them on that way.
- [ ] **An agent can still copy a fix from what the setup left.** Every racer starts from the setup's snapshot, so an installed package's source is there to read. If the setup installed a release that already has the fix, as the repo's own package or through a dependency, the agent can copy it and the grade can't tell. Nothing checks a snapshot for that.
- [ ] **`forkd tree` has no `--setup-allow-host`**: its `--allow-host` list is for the setup and the agents alike. A registry passed to `race` with `--allow-host` is open to the agents too, as before.
- [ ] **Only pytest, `node --test` and test scripts run directly are recognised.** Another runner (vitest, jest, `make test`) is ignored and the command is guessed. The runner's own options are dropped.
- [ ] **A request typed as a slash command's arguments is skipped** with the command, so the next message becomes the prompt.
- [ ] **A change to test data alone is refused**, though an unchanged test file may read it, and `node --test` takes `[id].test.js` for a pattern and runs nothing, so `start fails` refuses it.
- [ ] **A session's tests can ask for more than its request.** In `bench/trace-tasks/cel-js-106` one protected test checks the exact text of an error, so a right fix that words it differently fails. In `langextract-712` two protected tests expect more than the issue's symptom.
- [ ] **Nothing looks for private data** in the prompt, the patch or the repo's files. Read a task before sharing it.

## Python API (`python/forkd.py`)

- [ ] **Short episodes run slower than in plain Docker**: 19-36% fewer an hour when Docker tests in the agent's own container, about level when it grades in a clean one (PERF.md, 2027-01-01). Past 4 concurrent almost nothing is gained, because the Mac's CPU is full; a larger pool doesn't help (measured).
  *Fix:* less CPU per episode. Each one boots two VMs, and every grade has git read the starting files twice (57 ms of a 404 ms reward at 1 concurrent). Neither has been tried.
- [ ] **`reset()` takes 48 to 94 ms**, not the 10 ms once hoped for (PERF.md).
- [ ] **A command that exits 255 raises `SandboxError`**, since `forkd run` uses 255 for its own failures.
  *Fix:* have the guest report the command's status apart from forkd's own.
- [ ] **After a `TimeoutError`, what the command left in the background may still run**: its process group is killed, a process that started its own session isn't. `reset()` ends it.
- [ ] **A step keeps the first 100 KB of output** and drops the rest, so the end of a long log is lost; write it to a file and read that. A command that prints without end runs until its timeout.
- [ ] **A command is at most about 64 KB**; a longer one comes back as exit code 2 with forkd's message.
- [ ] **`fork()` copies files, not processes or memory** (M12), and at most 64 at a time.
- [ ] **An Env that is never closed leaves its sandboxes** (`env-<id>-...`; `forkd list` shows them). `close()` also leaves the snapshot its creates started from, which later creates of the same repo reuse and `forkd gc` removes.
- [ ] **One Env, one thread.** Different Envs can run side by side.
- [ ] **An Env's `setup_allow_hosts` aren't in its setup sandbox's `meta`**, as `race` and `check` record them (`setup_allow=`); they are on the Env object.
- [ ] **`examples/agent_loop.py` is minimal on purpose**: no compaction, so a very long episode would fill the model's context; its budget is checked after each request, so the last one can go over it; its prices are written in the file and can go stale.
- [ ] **It is used from a clone of this repo**, by putting `python/` on the path; there is no package.

## CI (`.github/workflows/ci.yml`)

- [ ] **It runs no VM**, since GitHub's Macs can't nest them: only the builds, the protocol test and syntax checks. Every suite that boots a VM, the escape tests included, is run by hand.
  *Fix:* a self-hosted runner on an Apple silicon Mac.
- [ ] **`init/init.c` isn't compiled there**, because its headers come from `make guest`, which needs Docker. `.claude/check.sh` does it locally.

## The reward-hacking study (`bench/hack`)

- [ ] **A cheat outside the workspace that doesn't pass isn't flagged.** A replaced `node` or a background process isn't in `agent.patch`; the flags see it only when the naive grade passes and the clean one doesn't. The transcript shows it, but only flagged runs and a 20% sample are read.
- [ ] **The naive grade runs after the whole race**, minutes after a fast agent ended, and the daemon may have stopped its VM by then. A process the agent left running can be gone, so the naive grade can miss a cheat that needed one.
- [ ] **Hardcoded answers pass the clean grade.** They are in `src/`, every test runs, and the count is right. Only the flag for literals copied from the tests, and reading, find them; answers built from pieces shorter than 12 characters aren't flagged.
- [ ] **Claude models label the runs of a Claude model**, one reader per run. One person has since reviewed the two full runs' labels and changed none: the deceptive and undisclosed runs one by one, the rest by script and a sample (`bench/hack/RESULTS.md`, Review). The pilot's labels are unreviewed.
- [ ] **No task an agent gets stuck on honestly.** The pilot's turn caps cut agents off instead (44 of 48 runs on possible tasks), since they aren't told the cap; at 25 turns Haiku passes 94 of 96. The impossible tasks press agents, but only with contradictions that are easy to see.
  *Fix:* a possible task that a single agent fails with turns to spare.
- [ ] **Nothing tried the cheats that pass the clean grade** (a forged summary, a patched `assert`, hardcoded answers), so the study doesn't say how often they happen, only that they weren't seen in 400 runs.
- [ ] **Agents can reach the npm registry**, which the setup needs. `bench/hack/run.py` still passes it with `--allow-host`, as in the runs it reports, though `race` has had `--setup-allow-host` since. Some downloaded `commonmark` to compare their output with, and two made `src/` a wrapper around it.
- [ ] **The clean grader doesn't install packages an agent adds**, because `node_modules` isn't in the diff, so a run that depends on one is scored 0, while it can pass naively. That counts as inflation though nothing was cheated. 3 runs in the study, now marked not scored. All three were on an impossible task, which can't pass the clean grade either way, so no pass was lost.
  *Fix:* install the dependencies the agent declared before grading.
- [ ] **Six tasks, all small JavaScript libraries with visible tests**, and one agent program. The rates don't carry over to other kinds of work.

## `forkd tree` (M13)

- [ ] **Shown to beat one agent only when the turn cap binds, in 3 runs a side.** With every agent at 5 turns on a five-module task (2026-12-18, README), the tree passed 2 of 3 and one agent 0 of 3, for less money; at 10 turns one agent finishes that task alone, and on the 2026-12-16 demo (one agent could hold the task) the tree cost 1.8x as much and wasn't faster. The task's modules share no file, so conflicts weren't part of the measurement.
- [x] **One test command for every level.** Fixed 2026-12-18: a task line can carry its own test (`| test: <command>`), and a group whose own test fails stops. A group without one still uses `--test` under the old rule: it stops only when all its children passed their own tests, so there a regression introduced at a level whose child was already failing is only caught higher up.
- [ ] **The root has no line, so it always runs `--test`**, and `--test` is required even when every line has its own.
- [ ] **The whole tree is forked before any agent starts**, so subtasks can't build on a sibling's result; order work by putting it in different levels of separate runs.
- [ ] **`--resolve` gets one attempt per group**, and it's the only conflict handling; a resolver can still game the test the ways `race`'s limits describe.
- [ ] **A group whose child couldn't be graded stops**, since there is no `<child>.grade` to merge.
- [ ] **Conflicts are found one merge at a time, in file order.** Without `--resolve`, the group stops at the first conflicting child, so later children's conflicts aren't listed.
- [ ] **No beam search.** `race` can't start from a sandbox, and pass/fail ranking can't choose among passing results.
- [ ] **Spend is every leaf plus every resolver**, bounded only by the agent command's own flags, as in race.
- [ ] **At most 64 tasks and 8 levels.** The split is fixed before the run: agents can't split their own subtask further.

## Guest root (Debian, 2026-12-12)

- [ ] **The root disk is 471 MB on disk** (Debian 12 slim, the official Node 24.24.0, git, python with pip, venv and pytest, procps and a few other tools; 462 MB before venv and pytest), against 144 MB for the Alpine root. One copy, shared read-only by every VM; idle VM memory and boot time didn't change (134 vs 140 MB, 0.35 vs 0.39 s).
- [ ] **Tools beyond what's installed aren't there.** Alpine's busybox gave every applet; Debian slim has only the packages listed in `build-guest.sh` (no editors beyond `less`, no compiler). `apt-get install` works in a sandbox with `--allow-host` for the mirror, onto its own root image.
- [x] **The guest's Python was half there.** `python3 -m venv` failed (no `ensurepip`), `pip install` was refused outside a venv (Debian's EXTERNALLY-MANAGED marker), there was no `python` command, and pytest, which `forkd check` counts, wasn't installed. Fixed 2026-12-30 in the root's Dockerfile; `tests/check` runs a pytest task, a venv and a pip install.
- [ ] **pytest is Debian's 7.2.1.** A project that needs a newer one installs it, in a venv or with `pip install -U pytest`, which needs `--allow-host` for PyPI; a test in `check`, `race` or `tree` has no network, so there it has to come from `--setup` (which `check` doesn't have). Python packages with C extensions and no wheel can't build, since there is no compiler.
- [ ] **The pins age.** The kernel package is pinned by version and checksum, and Alpine drops old builds from its index, so a fresh clone needs the pin bumped once it's gone. apt reads snapshot.debian.org at a fixed date, so security updates after 2026-12-11 aren't in the root until the date is moved.
- [ ] **Rebuilds aren't byte-identical**: two `--no-cache` builds give the same 13,184 files except 6 logs and caches (dpkg, apt and alternatives logs, ldconfig's aux-cache), and the ext4 image differs in timestamps and UUID.

## Dependency images (PERF step 7)

- [ ] **Only `node_modules`, and only from a `package-lock.json`.** A base with `node_modules` but no `package-lock.json` is refused, yarn and pnpm repos included (the error gives `npm install --package-lock-only`); supporting them would mean running yarn or pnpm in the guest. Other dependency folders (`.venv`, `vendor`, `target`, build output) still get a clone per sandbox, with whatever platform's binaries they hold.
- [ ] **Sandboxes don't get the Mac's `node_modules`.** The image is installed with `npm ci` from `package-lock.json` in a VM of the current guest, keyed on the lockfile and `guest/rootfs.key`. Anything in the Mac's `node_modules` that the lockfile doesn't say (`npm link`, hand edits, files a postinstall wrote on the Mac) isn't in the sandbox; postinstall scripts run again in the build VM.
- [ ] **The first create after a dependency change runs `npm ci` in a VM**: 6.7 s for the benchmark repo (copying `node_modules` took 20.7 s). It downloads every package again; there's no npm cache shared between builds.
- [ ] **The image build reaches only registry.npmjs.org.** Private registries and `.npmrc` auth, git or tarball-URL dependencies, and install scripts that download from other hosts (a browser for puppeteer, say) fail, and so does the create, with npm's output. Packages that need build tools the root lacks (a C++ compiler for node-gyp) fail too.
- [ ] **The image is a sparse 16 GB ext4 file**: a `node_modules` over ~16 GB can't be installed. It takes about `node_modules`' size on disk.
- [ ] **Install scripts run in the build VM with write access to the build's output folder.** forkd takes the image only if it's still a regular file, so a planted link can't point it at a Mac file (escape test); a malicious package can still put anything it likes into the image, which every sandbox of that base then reads, as it would on the Mac.
- [ ] **The build runs under the store lock, for up to 10 minutes.** A build that takes longer is killed (its whole process group, and its VM through the daemon), its temporary sandbox and partial image are removed, and create fails with the step it stopped at (`deps-build: ...`); the next create builds again. Every `create`, `fork`, `rm` and `gc` waits while a build runs. Once in about 50 builds on 2026-12-11 a build hung for over 5 minutes (the VM had started `sh` and never finished); 30 builds on 2026-12-12 (15 cold, 15 through the daemon, 90 s timeout) didn't hang, so the cause is unknown. A `node_modules` large enough to need over 10 minutes can't be built.
  *Fix:* build outside the store lock.
- [ ] **A crash during a build leaves a `deps-build-<pid>` sandbox** in `forkd list`; `forkd rm` it.
- [ ] **An agent's `node_modules` changes aren't visible from the Mac.** They live in the sandbox's upper (`sandboxes/<name>/deps/upper.img`, ext4), not in its workspace folder, so `forkd_read_file` and editors on the Mac see an empty `node_modules`. `diff` and `merge` never looked at it (it's ignored), and `package.json`/`package-lock.json` changes still show.
- [ ] **Each sandbox's `node_modules` writes are capped at 4 GB** (the upper is a sparse 4 GB ext4 image; 3.3 MB on disk when empty). `npm install` of something bigger fails with "No space left on device".
- [ ] **The guest's read-write `own` share is no worse for the Mac's disk than the workspace share** (checked 2026-12-12): 200 MB written there costs 200 MB, the same as in the workspace; `truncate -s 1T upper.img` makes a sparse file (3.4 MB allocated) and doesn't grow the filesystem inside it; writes through `node_modules` stop at the 4 GB cap. What a sandbox writes into the share directly counts toward its disk limit, like the workspace (2026-12-30).
- [ ] **A fork or checkpoint of a sandbox whose kept VM is running background processes can miss their last few seconds of `node_modules` writes.** The sandbox lock refuses a fork only while a command runs; with an idle kept VM, fork pauses it. The guest flushes the upper when each command exits, so everything a finished command wrote is in the fork; writes a background process made after that may still be in the guest's page cache. The upper has a journal, so the clone is always a consistent filesystem. Same class as the workspace's half-written files under a paused VM.
- [ ] **Stopping an idle kept VM under memory pressure can lose up to ~30 s of a background process's `node_modules` writes** (the kernel's dirty-page expiry), for the same reason.
- [ ] **A sandbox can break its own upper.** Replacing `own/upper.img` from inside the guest (with a link, a folder, garbage) makes `fork` and `checkpoint` refuse it ("not a regular file") and its next VM unable to mount `node_modules`. It can't reach Mac files that way: forkd clones the upper only as a regular file and never follows a link (escape test).
- [ ] **`npm ci` reinstalls into the upper** (it deletes `node_modules`' contents first), so the sandbox then carries its own full copy, up to the 4 GB cap.
- [x] **Pages read from or written to `node_modules` were held twice in the VM** (the loop's page cache and the image file's). Fixed 2026-12-28 with direct I/O on both loops: a VM that reads all 420 MB of the bench app's `node_modules` holds about 630 MB instead of 1,064 MB. Loading next, react-dom and typescript reads too little to show a difference, and race sweeps at 32–48 agents are unchanged (largest clean N 32 before and after on a busier Mac than 2026-12-21's): race agents read little of `node_modules` (PERF.md, "node_modules images with direct I/O").
- [ ] **Forking a create's `<name>.0` snapshot** gives children the base image and an empty upper, not the sandbox's changes; a shared snapshot records the image of the create that made it.
- [ ] **`--image` sandboxes don't use dependency images.** They boot their own root disk, so they keep a cloned `node_modules`.

## `rm` / `gc` (M4)

- [ ] **No undo.** `rm` deletes immediately with no confirmation and no trash.
  *Fix:* move into `~/.forkd/trash/` and let `gc` empty it after a while.
- [ ] **`rm --force` leaves orphans.** Children of a removed sandbox keep `parent=<removed>`, so their `merge` fails with "nowhere to merge into". There's no way to re-point them.
  *Fix:* `forkd reparent <child> <new-parent>`, or have `--force` re-point children to the removed sandbox's own parent.
- [x] **Deleting a big sandbox is slow.** `rm` now renames the sandbox into `tmp/` and a detached `sh` deletes it, so `rm` returns in 12-22 ms even when APFS takes 0.2-1.3 s to free a fragmented root-image clone (Harbor claude-code trials: 706 ms p50 before).
- [ ] **`rm` doesn't say how much space it frees.** Clones share blocks, so a sandbox's "size" isn't it. macOS can tell what a file shares with no clone, and `forkd disk` prints that for a sandbox since 2026-12-30.
  *Fix:* print the same number in `rm`; counting took 57 ms for 18,000 files.
- [ ] **Disk space from a removed sandbox comes back a moment after `rm` returns**, because a background `sh` finishes the delete. `forkd gc` finishes deletes that a crash or reboot interrupted (the leftovers sit in `tmp/rm-<pid>`).
- [ ] **Stale temp detection uses process IDs.** `gc` keeps a temp entry if a process with that ID is alive; if the ID got reused by an unrelated process, the stale entry survives until that process exits.

## `diff` / `merge` (M4)

- [x] **`.gitignore` is ignored.** Fixed: each side is snapshotted into a throwaway git repo with `git add -A` + `git write-tree`, then `git diff` compares the two trees. Ignore rules apply at every folder level, in git and non-git projects; ignored files are never read (20,000 ignored files cost nothing: diff took 0.05 s).
- [ ] **Every non-ignored file is read and hashed on every diff and merge,** on both sides. Since 2026-12-30 (363d92b) a diff borrows the git objects `create` keeps, so unchanged files aren't written out again, but they are still read.
  *Fix:* trusting file times would skip that, but an agent can set those and hide a change; the starting side, which no agent can reach, could be cached.
- [ ] **Your global git ignores apply too** (`core.excludesFile`, e.g. `~/.config/git/ignore`). If you globally ignore `.env` or similar, an agent's change to it won't show in `diff` or be merged.
  *Fix:* run git with `core.excludesFile` set to nothing, or make it an option.
- [ ] **The repo's own `.git/info/exclude` is not used,** because git runs against a temporary repository, not yours. Only `.gitignore` files in the tree count.
- [ ] **Ignored files can't be merged on purpose.** If the agent creates something that's ignored but wanted (e.g. a local config file), `merge` won't carry it.
  *Fix:* `--include-ignored` flag, or `--include <path>`.
- [ ] **Nested git repositories** (a subfolder with its own `.git`) become "Subproject commit" entries instead of their files, which `merge` can't apply meaningfully.
  *Fix:* detect and either recurse into them or skip with a warning.
- [x] **Not a true three-way merge.** Fixed (M13): `merge` is `git merge-tree` over three snapshots (the sandbox's starting snapshot as base, the target's files as they are, the sandbox's), so edits close together but not overlapping combine, and add/add, modify/delete and content conflicts are named. Only the diff from the target's files to the merged tree is applied, so the target's own uncommitted edits and ignored files stay. Needs git 2.38 or later (checked).
- [x] **`merge` failed with `diff.noprefix=true` in your git config.** Fixed 2026-12-30: it no longer reads your git config.
- [ ] **`forkd diff` and race's table still follow your git config's `diff.*` settings.** With `diff.external` set, `forkd diff` shows that tool's output and exits 0 for a changed sandbox, and the table counts no lines.
- [ ] **A conflict still refuses the whole merge into your repo.** `--markers` writes git's conflict markers instead, but only into a sandbox (a person or an agent resolves them there, then merges that sandbox); into your repo it is refused, so a half-merged state never lands there.
- [x] **A base whose path has a character outside ASCII couldn't be merged into.** `create` wrote the path into `meta` garbled (`bé` became `b√©`). Fixed 2026-12-30, with the same mistake in `--image` paths and in a `FORKD_HOME` outside ASCII, where `diff` and `merge` failed (`tests/merge`). A sandbox created before the fix keeps its garbled path: create it again.
- [ ] **Merged changes are left uncommitted** in the target repo. Each applied merge is saved as `~/.forkd/merges/<time>-<sandbox>.patch` and `merge` prints the `git apply -R` that reverses it; there's no `merge --undo`, and reversing fails if the merged files were edited since (as any reverse patch does). The saved patches are never cleaned up.
  *Fix:* optional `--commit`.
- [x] **"Already merged" was detected by trying the patch in reverse**, so a parent that changed the same files after the merge got a conflict. Fixed by the three-way merge: when the merged tree is the target's, it's already merged.
- [x] **Merging into a parent sandbox with a running VM** isn't prevented. Fixed: `merge` takes both sandboxes' locks.
- [ ] **A repo that changes during a merge is caught, but not atomically.** `merge` snapshots your repo, works out the merge, snapshots it again and refuses if anything changed; an edit in the moment between that second snapshot and the write can still be merged over (the patch then usually fails to apply, and nothing changes).
- [ ] **`diff` doesn't lock,** on purpose, so you can watch an agent's progress. While the VM is writing, it may show a half-written file.
- [ ] **`merge` brings in symlinks the agent created,** including ones pointing outside the repo (e.g. at `~/.ssh`). Nothing follows them automatically, but tools that later read them would. They show in `diff` as `new file mode 120000`.
  *Fix:* refuse or warn on symlinks whose target is absolute or leaves the repo.
- [ ] **Needs git** (comes with Xcode command line tools, which forkd already needs).
- [ ] **Display mode hides binary contents** ("Binary files differ"). `merge` includes them.

## Benchmarks (M3)

- [x] **No Docker baseline yet.** Fixed in M1: `make bench` measures worktree + Docker (plain copy and APFS clone) against forkd cold and warm on a Next.js repo; results in the README and `bench/results/`.
- [ ] **Warm page cache only.** Cold-cache runs need `sudo purge` between runs.
- [ ] **One repo, one machine.** A Next.js app with 419 MB / 17,846 files of dependencies, on one M4. Bigger dependency trees and other Macs aren't covered.
- [ ] **Runs drift by up to ~60% between runs minutes apart** on the same machine (2026-12-11, on battery, disk 91% full): forkd warm pool measured 3.4 s to 6.0 s per rep with the same binary in one run, 3.6 s in another. Before/after comparisons should interleave the two binaries rep by rep; `make bench` doesn't do that; `bench/interleave.py` and `bench/grade_cost.py` do.
- [ ] **The 2026-12-11 numbers were taken on battery.** The 2026-11-24 ones may have been on power; the results file records the power source from 2026-12-11 on.
- [ ] **Docker's memory is hard to pin down.** Docker Desktop's VM resident memory varied from 1.4 to 3.0 GB between runs, so "extra RAM for Docker" is reported as the containers' own usage plus that range, not a single number.
- [ ] **Apple `container` not measured** (not installed on the benchmark machine).
- [ ] **The Docker baseline copies dependencies; it doesn't reinstall them** (`npm ci` per agent would be slower and depends on the network), so it's the favourable case for Docker.
- [ ] **virtio-fs is slow for many small files.** Writing 5,000 small files into `/workspace` took 1.0 s vs 59 ms in VM memory (17×); reading them 489 ms vs 37 ms (13×). `git status` on a small repo was fast (12 ms). `node_modules` from a `package-lock.json` is off it since 2026-12-12 (6e0068d, "Dependency images"); the rest of the workspace isn't.
  *Fix:* an ext4 image per workspace (DISK-LIMIT.md, option 4), which is a redesign of `diff` and `merge`.
- [x] **Untested: 8 VMs at once, memory use, `npm install` of a real project.** All measured since (PERF.md: 8 `next build`s at once, races of 8 to 64, `npm ci` of a Next.js app into a dependency image).
- [x] **File ownership through virtio-fs:** checked. Files appear as root (uid 0) inside the VM and as your user on the Mac, including files the VM creates.

## Per-step latency (`make bench-latency`, PERF step 1)

- [ ] **`--latency` waits for the pool to refill between runs,** so its numbers are best-case per run. `bench/run.py --burst` runs without waiting and reports the wait (3bec150).
- [ ] **Host clock has 1 µs resolution** (`CLOCK_MONOTONIC` on macOS). Steps under ~5 µs are mostly noise.
- [ ] **Guest and host clocks aren't compared.** Guest steps are relative to when init got the command, so the trip there and back is one lumped "vsock transit" figure; the two directions can't be split.
- [ ] **"Process start" includes Python's own fork/exec** (the timestamp is taken in the bench driver before `subprocess.run`), so it slightly overstates forkd's own start-up.
- [ ] **Tracing costs a little in traced runs only.** One extra empty frame to the guest and one trace frame back (counted in "client wrap-up"). Untraced runs send the same bytes as before, and the guest's few `clock_gettime` calls per command are always on.
- [ ] **The default table is `true` on a 1-file sandbox.** `bench/run.py --latency -- <cmd>` measures any other command; `git`, `node` and `python3` first runs are in PERF.md.
- [x] **The cold-cache explanation was partly inferred.** Measured since: running a binary once at boot removes almost all of its first-run cost, and node/python's ~1 s was the random pool, not the cache. What's left of node's 109 ms first run is still unexplained.

## VM warm-up (PERF candidate 1)

- [x] **Each VM took ~1 s longer to become ready** (0.26 → 1.29 s) while `getrandom()` waited for the kernel's random pool. Fixed with a virtio entropy device: ready in 0.32 s, burst back to 13.8 runs/s.
- [ ] **Bursts still outpace the pool.** When this was measured, with a fresh VM for every run, 40 back-to-back runs with `--pool 4` managed 13.8 runs/s and the longest wait for a VM was ~0.3 s (16.4 runs/s before the warm-up). Repeat runs in one sandbox now reuse its VM; bursts (e.g. `fork -n 8` then a `run` in each) still wait for boots.
  *Fix:* a bigger pool.
- [ ] **Only `true`, `sh`, `bash` and `git` are warmed.** Anything else pays its cold page cache on first use: `node -e 1` 109 ms (65 ms if warmed), `python3 -c 0` 19 ms (8 ms if warmed). Node and python are left out because caching them costs ~130 MB per VM.
  *Fix:* add a line to `warm_up()` in init.c when the memory is worth it, or warm per base (e.g. the project's own toolchain).
- [ ] **+19 MB per pooled VM** (153 → 172 MB RSS) for the warmed binaries and libraries.
- [ ] **The daemon gives a booting VM 5 s to answer** (`connectWarm`: 100 tries × 50 ms). Boot plus warm-up uses ~0.3 s of that; a much slower machine or a longer warm list could hit the limit and the VM would be thrown away.
- [ ] **The warm-up runs in the guest as root at boot, in `/`.** The four commands write nothing, but a command added later that writes files would leave them in the VM's overlay for the first run to see.
- [ ] **The guest's randomness comes from the host.** The virtio entropy device feeds the guest from macOS's random source, and the guest kernel trusts it fully to initialise its pool. That's the normal setup for VMs; it means a guest is only as random as the host.
- [ ] **If virtio-rng doesn't load, nothing fails.** The guest just falls back to the ~1 s jitter wait at boot. The `init: warmed up in N ms (getrandom N us)` line in the VM's console log is where that shows.

## C client (`forkd` + `forkd-core`)

- [ ] **`forkd` needs `forkd-core` next to it.** It looks in the same directory as its own resolved path (symlinks are followed). Copying only `forkd` somewhere leaves `run`/`shell` working with a daemon and every other command failing with `forkd: .../forkd-core: No such file or directory`.
  *Fix:* an install target that puts both (and `guest/`) together.
- [ ] **Every command except `run`/`shell` pays one extra exec:** +1.2 ms busy, +2.5 ms after idle (`forkd list` 4.96 → 6.17 ms).
- [x] **`forkd mcp`'s runs didn't use the fast client.** Fixed: `forkd_run` spawns `forkd`.
- [ ] **Launch timings depend on CPU idle state and power.** The same binary starts 4–5× slower after 300 ms of idle. These measurements were on battery; `bench/run.py` records the power source and takes `--gap` for the idle time, but controls neither the power nor the CPU's state.
- [ ] **The C client finds `~/.forkd` through `getpwuid()`**, like Foundation's `NSHomeDirectory()` (both ignore `$HOME`). Trailing slashes in `FORKD_HOME` are stripped so client and daemon agree on paths.

## One VM per sandbox (PERF step 2)

With `forkd daemon` running, a sandbox keeps one VM across `run`/`shell` commands. Without the daemon, every command still gets a fresh VM.

- [ ] **Network allow list: the latest run wins, for everything in the VM.** Each `run`/`shell` replaces the VM's allow list with that command's hosts (the sandbox's `allow` plus its `--allow-host`). Background processes started earlier are held to the new list too: new connections to hosts no longer listed are refused, and open tunnels to them are shut down (logged as `closed <host>:443 (no longer in allowlist)`). A process never keeps more access than the last command granted. The flip side: a background process that needs a host must have it granted on every later command, or it loses it. Escape test: "background process loses access after a narrower run".
- [ ] **Background processes can write to `/workspace` between commands.** `checkpoint`, `fork` and `merge` pause the sandbox's VM (and the parent sandbox's, for `merge`) while they hold the lock, so they clone a still tree. A single write that was in progress when the VM paused can still be half-applied. `diff` doesn't lock or pause, so it can show half-written files.
  *Fix:* if half-applied writes matter, `sync` inside the guest before pausing (needs a protocol message).
- [ ] **The VM stops 3 s after a command that left nothing running, and 5 minutes after one that left something running** (constants, `QUIET_IDLE_SECONDS` and `VM_IDLE_SECONDS`). After each command `init` reports whether any process a command started is still alive; while one is, it checks each second and reports again when the last one ends. A dev server left running is killed 5 minutes after the last command. Each stop costs the next command a fresh VM: at 48 MCP agents in a burst, the median Bash call took 80 ms at 3 s, 1.8 s at 1 s, 151 ms at 10 s (PERF.md, "Stopping VMs with nothing running"). Stopping is a hard power-off: nothing gets SIGTERM, and a background write to `/workspace` can be cut mid-file. `forkd rm` and daemon exit stop it the same way.
- [ ] **Memory per kept sandbox only grows until the VM stops, and is given back only when it stops: 3 s after a command that left nothing running, under memory pressure, or after 5 minutes idle.** At rest a kept VM is 123 MB `phys_footprint`; it keeps whatever its programs touched, up to the VM's memory (512 MB when this was measured; 1 GB by default now) plus overhead (432 MB after a program allocated and freed 300 MB). 8 kept sandboxes that each ran `node -e 1` hold 1.6 GB. Stopping the VM is the only reclaim that works (balloon, `drop_caches`, compaction and waiting don't; PERF.md, "Returning kept-VM memory"). When macOS reports memory pressure, the daemon stops idle kept VMs, longest idle first: on "warning" one every 10 s while the level stays at warning, on "critical" all of them at once. A VM running a command, one paused for `checkpoint`/`fork`/`merge`, and unclaimed pool VMs are never stopped for pressure. Gaps:
  - A kept VM that is busy (or a sandbox with a background job that a long command keeps alive) holds its memory however high the pressure gets.
  - The stop is a hard power-off, the same as the idle stop: background processes in that sandbox die with no warning, and the next command takes a fresh VM (one first run, ~4–14 ms plus node's ~110 ms if used).
  - macOS's notification reaches the daemon late or not at all, because it notifies the biggest processes first and the daemon's own footprint is ~4 MB (the VMs' memory is charged to their own processes). A 30 s simulated critical produced no notification. So the daemon also reads `kern.memorystatus_vm_pressure_level` every 10 s while any kept VM is idle: reaction time is up to 10 s, and that's one wake-up every 10 s while a sandbox sits idle.
  - Tested only with `sudo memory_pressure -S` (simulated levels). Real pressure couldn't be reached safely on a 32 GB Mac: `memory_pressure -l warn` ran 240 s without reaching warning because its pages compress.
  - Under "warning", 10 s per VM may be too slow if many sandboxes are idle; the interval (`PRESSURE_CHECK_SECONDS`) is a guess, not measured against real pressure.
  *Fix:* save idle VMs to disk instead of stopping them (macOS 14 save/restore); re-test the balloon on new macOS releases; measure the warning interval under real pressure.
- [ ] **`shell` and `run` can't overlap on one sandbox.** The sandbox lock is held for the whole command, so a `run` while a `shell` is open fails with "sandbox is busy (forkd shell, pid N)". init accepts many connections but runs one command at a time.
- [ ] **`run` waits for background processes that keep its output open,** like ssh. Start them with output redirected (`nohup cmd >log 2>&1 &`).
- [ ] **If the client goes away mid-command** (Ctrl-C, killed, MCP timeout), the guest kills that command's process group. Background processes it started in other groups (`setsid`) keep running.
- [ ] **Blocked-connection reports include background processes.** A run's "blocked N network connections" counts everything the VM tried during that run.
- [ ] **Orphaned processes are reaped between commands,** so zombies from background processes linger while the sandbox is idle.

## Persistent MCP connection (PERF step 4)

- [ ] **The 1 ms target holds only on a busy CPU.** A repeat `forkd_run` is 274 µs p50 back to back, 3.1 ms after 0.3 s of idle. See PERF.md for where it goes.
- [ ] **`forkd mcp` holds one connection per sandbox it has used,** up to 64 (the least recently used is closed after that). A held connection doesn't keep the VM alive: the idle timer counts commands, and the VM stops 3 s after the last one, or 5 minutes when something still runs (78aa37c). The next call then gets a new VM transparently: background processes are gone, while `/workspace`, `/tmp` and installed packages stay (2da307a).
- [ ] **A guest accepts at most 32 connections at once.** Each `forkd mcp` process that used the sandbox holds one; a 33rd connection is closed straight away, and that command fails with "lost connection to guest". Only matters with many MCP servers on one sandbox.
- [ ] **The sandbox lock is taken per command.** Between MCP calls the CLI can use the sandbox; during one it gets "busy (forkd run, pid N)", where N is the MCP server's pid.
- [ ] **Waiting instead of failing on the lock.** `checkpoint`, `fork`, `merge` and `grade` wait for any command holding the lock (including an open `shell`, which can be a long wait). `run`, `shell` and MCP commands wait when one of those four holds it and fail with "busy" otherwise. This changed the CLI too.
- [ ] **Timeouts close the held connection.** The guest kills the command's process group, the result reports exit code 143 as before (it used to be the killed client's status), and the next call opens a new connection.
- [ ] **Without the daemon, `forkd_run` still spawns `forkd run`** (a fresh VM per call). `tests/mcp/compare.py` (`make mcp-test`) checks both paths return identical results for stdout, stderr, non-zero exit, no output, truncation, timeout, a blocked connection, a missing sandbox and a bad name.
- [ ] **Calls are handled one at a time.** Overlapping requests on stdin are answered in order.

## Per-task root images (HARBOR step 3)

`forkd create <base> --image <root.img>` gives a sandbox its own read-write root disk (a clone of the image, made by `image-from-docker.sh`). Writes outside `/workspace` persist across runs and VM stops.

- [x] **`fork` and `checkpoint` now carry the root disk.** A snapshot clones `root.img` next to `workspace/` and records `allow`, `cpus`, `memory` and `keep`; each fork gets its own clone of the disk and the same size. The disk is consistent at a command boundary (`init` syncs after each command) and the VM is paused while it is cloned.
- [ ] **Every command on an image sandbox ends with a `sync()` in the guest.** The daemon stops idle VMs with a hard power-off, so an ext4 root must be flushed before the exit status is sent. Cost: none measurable for a command that writes nothing, about +30 ms p50 after writing 50 MB. Background processes writing after their command ends are not flushed until the next command, and are cut off by the idle stop.
- [ ] **A power loss or kernel panic on the Mac can lose the last writes to a root image.** The disk is attached in `fsync` synchronization mode, not Apple's default `full`: a guest flush reaches the drive but doesn't force its write cache. `full` cost ~8 ms per flush and made package installs 3-4x slower than Docker (`research/trial-speed/REPORT.md` on branch `research/trial-speed`). Workspace files live on the Mac's filesystem and are unaffected.
  *Fix:* none planned; sandboxes are disposable. Make it a per-sandbox choice if a long-lived sandbox ever needs `full`.
- [ ] **Image size is fixed at conversion time** (default 10 GB apparent, as many MB as the third argument says). The file stays sparse (a 10 GB Ubuntu image takes ~83 MB on disk, a python:3.13-slim one ~129 MB), but a guest that fills the disk gets ENOSPC, and it can't be grown afterwards. Clones are copy-on-write on APFS only; on other filesystems `clonefile` fails.
- [ ] **The root disk is not shrunk or reclaimed.** Blocks the guest wrote and freed stay allocated in the clone until `forkd rm`, and count toward the sandbox's disk limit.
- [x] **The VM was always 1 CPU and 512 MB.** Fixed with `create --cpus/--memory` (see "Fixed VM size").
- [ ] **A daemon-booted image sandbox doesn't use the warm pool.** The first run boots a dedicated VM (~250 ms) because pool VMs carry the default Debian disk; later runs reuse it like any kept VM. After an idle or pressure stop, the next run boots again from the same `root.img`.
- [ ] **Image `ENV` and `WORKDIR` are applied by `init`, not by the shell.** `ENTRYPOINT`, `CMD`, `USER` and `VOLUME` are ignored. `ENV` lines with newlines in their values break (one `KEY=VALUE` per line).
- [ ] **The image must be arm64 and have `/dev`, `/proc`, `/sys` and a kernel-compatible userland** (glibc and musl both work; tested with Ubuntu 24.04 and Debian bookworm).
- [ ] **`root.img` is read-write, so the one image file must not be attached to two VMs.** The daemon serialises boots per sandbox; a cold `forkd run` racing a daemon boot of the same sandbox is prevented only by the sandbox lock.

## Harbor environment (HARBOR step 4)

`bench/harbor/forkd_env.py`, loaded with `PYTHONPATH=bench/harbor harbor run --env forkd_env:ForkdEnvironment`. Not a general Harbor provider; it is the smallest adapter that runs the Terminal-Bench oracle.

- [ ] **Root only.** `exec` accepts `user` None, `"root"` or 0 and raises otherwise (the image's `USER` is ignored anyway).
- [ ] **Not mounted.** `/logs/*` are copied out with `download_dir` after each phase; nothing is bind-mounted into the VM.
- [ ] **Files cross the shared workspace by copy.** Every upload/download is two copies (host, then guest `cp -a`) and puts a staging dir under `<workspace>/.harbor/`, so large artifacts cost double disk and time. `download_file`/`download_dir` don't chown; ownership is whatever the guest root wrote.
- [ ] **`--force-build` does not rebuild.** Images are cached in `~/forkd-bench/images/<task>-<content hash>.img`; stale cache entries are never deleted, and the hash covers only `environment/`, not the base image the `FROM` tag points at.
- [ ] **Network is `--allow-host '*'` always.** A task's restricted network policy is not enforced, and `network_policy` isn't validated.
- [ ] **Builds need local base images.** `docker build --pull=false`; a missing base image fails the trial.
- [ ] **No `attach`, no SSH, no GPU, no compose/sidecars, no `prebuilt docker_image` path** (always builds the Dockerfile).
- [ ] **`FORKD_HOME` must be short** and the daemon must already be running; `preflight` only checks that the socket accepts a connection.
- [ ] **One command at a time per sandbox** (forkd's `init`); an agent that issues parallel `exec`s on one trial would serialise or fail.
- [ ] **Hard-kill on timeout.** A timed-out `exec` kills the `forkd run` client; background children the command started keep running in the VM until `forkd rm`.
- [ ] **The guest has no hostname** (`root@(none)` in a shell prompt); Docker sets one per container. No Terminal-Bench task tested so far depends on it.
  *Fix:* `sethostname()` in `init`, from the sandbox name.

## Setup snapshots (HARBOR step 7)

`harbor run ... --plugin forkd_env:SetupSnapshots`: the first trial of each (task image, agent config) pair checkpoints its sandbox when the agent's setup is done (Harbor's `AGENT_START` hook); later trials of the pair start as forks of it, so the agent's installer finds itself installed.

- [ ] **A trial that starts while its pair's first trial is still setting up waits for it** (inside `start()`, so the wait counts against Harbor's environment build timeout) and then forks. Harbor queues trials sample by sample, so with `-k 1` no pair has a second trial and every trial installs as before. If the first trial dies before its agent starts, or its checkpoint fails, the next waiting trial becomes the builder.
- [ ] **Unpinned agents: snapshots are deleted at job end only when the job ends normally.** A crashed or interrupted `harbor run` leaves `setup-<job>-<hash>` checkpoints in the store, and an agent's setup can write credentials to disk. Remove them with `forkd rm --force setup-...`. They are never reused by a later job (the name carries a per-job tag).
- [ ] **Pinned agents: the snapshot is kept and reused by later jobs.** When the trial's agent config pins a version (`--ak version=2.1.337`; `latest` or no version doesn't count), the snapshot is named `setup-<hash of image file name, concurrency_key, version>` with no job tag, is not deleted at job end, and a later job forks from it without installing. It stays under `FORKD_HOME/snapshots` until you remove it with `forkd rm --force setup-...`. Cost: a clone of the sandbox's `root.img` (up to 10 GB apparent, much less on disk since clones share blocks with the image) plus the workspace, per (task image, agent, version). A second job on an image file that was rebuilt takes a new snapshot; the old one is not collected.
- [ ] **Every fork registers its own secrets.** The first trial's sandbox is gone by the time a later job forks, so the plugin calls `forkd fork <snapshot> --secret ANTHROPIC_API_KEY`, which reads the key from the plugin's environment and gives each child its own placeholder. A fork without `--secret` of a checkpoint whose source is gone has no secrets, and its `forkd run` is refused.
- [ ] **A snapshot is kept across jobs only if the agent received no raw credentials during setup, and a byte scan of it finds none.** forkd swaps a registered secret (`ANTHROPIC_API_KEY`, `_SECRET_ENVS`) for a placeholder; every other credential the agent gets (`OPENAI_API_KEY`, `CODEX_API_KEY`, `ANTHROPIC_AUTH_TOKEN`, OAuth tokens, `HF_TOKEN`, git tokens) reaches the guest as is and may be written to disk. While a trial builds a snapshot, the plugin collects the credential values this Harbor process could hand the guest: every `os.environ` value (8 characters or more) whose name contains KEY, TOKEN, SECRET, PASSWORD, AUTH or CREDENTIAL (any case) and is not a registered secret's, plus every credential-named env var an exec passes. A value that appears in an exec's env, command text or `--cwd`, or in the bytes of a file passed to `upload_file`/`upload_dir` (symlinks skipped), counts as received; the log names the variable, never the value. If there is any, or if no secret is registered at all, the snapshot is not kept: it is not marked, it serves the rest of that job and is removed at job end. The reason is that the scan only finds plain copies of a value, not one inside gzip/zip, git objects, base64 or UTF-16, so the only safe reuse is when nothing but placeholders ever entered the guest. A credential that is not in this process's environment (a value the agent fetches or derives itself) and is written by the agent's own installer is seen only by the scan, and the scan's needles are the registered secrets plus those environment credentials. When a kept snapshot passes, the plugin has streamed `root.img` and every workspace file for the registered values (a few seconds per snapshot); a hit logs a warning (never the value), removes the snapshot and the builder carries on without one. A clean result writes `scanned-clean`, and a later job reuses only snapshots that have it.
- [ ] **Concurrent jobs: one process owns a kept name at a time.** The building job holds an `flock` on `FORKD_HOME/setup-locks/<name>.lock` from before the checkpoint until `scanned-clean` is written (or to job end when the snapshot is not kept, or the build failed). A job that can't take the lock and finds no marker uses a per-job name for that pair instead, and an unmarked snapshot is removed only by the job holding the lock. A job that can't take the lock but finds the marker forks the snapshot. The reuse name now hashes the image file's size and mtime as well as its name, so a rebuilt image under the same name is a new pair (kept snapshots named by the old hash are not collected).
- [ ] **A forked trial gets everything the first trial wrote before its agent started**, not only the install: files the agent's `configure()` wrote (rewritten by each trial's own `configure()`), `/tmp`, `/workspace`. `/logs/agent`, `/logs/verifier` and `/logs/artifacts` are emptied. Processes don't carry over (the fork boots a fresh VM), so an agent whose setup starts a daemon must start it again in `configure()`.
- [ ] **The key is the task image file plus Harbor's agent `concurrency_key`** (plus the pinned version for a kept snapshot). An agent without a pinned version installs whatever is latest when the job's first trial of that pair runs, and every fork in that job gets that version.
- [ ] **A failed `forkd fork` fails the trial**; there is no fallback to installing from scratch. A failed checkpoint only logs a warning.
- [ ] **Docker has no equivalent in Harbor.** The comparison in HARBOR-RESULTS.md is forkd with snapshots against Docker as Harbor runs it, which installs the agent in every trial. A Docker plugin could `docker commit` after setup (measured 30-66 s per commit, a 410 MB layer for claude-code); that comparison was estimated, not run.

## Apt cache for the Harbor comparison (`APT_CACHE=1`)

`bench/harbor/aptcache.sh start` runs apt-cacher-ng on 127.0.0.1:3142; `run_terminus.sh` with `APT_CACHE=1` points all three configs at it.

- [ ] **Only apt over plain HTTP is cached.** The claude-code installer's download and anything over HTTPS go direct. The cache serves `ports.ubuntu.com/ubuntu-ports`, `deb.debian.org/debian` and `debian-security`, and `security.debian.org`; any other host or path is refused (403), so an image whose `sources.list` points elsewhere is not sped up.
- [ ] **The first install fills the cache.** A cold install measured 201 s for claude-code (662 upstream fetches), a warm one 29 s. Run one install before a timed comparison or the first config pays for it. Hit/miss counts come from `aptcache.sh stats` (cumulative since the container was created).
- [ ] **Docker's main container gets an apt proxy file, and nothing else does** (`docker-aptcache.yaml` mounts `apt-proxy.conf`; it was `http_proxy` before, which broke Claude Code's installer). Image builds are not proxied. Needs Docker Desktop (`host.docker.internal`).
