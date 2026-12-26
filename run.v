module main

import cli { Command }
import os
import state

// Action is the body of a command, once the host is resolved and its state
// loaded. Returning the exit code keeps `x` able to mirror the container's.
type Action = fn (mut app App, args []string) !int

// unbounded marks a command that takes any number of operands.
const unbounded = -1

// dispatch hands a ready App to an action and turns its result into the
// process exit code. Every command goes through it, so operand checking,
// error reporting and exit status are decided in exactly one place.
//
// Both bounds are checked here rather than leaving the minimum to `cli`: its
// own message has a different shape, and too few operands and too many are
// the same mistake to the person making it.
fn dispatch(cmd Command, min int, max int, action Action) {
	// The misplaced flag is diagnosed first: `drc up alpine --host myhost`
	// also has one operand too many, and saying so would hide the real
	// mistake.
	if misplaced := misplaced_host_flag(cmd) {
		fail(error('${misplaced} must come before the operands, as in `${cmd.full_name()} ${misplaced} <ssh-host> ${cmd.usage}`'))
	}
	if cmd.args.len < min || (max != unbounded && cmd.args.len > max) {
		fail(error('usage: ${cmd.full_name()} ${cmd.usage}'))
	}

	host := cmd.flags.get_string('host') or { '' }
	mut app := new_app(resolve_host(host)) or { fail(err) }
	// Only `up` declares this flag; everywhere else the list is empty.
	app.published_ports = cmd.flags.get_ints('publish') or { [] }
	code := action(mut app, cmd.args) or { fail(err) }
	exit(code)
}

// misplaced_host_flag catches the natural but wrong `drc up alpine --host
// x`. `cli` stops reading flags at the first operand, so a trailing one would
// silently be taken for a container name.
fn misplaced_host_flag(cmd Command) ?string {
	// Verbs that forward their arguments are exempt: there, `--host` is the
	// container command's business, not ours.
	if cmd.disable_flags {
		return none
	}
	for argument in cmd.args {
		if argument in ['--host', '-H'] || argument.starts_with('--host=') {
			return argument.all_before('=')
		}
	}
	return none
}

// resolve_host applies the precedence rule: explicit flag, then environment,
// then the host remembered by the last `up`.
fn resolve_host(flag_value string) string {
	if flag_value != '' {
		return flag_value
	}
	from_env := os.getenv('DRC_HOST')
	if from_env != '' {
		return from_env
	}
	return state.current_host()
}

// help_command replaces the one `cli` would add on its own.
//
// The default prints nothing for a root command invoked without arguments:
// `print_help_for_command` only handles a named sub-command or a command with
// a parent. Registering ours first pre-empts it, and `--help` reaches it too,
// since `execute_help` looks the `help` command up by name.
fn help_command() Command {
	return Command{
		name:        'help'
		usage:       '[command]'
		description: 'print this text, or the help of one command'
		execute:     print_help
	}
}

// print_help renders the root help, or the help of the one command named.
//
// It is a named function rather than a closure because `v fmt` collapses a
// closure body onto a single line here, which the CI would then freeze.
fn print_help(cmd Command) ! {
	root := if cmd.parent != unsafe { nil } { cmd.parent } else { &cmd }

	if cmd.args.len > 0 {
		for sub in root.commands {
			if sub.name == cmd.args[0] || sub.alias == cmd.args[0] {
				print(sub.help_message())
				return
			}
		}
		fail(error('unknown command `${cmd.args[0]}`'))
	}
	print(root.help_message())
}

// check_host_argument refuses a `--host` whose value is missing or is really
// the command the user meant to run. `drc --host ls` would otherwise take
// `ls` for a host name, leave no command behind, and print the help screen
// with no hint of what went wrong.
fn check_host_argument(arguments []string) ! {
	root := drc_command()
	verbs := root.commands.map(it.name)
	// Everything after `x` or `sh` belongs to the container, `--host`
	// included, so the scan stops there.
	pass_through := root.commands.filter(it.disable_flags).map(it.name)

	for index, argument in arguments {
		if argument in pass_through {
			// A verb that forwards its arguments cannot read the flag, and
			// would hand `--host` to the container as a command. Nobody
			// means that.
			if index + 1 < arguments.len && arguments[index + 1] in ['--host', '-H'] {
				return error('`${argument}` passes everything to the container, --host included: put it before the verb, as in `drc --host <ssh-host> ${argument} ...`')
			}
			return
		}
		if argument !in ['--host', '-H'] {
			continue
		}
		if index + 1 == arguments.len {
			return error('${argument} needs an ssh host name')
		}
		value := arguments[index + 1]
		if value.starts_with('-') || value in verbs {
			return error('${argument} needs an ssh host name, not `${value}`')
		}
	}
}

// up_execute is a named function rather than a closure because `v fmt`
// collapses a closure body onto one line inside a struct literal.
fn up_execute(cmd Command) ! {
	dispatch(cmd, 1, 2, up_action)
}

@[noreturn]
fn fail(err IError) {
	eprintln('drc: ${err.msg()}')
	exit(1)
}
