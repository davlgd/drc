# Disposable infrastructure for AI agents

This is the case drc was built for. An agent that writes code needs somewhere to run it that is not your laptop.

A place to compile against another distribution, install a package tree it should not install on your machine, run a test suite as root, or try something it is not sure about.

Everything an agent needs from such a place, this tool gives it, and gives it in the shape an agent can consume.

## A container in a third of a second

About a third of a second for `up` when the image is already on the host, and roughly 200 ms for each command afterwards. `up` takes a second more, every time, for a container created with `--keep-cmd`, to see whether its command lasts.

That second figure is dominated by the engine's own `exec`, which costs the same when measured directly on the host. A bare API round trip is an order of magnitude cheaper, so the transport itself adds only tens of milliseconds.

Fast enough that an agent can create a container per task and throw it away, rather than accumulating state it has to reason about.

## A container of its own

By default, commands go to the session container of the host, which any `up` can move. Two agents working on the same host would send commands to each other's container.

Setting `DRC_CONTAINER` once avoids it. `up`, `x`, `sh`, `cp`, `enter` and `rm` then all act on that container, whatever the others do:

```console
$ export DRC_HOST=myhost DRC_CONTAINER=task-42
$ drc up debian
drc-task-42 (docker.io/library/debian) ready on myhost
$ drc x make test
$ drc rm
```

An agent whose commands each start in a new shell passes `--host myhost --container task-42` before the verb of each one instead. Both are needed: without `--host`, the command goes to the remembered host, which another client may have changed.

## Faithful arguments

An agent composes commands programmatically, from strings it did not write. A tool that lets a remote shell re-parse them will eventually corrupt one — silently — and the agent will reason on the result.

```console
$ drc x printf '%s\n' 'a b' 'e$F' '$(hostname)' 'back\slash'
a b
e$F
$(hostname)
back\slash
```

Every one of those arrives as written, because the argument vector travels as a list over the API and no shell ever sees it.

## Separated streams and a real exit code

This is how an agent decides what happened. A tool that merges stdout and stderr, or that returns its own status instead of the command's, makes every decision downstream unreliable.

```console
$ drc sh 'echo OUT; echo ERR >&2; exit 42'
OUT
ERR
$ echo $?
42
```

drc keeps `1` for its own failures, wrong usage included, and `2` when it is run without a verb. With `x` and `sh`, `1` is therefore the only ambiguous value: either the command returned it, or drc failed and says why on stderr. A `2` always comes from the command.

## An output made to be parsed

`drc ls --json` gives the name, image, state and ports of the containers as one JSON document, and `drc status --json` those of the session and the selected one, so an agent does not have to read columns. The [reference](reference.md#json-output) describes the keys.

## Nothing to provision

An agent can be handed the binary and be productive. About a megabyte of it, where the container CLIs it replaces are tens of megabytes each.

There is no local container runtime to install, no daemon to start, no configuration file to write. The remote host needs a container engine and an SSH login, which it either has or does not — `doctor` says which in one command.

## A blast radius that stops at the container

The code an agent writes runs on a machine that is not the one holding your keys, your source tree and your browser sessions. Inside that machine it runs in a container, and `rm` ends it.

Worth knowing: reaching the engine socket means being able to create containers on that host, and a container can be given mounts. Point drc at a host you are willing to lose, not at your production server.

[design.md](design.md) explains what the forwarded socket grants, and why it is a socket file rather than a port.

## The same properties serve scripts

None of this is specific to agents. A CI job or a shell script benefits from the same faithfulness. Agents are simply the users least able to recover from a tool that lies about what happened.
