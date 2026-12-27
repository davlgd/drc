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

// PortConflict is a port that a new container cannot have here, whereas it could have
// another one.
struct PortConflict {
	Error
	port   int
	reason string
}

fn (c PortConflict) msg() string {
	return c.reason
}

// with_way_out tells how to do without a port that was asked for and is taken. It is
// for a new container: the ports of the others cannot change.
fn with_way_out(err IError, asked []engine.Port) IError {
	port := if err is PortConflict { err.port } else { 0 }
	wanted := asked.filter(it.host == port)
	if port == 0 || wanted.len == 0 {
		return err
	}
	return error('${err.msg()} (`--publish :${wanted[0].container}` lets drc pick a free one)')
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
	return 'localhost:${f.port} does not lead to ${f.container}: ${f.reason}'
}

// parse_ports reads the values of --publish, without the repeated ones: `8080` for
// the same number here and in the container, `8081:8080` for 8081 here, `:8080` for
// a port here that drc picks.
fn parse_ports(values []string) ![]engine.Port {
	mut ports := []engine.Port{}
	for value in values {
		here, inside := value.split_once(':') or { value, value }
		port := engine.Port{
			host:      if here == '' && inside != '' { 0 } else { parse_port(value, here)! }
			container: parse_port(value, inside)!
		}
		if port in ports {
			continue
		}
		if port.host != 0 && ports.any(it.host == port.host) {
			return error('--publish cannot use port ${port.host} here for two ports of the container')
		}
		ports << port
	}
	return ports
}

fn parse_port(value string, digits string) !int {
	port := if digits.len <= 5 && digits.contains_only('0123456789') { digits.int() } else { 0 }
	if port < 1 || port > 65535 {
		return error(publish_usage(value))
	}
	return port
}

fn publish_usage(value string) string {
	return '--publish takes `8080`, `8081:8080` or `:8080`, with ports between 1 and 65535, not `${value}`'
}

// existing_ports returns the ports of a container that are those asked for. When
// drc was to pick one, any other that leads to the right place will do: preferably
// one that can be opened here.
fn (a &App) existing_ports(name string, asked []engine.Port, published []engine.Port) ![]engine.Port {
	mut ports := []engine.Port{}
	for port in asked.filter(it.host != 0) {
		if port !in published {
			return error(refusal(a.host, name, port, published))
		}
		ports << port
	}
	for port in asked.filter(it.host == 0) {
		found := published.filter(it.container == port.container)
		if found.len == 0 {
			return error(refusal(a.host, name, port, published))
		}
		// The one that drc picked, when another was asked for by its number.
		others := found.filter(it !in ports)
		usable := others.filter(it.host in a.state.ports || tunnel.is_free(it.host))
		if usable.len > 0 {
			ports << usable[0]
		} else if others.len > 0 {
			ports << others[0]
		}
	}
	return ports
}

// refusal says why a container that exists cannot have a port. The one that it
// publishes under another number may do: removing the container would lose it.
fn refusal(host string, name string, port engine.Port, published []engine.Port) string {
	others := published.filter(it.container == port.container).map(it.host.str())
	if others.len > 0 {
		return '${name} already exists and publishes its port ${port.container} on ${others.join(', ')}, not on ${port.host}: use that one, or remove the container with ${removal(host, name)}, or pick another name'
	}
	return '${name} already exists and does not publish its port ${port.container} on a fixed port of 127.0.0.1, which only a new container can: remove it with ${removal(host, name)} or pick another name'
}

// picked_lines tells which ports were found for those that drc was to pick.
fn picked_lines(name string, asked []engine.Port, ports []engine.Port) []string {
	mut lines := []string{}
	for port in ports.filter(engine.Port{0, it.container} in asked) {
		// One asked for by its number is only the answer when there is no other.
		if port in asked && ports.any(it.container == port.container && it !in asked) {
			continue
		}
		lines << 'port ${port.container} of ${name} is ${port.host} on localhost here'
	}
	return lines
}

fn host_ports(ports []engine.Port) []int {
	return ports.map(it.host)
}

// Published is a container and the ports it publishes.
struct Published {
	name  string
	image string
	ports []engine.Port
}

// published_containers lists the containers of drc that publish ports now.
fn (a &App) published_containers(client &engine.Client) ![]Published {
	return a.publishers(client, client.list_containers(name_prefix)!.filter(it.is_running))
}

// publishers keeps the containers that publish ports. One whose name drc would
// refuse cannot be managed by it, and no engine creates one.
fn (a &App) publishers(client &engine.Client, among []engine.Container) ![]Published {
	mut containers := []Published{}
	for container in among.filter(is_safe_name(it.name)) {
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

// all_ports returns the ports of the host that the containers use.
fn all_ports(containers []Published) []int {
	mut ports := []int{}
	for container in containers {
		ports << host_ports(container.ports)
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
		for port in host_ports(container.ports) {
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
		for port in container.ports.filter(it.host !in a.state.ports) {
			failures << PortFailure{container.name, port.host, reason}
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
			return PortConflict{
				port:   port
				reason: 'port ${port} is already in use on this machine'
			}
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
		if !tunnel.is_free(port) {
			return PortConflict{
				port:   port
				reason: reason
			}
		}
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
//
// It returns them with the ones that it had to pick. Those are chosen among the
// ports that are free here: the engine tells about the host when the container
// starts.
fn (mut a App) reserve_ports(client &engine.Client, name string, asked []engine.Port) ![]engine.Port {
	if asked.len == 0 {
		return []
	}
	known := host_ports(asked)

	turn := a.state.acquire(a.host)!
	defer {
		turn.release()
	}
	// Listed once the lock is held: a container may have started during the wait.
	for container in a.published_containers(client)! {
		for port in host_ports(container.ports) {
			if port in known && container.name != name {
				return PortConflict{
					port:   port
					reason: 'port ${port} is already published by ${container.name}'
				}
			}
		}
	}
	a.reload()!
	tunnel.check_control(a.host, a.state.local_socket()) or {
		if known.all(it in a.state.ports) {
			// Opened by an older drc, which asked for these ports from the start.
			return asked
		}
		return err
	}
	ports := a.pick_ports(client, asked, tunnel.free_port)!
	for port in host_ports(ports) {
		a.open_port(port)!
	}
	return ports
}

// pick_ports chooses the ports that are left to drc, with a function that returns a
// free one outside of those excluded. It is called with the lock held, so that two
// drc do not pick the same one. The ports of the containers that are stopped are
// excluded too: these would no longer start.
fn (a &App) pick_ports(client &engine.Client, asked []engine.Port, next_free fn (excluded []int) !int) ![]engine.Port {
	if asked.all(it.host != 0) {
		return asked
	}
	mut excluded := all_ports(a.publishers(client, client.list_containers(name_prefix)!)!)
	excluded << a.state.ports
	excluded << host_ports(asked)
	mut ports := []engine.Port{}
	for port in asked {
		host := if port.host != 0 { port.host } else { next_free(excluded)! }
		excluded << host
		ports << engine.Port{host, port.container}
	}
	return ports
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
		reachable := container.ports.filter(it.host in forwarded)
		missing := container.ports.filter(it.host !in forwarded)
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
		lines << '${unused.map(it.str()).join(', ')} by no container that runs, but open here: an `up` is still at work, or the next one will close it or say why it cannot'
	}
	return lines
}

// is_safe_image tells whether a shell takes a reference as it is.
fn is_safe_image(image string) bool {
	return image != '' && image.bytes().all(it.is_alnum() || it in [`.`, `_`, `-`, `/`, `:`, `@`])
}

fn join_ports(ports []engine.Port) string {
	return ports.map(it.str()).join(', ')
}
