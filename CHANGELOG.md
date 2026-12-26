# Changelog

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
