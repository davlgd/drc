module tunnel

import net
import os
import rand

// Published ports are opened on both loopback addresses, since `localhost` may
// mean either. Naming them matters: without an address, ssh is content with one
// of the two, and another program could be the one that answers on the other.
const ipv4_loopback = '127.0.0.1'
const ipv6_loopback = '[::1]'

// control_socket is where the ssh process that holds the tunnel takes requests.
fn control_socket(local_socket string) string {
	return local_socket.all_before_last('.sock') + '.ctl'
}

// forward opens a port of this machine that leads to the same one on the
// loopback of the host, through the tunnel that is already open. What goes
// through it meanwhile is not interrupted. Forwarding a port twice is not an
// error.
//
// One address is enough when the other cannot be used at all: this machine may
// have no IPv6, or ssh be told to use nothing else. It is not when another
// program holds the other one. After an error, one of them may be open.
pub fn forward(host string, local_socket string, port int) ! {
	mut opened := false
	for address in [ipv4_loopback, ipv6_loopback] {
		mut result := request('forward', host, local_socket, address, port)!
		mut obstacle := 0
		if result.exit_code != 0 {
			obstacle = bind_error(address, port)
			if obstacle == 0 {
				// Nothing holds the address any more: it may only have been taken for a
				// moment, by the check of another drc for example.
				result = request('forward', host, local_socket, address, port)!
				if result.exit_code != 0 {
					obstacle = bind_error(address, port)
				}
			}
		}
		if result.exit_code == 0 {
			opened = true
			continue
		}
		if !result.output.contains('Port forwarding failed') {
			return error('forwarding port ${port}: ${result.output.trim_space()}')
		}
		// ssh only gives the reason to its log. This is the one that decided against
		// another try: the address may have been released since.
		check_bind(obstacle, address, port)!
	}
	if !opened {
		return error('ssh could not open port ${port} on this machine')
	}
}

// is_answered tells whether a program already answers on a port of this machine.
// ssh is not enough to know: on macOS and the BSDs, it can take the loopback
// addresses from a program that listens on all of them.
pub fn is_answered(port int) bool {
	for address in [ipv4_loopback, ipv6_loopback] {
		mut conn := net.dial_tcp('${address}:${port}') or { continue }
		conn.close() or {}
		return true
	}
	return false
}

// is_open tells whether something listens on a port of this machine. Unlike
// is_answered, it does not reach the container behind a forward.
pub fn is_open(port int) bool {
	return bind_error(ipv4_loopback, port) == C.EADDRINUSE
		|| bind_error(ipv6_loopback, port) == C.EADDRINUSE
}

// is_free tells whether drc could open a port of this machine.
pub fn is_free(port int) bool {
	return !is_answered(port)
		&& [ipv4_loopback, ipv6_loopback].all(bind_error(it, port) !in [C.EADDRINUSE, C.EACCES])
}

// The ports that drc picks. A container keeps its own, so they are below those that
// Linux (from 32768) and macOS (from 49152) give to any program that asks for one.
const first_pick = 20000
const last_pick = 32000

// free_port returns a port that drc could open, and that is not one of those
// excluded.
pub fn free_port(excluded []int) !int {
	for _ in 0 .. 20 {
		port := rand.int_in_range(first_pick, last_pick)!
		if port !in excluded && is_free(port) {
			return port
		}
	}
	return error('no free port was found on this machine')
}

// check_bind fails when an errno means that a port is out of reach. The others only
// say that this machine cannot use the address.
fn check_bind(errno int, address string, port int) ! {
	if errno == C.EADDRINUSE {
		return error('port ${port} is already in use on this machine, at ${address}')
	}
	if errno == C.EACCES {
		return error('opening port ${port} on this machine takes more privileges: use one from 1024')
	}
}

// bind_error tells what prevents a program from listening on a port of this
// machine, as an errno, or 0 when nothing does.
fn bind_error(address string, port int) int {
	family := if address == ipv4_loopback { net.AddrFamily.ip } else { net.AddrFamily.ip6 }
	mut listener := net.listen_tcp(family, '${address}:${port}') or {
		// V 0.5.3 only gives the errno in the message.
		return err.msg().all_after('socket error: ').int()
	}
	listener.close() or {}
	return 0
}

// cancel closes a port opened by forward. ssh does not fail when the port was
// not forwarded.
pub fn cancel(host string, local_socket string, port int) ! {
	for address in [ipv4_loopback, ipv6_loopback] {
		result := request('cancel', host, local_socket, address, port)!
		if result.exit_code != 0 {
			return error('closing port ${port}: ${result.output.trim_space()}')
		}
	}
}

// check_control fails when the tunnel does not take requests.
pub fn check_control(host string, local_socket string) ! {
	if !os.exists(control_socket(local_socket)) {
		return error('the tunnel to ${host} is closed, or was opened by an older drc: run `drc --host ${host} down`, and the next command opens a new one with the published ports')
	}
}

// request asks the ssh process that holds the tunnel to change its forwards.
fn request(operation string, host string, local_socket string, address string, port int) !os.Result {
	check_control(host, local_socket)!
	return os.exec(request_command(ssh_path()!, operation, host, control_socket(local_socket),
		address, port))
}

// request_command builds the ssh call that changes a forward.
//
// It reads no configuration file: ssh would add the forwards of the user to the
// request, and `cancel` would close them.
fn request_command(ssh string, operation string, host string, control string, address string, port int) []string {
	return [ssh, '-n', '-F', null_device, '-S', control, '-O', operation, '-L',
		'${address}:${port}:127.0.0.1:${port}', '--', host]
}
