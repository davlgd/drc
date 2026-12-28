---
name: drc
description: Run commands in a throwaway Linux container on a remote host, over SSH, with the drc command line tool. Use it to build, test or install something away from the user's machine, on another Linux distribution, as root, or when no container engine runs here.
---

# Run commands in a remote container with drc

1. Run `drc help agents` and follow it. It describes the installed version. If it does not know `agents`, read `drc help`.
2. If `drc` is missing, ask the user before you install it. The binaries are on the [releases page](https://github.com/davlgd/drc/releases/latest).
3. Use the SSH host that the user or the project gives. If there is none, ask: never choose a host yourself.

These rules always apply:

- Make up a container name that nobody else uses, and give the host and the name before each command: `drc --host myhost --container task-x7k2 x make test </dev/null`
- Remove your container when the work is done: `drc --host myhost --container task-x7k2 rm`
- Never remove a container that you did not create.
