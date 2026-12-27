module tunnel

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
// the sockets it leaves behind.
fn terminate(pid int) {
	for signal in [sigterm, sigkill] {
		C.kill(pid, signal)
		if has_exited(pid) {
			return
		}
	}
}

// has_exited waits for the exit of a process, up to exit_timeout.
fn has_exited(pid int) bool {
	watch := time.new_stopwatch()
	for process_exists(pid) && watch.elapsed() < exit_timeout {
		// One started by this very drc exists until its status is read.
		if C.waitpid(pid, unsafe { nil }, C.WNOHANG) == pid {
			return true
		}
		time.sleep(5 * time.millisecond)
	}
	return !process_exists(pid)
}
