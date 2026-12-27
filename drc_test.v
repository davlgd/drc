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
		['--host', 'ls'],
		['-H', 'up', 'alpine'],
		['--host', 'exec', 'ls'],
		['--host', 'version'],
		['--host', 'man'],
		['--host', '-v', 'ls'],
		['--host'],
	]
	for arguments in forgotten {
		check_host_argument(arguments) or { continue }
		assert false, '${arguments} should have been refused'
	}
}

fn test_an_empty_host_does_not_fall_back_to_another_one() {
	// `drc --host "$HOST" rm` with HOST unset would otherwise remove a
	// container on the host used last.
	for flag in [['--host', ''], ['-H', ''], ['--host='], ['-H=']] {
		for verb in ['rm', 'x'] {
			mut arguments := flag.clone()
			arguments << verb
			check_host_argument(arguments) or {
				assert err.msg().contains('empty')
				continue
			}
			assert false, '${arguments} should have been refused'
		}
		mut arguments := ['rm']
		arguments << flag
		check_host_argument(arguments) or { continue }
		assert false, '${arguments} should have been refused'
	}
}

fn test_a_host_named_like_a_verb_can_be_attached() {
	mut message := ''
	check_host_argument(['--host', 'exec', 'ls']) or { message = err.msg() }
	assert message.contains('write --host=exec')
	check_host_argument(['--host=exec', 'ls'])!
	check_host_argument(['-H=exec', 'ls'])!
}

fn test_an_operand_named_like_a_verb_is_not_the_verb() {
	// `misplaced_host_flag` has the right message for these.
	for name in ['x', 'exec', 'sh'] {
		check_host_argument(['rm', name, '--host', 'myhost'])!
		check_host_argument(['up', 'alpine', name, '--host=myhost'])!
		// Nor when the verb is mistyped, which `check_verb` reports.
		check_host_argument(['remove', name, '--host', 'myhost'])!
		check_host_argument(['--host', 'myhost', 'remove', name, '--host', 'myhost'])!
	}
}

fn test_an_unknown_verb_does_not_run_the_next_known_one() {
	// `cli` alone would remove the session container for `drc delete rm`.
	for arguments in [['delete', 'rm'], ['remove', 'x', 'ls'], ['--host', 'myhost', 'delete', 'rm'],
		['--host=myhost', 'delete', 'rm'], ['', 'rm']] {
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
	}
	// No verb at all gets the help screen.
	for arguments in [[]string{}, ['--help'], ['--version'], ['--host', 'myhost']] {
		check_verb(arguments)!
	}
}

fn test_arguments_meant_for_the_container_are_left_alone() {
	// Everything after `x` belongs to the container, --host included.
	for verb in ['x', 'exec', 'sh'] {
		check_host_argument([verb, 'echo', '--host'])!
		check_host_argument([verb, 'echo', '--host', '-v'])!
		check_host_argument([verb, 'echo', '--host=other'])!
		check_host_argument(['--host', 'myhost', verb, 'echo'])!
	}
	check_host_argument(['--host', 'myhost', 'up', 'alpine'])!
	// `sh` has no alias, which does not make an empty argument one.
	check_host_argument(['', '--host', 'myhost'])!
	// An empty operand of the command is no concern of the flag.
	check_host_argument(['x', 'echo', '--host', ''])!
}

fn test_a_host_flag_right_after_a_pass_through_verb_is_refused() {
	// `drc x --host myhost echo hi` cannot work: x hands every argument to
	// the container, so `--host` would be run as a command in there.
	for verb in ['x', 'exec', 'sh'] {
		for flag in [['--host', 'myhost'], ['-H', 'myhost'], ['--host=myhost'], ['-H=myhost']] {
			mut arguments := [verb]
			arguments << flag
			arguments << 'echo'
			check_host_argument(arguments) or {
				assert err.msg().contains('before the verb')
				continue
			}
			assert false, '${arguments} should have been refused'
		}
		// The value of a first flag is not the verb.
		mut message := ''
		check_host_argument(['--host', 'myhost', verb, '--host', 'other']) or { message = err.msg() }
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
	for spelling in ['--host', '-H', '--host=myhost', '-H=myhost'] {
		flag := misplaced_host_flag(Command{ args: ['alpine', spelling, 'myhost'] }) or {
			assert false, '${spelling} should have been detected'
			return
		}
		assert flag == '--host' || flag == '-H'
	}
}

fn test_ordinary_operands_are_not_mistaken_for_the_flag() {
	if flag := misplaced_host_flag(Command{ args: ['alpine', 'scratch'] }) {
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

fn test_the_host_flag_is_global() {
	// `flags.get` is private to the cli module, so the flag is located by
	// scanning the list.
	for flag in drc_command().flags {
		if flag.name == 'host' {
			assert flag.global, '--host must be inherited by every command'
			assert flag.abbrev == 'H'
			return
		}
	}
	assert false, 'the --host flag is missing'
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
