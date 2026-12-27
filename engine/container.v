module engine

import json2
import net.urllib

// loopback is the only address of the host on which ports are published.
const loopback = '127.0.0.1'

// Port is a port of a container, and the one of the host that leads to it. A host
// port of 0 is one that is still to be picked.
pub struct Port {
pub:
	host      int
	container int
}

// str names the mapping, or the number alone when both are the same.
pub fn (p Port) str() string {
	return if p.host == p.container { '${p.host}' } else { '${p.host} -> ${p.container}' }
}

// Container is the subset of a container's description that drc reports.
pub struct Container {
pub:
	name   string
	image  string
	status string
	// is_running is what makes its ports answer.
	is_running bool
}

pub struct ContainerSummary {
	names  []string @[json: 'Names']
	image  string   @[json: 'Image']
	state  string   @[json: 'State']
	status string   @[json: 'Status']
}

pub struct CreateRequest {
	image string @[json: 'Image']
	// cmd is left out to keep the command of the image.
	cmd         ?[]string              @[json: 'Cmd']
	hostname    string                 @[json: 'Hostname']
	exposed     map[string]EmptyObject @[json: 'ExposedPorts']
	host_config HostConfig             @[json: 'HostConfig']
}

// EmptyObject is the `{}` the API expects as the value of an exposed port.
pub struct EmptyObject {}

pub struct HostConfig {
	port_bindings map[string][]PortBinding @[json: 'PortBindings']
}

pub struct PortBinding {
	host_ip   string @[json: 'HostIp']
	host_port string @[json: 'HostPort']
}

pub struct CreatedBody {
	id string @[json: 'Id']
}

pub struct VersionBody {
	version string @[json: 'Version']
}

// ping reports whether the engine answers, and is the cheapest way to tell a
// live tunnel from a stale one.
pub fn (c &Client) ping() ! {
	c.do(path: '/_ping')!
}

// version reports the engine's own version string.
pub fn (c &Client) version() !string {
	response := c.do(path: '/version')!
	return json2.decode[VersionBody](response.body.bytestr())!.version
}

// ensure_image pulls a reference unless the engine already has it. Pulling is
// by far the slowest thing drc does, so it is skipped whenever possible.
pub fn (c &Client) ensure_image(reference string) ! {
	if c.has_image(reference) {
		return
	}
	c.pull_image(reference)!
}

// create_container creates a container named name from reference, and returns its
// identifier. It runs cmd, or the own command of the image when cmd is empty.
//
// Each published port is bound to the host's loopback interface, never to a public
// one: reaching it is the tunnel's job, not the network's.
pub fn (c &Client) create_container(name string, reference string, cmd []string, ports []Port) !string {
	body := json2.encode(create_request(name, reference, cmd, ports), escape_unicode: true)
	response := c.do(
		method:       'POST'
		path:         '/containers/create?name=${escape(name)}'
		content_type: 'application/json'
		body:         body.bytes()
	) or {
		return error('creating ${name}: ${err.msg()}')
	}
	// A reply that cannot be read gives no identifier either.
	created := json2.decode[CreatedBody](response.body.bytestr()) or { CreatedBody{} }
	if created.id == '' {
		return error('creating ${name}: the engine gave no identifier, so the container may exist without having been started')
	}
	return created.id
}

// create_request describes the container to create.
fn create_request(name string, reference string, cmd []string, ports []Port) CreateRequest {
	mut exposed := map[string]EmptyObject{}
	mut bindings := map[string][]PortBinding{}
	for port in ports {
		key := '${port.container}/tcp'
		exposed[key] = EmptyObject{}
		bindings[key] << PortBinding{
			host_ip:   loopback
			host_port: '${port.host}'
		}
	}

	return CreateRequest{
		image:       reference
		cmd:         if cmd.len > 0 { cmd } else { ?[]string(none) }
		hostname:    name
		exposed:     exposed
		host_config: HostConfig{
			port_bindings: bindings
		}
	}
}

// is_port_taken tells whether a container could not start because another program
// of the host has one of its ports. Engines only say so in the message.
pub fn is_port_taken(err IError) bool {
	message := err.msg().to_lower()
	return message.contains('already allocated') || message.contains('address already in use')
}

// taken_port returns the port of the host that such a message names, or 0.
pub fn taken_port(err IError) int {
	message := err.msg()
	for start in ['${loopback}:', 'bind port '] {
		if message.contains(start) {
			return message.all_after(start).int()
		}
	}
	return 0
}

// start_container starts a created or stopped container. Starting one that is
// already running is not an error.
pub fn (c &Client) start_container(id string, name string) ! {
	c.do(method: 'POST', path: '/containers/${escape(id)}/start') or {
		return error_with_code('starting ${name}: ${err.msg()}', err.code())
	}
}

// container_state tells whether a container runs, and how it ended if not.
pub fn (c &Client) container_state(id string, name string) !ContainerState {
	response := c.do(path: '/containers/${escape(id)}/json') or {
		return error('looking at ${name}: ${err.msg()}')
	}
	return json2.decode[StateBody](response.body.bytestr())!.state
}

// image_command returns the own command of an image, which is empty when it only has
// an entrypoint.
pub fn (c &Client) image_command(reference string) ![]string {
	response := c.do(path: '/images/${escape(reference)}/json')!
	return json2.decode[ImageBody](response.body.bytestr())!.config.cmd or { []string{} }
}

// remove_container deletes a container, stopping it first if needed. Its anonymous
// volumes go with it, since nothing else leads to them. The engine keeps the named ones,
// and those that another container uses.
pub fn (c &Client) remove_container(name string) ! {
	c.do(method: 'DELETE', path: '/containers/${escape(name)}?force=true&v=true') or {
		return error('removing ${name}: ${err.msg()}')
	}
}

// discard_container deletes a container that could not start, by its identifier.
// The engine refuses if it runs after all, because someone else started it.
pub fn (c &Client) discard_container(id string) ! {
	// Its anonymous volumes go with it: it could not start, so they hold nothing.
	c.do(method: 'DELETE', path: '/containers/${escape(id)}?v=true') or {
		if !is_not_found(err) {
			return error('removing the container that could not start: ${err.msg()}')
		}
	}
}

// Creation is what a container was created with, which no longer changes.
pub struct Creation {
pub:
	exists bool
	id     string
	// image is empty for a container that was not made from one.
	image string
	// image_id does not change when the tag moves to another image.
	image_id string
	// cmd is empty when the image only has an entrypoint.
	cmd []string
	// ports are those bound to the loopback of the host. They are read here
	// rather than in the list of containers, where some versions of Podman
	// merge the ones that follow each other.
	ports []Port
}

// container_creation returns what a container was created with. `exists` is false
// when there is none of that name.
pub fn (c &Client) container_creation(name string) !Creation {
	response := c.do(path: '/containers/${escape(name)}/json') or {
		if is_not_found(err) {
			return Creation{}
		}
		return err
	}
	return decode_creation(response.body.bytestr())
}

fn decode_creation(body string) !Creation {
	inspected := json2.decode[InspectBody](body)!
	mut ports := []Port{}
	for key, bindings in inspected.host_config.port_bindings {
		if key.ends_with('/tcp') {
			for binding in bindings.filter(it.host_ip == loopback) {
				port := binding.host_port.int()
				// Docker keeps a range such as `8000-8010` as it was asked for, which
				// does not say which port it took.
				if port > 0 && port <= 65535 && port.str() == binding.host_port {
					ports << Port{port, key.int()}
				}
			}
		}
	}
	ports.sort(a.host < b.host)
	return Creation{
		exists:   true
		id:       inspected.id
		image:    inspected.config.image
		image_id: inspected.image_id
		cmd:      inspected.config.cmd or { []string{} }
		ports:    ports
	}
}

pub struct InspectBody {
	id          string        @[json: 'Id']
	image_id    string        @[json: 'Image']
	config      InspectConfig @[json: 'Config']
	host_config HostConfig    @[json: 'HostConfig']
}

pub struct InspectConfig {
	image string    @[json: 'Image']
	cmd   ?[]string @[json: 'Cmd']
}

pub struct ImageBody {
	config InspectConfig @[json: 'Config']
}

pub struct StateBody {
	state ContainerState @[json: 'State']
}

pub struct ContainerState {
pub:
	running bool @[json: 'Running']
	// restarting is set, with running, while the engine waits before it runs a command
	// that has ended again, as another client may have asked for.
	restarting bool   @[json: 'Restarting']
	exit_code  int    @[json: 'ExitCode']
	started_at string @[json: 'StartedAt']
}

// list_containers returns the containers whose name starts with prefix,
// including stopped ones.
pub fn (c &Client) list_containers(prefix string) ![]Container {
	filters := escape('{"name":["${prefix}"]}')
	response := c.do(path: '/containers/json?all=true&filters=${filters}') or {
		return error('listing containers: ${err.msg()}')
	}

	return decode_containers(response.body.bytestr())!.filter(it.name.starts_with(prefix))
}

fn decode_containers(body string) ![]Container {
	return json2.decode[[]ContainerSummary](body)!.map(Container{
		name:       if it.names.len > 0 { it.names[0].trim_left('/') } else { '?' }
		image:      it.image
		status:     it.status
		is_running: it.state == 'running'
	})
}

fn (c &Client) has_image(reference string) bool {
	c.do(path: '/images/${escape(reference)}/json') or { return false }
	return true
}

// pull_image streams a pull to completion. The engine answers 200 as soon as
// the transfer starts, so failures only show up inside the stream and the
// body must be read to the end before the image can be considered present.
fn (c &Client) pull_image(reference string) ! {
	name, tag := split_reference(reference)
	query := 'fromImage=${escape(name)}&tag=${escape(tag)}'

	response := c.do(method: 'POST', path: '/images/create?${query}') or {
		return error('pulling ${reference}: ${err.msg()}')
	}
	for line in response.body.bytestr().split('\n') {
		trimmed := line.trim_space()
		if trimmed == '' {
			continue
		}
		if progress := json2.decode[PullProgress](trimmed) {
			if progress.error != '' {
				return error('pulling ${reference}: ${progress.error}')
			}
		}
	}
}

pub struct PullProgress {
	error string
}

// split_reference separates an image reference into repository and tag,
// defaulting to latest. Only the part after the last slash may hold a tag, so
// a port in a registry host is not mistaken for one.
fn split_reference(reference string) (string, string) {
	// A digest is not a tag: `image@sha256:abc` must stay whole, or the pull
	// would ask for an image called `image@sha256` tagged `abc`.
	if reference.contains('@') {
		return reference, ''
	}
	slash := reference.last_index('/') or { -1 }
	colon := reference.last_index(':') or { -1 }
	if colon > slash {
		return reference[..colon], reference[colon + 1..]
	}
	return reference, 'latest'
}

fn escape(text string) string {
	return urllib.query_escape(text)
}
