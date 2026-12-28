# Disposable Remote Container

Run a throwaway container of any Linux distribution on a remote machine, from your own, over SSH. **About a megabyte, no third-party dependencies** — against some forty for the Docker CLI it saves you from installing.

Not a Docker CLI, not a Python runtime, not a container tool of any kind: an `ssh` client is the only thing it needs on your machine, and it is already there. Nothing is installed on the remote host either, and the binary links nothing but the system C library.

What you get is a command channel into that container with **no shell in the way**: arguments are passed as an argument vector, stdout and stderr stay apart, exit codes come back intact. That makes it usable by scripts and AI agents, not only by humans.

```console
$ drc --host myhost up alpine
drc-alpine (docker.io/library/alpine) ready on myhost

$ drc x cat /etc/alpine-release
3.24.1

$ drc sh 'apk add --quiet curl && curl -sI example.com | head -1'
HTTP/1.1 200 OK

$ drc cp ./build.sh :/tmp/
./build.sh -> drc-alpine:/tmp/

$ drc x sh /tmp/build.sh; echo $?
```

## Why it exists

`ssh host podman exec …` looks equivalent and is not. SSH flattens its arguments into a **remote shell**, which then splits on `;`, expands `$VAR` and globs. Part of your command runs on the host instead of in the container, and the exit code you read is the remote shell's:

```console
$ ssh myhost podman exec ctr sh -c 'echo OUT; echo ERR >&2; exit 42'
ERR          # printed by the host's shell, not by the container
$ echo $?
42           # the host's shell exit code, not the command's
```

drc talks to the engine's HTTP API instead, where the argument vector is a list rather than a string. Nothing is ever parsed by a shell.

Other tools solve parts of this — the Docker CLI over `ssh://`, `podman --remote`, Distrobox, DevPod, Incus. [docs/alternatives.md](docs/alternatives.md) compares them honestly, including where this one loses.

## Install

Download the binary for your platform from the [releases page](https://github.com/davlgd/drc/releases), check it against the published `.sha256`, make it executable and put it on your `PATH`.

Or build it from a checkout — V 0.5.3 or later, no dependencies to fetch:

```bash
v -prod . -o drc
```

## Requirements

On **your machine**: an `ssh` client. That is the whole list.

On the **remote host**: SSH access and a container engine socket. Podman and Docker both work; `doctor` finds whichever is there and tells you what is missing when it is not:

```console
$ drc doctor
checking myhost

  ok    ssh client available
  ok    ssh reaches the host
  ok    engine reachable through /run/user/1000/podman/podman.sock
  ok    engine answers

Podman 5.4.2, ready.
```

Host names go through your `~/.ssh/config`, so aliases, keys, jump hosts and agents all work as usual.

## Using it

```bash
drc --host myhost up debian     # once per session
drc x apt-get update            # then just work
drc sh 'apt-get install -y jq && jq --version'
drc cp ./data.json :/tmp/
drc cp :/tmp/result.json ./
drc rm                          # done
```

| Command | What it does |
| --- | --- |
| `up <distro> [name]` | create or restart a container, which becomes the session one |
| `x <command>...` | run a command in it, arguments passed verbatim |
| `sh '<line>'` | run one quoted shell line in it (pipes, redirections) |
| `cp <src> <dst>` | copy a file or directory; `:` marks the container side |
| `enter` | open an interactive shell |
| `ls` | list the containers drc manages; `--json` for scripts |
| `status` | show the tunnel, the session container, the selected one, and the ports each container publishes; `--json` for scripts, with only the session and selected containers |
| `rm [name]` | remove a container and its anonymous volumes (by default the selected one, or else the session one) |
| `down` | close the SSH tunnels to the host, keeping containers |
| `doctor` | check the host and explain what to fix |
| `help`, `version` | print the help text, or the version |

Short distribution names are expanded for you: `alpine`, `debian`, `ubuntu`, `fedora`, `rockylinux` and any other Docker Hub official image work by name. `arch`, `leap` and `tumbleweed` are spelled out to their real image names, and a full reference such as `ghcr.io/owner/image:tag` is taken as given.

`up` names the container after the image's last segment, prefixed with `drc-`, unless you [selected one](#choosing-the-container). Pass `[name]` when you want several containers from the same image. Reusing a name with a different image is refused rather than silently handing you the old container.

### Choosing the host

In order of precedence: `--host <ssh-host>` (also `-H`, or `--host=<host>`) for one invocation, `DRC_HOST` for one shell, or the remembered host: the one of the last `up`, unless that one had a [selected container](#choosing-the-container) and a host was already remembered. An empty `DRC_HOST` counts as unset, whereas an empty `--host` is refused.

The flag comes before the operands, and may sit either side of the verb. The two exceptions are `x` (also spelled `exec`) and `sh`: they forward every argument to the container, `--host` included, so there it has to come before the verb.

### Choosing the container

Commands go to the session container, which is the one of the last `up` that did not select another. Every shell, script and agent that uses the same host shares that session, so an `up` in one of them moves it for all. `up` says so on stderr when it does: `drc: session moved from drc-alpine to drc-debian`.

To work in another container, or to be sure that nobody changes yours, select it with `--container <name>` for one invocation, or with `DRC_CONTAINER` for one shell:

```bash
drc --container gnu up debian           # creates drc-gnu, the session stays where it is
drc --container gnu x cat /etc/os-release

export DRC_CONTAINER=gnu                # or once for the whole shell
drc x cat /etc/os-release
drc rm                                  # removes drc-gnu
```

- The flag wins over the variable, which wins over the session. An empty `DRC_CONTAINER` counts as unset, whereas an empty `--container` is refused.
- `--container` goes where `--host` goes: before the operands, and before the verb with `x` and `sh`.
- With a selected container, `up` changes nothing the others rely on: neither the session, nor the remembered host unless there is none.
- `down` and `doctor` act on the whole host. They refuse `--container`, and a valid `DRC_CONTAINER` has no effect on them. An invalid one is refused, as with every other command.
- `up` and `rm` still take a name as an operand. It wins over `DRC_CONTAINER`, and is refused if it contradicts `--container`.

## Testing a web server in the container

`up --publish` exposes a container port and forwards it to the same number on your machine, so a server running in the container answers on your `localhost`:

```console
$ drc --host myhost up --publish 8080 alpine
drc-alpine (docker.io/library/alpine) ready on myhost

$ drc sh 'apk add --quiet python3 && mkdir -p /www && echo "<h1>hello</h1>" > /www/index.html'
$ drc x sh -c 'cd /www && nohup python3 -m http.server 8080 --bind 0.0.0.0 &'

$ curl http://localhost:8080/
<h1>hello</h1>
```

When that number is already taken, or when several containers use the same one, choose another for your machine, or let drc pick a free one:

```bash
drc up --publish 8081:8080 debian a     # localhost:8081 leads to port 8080 of drc-a
drc up --publish :8080 debian b         # `up` says which port it picked, and so does `status`
```

The flag is repeatable — `--publish 8080 --publish 5432` — and `-p` is its short form. The ports of every running container of drc on the host are forwarded, not only those of the session one, and `status` lists them while the tunnel is open. `rm` closes those of the container it removes.

The port is bound to the host's **loopback interface only**, never to a public one: the container is not exposed on the remote network, and reaching it is the tunnel's job. A container only gets its ports when it is created, so `up --publish` refuses one that already exists without them. It also stops before creating anything when the port is already in use on your machine. The same number is used on the host: when a program there already has it, `up` fails, and removes the container if it had just created it. For a number that drc picked for a new container, it first tries others, three in all.

## Running a service from its image

By default, drc gives every container a command that does nothing, so that it lasts even when the image only has a shell to run. An image built to run a service keeps its own one with `--keep-cmd`:

```console
$ drc up --keep-cmd --publish 6380:6379 redis
drc-redis (docker.io/library/redis) ready on myhost

$ drc x redis-cli ping
PONG
```

`localhost:6380` then leads to the server. `x`, `sh` and `cp` work as usual, and `up redis` starts the service again after a stop, with or without the option.

The container lasts as long as its command. `up` watches it for a second and fails if it ends meanwhile, without moving the session. That is what happens with a distribution such as `debian`, whose command is a shell. The container is kept, so that you can read its logs: remove it by its name, as in `drc rm debian`, before running `up` again without the option. `drc rm` also deletes what the service wrote in the anonymous volumes that its image declares, but not the named volumes that you may have added with the engine. The choice is made when the container is created: `up --keep-cmd` refuses one that exists with another command than its image.

The image has to start without any setting, since drc has no option for environment variables: `postgres`, for example, ends at once because it wants a password.

## Scripting

`ls --json` and `status --json` print one JSON document on stdout, and nothing else there. Warnings and errors go to stderr, and the exit code is 1 when there is no document:

```console
$ drc ls --json | jq '.[1]'
{
  "name": "drc-b",
  "image": "docker.io/library/alpine",
  "status": "Up 8 seconds",
  "running": true,
  "session": true,
  "selected": false,
  "ports": [
    {
      "local": 8081,
      "container": 8080,
      "reachable": true
    }
  ]
}

$ drc status --json | jq '.session.name, .tunnel_open'
"drc-b"
true
```

- `ports` lists what the container publishes the way `up --publish` does, on `127.0.0.1` of the host and under a fixed number: `localhost:<local>` leads to its port `<container>` when `reachable` is true. drc only checks that it recorded the port and that something listens on it here: if a drc was interrupted while opening it, that may be another program. Other ports, that another client may have published, are not listed.
- `status` holds `host`, `tunnel_open`, `engine`, `engine_socket`, `session` and `selected`. The last two describe a container as `ls` does, or are `null` when none is recorded or selected. The other containers are only in `ls`.
- `null` means that drc does not know, except for the `image` of a container that was not made from one: it is `null` too, while `status` and `ports` are known. Like the text one, `status --json` never opens a tunnel: when it is closed, only the names of the containers are known, and `ls --json` tells the rest.
- A session or selected container that is not on the host, because someone removed it for example, is still named by `status`, with `running` at `false`, `ports` empty, and `image` and `status` at `null`.

## Advanced

- **Exit codes.** `x` and `sh` return the container command's own exit code, untouched. drc keeps `1` for its own errors and `2` when it is run without a verb. After `x` or `sh`, a `1` may therefore come from either, and drc says why on stderr when it is its own.
- **Several hosts.** State is per host, so `drc --host a up alpine` and `drc --host b up debian` coexist; each has its own tunnel and its own session container.
- **Several containers on one host.** `up <distro> <name>` creates as many as you want; `ls` shows them, and commands go to the one marked `(session)`, unless you [select another](#choosing-the-container).
- **Piping.** stdin is forwarded when it is redirected, so `cat script.sh | drc x sh` works, as does `drc x sh -c 'cat > /tmp/f' < local`.

## Documentation

- [docs/alternatives.md](docs/alternatives.md) — the other ways to reach a remote engine, and where this one loses to them
- [docs/agents.md](docs/agents.md) — why this shape suits AI agents in particular
- [docs/design.md](docs/design.md) — the transport, the socket, the state directory
- [docs/limitations.md](docs/limitations.md) — what it does not do, and what is known to be imperfect
- [docs/development.md](docs/development.md) — building, testing, CI

## Troubleshooting

**`ssh did not forward …`** — drc detaches ssh, so ssh cannot ask you anything. A key with a passphrase needs an agent: `ssh-add`. Check that `ssh -S none <host>` connects without prompting (`-S none` sets aside a connection that `ControlMaster` keeps open, which drc does not use); the error carries ssh's own diagnostics.

**Commands hang, or the tunnel looks stale** — `drc down` closes every tunnel to that host, including any left behind by a deleted state file, and the next command opens a fresh one. `status` reports without opening anything, so it will not undo a `down`.

**Anything else** — `drc doctor` checks the prerequisites in order and stops at the first one that fails, with the command that fixes it.

## Contributing

Report a bug or ask a question in the [issues](https://github.com/davlgd/drc/issues).

To change the code, read [docs/development.md](docs/development.md). Coding agents also follow [AGENTS.md](AGENTS.md).

## License

Apache 2.0 - Copyright 2026 davlgd.
