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
nothing else. The proxy itself (HTTPS only, public addresses only) is
installed by a separate step and is not part of this directory.

## Files

| File | Purpose |
| --- | --- |
| `../setup-research-account.sh` | One-time account setup: hidden user and group `multica-research` (not staff, not admin, not in the ssh access group), home `0700`, root-owned `multica` and `claude` binaries in `/usr/local/multica-research/bin/`, the root-owned token directory, Claude settings with auto-update off, and the daemon's board login (the `research-runner` token, read from stdin). |
| `enter-claude-token.sh` | Hidden prompt for the Claude token; writes `/usr/local/multica-research/etc/claude-token` atomically, `root:multica-research 0440`, directory `0750`. Prints only `stored` and the mode and owner. |
| `start-research-daemon.sh` | What the LaunchDaemon runs, as root: reads the minutes per job, records the minutes in force, reads the token into the environment, drops to `multica-research`, applies the profile and execs the daemon. Installed root-owned with the proxy port and temp dir filled in. |
| `multica-research.sb` | Default-deny Seatbelt profile: system reads, named writable dirs, outbound only to 8080 and the proxy port, explicit denies on other homes, `/Users/mark`, Keychains and the token directory. |
| `pf.anchor` | Two rules for user `multica-research`: pass TCP to 127.0.0.1 ports 8080 and the proxy port, then block all other TCP and UDP. |
| `com.markhomer.multica-research-daemon.plist` | Runs the start step at load; `KeepAlive` false. |
| `install.sh` | Receipts, renders placeholders, installs the anchor and its own `pf.conf` stanza, verifies the rules (and that the `multica-agent` anchor is unchanged), installs the profile, start step, plist and a pf boot job, then bootout/bootstrap and confirm. `--dry-run` parse-checks pf. |
| `rollback.sh` | Stops the research daemon and removes only this boundary's files and its pf stanza. |
| `proof-test.sh` | PASS / FAIL / INCONCLUSIVE for every boundary item in spec section 13. |
| `selftest.sh` | Offline checks, no root: syntax, plist lint, the profile under `sandbox-exec`, rule shapes, token hygiene, placeholders, and the start step's limits reader and in-force writer against fixtures. |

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
   start step, the profile, `/usr/bin/python3` and `/usr/bin/sandbox-exec`
   are root-owned and not group- or world-writable. The plist lives in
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
5. **Irreversible drop.** A short `python3 -I` helper (isolated mode: no user
   site, no environment-controlled imports, no current directory on the path)
   calls `setgroups([gid])` (dropping wheel and every other root group),
   `setgid(gid)`, `setuid(uid)`. As root, `setuid` sets the real, effective
   and saved IDs, so there is no way back; the helper then proves it by
   calling `setuid(0)` and aborting if that succeeds, and checks all four IDs.
   Only after the drop does it switch `HOME`, `TMPDIR`, `USER`, open the
   daemon's stdout/stderr logs (as the account, `O_NOFOLLOW`), `chdir` to
   HOME and exec `sandbox-exec`.
6. **Limits cannot be overridden from inside.** The daemon gets its limits as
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
`proof-test.sh` scans `ps` and every log, receipt, the plist and the start
step for it. The agent itself can read the token from its own environment;
that is the accepted HIGH finding in spec section 7.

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

`R` below is `deploy/grandin` in Mark's main checkout, for example
`/Users/mark/git-projects/multica-fork/deploy/grandin`. Lines marked
`homer-admin` run after `su - homer-admin`; only those use `sudo`. `<PORT>`
is the research proxy's port, chosen once and reused on every install.

Before starting: the research room exists, the `research-runner` board user
is a plain member of it only, its personal token is made, and the research
agent record is created and owned by Mark (Sonnet, medium, 2 at once).

1. `mark`: `bash $R/research-boundary/selftest.sh`.
   Success: `selftest: all checks passed`.
2. `mark`: stage the files.
   `mkdir -m 700 -p ~/.local/share/multica-research-stage`, copy the pinned
   `multica` build and the `claude` binary into it (for the native installer,
   `cp "$(realpath "$(command -v claude)")" ~/.local/share/multica-research-stage/claude`),
   then store the research-runner token without echo:
   `read -rs T && printf '%s\n' "$T" > ~/.local/share/multica-research-stage/daemon-token && unset T && chmod 600 ~/.local/share/multica-research-stage/*`.
   Success: `ls -l` shows `multica`, `claude`, `daemon-token`.
3. `homer-admin`: `sudo bash $R/setup-research-account.sh /Users/mark/.local/share/multica-research-stage`.
   Success: every proof line says `DENIED`, `ABSENT` or `OK`, then `done.`;
   `daemon-token` is gone from the stage dir.
4. `homer-admin`: run the **token revocation playbook** below, ending with the
   real token stored. Success: `stored` and
   `/usr/local/multica-research/etc/claude-token -r--r----- root:multica-research`.
5. `mark`: `bash $R/research-boundary/install.sh --dry-run --proxy-port <PORT>`.
   Success: `pf self-test: PASS` and a list of `+` lines; nothing changes.
6. `homer-admin`: `sudo bash $R/research-boundary/install.sh --proxy-port <PORT>`.
   Success: four rendered pf rules naming the account's UID, then
   `receipt: /var/root/multica-research-boundary-receipts/<UTC>`.
7. `homer-admin`: `sudo bash $R/research-boundary/proof-test.sh --main-room <MAIN_ROOM_ID> --research-room <RESEARCH_ROOM_ID>`
   (add `--agent-id <ID>` if the research room has more than one agent, and
   `--lan-target <IP:PORT>` for a LAN device that answers on that port).
   (`--postgres-port 54322` if the board's database listens there, as the
   main agent's proof assumes).
   Success before the proxy is installed: exit code 3, every line `PASS`
   except three `INCONCLUSIVE` proxy lines. After the proxy step: exit code 0,
   `all proof checks passed`. Any `FAIL` stops go-live. Any other
   `INCONCLUSIVE ... positive control failed` means that target is not
   listening on this Studio (for example the Desk only on its tailnet
   address), so the denial could not be shown; ask a session before
   accepting it.
8. `mark`: `cat ~/.local/state/multica-ops/research-minutes-in-force.json`.
   Success: `{"minutes": 40, "read_at": "..."}` (or the saved value).

To apply a changed time limit (spec 6a, the one restart line), as
`homer-admin`:
`sudo launchctl bootout system/com.markhomer.multica-research-daemon && sudo launchctl bootstrap system /Library/LaunchDaemons/com.markhomer.multica-research-daemon.plist`.
The board and the main agent keep running.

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
   Anthropic does not document where a `claude setup-token` token is revoked (checked 2026-12-06;
   the official page only says the command makes a one-year token). The reported place is
   claude.ai > Settings > Claude Code > authorization tokens; revoke the throwaway token there.
   Reports say revocation may not always take effect at once, which is why step 5 must prove it.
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
- **Rollback** removes only this boundary: the research daemon is stopped and
  its plist, start step, profile, anchor file, pf boot job and the four
  `multica-research` lines in `/etc/pf.conf` are removed; pf stays enabled and
  other anchors are untouched. The account, its binaries and the token file
  stay. Pass the original receipt when possible:
  `sudo bash rollback.sh --receipt /var/root/multica-research-boundary-receipts/<UTC>`.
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
- **Token directory.** `/usr/local/multica-research/etc` is unreadable inside
  the profile; only `bin` is readable there.
- **Board login via stdin.** `multica login --token` with no value reads the
  token from stdin (`server/cmd/multica/cmd_auth.go`, `runAuthLoginToken`),
  so the research-runner token is never on a command line.
- **Own pf boot job** (`com.markhomer.pf-multica-research`), so pf is enabled
  at boot even if the main agent's boundary is rolled back.
- **Proof test** adds the board checks (main room, registration, agent record
  edit and fields), the token scan, the minutes-in-force file, and the daemon
  argv; a failed positive control is `INCONCLUSIVE`, not `FAIL`.

## Known limits

- The proof cannot use a task token (one exists only while a task runs). Task
  tokens are bound to one workspace by the board (`internal/middleware/auth.go`,
  `workspace.go`); the canary card at acceptance exercises that path.
- `KeepAlive` stays false, as for the main agent: a crashed daemon stays down
  and the bridge's runner-offline Desk card reports it, instead of launchd
  hiding a crash loop.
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
