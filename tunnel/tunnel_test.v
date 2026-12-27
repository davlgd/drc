module tunnel

import net
import net.unix
import os
import time

// probe_with runs the probe here instead of on a remote host. The rootful path
// is replaced, since this machine may well run Docker.
fn probe_with(runtime_dir string, rootful string) os.Result {
	probe := socket_probe.replace('/var/run/docker.sock', rootful)
	return os.exec(['env', 'XDG_RUNTIME_DIR=${runtime_dir}', 'sh', '-c', probe])
}

fn test_finding_no_socket_is_not_a_failure() {
	// A failure would be reported as ssh not reaching the host.
	result := probe_with('/nonexistent', '/nonexistent/docker.sock')
	assert result.exit_code == 0
	assert result.output == ''
}

fn test_the_probe_goes_from_the_least_privileged_socket_to_the_most() {
	root := os.join_path(os.temp_dir(), 'drc${os.getpid()}')
	os.mkdir_all(os.join_path(root, 'podman'))!
	defer {
		os.rmdir_all(root) or {}
	}
	podman := os.join_path(root, 'podman', 'podman.sock')
	docker := os.join_path(root, 'docker.sock')
	rootful := os.join_path(root, 'rootful.sock')
	mut listeners := []&unix.StreamListener{}
	for path in [podman, docker, rootful] {
		listeners << unix.listen_stream(path)!
	}
	defer {
		for mut listener in listeners {
			listener.close() or {}
		}
	}
	// Each socket is removed once found, so the next one has to win.
	for expected in [podman, docker, rootful] {
		result := probe_with(root, rootful)
		assert result.exit_code == 0
		assert found_socket(result.output)? == expected
		os.rm(expected)!
	}
}

fn test_only_a_socket_path_answers_the_probe() {
	socket := '/run/user/1000/podman/podman.sock'
	noise := "Warning: Permanently added 'host' to the list of known hosts.\r\nhello\n"
	assert found_socket('${socket}\n')? == socket
	assert found_socket('${noise}${socket}\n')? == socket
	// The probe speaks last, after whatever the shell printed on startup.
	assert found_socket('/tmp/agent.sock\n${socket}\n')? == socket
	for output in ['', '\n', noise] {
		if found := found_socket(output) {
			assert false, 'took `${found}` for a socket'
		}
	}
}

fn test_startup_output_without_a_newline_does_not_hide_the_socket() {
	root := os.join_path(os.temp_dir(), 'drc${os.getpid()}')
	os.mkdir_all(root)!
	socket := os.join_path(root, 'docker.sock')
	mut listener := unix.listen_stream(socket)!
	defer {
		listener.close() or {}
		os.rmdir_all(root) or {}
	}
	result := os.exec(['env', 'XDG_RUNTIME_DIR=${root}', 'sh', '-c', 'printf hello; ${socket_probe}'])
	assert found_socket(result.output)? == socket
}

fn test_the_probe_leaves_the_input_alone_and_the_host_out_of_the_options() {
	command := probe_command('/usr/bin/ssh', '-oProxyCommand=true')
	options := command[1..command.index('--')]
	assert '-n' in options
	assert options[options.index('-S') + 1] == 'none'
	assert command[options.len + 2..] == ['-oProxyCommand=true', socket_probe]
}

fn test_the_tunnel_is_recognised_by_what_opens_it() {
	// `down` finds a lost tunnel by its command line.
	arguments := tunnel_arguments('myhost', '/tmp/myhost.sock:/run/docker.sock', '/tmp/myhost.ctl',
		'/tmp/log')
	options := arguments[..arguments.index('--')]
	assert options[options.index('-S') + 1] == '/tmp/myhost.ctl'
	assert '-M' in options
	// Otherwise, ssh may leave for the background under another pid.
	assert 'ControlPersist=no' in options
	line := '/usr/bin/ssh ' + arguments.join(' ')
	assert is_our_tunnel(line, 'myhost', '/tmp/myhost.sock')
	assert !is_our_tunnel(line, 'other', '/tmp/myhost.sock')
	assert !is_our_tunnel(line, 'myhost', '/tmp/other.sock')
	assert !is_our_tunnel(request_command('/usr/bin/ssh', 'forward', 'myhost', '/tmp/myhost.ctl',
		'127.0.0.1', 8080).join(' '), 'myhost', '/tmp/myhost.sock')
}

fn test_a_request_ignores_the_configuration_of_the_user() {
	// `cancel` would otherwise close the forwards found in it.
	command := request_command('/usr/bin/ssh', 'cancel', '-oProxyCommand=true', '/tmp/myhost.ctl',
		'127.0.0.1', 8080)
	options := command[1..command.index('--')]
	assert options[options.index('-F') + 1] == '/dev/null'
	// The fake ssh of the other tests does not look at it.
	assert options[options.index('-S') + 1] == '/tmp/myhost.ctl'
	assert options[options.index('-L') + 1] == '127.0.0.1:8080:127.0.0.1:8080'
	assert command[options.len + 2..] == ['-oProxyCommand=true']
}

fn test_a_path_too_long_for_the_control_socket_is_refused() {
	// ssh would open the tunnel without it, after a long wait.
	longest := '/' + 'a'.repeat(81) + '.sock'
	assert longest.len == 87
	check_path(longest)!
	// What ssh binds while it creates the control socket.
	assert control_socket(longest).len + control_suffix < max_socket_path
	mut message := ''
	open('myhost', 'a' + longest, '/run/docker.sock') or { message = err.msg() }
	assert message.contains('at most 87'), message
}

fn test_only_an_address_that_cannot_be_used_is_done_without() {
	check_bind(0, '127.0.0.1', 80)!
	check_bind(C.EADDRNOTAVAIL, '[::1]', 80)!
	mut message := ''
	check_bind(C.EADDRINUSE, '127.0.0.1', 80) or { message = err.msg() }
	assert message.contains('already in use'), message
	check_bind(C.EACCES, '127.0.0.1', 80) or { message = err.msg() }
	assert message.contains('more privileges'), message
}

fn test_a_tunnel_without_a_control_socket_says_what_to_do() {
	mut message := ''
	forward('myhost', '/nonexistent/myhost.sock', 8080) or { message = err.msg() }
	assert message.contains('drc --host myhost down'), message
}

fn test_closing_a_tunnel_of_this_very_drc_does_not_wait_for_nothing() {
	mut child := os.new_process(os.find_abs_path_of_executable('sleep')!)
	child.set_args(['30'])
	child.use_stdio_ctl = true
	child.run()
	watch := time.new_stopwatch()
	close(child.pid)
	assert watch.elapsed() < exit_timeout / 2
	assert !process_exists(child.pid)
}

fn test_closing_a_tunnel_of_another_drc_that_still_runs_does_not_wait_for_nothing() {
	ready := os.join_path(os.temp_dir(), 'drc${os.getpid()}-child')
	mut parent := os.new_process(os.find_abs_path_of_executable('sh')!)
	// The program that replaces the shell never reads the status of its child.
	parent.set_args(['-c', 'sleep 30 & echo $! > "$1.new"; mv "$1.new" "$1"; exec sleep 30', 'sh',
		ready])
	parent.use_stdio_ctl = true
	parent.run()
	defer {
		parent.signal_kill()
		parent.wait()
		parent.close()
	}
	mut watch := time.new_stopwatch()
	for !os.exists(ready) && watch.elapsed() < 10 * time.second {
		time.sleep(5 * time.millisecond)
	}
	child := os.read_file(ready)!.trim_space().int()
	os.rm(ready)!
	watch.restart()
	close(child)
	assert watch.elapsed() < exit_timeout / 2
	assert !process_exists(child) || is_zombie(child)
}

fn test_a_recorded_pid_that_another_program_has_is_left_alone() {
	mut child := os.new_process(os.find_abs_path_of_executable('sleep')!)
	child.set_args(['30'])
	child.use_stdio_ctl = true
	child.run()
	// What a state file names after a reboot.
	assert close_all('myhost', '/tmp/myhost.sock', child.pid) == 0
	assert process_exists(child.pid) && !is_zombie(child.pid)
	child.signal_kill()
	child.wait()
	child.close()
}

fn test_a_port_that_is_excluded_is_not_picked() {
	free_port([]int{len: 65536, init: index}) or {
		assert err.msg().contains('no free port')
		return
	}
	assert false, 'every port was excluded'
}

fn test_a_port_is_picked_below_those_that_the_system_gives() {
	for _ in 0 .. 50 {
		port := free_port([])!
		assert port >= first_pick && port < 32768
	}
}

fn test_a_port_that_drc_could_not_open_is_not_free() {
	// On macOS and the BSDs, only an attempt to connect notices this one.
	mut everywhere := net.listen_tcp(.ip, '0.0.0.0:0')!
	assert !is_free(int(everywhere.addr()!.port()!))
	everywhere.close()!

	mut listener := net.listen_tcp(.ip6, '[::1]:0') or { return }
	port := int(listener.addr()!.port()!)
	assert !is_free(port)
	listener.close()!
	assert is_free(port)
	// Not when the tests run as root.
	if bind_error(ipv4_loopback, 81) == C.EACCES {
		assert !is_free(81)
	}
}

// shell_with runs a shell that handles SIGTERM as told, and never ends by itself.
fn shell_with(handler string) !&os.Process {
	ready := os.join_path(os.temp_dir(), 'drc${os.getpid()}-ready')
	mut child := os.new_process(os.find_abs_path_of_executable('sh')!)
	child.set_args(['-c', 'trap "${handler}" TERM; : > "$1"; while :; do sleep 0.1; done', 'sh',
		ready])
	child.use_stdio_ctl = true
	child.run()
	watch := time.new_stopwatch()
	for !os.exists(ready) && watch.elapsed() < 10 * time.second {
		time.sleep(5 * time.millisecond)
	}
	os.rm(ready)!
	return child
}

fn test_a_tunnel_that_does_not_stop_when_asked_is_killed() {
	child := shell_with('')!
	close(child.pid)
	assert !process_exists(child.pid)
}

fn test_another_program_that_took_the_pid_is_not_killed() {
	// The same pid, with another program once SIGTERM is received.
	mut child := shell_with('exec sleep 30')!
	close(child.pid)
	assert process_exists(child.pid) && !is_zombie(child.pid)
	child.signal_kill()
	child.wait()
	child.close()
}
