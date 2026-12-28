# Working on drc

drc runs throwaway containers on a remote host, through the engine's HTTP API over an SSH-forwarded Unix socket. It is written in V, with no third-party dependency.

Read [docs/development.md](docs/development.md) for the layout and [docs/design.md](docs/design.md) for the reasons behind the transport. [HANNIBAL.md](HANNIBAL.md) lists the guarantees every change must keep: pull requests are reviewed against it.

## Before each push

CI runs these on Linux and macOS, with the latest V:

```bash
v fmt -verify .
v vet .               # must print nothing: it exits 0 even on errors
v test .
v -prod . -o drc      # v test does not compile the command tree
```

- Test each behaviour you change, and make sure the test fails without the change. Unit tests need neither SSH nor an engine: extract the decision into a pure function rather than leaving it untested.
- Update what the change makes wrong: `README.md`, `docs/`, the help text in `main.v`, and `docs/limitations.md` when a limitation appears or goes away.
- After a change to a Markdown file, run the [checks of these files](docs/development.md#ci) too.
- Do not bump the version, tag or publish a release unless asked.

## Trying it on a real host

Only use a host your owner gave you for this. Give drc its own state instead of sharing the `~/.drc` of your owner, and its own container, and always clean up, even after a failure. The state of drc follows `HOME`. Run it all in one shell: with `scratch` unset, drc would write its state in the current directory. `scratch` is in `/tmp` because the path of a socket is limited to 87 characters, and its random end makes the name of the container unique.

```bash
scratch=$(mktemp -d /tmp/drc.XXXXXX)
export DRC_HOST=myhost
export DRC_CONTAINER="agent-${scratch##*.}"
HOME=$scratch ./drc up alpine
HOME=$scratch ./drc x cat /etc/alpine-release </dev/null
HOME=$scratch ./drc rm
HOME=$scratch ./drc down
rm -r "$scratch"
```

Redirect standard input from `/dev/null` for `x` and `sh`: drc forwards it when it is not a terminal, and a command that reads it waits for it to close. Put a timeout on commands, since a wedged engine hangs drc.

## Pull requests

Work on a branch of this repository, not a fork: Hannibal does not review forks. Keep one topic per pull request, and say in its description what changes for the user and what you tested, including what you could not test on a real engine.

After each push to a pull request, wait for the verdict of Hannibal, which comes once CI is green. Set `PR` to the number of the pull request:

```bash
for _ in {1..18}; do state=$(gh pr checks "$PR" --json name,state --jq '.[] | select(.name == "hannibal").state'); [[ "$state" =~ ^(SUCCESS|FAILURE|ACTION_REQUIRED|CANCELLED)$ ]] && break; sleep 30; done; echo "${state:-MISSING}"
```

It gives up after nine minutes, so that you keep control. Run it again while it prints anything other than these:

- `SUCCESS`: merge once the other checks pass too, with `gh pr merge --match-head-commit <sha>` so that only the reviewed commit is merged.
- `FAILURE`: read the last review and its comments. For each `high` or `medium` finding, check the claim first. If it is right, fix it. If it is wrong, or not worth fixing, say why in its thread with facts from the code. Push all the fixes at once, then wait again. If you only answered, comment `/hannibal review`, wait for the 👀 reaction, then wait again.
- `ACTION_REQUIRED`: stop, and tell your owner what has to be decided.
- `CANCELLED`: CI failed, or a newer commit replaced this one. Fix CI, or wait for the verdict on the newer commit.

Never treat a missing check as a success. If there is still no verdict an hour after CI passed, stop and tell your owner: Hannibal may not be running.

Never weaken a test, the CI or `HANNIBAL.md` to get a success. If a finding can only be settled by giving up one of the guarantees, that is a decision for your owner.
