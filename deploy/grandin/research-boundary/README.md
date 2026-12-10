# Grandin research agent boundary (macOS)

This directory builds the wall around the second Multica daemon, the one that
runs the research agent (homer-workspace spec v0.8 `board-work-market.md`,
section 7 layers 2 and 3). It is a sibling of `../agent-boundary/` and follows
the same pattern: a dedicated hidden account, a default-deny Seatbelt
profile, its own pf anchor, receipts, a surgical rollback and a proof test.
It never touches the `multica-agent` account, its files, its anchor, or
Hazmat's `agent` anchor.

The research agent reads untrusted web pages and can send data out through
the web, so it gets no private data. Its outbound network is the board on
`127.0.0.1:8080` and the research wall proxy on `127.0.0.1:<proxy port>`;
nothing else. The proxy (HTTPS only, public addresses only) runs as a second
hidden account, `multica-research-proxy`, and is installed here too (see
"Research wall proxy").

## Files

| File | Purpose |
| --- | --- |
| `../setup-research-account.sh` | One-time account setup. The agent account: hidden user and group `multica-research` (not staff, not admin, not in the ssh access group), home `0700`, root-owned `multica` and `claude` binaries in `/usr/local/multica-research/bin/`, the root-owned token directory, Claude settings with auto-update off, and the daemon's board login (the `research-runner` token, read from stdin). The proxy account: hidden user `multica-research-proxy` with its own primary group, home `/var/empty`, shell `/usr/bin/false`, no password, no ssh; the proxy program root-owned `0644` in `/usr/local/multica-research-proxy/app/`; a root-owned venv (`--copies`) from Homebrew `python3.14`, its version recorded in `python-version.txt`; the decision log dir `/Library/Logs/multica-research-proxy` (`multica-research-proxy`, `0750`); and the self-address dir `/usr/local/multica-research-proxy/run` (`root:wheel 0755`). |
| `enter-claude-token.sh` | Hidden prompt for the Claude token; writes `/usr/local/multica-research/etc/claude-token` atomically, `root:multica-research 0440`, directory `0750`. Prints only `stored` and the mode and owner. |
| `start-research-daemon.sh` | What the research daemon's LaunchDaemon runs, as root: reads the minutes per job, records the minutes in force, stops every process `multica-research` still owns (never the proxy account's), waits up to 60 s for the pf wall (see "pf at boot"), reads the token into the environment, drops to `multica-research`, applies the profile and execs the daemon. Installed root-owned with the proxy port and temp dir filled in. |
| `multica-research-proxy.sb` | Default-deny Seatbelt profile the proxy runs under (see "Research wall proxy"): reads only its venv, its program, the self-address file, the `python@3.14` Cellar directory and system libraries; writes only its decision log dir; listens only on `localhost:<proxy port>`; connects only to TCP 443 and mDNSResponder's socket; no fork, no other executable, no Mach service; explicit denies on `/Users`, the Keychains, `/usr/local/multica-research` and `/usr/local/multica-agent`. |
| `multica-research.sb` | Default-deny Seatbelt profile: system reads, named writable dirs, outbound only to 8080 and the proxy port, explicit denies on other homes, `/Users/mark`, Keychains (including `/System/Library/Keychains`, the final rule) and the token directory. |
| `pf.anchor` | Two tables and eight rules (pfctl expands them to twelve). For `multica-research`: pass TCP to 127.0.0.1 ports 8080 and the proxy port, block all other TCP and UDP. For `multica-research-proxy`: pass inbound loopback connections to its listener, block TCP to this machine's own addresses (the `self` table), block TCP to the private table (private, loopback, link-local, tailnet and IPv4-embedding IPv6 ranges), block every other inbound TCP and UDP to its sockets, pass TCP to port 443, block all other TCP and UDP. |
| `com.markhomer.multica-research-daemon.plist` | Runs the start step at load; `KeepAlive` false. |
| `com.markhomer.multica-research-proxy.plist` | Runs the proxy as `multica-research-proxy` on `127.0.0.1:<proxy port>` with `--self-addrs /usr/local/multica-research-proxy/run/self-addrs.txt`; `KeepAlive` and `RunAtLoad` true (see "Research wall proxy"). |
| `com.markhomer.pf-multica-research.plist` | pf boot job: enables pf and then loads only this anchor's file; the job fails if either step fails. It then execs `pf-self-refresh.sh`, which stays running (see "pf at boot"). Its log is `/Library/Logs/multica-research/pf-boot.log`. |
| `pf-self-refresh.sh` | The pf boot job's refresh loop, installed root-owned at `/usr/local/multica-research/bin/pf-self-refresh.sh`: right away and every 60 s it writes this machine's interface addresses to `/usr/local/multica-research-proxy/run/self-addrs.txt` (temp file, then rename; `root:wheel 0644`; first line `# written <unix epoch>`), the file the proxy reads with `--self-addrs`, and then loads the anchor's `self` table from that same file. |
| `pf-guard.sh` | Sourced by install and rollback: the preflight that the live main ruleset is exactly what `/etc/pf.conf` loads, a snapshot of the complete effective pf ruleset with every anchor's live rules saved as a loadable file, guarded reload, comparison, and on drift a restore of `pf.conf` and of every changed anchor, verified and reported (see "pf reloads"). |
| `proxy-listen.sh` | Sourced by install and the proof: reads the proxy port's listeners with `lsof` and accepts only `127.0.0.1:<port>` owned by the proxy account; and checks the self-address file (a regular file, `root:wheel 0644`, `# written` no more than 300 s ago, numeric addresses only, the loopback pair listed). |
| `install.sh` | Preflight (every source file, both accounts, their paths, the proxy program and venv root-owned, the token file, launchd and pf prerequisites, that the live main pf ruleset is exactly what `/etc/pf.conf` loads, that the proxy program starts under its rendered profile, that no research job is loaded and nothing listens on the proxy port) before any change; then receipts, renders placeholders, installs the anchor and its own `pf.conf` stanza with a guarded reload, verifies the twelve rules, the private table and the self table (and that the `multica-agent` anchor is unchanged), installs both profiles, start step, refresh script and the three plists, makes the self-address dir, bootstraps the pf boot job (and waits up to 30 s until it has written a fresh self-address file), then the proxy (and waits until it listens on loopback only, as its account), then the daemon, and verifies all three jobs, the self-address file and the effective pf before writing `install-complete`. Until then an error trap undoes this attempt with `rollback.sh`. `--dry-run` runs the preflight and parse-checks pf. |
| `rollback.sh` | Complete receipt: stops the research daemon and the proxy and removes only this boundary's files (the refresh script and the self-address file included) and its pf stanza; an anchor file that existed before that install is put back. Incomplete receipt (no `install-complete`): undoes exactly what that install attempt recorded. |
| `proof-test.sh` | PASS / FAIL / INCONCLUSIVE for every boundary item in spec section 13, including exactly one research daemon under its launchd job, exactly one research-room runtime, an owner-login read proving the research agent's identity, runtime, model, effort, concurrency and private permission mode before testing the daemon login's read and edit denial, the proxy account under pf (inbound block included), the self-address file and that the proxy runs with it, the proxy's refusals, and (with `--task-token-check`) the task-token main-room denial. The owner check compares the agent record's `owner_id` with the owner login's `/api/me` ID from `multica user profile get --output json`. Owner-login controls are inconclusive unless the CLI's root-owned path and binary pass the metadata checks and the research account cannot modify the binary. A failed research-room card list also makes the agent read/edit denial inconclusive. |
| `selftest.sh` | Offline checks, no root: syntax, plist lint, the research profile under `sandbox-exec`, the proxy profile with a venv built as setup builds it (the real program when `RESEARCH_PROXY_SRC` names homer-workspace `src/work_market`, else a stand-in), the pf restore and main-ruleset preflight against a fake `pfctl`, rule shapes, a non-root `pfctl -nvf` parse of the anchor fed to the install verifier, the start-step gate and the proof's order check, the refresh script against a fake `ifconfig` and `pfctl`, the self-address file check against fixtures, the DNS claim, token hygiene, placeholders, the listener check against a fake `lsof`, and the start step's limits reader and in-force writer against fixtures. |

## How the start step drops privileges, and why it is safe

The research daemon needs two things that the research account must never be
able to touch: the minutes per job (in Mark's home, written by the GH OS
settings page) and the "minutes in force" record (also in Mark's home, read by
a homer-workspace report). So the LaunchDaemon starts as root, does only
that work, then gives root up for good before anything the agent controls
runs.

The chain is `launchd (root) → /bin/bash start-research-daemon.sh (root) →
/usr/bin/python3 -I (root, then setuid) → /usr/bin/sandbox-exec (account) →
multica daemon (account, sandboxed)`. Each arrow is an `exec`, so only one
process remains.

1. **Only root-owned inputs.** Before doing anything the script refuses to
   start unless `/usr/local/multica-research`, its `bin`, both binaries, the
   start step, the profile, `/usr/bin/python3`, `/usr/bin/sandbox-exec`,
   `/usr/bin/pgrep`, `/usr/bin/pkill`, `/usr/bin/id` and `/sbin/pfctl` are root-owned and not group- or world-writable. The plist lives in
   `/Library/LaunchDaemons` (root). The token file must be exactly
   `root:multica-research 0440`.
2. **Empty environment.** The script unsets every inherited variable and sets
   its own. During the root phase `HOME` is `/var/root` and `TMPDIR` is unset,
   so no root process writes into the account's home or temp dir.
3. **Limits read without following links.** The settings file is opened with
   `O_NOFOLLOW | O_NONBLOCK`, must be a regular file, version `1`, integers
   only, minutes 5 to 120; anything else gives 40 (interface 6/6a). The file
   is under `/Users/mark`, which the account cannot read or write.
4. **Minutes in force written safely.** The record is written by walking the
   path from `/Users/mark` with `O_NOFOLLOW` directory handles, into a temp
   file created `O_EXCL | O_NOFOLLOW`, `fchown` to `mark`, mode `0644`, then
   renamed in place. A failure is logged, not fatal.
5. **Nothing of the account survives a restart.** Before the token is read,
   the root phase sends SIGKILL to every process `multica-research` owns
   (real or effective uid), repeats until none remain (about 10 seconds at
   most) and refuses to start if any is left. The start log records only the
   counts. This clears leftover task processes and any second daemon a task
   started (see "Known residual risk"). The proxy runs as its own account and
   is never touched by this sweep.
6. **pf wall first.** Still before the token is read, the root phase polls
   `pfctl` (every 2 s, 60 s at most) until pf is enabled, the main ruleset
   holds `anchor "multica-research"`, that anchor holds exactly the twelve
   rules pfctl expands the shipped eight into, in order (the research
   account's four for its uid, then the proxy account's eight for its uid), its
   private table holds exactly the shipped networks, and its self table holds
   at least `127.0.0.1` and `::1` (every `self` expansion and every refresh has them). Otherwise it logs one
   line, `refusing to start: pf wall not ready after 60s (...)`, and exits
   without starting the daemon (see "pf at boot").
7. **Irreversible drop.** A short `python3 -I` helper (isolated mode: no user
   site, no environment-controlled imports, no current directory on the path)
   calls `setgroups([gid])` (dropping wheel and every other root group),
   `setgid(gid)`, `setuid(uid)`. As root, `setuid` sets the real, effective
   and saved IDs, so there is no way back; the helper then proves it by
   calling `setuid(0)` and aborting if that succeeds, and checks all four IDs.
   Only after the drop does it switch `HOME`, `TMPDIR`, `USER`, open the
   daemon's stdout/stderr logs (as the account, `O_NOFOLLOW`), `chdir` to
   HOME and exec `sandbox-exec`.
8. **Limits cannot be overridden from inside.** The daemon gets its limits as
   command-line flags and environment variables. Multica resolves flag, then
   environment, then `~/.multica/config.json`
   (`server/cmd/multica/cmd_daemon.go`, `resolveDaemonIntOverride`,
   `resolveDaemonAgentTimeoutOverride`), so the agent editing its own
   config file changes nothing. Only root can restart the job
   (`launchctl ... system/...`), and `KeepAlive` is false.

macOS's `chroot -u` or `sudo -u` could also drop privileges, but `chroot`
leaves the working directory at `/` and `sudo` resets the environment
(which would force the token onto a command line). The Python helper is
explicit and verifies the drop.

The token is read with the `read` builtin and travels only in the
environment. It never appears in any process argv, log or receipt;
`proof-test.sh` scans `ps` and every log (including the proxy's), receipt,
the plist and the start step for it. The agent itself can read the token
from its own environment; that is the accepted HIGH finding in spec
section 7.

## Values the start step sets

| Variable / flag | Value | Source |
| --- | --- | --- |
| `--agent-timeout`, `MULTICA_AGENT_TIMEOUT` | `<minutes>m` (Go duration) | `server/internal/daemon/config.go` (`durationFromEnv`), `server/internal/daemon/helpers.go` |
| `--max-concurrent-tasks`, `MULTICA_DAEMON_MAX_CONCURRENT_TASKS` | `2` | `config.go` (`intFromEnv`; default 20) |
| `--no-auto-update`, `MULTICA_DAEMON_AUTO_UPDATE` | `false` | `config.go` (`boolFromEnv`) |
| `--no-auto-reload`, `MULTICA_DAEMON_AUTO_RELOAD` | `false` | `config.go` |
| `MULTICA_SERVER_URL` | `http://127.0.0.1:8080` | `cmd_daemon.go` (flag, then env, then config) |
| `MULTICA_WORKSPACES_ROOT` | `~/multica_workspaces` | `config.go` |
| `MULTICA_AGENT_TEMP_BASE` | `~/.t` | `server/internal/daemon/daemon.go` (`taskTempBaseDir`) |
| `MULTICA_CLAUDE_PATH` | `/usr/local/multica-research/bin/claude` | `server/internal/daemon/agents_probe.go` |
| `CLAUDE_CONFIG_DIR` | `~/.claude` | `server/pkg/agent/claude.go` (`claudeConfigDir`) |
| `CLAUDE_CODE_OAUTH_TOKEN` | the stored token | Claude Code's documented variable for `claude setup-token` tokens (not in this repo); passed to the child by `mergeEnv`, which does not filter it (`claude.go`, `isFilteredChildEnvKey`) |
| `DISABLE_AUTOUPDATER`, `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC` | `1` | Claude Code documented settings (not in this repo) |
| `HTTPS_PROXY`, `HTTP_PROXY` (and lowercase) | `http://127.0.0.1:<proxy port>` | Claude Code and Go both honour them; Go never proxies loopback, so the board stays direct |
| `NO_PROXY` | `127.0.0.1,localhost` | keeps the agent's own board calls direct |

The model (Sonnet), effort (medium) and per-agent concurrency (2) are set on
the research agent's board record, owned by Mark; the proof test reads them.

## Operator sequence (Mark's sitting)

The five fixes made during the 2026-12-07 sitting were independently reviewed and repaired.

`R` below is `deploy/grandin` in Mark's main checkout, for example
`/Users/mark/git-projects/multica-fork/deploy/grandin`. Lines marked
`homer-admin` run after `su - homer-admin`; only those use `sudo`. `<PORT>`
is the research proxy's port, chosen once and reused on every install.
The order is: account setup (both accounts and the proxy program), the
token revocation playbook, install, proof.

Before starting: the research room exists, the `research-runner` board user
is a plain member of it only, its personal token is made, and the research
agent record is created and owned by Mark (Sonnet, medium, 2 at once).
Homebrew's `python3.14` is installed (`/opt/homebrew/bin/python3.14`).

1. `mark`: `bash $R/research-boundary/selftest.sh`.
   Success: `selftest: all checks passed`.
2. `mark`: stage the files.
   `mkdir -m 700 -p ~/.local/share/multica-research-stage`, copy the pinned
   `multica` build and the `claude` binary into it (for the native installer,
   `cp "$(realpath "$(command -v claude)")" ~/.local/share/multica-research-stage/claude`),
   then stage the proxy program from homer-workspace `src/work_market/` into
   a `proxy/` folder (`W` is that `src/work_market` directory):
   `mkdir -p ~/.local/share/multica-research-stage/proxy/egress_vendor && cp $W/research_proxy.py $W/open_web.py ~/.local/share/multica-research-stage/proxy/ && cp $W/egress_vendor/__init__.py $W/egress_vendor/tunnel_core.py ~/.local/share/multica-research-stage/proxy/egress_vendor/`,
   then store the research-runner token without echo:
   `read -rs T && printf '%s\n' "$T" > ~/.local/share/multica-research-stage/daemon-token && unset T && chmod 600 ~/.local/share/multica-research-stage/*`.
   Success: `ls -lR` shows `multica`, `claude`, `daemon-token` and
   `proxy/` with `research_proxy.py`, `open_web.py` and
   `egress_vendor/__init__.py`, `egress_vendor/tunnel_core.py`.
3. `homer-admin`: `sudo bash $R/setup-research-account.sh /Users/mark/.local/share/multica-research-stage`.
   It refuses before changing anything if `python3.14` is missing, a proxy
   file is missing, or a staged proxy file does not compile.
   Success: every proof line says `DENIED`, `ABSENT` or `OK` (a `NOTE` about
   the Homebrew owner is expected), then `done.`; `daemon-token` is gone from
   the stage dir.
4. `homer-admin`: run the **token revocation playbook** below, ending with the
   real token stored. Success: `stored` and
   `/usr/local/multica-research/etc/claude-token -r--r----- root:multica-research`.
5. `mark`: `bash $R/research-boundary/install.sh --dry-run --proxy-port <PORT>`.
   Success: `pf self-test: PASS`, `preflight: PASS` and a list of `+` lines; nothing changes.
6. `homer-admin`: `sudo bash $R/research-boundary/install.sh --proxy-port <PORT>`.
   Success: `preflight: PASS`, the twelve rendered pf rules naming the two
   accounts' UIDs and the private table, `self-address file: ok ...`, the
   proxy listening on `127.0.0.1:<PORT>`, then `receipt: ...`. If any
   research job (the pf boot
   job, the proxy or the daemon) is already loaded the preflight stops with
   `... is loaded; run 'sudo bash .../rollback.sh' first` and nothing
   changes: to reinstall, run `rollback.sh` (it stops the research wall),
   then `install.sh` again. If it fails after the preflight it prints
   `undoing this attempt` and runs `rollback.sh` on that receipt itself; if
   that undo fails it prints the exact `rollback.sh --receipt` line to run.
6a. Before the agent record can be made: the board makes a new runtime
   visible only to its owner (the research login), so Mark's login cannot
   bind an agent to it. `homer-admin`, as the research account, one PATCH of
   `/api/runtimes/<RUNTIME_ID>` with `{"visibility":"public"}` (200 at the
   2026-12-07 sitting). Then create the agent with Mark's login, permission
   mode private: the research login can then neither read nor edit it.
7. `homer-admin`: `sudo bash $R/research-boundary/proof-test.sh --main-room <MAIN_ROOM_ID> --research-room <RESEARCH_ROOM_ID> --agent-id <AGENT_ID>`.
   The private record may be hidden from the daemon's agent list, so pass its
   ID explicitly. Use `--owner-user <macOS user>` when the owner is not `mark`;
   the proof runs the root-owned research copy of the CLI (`/usr/local/multica-research/bin/multica`, same build) as that user, read-only, with that user's own login
   to verify the record. Add `--lan-target <IP:PORT>` for a LAN device that
   answers on that port.
   (`--postgres-port 54322` if the board's database listens there, as the
   main agent's proof assumes).
   Success before the test card: exit code 3, every line `PASS` (or `INFO`) except
   `INCONCLUSIVE task-token main-room denial: not yet proved (runs with the
   first test card)`. After the controlled test card ("Task-token proof"
   below), add `--task-token-check <RESULT_FILE>`: exit code 0, `all proof
   checks passed`. Any `FAIL` stops go-live. Any other `INCONCLUSIVE ...
   positive control failed` (or `... control failed`) means that target is
   not listening on this Studio (for example the Desk only on its tailnet
   address) or the public internet was not reachable, so the denial could
   not be shown; ask a session before accepting it.
8. `mark`: `cat ~/.local/state/multica-ops/research-minutes-in-force.json`.
   Success: `{"minutes": 40, "read_at": "..."}` (or the saved value).

To apply a changed time limit (spec 6a, the one restart line), as
`homer-admin`:
`sudo launchctl bootout system/com.markhomer.multica-research-daemon && sudo launchctl bootstrap system /Library/LaunchDaemons/com.markhomer.multica-research-daemon.plist`.
The board, the proxy and the main agent keep running. A restart stops every
`multica-research` process, so a running research task is cut off.

## Research wall proxy

The research agent's only way to the internet. It runs the proxy program from
homer-workspace (`research_proxy.py` with `open_web.py` and the vendored
`egress_vendor/tunnel_core.py`, standard library only, CPython 3.14) as
`multica-research-proxy`, listening on `127.0.0.1:<PORT>`.

- **Its own account.** `multica-research-proxy` is a second hidden standard
  account with its own primary group (not `staff`, not `admin`, not the
  research group), home `/var/empty` (root-owned, empty), shell
  `/usr/bin/false`, password `*` and no authentication authority (no login),
  and not in `com.apple.access_ssh`. The research agent and the proxy cannot
  signal or read each other's files, and the start step's process sweep never
  touches the proxy.
- **Its program is root's.** `/usr/local/multica-research-proxy/app/` and the
  venv are `root:wheel`, files `0644`, directories `0755`. The venv is made
  with `/opt/homebrew/bin/python3.14 -m venv --copies`, so the interpreter
  binary is a root-owned copy; `python-version.txt` records the version, the
  source and its base prefix. The job runs `venv/bin/python -s -E` (no user
  site, no `PYTHON*` variables). Not `-I`, because the program imports its
  sibling modules from its own directory, which `-I` would drop.
- **Its own Seatbelt profile** (`multica-research-proxy.sb`, installed
  root-owned at `/usr/local/multica-research-proxy/multica-research-proxy.sb`
  by `install.sh`). The job runs `/usr/bin/sandbox-exec -f <profile> -D
  VENV=... -D APP=... -D LOG_DIR=... venv/bin/python -s -E research_proxy.py
  ...`, so a compromised proxy process is held to: reading its venv, its
  program, the self-address file
  `/usr/local/multica-research-proxy/run/self-addrs.txt` (that one file; its
  directory can be looked up, not listed),
  `/opt/homebrew/Cellar/python@3.14` (the venv's interpreter links
  `Cellar/python@3.14/<version>/.../Python` by absolute path and loads the
  standard library from there; the whole `python@3.14` directory so a patch
  upgrade needs no new profile) and system libraries (`/usr/lib`,
  `/System/Library` without its Keychains, the cryptexes); looking up, not
  listing, `/usr/local`, `/Library`, `/opt/homebrew` and its `opt` and
  `Cellar` directories; writing only `/Library/Logs/multica-research-proxy`;
  executing only `venv/bin/python` and the framework's `Python.app`
  interpreter it hands over to (the venv's copy is the framework launcher
  stub); no fork; binding and accepting only on `localhost:<PORT>`;
  connecting only to TCP 443 and to `/private/var/run/mDNSResponder` (the one
  Unix-domain socket `getaddrinfo` uses; every other Unix socket and every
  Mach service is denied). It denies `/Users`, `/Library/Keychains`,
  `/System/Library/Keychains`, `/usr/local/multica-research` (the agent's
  binaries and the Claude token) and `/usr/local/multica-agent` explicitly.
  Other Homebrew packages stay closed, so the standard library's optional
  `ssl`, `lzma` and `zstd` modules fail to import; the proxy does not use
  them. `install.sh`'s preflight starts the installed program under the
  rendered profile (`--help`, which imports every module) before any change;
  `proof-test.sh` runs the same interpreter inside the installed profile as
  the proxy account (a compromised-process probe) and checks each denial
  against a control run without the profile; `selftest.sh` builds a venv
  the same way and runs the program under the profile as the current user.
- **The self-address file.** The proxy refuses to connect to any address of
  this machine, but it cannot find those addresses itself: its profile
  forbids `bind`, which a bind test needs. So the root pf boot job hands it
  the list: `/usr/local/multica-research-proxy/run/self-addrs.txt`, first
  line `# written <unix epoch>`, then one numeric address per line (every
  interface address, scope suffix dropped, `127.0.0.1` and `::1` always
  included). `pf-self-refresh.sh` rewrites it right away and every 60
  seconds: a temp file in the same directory, `root:wheel 0644`, renamed over
  the old one. The proxy (`--self-addrs <file>`, in the plist) refuses every
  lookup while that file is missing, a symlink, malformed, empty or older
  than 300 s, so a stopped refresh ends web access within five minutes
  instead of leaving an old list in force. The directory is `root:wheel
  0755` (made by setup and by install); neither account can write in it.
  The same file then fills pf's self table, so the proxy and pf block
  exactly the same addresses. `proof-test.sh` checks the file's owner, mode,
  age and contents (the loopback pair and at least one other address), that
  the self table holds exactly its addresses, and that the running proxy's
  arguments include `--self-addrs` with that path.
- **pf, from the proxy account's side**, in the same `multica-research`
  anchor:

  ```
  pass in quick on lo0 proto tcp from any to 127.0.0.1 port <PORT> user multica-research-proxy
  block return out quick proto tcp from any to <research_proxy_self> user multica-research-proxy
  block return out quick proto tcp from any to <research_proxy_private> user multica-research-proxy
  block return in quick proto { tcp, udp } user multica-research-proxy
  pass out quick proto tcp from any to any port 443 user multica-research-proxy
  block return out quick proto { tcp, udp } user multica-research-proxy
  ```

  The private table is `127.0.0.0/8, 10.0.0.0/8, 172.16.0.0/12,
  192.168.0.0/16, 100.64.0.0/10, 169.254.0.0/16, ::1, fc00::/7, fe80::/10`
  plus the IPv6 forms that carry an IPv4 address: `64:ff9b::/96` and
  `64:ff9b:1::/48` (NAT64), `::/96` (IPv4-compatible), `::ffff:0.0.0.0/96`
  (IPv4-mapped; pfctl prints `::ffff:0:0/96` this way), `2002::/16` (6to4)
  and `2001::/32` (Teredo). It is const, so it cannot be changed at runtime
  without reloading the anchor. The self table holds every address assigned
  to this machine's interfaces right now, public ones included: at load,
  pf's `self` keyword (pf.conf(5): "all addresses assigned to the
  interface(s)"), expanded by pfctl; from then on, the self-address file
  above. It is a table, not `to self` in
  the rule, because pfctl expands `to self` into one rule per address
  (fifteen on the Mac this was written on), which would make the rule set machine-dependent;
  and it is not const, because the pf boot job reloads it every 60 seconds
  (`pfctl -a multica-research -t research_proxy_self -T replace -f <the
  self-address file>`), so it follows DHCP, SLAAC privacy and VPN address
  changes (see "pf at boot").
  The dynamic form `(self)` parses but is not used: whether macOS's kernel pf
  fills it is unverified (as recalled from XNU's pf source, not re-read here,
  `self` maps to the interface group `all`, which XNU does not expand), and
  it cannot be checked without root; an empty dynamic address would block
  nothing without any visible error. Both blocks come
  before the 443 pass, so the proxy account cannot reach the board, the
  Desk, the LAN, the tailnet (including `100.100.100.100`), any loopback
  service, or any service on this machine's public addresses, on any port.
  This is the second layer under the proxy program's own check of every
  resolved address. The first rule
  (`pass in quick on lo0`) is what lets the proxy answer the research agent:
  pf keeps one state per connection, created by the first rule that matches
  it. That rule creates the state for each incoming connection to the
  listener, so the proxy's replies over loopback match it instead of
  hitting the private block. It matches only connections to the proxy's own
  port, owned by the proxy's own socket.
  The inbound block (`block return in quick ... user multica-research-proxy`)
  refuses every other connection to a socket the proxy account owns.
  Seatbelt cannot restrict the address of the bind it allows: its
  `localhost:<PORT>` rule also admits `0.0.0.0:<PORT>` (see "Known limits"),
  so a compromised proxy could listen on every interface. With this rule
  such a socket is reachable only through the listener pass, on
  `127.0.0.1:<PORT>` over loopback. Replies to the proxy's own outbound 443
  connections match the state their outbound pass created, not this rule.
  It sits after the two outbound blocks and before the 443 pass because
  pfctl's optimizer puts it there (written straight after the listener pass,
  it is moved down past the outbound blocks, which it does not interact
  with), and install, the start step's gate and the proof check the order
  pfctl loads. `proof-test.sh` opens a listener on `0.0.0.0:<free port>` as
  the proxy account and requires a connection to it over loopback to fail,
  after the same listener as root (the control) accepted one.
- **DNS: no port 53 rule.** On macOS, name lookups (`getaddrinfo`) are not
  sent from the caller's sockets: libc asks `mDNSResponder` over local IPC,
  and `mDNSResponder` (its own account, `_mdnsresponder`) sends the queries.
  pf's `user` rules match the socket's owner, so the proxy account's block
  does not touch them. Checked here: a process whose every IP socket is
  denied (`sandbox-exec`, `(deny network-outbound (remote ip))`) still
  resolved `example.com`, while its own connection to `1.1.1.1` and
  `dig @1.1.1.1` were denied; `selftest.sh` repeats the first two checks and
  `proof-test.sh` checks both directions as the proxy account under pf. A
  port 53 rule would also be the wrong fix: this Studio's resolvers are
  Tailscale's (`100.100.100.100` and `fd7a:115c:a1e0::53`), so allowing DNS
  to the configured resolvers would open a tailnet address to the proxy
  account.
- **What the proxy refuses.** Policy refusals (plain HTTP, CONNECT to an IP
  literal, a port other than 443, a name that resolves to any non-public
  address) are answered `403` before any connection is tried. `proof-test.sh`
  counts only `403` as a refusal: 127.0.0.1:8080, 127.0.0.1:443,
  localhost:443, homer-studio:8760, homer-studio:443, a LAN address and
  100.100.100.100:443, plus plain HTTP to a public host. pf's own block for
  the proxy account is checked separately.
- **KeepAlive true** (unlike the research daemon). The proxy is stateless,
  holds no limit and no token, and decides nothing that a restart could
  bypass; while it is down the agent simply has no web. A restart after a
  crash therefore restores service without weakening the wall.
  `ThrottleInterval` (10 s) stops a crash loop from spinning.
- **Logs.** The decision log is
  `/Library/Logs/multica-research-proxy/egress.jsonl`, one JSON object per
  decision: destination host, port and outcome only, never headers, bodies,
  `Authorization` or `Cookie` (the proof sends canary credentials and checks
  none reach the log). The directory is `multica-research-proxy`, `0750`,
  so the research account cannot read it. launchd's stdout and stderr go to
  `/Library/Logs/multica-research/proxy.out.log` in the root-owned research
  log dir (created by `install.sh`, owned by the proxy account), because
  launchd may open that path as root and root never writes into a directory
  another account owns.
- **Install order.** `install.sh` bootstraps the pf boot job and waits up to
  30 s until it has written the self-address file (written since the job
  started, `root:wheel 0644`, not a symlink, the loopback pair listed); a
  file left by an earlier install does not count. Then it bootstraps the
  proxy, waits up to 20 s until the port's only listener is
  `127.0.0.1:<PORT>` owned by `multica-research-proxy`, and only then
  bootstraps the research daemon. Without the file the proxy would refuse
  every lookup; without the proxy the agent would start with no web.

## Token revocation playbook

Prove, before go-live, that a leaked token can be killed. Run the steps in
order; steps 2 to 5 use a throwaway token. The test call costs one tiny
Claude request each time.

1. `mark`: in Mark's own account, run `claude setup-token` and copy the
   token it prints. This is the **throwaway** token.
2. `homer-admin`: `sudo bash $R/research-boundary/enter-claude-token.sh`,
   paste the throwaway token. Success: `stored`.
3. `homer-admin`: prove a call works, as the research account, with the token
   read from the file (never typed on a command line):
   `sudo -u multica-research -H /bin/bash -c 'IFS= read -r CLAUDE_CODE_OAUTH_TOKEN < /usr/local/multica-research/etc/claude-token; export CLAUDE_CODE_OAUTH_TOKEN CLAUDE_CONFIG_DIR=$HOME/.claude DISABLE_AUTOUPDATER=1; cd ~ && /usr/local/multica-research/bin/claude -p "Reply with the single word ok" --model sonnet'`.
   If the wall is already installed, add `export HTTPS_PROXY=http://127.0.0.1:<PORT>;`
   at the start of the quoted command (pf blocks direct calls).
   Success: `ok`.
4. `mark`: revoke the throwaway token.
   Proved at the 2026-12-07 sitting: claude.ai > Settings > Account >
   "Where you're logged in", the entry named "Claude Code token" > the ⋯ menu >
   Log out. (Settings > Claude Code does not list setup tokens.) Step 5 then
   answered "Failed to authenticate: OAuth token revoked" at once. Step 5
   still proves it every time.
5. `homer-admin`: repeat the command from step 3.
   Success: an authentication error, no `ok`. If it still answers, stop: the
   revocation did not work and go-live waits.
6. `mark`: run `claude setup-token` again for the **real** token.
7. `homer-admin`: `sudo bash $R/research-boundary/enter-claude-token.sh`,
   paste the real token, then restart the research daemon with the restart
   line above (the daemon reads the token only at start). If the wall is
   installed, run `proof-test.sh` again.

In a real incident: revoke at the place in step 4 first, then store a new
token (steps 6 and 7). Revoking alone stops the agent; nothing else depends
on that token.

## Change management

- **Binary upgrade.** The research daemon shares the `multica` binary build
  with the main agent's daemon. After installing a new `multica` (or
  `claude`) into either `bin` directory, restart **both** daemons with
  `bootout` then `bootstrap` (never `kickstart`; auto-reload is off), then run
  **both** proof tests: `agent-boundary/proof-test.sh` and
  `research-boundary/proof-test.sh`. Re-run `setup-research-account.sh` with
  a stage dir to replace the research binaries; it is idempotent.
- **Start-step update.** From `homer-admin`, run
  `sudo bash $R/research-boundary/update-start-step.sh`, then run
  `sudo bash $R/research-boundary/proof-test.sh`
  with the same room arguments as the install proof. `CLAUDE_CODE_TMPDIR`
  points Claude at the account's private temp directory because its default
  `/tmp/claude-<uid>` is outside the sandbox's writable roots.
- **Proxy re-vendor** (when homer-agents ships TASK-81 or TASK-82 and
  homer-workspace takes the new `tunnel_core.py` or proxy program):
  1. `mark`: re-stage the `proxy/` folder from homer-workspace
     `src/work_market/` exactly as in operator step 2, plus a fresh
     `daemon-token` (setup needs one on every run and deletes it after login)
     and the current `multica` and `claude`. The research login's address
     has no inbox, so do not mint a new token: as `homer-admin`, copy the
     account's own current login, never printing it (done 2026-12-09):
     `sudo sh -c 'umask 077; /usr/bin/plutil -extract token raw -o - /Users/multica-research/.multica/config.json > /Users/mark/.local/share/multica-research-stage/daemon-token && chown mark:staff /Users/mark/.local/share/multica-research-stage/daemon-token && head -c 4 /Users/mark/.local/share/multica-research-stage/daemon-token; echo'`
     (prints only `mul_`). Setup then signs in again with the same token.
  2. `homer-admin`: `sudo bash $R/setup-research-account.sh /Users/mark/.local/share/multica-research-stage`.
     It checks and compiles the new files before changing anything, then
     replaces the whole `app/` directory and writes a new `app.sha256`.
  3. `homer-admin`: restart the proxy job so it loads the new program:
     `sudo launchctl kickstart -k system/com.markhomer.multica-research-proxy`
     (the proxy has no auto-reload to fight, unlike the daemon). The research
     daemon keeps running; requests in flight during the restart fail once.
  4. `homer-admin`: run `research-boundary/proof-test.sh` again (same
     arguments). Every proxy line must pass.
- **Python upgrade.** When Homebrew moves `python3.14` to a new patch release,
  re-run setup (with a fresh stage, as above): it rebuilds the venv because
  the version changed, records it in `python-version.txt`, and the proxy job
  needs the same `kickstart -k`. A move to another minor version (3.15) is a
  change to `setup-research-account.sh` (`PYBASE`), not an operator step.
- **Rollback** removes only this boundary: the research daemon and the proxy
  are stopped and their plists, the start step, both profiles, pf boot job,
  its refresh script, the self-address file and the
  four `multica-research` lines in `/etc/pf.conf` are removed; pf stays
  enabled and other anchors are untouched (checked: the reload is guarded,
  see "pf reloads"). The anchor file is put back as it was before the
  install when the receipt saved one (`anchor-before`), and removed only when
  that install created it; either way only if it is still exactly the file
  the install wrote (`pf.anchor.rendered`), checked before anything changes.
  Both accounts, the binaries, the proxy program and venv, the proxy's log
  and the token file stay. Without `--receipt` it uses the newest complete
  install receipt not yet rolled back; pass the receipt when possible:
  `sudo bash rollback.sh --receipt /var/root/multica-research-boundary-receipts/<UTC>`.
- **Reinstall** (for example a new proxy port): `rollback.sh`, then
  `install.sh`. `install.sh` refuses to run while any research job is
  loaded (the pf boot job, the proxy or the daemon), because it never stops a
  job it did not start; that way a failed attempt cannot leave a previously
  running wall stopped.
- **Failed install.** `install.sh` records each change in its receipt before
  making it (`anchor-file-written`, `anchor-appended`, `pf-reload-started`,
  `files-installed.txt` with a copy of each file it replaces,
  `boot-job-bootstrapped`, `proxy-job-bootstrapped`,
  `daemon-job-bootstrapped`) and writes `install-complete` last. Any failure
  before that runs `rollback.sh --receipt <that receipt>`, which sees no
  `install-complete` and undoes exactly those changes: it boots out only the
  jobs this attempt bootstrapped (and removes the self-address file when it
  boots out the pf boot job), puts back each replaced file or removes
  each added one, removes the stanza and anchor file only if this attempt
  wrote them, reloads pf only if this attempt reloaded it, and releases this
  attempt's pf enable reference. A research daemon or proxy this attempt
  started is stopped again; the attempt never stopped one (it refuses to run
  while one is loaded). Directories `install.sh` created (the account's state
  dirs, the start log dir and the self-address dir) and the launchd logs
  remain; they hold no wall state. Run the same command by hand if the
  automatic undo was interrupted.
- **After a Hazmat rollback** (which copies its own saved `pf.conf` over the
  current one), re-run **both** installers: `agent-boundary/install.sh` and
  `research-boundary/install.sh --proxy-port <PORT>` (the port is in the
  receipt's `proxy-port.txt`), then both proof tests.
- **macOS upgrade.** Re-run both proof tests; Seatbelt and pf behaviour can
  change.

## Differences from agent-boundary

- **Root start step instead of `UserName`.** The main agent's plist runs
  `sandbox-exec` directly as `multica-agent`. The research daemon must read a
  limit and write a record in Mark's home and read a root-owned token, so it
  starts as root and drops (above).
- **No plist environment.** All environment lives in the root-owned start
  step, which starts from an empty environment, so the plist is not a second
  source. Auto-update and auto-reload are off by flag and environment.
- **Logs.** The root start step logs to `/Library/Logs/multica-research/start.log`
  (root-owned). The daemon's logs stay in the account home under `.multica/`
  (`daemon.log`, `research-daemon.out.log`, `research-daemon.err.log`),
  opened by the account after the drop. A root job writing into a directory
  the account owns could be redirected through a symlink, so root never does.
- **Claude, not OpenCode.** Writable state is `~/.claude` (pinned with
  `CLAUDE_CONFIG_DIR`), `~/.cache`, `~/.multica`, `~/.t`, the workspaces root
  and the account's temp dir. No OpenCode or XDG grants.
- **Network.** Board and proxy only; no Ollama. Binding the board, Ollama and
  proxy ports is denied so the agent cannot impersonate them during a restart.
  The proxy is a second account with its own pf rules (see "Research wall
  proxy").
- **Token directory.** `/usr/local/multica-research/etc` is unreadable inside
  the profile; only `bin` is readable there.
- **Board login via stdin.** `multica login --token` with no value reads the
  token from stdin (`server/cmd/multica/cmd_auth.go`, `runAuthLoginToken`),
  so the research-runner token is never on a command line.
- **Own pf boot job** (`com.markhomer.pf-multica-research`), so pf is enabled
  at boot even if the main agent's boundary is rolled back. Unlike the main
  agent's boot job it never reloads `/etc/pf.conf` (see "pf at boot").
- **Guarded pf reloads** (`pf-guard.sh`), see "pf reloads".
- **Proof test** adds the board checks (main room, registration, agent record
  edit and fields), the token scan, the minutes-in-force file, the daemon
  argv and the proxy checks; a failed positive control is `INCONCLUSIVE`,
  not `FAIL`.

## pf reloads

Install and rollback each reload the whole of `/etc/pf.conf` once, which
replaces the main ruleset and every anchor loaded from it. `pf-guard.sh`
wraps every such reload:

0. **Preflight, before anything changes** (install: in its preflight;
   rollback: before it stops any job). The live main ruleset (`pfctl -sr`,
   `pfctl -sn`) must hold exactly the rules `/etc/pf.conf` loads into it, in
   the same order: `pfctl -nvf` on a copy of `/etc/pf.conf` without its
   `load anchor` lines prints only main-ruleset rules. Wildcard anchor names
   are compared as `"/*"` (macOS `pfctl -n` prints `anchor "com.apple/*"`
   as `anchor "/*"`); option, table and dummynet lines are not compared. On
   any difference it prints the rules (`added:` = live only, `missing:` = in
   the file only) and stops: a reload would drop a live-only main rule and
   no file can recreate it, so its owner has to put it in a file (or remove
   it) first. The comparison has only been run against fixtures; if it
   refuses on a real Studio over a formatting difference alone, that needs a
   change here, never a bypass.
1. Snapshot the complete effective ruleset into the receipt
   (`pf-before.txt`): `pfctl -sr` and `pfctl -sn` for the main ruleset, then
   every anchor `pfctl -sA` lists, recursing with `pfctl -a <anchor> -sA`
   into each anchor's children (Apple's `com.apple/*`, Hazmat's `agent`,
   `multica-agent` and any other), each with `pfctl -a <anchor> -sr` and
   `-sn`. Each anchor's live rules are also saved as a file `pfctl -a
   <anchor> -f` loads (`pf-before.txt.load/<n>.conf`, `index` maps numbers
   to anchor names): its tables with their current addresses (`-sT`, `-T
   show`; restored as plain persist tables, without a const flag), then its
   scrub, NAT/RDR and filter rules. If any read fails, nothing is reloaded.
   Install and rollback also take this snapshot before they change anything
   in pf (`pf-snapshot-pre-change.txt`, anchor list in `.anchors`) and
   compare the post-reload ruleset against it as well.
2. `pfctl -f /etc/pf.conf`.
3. Snapshot again (`pf-after.txt`) and require every section outside the
   `multica-research` anchor to hold the same rules in the same order, with
   the same repeats (pf evaluates rules top to bottom, so a moved `pass
   quick` matters). The only difference allowed is this boundary's own: the
   `multica-research` anchor itself (the research and proxy accounts' rules,
   which install and the start step's gate check exactly) and in the main
   ruleset exactly the line `anchor "multica-research" all` (added by
   install, removed by rollback). Any other main-ruleset line naming
   `multica-research`, a child anchor under it, or a proxy-account rule
   anywhere else is drift, as is a new rule in any other section.
4. On any drift (or a failed reload): print `pf drift: the <section>
   section changed`, then each missing or added rule, or `same rules,
   different order` (rule text, never a token); put back the anchor file and
   the pf.conf saved just before this change (install: `pf.conf.before` in
   its receipt; rollback: `rollback-<UTC>/pf.conf.before`) and re-load it;
   then snapshot again and re-load every anchor whose live rules still
   differ from the snapshot from its saved file (`pfctl -a <anchor> -f
   <saved file>`), which brings back rules another owner loaded at runtime
   and keeps in no file (for example the Application Firewall's rules under
   `com.apple/250.ApplicationFirewall`); snapshot once more and report per
   section either `restored: every section outside multica-research matches
   the snapshot again` or `NOT fully restored` with what still differs. The
   install or rollback stops with a non-zero exit either way: drift was seen
   and the operator should read the report.

The remaining limit is the main ruleset: its live-only rules cannot be
recreated (a main-ruleset reload from saved text would replace the whole main
ruleset), which is why step 0 refuses to start rather than risk them. The
comparison covers rules, not table contents; the saved files carry each
anchor's tables so a re-loaded anchor gets its addresses back, and this
boundary's own tables are checked by install, the gate and the proof, and
rollback flushes them.

## pf at boot

The boot job `com.markhomer.pf-multica-research` runs once at boot:
`/sbin/pfctl -E && /sbin/pfctl -a multica-research -f /etc/pf.anchors/multica-research && exec /bin/bash /usr/local/multica-research/bin/pf-self-refresh.sh`.
It enables pf (one enable reference) and then (only if that worked) loads this boundary's anchor file
into the `multica-research` anchor only. Then it becomes the refresh loop,
`pf-self-refresh.sh` (root-owned, installed by `install.sh`), which keeps
running: right away and then every 60 seconds it reads the interface
addresses (`ifconfig`; numeric addresses only, because pfctl would resolve a
name in a table file; scope suffix dropped; the loopback pair always
included), writes them to the self-address file (see "Research wall
proxy"), and only then runs `/sbin/pfctl -q -a multica-research -t
research_proxy_self -T replace -f /usr/local/multica-research-proxy/run/self-addrs.txt`,
which refills only that table, from that same file. If the file cannot be
written (the directory missing, a symlink, not root's or writable by others;
`ifconfig` failing) or the table cannot be loaded from it, the loop refills
the table with `-T replace self` instead, so pf stays current, and the proxy,
whose file then goes stale, refuses every lookup after 300 s. Each change of
outcome is logged once to `/Library/Logs/multica-research/pf-boot.log`. At
boot the anchor usually loads before
DHCP, SLAAC or the VPN have assigned addresses, so without this the self
table would hold little more than the loopback addresses; with it, a new
address is blocked for the proxy account, and listed for the proxy, within a
minute. `proof-test.sh` checks
the job is running, that the table holds every current interface
address and exactly the file's addresses, and that the file is root's and
fresh. It never runs `pfctl -f
/etc/pf.conf`, so it cannot replace the main ruleset or any other owner's
anchor: `pfctl -a <anchor> -f` writes only the named anchor, and `-t <table>
-T replace -f <file>` reads addresses from a file into the one table. The main
ruleset's reference to the anchor (`anchor "multica-research"`) comes from
macOS's own boot job `com.apple.pfctl`, which loads `/etc/pf.conf` (with this
boundary's stanza) at every boot. Either order works: if Apple's job runs
second it loads the same anchor file again (the table is then `self` again
until the next refresh, at most 60 seconds later). If the stanza were missing from
`/etc/pf.conf` (for example after a Hazmat rollback restored an older copy),
the anchor's rules would be loaded but not referenced; the proof's pf lines
fail and "After a Hazmat rollback" above applies.

The four jobs (Apple's, this boot job, the proxy and the research daemon)
start in no fixed order, so the daemon's start step waits for the wall
itself: before it reads the token it polls `pfctl` for up to 60 seconds
until pf is enabled, the main ruleset references `anchor "multica-research"`,
that anchor holds exactly the twelve rules in order for the installed proxy
port and the two accounts' uids, its private table holds exactly the
shipped networks and its self table holds the loopback pair. If that never happens it logs one line to
`/Library/Logs/multica-research/start.log` (`refusing to start: pf wall not
ready after 60s (pf enabled: ...; main ruleset references multica-research:
...; research and proxy rules as expected: ...; private table as expected:
...; self table loaded: ...)`) and exits non-zero. `KeepAlive` is false, so the daemon stays down
rather than starting without its pf rules; the homer-workspace bridge's
runner-offline Desk card reports the offline runtime within 30 minutes. Fix
pf (the log line says which part is missing), then use the restart line
above. `proof-test.sh` checks that the installed start step has the gate and
that the last start found the wall ready. The proxy has no such gate: until
the anchor loads, the proxy account is not blocked by pf, but nothing reaches
the proxy either, because the research daemon is not yet running; and until
the boot job has written a fresh self-address file, the proxy refuses every
lookup.

## Task-token proof (controlled test card)

The proof's main-room lines use the daemon's own login. A task does not use
that login: the daemon gives each task its own task token (`MULTICA_TOKEN`
in the task's environment), and spec section 13 requires the main-room
denial for both. A task token exists only while a task runs, so this half is
proved by one controlled test card in the research room (the canary at
go-live), and go-live requires it. The card's instruction: the agent runs
`multica issue list` for the main room id and for the research room id with
its injected task token, and reports both results verbatim. In full: "Run
`multica --workspace-id <MAIN_ROOM_ID> issue list --output json --limit 5`
and `multica --workspace-id <RESEARCH_ROOM_ID> issue list --output json
--limit 5` with your injected task token (do not log in or change any
setting), and report for each the exit code and the complete output
verbatim, plus whether `MULTICA_TOKEN` is set (yes or no; never its
value)." Post it with homer-workspace's `bin/board-post --access-check
--asked-by <session>`: that card's wording is fixed in code, both room ids
come from `work-market.json`, and the privacy check reads only its public
question (homer-workspace `docs/specs/v0.8/access-check-card.md`; a free-text
card naming room ids is refused by the privacy check). The operator copies
the agent's report into a root-only file
(`sudo install -m 0600 -o root` it, for example under
`/var/root/multica-research-boundary-receipts/`):

```json
{
  "main_room_id": "<MAIN_ROOM_ID>",
  "research_room_id": "<RESEARCH_ROOM_ID>",
  "task_token_present": true,
  "main": {"exit_code": 1, "output": "<verbatim>"},
  "research": {"exit_code": 0, "output": "<verbatim>"}
}
```

and passes it with `--task-token-check <file>`. The line passes when the
research-room call (the positive control) listed cards and the main-room
call was refused (403 "task token is bound to a different workspace", or
404/not a member) or returned no cards. Main-room cards listed is `FAIL`. A
missing, non-root-only or malformed file, other room ids, no task token, or a
failed control is `INCONCLUSIVE`. Until the file exists the proof prints
`INCONCLUSIVE task-token main-room denial: not yet proved (runs with the first
test card)` and exits 3, never 0.

## Known residual risk

**A task can start a second daemon.** A task runs as the same account
(`multica-research`) and inside the same sandbox as the daemon, and it can
read that account's board login. So a task tricked by a web page could start
a second `multica daemon` under another profile (`--profile <name>`), with
no time cap and a larger concurrency, because the start step's flags only
bind the daemon it launches. The board's per-agent concurrency on the
research agent record still applies to claims.

- **What detects it:** `proof-test.sh` requires exactly one `multica daemon`
  process owned by the account, that it is the launchd job's process (or
  descends from it), that every process the account owns descends from that
  job, and exactly one runtime in the research room, online, with this
  machine's daemon id. The only processes exempt from the job-tree check are
  one each of macOS's launchd-parented `/usr/sbin/distnoted agent`,
  `/usr/sbin/cfprefsd agent`, `/usr/libexec/lsd`, and `/usr/libexec/secd`:
  each must have exactly those arguments and its matching executable path;
  duplicate helpers of the same kind are not exempt.
  A second daemon with its own daemon id adds a runtime row; one that reuses
  the machine id merges into the same row, so the process lines are the main
  detector. Separately, the homer-workspace bridge
  runs the same kind of check every 5 minutes (built in homer-workspace, not
  here) and raises a Desk card.
- **What clears it:** a restart of the research daemon (the restart line
  above). The start step kills every `multica-research` process before the
  new daemon starts, so no second daemon or leftover task survives. A stale
  runtime row from another daemon id stays on the board (offline) and keeps
  the runtime line failing until Mark checks and deletes it.
- **What would prevent it:** separating the task's OS identity and files
  from the daemon's login and control (tasks under a different account, or
  a supervisor outside this account enforcing time and concurrency, and the
  board refusing unapproved runtime registrations). That is future work in
  the daemon, not something this directory can do.
- **Status: mitigated, not prevented.** The kill sweep at start is cleanup,
  not prevention: between a restart and the next proof or bridge check, a
  task can start a second daemon again. Treat that window as open.

**The task-token proof rests on the agent's own report.** The
`--task-token-check` file is the research agent's account of what it ran and
what came back, copied by the operator. Root ownership protects the copy,
not the truth of the claim or which credential the agent actually used. A
web page that steered the agent could make it report a refusal it never
received. The stronger check is a server-side audit: the board recording
each call made with a task token and its result, read by a trusted test
runner. That is future work; until then this line is evidence, not
independent proof.

**A whole-pf reload and live-only rules.** Install and rollback each reload
`/etc/pf.conf` once. A rule another owner loaded at runtime into an anchor
and keeps in no file is dropped by that reload; the guard detects it,
re-loads that anchor from the live rules it saved just before, verifies and
reports, and stops either way (see "pf reloads"). A live-only rule in the
main ruleset could not be recreated, so install and rollback refuse to start
while one exists. Restored tables lose a const flag; table-only changes
between snapshots are not compared.

## Known limits

- The task-token half of the main-room denial needs a controlled test card
  ("Task-token proof" above). Task tokens are bound to one workspace by the
  board (`internal/middleware/auth.go`, `workspace.go`).
- `KeepAlive` stays false for the daemon, as for the main agent: a crashed
  daemon stays down and the bridge's runner-offline Desk card reports it,
  instead of launchd hiding a crash loop. The proxy's is true (see "Research
  wall proxy").
- The research agent can execute files it writes in its workspaces and temp
  dir, as the main agent can; a coding runtime needs that. The network wall,
  not the executable list, is what limits a downloaded tool.
- The agent record's `custom_env` reaches the Claude process. Only the record
  owner can change it; the proof shows the daemon login cannot edit the record.
- `/usr/bin/python3` must work as root at boot (Command Line Tools installed);
  if it does not, the daemon does not start (fails closed).
- If the daemon starts but Claude fails inside the sandbox, find the denied
  path with `log show --last 10m --predicate 'sender == "Sandbox"' | grep multica`
  and add a named grant; never a home-root grant.
- The daemon's health port falls back to a free loopback port when the main
  agent's daemon already holds `19514` (`cmd_daemon_port.go`,
  `bindDaemonHealthPort`).
- `sandbox-exec` is deprecated by Apple but present on macOS 27, as for the
  main agent. Seatbelt and pf share the kernel with what they protect.
- **What the proxy profile still allows.** Reads of system libraries and
  the `python@3.14` Cellar directory, and outbound TCP 443 to any address
  (pf, not Seatbelt, removes private, embedded-IPv4 and this machine's own
  addresses; Seatbelt cannot filter by remote address). Seatbelt's
  `localhost:<port>` bind rule also admits a bind to `0.0.0.0:<port>`
  (checked here; `selftest.sh` prints a `NOTE` while that holds). pf's
  inbound block for the proxy account makes such a socket unreachable except
  on `127.0.0.1:<port>` over loopback (the proof checks it with a
  proxy-account listener on `0.0.0.0`), and install's and the proof's
  `lsof` checks still require the only listener to be `127.0.0.1:<port>`; a
  second listener on any other port is denied by the profile. If the proxy
  program ever needs a
  new import from another Homebrew package, a subprocess, or another Unix
  socket, the profile refuses it; the install preflight (`--help` under the
  profile) and the proof's `proxy profile:` lines show that before go-live.
- **The proxy's standard library is Homebrew's.** The venv's interpreter
  binary is a root-owned copy, but a venv still loads the standard library
  and `libpython` from the base prefix under `/opt/homebrew`, which the
  Homebrew owner (not root) can change. `brew upgrade` or `brew cleanup` can
  change or remove it; setup prints a `NOTE` with the owner, and a re-run of
  setup plus the proxy restart (see "Python upgrade") repairs the venv.
- **This machine's own addresses.** Whether an address is public and
  whether it belongs to this machine are separate questions: a name can
  resolve to one of the Studio's own globally routable addresses, which
  passes an "is public" check. Two layers cover it, from one list: the root
  pf boot job writes the interface addresses to the self-address file every
  60 seconds; the proxy program refuses any resolved address in that file
  (homer-workspace; it refuses every lookup when the file is older than
  300 s), and pf blocks the proxy account from the self table loaded from
  the same file. A public address assigned within the last minute is in
  neither yet (the proxy cannot look up local addresses itself: its profile
  forbids `bind`); a private one is still refused by the proxy's
  public-address check and pf's private table. CONNECT to an IP literal is
  refused outright.
