# serbox

Linux boxes for agents — on your own server.

`serbox` creates small, disposable Linux boxes on the machine it runs on, then
gives you one command to run things inside them, copy files in and out, pause
them, snapshot them and forward their ports. No account, no API key, no control
plane: the server you already have is the control plane.

It is the local counterpart of [instabox](https://instabox.sh): the same box
workflow, without the hosted service.

```bash
npx @tomasko/serbox create --name dev
npx @tomasko/serbox exec dev -- 'apt-get update && apt-get install -y ripgrep'
npx @tomasko/serbox ssh dev
npx @tomasko/serbox rm dev --yes
```

## Install

```bash
npm install -g @tomasko/serbox      # or: npx @tomasko/serbox ...
```

The npm package is a launcher. It downloads the matching static binary from
GitHub Releases on first run into `~/.cache/serbox`, verifies its SHA-256 and
execs it. Works under `--ignore-scripts`, pnpm and npx because there is no
install script.

Other ways:

```bash
# install script
curl -LsSf https://raw.githubusercontent.com/tomasky/serbox/main/install.sh | bash

# from source (MoonBit)
moon build --target native --release
./_build/native/release/build/cmd/serbox/serbox.exe version
```

Supported targets: `linux-x86_64`, `linux-aarch64`. serbox is meant to run on
the Linux server that owns the boxes; on macOS use a Linux VM.

## Requirements

- Linux with **Docker or Podman** (the CLI and a reachable daemon/engine)
- Permission to talk to it (`docker` group, root, or a rootless Podman setup)
- Nothing else — no Python, no runtime, no account

`serbox doctor` checks the runtime it selected and says what is missing.

### Docker or Podman

serbox uses Docker when it is installed. To use Podman instead, set
`SERBOX_RUNTIME=podman`; if Docker is absent, Podman is picked automatically.

```bash
SERBOX_RUNTIME=podman serbox create --name dev --template alpine
SERBOX_RUNTIME=podman serbox doctor
```

Everything uses the same CLI, including create, exec, files, snapshots, fork,
pause and the remote `serve` daemon. Two Podman differences matter:

- **Rootless Podman** keeps the box on a private network, so a host-side
  forwarder cannot reach it. Publish ports when creating the box
  (`create --publish 3000:8080`); `port publish` on a running box explains this
  instead of leaving a dead forwarder.
- **Short image names** can trigger Podman's interactive short-name prompt.
  Built-in templates are fully qualified (`docker.io/library/...`); for
  `--image`, pass a full reference such as `docker.io/library/alpine:3.20`.

Podman also works rootful with its default bridge network; that is the setup
closest to Docker.

## A box in one minute

```bash
serbox create --name dev --template node    # pull image, start container
serbox exec dev -- 'node --version'         # one command, exit code preserved
serbox ssh dev                              # interactive shell
serbox push dev ./src /data/src             # copy in
serbox pull dev /data/out.log ./out.log     # copy out
serbox suspend dev                          # pause (frees CPU, keeps disk)
serbox resume dev                           # unpause
serbox snapshot save dev --name ready       # commit the box to an image
serbox create --name dev2 --snapshot ready  # start another box from it
serbox port publish dev 3000 --host 3000    # expose a port on this server
serbox rm dev --yes
```

Boxes keep their files under `/data` (`$HOME` is `/data/home`), so `push`,
`pull` and snapshots have one predictable place to work with.

## What a box is

- a Docker container named `serbox-<box>`, labelled `serbox.managed=1`
- running `sleep infinity` so `exec` can attach any time
- created from a template image (`default` is `debian:bookworm-slim`; also
  `ubuntu`, `alpine`, `node`, `python`, `go`, `rust`, `agent`)
- described by a small JSON file in `~/.serbox/boxes/`, so `ls`, `gc` and
  `doctor` work even after a reboot

Isolation is Docker's: namespaces, cgroups and the container's own filesystem.
Boxes share the host kernel. Anyone who can run `docker` can read every box on
the machine, so serbox is for a server you already trust, not for untrusted
multi-tenant hosting.

## One CLI, many servers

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

`serbox -H prod ls` pins one command to a host without changing the default.
`serbox host ls` lists hosts with their state and the current marker:
`connected` for a live tunnel, `external` for a host registered by address,
`grant` for one imported from a grant line, `down` when the tunnel is gone.
Tunnels are started on demand and reused.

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

## A shared directory

When the point of the server is one directory and not boxes, start the daemon
with `--share`:

```bash
serbox serve --share /srv/data --ensure   # serve /srv/data, nothing else
serbox serve --print-token                # the token to hand out
```

A daemon started with `--share DIR` answers file requests for `DIR`, runs
`serbox bash` commands on the host, and refuses box commands. The client side is
`serbox share` and `serbox bash`, using the same host, tunnel and token as the
rest of the remote layer:

```bash
serbox host add files me@server --install     # or --address 127.0.0.1:7373 --token T
serbox -H files share info                    # prove the token, show the directory
serbox -H files share ls /logs
serbox -H files share cat /logs/app.log
serbox -H files share put ./app.log /logs/app.log
serbox -H files share get /logs/app.log ./app.log
serbox -H files share push ./dist /logs       # upload a tree
serbox -H files share pull /logs/2024 ./old   # download a tree
serbox -H files bash -- 'du -sh /srv/data'    # a command on the server
```

Paths are relative to the shared directory whether or not they start with `/`.
`..` is rejected, and the deepest existing part of a path is resolved with
`realpath`, so a symlink inside the share cannot be used to reach outside it.
`get` and `put` move one file; both treat an existing directory as a place to
put it (`put ./app.log /logs` lands in `/logs/app.log`). `push` and `pull` walk
directories (links are skipped, empty directories are kept), and
`push LOCAL... REMOTE` uploads several sources into one directory. Transfers in
both directions write through a temporary name and rename at the end, so a
transfer that stops halfway leaves the file that was already there instead of a
truncated one. `push` and `pull` carry a whole tree over one connection, and the
daemon drops a connection that stays quiet for 10 s before its first request, or
60 s between requests or upload frames, so a stalled peer cannot pin it. The
client gives up in the same way after 60 s without an answer, instead of waiting
on a dead tunnel forever. Put `--` before paths that start with `-`. The root
is remembered in `~/.serbox/share`, so `--restart`, `--ensure` and the detached
daemon all pick it up, and `serbox serve --no-share` turns it off again.

`serbox bash` runs as the user the daemon runs as, starting in the shared
directory. One argument is a shell line, several are an exact argv, and no
argument is an interactive shell read from stdin:

```bash
serbox -H files bash -- 'tail -n 5 app.log | sort'    # shell line
serbox -H files bash -- ls -l /srv/data               # exact argv
serbox -H files bash --cwd logs -- 'du -sh .'         # start in /srv/data/logs
serbox -H files bash --stdin -- 'tee -a notes.txt'    # forward stdin
```

`--json` collects the output instead of streaming it and answers
`{"stdout","stderr","exitCode"}`, so a script can read it without losing the
reason a command failed. There is no terminal behind `bash`, so full-screen
tools (`vim`, `top`) need `serbox ssh` into a box. The command can go anywhere
the daemon's user can, so treat the token like a login on that account.

## Commands

| command | what it does |
| --- | --- |
| `create --name N [--template T] [--env K=V] [--publish P] [--setup-file F]` | start a box |
| `ls`, `get N` | list / inspect boxes |
| `exec N -- CMD` | run a command (`--timeout`, `--stream`, `--background`, `--json`) |
| `ssh N` | interactive shell |
| `push`, `pull`, `cp`, `files N PATH` | move files, list or cat them |
| `suspend` / `resume`, `start` / `stop`, `restart` | lifecycle |
| `snapshot save/ls/rm/restore/import`, `fork N` | images and copies |
| `port publish/unpublish/ls` | forward a box port to this server |
| `secrets set/ls/rm/select/push` | keep credentials out of command lines |
| `auto-suspend N 30m`, `max-run N 2h`, `gc` | idle cleanup |
| `run -- CMD` | create, run, delete in one step (`--keep` to keep) |
| `jobs ls/logs/wait/kill` | background commands started by `exec --background` |
| `ps`, `history`, `output`, `disk`, `metrics`, `logs` | look inside |
| `templates`, `usage`, `doctor`, `completion`, `update` | host and shell help |
| `skills list/install` | install the bundled agent skills |
| `serve`, `host add/ls/use/current/rm` | run and use boxes on other servers |
| `serve --share DIR`, `share ls/cat/get/put/push/pull`, `bash -- CMD` | serve and use one directory on a server |

Global flags: `-H/--remote HOST`, `--json` (`-o json`), `--no-color`.

### Piping and exit codes

One argument is run through the box's shell, several arguments are an exact
argv with no shell:

```bash
serbox exec dev -- 'echo $HOME && ls /data'   # shell
serbox exec dev -- printf '%s\n' 'a b'        # argv
```

Exit codes follow the documented contract: `2` usage, `4` not found, `75`
retryable, `124` timeout, `130` interrupted, `141` the reader of `bash` or
`share cat` went away (`| head`), anything else is the command's own status.
The client stops reading as soon as its own output is closed, so a pipeline
does not wait for a long file or an endless command. `--json` prints `{"error":{"code","message"}}` on stdout and one human
line on stderr, so scripts can parse stdout without losing the reason.

### Agent skills

```bash
serbox skills list             # what ships in the binary
serbox skills install -y       # every skill, every agent it finds
serbox skills install --target claude,codex
serbox skills install --only serbox-snapshots -y
```

Four complete skills ship inside the binary (and in the npm package):

| Skill | Covers |
| --- | --- |
| `serbox` | create, exec, files, jobs, ports, pause, remote hosts |
| `serbox-snapshots` | save, restore, fork, import and delete snapshots |
| `serbox-move-repo` | copy a git checkout, its worktrees and uncommitted work into a box, then install dependencies |
| `serbox-basic-setup` | store tokens as secrets, copy git and editor config, verify what still needs a manual step |

Each installs as a directory with `SKILL.md` and any helper scripts
(`scripts/repo-files.mjs`, `scripts/deps.sh`, ...), so an agent has the exact
commands without network access. A skill you wrote yourself (one without the
`installed-by: serbox` marker) is never overwritten.

### Secrets

```bash
serbox secrets set GITHUB_TOKEN     # reads the value from stdin
serbox create --name dev --secrets GITHUB_TOKEN
serbox exec dev -- 'gh auth status' # value is in the environment
```

Values live in `~/.serbox/secrets.json` (mode `0600`) and are passed to the
container as environment variables. `secrets push` writes them to
`/data/.serbox/secrets.env` inside the box for tools that read a file.

## Host state

Everything lives in `~/.serbox` (override with `SERBOX_HOME`):

```
boxes/       one JSON file per box
snapshots/   snapshot metadata
jobs/        background job metadata
history/     per-box command history
ports/       published port records
secrets.json credentials (0600)
share        the directory `serve --share` exposes
```

Deleting that directory loses serbox's view of the boxes, not the containers;
`serbox doctor` and `docker ps -a --filter label=serbox.managed=1` (or
`podman ps -a --filter label=serbox.managed=1`) help recover.

## How it differs from instabox

| | `serbox` | `instabox` |
| --- | --- | --- |
| where boxes run | the server you run it on | instabox's cloud |
| account | none | sign in / API key |
| isolation | Docker/Podman on your kernel | microVM |
| snapshots | `commit` images | VM snapshots |
| port URLs | your server's host and port | public URLs |
| offline | yes (after images are pulled) | no |

Use serbox when you have a Linux box and want the workflow without the service.
Use instabox when you want someone else to run the machines.

## Development

```bash
moon test --target native          # unit tests (no docker needed)
moon build --target native --release
node --test npmjs/                 # npm launcher tests
scripts/build-linux-static.sh      # static musl binary in dist/
```

An end-to-end check that needs Docker:

```bash
SERBOX_HOME=$(mktemp -d) scripts/test-e2e.sh ./_build/native/release/build/cmd/serbox/serbox.exe
```

## Publishing

Releases are cut from a tag:

```bash
# bump the version in moon.mod, serbox.mbt and npmjs/package.json
git tag v0.2.3 && git push origin v0.2.3
```

The release workflow builds both static Linux binaries, publishes a GitHub
release with `.sha256` files, then publishes `npmjs/` to npm when the
`NPM_TOKEN` secret is set. To publish by hand:

```bash
cd npmjs && npm publish --access public
```

## License

Apache-2.0.
