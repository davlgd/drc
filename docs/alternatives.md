# Other ways to reach a remote container engine

drc is not the first tool to drive a container engine on another machine — it is a solved problem several times over. This page says what the alternatives do, where each one hurts, and where this one loses to them.

## `ssh host podman exec …`

The obvious one, and the reason this project exists. SSH flattens its arguments into a **remote shell**, which then splits on `;`, expands `$VAR` and globs. Part of your command runs on the host instead of in the container, and the exit code you read is the remote shell's:

```console
$ ssh myhost podman exec ctr sh -c 'echo OUT; echo ERR >&2; exit 42'
             # an empty line: the container only ran `echo`
ERR          # printed by the host's shell, not by the container
$ echo $?
42           # the host's shell exit code, not the command's
```

Nothing to install, works everywhere — and quietly wrong the moment your command contains a character a shell cares about.

## `DOCKER_HOST=ssh://host` or `docker context`

The Docker CLI speaks to a remote engine over SSH, and Podman implements the Docker API, so this works. Argument passing is correct — the CLI sends an argument vector over the API.

The cost is latency: the Docker CLI opens a **new SSH connection per API call**, and `exec` makes two. Measured against the host used to develop this tool, one `docker --context … exec` took **over ten seconds**, against about a fifth of one here.

It also requires the Docker CLI on your machine, some forty megabytes against about one here, which you may not otherwise want.

## `ssh -L` plus `DOCKER_HOST`, by hand

Forward the socket yourself, point `DOCKER_HOST` at it, use the Docker CLI. This is fast, and it is essentially what drc does under the hood — you just do the plumbing, the cleanup and the lifecycle yourself.

Perfectly reasonable if you only ever target one host and remember to close the tunnel.

## Podman remote and `podman system connection`

Podman's own answer, and a good one: `podman --remote` with a connection registered against `ssh://`. If you already live in Podman's ecosystem, use it. It is more complete than this tool will ever be — pods, volumes, generate/play kube, the lot.

Two differences: it uses one SSH connection per command like the Docker CLI, and it gives you Podman's whole surface rather than a small, predictable one.

## Distrobox, toolbx

Different problem. They give you a container that feels like your own machine, with your home directory mounted. Excellent for "I need an Arch shell"; not aimed at scripted, non-interactive command execution on a remote host.

## DevPod, devcontainers, Coder

Much bigger tools, aimed at reproducible development environments with editor integration. If you want a devcontainer, use those; this is a hundred times smaller and does one thing.

## Incus, LXD

System containers with their own init and SSH server. If what you want is a machine rather than a process, these are the right answer, and plain `ssh` then works with no tool in between. The trade-off is that they are a second piece of infrastructure to run and maintain.

## Where drc fits

### Disposable infrastructure for AI agents

This is the case it was built for. An agent that writes code needs somewhere to run it that is not your laptop: a place to compile against another distribution, install a package tree it should not install on your machine, or run a test suite as root.

Everything an agent needs from such a place, this tool gives it, and gives it in the shape an agent can consume:

- **A container in under a second**, of whatever distribution the task calls for, thrown away when it is done.
- **Faithful arguments.** An agent composes commands programmatically, from strings it did not write. A tool that lets a remote shell re-parse them will eventually corrupt one, silently, and the agent will reason on the result.
- **Separated stdout and stderr, and a real exit code.** This is how an agent decides what happened. A tool that merges the streams or returns its own status makes every decision downstream unreliable.
- **Nothing to install**, on either side — so an agent can be handed the binary and be productive, without a provisioning step it has to get right.
- **A blast radius that stops at the container**, on a machine that is not the one holding your keys and your source tree.

The same properties serve a CI job or a shell script; agents are simply the users least able to recover from a tool that lies about what happened.

### More generally

It is worth using when **all** of these are true:

- you want to run commands, not to live in a shell;
- something automated is calling it — a script, a CI job, an agent — so faithful arguments, separated streams and honest exit codes matter more than features;
- you would rather not install a container CLI locally, or cannot: `docker` and `podman` are tens of megabytes each, this is about one;
- ~200 ms per command is worth caring about.

And it is worth being explicit about **where it loses**:

| | drc | what beats it |
| --- | --- | --- |
| Engines | Podman and Docker | equal |
| Scope | ten commands | `podman --remote` gives you the entire API |
| Platforms | Unix only, and the host must be Linux | the Docker CLI runs anywhere |
| Interactive use | `enter` shells out to `ssh -t`; it is not the point | Distrobox is far nicer to live in |
| Orchestration | none: one container, no compose, no pods, no volumes | Compose, Kubernetes, Incus |
| Maturity | version 0.3.0 | everything above is older than this file |

Where it wins, it wins on the same three things throughout: nothing to install, arguments that arrive as written, and one SSH connection for a whole session rather than one per call.

If you need any of the right-hand column, take the right-hand column. This tool is small on purpose.
