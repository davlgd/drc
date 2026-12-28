# drc for AI agents

drc runs commands in a container on a remote host. What you install or break there does not touch this machine. `drc help agents` prints this page for the version that you use.

## Your own container

Ask which host to use if nobody told you. Then choose a container name that nobody else uses, and give both before each command:

```bash
drc --host myhost --container task-x7k2 up debian
drc --host myhost --container task-x7k2 x cat /etc/os-release </dev/null
drc --host myhost --container task-x7k2 rm
```

- `task-x7k2` is an example: make up your own. `up` reuses a container that exists, even if it belongs to somebody else.
- Without `--container`, you work in the session container, which everybody shares.
- If your shell keeps its variables, set `DRC_HOST` and `DRC_CONTAINER` instead. The next examples suppose that you did.
- At the end, `rm` deletes the container and its files. Only remove your own.

## Run a command

- **`drc x <command> [arguments]`** passes the arguments as they are, without a shell.
- **`drc sh '<line>'`** runs a shell line, for a pipe, a variable or `&&`. Use single quotes, or your own shell changes the line first.
- **Directory:** each command starts in the one of the image, often `/`. Go elsewhere in the line, as in `drc sh 'cd /work/project && make test' </dev/null`.
- **Tools:** images are minimal. Install what you need first, as in `drc sh 'apt-get update && apt-get install -y make' </dev/null`.
- **Exit code:** the one of the command, or `125` when drc fails. It then says why on stderr. The command may have run: check first. For an unknown program, it is `126` or `127`.
- **Input:** add `</dev/null` when you send none. Otherwise, a command that reads its input may wait forever.
- **Time limit:** drc has none, and hangs if the engine does. Set one in the container, as in `drc x timeout 600 <command> </dev/null`, and a longer one on drc.
- **Interruption:** stopping drc, with a signal or a timeout, does not stop the command in the container. `124`, `130`, `137` or `143` can mean that, or a limit inside it: check what runs.

## Run a long command

Start it in the background, with its output and its exit code in files:

```bash
drc sh ': >/tmp/job.rc; (cd /work/project && make test; echo $? >/tmp/job.rc) </dev/null >/tmp/job.log 2>&1 &'
drc x cat /tmp/job.rc
drc x tail -n 40 /tmp/job.log
```

`job.rc` stays empty while the command runs. It also does if the container stopped meanwhile: the command is then lost, and `up` does not resume it. `drc ls` says since when the container runs.

For a second command at once, use other names.

## Copy files

`cp` copies into a directory that exists, and never renames. This one creates `/work/project`:

```bash
drc x mkdir -p /work
drc cp ./project :/work
drc cp :/work/project/report.txt ./
```

It sends even `.git`, but skips symlinks, which breaks `node_modules`. Copying back silently drops the executable bit too: see `drc help cp`. To send symlinks:

```bash
COPYFILE_DISABLE=1 tar -C project --exclude .git --exclude node_modules -cf - . | drc sh 'mkdir -p /work/project && tar -xof - -C /work/project'
```

Its exit code ignores the first `tar`: if it printed an error, the copy is incomplete.

Copy again after each change. Files that you delete here stay in the container.

Copies into it keep dates, so `make` misses a file older than its last build, such as a restored one: run `make -B`.

## Come back later

`drc ls` lists the containers. One that has stopped keeps its files, and `up` with the same image and the same name starts it again.

## When it fails

- `drc --host myhost doctor` checks the host. It takes no `--container`.
- `drc help <command>` explains a command.
- drc keeps its state in `~/.drc`. If you cannot write there, set `HOME` to a directory of your own with a short path. Then run `drc down` at the end, to close your connection.
- With the usual `HOME`, do not run `drc down`: it cuts off the commands of all the shells.
