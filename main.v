// Command drc runs a throwaway container on a remote host over SSH.
//
// Copyright 2026 davlgd
// SPDX-License-Identifier: Apache-2.0
module main

import cli { Command, Flag }
import os

// version is the released version of drc.
const version = '0.2.0'

fn main() {
	mut drc := drc_command()
	// Checked before parsing: `cli` would consume the next argument as the
	// flag's value, and a forgotten host name silently eats the command.
	check_global_flags(os.args[1..]) or { fail(err) }
	check_verb(os.args[1..]) or { fail(err) }
	check_known_flags(os.args[1..]) or { fail(err) }
	drc.setup()
	mut line := [os.args[0]]
	line << spelled_out(os.args[1..])
	drc.parse(line)
}

// drc_command builds the command tree. It is separated from `main` so the
// tests can inspect it without running anything.
fn drc_command() Command {
	mut drc := Command{
		name:          'drc'
		version:       version
		description:   'Run a throwaway container of any Linux distribution on a remote host, over SSH.

Arguments reach the container as an argument vector, so no shell ever parses
them: stdout and stderr stay apart, and exit codes come back intact.'
		// POSIX spelling, so long flags take two dashes as everyone expects.
		posix_mode:    true
		sort_commands: false
		examples:      [
			'drc --host myhost up alpine',
			'drc x cat /etc/os-release',
			'drc sh "apk add --quiet curl && curl -sI example.com | head -1"',
			'drc cp ./build.sh :/tmp/',
			'drc cp :/tmp/report.txt ./',
			'drc --container gnu x cat /etc/os-release',
			'echo "print(1)" | drc x sh -c "cat > /tmp/one.py"',
		]
		learn_more:    'Choosing the host, in order of precedence:
  --host <ssh-host>        for this invocation (also -H, --host=<host>)
  DRC_HOST       for this shell
  last `drc up`  remembered in ~/.drc/current-host

Choosing the container, in order of precedence:
  --container <name>       for this invocation (also --container=<name>)
  DRC_CONTAINER  for this shell
  last `drc up`  the session, shared by everything that uses the host

With one of the first two, `up` leaves the session as it is, only remembers the
host when none is yet. `down` and `doctor` act on the whole host and do not take
`--container`.

Both flags come before the operands. They may sit either side of the verb,
except for `x` (or `exec`) and `sh`: those two forward every argument to the
container, `--host` included, so they have to come before the verb there.

Distributions:
  alpine, debian, ubuntu, fedora, rockylinux and any other Docker Hub
  official image by name; arch, leap and tumbleweed are spelled out for
  you; or give a full reference such as ghcr.io/owner/image:tag.

The host needs SSH access and a container engine socket: rootless Podman,
rootless Docker, or /var/run/docker.sock. Run `drc doctor`
when something does not work: it checks the prerequisites in order and says
what to fix.'
	}

	drc.add_flag(Flag{
		flag:        .string
		name:        'host'
		abbrev:      'H'
		global:      true
		description: 'SSH host running the container engine'
	})
	drc.add_flag(Flag{
		flag:        .string
		name:        'container'
		global:      true
		description: 'Container to act on, instead of the session one'
	})

	// These three are built separately because they have flags of their own, and a
	// flag has to be added to a command, not to a literal.
	mut up := Command{
		name:        'up'
		usage:       '<distro> [name]'
		description: '<distro> [name] — create or restart the container'
		execute:     fn (cmd Command) ! {
			dispatch(cmd, 1, 2, up_action)
		}
	}
	up.add_flag(Flag{
		flag:        .string_array
		name:        'publish'
		abbrev:      'p'
		description: 'Forward a container port here: 8080, 8081:8080 or :8080 (repeatable)'
	})
	up.add_flag(Flag{
		flag:        .bool
		name:        'keep-cmd'
		description: 'Run the own command of the image, such as a service'
	})

	mut list := Command{
		name:        'ls'
		description: 'list the containers drc manages'
		execute:     fn (cmd Command) ! {
			dispatch(cmd, 0, 0, list_action)
		}
	}
	mut status := Command{
		name:        'status'
		description: 'show the tunnel, session, selection and ports'
		execute:     fn (cmd Command) ! {
			dispatch(cmd, 0, 0, status_action)
		}
	}
	json := Flag{
		flag:        .bool
		name:        'json'
		description: 'Print one JSON document, for scripts'
	}
	list.add_flag(json)
	status.add_flag(json)

	drc.add_commands([
		up,
		Command{
			name:          'x'
			alias:         'exec'
			usage:         '<command> [arguments...]'
			description:   '<command>... — run it in the container, verbatim'
			// Everything after `x` belongs to the container, flags included.
			disable_flags: true
			execute:       fn (cmd Command) ! {
				dispatch(cmd, 1, unbounded, exec_action)
			}
		},
		Command{
			name:          'sh'
			usage:         "'<shell line>'"
			description:   "'<line>' — run one quoted shell line in it"
			disable_flags: true
			execute:       fn (cmd Command) ! {
				dispatch(cmd, 1, 1, shell_action)
			}
		},
		Command{
			name:        'cp'
			usage:       '<source> <destination>'
			description: '<src> <dst> — copy; ":" marks the container side'
			execute:     fn (cmd Command) ! {
				dispatch(cmd, 2, 2, copy_action)
			}
		},
		Command{
			name:        'enter'
			description: 'open an interactive shell in it'
			execute:     fn (cmd Command) ! {
				dispatch(cmd, 0, 0, enter_action)
			}
		},
		list,
		status,
		Command{
			name:        'rm'
			usage:       '[name]'
			description: '[name] — remove a container and its anonymous volumes (selected or session)'
			execute:     fn (cmd Command) ! {
				dispatch(cmd, 0, 1, remove_action)
			}
		},
		Command{
			name:        'down'
			description: 'close the SSH tunnels to the host, keeping containers'
			execute:     fn (cmd Command) ! {
				dispatch(cmd, 0, 0, down_action)
			}
		},
		Command{
			name:        'doctor'
			description: 'check the host and explain what to fix'
			execute:     fn (cmd Command) ! {
				dispatch(cmd, 0, 0, doctor_action)
			}
		},
		help_command(),
	])

	// Reached without a verb, since `check_verb` has refused the unknown ones.
	// Without an `execute`, `cli` would answer with a success status, which is
	// wrong for a script.
	drc.execute = fn (cmd Command) ! {
		eprint(cmd.help_message())
		exit(2)
	}

	return drc
}
