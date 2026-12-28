# How it works

drc asks the remote host which engine socket it has, then has `ssh` forward a socket of its own to it:

```text
drc --HTTP--> ~/.drc/<host>.sock ==ssh -L==> the engine socket on the host
```

One SSH connection serves the whole session, which is what keeps a command at roughly 200 ms.

That figure is dominated by the engine's own `exec`, which costs the same when measured directly on the host. A bare API round trip is an order of magnitude cheaper, so the transport adds only tens of milliseconds.

The local end is a socket file, not a loopback port, and that is deliberate.

A TCP port has no owner and no mode: every process on the machine could reach it, and the engine behind it authenticates no one — its security rests entirely on the permissions of its socket. Exposing it over TCP would hand control of the remote engine to anything running as any user.

A socket file in a 0700 directory keeps the guarantee the engine assumes. Delegating to the `ssh` binary rather than reimplementing the protocol is deliberate for the same sort of reason: it brings `~/.ssh/config`, agents, jump hosts and hardware keys along for free.

`enter` is the one exception that shells out to `ssh -t`, because an interactive terminal needs raw mode and window-resize handling that the ssh client already gets right.

## Which engine, and which socket

The protocol is the Docker Engine API — the one Docker exposes on its socket, and the one Podman reimplements — so the client is engine-neutral. It has been exercised against Podman 5.4.2 and Docker 29.7.2, unchanged.

The socket is looked for in this order, least privilege first:

| Socket | What reaching it grants |
| --- | --- |
| `$XDG_RUNTIME_DIR/podman/podman.sock` | the containers of the user who owns it |
| `$XDG_RUNTIME_DIR/docker.sock` | the same, for rootless Docker |
| `/var/run/docker.sock` | **root on the host** — a privileged container can mount the whole filesystem |

The first that exists wins, and the engine it belongs to decides which CLI `enter` hands the terminal to. When it is the rootful one, `doctor` says so rather than letting you discover later what you forwarded.

## The command of a container

A container stops with its command, and that of a distribution is a shell, which ends at once without a terminal. drc runs `tail -f /dev/null` instead, unless `up --keep-cmd` asks for the command of the image: drc then leaves it out of its request, and the engine takes it from the image. The entrypoint of the image is never changed.

Nothing records the choice. The engine tells which command a container has, and `up` watches for a second any container that does not have the one of drc, even when it ran already, since another drc may have just started it. A command that ends later is not noticed: `ls` shows the container as stopped, and `up` starts it again.

## Published ports

`up --publish 8080` binds the container's port 8080 to `127.0.0.1:8080` on the remote host — never to a public interface — and forwards it through the tunnel, so the same number answers on your machine. With `--publish 8081:8080`, that number is 8081, on the host and here. It is always the same on both sides, so one number is enough to follow a port, and only the engine knows which one of the container it leads to.

With `--publish :8080`, drc picks a number that is free here and that no container of drc uses, even a stopped one, rather than let the engine choose: the engine would pick another each time the container starts. The number is between 20000 and 32000, below those that Linux and macOS give by default to any program, since the container keeps it. FreeBSD and OpenBSD also give numbers of this range, so on these systems another program may hold it for a while. Whether it is free on the host is only known when the container starts. If it is not, drc removes the container it has just created and tries another number, up to three numbers in all.

The engine already knows which ports the containers publish, so drc does not keep a list of its own. When it opens the tunnel, and after `up`, `rm` and `enter`, it lists the running `drc-` containers, forwards the ports that are missing here and closes those that no container publishes any more. With a container that has no port and nothing to close, it leaves that to the others, rather than wait for one that has the lock. A port that cannot be opened only concerns its own container: an `up` that asked for it fails, and any other command says so on stderr and goes on. Once the tunnel is open, a command only speaks of the ports of its own container, and of those that no container publishes any more but that it could not close. `status` tells about all of them.

These changes go to the ssh process that is already running, through its control socket (`ssh -O forward` and `ssh -O cancel`), so they interrupt nothing. `up` opens the ports before it creates the container, so one that is taken stops it early. drc asks for `127.0.0.1` and `[::1]` by name, because ssh is otherwise content with one of them when another program holds the other, and `localhost` may mean either. The state records a port before it is opened and until it is closed, so that an interrupted drc leaves none open that the next one cannot close. It also says when a new tunnel does not carry its ports yet: the next command finishes the work.

## State

`~/.drc/` (mode 0700) holds:

- `<host>.json` — the ssh process id, the engine socket path discovered on that host, the session container, and the ports that the tunnel forwards.
- `<host>.sock` — the forwarded socket, mode 0600.
- `<host>.ctl` — the control socket of the ssh process, mode 0600. It accepts new sessions on the host without authenticating again. That is no more than your ssh key gives, but it lasts as long as the tunnel.
- `current-host` — the host of the last `up`, unless that one had a selected container and a host was already there, so `ls` works in a shell that never set `DRC_HOST`; delete it to forget.

The session is shared by everything that uses the host, so it is only a default: `--container` and `DRC_CONTAINER` take precedence, and an `up` that uses them does not move it. Several drc may run at once, so they take turns to open the tunnel and to change the record, with a lock on `<host>.json.lock`, and read the record again once they have it. When several start together, the first opens the tunnel and the others use it. They wait for up to a minute, and say so on stderr after two seconds. `down` does not wait, so that it can close a tunnel on which another drc is stuck. It does not end the ssh call that looks for the engine socket: a drc blocked there has to be interrupted.

Deleting the directory loses nothing that `up` cannot rebuild. Run `drc down` first, though, or the tunnels it recorded become unnameable — `down` sweeps the process table for them, but only while it knows which host to look for. Without the record of a host, the next command that connects to it also closes the tunnel it finds there, since that one still holds the published ports: a command running through it is interrupted.
