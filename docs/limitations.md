# Known limitations

What drc does not do, and what is known to be imperfect. Everything here has been verified rather than assumed.

## By design

- **One container per host at a time is the session**, shared by everything that uses the host. It is only the default: `--container` or `DRC_CONTAINER` selects another. There is no compose, no pods, no volumes, no networks.
- **Unix only.** macOS, Linux and the BSDs on your side; the remote host must be Linux with a container engine socket.
- **`enter` is not the point.** It shells out to `ssh -t` and hands the terminal to the engine's CLI. If you want to live in a remote container, Distrobox is far nicer.

## Imperfect

- **`cp` out of a container restores neither the executable bit nor the dates.** V's `archive.tar` hands its reader an entry's path and size, not its mode nor its date. Fixing this properly means an addition to V's standard library. Copying *into* a container preserves both, but dates lose their fraction of a second.
- **`make` may miss a change that `cp` sends into a container.** A file arrives with the date of its last edit on your machine, not that of the copy. If the last build wrote its output later than that, or in the same second, `make` sees nothing to do. This happens when a file is edited while a build runs, when the clock of your machine is behind that of the host, or when an older file replaces a newer one. `make -B` builds everything again.
- **`cp` into a container holds the archive in memory.** It is meant for scripts and build inputs, not for moving large trees. Out of a container, `cp` writes to disk as it receives, up to 8 GB per file.
- **`cp` replaces a file once it has received all of it**, and an interrupted copy keeps the files that were already complete. A drc that is stopped halfway, with Ctrl-C for example, may leave a `.drc-<random>.partial` file behind. Some destinations are written in place, and an interrupted copy leaves them incomplete: symlinks, devices, pipes, files that have several hard links, another owner or another group than a new file would get, and files that cannot be replaced, because of the permissions of their directory or because they are mounted. A file that becomes read-only or a symlink during the copy, or gets another hard link, owner or group, is left alone, and the copy fails. One that gets mounted is still written in place. If its directory becomes read-only, the file is written too, but the copy reports an error, because the partial file cannot be removed. Read-only permissions do not stop root: in both cases, the file is replaced and keeps its permissions. A file that is replaced loses its ACLs and extended attributes, and any content written to it during the copy: only its new permissions are kept.
- **`cp` out of a container skips links and special files**, symlinks and hard links alike. It says so only when there is nothing else to copy. In a tree, a file with several hard links arrives under the first of its names.
- **`cp` into a container does not rename.** The destination is a directory that exists: write `drc cp ./run.sh :/tmp/`, not `:/tmp/run.sh`. Docker refuses the second one. Podman creates the directory, and the file is then `/tmp/run.sh/run.sh`.
- **`cp` into a container skips symlinks.** Copying one on its own is an error; to copy the directory a link leads to, end its path with a slash, as in `drc cp link/ :/tmp/`. In a directory, drc says on stderr how many it skipped, and still exits with `0`.
- **With Docker, `cp` does not reach what is mounted in memory in a container**, such as `/dev/shm`. A copy to `/dev/shm` reports a success but the file is not there. Use a command instead, as in `drc sh 'cat > /dev/shm/file' < file`. Podman does not have this problem.
- **`cp` out of a container mishandles paths longer than 100 characters** in some cases, unless the engine announces them in a pax header, as it does for names that are not plain ASCII. V's tar reader drops the separator between the header's `prefix` and `name` fields for directory entries, and truncates long prefixes.

  The writer in `ustar/` is correct: archives it produces are read without complaint by GNU tar, bsdtar, Python's `tarfile` and Go's `archive/tar`.
- **`cp` out of a container takes a backslash in a name for a directory separator.** V's path functions turn it into a slash. A file named `a\b` lands in `a/b`, and replaces a file already there.
- **Stopping drc does not stop the command.** After Ctrl-C, or when the connection is lost, what `x` or `sh` started goes on in the container.
- **A wedged engine hangs the command.** drc sets no time limit, because it cannot tell a wedged engine from a slow one. `drc down` is the way out.
- **The published ports of a container are set when it is created**, by the engine. `up --publish` refuses a container that exists without them, and there is no command to add one. This includes the port that drc picks for `--publish :8080`: it does not change afterwards.
- **drc sets no environment variable in a container.** An image that needs one to start, such as `postgres`, cannot be used with `up --keep-cmd`.
- **An image whose entrypoint refuses the command of drc does not last.** drc keeps the entrypoint, so `alpine/git` runs `git tail -f /dev/null` and ends at once, whereas `up` says that it is ready. `ls` shows it as stopped.
- **`up --keep-cmd` only watches the command for a second.** `ready` does not mean that the service answers yet, nor that it will last: ask the service itself, or read `running` in `ls --json`.
- **`up --keep-cmd` does not notice another entrypoint.** It compares the command of an existing container with that of the image. If another client created the container with `--entrypoint` and without a command, from an image that has none either, `up` takes it for the service.
- **Ports are only looked at by `up`, `rm`, `enter`, and whatever opens the tunnel.** When someone else stops a container, the next of these commands closes its ports here. When someone else starts one, its ports are only opened by a command on a container that publishes ports, by one that finds a port to close, or with the next tunnel. `status` says which ones answer here.
- **The host decides which ports open here.** Whoever can create a container named `drc-…` on it can make a free port of your machine lead to that container, even if you never used `--publish`. Keep this in mind on a host whose engine you share.
- **Two tunnels to the same host compete for its ports.** drc keeps one per ssh alias and per home directory. With two aliases of one machine, or two accounts or `HOME` that use the same host, the first tunnel to open takes the ports of all the containers, and the other reports them as in use. `drc down` where the first one was opened frees them.
- **A port that your ssh configuration forwards for the host cannot be published too.** drc reports it as in use, since the `LocalForward` of the configuration takes it first.
- **The path of `~/.drc/<host>.sock` is limited to 87 characters**, because ssh needs some more for its control socket. Use a shorter host alias when drc refuses it.
- **drc opens its own ssh connection**, and does not go through one that your configuration keeps open with `ControlMaster`, except for `enter`. ssh therefore has to connect without asking anything, even while such a connection exists. If your configuration has a `LocalForward` for the host, the tunnel cannot open while another ssh session holds that port: close the session, or use a host alias without the `LocalForward`.

## Not limitations, but worth knowing

- **Reaching `/var/run/docker.sock` is as good as being root on the host.** A privileged container can mount its whole filesystem. `doctor` says so when that is the socket it found. The rootless Podman and Docker sockets grant their owner's containers and nothing more. Give an agent a host that you are willing to lose, not your production server.
- **The forwarded socket lives in `~/.drc`, mode 0700.** Anything running as you on your machine can reach the remote engine through it. That is the same trust boundary as your SSH key.
