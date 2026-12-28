module main

import cli { Command, Flag }
import net.unix
import os
import state
import time
import v.vmod

// These cover the pure decisions: what an image name expands to, what a
// container ends up called, and the shape of the command tree.
fn test_short_names_get_the_official_registry() {
	assert qualify_image('alpine') == 'docker.io/library/alpine'
	assert qualify_image('fedora') == 'docker.io/library/fedora'
}

fn test_aliases_are_spelled_out() {
	assert qualify_image('arch') == 'docker.io/library/archlinux'
	assert qualify_image('leap') == 'docker.io/opensuse/leap'
	assert qualify_image('tumbleweed') == 'docker.io/opensuse/tumbleweed'
}

fn test_an_owner_without_a_registry_gets_docker_hub() {
	assert qualify_image('opensuse/leap') == 'docker.io/opensuse/leap'
}

fn test_a_full_reference_is_left_alone() {
	assert qualify_image('ghcr.io/owner/image:tag') == 'ghcr.io/owner/image:tag'
	assert qualify_image('localhost/built:latest') == 'localhost/built:latest'
	assert qualify_image('registry:5000/team/app') == 'registry:5000/team/app'
}

fn test_container_names_are_derived_from_the_last_segment() {
	assert container_name('docker.io/library/alpine')! == 'drc-alpine'
	assert container_name('ghcr.io/owner/build:v2')! == 'drc-build'
}

fn test_a_reference_that_yields_an_unusable_name_is_refused() {
	// A digest or a trailing slash would otherwise create a container that
	// `enter` later refuses to open.
	for reference in ['ghcr.io/o/img@sha256:abc', 'foo/'] {
		container_name(reference) or { continue }
		assert false, '${reference} should have been refused'
	}
}

fn test_a_forgotten_host_value_is_caught_before_parsing() {
	// `drc --host ls` would otherwise take `ls` for a host name and print
	// the help screen with no explanation.
	forgotten := [
		['--container', 'ls'],
		['--container', 'x', 'ls'],
		['--container', '--host', 'myhost', 'ls'],
		['--host', 'myhost', '--container'],
		['--host', 'ls'],
		['-H', 'up', 'alpine'],
		['--host', 'exec', 'ls'],
		['--host', 'version'],
		['--host', 'man'],
		['--host', '-v', 'ls'],
		['--host'],
	]
	for arguments in forgotten {
		check_global_flags(arguments) or { continue }
		assert false, '${arguments} should have been refused'
	}
}

fn test_an_empty_host_does_not_fall_back_to_another_one() {
	// `drc --host "$HOST" rm` with HOST unset would otherwise remove a
	// container on the host used last.
	for flag in [['--host', ''], ['-H', ''], ['--host='], ['-H='], ['--container', ''],
		['--container=']] {
		for verb in ['rm', 'x'] {
			mut arguments := flag.clone()
			arguments << verb
			check_global_flags(arguments) or {
				assert err.msg().contains('empty')
				continue
			}
			assert false, '${arguments} should have been refused'
		}
		mut arguments := ['rm']
		arguments << flag
		check_global_flags(arguments) or { continue }
		assert false, '${arguments} should have been refused'
	}
}

// parsed returns what the action of a verb would receive for these arguments.
fn parsed(arguments []string) App {
	mut drc := drc_command()
	for mut command in drc.commands {
		if command.flags.len > 0 {
			command.execute = fn (cmd Command) ! {
				mut app := App{}
				app.read_flags(cmd)
				os.setenv('DRC_TEST_UP', [cmd.flags.get_string('host')!, cmd.args.join(' '),
					app.published_ports.join(' '), app.json.str(), app.keep_cmd.str()].join(','), true)
			}
		}
	}
	os.unsetenv('DRC_TEST_UP')
	drc.setup()
	mut line := ['drc']
	line << spelled_out(arguments)
	drc.parse(line)
	seen := os.getenv('DRC_TEST_UP').split(',')
	return App{
		host:            seen[0]
		published_ports: seen[2].fields()
		json:            seen[3] == 'true'
		keep_cmd:        seen[4] == 'true'
		selection:       Selection{
			name: seen[1]
		}
	}
}

fn test_the_flags_of_up_reach_it() {
	for arguments in [
		['-H=a', 'up', '--publish', '8081:8080', '-p', ':80', 'alpine', 'b'],
		['--host', 'a', 'up', '-p=8081:8080', '-p=:80', 'alpine', 'b'],
		['up', '-H=a', '--publish=8081:8080', '--publish=:80', 'alpine', 'b'],
	] {
		app := parsed(arguments)
		assert app.host == 'a', arguments.str()
		assert app.published_ports == ['8081:8080', ':80'], arguments.str()
		assert app.selection.name == 'alpine b', arguments.str()
		assert !app.keep_cmd
	}
}

fn test_keep_cmd_reaches_up() {
	app := parsed(['--host', 'a', 'up', '--keep-cmd', 'nginx'])
	assert app.keep_cmd
	assert app.selection.name == 'nginx'
}

fn test_what_belongs_to_the_container_is_not_spelled_out() {
	for verb in ['x', 'exec', 'sh'] {
		assert spelled_out(['-H=a', verb, '-H=b', '-p=80']) == ['--host=a', verb, '-H=b', '-p=80']
	}
	assert spelled_out(['cp', '-p=80']) == ['cp', '-p=80']
	assert spelled_out([]) == []
}

fn test_ls_and_status_can_print_json() {
	for command in drc_command().commands {
		assert command.flags.any(it.name == 'json') == (command.name in ['ls', 'status']), command.name
	}
	for verb in ['ls', 'status'] {
		check_global_flags(['--host', 'myhost', verb, '--json'])!
		check_global_flags([verb, '--json=true'])!
		check_global_flags([verb, '--json=false'])!
		assert parsed(['--host', 'a', verb, '--json']).json
		assert parsed(['--host', 'a', verb, '--json=true']).json
		assert !parsed(['--host', 'a', verb, '--json=false']).json
		assert !parsed(['--host', 'a', verb]).json
		// The `cli` of V 0.5.3 would print the text output.
		for value in ['', '1', 'yes', 'TRUE'] {
			mut message := ''
			check_global_flags([verb, '--json=${value}']) or { message = err.msg() }
			assert message.contains('--json takes no value'), value
		}
	}
	check_global_flags(['x', 'ls', '--json=1'])!
	assert switches('up') == ['keep-cmd']
	check_global_flags(['up', '--publish=8081:80', '--keep-cmd', 'alpine'])!
	check_global_flags(['up', '--keep-cmd=true', 'alpine'])!
	for value in ['', '1', 'yes', 'TRUE'] {
		mut message := ''
		check_global_flags(['up', '--keep-cmd=${value}', 'alpine']) or { message = err.msg() }
		assert message.contains('--keep-cmd takes no value'), value
	}
}

fn test_the_flags_of_a_verb_reach_it() {
	mut app := App{}
	app.read_flags(Command{
		flags: [Flag{
			flag:          .bool
			name:          'keep-cmd'
			default_value: ['true']
		}, Flag{
			flag:          .bool
			name:          'json'
			default_value: ['true']
		}, Flag{
			flag:          .string_array
			name:          'publish'
			default_value: ['8080', ':80']
		}]
	})
	assert app.keep_cmd
	assert app.json
	assert app.published_ports == ['8080', ':80']
	app.read_flags(Command{})
	assert !app.keep_cmd && !app.json && app.published_ports == []
}

fn test_a_flag_after_the_operands_is_not_a_name() {
	// `drc up alpine --keep-cmd` would create `drc---keep-cmd`.
	for command in drc_command().commands.filter(it.name in ['up', 'ls', 'status']) {
		for flag in command.flags {
			for spelling in ['--${flag.name}', '--${flag.name}=x'] {
				misplaced := misplaced_flag(Command{ ...command, args: ['alpine', spelling] }) or { '' }
				assert misplaced == '--${flag.name}'
			}
		}
	}
	up := drc_command().commands.filter(it.name == 'up')[0]
	assert misplaced_flag(Command{ ...up, args: ['alpine', '-p'] })? == '-p'
	assert misplaced_flag(Command{ ...up, args: ['alpine', 'keep-cmd'] }) == none

	for flag, example in {
		'--keep-cmd':  '--keep-cmd <distro>'
		'--publish':   '--publish <port> <distro>'
		'-p':          '-p <port> <distro>'
		'--host':      '--host <ssh-host> <distro>'
		'--container': '--container <name> <distro>'
	} {
		assert misplaced_message('drc up', up.usage, flag).contains('`drc up ${example}'), flag
	}
}

fn test_a_mistyped_mapping_is_not_cut() {
	// The `cli` of V 0.5.3 would publish 8081 alone.
	for flag in ['--publish', '-p'] {
		mut message := ''
		check_global_flags(['--host', 'myhost', 'up', '${flag}=8081=8080', 'alpine']) or {
			message = err.msg()
		}
		assert message.contains('not `8081=8080`'), flag
		check_global_flags(['up', '${flag}=8081:8080', 'alpine'])!
		// These belong to the container.
		check_global_flags(['x', 'tool', '${flag}=a=b'])!
	}
}

fn test_a_host_named_like_a_verb_can_be_attached() {
	mut message := ''
	check_global_flags(['--host', 'exec', 'ls']) or { message = err.msg() }
	assert message.contains('write --host=exec')
	check_global_flags(['--host=exec', 'ls'])!
	check_global_flags(['--container', 'exec', 'ls']) or { message = err.msg() }
	assert message.contains('write --container=exec')
	check_global_flags(['--container=exec', 'ls'])!
	check_global_flags(['-H=exec', 'ls'])!
}

fn test_an_operand_named_like_a_verb_is_not_the_verb() {
	// `misplaced_flag` has the right message for these.
	for name in ['x', 'exec', 'sh'] {
		check_global_flags(['rm', name, '--host', 'myhost'])!
		check_global_flags(['up', 'alpine', name, '--host=myhost'])!
		// Nor when the verb is mistyped, which `check_verb` reports.
		check_global_flags(['remove', name, '--host', 'myhost'])!
		check_global_flags(['--host', 'myhost', 'remove', name, '--host', 'myhost'])!
	}
}

fn test_an_unknown_verb_does_not_run_the_next_known_one() {
	// `cli` alone would remove the session container for `drc delete rm`.
	for arguments in [['delete', 'rm'], ['remove', 'x', 'ls'], ['--host', 'myhost', 'delete', 'rm'],
		['--host=myhost', 'delete', 'rm'], ['--container', 'gnu', 'delete', 'rm'], ['', 'rm']] {
		mut message := ''
		check_verb(arguments) or { message = err.msg() }
		assert message.contains('unknown command'), '${arguments} should have been refused'
	}
}

fn test_a_misplaced_flag_is_named_rather_than_its_value() {
	for flag in ['-p', '--publish', '--hots'] {
		mut message := ''
		check_verb([flag, '8080', 'up', 'alpine']) or { message = err.msg() }
		assert message == 'unknown command `8080`, or misplaced flag `${flag}` before it (${known_commands()})'
	}
	for arguments in [['delete'], ['--host=myhost', 'delete']] {
		mut message := ''
		check_verb(arguments) or { message = err.msg() }
		assert message == 'unknown command `delete` (commands: up, x, sh, cp, enter, ls, status, rm, down, doctor, help)'
	}
}

fn test_the_host_comes_from_the_flag_then_the_variable_then_the_last_up() {
	home := os.getenv('HOME')
	host := os.getenv_opt('DRC_HOST')
	root := os.join_path(os.temp_dir(), 'drc${os.getpid()}-home')
	os.mkdir_all(root)!
	os.setenv('HOME', root, true)
	defer {
		os.setenv('HOME', home, true)
		if value := host {
			os.setenv('DRC_HOST', value, true)
		} else {
			os.unsetenv('DRC_HOST')
		}
		os.rmdir_all(root) or {}
	}
	// Nothing below may touch the real state.
	assert os.home_dir() == root
	state.set_current_host('remembered')!
	os.setenv('DRC_HOST', 'variable', true)
	assert resolve_host('flag') == 'flag'
	assert resolve_host('') == 'variable'
	// Empty counts as unset.
	os.setenv('DRC_HOST', '', true)
	assert resolve_host('') == 'remembered'
}

fn test_every_known_verb_is_accepted() {
	for verb in ['up', 'x', 'exec', 'sh', 'cp', 'enter', 'ls', 'status', 'rm', 'down', 'doctor',
		'help', 'version', 'man'] {
		check_verb([verb])!
		check_verb(['--host', 'myhost', verb, 'operand'])!
		check_verb(['-H=myhost', verb])!
		check_verb(['--container', 'gnu', '--host', 'myhost', verb])!
	}
	// No verb at all gets the help screen.
	for arguments in [[]string{}, ['--help'], ['--version'], ['--host', 'myhost']] {
		check_verb(arguments)!
	}
}

fn test_arguments_meant_for_the_container_are_left_alone() {
	// Everything after `x` belongs to the container, --host included.
	for verb in ['x', 'exec', 'sh'] {
		check_global_flags([verb, 'echo', '--host'])!
		check_global_flags([verb, 'echo', '--host', '-v'])!
		check_global_flags([verb, 'echo', '--host=other'])!
		check_global_flags(['--host', 'myhost', verb, 'echo'])!
	}
	check_global_flags(['--host', 'myhost', 'up', 'alpine'])!
	// `sh` has no alias, which does not make an empty argument one.
	check_global_flags(['', '--host', 'myhost'])!
	// An empty operand of the command is no concern of the flag.
	check_global_flags(['x', 'echo', '--host', ''])!
}

fn test_a_host_flag_right_after_a_pass_through_verb_is_refused() {
	// `drc x --host myhost echo hi` cannot work: x hands every argument to
	// the container, so `--host` would be run as a command in there.
	for verb in ['x', 'exec', 'sh'] {
		for flag in [['--host', 'myhost'], ['-H', 'myhost'], ['--host=myhost'], ['-H=myhost'],
			['--container', 'gnu'], ['--container=gnu']] {
			mut arguments := [verb]
			arguments << flag
			arguments << 'echo'
			check_global_flags(arguments) or {
				assert err.msg().contains('before the verb')
				continue
			}
			assert false, '${arguments} should have been refused'
		}
		// The value of a first flag is not the verb.
		mut message := ''
		check_global_flags(['--host', 'myhost', verb, '--host', 'other']) or { message = err.msg() }
		assert message.contains('before the verb')
	}
}

fn test_only_the_pass_through_verbs_forward_their_flags() {
	for command in drc_command().commands {
		expected := command.name in ['x', 'sh']
		assert command.disable_flags == expected, '${command.name}: disable_flags is wrong'
	}
}

fn test_a_supplied_name_is_brought_under_the_prefix() {
	assert managed_name('scratch')! == 'drc-scratch'
	// An already-prefixed name is accepted as is, so `rm` can take what `ls`
	// printed.
	assert managed_name('drc-scratch')! == 'drc-scratch'
}

fn test_names_that_a_shell_would_interpret_are_refused() {
	// The last ones are mistyped flags, or flags that the verb does not have.
	for hostile in ['a;id', 'a b', 'a\$(id)', 'a|b', '"q"', '', 'drc-', '--keep_cmd', '-p8080',
		'-'] {
		managed_name(hostile) or { continue }
		assert false, 'container name ${hostile} should have been refused'
	}
}

fn test_a_trailing_host_flag_is_detected() {
	// `drc up alpine --host myhost`: cli stops reading flags at the first
	// operand, so this one would be taken for a container name.
	for spelling in ['--host', '-H', '--host=myhost', '-H=myhost', '--container', '--container=gnu'] {
		flag := misplaced_flag(Command{ args: ['alpine', spelling, 'myhost'] }) or {
			assert false, '${spelling} should have been detected'
			return
		}
		assert flag == spelling.all_before('=')
	}
}

fn test_ordinary_operands_are_not_mistaken_for_the_flag() {
	if flag := misplaced_flag(Command{ args: ['alpine', 'scratch'] }) {
		assert false, 'nothing should have been flagged, got ${flag}'
	}
}

fn test_every_command_is_documented() {
	for command in drc_command().commands {
		assert command.description != '', '${command.name} has no description'
	}
}

fn test_the_expected_verbs_are_registered() {
	names := drc_command().commands.map(it.name)
	for expected in ['up', 'x', 'sh', 'cp', 'enter', 'ls', 'status', 'rm', 'down', 'doctor', 'help'] {
		assert expected in names, '${expected} is missing from the command tree'
	}
}

fn test_verbs_that_forward_their_arguments_do_not_read_flags() {
	// Everything after `x` and `sh` belongs to the container, --host included.
	for command in drc_command().commands {
		if command.name in ['x', 'sh'] {
			assert command.disable_flags, '${command.name} must not parse flags'
		}
	}
}

fn test_the_flags_checked_before_parsing_are_the_global_ones() {
	mut declared := []string{}
	for flag in drc_command().flags {
		assert flag.global, '--${flag.name} must be inherited by every command'
		declared << '--${flag.name}'
		if flag.abbrev != '' {
			declared << '-${flag.abbrev}'
		}
	}
	mut checked := []string{}
	for flag in global_flags {
		checked << flag.spellings
	}
	assert checked == declared
	assert checked == ['--host', '-H', '--container']
}

fn test_the_container_comes_from_the_flag_then_the_variable_then_the_session() {
	saved := os.getenv_opt(container_variable)
	defer {
		if value := saved {
			os.setenv(container_variable, value, true)
		} else {
			os.unsetenv(container_variable)
		}
	}
	mut app := App{
		host: 'myhost'
	}
	app.state.container = 'drc-session'

	os.setenv(container_variable, 'variable', true)
	app.selection = select_container('flag')!
	assert app.selection == Selection{'drc-flag', '--container'}
	assert app.target_container()! == 'drc-flag'
	app.selection = select_container('')!
	assert app.selection == Selection{'drc-variable', 'DRC_CONTAINER'}
	assert app.target_container()! == 'drc-variable'

	// Empty counts as unset.
	os.setenv(container_variable, '', true)
	app.selection = select_container('')!
	assert app.target_container()! == 'drc-session'

	// An unusable name must not fall back to the session.
	for name in ['a;id', 'drc-'] {
		os.setenv(container_variable, name, true)
		mut message := ''
		select_container('') or { message = err.msg() }
		assert message.starts_with('DRC_CONTAINER: '), name
		select_container(name) or { message = err.msg() }
		assert message.starts_with('--container: '), name
	}
}

fn test_an_operand_names_the_container_unless_a_flag_contradicts_it() {
	none_selected := Selection{}
	flag := Selection{'drc-gnu', container_flag}
	variable := Selection{'drc-gnu', container_variable}
	assert none_selected.named([])! == ''
	assert none_selected.named(['other'])! == 'drc-other'
	for selection in [flag, variable] {
		assert selection.named([])! == 'drc-gnu'
		assert selection.named(['gnu'])! == 'drc-gnu'
	}
	assert variable.named(['other'])! == 'drc-other'
	mut message := ''
	flag.named(['other']) or { message = err.msg() }
	assert message.contains('drc-gnu') && message.contains('drc-other'), message
}

fn test_an_empty_operand_does_not_fall_back_to_another_container() {
	// `drc rm "$NAME"` with NAME unset.
	for selection in [Selection{}, Selection{'drc-gnu', container_flag},
		Selection{'drc-gnu', container_variable}] {
		mut message := ''
		selection.named(['']) or { message = err.msg() }
		assert message == 'a container name is required'
	}
}

fn test_a_value_that_v_would_cut_is_refused() {
	for argument in ['--container==gnu', '--container=a=b', '--host==myhost', '-H=a=b'] {
		mut message := ''
		check_global_flags([argument, 'rm']) or { message = err.msg() }
		assert message.contains('needs a'), argument
	}
}

fn test_the_flag_is_refused_where_it_would_have_no_effect() {
	for verb in ['down', 'doctor'] {
		mut message := ''
		Selection{'drc-gnu', container_flag}.check_verb_use(verb) or { message = err.msg() }
		assert message.contains('`${verb}`'), verb
		Selection{'drc-gnu', container_variable}.check_verb_use(verb)!
		Selection{}.check_verb_use(verb)!
	}
	for verb in ['up', 'x', 'sh', 'cp', 'enter', 'ls', 'status', 'rm'] {
		Selection{'drc-gnu', container_flag}.check_verb_use(verb)!
	}
}

fn test_up_says_where_the_next_commands_go_when_it_may_surprise() {
	session := Selection{}
	assert up_notes(session, 'drc-a', '', 'myhost', 'myhost') == []
	assert up_notes(session, 'drc-a', 'drc-a', 'myhost', 'myhost') == []
	assert up_notes(session, 'drc-b', 'drc-a', 'myhost', 'myhost') == [
		'session moved from drc-a to drc-b',
	]

	selected := Selection{'drc-a', container_variable}
	assert up_notes(selected, 'drc-a', 'drc-session', 'myhost', 'myhost') == []
	assert up_notes(selected, 'drc-b', '', 'myhost', 'other') == [
		'commands still go to drc-a, because of DRC_CONTAINER',
		'commands still go to other by default: for myhost, pass --host or set DRC_HOST',
	]
}

fn test_the_containers_commands_may_go_to_are_marked() {
	assert list_marker('drc-a', 'drc-a', '') == '  (session)'
	assert list_marker('drc-a', 'drc-b', 'drc-a') == '  (selected)'
	assert list_marker('drc-a', 'drc-a', 'drc-a') == '  (session, selected)'
	assert list_marker('drc-a', 'drc-b', '') == ''
}

// with_home runs a test in a home of its own, so that nothing touches the real
// state.
fn with_home(name string, body fn () !) ! {
	home := os.getenv('HOME')
	root := os.join_path(os.temp_dir(), 'drc${os.getpid()}-${name}')
	os.mkdir_all(root)!
	os.setenv('HOME', root, true)
	defer {
		os.setenv('HOME', home, true)
		os.rmdir_all(root) or {}
	}
	assert os.home_dir() == root
	body()!
}

// record stands for another drc that opens a tunnel.
fn record(host string, pid int, ports []int) ! {
	mut other := state.load(host)!
	other.pid = pid
	other.ports = ports
	other.save()!
}

fn test_a_change_keeps_what_another_drc_recorded_meanwhile() {
	with_home('reload', fn () ! {
		changes := {
			'tunnel':    fn (mut app App) ! {
				record('myhost', 41, [8080])!
				app.record_tunnel(42, '/run/docker.sock')!
				// ssh does not forward any port yet.
				assert state.load('myhost')!.ports == []
			}
			'down':      fn (mut app App) ! {
				app.state.pid = 42
				record('myhost', 42, [])!
				app.forget_tunnel(42)!
			}
			'container': fn (mut app App) ! {
				app.forget_container('drc-mine')!
			}
		}
		for name, change in changes {
			mut slow := new_app('myhost')!
			slow.state.container = 'drc-mine'
			slow.state.save()!
			mut other := new_app('myhost')!
			other.state.container = 'drc-other'
			other.state.save()!
			change(mut slow)!
			assert state.load('myhost')!.container == 'drc-other', name
		}
	})!
}

fn test_down_writes_nothing_without_a_tunnel() {
	with_home('idle', fn () ! {
		mut app := new_app('myhost')!
		app.forget_tunnel(0)!
		assert !os.exists(os.join_path(state.directory()!, 'myhost.json'))
	})!
}

fn test_down_only_forgets_the_tunnel_it_closed() {
	with_home('down', fn () ! {
		mut app := new_app('myhost')!
		record('myhost', 42, [8080])!
		// Held by another drc, which may be stuck: `down` does not wait for it.
		turn := app.state.acquire('myhost')!
		defer {
			turn.release()
		}
		app.forget_tunnel(41)!
		assert state.load('myhost')!.pid == 42
		app.forget_tunnel(42)!
		assert state.load('myhost')!.pid == 0
		assert state.load('myhost')!.ports == []
	})!
}

fn test_a_change_waits_for_the_drc_that_opens_the_tunnel() {
	with_home('turns', fn () ! {
		changes := {
			'session':   fn (mut app App) ! {
				app.move_session('drc-a')!
			}
			'container': fn (mut app App) ! {
				app.forget_container('drc-old')!
			}
		}
		for name, change in changes {
			mut initial := state.load('myhost')!
			initial.container = 'drc-old'
			initial.ports = []
			initial.save()!
			before := os.read_file(os.join_path(state.directory()!, 'myhost.json'))!
			turn := initial.acquire('myhost')!
			waiter := spawn fn (change fn (mut app App) !) ! {
				mut app := new_app('myhost')!
				change(mut app)!
			}(change)
			time.sleep(100 * time.millisecond)
			assert os.read_file(os.join_path(state.directory()!, 'myhost.json'))! == before, name
			turn.release()
			waiter.wait()!
			assert os.read_file(os.join_path(state.directory()!, 'myhost.json'))! != before, name
		}
	})!
}

fn test_a_removed_container_is_no_longer_the_session() {
	with_home('removed', fn () ! {
		mut app := new_app('myhost')!
		app.move_session('drc-a')!
		app.forget_container('drc-b')!
		assert state.load('myhost')!.container == 'drc-a'
		app.forget_container('drc-a')!
		assert state.load('myhost')!.container == ''
	})!
}

fn test_only_a_selected_container_leaves_the_session_and_the_host_alone() {
	with_home('selected', fn () ! {
		mut app := new_app('first')!
		app.selection = Selection{'drc-gnu', container_variable}
		// Without any default host, there is nothing to protect.
		app.remember_host()!
		assert state.current_host() == 'first'

		mut selected := new_app('second')!
		selected.selection = app.selection
		selected.remember_host()!
		assert state.current_host() == 'first'
		assert selected.move_session('drc-gnu')! == ''
		assert state.load('second')!.container == ''

		mut session := new_app('second')!
		session.remember_host()!
		assert state.current_host() == 'second'
		assert session.move_session('drc-a')! == ''

		// Another drc changes the record after `session` has read it.
		mut other := new_app('second')!
		record('second', 42, [])!
		assert other.move_session('drc-b')! == 'drc-a'
		assert session.move_session('drc-c')! == 'drc-b'
		recorded := state.load('second')!
		assert recorded.container == 'drc-c'
		assert recorded.pid == 42
	})!
}

fn test_a_selected_up_does_not_wait_for_the_lock() {
	with_home('patient', fn () ! {
		mut app := new_app('myhost')!
		app.selection = Selection{'drc-gnu', container_variable}
		turn := app.state.acquire('myhost')!
		defer {
			turn.release()
		}
		app.move_session('drc-gnu')!
	})!
}

fn test_a_session_moved_during_the_wait_is_not_forgotten() {
	with_home('moved', fn () ! {
		mut app := new_app('myhost')!
		app.move_session('drc-a')!
		turn := app.state.acquire('myhost')!
		waiter := spawn fn () ! {
			mut late := new_app('myhost')!
			late.forget_container('drc-a')!
		}()
		time.sleep(100 * time.millisecond)
		mut other := state.load('myhost')!
		other.container = 'drc-b'
		other.save()!
		turn.release()
		waiter.wait()!
		assert state.load('myhost')!.container == 'drc-b'
	})!
}

fn test_removing_another_container_does_not_wait_for_the_lock() {
	with_home('removal', fn () ! {
		mut app := new_app('myhost')!
		app.move_session('drc-a')!
		turn := app.state.acquire('myhost')!
		defer {
			turn.release()
		}
		app.forget_container('drc-b')!
		assert state.load('myhost')!.container == 'drc-a'
	})!
}

fn test_a_tunnel_whose_engine_does_not_answer_is_not_used_again() {
	assert opened_by_another(41, 42, true)
	assert !opened_by_another(41, 42, false)
	assert !opened_by_another(42, 42, true)
}

fn test_a_host_that_would_leave_the_state_directory_is_refused() {
	assert is_safe_host('myhost') && is_safe_host('user@10.0.0.1')
	for host in ['', '-oProxyCommand=id', 'a/b', '../b', 'a\\b'] {
		assert !is_safe_host(host), host
	}
}

fn test_a_tunnel_that_another_drc_has_just_opened_is_not_replaced() {
	with_home('adopted', fn () ! {
		first := new_app('myhost')!
		turn := first.state.acquire('myhost')!
		// It would call ssh if it did not wait, and fail.
		waiter := spawn fn () !App {
			mut late := new_app('myhost')!
			late.open_tunnel()!
			return late
		}()
		time.sleep(100 * time.millisecond)
		// Alive: a process that exists, and a socket that answers.
		mut listener := unix.listen_stream(first.state.local_socket())!
		defer {
			listener.close() or {}
		}
		record('myhost', os.getpid(), [8080])!
		turn.release()
		late := waiter.wait()!
		assert late.state.pid == os.getpid()
		assert late.state.ports == [8080]
	})!
}

fn test_the_engine_is_derived_from_its_socket() {
	// The API is the same for both; only the CLI `enter` calls and the name
	// shown to the user depend on which engine answered.
	assert engine_cli('/run/user/1000/podman/podman.sock') == 'podman'
	assert engine_name('/run/user/1000/podman/podman.sock') == 'Podman'
	assert engine_cli('/run/user/1000/docker.sock') == 'docker'
	assert engine_name('/var/run/docker.sock') == 'Docker'
}

fn test_the_rootful_docker_socket_is_flagged() {
	// Reaching it is as good as being root on the host: a privileged
	// container can mount the whole filesystem.
	assert grants_host_root('/var/run/docker.sock')
	assert grants_host_root('/run/docker.sock')
	// The rootless ones grant their owner's containers and nothing more.
	assert !grants_host_root('/run/user/1000/docker.sock')
	assert !grants_host_root('/run/user/1000/podman/podman.sock')
}

fn test_a_standard_input_that_cannot_be_read_is_not_forwarded() {
	readable := os.open('/dev/null')!
	writable := os.create('/dev/null')!
	saved := os.fd_dup(0)
	os.fd_dup2(readable.fd, 0)
	redirected := redirected_stdin() or { -1 }
	os.fd_dup2(writable.fd, 0)
	write_only := redirected_stdin() or { -1 }
	os.fd_close(0)
	closed := redirected_stdin() or { -1 }
	os.fd_dup2(saved, 0)
	os.fd_close(saved)
	assert redirected == 0
	assert write_only == -1
	assert closed == -1
}

fn test_skipped_symlinks_are_counted_in_words() {
	assert skipped_symlinks('src', 1) == 'drc: skipped 1 symlink in src'
	assert skipped_symlinks('src', 2) == 'drc: skipped 2 symlinks in src'
}

fn test_the_reported_version_is_the_one_of_the_module() {
	// Both are written by hand, and only one of them reaches the binary.
	assert vmod.decode(@VMOD_FILE)!.version == version
}

fn test_a_failure_of_drc_is_not_taken_for_one_of_the_command() {
	for arguments in [
		['x', 'true'],
		['exec', 'true'],
		['sh', 'true'],
		['--host', 'myhost', 'x', 'ls'],
		['--container=gnu', '-H', 'myhost', 'sh'],
		// Refused before the verb is known.
		['--verbose', 'x', 'true'],
		['--hots', 'myhost', 'x', 'ls'],
		['--host', 'x', 'true'],
		['--container', 'rm', 'x', 'true'],
		['--host', 'x'],
		['--host', 'x', 'ls'],
		['--host', 'a', '--host', 'b', 'sh'],
	] {
		assert failure_code(arguments) == 125, arguments.str()
	}
	for arguments in [
		['up', 'alpine'],
		['rm', 'exec'],
		['--host', 'myhost', 'cp', 'x', ':/tmp'],
		['--container=x', 'ls'],
		['--verbose', 'ls'],
		['--hots', 'myhost', 'ls'],
		['delete'],
		['delete', 'x'],
		['--host', 'myhost', 'run', 'x'],
		['--host=myhost', 'delete', 'x'],
		['help', 'x'],
		[]string{},
	] {
		assert failure_code(arguments) == 1, arguments.str()
	}
}

fn test_a_flag_that_drc_does_not_have_is_refused_before_the_verb() {
	for arguments in [
		['--host', '--odd', 'ls'], // its value, which another check refuses
		['-H', 'myhost', '--container=gnu', 'x', '--verbose'],
		['--host=myhost', '-h'],
		['--help'],
		['--version'],
		['-v'],
		['--man'],
		['ls', '-a'],
		[]string{},
	] {
		check_known_flags(arguments)!
	}
	for flag in ['--verbose', '-a', '-', '--', '--hosts=myhost', '-Hmyhost'] {
		mut message := ''
		check_known_flags(['--container', 'gnu', flag, 'x', 'true']) or { message = err.msg() }
		assert message == 'unknown flag `${flag.all_before('=')}` (try `drc help`)'
	}
	for arguments, expected in {
		'--host a --host b x true':          'the host is given twice: keep a single --host'
		'--host=a -H b x true':              'the host is given twice: keep a single --host'
		'--container a --container=b sh ls': 'the container is given twice: keep a single --container'
		'--help=yes x true':                 '--help takes no value'
		'-v=1 ls':                           '-v takes no value'
	} {
		mut message := ''
		check_known_flags(arguments.fields()) or { message = err.msg() }
		assert message == expected, arguments
	}
}

// accepts fails when drc would refuse a command line before it does anything.
fn accepts(arguments []string) ! {
	check_global_flags(arguments)!
	check_verb(arguments)!
	check_known_flags(arguments)!
	index := verb_index(arguments) or { return error('no verb') }
	verb := drc_command().commands.filter(it.name == arguments[index])[0]
	if arguments[..index].any(it.starts_with(container_flag)) {
		Selection{'drc-a', container_flag}.check_verb_use(verb.name)!
	}
	mut operands := arguments[index + 1..].clone()
	if !verb.disable_flags {
		for flag in operands.filter(it.starts_with('-')) {
			if !verb.flags.any(flag == '--${it.name}') {
				return error('${verb.name} has no ${flag}')
			}
		}
		operands = operands.filter(!it.starts_with('-'))
	}
	if operands.len < verb.usage.count('<') {
		return error('usage: ${verb.usage}')
	}
}

fn test_the_examples_of_the_help_are_commands_that_drc_accepts() {
	root := drc_command()
	mut examples := root.examples.clone()
	for command in root.commands {
		examples << command.examples
	}
	assert examples.len > 10
	for example in examples {
		// One of them sends the output of another command.
		line := example.all_after(' | drc ').trim_string_left('drc ')
		accepts(line.all_before(' <').fields()) or { assert false, '${example}: ${err.msg()}' }
	}
}

fn test_the_page_for_agents_only_holds_commands_that_drc_accepts() {
	page := agents_page()
	mut count := 0
	for block in page.split('```bash\n')[1..] {
		for line in block.all_before('```').split_into_lines() {
			// The last one reads an archive.
			command := if line.starts_with('drc ') { line } else { line.all_after(' | ') }
			assert command.starts_with('drc '), line
			accepts(command.fields()[1..].filter(it != '</dev/null'))!
			count++
		}
	}
	assert count > 5
	for refused in ['--container a doctor', 'ls --jsno', 'cp ./project', 'up', '--container a',
		'run x'] {
		accepts(refused.fields()) or { continue }
		assert false, refused
	}
	// Those that the text names.
	for mention in page.split('`drc ')[1..] {
		arguments := mention.all_before('`').fields()
		check_global_flags(arguments)!
		check_verb(arguments)!
	}
	// An agent reads all of it each time.
	assert page.len < 4000
}

fn test_only_some_values_stand_for_an_agent() {
	for value in ['', ' ', '0', 'false', 'No', 'OFF'] {
		assert !is_agent(value), value
	}
	for value in ['1', 'true', 'some-agent_1.2'] {
		assert is_agent(value), value
	}
}
