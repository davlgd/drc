// Module tunnel forwards a local Unix socket to the container engine socket
// of a remote host, using the system ssh client.
//
// Delegating to ssh rather than speaking the protocol ourselves is
// deliberate: it gives ~/.ssh/config, agent forwarding, jump hosts and
// hardware keys for free.
//
// The local end is a socket file rather than a loopback port on purpose. A
// TCP port has no owner and no mode, so every process on the machine could
// reach it, and the engine behind it authenticates no one: its security rests
// entirely on the permissions of its socket. A socket file in a 0700
// directory keeps that guarantee.
module tunnel

import net.unix
import os
import time

// ready_timeout bounds how long open waits for ssh to establish the forward.
const ready_timeout = 10 * time.second

// poll_interval separates two attempts while waiting for the forward.
const poll_interval = 50 * time.millisecond

// max_socket_path is the shortest limit a Unix socket address has across the
// systems drc runs on. A path beyond it is truncated by the kernel rather
// than refused, which would bind a socket nobody can find.
const max_socket_path = 104

// control_suffix is what ssh adds to the path of its control socket while it
// creates it: a dot and 16 random characters.
const control_suffix = 17

// socket_probe prints the first engine socket of the host it runs on.
//
// The candidates are tried in order of least privilege: a rootless socket
// grants its owner's containers, where /var/run/docker.sock grants root on the
// host. Finding none is not a failure, so that any other status than 0 means
// that ssh or the remote shell failed. The empty line printed first keeps the
// path on a line of its own when the startup files of the shell print something
// without a final newline. It holds no user input.
const socket_probe = r'r="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"; for s in "$r/podman/podman.sock" "$r/docker.sock" /var/run/docker.sock; do [ -S "$s" ] && echo && echo "$s" && exit 0; done; exit 0'

// NoEngineSocket is the error of a host that ssh reaches, but where no
// container engine listens.
pub struct NoEngineSocket {
	Error
	host string
}

// msg says which sockets were looked for.
pub fn (e NoEngineSocket) msg() string {
	return 'no container engine socket on ${e.host}: expected a rootless Podman or Docker socket, or /var/run/docker.sock'
}

// discover_socket asks the remote host which container engine socket it has.
// The answer is stable for a given host and worth caching.
pub fn discover_socket(host string) !string {
	result := os.exec(probe_command(ssh_path()!, host))
	if result.exit_code != 0 {
		return error('asking ${host} for its engine socket: ${result.output.trim_space()}')
	}

	return found_socket(result.output) or {
		NoEngineSocket{
			host: host
		}
	}
}

// probe_command builds the ssh call that looks for the socket.
//
// No local shell is involved: the probe reaches ssh as one argument, and the
// remote shell is the only one that evaluates it. `-n` keeps ssh from
// consuming the input meant for the command that follows. `-S none` sets aside a
// connection kept open by ControlMaster: the tunnel does not use it either, and
// succeeding here only thanks to it would hide why the tunnel then fails.
fn probe_command(ssh string, host string) []string {
	return [ssh, '-n', '-S', 'none', '--', host, socket_probe]
}

// found_socket extracts the answer of the probe from what ssh printed.
//
// The output also holds ssh's own warnings and whatever the startup files of
// the remote shell print, so only a line shaped like a candidate counts. The
// last one is kept, since the probe runs after both.
fn found_socket(output string) ?string {
	lines := output.split_into_lines().map(it.trim_space())
	sockets := lines.filter(it.starts_with('/') && it.ends_with('.sock'))
	if sockets.len == 0 {
		return none
	}
	return sockets.last()
}

// open forwards local_socket to remote_socket on host and returns the pid of
// the ssh process holding it. The process outlives the caller so that later
// invocations reuse the same connection. It also listens on a control socket,
// through which `forward` and `cancel` change the ports it forwards.
pub fn open(host string, local_socket string, remote_socket string) !int {
	check_path(local_socket)!
	control := control_socket(local_socket)
	// ssh refuses to bind a path that already exists, and a leftover from a
	// killed tunnel is exactly what we are replacing.
	for path in [local_socket, control] {
		if os.exists(path) {
			os.rm(path) or { return error('clearing ${path}: ${err.msg()}') }
		}
	}
	engine_forward := '${local_socket}:${remote_socket}'

	// `-E` sends ssh's own diagnostics to a file. Without it, its first log
	// line would go to a pipe drc no longer reads, and ssh would die of
	// SIGPIPE — a tunnel disappearing the moment it had something to say.
	log := '${local_socket}.log'
	os.rm(log) or {}

	mut process := os.new_process(ssh_path()!)
	process.set_args(tunnel_arguments(host, engine_forward, control, log))
	// ssh cannot prompt for anything once drc has exited, so its input is
	// tied off.
	process.set_stdin_path(null_device)
	// Its own process group, so a Ctrl-C in the terminal that started drc
	// does not take the tunnel down with it.
	process.use_pgroup = true
	// Its output goes to pipes drc owns rather than to whatever drc was
	// given. Without this the tunnel inherits the caller's stdout and holds
	// it open for its whole life, so `drc up alpine | tee log` would never
	// return — the command has finished, but the pipe has not closed.
	process.use_stdio_ctl = true
	process.run()

	if !wait_ready(local_socket, control, mut process) {
		process.signal_kill()
		complaint := os.read_file(log) or { '' }
		os.rm(log) or {}
		reason := if complaint.trim_space() == '' {
			'no diagnostics from ssh'
		} else {
			complaint.trim_space()
		}
		return error('ssh did not forward ${engine_forward}: ${reason}')
	}
	os.rm(log) or {}
	// ssh creates the socket with the process umask; the directory is already
	// private, and this closes the gap on either side of it. A failure here
	// leaves the socket readable, which is the thing this design exists to
	// prevent, so it is not swallowed.
	os.chmod(local_socket, 0o600) or {
		process.signal_kill()
		return error('could not restrict ${local_socket}: ${err.msg()}')
	}
	return process.pid
}

// alive reports whether the tunnel recorded for pid still accepts
// connections. Both checks matter: the pid may have been recycled by another
// process, and ssh may still be running with a dead forward.
pub fn alive(local_socket string, pid int) bool {
	if local_socket == '' || pid == 0 || !process_exists(pid) {
		return false
	}
	return reachable(local_socket)
}

// close terminates the ssh process holding the tunnel. A process that is
// already gone is not an error.
pub fn close(pid int) {
	if pid != 0 && process_exists(pid) {
		terminate(pid)
	}
}

// check_path refuses a path that leaves no room for the control socket, whose name
// is one character shorter.
fn check_path(local_socket string) ! {
	longest := max_socket_path - control_suffix
	if local_socket.len > longest {
		return error('the path of the socket for this host, ${local_socket}, is too long: ssh needs it to take at most ${longest} characters, so use a shorter host alias')
	}
}

// tunnel_arguments are those of the ssh process that holds the tunnel.
//
// The control options override those of the user, who may keep connections open
// for other uses: with ControlPersist, ssh would leave for the background under
// another pid than the one drc records.
fn tunnel_arguments(host string, engine_forward string, control string, log string) []string {
	return ['-N', '-M', '-S', control, '-o', 'ControlPersist=no', '-o', 'ExitOnForwardFailure=yes',
		'-E', log, '-L', engine_forward, '--', host]
}

// wait_ready waits for both sockets. ssh creates the control one last, and gives
// it its name once it listens.
fn wait_ready(local_socket string, control string, mut process os.Process) bool {
	watch := time.new_stopwatch()
	for watch.elapsed() < ready_timeout {
		if os.exists(control) && reachable(local_socket) {
			return true
		}
		// No point waiting out the timeout for a process that has already
		// given up; its log will say why.
		if !process.is_alive() {
			return false
		}
		time.sleep(poll_interval)
	}
	return false
}

fn reachable(local_socket string) bool {
	mut conn := unix.connect_stream(local_socket) or { return false }
	conn.close() or {}
	return true
}

fn ssh_path() !string {
	return os.find_abs_path_of_executable('ssh') or {
		error('no ssh client found in PATH; install OpenSSH')
	}
}
