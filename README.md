# Disposable Remote Container

drc runs a throwaway container of any Linux distribution on a remote machine, over SSH.

- **Small:** a single binary of about a megabyte, which only needs an `ssh` client
- **Nothing to install on the host:** it uses the Podman or Docker engine that runs there
- **Usable by scripts and AI agents:** a command gets its exact arguments, and returns its own exit code

```console
$ drc --host myhost up alpine
drc-alpine (docker.io/library/alpine) ready on myhost

$ drc x cat /etc/alpine-release
3.24.1

$ drc sh 'apk add --quiet curl && curl -sI example.com | head -1'
HTTP/1.1 200 OK

$ drc cp ./build.sh :/tmp/
./build.sh -> drc-alpine:/tmp/

$ drc rm
drc-alpine removed
```

## Why not plain ssh

With `ssh host podman exec …`, a shell on the host reads the command first. It splits the line on `;`, expands `$VAR`, and runs a part of your command outside the container:

```console
$ ssh myhost podman exec ctr sh -c 'echo OUT; echo ERR >&2; exit 42'
             # an empty line: the container only ran `echo`
ERR          # printed by the host's shell, not by the container
$ echo $?
42           # the exit code of the host's shell, not the command's
```

drc sends the arguments as a list to the API of the engine, so no shell reads them on the way.

drc has no Compose, volumes or networks. If you need them, look at [the alternatives](docs/alternatives.md).

## Requirements

- **On your machine:** macOS, Linux or a BSD, with an `ssh` client that connects without a prompt
- **On the host:** Linux, SSH access, and the socket of a Podman or Docker engine

Host names go through `~/.ssh/config`, so your aliases, keys and jump hosts work as usual.

## Installation

The [releases page](https://github.com/davlgd/drc/releases) has binaries for Linux (x86_64 and aarch64) and macOS (arm64), with their checksums. Check yours against its `.sha256` file, then rename it to `drc`, make it executable, and put it on your `PATH`.

On other systems, build it from a clone, with [V](https://vlang.io/) 0.5.3 or later:

```bash
v -prod . -o drc
```

Then check your host:

```console
$ drc --host myhost doctor
checking myhost

  ok    ssh client available
  ok    ssh reaches the host
  ok    engine reachable through /run/user/1000/podman/podman.sock
  ok    engine answers

Podman 5.4.2, ready.
```

## Usage

| Command | What it does |
| --- | --- |
| `up <distro> [name]` | create a container, or start it again |
| `x <command>...` | run a command in it, with its arguments as they are |
| `sh '<line>'` | run a shell line in it, with pipes and redirections |
| `cp <src> <dst>` | copy a file or a directory; `:` marks the container side |
| `enter` | open an interactive shell |
| `ls` | list the `drc-` containers of the host |
| `status` | show the tunnel, the current container and the ports |
| `rm [name]` | remove a container and its anonymous volumes |
| `down` | close the tunnel and keep the containers |
| `doctor` | check the host and explain what to fix |

`<distro>` is any official image of Docker Hub, such as `debian` or `fedora`, or a full reference such as `ghcr.io/owner/image:tag`. The short names `arch`, `leap` and `tumbleweed` work too.

drc keeps an SSH tunnel to the host open between commands, until `drc down`.

`drc help` lists the commands, and the [reference](docs/reference.md) details their options.

### Choose the host and the container

Commands go to the host and to the container of the last `up`. You can choose others:

| | For one command | For the whole shell |
| --- | --- | --- |
| Host | `--host myhost` | `export DRC_HOST=myhost` |
| Container | `--container gnu` | `export DRC_CONTAINER=gnu` |

These options go right after `drc`, before the command. `--container` counts for one command only, even with `up`: the next command needs it too.

An `up` with `--container` does not change the host of the next commands: repeat `--host` too.

Your shells, scripts and agents share the last host and container, so an `up` in one of them can change both for all. A script that needs its own container should set the two variables:

```console
$ export DRC_HOST=myhost DRC_CONTAINER=gnu
$ drc up debian
drc-gnu (docker.io/library/debian) ready on myhost
$ drc x cat /etc/debian_version
13.7
$ drc rm
drc-gnu removed
```

Give each run a different name: `up` reuses a container that exists, and `rm` removes it for everyone.

### Reach a port of the container

`--publish` makes a port of the container answer on your `localhost`:

| Option of `up` | Address on your machine |
| --- | --- |
| `--publish 8080` | `localhost:8080` |
| `--publish 8081:8080` | `localhost:8081`, for port 8080 of the container |
| `--publish :8080` | a free port, which `up` and `status` give |

The host only opens the port on its own loopback interface, never on its network. A container gets its ports when it is created: to add one, remove it and create it again.

### Run a service

drc replaces the command of the image with one that waits, so that the container lasts. For an image that runs a service, keep its own command with `--keep-cmd`:

```console
$ drc up --keep-cmd --publish 6380:6379 redis
drc-redis (docker.io/library/redis) ready on myhost

$ drc x redis-cli ping
PONG
```

The server also answers on `localhost:6380`.

The image has to start without settings, since drc cannot set environment variables.

### Use it in a script

- **Exit codes:** `x` and `sh` return the one of the command, or `125` when drc fails ([details](docs/reference.md#exit-codes))
- **Input:** redirected input reaches the command, as in `cat script.sh | drc x sh`
- **JSON:** `ls --json` describes the containers, and `status --json` the tunnel and the current one

### Let an AI agent use it

Tell the agent that drc is there, and on which host. Paste this in the `AGENTS.md` or `CLAUDE.md` of your project:

```markdown
To run Linux commands away from this machine, use `drc` on the host `myhost`.
Read `drc help agents` first, or `drc help` if it does not know `agents`.
```

For all your projects at once, copy [skills/drc](skills/drc) to the skills of your agent, such as `~/.claude/skills/`. The skill names no host: the agent asks you for it, unless its own instructions give one.

## Troubleshooting

- **`ssh did not forward …`:** read what ssh says after it, then [check the connection](docs/reference.md#connection-to-the-host)
- **Commands hang:** run `drc down`, which also cuts off the commands of your other shells on this host
- **Anything else:** run `drc doctor`

## Documentation

- [Reference](docs/reference.md): every option, the ports, the JSON output and the exit codes
- [Known limitations](docs/limitations.md): what drc does not do, or not well
- [drc for AI agents](docs/agents.md): instructions for an agent, also printed by `drc help agents`
- [How it works](docs/design.md): the tunnel, the socket and the files in `~/.drc`
- [Changelog](CHANGELOG.md): what each version changes, and what may affect your scripts

## Contributing

Report a bug or ask a question in the [issues](https://github.com/davlgd/drc/issues).

To change the code, read [docs/development.md](docs/development.md). Coding agents also follow [AGENTS.md](AGENTS.md).

## License

[Apache 2.0](LICENSE) - Copyright 2026 davlgd.
