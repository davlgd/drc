module main

import engine
import tunnel

// The ports forwarded here are those that the running containers of drc publish
// on the host. The engine knows them, so nothing else records them: whoever
// creates or removes a container, the next drc that looks finds the right list.
// The state only holds the ones that the current tunnel may be forwarding.

// PortFailure is a port that could not be opened or closed on this machine.
// `container` is empty for one that no container publishes any more.
struct PortFailure {
	container string
	port      int
	reason    string
}

// concerns tells whether a command on a container has to speak of the failure. Those
// of the other containers are left to `status`.
fn (f PortFailure) concerns(container string) bool {
	return f.container in ['', container]
}

// msg says what the failure means for the user.
fn (f PortFailure) msg() string {
	if f.container == '' {
		// It says itself whether the port is still open.
		return f.reason
	}
	return 'port ${f.port} of ${f.container} is not reachable here: ${f.reason}'
}

// check_ports returns the ports asked for, without the repeated ones.
fn check_ports(ports []int) ![]int {
	mut checked := []int{}
	for port in ports {
		if port < 1 || port > 65535 {
			return error('--publish needs a port between 1 and 65535')
		}
		if port !in checked {
			checked << port
		}
	}
	return checked
}

// Published is a container that runs, and the ports it publishes.
struct Published {
	name  string
	image string
	ports []int
}

// published_containers lists the containers of drc that publish ports now. One
// whose name drc would refuse cannot be managed by it, and no engine creates one.
fn (a &App) published_containers(client &engine.Client) ![]Published {
	mut containers := []Published{}
	for container in client.list_containers(name_prefix)!.filter(it.is_running && is_safe_name(it.name)) {
		// One removed since then has no ports either.
		creation := client.container_creation(container.name) or {
			// Going on without it would close its ports.
			return error('reading the ports of ${container.name}: ${err.msg()} (if it is damaged, remove it with ${removal(a.host, container.name)})')
		}
		if creation.ports.len > 0 {
			containers << Published{container.name, creation.image, creation.ports}
		}
	}
	return containers
}

fn all_ports(containers []Published) []int {
	mut ports := []int{}
	for container in containers {
		ports << container.ports
	}
	return ports
}

// sync_ports makes the ports forwarded here match those the containers publish,
// after a change to a container that has the ports `own`. It returns the ones it
// could not change.
//
// It waits for the other drc, unless the container has no port and there is
// nothing to close: the ports of the others are up to whoever changes them.
fn (mut a App) sync_ports(client &engine.Client, own []int) ![]PortFailure {
	a.reload()!
	if own.len == 0 && a.state.ports.len == 0 {
		return []
	}
	if own.len == 0 {
		wanted := all_ports(a.published_containers(client)!)
		if a.state.ports.all(it in wanted) {
			return []
		}
	}
	turn := a.state.acquire(a.host)!
	defer {
		turn.release()
	}
	return a.change_ports(client, own)
}

// change_ports is called with the lock held, so two drc cannot each undo what
// the other is doing. The containers are listed once it is, for the same reason.
//
// A drc can be interrupted at any point. A port is therefore recorded before it
// is opened and until it is closed, so that none stays open unnoticed, and the
// ones that should be open are asked for again even when they are recorded.
fn (mut a App) change_ports(client &engine.Client, own []int) ![]PortFailure {
	a.reload()!
	containers := a.published_containers(client)!
	wanted := all_ports(containers)
	tunnel.check_control(a.host, a.state.local_socket()) or {
		// Opened by an older drc, which asked for the recorded ports from the start.
		// Only the others are out of reach.
		return a.unchanged_ports(containers, err.msg())
	}
	mut failures := []PortFailure{}

	mut closing := a.state.ports.filter(it !in wanted)
	closing << own.filter(it !in wanted && it !in closing)
	for port in closing {
		a.close_port(port) or {
			failures << PortFailure{
				port:   port
				reason: err.msg()
			}
		}
	}
	for container in containers {
		for port in container.ports {
			a.open_port(port) or { failures << PortFailure{container.name, port, err.msg()} }
		}
	}
	// `down` does not take the lock, and may have forgotten the tunnel meanwhile.
	a.reload()!
	if a.state.ports_pending {
		a.state.ports_pending = false
		a.state.save()!
	}
	return failures
}

// unchanged_ports returns the ports that should be opened or closed, when the
// tunnel does not take requests.
fn (a &App) unchanged_ports(containers []Published, reason string) []PortFailure {
	wanted := all_ports(containers)
	mut failures := []PortFailure{}
	for port in a.state.ports.filter(it !in wanted) {
		failures << PortFailure{
			port:   port
			reason: still_open(port, reason)
		}
	}
	for container in containers {
		for port in container.ports.filter(it !in a.state.ports) {
			failures << PortFailure{container.name, port, reason}
		}
	}
	return failures
}

fn (mut a App) open_port(port int) ! {
	// An interrupted drc may have recorded it without opening it.
	if port !in a.state.ports || !tunnel.is_open(port) {
		if tunnel.is_answered(port) {
			if port in a.state.ports {
				a.close_port(port)!
			}
			return error('port ${port} is already in use on this machine')
		}
		mut ports := a.state.ports.filter(it != port)
		ports << port
		a.record_ports(ports)!
	}
	tunnel.forward(a.host, a.state.local_socket(), port) or {
		reason := err.msg()
		// One of the two addresses may be open. It stays recorded if it cannot
		// be closed.
		a.close_port(port) or { return error('${reason}, and ${err.msg()}') }
		return error(reason)
	}
}

fn (mut a App) close_port(port int) ! {
	tunnel.cancel(a.host, a.state.local_socket(), port) or {
		reason := err.msg()
		if !tunnel.alive(a.state.local_socket(), a.state.pid) {
			// `down` does not take the lock. The port was closed with the tunnel, and
			// the next one starts without any.
			return
		}
		return error(still_open(port, reason))
	}
	a.record_ports(a.state.ports.filter(it != port)) or {
		return error('port ${port} is closed here, but still recorded: ${err.msg()}')
	}
}

fn still_open(port int, reason string) string {
	return 'port ${port} is still open here: ${reason}'
}

// reserve_ports opens the ports of a container that `up` is about to start, so
// that one that is taken stops it before anything is created. Until the container
// runs, the sync_ports of any drc closes them again.
fn (mut a App) reserve_ports(client &engine.Client, name string, ports []int) ! {
	if ports.len == 0 {
		return
	}

	turn := a.state.acquire(a.host)!
	defer {
		turn.release()
	}
	// Listed once the lock is held: a container may have started during the wait.
	for container in a.published_containers(client)! {
		for port in container.ports {
			if port in ports && container.name != name {
				return error('port ${port} is already published by ${container.name}')
			}
		}
	}
	a.reload()!
	tunnel.check_control(a.host, a.state.local_socket()) or {
		if ports.all(it in a.state.ports) {
			// Opened by an older drc, which asked for these ports from the start.
			return
		}
		return err
	}
	for port in ports {
		a.open_port(port)!
	}
}

// record_ports is called with the lock held. `down` does not take it, so the
// ports are only recorded for a tunnel that is still there.
fn (mut a App) record_ports(ports []int) ! {
	pid := a.state.pid
	a.reload()!
	if a.state.pid != 0 && a.state.pid == pid && a.state.ports != ports {
		a.state.ports = ports
		a.state.save()!
	}
}

// port_report tells, for `status`, what the containers publish.
fn (a &App) port_report(client &engine.Client) ![]string {
	// A port is recorded before it is opened, so an interrupted drc may have left
	// one that nothing listens on.
	forwarded := a.state.ports.filter(tunnel.is_open(it))
	return published_lines(a.host, a.published_containers(client)!, forwarded)
}

// published_lines tells which ports answer on this machine.
fn published_lines(host string, containers []Published, forwarded []int) []string {
	mut lines := []string{}
	for container in containers {
		reachable := container.ports.filter(it in forwarded)
		missing := container.ports.filter(it !in forwarded)
		if reachable.len > 0 {
			lines << '${join_ports(reachable)} by ${container.name}, reachable on localhost here'
		}
		if missing.len > 0 {
			line := '${join_ports(missing)} by ${container.name}, not reachable here'
			// The command is there to be copied, and the image is what the engine says.
			lines << if is_safe_image(container.image) {
				'${line}: `drc --host ${host} ${container_flag} ${container.name} up ${with_registry(container.image)}` tries again and says why'
			} else {
				line
			}
		}
	}
	published := all_ports(containers)
	unused := forwarded.filter(it !in published)
	if unused.len > 0 {
		lines << '${join_ports(unused)} by no container that runs, but open here: an `up` is still at work, or the next one will close it or say why it cannot'
	}
	return lines
}

// is_safe_image tells whether a shell takes a reference as it is.
fn is_safe_image(image string) bool {
	return image != '' && image.bytes().all(it.is_alnum() || it in [`.`, `_`, `-`, `/`, `:`, `@`])
}

fn join_ports(ports []int) string {
	return ports.map(it.str()).join(', ')
}
