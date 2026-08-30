# Development

V 0.5.2 or later. No dependencies to fetch.

```console
$ v .              # debug build
$ v -prod .        # optimised build
$ v test .
$ v fmt -verify . && v vet .
```

Run `v -prod .` as well as `v test .` before pushing: the tests exercise the pure decisions, the archive format and the engine's guards, and a compile error in the command tree would not show up in the test summary alone.

## Layout

| Directory | What lives there |
| --- | --- |
| root | the command line: the command tree, dispatch, and the actions behind each verb |
| `engine/` | the HTTP client for the Docker Engine API — containers, exec, archives. Engine-neutral: exercised against Podman 5.4.2 and Docker 29.7.2 |
| `tunnel/` | the ssh child process, the forwarded socket, and the sweep that reclaims tunnels a lost state file left behind |
| `state/` | what is remembered between invocations, in `~/.drc` |
| `ustar/` | a tar writer, because V's `archive.tar` reads archives but does not write them |

## Notes for contributors

The command line is built on V's standard `cli` module, in POSIX mode so long flags take two dashes. The `help` command is registered by the project rather than left to the default, because the built-in one prints nothing for a root command invoked without arguments.

Two functions are named rather than inline closures — `print_help` and `up_execute` — because `v fmt` collapses a closure body onto a single line inside a struct literal, and CI verifies formatting.

## CI

GitHub Actions runs formatting, vetting, tests and an optimised build on Linux and macOS, against the latest V. Publishing a release builds binaries for linux/x86_64, linux/aarch64 and darwin/arm64, with SHA-256 and SHA-512 sums.

`v vet` exits 0 even when it prints an error, so the CI step tests its output rather than its status.
