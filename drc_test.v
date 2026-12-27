module main

import cli { Command }
import os
import state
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
		assert message.contains('misplaced flag `${flag}`')
	}
	for arguments in [['delete'], ['--host=myhost', 'delete']] {
		mut message := ''
		check_verb(arguments) or { message = err.msg() }
		assert message != '' && !message.contains('misplaced')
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
	for hostile in ['a;id', 'a b', 'a\$(id)', 'a|b', '"q"', '', 'drc-'] {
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

fn test_ports_are_not_published_with_a_selected_container() {
	mut app := App{
		host:            'myhost'
		selection:       Selection{'drc-gnu', container_variable}
		published_ports: [8080]
	}
	mut message := ''
	up_action(mut app, ['alpine']) or { message = err.msg() }
	assert message.contains('--publish') && message.contains('DRC_CONTAINER'), message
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

fn test_a_change_keeps_what_another_drc_recorded_meanwhile() {
	with_home('reload', fn () ! {
		changes := {
			'tunnel':    fn (mut app App) ! {
				app.record_tunnel(42, '/run/docker.sock', [])!
			}
			'ports':     fn (mut app App) ! {
				app.reopen_with_ports([8080])!
			}
			'down':      fn (mut app App) ! {
				app.forget_tunnel()!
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

fn test_a_removed_container_is_no_longer_the_session() {
	with_home('removed', fn () ! {
		mut app := new_app('myhost')!
		app.move_session('drc-a', [])!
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
		assert selected.move_session('drc-gnu', [])! == ''
		assert state.load('second')!.container == ''

		mut session := new_app('second')!
		session.remember_host()!
		assert state.current_host() == 'second'
		assert session.move_session('drc-a', [8080])! == ''
		assert session.move_session('drc-b', [])! == 'drc-a'
		assert state.load('second')!.container == 'drc-b'
	})!
}

fn test_the_reported_version_is_the_one_of_the_module() {
	// Both are written by hand, and only one of them reaches the binary.
	assert vmod.decode(@VMOD_FILE)!.version == version
}
