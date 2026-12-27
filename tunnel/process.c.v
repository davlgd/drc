module tunnel

import time

#include <sys/wait.h>

// null_device discards whatever is written to it and yields end of file
// when read.
const null_device = '/dev/null'

// sigterm asks a process to shut down; ssh closes its forwards on receipt.
const sigterm = 15

fn C.kill(pid int, signal int) int

// process_exists reports whether pid names a live process. Signal 0 performs
// the existence and permission checks without delivering anything.
fn process_exists(pid int) bool {
	return C.kill(pid, 0) == 0
}

// exit_timeout bounds how long terminate waits. ssh takes a few milliseconds.
const exit_timeout = time.second

// terminate stops the process. SIGTERM is enough: ssh has no work to finish
// and exits on receipt, and a tunnel that somehow survived would be replaced
// on the next command anyway. It waits for the exit, because the tunnel that
// replaces this one opens the same ports.
fn terminate(pid int) {
	C.kill(pid, sigterm)
	watch := time.new_stopwatch()
	for process_exists(pid) && watch.elapsed() < exit_timeout {
		// One started by this very drc exists until its status is read.
		if C.waitpid(pid, unsafe { nil }, C.WNOHANG) == pid {
			return
		}
		time.sleep(5 * time.millisecond)
	}
}
