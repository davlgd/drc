module main

import engine
import state
import tunnel

// name_prefix marks the containers drc manages. `ls` lists only these, and
// `rm` refuses anything else, so a mistyped name cannot force-delete a
// container the user runs for other reasons.
const name_prefix = 'drc-'

// keep_alive is the command a session container runs to stay up while doing
// nothing. `tail -f /dev/null` exists in every base image, including ones
// without a full coreutils.
const keep_alive = ['tail', '-f', '/dev/null']!

// image_aliases spell out distributions whose image name differs from the
// name people use for them.
const image_aliases = {
	'arch':       'archlinux'
	'leap':       'opensuse/leap'
	'tumbleweed': 'opensuse/tumbleweed'
}

// App carries what every command needs: which host, the state recorded for
// it, and a lazily opened connection to its engine.
struct App {

	// published_ports are the container ports `up` was asked to expose, and
	// which the tunnel forwards here.
mut:
	published_ports []int
	host            string
	state           state.State
	client          ?engine.Client
}

// new_app resolves the target host and loads its state. The engine is not
// contacted yet: `status` and `down` must work even when nothing is running.
fn new_app(host string) !App {
	if host == '' {
		return error('no host: pass --host <ssh-host>, set DRC_HOST, or run `drc --host <ssh-host> up <distro>` once')
	}
	if !is_safe_host(host) {
		return error('`${host}` is not a usable ssh host name')
	}
	return App{
		host:  host
		state: state.load(host)!
	}
}

// connect returns a client for the host's engine, opening or reopening the
// SSH tunnel as needed. Callers never have to think about the tunnel.
fn (mut a App) connect() !engine.Client {
	if client := a.client {
		return client
	}

	if !tunnel.alive(a.state.local_socket(), a.state.pid) {
		a.open_tunnel()!
	}

	mut client := engine.new(a.state.local_socket())
	client.ping() or {
		// The port answers but the engine does not: the forward points at a
		// socket that is gone. Forget the cached path so it is looked up
		// again, then rebuild once before giving up.
		a.state.socket = ''
		a.open_tunnel()!
		client = engine.new(a.state.local_socket())
		client.ping() or {
			return error('no container engine answering on ${a.host}: ${err.msg()}')
		}
	}

	a.client = client
	return client
}

fn (mut a App) open_tunnel() ! {
	if a.state.pid != 0 && tunnel.is_ours(a.state.pid, a.host, a.state.local_socket()) {
		tunnel.close(a.state.pid)
	}

	if a.state.socket == '' {
		a.state.socket = tunnel.discover_socket(a.host)!
	}

	pid := tunnel.open(a.host, a.state.local_socket(), a.state.socket, a.state.ports)!
	a.state.pid = pid
	a.state.save() or {
		// The tunnel is open but nothing records it; closing it now is better
		// than leaving one nobody can name.
		tunnel.close(pid)
		return err
	}
}

// reopen_with_ports records a new set of published ports and drops the
// tunnel, so the next connection forwards them.
fn (mut a App) reopen_with_ports(ports []int) ! {
	if a.state.pid != 0 && tunnel.is_ours(a.state.pid, a.host, a.state.local_socket()) {
		tunnel.close(a.state.pid)
	}
	a.state.pid = 0
	a.state.ports = ports
	a.client = none
	a.state.save()!
}

// session_container returns the container commands are sent to.
fn (a &App) session_container() !string {
	if a.state.container == '' {
		return error('no session container on ${a.host}: run `drc up <distro>` first')
	}
	// The state file is editable by hand, so what comes out of it is checked
	// like anything else: `rm` force-deletes what this returns.
	if !a.state.container.starts_with(name_prefix) || !is_safe_name(a.state.container) {
		return error('the session container recorded for ${a.host}, `${a.state.container}`, is not one drc manages')
	}
	return a.state.container
}

// is_safe_host keeps host names to what ssh reads as a destination and what
// can name a file in the state directory. A leading dash would be taken for
// an ssh option, and a slash would place the state file outside ~/.drc.
fn is_safe_host(host string) bool {
	if host == '' || host.starts_with('-') {
		return false
	}
	return !host.contains('/') && !host.contains('\\')
}

// engine_cli is the command line tool that goes with a socket. `enter` hands
// the terminal to it, because a real terminal needs raw mode and window-resize
// handling that the ssh client already gets right.
fn engine_cli(socket string) string {
	return if socket.contains('podman') { 'podman' } else { 'docker' }
}

// engine_name is what to call the engine when talking to the user.
fn engine_name(socket string) string {
	return if socket.contains('podman') { 'Podman' } else { 'Docker' }
}

// grants_host_root reports whether reaching this socket is as good as being
// root on the remote host. The rootful Docker socket is: anyone who can talk
// to it can start a privileged container that mounts the whole filesystem.
fn grants_host_root(socket string) bool {
	return socket == '/var/run/docker.sock' || socket == '/run/docker.sock'
}

// container_name derives a stable container name from an image reference, so
// that repeating `drc up alpine` reuses the same container.
//
// Only the last segment is kept, so `ghcr.io/me/build` and `library/build`
// would collide. Pass an explicit name when that matters.
fn container_name(reference string) !string {
	mut name := reference.all_after_last('/')
	if name.contains(':') {
		name = name.all_before(':')
	}
	// Derived names go through the same gate as supplied ones: a reference
	// holding a digest or a trailing slash would otherwise produce a name
	// `enter` later refuses, long after the container was created.
	return managed_name(name) or {
		error('cannot derive a container name from `${reference}`: pass one, as in `drc up ${reference} <name>`')
	}
}

// managed_name turns a user-supplied container name into one drc manages.
// The prefix is what `ls` lists and what `rm` is willing to delete, so a name
// that skipped it would create a container invisible to both.
fn managed_name(name string) !string {
	if name == '' || name == name_prefix {
		return error('a container name is required')
	}
	full := if name.starts_with(name_prefix) { name } else { name_prefix + name }
	if !is_safe_name(full) {
		return error('container name `${name}` may only hold letters, digits, dot, dash and underscore')
	}
	return full
}

// is_safe_name keeps container names to what both the engine and a remote
// shell accept without interpretation, since `enter` passes one to ssh.
fn is_safe_name(name string) bool {
	if name == '' {
		return false
	}
	for character in name {
		is_allowed := character.is_alnum() || character in [`-`, `_`, `.`]
		if !is_allowed {
			return false
		}
	}
	return true
}

// qualify_image expands a short distribution name into a fully qualified
// reference. Podman refuses ambiguous short names when no terminal is
// available to answer its prompt, so the registry is always spelled out.
fn qualify_image(name string) string {
	image := image_aliases[name] or { name }

	slash := image.index('/') or { return 'docker.io/library/${image}' }
	registry := image[..slash]
	if registry.contains('.') || registry.contains(':') || registry == 'localhost' {
		return image // already carries a registry
	}
	return 'docker.io/${image}'
}
