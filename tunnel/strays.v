module tunnel

import os

// strays returns the pids of ssh processes holding local_socket open for host
// that drc is no longer tracking.
//
// They exist because the recorded pid is the only handle drc has, and the
// state file holding it can be deleted, replaced, or lost with the home
// directory. Without this, such a tunnel would stay open until the machine is
// rebooted, with nothing able to name it.
fn strays(host string, local_socket string, tracked int) []int {
	listing := os.exec(['ps', '-axo', 'pid=,args='])
	if listing.exit_code != 0 {
		return []
	}

	mut found := []int{}
	for line in listing.output.split_into_lines() {
		trimmed := line.trim_space()
		pid := trimmed.all_before(' ')
		command_line := trimmed.all_after(' ')
		if !is_our_tunnel(command_line, host, local_socket) {
			continue
		}
		number := pid.int()
		if number != 0 && number != tracked {
			found << number
		}
	}
	return found
}

// is_ours reports whether pid is one of drc's tunnels to this host. A pid
// recorded weeks ago may since have been recycled by an unrelated process of
// the same user, and killing that would be drc's fault.
pub fn is_ours(pid int, host string, local_socket string) bool {
	result := os.exec(['ps', '-p', pid.str(), '-o', 'args='])
	if result.exit_code != 0 {
		return false
	}
	return is_our_tunnel(result.output.trim_space(), host, local_socket)
}

// is_our_tunnel recognises a command line drc could have produced. The
// socket path is specific enough that nothing else on the machine carries it
// in a port forward.
fn is_our_tunnel(arguments string, host string, local_socket string) bool {
	// An empty identifier would match nearly every `ssh -N` to this host, so
	// there is nothing to authenticate against and nothing may be killed.
	if local_socket == '' {
		return false
	}
	// The process must *be* ssh, not merely mention it: a shell line quoting
	// one of these commands would otherwise match itself.
	program := arguments.all_before(' ')
	rest := arguments.all_after(' ')
	if os.base(program) != 'ssh' || !rest.starts_with('-N ') {
		return false
	}
	// The local socket is derived from the host and lives in drc's own
	// directory, so it identifies the forward far more tightly than the
	// remote path, which every tunnel to this host would share.
	if !rest.contains('-L ${local_socket}:') {
		return false
	}
	// The host is the last argument, after the `--` drc always passes.
	return rest.ends_with(' -- ${host}')
}

// close_all terminates the tunnel drc recorded for a host and any stray one
// left behind by a lost state file. It returns how many it closed.
pub fn close_all(host string, local_socket string, tracked int) int {
	mut closed := 0
	// The recorded pid is checked like any other: it may have been recycled
	// since it was written.
	if tracked != 0 && process_exists(tracked) && is_ours(tracked, host, local_socket) {
		terminate(tracked)
		closed++
	}
	for pid in strays(host, local_socket, tracked) {
		// Re-checked immediately before the signal: the listing was taken a
		// moment ago, and a pid can be recycled in between.
		if !is_ours(pid, host, local_socket) {
			continue
		}
		terminate(pid)
		closed++
	}
	return closed
}
