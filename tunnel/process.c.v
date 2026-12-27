module tunnel

import os
import time

#include <sys/wait.h>

// null_device discards whatever is written to it and yields end of file
// when read.
const null_device = '/dev/null'

// sigterm asks a process to shut down; ssh closes its forwards on receipt.
const sigterm = 15

// sigkill ends a process that does not answer to sigterm.
const sigkill = 9

fn C.kill(pid int, signal int) int

// process_exists reports whether pid names a live process. Signal 0 performs
// the existence and permission checks without delivering anything.
fn process_exists(pid int) bool {
	return C.kill(pid, 0) == 0
}

// exit_timeout bounds how long terminate waits after a signal. ssh takes a few milliseconds.
const exit_timeout = time.second

// terminate stops the process and waits for its exit, because the tunnel that
// replaces this one opens the same ports. SIGTERM is usually enough, since ssh has no
// work to finish. One that is suspended or stuck is killed: the next tunnel removes
// the sockets it leaves behind. The pid may belong to another program by then, which
// its command line tells.
fn terminate(pid int) {
	target := command_line(pid)
	C.kill(pid, sigterm)
	if !has_exited(pid) && target != '' && command_line(pid) == target {
		C.kill(pid, sigkill)
		has_exited(pid)
	}
}

// command_line returns the program that a process runs with its arguments, or nothing
// when it cannot be read.
fn command_line(pid int) string {
	result := os.exec(['ps', '-p', pid.str(), '-o', 'args='])
	return if result.exit_code == 0 { result.output.trim_space() } else { '' }
}

// is_zombie tells whether a process has ended without its status being read.
fn is_zombie(pid int) bool {
	result := os.exec(['ps', '-p', pid.str(), '-o', 'stat='])
	return result.exit_code == 0 && result.output.trim_space().starts_with('Z')
}

// has_exited waits for the exit of a process, up to exit_timeout.
fn has_exited(pid int) bool {
	watch := time.new_stopwatch()
	for process_exists(pid) && watch.elapsed() < exit_timeout {
		// One that ended exists until the process that started it reads its status:
		// this very drc, or another that still runs.
		read := C.waitpid(pid, unsafe { nil }, C.WNOHANG)
		if read == pid || (read == -1 && is_zombie(pid)) {
			return true
		}
		time.sleep(5 * time.millisecond)
	}
	return !process_exists(pid)
}
