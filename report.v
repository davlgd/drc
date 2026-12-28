module main

import encoding.utf8
import engine
import state
import tunnel
import x.json2

// What `ls --json` and `status --json` print. Scripts rely on it: a key is never
// renamed nor removed, and null stands for what is not known, or for the image of a
// container that was not made from one.

// PortReport is a port of a container, and the one that leads to it here.
struct PortReport {
	local     int
	container int
	reachable bool
}

struct ContainerReport {
	name     string
	image    ?string @[json_null]
	status   ?string @[json_null]
	running  ?bool   @[json_null]
	session  bool
	selected bool
	ports    ?[]PortReport @[json_null]
}

struct StatusReport {
	host          string
	tunnel_open   bool
	engine        ?string          @[json_null]
	engine_socket ?string          @[json_null]
	session       ?ContainerReport @[json_null]
	selected      ?ContainerReport @[json_null]
}

// container_reports describes containers that the engine has just listed. It fails
// when the connection is lost, since what it would tell may no longer hold.
fn (a &App) container_reports(client &engine.Client, containers []engine.Container) ![]ContainerReport {
	mut creations := map[string]engine.Creation{}
	for container in containers {
		creations[container.name] = client.container_creation(container.name) or {
			if !engine.is_answer(err) {
				return error('looking at ${container.name}: ${err.msg()}')
			}
			// The others are worth telling about.
			eprintln('drc: the image and the ports of ${container.name} are not known: ${err.msg()}')
			continue
		}
	}
	// Once nothing more is asked, as an inspection may take long.
	open := a.open_ports()
	mut reports := []ContainerReport{}
	for container in containers {
		partial := ContainerReport{
			name:     container.name
			status:   container.status
			running:  container.is_running
			session:  container.name == a.state.container
			selected: container.name == a.selection.name
		}
		creation := creations[container.name] or {
			reports << partial
			continue
		}
		if !creation.exists {
			// Removed since the list was made.
			continue
		}
		mut ports := []PortReport{}
		for port in creation.ports {
			ports << PortReport{
				local:     port.host
				container: port.container
				// One that is stopped may share its number with another that runs.
				reachable: container.is_running && port.host in open
			}
		}
		reports << ContainerReport{
			...partial
			// Not the image of the list, which is a mere number once the tag has moved
			// to another one.
			image: if creation.image == '' { ?string(none) } else { creation.image }
			ports: ports
		}
	}
	return reports
}

// status_report tells what is known without opening a tunnel, as `status` does. What
// the engine does not say is no reason to hide the rest.
fn (a &App) status_report() StatusReport {
	first := a.with_current_record()
	report := first.report_on_tunnel()
	current := a.with_current_record()
	if current.state.pid == first.state.pid {
		return report
	}
	// `down` closed the tunnel meanwhile, or another drc opened a new one, maybe to
	// another engine. The document is about a single one.
	return current.report_on_tunnel()
}

// with_current_record reads the record again, which another drc may have changed since
// this one started. The first one only serves when the file cannot be read: one that is
// missing or damaged loads as empty, which stands for a closed tunnel.
fn (a &App) with_current_record() App {
	return App{
		...a
		state: state.load(a.host) or { a.state }
	}
}

fn (a &App) report_on_tunnel() StatusReport {
	recorded := StatusReport{
		host:          a.host
		engine_socket: if a.state.socket == '' { ?string(none) } else { a.state.socket }
		session:       a.unknown_container(a.state.container)
		selected:      a.unknown_container(a.selection.name)
	}
	if !tunnel.alive(a.state.local_socket(), a.state.pid) {
		return recorded
	}
	answered := a.ask_engine(recorded)
	return StatusReport{
		...answered
		// It may have closed meanwhile.
		tunnel_open: tunnel.alive(a.state.local_socket(), a.state.pid)
	}
}

// ask_engine adds what the engine says to what is recorded.
fn (a &App) ask_engine(recorded StatusReport) StatusReport {
	client := engine.new(a.state.local_socket())
	engine_version := client.version() or {
		eprintln('drc: the engine is unreachable, run `drc --host ${a.host} doctor` for the details: ${err.msg()}')
		return recorded
	}
	answered := StatusReport{
		...recorded
		engine: '${engine_name(a.state.socket)} ${engine_version}'
	}
	// A container that is not in the document is no reason to wait nor to warn.
	names := [a.state.container, a.selection.name].filter(it.starts_with(name_prefix))
	if names.len == 0 {
		return answered
	}
	listed := client.list_containers(name_prefix) or {
		eprintln('drc: the containers are not known: ${err.msg()}')
		return answered
	}
	containers := a.container_reports(client, listed.filter(it.name in names)) or {
		eprintln('drc: the containers are not known: ${err.msg()}')
		return answered
	}
	return StatusReport{
		...answered
		session:  a.known_container(a.state.container, containers)
		selected: a.known_container(a.selection.name, containers)
	}
}

// described_containers returns the session container and the one selected, for the text of
// `status`. It leaves out a name that someone else than drc wrote in the state, since the
// text gives commands to copy.
fn (a &App) described_containers() []string {
	mut names := [a.state.container].filter(it.starts_with(name_prefix) && is_safe_name(it))
	if a.selection.name !in ['', a.state.container] {
		names << a.selection.name
	}
	return names
}

// unknown_container describes a container when the engine cannot be asked.
fn (a &App) unknown_container(name string) ?ContainerReport {
	if name == '' {
		return none
	}
	return ContainerReport{
		name:     name
		session:  name == a.state.container
		selected: name == a.selection.name
	}
}

// known_container finds a container among those of the host. One that is not there
// does not run and has no port, which is not the same as not being known.
fn (a &App) known_container(name string, containers []ContainerReport) ?ContainerReport {
	for container in containers {
		if container.name == name {
			return container
		}
	}
	unknown := a.unknown_container(name)?
	if !name.starts_with(name_prefix) {
		// Written in the state by someone else than drc, which has not looked for it.
		return unknown
	}
	return ContainerReport{
		...unknown
		running: false
		ports:   []PortReport{}
	}
}

// open_ports returns the recorded ports that something listens on here. One is
// recorded before it is opened, so an interrupted drc may have left one that nothing
// has, or that another program took since.
//
// The record is read again: another drc may have started a container since this one
// read it. `up` opens the ports first, so those of a container that was seen running
// before this call are there.
fn (a &App) open_ports() []int {
	return a.with_current_record().state.ports.filter(tunnel.is_open(it))
}

// as_json is the whole output: a single line, with nothing before or after it.
fn as_json[T](report T) !string {
	document := json2.encode(report)
	if !utf8.validate_str(document) {
		// The encoder copies these bytes, and no parser would take them.
		return error('the result holds text that is not valid UTF-8, which JSON does not allow')
	}
	return document
}
