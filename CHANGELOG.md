# Changelog

## 0.1.0

Initial public release.

- Run a throwaway container of any Linux distribution on a remote host over SSH, and send it commands with no shell in the way: arguments are passed as an argument vector, stdout and stderr stay apart, exit codes come back intact.
- Transport is an SSH-forwarded Unix socket in `~/.drc`, so the remote engine is reachable by its owner and nobody else on the machine.
- `up`, `x`, `sh`, `cp`, `enter`, `ls`, `status`, `rm`, `down`, `doctor`.
- No third-party dependencies.
