# Reference

The details of each option. The [README](../README.md) shows how to start, and [limitations.md](limitations.md) what does not work well.

## Images and names

`up` accepts four kinds of names:

- An official image of Docker Hub: `debian` means `docker.io/library/debian`
- Another image of Docker Hub: `grafana/grafana` means `docker.io/grafana/grafana`
- `arch`, `leap` or `tumbleweed`, which mean `archlinux`, `opensuse/leap` and `opensuse/tumbleweed`
- A full reference, such as `ghcr.io/owner/image:tag`

Unless you [select one](#choosing-the-container), the container is named after the last part of the image, without its tag:

- `up arch` creates `drc-archlinux`
- `up debian` and `up debian:12` both mean `drc-debian`, and the second is refused if the first created it

To have several containers from one image, give a name, as in `up debian tests`.

## Choosing the host

drc uses the first of these that is set:

1. `--host <ssh-host>`, also written `-H <ssh-host>` or `--host=<ssh-host>`
2. `DRC_HOST`
3. The host of the last `up` that reached its engine, even if the container did not start

An empty `DRC_HOST` counts as unset, but an empty `--host` is refused.

An `up` with `--container` or `DRC_CONTAINER` keeps the remembered host, if there is one.

The flag always works right after `drc`. It can also follow the command name, as in `drc up --host myhost alpine`. The exceptions are `x`, its long form `exec`, and `sh`, which pass all that follows to the container.

Each host has its own tunnel and its own session container.

## Choosing the container

The session container is the one of the last `up` without `--container` or `DRC_CONTAINER`. All your shells, scripts and agents share it.

An `up` that fails may already have moved the session: check with `drc status` before you go on.

An `up` that moves it says so on stderr:

```text
drc: session moved from drc-alpine to drc-debian
```

While the tunnel is open, `drc status` has a `note` line for a session or selected container that is stopped, keeps restarting or does not exist, or whose state is not known.

To select another one, use `--container <name>` for one command, or `DRC_CONTAINER` for one shell. The flag wins over the variable.

- An empty `DRC_CONTAINER` counts as unset, but an empty `--container` is refused.
- `--container` goes where `--host` goes.
- `up` and `rm` accept a name, which wins over `DRC_CONTAINER`. It is refused if it contradicts `--container`.
- `down` and `doctor` act on the whole host. They refuse `--container`, and ignore `DRC_CONTAINER` unless its name is invalid.

### For AI agents

When the `AI_AGENT` variable is set, `up` also says on stderr:

- when no container is selected, that the session container is shared;
- when the container existed already, that it holds what was done in it before.

Nothing else changes. An empty value, `0`, `false`, `no` and `off` count as unset.

## Publishing ports

`up --publish`, or `-p`, can be repeated. It takes three forms:

| Form | Port of the container | Port on the host and on your machine |
| --- | --- | --- |
| `8080` | 8080 | 8080 |
| `8081:8080` | 8080 | 8081 |
| `:8080` | 8080 | a free one, which the container keeps |

The server in the container has to listen on `0.0.0.0`, not only on its own `localhost`:

```console
$ drc up --publish 8080 alpine
$ drc sh 'apk add --quiet python3 && mkdir -p /www && echo "<h1>hello</h1>" > /www/index.html'
$ drc sh 'python3 -m http.server 8080 --bind 0.0.0.0 --directory /www </dev/null >/tmp/www.log 2>&1 &'
$ curl --silent --retry 5 --retry-all-errors http://localhost:8080/
<h1>hello</h1>
```

drc forwards the ports of every running `drc-` container of the host, not only those of the session. `status` lists them while the tunnel is open, and `rm` closes those of the container it removes.

`up` fails when it cannot give the port:

- **The container exists without this port.** Only a new container can have it.
- **The port is in use on your machine.** drc stops before it creates the container.
- **The port is in use on the host.** drc removes a new container, and keeps one that existed before.

When drc picks the port of a new container, it tries up to three numbers.

## Keeping the command of the image

`up --keep-cmd` lets the image run its own command. The container then lasts as long as this command.

- `up` watches the command for a second, and fails if it ends meanwhile. The session does not move.
- After such a failure, the container stays, so that you can read its logs.
- An image such as `debian` runs a shell, which ends at once: run `drc rm debian`, then `up` without the option.
- The choice is made when the container is created. `up --keep-cmd` refuses a container that has another command than its image.
- After a stop, `up` starts the service again, with or without the option.

## Copying files

A colon marks the path in the container. `cp` takes one source, a file or a directory.

- **Into a container:** the destination is a directory that exists, where the copy keeps its name, as in `drc cp ./run.sh :/tmp/`. Podman creates it if it is missing, and Docker refuses.
- **Out of a container:** `drc cp :/etc/hostname new/` writes `new/hostname`, and creates `new` if needed.
- **Without the slash:** `drc cp :/etc/hostname new` writes a file named `new`, unless `new` is a directory.
- **A directory keeps its name:** with or without the slash, `drc cp :/work/project new` writes the files it holds in `new/project`.

A copy loses some things, such as symlinks: see [the limitations](limitations.md).

## Removing a container

`rm` removes the container that you name, or else the selected one, or else the session one. It stops it if needed.

Its anonymous volumes go with it: an image declares them, for the data of a database for example.

Named volumes stay. You can only add them with the engine.

## Exit codes

| Code | Meaning |
| --- | --- |
| The command's own | `x` and `sh`, when the command ran |
| The shell's own, or `255` when ssh fails | `enter`, once the shell is asked for |
| The engine's: `126` (Docker), `127` (Podman) | `x` and `sh`, when it cannot start the command, such as a program that does not exist |
| `125` | `x` and `sh`, when drc failed: it says why on stderr |
| `1` | the other commands, when drc failed: it says why on stderr, or on stdout for `doctor` |
| `2` | drc was run without a verb |

`125` means that drc does not know the result. If the connection was lost, the command may still be running.

It may also be running after a signal stopped drc, as Ctrl-C does. Your shell then reports a code of its own, such as `130` or `143`.

A command can also return `125` itself, but few do. A line that starts with `drc:` on stderr is not always a failure: it can be a warning.

## JSON output

`ls --json` and `status --json` print one JSON document on stdout. Warnings and errors go to stderr.

The exit code is `1` when there is no document.

`ls` prints a list of containers:

```json
[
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
]
```

`status` prints an object with these keys:

| Key | Value |
| --- | --- |
| `host` | the host, as you named it |
| `tunnel_open` | whether the tunnel is open; `status` never opens it |
| `engine`, `engine_socket` | the engine, and the path of its socket on the host |
| `session`, `selected` | a container as `ls` describes it, or `null` when there is none |

Elsewhere, `null` means that drc does not know. A container that was not made from an image also has `null` for `image`.

- **Closed tunnel:** `status` only knows the names of the containers. `ls --json` opens the tunnel and tells the rest.
- **Engine that cannot be reached:** `status` still prints a document, with `engine` at `null`, and exits with `0`.
- **Engine that stays silent:** `status` waits without a time limit, [like the other commands](limitations.md#imperfect).
- **Removed container:** `status` still names it. `running` is `false`, `ports` is empty, and `image` and `status` are `null`.
- **Ports:** `localhost:<local>` on your machine leads to the port `<container>` of the container, if `reachable` is `true`.
- **Other ports:** those that are not TCP, are not on `127.0.0.1` of the host, or have no fixed number, are not listed.
- **`reachable`:** the container runs, drc recorded the port, and a program listens on it here. If a drc was interrupted, it may be another one.

## Connection to the host

drc starts `ssh` in the background, so ssh cannot ask for anything. A key with a passphrase needs an agent: load it with `ssh-add`.

To check, run `ssh -S none myhost`, which must connect without a prompt. With `-S none`, ssh sets aside a connection that `ControlMaster` keeps open, since only `enter` uses it.

`drc down` closes every tunnel to the host, even one that `~/.drc` no longer records. The next command opens a new one, except `status`.

All your shells, scripts and agents use the same tunnel. When it closes, the ports no longer answer, and a running `x`, `sh` or `cp` fails.

Their command may go on in the container: check it before you run it again.
