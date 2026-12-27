// Module state persists what drc must remember between invocations: the SSH
// tunnel it opened and the container it is currently working on.
//
// One file per remote host lives in ~/.drc, so several hosts can be used
// side by side without interfering with each other.
module state

import json2
import os
import time

#include <fcntl.h>
#include <sys/file.h>

fn C.flock(descriptor i32, operation i32) i32

// current_host_file records the default host, so that a shell which has not
// exported DRC_HOST still targets the expected machine.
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
	// ports are those that the tunnel held by pid forwards here.
	ports []int
	// ports_pending is set until a new tunnel forwards the ports of the
	// containers, in case the drc that opened it is stopped before that.
	ports_pending bool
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
	replace(s.path, json2.encode(s, prettify: true, escape_unicode: true))!
}

// replace writes a file through a temporary one: a crash halfway through a
// direct write would leave a truncated file, and another drc could read it
// before it is complete.
fn replace(path string, content string) ! {
	temporary := '${path}.${os.getpid()}.tmp'
	os.write_file(temporary, content) or { return error('writing ${path}: ${err.msg()}') }
	// The state directory is private; the files in it should be too. A
	// failure here is not worth refusing the write over.
	os.chmod(temporary, 0o600) or {}
	os.mv(temporary, path, overwrite: true) or {
		os.rm(temporary) or {}
		return error('writing ${path}: ${err.msg()}')
	}
}

// Lock keeps other drc out until it is released, or until this one ends.
pub struct Lock {
	descriptor int
}

// notice_delay is how long to wait for the lock before saying so. Most waits are
// far shorter, and the message lands on the stderr of a command.
const notice_delay = 2 * time.second

// lock_timeout leaves time to type a passphrase in the drc that has the lock.
const lock_timeout = 60 * time.second

const lock_poll = 20 * time.millisecond

// acquire waits for its turn to change what every drc using the host shares:
// the tunnel, and the record of it.
pub fn (s &State) acquire(host string) !Lock {
	return s.acquire_within(host, notice_delay, lock_timeout, fn [host] () {
		eprintln('drc: waiting for another drc that is opening the tunnel to ${host} or changing its ports')
	}) or { return error('${host}: ${err.msg()}') }
}

fn (s &State) acquire_within(host string, notice time.Duration, timeout time.Duration, on_wait fn ()) !Lock {
	path := '${s.path}.lock'
	// Closed in the ssh that holds the tunnel, which would otherwise keep the
	// lock for as long as it runs.
	descriptor := C.open(&char(path.str), C.O_CREAT | C.O_RDWR | C.O_CLOEXEC, 0o600)
	if descriptor < 0 {
		return error('opening ${path}: ${os.posix_get_error_msg(C.errno)}')
	}
	watch := time.new_stopwatch()
	mut announced := false
	for C.flock(descriptor, C.LOCK_EX | C.LOCK_NB) != 0 {
		failure := C.errno
		if failure !in [C.EWOULDBLOCK, C.EINTR] {
			C.close(descriptor)
			return error('locking ${path}: ${os.posix_get_error_msg(failure)}')
		}
		if watch.elapsed() > timeout {
			C.close(descriptor)
			return error('another drc is still opening the tunnel or changing its ports after ${timeout.seconds():.0f} seconds: check that ssh connects without asking anything, or run `drc --host ${host} down` if the engine no longer answers')
		}
		if !announced && watch.elapsed() > notice {
			announced = true
			on_wait()
		}
		time.sleep(lock_poll)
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

// current_host returns the host remembered as the default one, or an empty
// string when there is none. An `up` with a selected container only sets it when
// nothing was remembered yet.
pub fn current_host() string {
	path := os.join_path(directory() or { return '' }, current_host_file)
	return os.read_file(path) or { return '' }.trim_space()
}

// set_current_host remembers host as the default for later commands.
pub fn set_current_host(host string) ! {
	path := os.join_path(directory()!, current_host_file)
	replace(path, host + '\n')!
}
