# Known limitations

What drc does not do, and what is known to be imperfect. Everything here has been verified rather than assumed.

## By design

- **One container per host at a time is the session.** Others can exist and are listed by `ls`, but commands go to the one `up` last created. There is no compose, no pods, no volumes, no networks.
- **Unix only.** macOS, Linux and the BSDs on your side; the remote host must be Linux with a container engine socket.
- **`enter` is not the point.** It shells out to `ssh -t` and hands the terminal to the engine's CLI. If you want to live in a remote container, Distrobox is far nicer.

## Imperfect

- **`cp` out of a container does not restore the executable bit.** V's `archive.tar` hands its reader an entry's path and size, not its mode. Copying *into* a container preserves it. Fixing this properly means an addition to V's standard library.
- **`cp` holds the archive in memory** on both sides. It is meant for scripts, build inputs and results, not for moving large trees.
- **`cp` out of a container mishandles paths longer than 100 characters** in some cases. V's tar reader drops the separator between the header's `prefix` and `name` fields for directory entries, and truncates long prefixes.

  The writer in `ustar/` is correct: archives it produces are read without complaint by GNU tar, bsdtar, Python's `tarfile` and Go's `archive/tar`.
- **`cp` out of a container takes a backslash in a name for a directory separator.** V's path functions turn it into a slash. A file named `a\b` lands in `a/b`, and replaces a file already there.
- **A wedged engine hangs the command.** drc sets no time limit, because it cannot tell a wedged engine from a slow one. `drc down` is the way out.
- **The published-port set belongs to `up`.** Forwards are arguments to `ssh`, so changing them reopens the tunnel; there is no command to add a port to a running session.

## Not limitations, but worth knowing

- **Reaching `/var/run/docker.sock` is as good as being root on the host.** A privileged container can mount its whole filesystem. `doctor` says so when that is the socket it found. The rootless Podman and Docker sockets grant their owner's containers and nothing more.
- **The forwarded socket lives in `~/.drc`, mode 0700.** Anything running as you on your machine can reach the remote engine through it. That is the same trust boundary as your SSH key.
