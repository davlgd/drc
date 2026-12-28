# Development

V 0.5.3 or later. No dependencies to fetch.

```bash
v .              # debug build, which needs the sources for `drc help agents`
v -prod .        # optimised build
v test .
v fmt -verify . && v vet .
```

Run `v -prod .` as well as `v test .` before pushing: the tests exercise the pure decisions, the archive format, the engine's guards, and the commands that change ports against a fake ssh and a fake engine, and a compile error in the command tree would not show up in the test summary alone. The fake ssh needs `sh` and `perl`.

## Layout

| Directory | What lives there |
| --- | --- |
| root | the command line: the command tree, dispatch, and the actions behind each verb |
| `engine/` | the HTTP client for the Docker Engine API — containers, exec, archives. Engine-neutral: exercised against Podman 5.4.2 and Docker 29.7.2 |
| `tunnel/` | the ssh child process, the forwarded socket and ports, and the sweep that reclaims tunnels a lost state file left behind |
| `state/` | what is remembered between invocations, in `~/.drc` |
| `ustar/` | a tar writer, because V's `archive.tar` reads archives but does not write them |
| `skills/` | a skill that tells coding agents when to use drc, and to run `drc help agents` for the rest |

## Notes for contributors

The command line is built on V's standard `cli` module, in POSIX mode so long flags take two dashes. The `help` command is registered by the project rather than left to the default, because the built-in one prints nothing for a root command invoked without arguments.

## CI

GitHub Actions checks each pull request, and `main` after each merge.

On `main`, it looks at all that changed since the last commit that passed.

- A change to a Markdown file, or to the settings of these checks, starts the Markdown checks.
- So does a file that is deleted or renamed, since a link may lead to it.
- A change to any other file starts the code checks. So does `docs/agents.md`, which `drc help agents` prints.
- A change to `ci.yml` starts everything, and so does a change that GitHub cannot list.

The checks are:

- **Markdown:** [markdownlint](https://github.com/DavidAnson/markdownlint) for the syntax, and [Better README](https://github.com/davlgd/better-readme) for the links and the content
- **Code:** formatting, vetting, tests and an optimised build, on Linux and macOS, with the latest V
- **Binary:** it refuses a wrong command, host or container, follows a selected container, has the right exit codes, and holds the page for agents
- **Oldest version:** the tests, the build and the page for agents, with V 0.5.3

To check the Markdown files yourself, clone Better README next to this repository, at the `COMMIT` that `ci.yml` gives:

```bash
npx markdownlint-cli2@0.25.0 '**/*.md'
node ../better-readme/bin/betterreadme.mjs --fail-on warning .
```

`v vet` exits 0 even when it prints an error, so the CI step tests its output rather than its status.

Publishing a release builds binaries for linux/x86_64, linux/aarch64 and darwin/arm64, with SHA-256 and SHA-512 sums.
