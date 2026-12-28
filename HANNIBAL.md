# Review guidelines for drc

drc sends commands to a container on a remote host, through the engine's HTTP API over an SSH-forwarded Unix socket. Scripts and AI agents rely on it, and cannot notice when it lies about what happened. [docs/design.md](docs/design.md) explains the transport.

## Guarantees

A change that breaks one of these is at least `medium`, and `high` when it happens in normal use or opens a security hole.

### Commands arrive intact and results are true

- Arguments of `x` reach the engine as a list. No shell, local or remote, parses them. `sh` takes exactly one line, run by the container's shell.
- stdout and stderr stay apart, and only the output of the command goes to them: messages of drc about `x` and `sh` go to stderr.
- The exit code of the command is returned as is. When drc itself fails, `x` and `sh` exit with `125`, which means that the result of the command is not known. The other verbs exit with `1`, and drc without a verb with `2`.
- A truncated stream, a lost connection or a command still running is an error, never a success or a partial result presented as complete.

### The engine stays out of reach

- The forwarded socket is a file, mode 0600, in `~/.drc`, mode 0700. The engine API is never exposed on a TCP port, and failing to restrict the socket is fatal.
- Published ports bind to `127.0.0.1` on the remote host, never to a public interface, and are only opened on the loopback here.
- Sockets are looked for from the least privileged to the most, and `doctor` says when the one found grants root.

### Only what belongs to drc is touched

- `rm` only deletes containers whose name starts with `drc-`, including when the name comes from the state file, which can be edited by hand.
- A process is only killed after checking that it is a tunnel of drc for this host: a recorded pid may have been recycled.
- A container is only reused if it comes from the image asked for.

### Outside input is not trusted

- `discover_socket` and `enter` are the only places where a remote shell is involved. Host names, container names and anything else reaching them must be checked or quoted, and hosts passed to ssh after `--`.
- Values placed in an API path or query are escaped.
- Lengths announced by the engine are bounded before they are converted or allocated: a negative or huge capacity is a panic in V, not an error.
- Archives come from the remote host. Extraction never writes outside the destination, whether through `..`, an absolute path or an existing symlink, dangling ones included.

### It stays small and portable

- No third-party dependency: the V standard library, libc and the `ssh` client only. Nothing is installed on the remote host.
- It works on Linux, macOS and the BSDs, though CI only covers the first two, with both Podman and Docker, rootless or not.

## Where to look closely

- **Tunnel lifetime**: stale socket, dead forward, lost state file, two drc running at once. ssh must not inherit the output of drc, or `drc up alpine | tee log` never returns.
- **`exec` streams**: input and output flow at the same time, since writing everything before reading deadlocks. The input thread is never waited for, as the input may stay open after the command has finished, so it only uses its own copy of the descriptor.
- **State**: the record of a host is written through a temporary file, and losing it must stay harmless. `status` and `down` work without opening a tunnel.
- **Command line**: verbs go through `dispatch`, `x` and `sh` forward every flag to the container, and `--host` is refused where it would be silently misread.
- **Errors**: they say what failed and, when possible, what to do. An `or {}` that hides a failure needs a comment saying why it is harmless.

## Tests and documentation

- Tests cover pure decisions, without SSH or an engine. Ask for one when a new decision could be tested that way. When behaviour needs a real engine, do not ask for a mock: say that it was not verified.
- `README.md`, `docs/` and the help text in `main.v` must match the code. What drc does not do well belongs in `docs/limitations.md`.

## Not findings

- What [docs/limitations.md](docs/limitations.md) already describes, unless the change makes it worse or claims to fix it.
- The absence of volumes, networks, pods, compose or Windows support: they are out of scope.
- Claims about V or its standard library that you cannot check in this repository. V changes quickly, and your memory may be about another version.
