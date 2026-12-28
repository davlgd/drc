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
	if misplaced := misplaced_flag(cmd) {
		fail(error(misplaced_message(cmd.full_name(), cmd.usage, misplaced)))
	}
	if cmd.args.len < min || (max != unbounded && cmd.args.len > max) {
		fail(error('usage: ${cmd.full_name()} ${cmd.usage}'))
	}

	host := cmd.flags.get_string('host') or { '' }
	container := cmd.flags.get_string('container') or { '' }
	selection := select_container(container) or { fail(err) }
	selection.check_verb_use(cmd.name) or { fail(err) }
	mut app := new_app(resolve_host(host)) or { fail(err) }
	app.selection = selection
	app.read_flags(cmd)
	code := action(mut app, cmd.args) or { fail(err) }
	exit(code)
}

// read_flags keeps the flags that only some verbs declare. The others leave them empty.
fn (mut a App) read_flags(cmd Command) {
	a.published_ports = cmd.flags.get_strings('publish') or { [] }
	a.keep_cmd = cmd.flags.get_bool('keep-cmd') or { false }
	a.json = cmd.flags.get_bool('json') or { false }
}

// GlobalFlag is a flag that says where a command goes. A value that is missing
// or misread would send it elsewhere, so these flags are checked before `cli`
// parses anything.
struct GlobalFlag {
	spellings   []string
	target      string // what the value names
	value       string // what the flag needs, in an error message
	placeholder string
}

const global_flags = [
	GlobalFlag{
		spellings:   ['--host', '-H']
		target:      'host'
		value:       'an ssh host name'
		placeholder: '<ssh-host>'
	},
	GlobalFlag{
		spellings:   [container_flag]
		target:      'container'
		value:       'a container name'
		placeholder: '<name>'
	},
]!

// global_flag recognises every way to write one of these flags, its value
// attached or not.
fn global_flag(argument string) ?GlobalFlag {
	for flag in global_flags {
		if argument.all_before('=') in flag.spellings {
			return flag
		}
	}
	return none
}

fn is_global_flag(argument string) bool {
	return global_flag(argument) != none
}

// misplaced_flag catches the natural but wrong `drc up alpine --host x`. `cli`
// stops reading flags at the first operand, so a trailing one would silently
// be taken for a container name.
fn misplaced_flag(cmd Command) ?string {
	// Verbs that forward their arguments are exempt: there, `--host` is the
	// container command's business, not ours.
	if cmd.disable_flags {
		return none
	}
	for argument in cmd.args {
		spelling := argument.all_before('=')
		is_own := cmd.flags.any(spelling == '--${it.name}'
			|| (it.abbrev != '' && spelling == '-${it.abbrev}'))
		if is_own || is_global_flag(argument) {
			return spelling
		}
	}
	return none
}

// misplaced_message shows where a misplaced flag goes, with the value that it needs.
fn misplaced_message(verb string, usage string, misplaced string) string {
	value := if flag := global_flag(misplaced) {
		' ${flag.placeholder}'
	} else if misplaced in ['--publish', '-p'] {
		' <port>'
	} else {
		''
	}
	return '${misplaced} must come before the operands, as in `${verb} ${misplaced}${value} ${usage}`'
}

// switches returns the flags of a verb that take no value.
fn switches(verb string) []string {
	mut names := []string{}
	for command in drc_command().commands.filter(it.name == verb) {
		names << command.flags.filter(it.flag == .bool).map(it.name)
	}
	return names
}

// spellings returns every word that calls one of the commands: their names
// and their aliases.
fn spellings(commands []Command) []string {
	mut words := commands.map(it.name)
	words << commands.map(it.alias).filter(it != '')
	return words
}

// verbs returns every word that names a command.
fn verbs() []string {
	mut words := spellings(drc_command().commands)
	// `cli` adds these on its own, but only once it parses the arguments.
	words << ['version', 'man']
	return words
}

// pass_through_verbs returns every word that calls a command which hands all that
// follows to the container.
fn pass_through_verbs() []string {
	return spellings(drc_command().commands.filter(it.disable_flags))
}

// verb_index finds the verb: the first word that is neither a flag nor the
// value of a global flag. In `rm exec`, `exec` is a container.
fn verb_index(arguments []string) ?int {
	for index, argument in arguments {
		before := if index > 0 { arguments[index - 1] } else { '' }
		is_flag_value := is_global_flag(before) && !before.contains('=')
		if !is_flag_value && !argument.starts_with('-') {
			return index
		}
	}
	return none
}

// spelled_out writes in full the short flags that hold their value. For one as short
// as `-p=80` or `-H=a`, the `cli` of V 0.5.3 takes the next argument instead.
fn spelled_out(arguments []string) []string {
	verb := verb_index(arguments) or { arguments.len }
	name := arguments[verb] or { '' }
	mut written := arguments.clone()
	for index, argument in arguments {
		if index > verb && name in pass_through_verbs() {
			// The rest belongs to the container.
			break
		}
		if argument.starts_with('-H=') {
			written[index] = '--host=' + argument.all_after_first('=')
		} else if argument.starts_with('-p=') && index > verb && name == 'up' {
			written[index] = '--publish=' + argument.all_after_first('=')
		}
	}
	return written
}

// check_verb refuses an unknown verb. `cli` skips the words it does not know
// until it finds a command, so that `drc delete rm` would remove the session
// container.
fn check_verb(arguments []string) ! {
	index := verb_index(arguments) or { return }
	if arguments[index] in verbs() {
		return
	}
	// In `drc -p 8080 up`, the mistake is the flag and not its value.
	before := if index > 0 { arguments[index - 1] } else { '' }
	if before.starts_with('-') && !is_global_flag(before) {
		return error('unknown command `${arguments[index]}`, or misplaced flag `${before}` before it (${known_commands()})')
	}
	return error('unknown command `${arguments[index]}` (${known_commands()})')
}

// known_commands lists the commands in an error message.
fn known_commands() string {
	return 'commands: ' + drc_command().commands.map(it.name).join(', ')
}

// resolve_host applies the precedence rule: explicit flag, then environment,
// then the remembered host.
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
		usage:       '[command | agents]'
		description: 'print this text, the help of a command, or `agents`'
		execute:     print_help
	}
}

// agents_page returns what `help agents` prints: the page of the documentation, so that
// there is a single text. A build without `-prod` does not hold it, and reads the file
// of the sources: hence a function, or every command would need them.
fn agents_page() string {
	return $embed_file('docs/agents.md').to_string()
}

// print_help renders the root help, the page for agents, or the help of the one command
// named.
fn print_help(cmd Command) ! {
	root := if cmd.parent != unsafe { nil } { cmd.parent } else { &cmd }

	if cmd.args.len > 0 {
		if cmd.args[0] == 'agents' {
			print(agents_page())
			return
		}
		for sub in root.commands {
			if sub.name == cmd.args[0] || sub.alias == cmd.args[0] {
				print(sub.help_message())
				return
			}
		}
		fail(error('unknown command `${cmd.args[0]}` (${known_commands()})'))
	}
	print(root.help_message())
}

// check_global_flags refuses a `--host` or a `--container` whose value is
// missing, empty, or is really the command the user meant to run. `drc --host
// ls` would otherwise take `ls` for a host name, leave no command behind, and
// print the help screen with no hint of what went wrong. An empty value, as an
// unset variable leaves, would silently act on the host or the container used
// last.
fn check_global_flags(arguments []string) ! {
	pass_through := pass_through_verbs()
	verb := verb_index(arguments) or { -1 }

	for index, argument in arguments {
		if index == verb && argument in pass_through {
			// A verb that forwards its arguments cannot read the flag, and
			// would hand `--host` to the container as a command. Nobody
			// means that.
			next := arguments[index + 1] or { return }
			// Everything else belongs to the container, `--host` included.
			flag := global_flag(next) or { return }
			spelling := next.all_before('=')
			return error('`${argument}` passes everything to the container, ${spelling} included: put it before the verb, as in `drc ${spelling} ${flag.placeholder} ${argument} ...`')
		}
		// The `cli` of V 0.5.3 cuts an attached value at the second `=`, and would
		// publish 8081 alone for `--publish=8081=8080`.
		if verb >= 0 && index > verb && arguments[verb] == 'up'
			&& argument.all_before('=') in ['--publish', '-p']
			&& argument.all_after_first('=').contains('=') {
			return error(publish_usage(argument.all_after_first('=')))
		}
		// That one takes any value other than `true` for `false`.
		if verb >= 0 && index > verb && argument.starts_with('--')
			&& argument[2..].all_before('=') in switches(arguments[verb])
			&& argument.all_after('=') !in [argument, 'true', 'false'] {
			return error('${argument.all_before('=')} takes no value')
		}
		flag := global_flag(argument) or { continue }
		spelling := argument.all_before('=')
		attached := argument != spelling
		if !attached && index + 1 == arguments.len {
			return error('${spelling} needs ${flag.value}')
		}
		value := if attached { argument.all_after_first('=') } else { arguments[index + 1] }
		if value == '' {
			return error('${spelling} needs ${flag.value}, not an empty value')
		}
		// An attached value can only be meant for the flag. The `cli` of V 0.5.3
		// cuts it at the second `=`, and `--container==gnu` would reach drc as
		// no container at all.
		if attached {
			if value.contains('=') {
				return error('${spelling} needs ${flag.value}, not `${value}`')
			}
			continue
		}
		if value in verbs() {
			return error('${spelling} needs ${flag.value}, not `${value}` (for a ${flag.target} with that name, write ${spelling}=${value})')
		}
		if value.starts_with('-') {
			return error('${spelling} needs ${flag.value}, not `${value}`')
		}
	}
}

// cli_flags are those that `cli` adds on its own, but only once it parses the
// arguments.
const cli_flags = ['--help', '-h', '--version', '-v', '--man']!

// check_known_flags refuses what `cli` would refuse before the verb, but always with 1
// for exit code: a flag that drc does not have, and one that is given twice.
fn check_known_flags(arguments []string) ! {
	verb := verb_index(arguments) or { arguments.len }
	mut targets := []string{}
	for index, argument in arguments[..verb] {
		is_value := index > 0 && is_global_flag(arguments[index - 1])
			&& !arguments[index - 1].contains('=')
		if is_value {
			continue
		}
		spelling := argument.all_before('=')
		if flag := global_flag(argument) {
			if flag.target in targets {
				return error('the ${flag.target} is given twice: keep a single ${flag.spellings[0]}')
			}
			targets << flag.target
		} else if spelling !in cli_flags {
			return error('unknown flag `${spelling}` (try `drc help`)')
		} else if spelling != argument {
			return error('${spelling} takes no value')
		}
	}
}

// unknown_result is the exit code of `x` and `sh` when drc fails: the result of the
// command is not known, and `1` would pass for it. `docker run` does the same.
const unknown_result = 125

// failure_code returns the exit code of a failure of drc. It reads the command line
// as typed, since a mistake may be found before the verb is known for sure.
fn failure_code(arguments []string) int {
	words := verbs()
	index := verb_index(arguments) or { arguments.len }
	mut verb := arguments[index] or { '' }
	if verb !in words && index > 0 && arguments[index - 1].starts_with('-')
		&& !is_global_flag(arguments[index - 1]) {
		// The value of a mistyped flag, as in `drc --hots myhost x ls`.
		verb = arguments[index..].filter(it in words)[0] or { '' }
	}
	// The value of a flag may be the verb itself, as in `drc --host x ls`.
	values := arguments[..index].filter(!it.starts_with('-'))
	if verb in pass_through_verbs() || values.any(it in pass_through_verbs()) {
		return unknown_result
	}
	return 1
}

@[noreturn]
fn fail(err IError) {
	eprintln('drc: ${err.msg()}')
	exit(failure_code(os.args[1..]))
}
