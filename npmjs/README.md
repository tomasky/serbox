# serbox

**Linux boxes for agents — on your own server.**
No account, no API key, no control plane. `serbox` creates small disposable
Linux boxes on the machine it runs on and gives you `create`, `exec`, `ssh`,
`push`/`pull`, suspend, snapshots, forks, port forwarding, secrets and agent
skills around them.

It is the local counterpart of [instabox](https://instabox.sh): the same box
workflow, without the hosted service.

```bash
npx @tomasko/serbox create --name dev
npx @tomasko/serbox exec dev -- 'uname -a'
npx @tomasko/serbox ssh dev
npx @tomasko/serbox rm dev --yes
```

## Install

```bash
npm install -g @tomasko/serbox
serbox version
```

Or use it without installing:

```bash
npx @tomasko/serbox@latest ls
```

This npm package is a small launcher. On first run it downloads the matching
**statically linked** `serbox` binary for this machine
(`linux-x86_64` or `linux-aarch64`) from GitHub Releases into
`~/.cache/serbox`, verifies the published SHA-256, and runs it. The cached
binary is reused afterwards, so later runs start instantly and work offline.

There is **no install script**. That means the package works under
`npm ci --ignore-scripts`, pnpm, Yarn PnP and `npx`, all of which may block
dependency lifecycle scripts. Downloads happen at run time instead.

Requirements:

- Linux (`x64` or `arm64`); the npm package declares both
- A reachable **Docker or Podman** engine (CLI plus daemon/socket)
- Permission to talk to it — membership in the `docker` group, root, or a
  rootless Podman setup

Nothing else: no Python, no Node runtime inside the boxes, no hosted account.

`serbox doctor` checks the runtime it selected and prints what is missing.

## Quick start

```bash
# a Debian box named dev (also: ubuntu, alpine, node, python, go, rust, agent)
serbox create --name dev

# run a command; the exit code is the command's exit code
serbox exec dev -- 'apt-get update && apt-get install -y ripgrep'

# interactive shell
serbox ssh dev

# files in and out; boxes keep their files under /data
serbox push dev ./src /data/src
serbox pull dev /data/out.log ./out.log

# pause without losing the filesystem
serbox suspend dev
serbox resume dev

# save the whole box as an image and start another one from it
serbox snapshot save dev --name ready
serbox create --name dev2 --snapshot ready

# expose a service running inside the box on this server
serbox port publish dev 3000 --host 3000

# clean up
serbox rm dev --yes
```

`$HOME` inside a box is `/data/home`, and `/data` is the one predictable place
for files, pushes, pulls and snapshots.

## What a box is

- a Docker/Podman container named `serbox-<box>` with the label
  `serbox.managed=1`
- running `sleep infinity`, so commands can attach at any time
- created from a template image (`default` is `debian:bookworm-slim`; also
  `ubuntu`, `alpine`, `node`, `python`, `go`, `rust`, `agent`), a snapshot, or
  any image you name
- described by a small JSON file in `~/.serbox/boxes/`, so `ls`, `gc` and
  `doctor` still work after a reboot

Isolation is the container runtime's: namespaces, cgroups and the container's
own filesystem. Boxes share the host kernel. Anyone who can run `docker` /
`podman` can read every box on the machine, so serbox is for a server you
already trust, not for untrusted multi-tenant hosting. For a stronger boundary,
run serbox itself inside a VM.

## Docker or Podman

Docker is used when it is installed. Set `SERBOX_RUNTIME=podman` to choose
Podman explicitly; Podman is picked automatically when Docker is absent.

```bash
SERBOX_RUNTIME=podman serbox doctor
SERBOX_RUNTIME=podman serbox create --name dev --template alpine
```

Two Podman differences matter:

- **Rootless Podman** keeps boxes on a private network. A host-side forwarder
  cannot reach them, so publish ports at create time:
  `serbox create --name dev --publish 3000:8080`. `serbox port publish` on a
  running rootless box explains this instead of leaving a dead forwarder.
- **Short image names** can trigger Podman's interactive short-name prompt.
  Built-in templates use full references (`docker.io/library/...`). For
  `--image`, pass a full reference such as `docker.io/library/alpine:3.20`.

Rootful Podman with its default bridge network behaves closest to Docker.

## Commands

| command | what it does |
| --- | --- |
| `create --name N [--template T \| --snapshot S \| --image I]` | start a box; flags: `--env K=V`, `--env-file F`, `--publish PORT[:HOST]`, `--meta K=V`, `--secrets NAMES\|all`, `--auto-suspend D`, `--delete-after D`, `--setup-file F`, `--no-wait` |
| `ls [--meta K=V]`, `get N` | list / inspect boxes |
| `exec N [--cwd DIR] [--env K=V] [--timeout SECS] [--stdin] [--stream] [--background] -- CMD` | run a command |
| `ssh N [-- CMD]` | interactive shell, or a command through the box's login shell |
| `push N LOCAL [REMOTE] [-p]` | copy a file or tree into a box; `-p` creates parent directories |
| `pull N REMOTE [LOCAL]` | copy a file or tree out |
| `cp [-r] SRC DST` | `BOX:/path` on either side; local↔box only |
| `files N [PATH]` | list a directory or print a text file |
| `suspend N` / `resume N` | pause / unpause a box (filesystem kept) |
| `start N` / `stop N` / `restart N` | boot / shut down / restart |
| `rename OLD NEW` | rename a box and its state |
| `auto-suspend N D`, `max-run N D` | idle and runtime limits (`0` disables) |
| `resize N --cpus C --memory M [--restart]` | change container limits |
| `snapshot save N [--name S] [--description D]` | commit a box to an image |
| `snapshot ls`, `snapshot rm S [--yes]` | list / delete snapshots |
| `snapshot import IMAGE --name S` | record an existing image as a snapshot |
| `snapshot restore N [--snapshot S] [--yes]` | replace a box's container from a snapshot |
| `fork N [--name M] [--count K]` | copy a box, files included |
| `port publish N PORT [--host PORT] [--private]` | forward a box port on this server |
| `port ls [N]`, `port unpublish N PORT` | list / remove forwarders |
| `secrets set NAME`, `secrets ls`, `secrets rm NAME` | local credential store |
| `secrets select N NAMES`, `secrets show N`, `secrets push N` | choose and deliver secrets |
| `run [--template T] [--keep] [--push DIR] -- CMD` | create, run, delete in one step |
| `jobs ls\|logs\|wait\|kill N [JOB]` | background commands from `exec --background` |
| `ps N`, `history N`, `output N`, `disk N`, `metrics N`, `logs N` | look inside a box |
| `templates`, `usage`, `gc [--dry-run]` | host information and idle cleanup |
| `doctor`, `completion bash\|zsh\|fish`, `update` | host and shell help |
| `skills list`, `skills install` | install bundled agent skills |
| `serve [--advertise HOST]`, `host add\|ls\|use\|current\|rm` | run and use boxes on another server |
| `host add NAME --grant serbox://HOST:PORT#TOKEN` | join a daemon with no ssh and no tunnel |
| `serve --share DIR`, `share ls\|cat\|get\|put\|push\|pull`, `bash -- CMD` | serve and use one directory on a server |
| `version`, `help [COMMAND]` | version and help |

Global flags: `-H/--remote HOST`, `--json` (`-o json`), `--no-color`.

### exec semantics

One command argument is run through the box's login shell; several arguments
are an exact argv with no shell:

```bash
serbox exec dev -- 'echo $HOME && ls /data'   # shell (pipes work)
serbox exec dev -- printf '%s\n' 'a b'        # exact argv
```

The default timeout is 60 seconds; `--timeout` accepts `30`, `2m`, `1h` and is
capped at 600 seconds. A timed-out command exits `124`. `exec --background`
prints a job id (`j...`), which `jobs` can wait on or kill.

### JSON and exit codes

`--json` is available on every command. Results go to **stdout** as one JSON
document; human progress lines and errors also go to stderr, so stdout stays
parseable. Errors look like:

```json
{"error":{"code":"not_found","message":"no such box 'dev'"}}
```

`code` is symbolic (`usage`, `not_found`, `retryable`, `timeout`,
`interrupted`, `error`) and matches the process exit code below.

Exit codes:

| code | meaning |
| --- | --- |
| `0` | success |
| `2` | usage error (bad flag, bad name, missing argument) |
| `4` | not found (box, snapshot, host, job, path) |
| `75` | retryable: image pull or container start failed |
| `124` | command timed out |
| `130` | interrupted (Ctrl-C) |
| `141` | the reader went away (`bash` or `share cat` piped into `head`) |
| other | the command's own exit status |

## Agent skills

Four complete agent skills ship **inside the binary** and in this npm package
under `skills/`:

| skill | covers |
| --- | --- |
| `serbox` | create, exec, files, jobs, ports, pause, remote hosts |
| `serbox-snapshots` | save, restore, fork, import and delete snapshots |
| `serbox-move-repo` | copy a git checkout, worktrees and uncommitted work into a box, then install dependencies |
| `serbox-basic-setup` | store tokens as secrets, copy git/editor config, check manual steps |

```bash
serbox skills list
serbox skills install -y                  # every skill, for every agent found
serbox skills install --target claude,codex
serbox skills install --only serbox-snapshots -y
serbox skills install --claude --codex --cursor --opencode --antigravity
```

Targets are installed where each agent looks for skills:

| agent | directory |
| --- | --- |
| Claude Code | `~/.claude/skills` |
| Codex, Cursor, OpenCode | `~/.agents/skills` |
| Antigravity | `~/.gemini/config/skills` |

Each skill is a directory with a `SKILL.md` and any helper scripts
(`scripts/repo-files.mjs`, `scripts/deps.sh`, ...). A `SKILL.md` you wrote
yourself (one without the `installed-by: serbox` marker) is never overwritten.

## Secrets

```bash
serbox secrets set GITHUB_TOKEN      # reads one line from stdin
serbox create --name dev --secrets GITHUB_TOKEN
serbox exec dev -- 'gh auth status'  # value is already in the environment
```

Values live in `~/.serbox/secrets.json` with mode `0600` and are passed to new
boxes as environment variables. `secrets push dev` writes the selected values
to `/data/.serbox/secrets.env` inside a running box for tools that read a file.
`secrets ls` and `secrets show` never print a value.

## Boxes on another server

A box lives on one Linux host, but you do not have to sit on that host. One
small authenticated daemon on the server (`serbox serve`) is enough: `create`,
`exec`, snapshots, jobs and ports then work from any machine, including one with
no Docker installed.

There are three ways to reach that daemon. They differ in exactly two respects:
whether the server accepts an inbound connection on the daemon port, and whether
a client needs ssh at all.

| Path | Inbound port | ssh on clients | Use it when |
| --- | --- | --- | --- |
| ssh tunnel, `host add me@host` | none, only ssh/22 | yes | one or two clients, and you already ssh in |
| grant, `host add --grant ...` | the daemon port | no | several clients share one server over a private network |
| relay, ngrok / frp / Tailscale | none, the daemon dials out | no | several clients, no port to open, no ssh to hand out |

"No inbound port, no ssh, many clients" is not available without the third row:
that combination needs a relay. Pick the row that matches what you can open.

### Path A: ssh tunnel

On the server, once:

```bash
serbox serve --ensure            # start on 127.0.0.1:7373, prints the token
serbox serve --print-token       # show the token later
```

On your laptop:

```bash
# checks/installs serbox on the server, starts the daemon, opens a local
# tunnel and stores that host's token
serbox host add prod me@prod.example.com

serbox host use prod             # make it the default
serbox create --name dev --template node
serbox exec dev -- 'node --version'
serbox ssh dev                   # ssh -t through the server
serbox host use local            # back to this machine
```

The tunnel is `ssh -N -L 127.0.0.1:<local>:127.0.0.1:7373 me@prod`: the client
listens on its own loopback and every byte rides the ssh session that is already
open. Nothing on the server has to be opened beyond 22, and the daemon keeps
listening on `127.0.0.1` only — the forwarding hop happens inside the server,
from its own loopback to its own loopback.

`serbox -H prod ls` pins one command to a host without changing the default;
`serbox host ls` lists hosts with their state and current marker (`connected`
for a live tunnel, `grant` for a direct daemon, `down` otherwise); `serbox host
rm prod` forgets one. Tunnels are started on demand and reused.

A host added by ssh needs `ssh` and either `serbox` in the server's `PATH` or
`--install` (which runs `install.sh`). Note that non-interactive ssh does not
read `~/.bashrc`, so an install into `~/.local/bin` is found by looking there
explicitly, not by trusting `command -v`. A daemon that is reachable some other
way — a tunnel you made yourself, a VPN — can be registered by address:

```bash
serbox host add prod --address 127.0.0.1:7373 --token TOKEN
```

### Path B: grants, no ssh on the client

The server prints one line and any number of clients import it. No install on
the server's behalf, no tunnel, no per-client key, no `PATH` probe.

```bash
# on the server: which address should clients dial?
serbox serve --ensure --bind 0.0.0.0 --advertise 10.0.0.5
# serving on 0.0.0.0:7373
# grant: serbox://10.0.0.5:7373#<token>
#   on the client: serbox host add NAME --grant '<that line>'

# on every client
serbox host add prod --grant 'serbox://10.0.0.5:7373#<token>'
serbox -H prod ls
```

`--advertise HOST` is remembered in `~/.serbox/serve-advertise` (`--no-advertise`
clears it), and the advertised address must be one clients can reach, which
usually means `--bind` listening on it too. `serve --json` always carries
`advertise` and `grant` fields, so provisioning can read the grant instead of
scraping the human output. Importing verifies the credential immediately: a
wrong token fails at `host add` with the address it tried.

Bootstrapping is still privileged — somebody has to install serbox, start the
daemon and hand out that line — but it happens once on the server instead of on
every client, and it can come from cloud-init or a systemd unit if no ssh access
should exist at all.

A grant is a bearer credential over **plaintext** TCP: anyone who can reach the
port and holds the string can run commands. Publish the daemon port only on a
private network (WireGuard, Tailscale, a private vSwitch) or behind a TLS
terminator, **never on the open internet**, and if you do open it, restrict the
firewall to the client addresses. `serbox host rm NAME` forgets a client
locally; `serbox serve --rotate-token` invalidates every grant at once, after
which clients import a fresh line.

### Path C: a relay, no port and no ssh

When the server cannot accept inbound connections at all, let the daemon dial
out. serbox speaks plain newline-delimited JSON over TCP, so any TCP tunnel
works and serbox needs no special mode:

```bash
# server: publish 127.0.0.1:7373 through a relay
ngrok tcp 7373                    # prints tcp://0.tcp.ngrok.io:12345
# or frpc: type="tcp", local_port=7373, remote_port=7373
# or Tailscale, the closest thing to a private relay:
serbox serve --ensure --bind 0.0.0.0 --advertise "$(tailscale ip -4)"

# client: whatever address the relay handed out
serbox host add prod --grant 'serbox://0.tcp.ngrok.io:12345#<token>'
```

Both ends only make outbound connections, so no firewall rule is needed and no
ssh key is handed out. The price is a hop in the middle: a third-party relay
sees the plaintext stream, tokens included, unless the tunnel is itself
encrypted — which is why Tailscale or WireGuard beats a generic tunnel. A
Cloudflare Tunnel works the same way, except that `cloudflared access tcp` runs
a local proxy on the client, so it registers as `--address 127.0.0.1:PORT
--token TOKEN` instead of a grant.

### Credentials, revocation and scope

Each host keeps its own token in `~/.serbox/hosts.json` (mode 0600), so servers
never share credentials and switching is just `host use`. Rotate a server's
token with `serbox serve --rotate-token`; ssh-added clients re-authorize with
`serbox host add NAME ... --force`, grant clients with the fresh line.

A token is not a weaker credential than an ssh key. On a box daemon it can run
any serbox command — the daemon only ever executes its own binary, but `exec`
still runs anything inside a box — and on a `--share DIR` daemon `serbox bash`
runs host commands as the daemon's user. What a token buys is scope and
revocation, one line per client and one command to invalidate them all, not less
power. Treat it like a login on that server: keep `hosts.json` at 0600, never
paste a grant into a repository or a CI log.

`exec`, `ls`, `create`, snapshots, jobs, ports and the rest are served by the
daemon; exit codes and `--json` come back unchanged. The box `push` and `pull`
also touch your local disk, so they need a host added by ssh — not `--grant` or
`--address` (`share push` and `share pull` have no such requirement, they move
files on the server).

For one directory instead of boxes, start the daemon with `--share DIR`. It then
answers file requests for that directory, runs `serbox bash` commands, and
refuses box commands:

```bash
serbox serve --share /srv/data --ensure
serbox host add files me@server --install
serbox -H files share ls /logs
serbox -H files share put ./app.log /logs/app.log
serbox -H files share get /logs/app.log ./app.log
serbox -H files share push ./dist /logs      # upload a tree
serbox -H files share pull /logs/2024 ./old  # download a tree
serbox -H files bash -- 'du -sh /srv/data'   # a command on the server
```

Paths are relative to the shared directory, `..` and symlinks cannot leave it,
and `get`/`put` copy one file (`put ./app.log /logs` into an existing directory
lands in `/logs/app.log`) while `push`/`pull` walk directories over a single
connection (links are skipped, and a daemon drops connections that go quiet for
10 s before the first request or 60 s in the middle of a transfer; the client
gives up after 60 s without an answer too). `bash` runs as the daemon's user,
starting in the shared directory: one argument is a shell line, several are an
exact argv, none is a shell read from stdin.

Security: the daemon speaks newline-delimited JSON over plain TCP on loopback by
default and authenticates every request with a 32-hex-character token. Reach it
through ssh, a private network, or a TLS terminator; **never expose the port to
the internet**. Anyone with the token can run commands in your boxes, except on
a daemon started with `--share DIR`: file access stays inside that directory,
but `serbox bash` still runs as the daemon's user.

## State and environment

Everything lives in `~/.serbox` (override with `SERBOX_HOME`):

```
boxes/         one JSON record per box
snapshots/     snapshot metadata
jobs/          background job metadata
history/       per-box command history
ports/         published port records
secrets.json   credentials (0600)
hosts.json     remote hosts and tokens (0600)
serve-token    daemon token (0600)
```

Deleting that directory loses serbox's view of the boxes, not the containers.
`serbox doctor` and `docker ps -a --filter label=serbox.managed=1` (or the
Podman equivalent) help recover.

### npm launcher overrides

| variable | effect |
| --- | --- |
| `SERBOX_VERSION` | release to download (default: this package's version) |
| `SERBOX_BINARY` | run this binary and never download |
| `SERBOX_CACHE_DIR` | where the binary is cached (default: `~/.cache/serbox`) |
| `SERBOX_DOWNLOAD_BASE` | full base URL (mirror), overrides repo/version |
| `SERBOX_REPO` | `owner/repo` to download from |
| `SERBOX_FORCE_DOWNLOAD` | re-download even when a cached binary exists |
| `SERBOX_SKIP_DOWNLOAD` | never download; fail if the binary is missing |
| `SERBOX_NO_VERIFY` | skip SHA-256 verification |

### Runtime overrides

| variable | effect |
| --- | --- |
| `SERBOX_RUNTIME` | `docker` or `podman` |
| `SERBOX_HOME` | state directory (default: `~/.serbox`) |

## Troubleshooting

**`the container runtime is not reachable`**
Run `serbox doctor`. For Docker: `docker info` must work without sudo; add the
user to the `docker` group and log in again. For rootless Podman: check
`podman info` and its rootless prerequisites.

**`could not pull image ...`**
Boxes use the server's network, not yours. Check DNS/proxy settings and disk
space, or pass a full image reference with `--image`.

**`port is already in use`**
`serbox port ls` shows what serbox forwards; `ss -ltnp` shows the rest.
`port publish` uses `--host PORT` to pick a different host port.

**A box is stuck or its container disappeared**
`serbox rm NAME --yes` removes the record even when the container is gone.
`serbox gc --dry-run` shows what idle cleanup would do; `serbox gc` is safe to
run from cron.

**Updating**
`npm install -g @tomasko/serbox@latest`. The launcher caches by version, so a
new package version downloads the matching binary. `serbox update` prints the
npm command; serbox does not rewrite its own binary.

**Uninstalling**
`npm uninstall -g @tomasko/serbox`, then remove `~/.cache/serbox` and, if you
want to forget every box, `~/.serbox` (containers are removed with
`serbox rm NAME --yes`).

## Links

- Source and full documentation: <https://github.com/tomasky/serbox>
- Issues: <https://github.com/tomasky/serbox/issues>
- Install script:
  `curl -LsSf https://raw.githubusercontent.com/tomasky/serbox/main/install.sh | bash`

License: **Apache-2.0**.
