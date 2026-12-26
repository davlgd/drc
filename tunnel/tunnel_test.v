module tunnel

import net.unix
import os

// probe_with_runtime_dir runs the probe here instead of on a remote host. The
// rootful path is replaced, since this machine may well run Docker.
fn probe_with_runtime_dir(directory string) os.Result {
	probe := socket_probe.replace('/var/run/docker.sock', '/nonexistent/docker.sock')
	return os.exec(['env', 'XDG_RUNTIME_DIR=${directory}', 'sh', '-c', probe])
}

fn test_finding_no_socket_is_not_a_failure() {
	// A failure would be reported as ssh not reaching the host.
	result := probe_with_runtime_dir('/nonexistent')
	assert result.exit_code == 0
	assert result.output == ''
}

fn test_the_probe_prefers_a_rootless_socket() {
	root := os.join_path(os.temp_dir(), 'drc${os.getpid()}')
	os.mkdir_all(os.join_path(root, 'podman'))!
	defer {
		os.rmdir_all(root) or {}
	}
	socket := os.join_path(root, 'podman', 'podman.sock')
	mut listener := unix.listen_stream(socket)!
	defer {
		listener.close() or {}
	}
	result := probe_with_runtime_dir(root)
	assert result.exit_code == 0
	assert result.output.trim_space() == socket
}
