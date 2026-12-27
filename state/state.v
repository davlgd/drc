// Module state persists what drc must remember between invocations: the SSH
// tunnel it opened and the container it is currently working on.
//
// One file per remote host lives in ~/.drc, so several hosts can be used
// side by side without interfering with each other.
module state

import json2
import os

#include <fcntl.h>
#include <sys/file.h>

fn C.flock(descriptor i32, operation i32) i32

// current_host_file records the host most recently used, so that a shell
// which has not exported DRC_HOST still targets the expected machine.
const current_host_file = 'current-host'

// State is the on-disk record for a single remote host.
//
// `path` and `local_socket` are where the record and its forwarded socket
// live. Both are excluded from the encoding so that the file holds only the
// state itself, and stays interchangeable with the one the Go implementation
// writes.
pub struct State {

	// pid identifies the ssh process holding the tunnel open.
pub mut:
	pid int
	// socket is the engine socket path on the remote host, cached to avoid
	// paying for an extra SSH round trip on every invocation.
	socket string
	// container is the session container commands are sent to.
	container string
	// ports are published by the session container and forwarded here, so
	// that reopening the tunnel restores them.
	ports []int
mut:
	path string @[json: '-']
	// local_socket is the forwarded socket for this host. It lives beside the
	// state file, in the same private directory, and is derived rather than
	// recorded: there is exactly one per host.
	local_socket string @[json: '-']
}

// local_socket is the path the engine is reachable at for this host.
pub fn (s &State) local_socket() string {
	return s.local_socket
}

// directory returns the directory holding drc's state, creating it if needed. It
// is private to the user: it holds the forwarded socket, whose permissions
// are all that keeps the remote container engine out of reach.
pub fn directory() !string {
	path := os.join_path(os.home_dir(), '.drc')
	if !os.exists(path) {
		os.mkdir_all(path, mode: 0o700) or { return error('creating ${path}: ${err.msg()}') }
		return path
	}
	// A directory that already existed may be anything; its mode is what
	// keeps the forwarded socket out of reach, so it is imposed rather than
	// assumed.
	os.chmod(path, 0o700) or { return error('securing ${path}: ${err.msg()}') }
	return path
}

// load reads the state for host, returning an empty one when nothing has been
// recorded yet. A corrupt file is treated as empty rather than fatal: the
// tunnel and the container are both re-derivable.
pub fn load(host string) !State {
	root := directory()!
	path := os.join_path(root, '${host}.json')
	socket := os.join_path(root, '${host}.sock')
	if !os.exists(path) {
		return State{
			path:         path
			local_socket: socket
		}
	}

	text := os.read_file(path) or { return error('reading ${path}: ${err.msg()}') }
	mut loaded := json2.decode[State](text) or { State{} }
	loaded.path = path
	loaded.local_socket = socket
	return loaded
}

// save writes the state back to disk.
pub fn (s &State) save() ! {
	// Written through a temporary file: a crash halfway through a direct
	// write would leave a truncated file, and two drc running at once
	// would interleave their bytes.
	temporary := '${s.path}.${os.getpid()}.tmp'
	os.write_file(temporary, json2.encode(s, prettify: true, escape_unicode: true)) or {
		return error('writing ${s.path}: ${err.msg()}')
	}
	// The state directory is private; the files in it should be too. A
	// failure here is not worth refusing the write over.
	os.chmod(temporary, 0o600) or {}
	os.mv(temporary, s.path, overwrite: true) or {
		os.rm(temporary) or {}
		return error('writing ${s.path}: ${err.msg()}')
	}
}

// Lock keeps other drc out until it is released, or until this one ends.
pub struct Lock {
	descriptor int
}

// acquire waits for its turn to change what the drc using this host share.
pub fn (s &State) acquire() !Lock {
	path := '${s.path}.lock'
	// Closed in the ssh that holds the tunnel, which would otherwise keep the
	// lock for as long as it runs.
	descriptor := C.open(&char(path.str), C.O_CREAT | C.O_RDWR | C.O_CLOEXEC, 0o600)
	if descriptor < 0 {
		return error('opening ${path}: ${os.posix_get_error_msg(C.errno)}')
	}
	for C.flock(descriptor, C.LOCK_EX) != 0 {
		if C.errno != C.EINTR {
			reason := os.posix_get_error_msg(C.errno)
			C.close(descriptor)
			return error('locking ${path}: ${reason}')
		}
	}
	return Lock{
		descriptor: descriptor
	}
}

// release lets the next one in. The file stays: removing it would let two drc
// lock two different files under the same name.
pub fn (l Lock) release() {
	C.close(l.descriptor)
}

// current_host returns the host remembered by the last successful `up`, or an
// empty string when there is none.
pub fn current_host() string {
	path := os.join_path(directory() or { return '' }, current_host_file)
	return os.read_file(path) or { return '' }.trim_space()
}

// set_current_host remembers host as the default for later commands.
pub fn set_current_host(host string) ! {
	path := os.join_path(directory()!, current_host_file)
	os.write_file(path, host + '\n') or { return error('writing ${path}: ${err.msg()}') }
	os.chmod(path, 0o600) or {}
}
