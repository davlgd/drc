module tunnel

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

// terminate stops the process. SIGTERM is enough: ssh has no work to finish
// and exits on receipt, and a tunnel that somehow survived would be replaced
// on the next command anyway.
fn terminate(pid int) {
	C.kill(pid, sigterm)
}
