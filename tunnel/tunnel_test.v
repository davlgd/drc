module tunnel

import net.unix
import os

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
	assert command[options.len + 2..] == ['-oProxyCommand=true', socket_probe]
}
