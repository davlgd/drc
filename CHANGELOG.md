# Changelog

## 0.3.0

drc is easier and safer to use for coding agents and scripts: a failure of drc no longer looks like one of the command, the errors say what to run next, and `drc help agents` tells the rest.

For AI agents:

- `drc help agents` prints short instructions that match the installed version: a container of one's own, exit codes, long commands, copies. They are also in [docs/agents.md](docs/agents.md).
- When `AI_AGENT` is set, `up` says on stderr that the container is the shared one, or that it existed already.
- The README gives a text to paste in the `AGENTS.md` of a project, and `skills/drc` is a skill to copy for all of them.

Errors and help:

- When the container is stopped or does not exist, `x` and `sh` give the command that starts it or creates it. `cp` does it for a directory that is missing, and says when to give the parent instead. `status` has a `note` line for such a container.
- An unknown command gets the list of the commands.
- The help gives the exit codes. That of `x`, `sh`, `cp` and `down` says what to expect, with examples for the first three.

Fixes:

- `cp` into a container keeps the dates of the files. They all became 1 January 1970, so `make` could ignore a change and test the old code.
- A large copy that the engine refuses gives the reason, such as a missing directory, and no longer `sending the request body: net: socket error: 32`.
- `cp` out of a container creates a local directory that ends with a slash, as in `drc cp :/etc/hostname new/`. The first try failed.
- An answer of the engine without a valid exit code is an error. It could pass for a success.

What may affect a script that worked with 0.2.0:

- `x` and `sh` exit with `125` instead of `1` when drc itself fails: no container, a lost connection, a wrong option. `1` now only comes from the command. The other commands of drc still exit with `1`.
- The texts of several errors have changed. Test the exit code instead.

## 0.2.0

Several containers can now be used at the same time on one host, each with its own ports, and an image can run its own service. After upgrading, run `drc down` once for each host that still has a tunnel opened by 0.1.x, when no command is in progress.

Choosing the container:

- `--container <name>`, for one command, and `DRC_CONTAINER`, for one shell, select another container than the session one. `up`, `x`, `sh`, `cp`, `enter` and `rm` follow them. With a selected container, `up` does not move the session, nor the remembered host if there is one.
- `up` says on stderr when it moves the session, which every shell and agent using the host shares.
- `ls` marks the selected container, and `status` shows it.

Ports:

- The ports of every running container of drc on the host are forwarded, where only those of the last `up` were. Adding or removing one no longer interrupts the commands in progress.
- `--publish 8081:8080` publishes port 8080 of the container under another number. `--publish :8080` lets drc pick a free one, which `up`, `status` and `ls --json` give.
- `up --publish` fails when the container exists without the port, or when another program has the port on your machine, even on only one of the two addresses of `localhost`. drc could report a success in both cases.
- When the port is taken on the host, `up` still fails, but no longer leaves a container that cannot start.
- A published port that is in use on your machine no longer prevents the other commands from opening the tunnel. They say so on stderr and go on.

Running a service:

- `up --keep-cmd` keeps the command of the image, so that `redis` runs its server, for example. drc watches it for a second and fails if it ends meanwhile, but keeps the container so that you can read its logs. A container that exists without this command is refused: remove it first.

Scripts:

- `ls --json` describes the containers and their ports as JSON, and `status --json` the tunnel, the engine, and the session and selected containers.

Fixes:

- `cp` into a container says how many symlinks it skipped. Copying one on its own is an error, where drc reported a success without copying anything.
- `cp` out of a container keeps the permissions given to the destination during the copy, and leaves it alone if it became read-only or a symlink meanwhile.
- `cp` out of a container works with long and accented names when drc is built with the latest V.
- Several drc started at the same time on one host share one tunnel instead of replacing each other's, and no longer undo a change of session made by another meanwhile. They take turns: one that waits says so on stderr after two seconds, and fails after a minute.

What may affect a script that worked with 0.1.1:

- `rm` also deletes the anonymous volumes of the container, and what they hold. Named volumes stay.
- Until `drc down` closes a tunnel opened by 0.1.x, the ports it already forwards keep working, but `up --publish` with another one exits with `1` and asks for it.
- On a host that you share, the ports of the `drc-` containers of the others open on your machine too, on `localhost` only and when they are free there, even if you never used `--publish`.
- `up --publish` exits with `1` when the container exists without the port, or when the port is in use on your machine, where it could report a success.
- `drc cp link :/tmp/` exits with `1` when `link` is a symlink. To copy the directory it leads to, write `link/`.
- `drc up alpine --option` is refused. It used to create a container named `drc---option`. Options go before the operands.
- The `published` lines of `status` have changed, and are only there while the tunnel is open. Read `ls --json` instead.
- drc always opens its own ssh connection, and no longer goes through one kept open with `ControlMaster`, except for `enter`. ssh therefore has to connect without asking anything even while such a connection is open.
- While the tunnel is open, `~/.drc/<host>.ctl` lets your account, and nobody else, open ssh sessions on the host without authenticating again. Because of it, the path of `~/.drc/<host>.sock` is limited to 87 characters instead of 103.

## 0.1.1

A bug fix release. Upgrading is recommended: a typing mistake or an unset variable could remove the wrong container, and `cp` could write outside its destination.

Command line:

- An unknown command is refused. drc used to skip it and run the next word it knew: `drc delete rm` removed the session container.
- An empty host is refused. `drc --host "$HOST" rm`, with `HOST` unset, removed a container on `DRC_HOST` or on the host used last.
- `--host` is checked with `exec`, the alias of `x`, as it is with `x`, and in every form of the flag. `drc exec --host myhost ls` ignored the host and tried to run `--host` in the container.

Running commands:

- `x` and `sh` return as soon as the command has finished. They used to wait for the end of their input, and hung if it never came or if the command did not read it.
- Input reaches the command as it is written, instead of in blocks of 32 KB.
- An input that cannot be read is an error, where drc used to report the result of the command as if the input were complete. A directory is refused before the command runs. When a read fails later, the command still receives what was read until then, and drc exits with `1` once it has finished.
- On Linux, a command that ends without reading all of its input keeps its exit code. drc could report `socket error: 104` instead.
- When drc had to look for the engine socket again, the command could lose the start of its input.
- A standard input that is closed, or open for writing only as `nohup` leaves it, counts as no input. A command that read a closed one could hang.

Copying out of a container:

- `cp` no longer writes outside the destination. It could do so through a symlink that leads nowhere, through any symlink when the destination was spelled `dest//` or `dest/.`, or with a backslash in a name.
- Copies over 64 MB work, whether of one file or of a directory, up to 8 GB per file. Files are written to disk as they arrive.
- Names that are not plain ASCII are kept: `résumé.txt` used to arrive as `rsum.txt`.
- A copy that finds nothing to extract is an error. Copying a symlink used to report a success and write nothing.

Also:

- A warning from ssh, or text printed by the startup files of the remote shell, no longer ends up in the path of the engine socket.
- `doctor` tells a host without a container engine from one that ssh cannot reach.
- drc builds with the latest V. The oldest version supported is now 0.5.3.

What may affect a script that worked with 0.1.0:

- An unknown word before the command, or an empty `--host`, now stops drc with `1`. An empty `DRC_HOST` still counts as unset. A host named like a command, `exec` and `version` included, is written `--host=exec`.
- A program still writing to `x` or `sh` when the command ends gets a broken pipe, which `set -o pipefail` reports as a failure.
- Some commands that could report a success now exit with `1`: `x` or `sh` with an input that cannot be read, such as a directory, copying a link or a special file on its own out of a container, and any copy out of a container that would write through a symlink below the destination.
- Interrupting the copy of a directory out of a container keeps the files already received. 0.1.0 wrote nothing before it had everything.
- Stopping any copy out of a container, with Ctrl-C for example, may leave a hidden `.drc-<random>.partial` file next to the file being written.
- A few destinations are still written in place, such as a symlink or a file with several hard links. Interrupting a copy leaves them incomplete, without their previous content: see the [limitations](docs/limitations.md).
- `cp` out of a container replaces an existing file instead of rewriting it, apart from these few destinations. The file loses its ACLs and extended attributes, and a program that has it open keeps reading the old content.

## 0.1.0

Initial public release.

- Run a throwaway container of any Linux distribution on a remote host over SSH, and send it commands with no shell in the way: arguments are passed as an argument vector, stdout and stderr stay apart, exit codes come back intact.
- Transport is an SSH-forwarded Unix socket in `~/.drc`, so the remote engine is reachable by its owner and nobody else on the machine.
- `up`, `x`, `sh`, `cp`, `enter`, `ls`, `status`, `rm`, `down`, `doctor`.
- No third-party dependencies.
