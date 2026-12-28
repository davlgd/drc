module main

import engine
import os
import state
import time
import tunnel

// name_prefix marks the containers drc manages. `ls` lists only these, and
// `rm` refuses anything else, so a mistyped name cannot force-delete a
// container the user runs for other reasons.
const name_prefix = 'drc-'

// keep_alive is the command a session container runs to stay up while doing
// nothing. `tail -f /dev/null` exists in every base image, including ones
// without a full coreutils.
const keep_alive = ['tail', '-f', '/dev/null']!

// settling_time is how long the own command of an image has to run before `up`
// calls the container ready.
const settling_time = time.second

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

	// published_ports are the ports `up` was asked to publish, as typed.
mut:
	published_ports []string
	// keep_cmd asks `up` for the own command of the image.
	keep_cmd bool
	// json asks `ls` and `status` for an output that scripts can read.
	json      bool
	host      string
	selection Selection
	state     state.State
	client    ?engine.Client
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

	if a.state.ports_pending {
		a.open_pending_ports(client) or {
			eprintln('drc: the published ports are not reachable here: ${err.msg()}')
		}
	}

	a.client = client
	return client
}

// open_pending_ports opens the ports of a new tunnel, unless another drc has just
// done so.
fn (mut a App) open_pending_ports(client &engine.Client) ! {
	turn := a.state.acquire(a.host)!
	defer {
		turn.release()
	}
	a.reload()!
	if a.state.ports_pending {
		for failure in a.change_ports(client, [])! {
			eprintln('drc: ${failure.msg()}')
		}
	}
}

// open_tunnel opens a tunnel in place of the one this drc knows.
fn (mut a App) open_tunnel() ! {
	known := a.state.pid
	turn := a.state.acquire(a.host)!
	defer {
		turn.release()
	}
	recorded := state.load(a.host)!
	is_alive := tunnel.alive(recorded.local_socket(), recorded.pid)
	if opened_by_another(known, recorded.pid, is_alive) {
		a.state = recorded
		return
	}
	// Including one that a lost state file left behind, which would keep the
	// published ports, and the control socket the new one is about to take.
	tunnel.close_all(a.host, recorded.local_socket(), recorded.pid)

	socket := if a.state.socket == '' {
		tunnel.discover_socket(a.host)!
	} else {
		a.state.socket
	}
	pid := tunnel.open(a.host, recorded.local_socket(), socket)!
	a.record_tunnel(pid, socket) or {
		// The tunnel is open but nothing records it; closing it now is better
		// than leaving one nobody can name.
		tunnel.close(pid)
		return err
	}
}

// opened_by_another tells whether the recorded tunnel can be used instead of
// opening one. Not when it is the one already known: this drc replaces it because
// its engine does not answer, even though ssh still runs.
fn opened_by_another(known int, recorded int, is_alive bool) bool {
	return recorded != known && is_alive
}

// record_tunnel records a tunnel that has just been opened, and does not forward
// any port yet.
fn (mut a App) record_tunnel(pid int, socket string) ! {
	a.reload()!
	a.state.pid = pid
	a.state.socket = socket
	a.state.ports = []
	a.state.ports_pending = true
	a.state.save()!
}

// reload reads the state again. It is called right before changing it, because
// another drc may have done so meanwhile: pulling an image takes long enough
// for the session to move, and writing back what was read at the start would
// silently move it again. The lock keeps the others from writing in between.
fn (mut a App) reload() ! {
	a.state = state.load(a.host)!
}

// forget_tunnel records that the tunnel held by this process is closed. It does
// not take the lock: `down` has to be able to close a tunnel on which another
// drc is stuck, and has nothing to say about one opened since.
fn (mut a App) forget_tunnel(pid int) ! {
	a.reload()!
	if pid != 0 && a.state.pid == pid {
		a.state.pid = 0
		a.state.ports = []
		a.state.ports_pending = false
		a.state.save()!
	}
}

// remember_host makes the host the default one, unless a container is selected:
// other clients may rely on the default. Without any, there is nothing to
// protect.
fn (a &App) remember_host() ! {
	if a.selection.name == '' || state.current_host() == '' {
		state.set_current_host(a.host)!
	}
}

// move_session makes a container the session one, unless a container is
// selected. It returns the one that was.
fn (mut a App) move_session(name string) !string {
	if a.selection.name != '' {
		return a.state.container
	}
	turn := a.state.acquire(a.host)!
	defer {
		turn.release()
	}
	a.reload()!
	previous := a.state.container
	a.state.container = name
	a.state.save()!
	return previous
}

// forget_container clears the session when it is the container given.
fn (mut a App) forget_container(name string) ! {
	a.reload()!
	if a.state.container != name {
		// Nothing to write, so no reason to wait for another drc.
		return
	}
	turn := a.state.acquire(a.host)!
	defer {
		turn.release()
	}
	a.reload()!
	if a.state.container == name {
		a.state.container = ''
		a.state.save()!
	}
}

// target_container returns the container commands are sent to: the one selected
// for this invocation or this shell, or else the session one.
fn (a &App) target_container() !string {
	if a.selection.name != '' {
		return a.selection.name
	}
	if a.state.container == '' {
		return error('no session container on ${a.host}: run `drc --host ${a.host} up <distro>` first')
	}
	// The state file is editable by hand, so what comes out of it is checked
	// like anything else: `rm` force-deletes what this returns.
	if !a.state.container.starts_with(name_prefix) || !is_safe_name(a.state.container) {
		return error('the session container recorded for ${a.host}, `${a.state.container}`, is not one drc manages')
	}
	return a.state.container
}

// container_flag and container_variable are the two ways to select a container.
const container_flag = '--container'
const container_variable = 'DRC_CONTAINER'

// Selection is a container chosen without going through the session, which
// every client of the host shares. Both fields are empty when there is none.
struct Selection {
	name   string
	origin string
}

// select_container applies the same precedence as for the host: explicit flag,
// then environment. An empty variable counts as unset.
fn select_container(flag_value string) !Selection {
	origin, value := if flag_value != '' {
		container_flag, flag_value
	} else {
		container_variable, os.getenv(container_variable)
	}
	if value == '' {
		return Selection{}
	}
	name := managed_name(value) or { return error('${origin}: ${err.msg()}') }
	return Selection{
		name:   name
		origin: origin
	}
}

// named returns the container that `up` or `rm` act on, given what is left of
// their operands, or an empty string when nothing names one. The operand is more
// precise than a variable set for the whole shell, but contradicts a flag of the
// same command. An empty one is refused rather than taken for none: that is what
// an unset variable leaves, and `rm` would remove another container.
fn (s Selection) named(operands []string) !string {
	if operands.len == 0 {
		return s.name
	}
	name := managed_name(operands[0])!
	if s.origin == container_flag && s.name != name {
		return error('${container_flag} says ${s.name} and the operand says ${name}: keep only one')
	}
	return name
}

// check_verb_use refuses the flag for the verbs that act on the whole host. `down`
// would interrupt every container while seeming to stop one. The variable is
// accepted, since it is set for a whole shell.
fn (s Selection) check_verb_use(verb string) ! {
	if s.origin == container_flag && verb in ['down', 'doctor'] {
		return error('`${verb}` acts on the whole host and takes no ${container_flag}')
	}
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

// not_ready says why a container cannot run a command, and what to do about it. It
// says nothing when the container runs, or when the engine does not tell.
fn (a &App) not_ready(client &engine.Client, name string) ?string {
	reason := a.obstacle(client, name) or { return none }
	return if reason == '' { none } else { reason }
}

// obstacle is what prevents a container from running a command, or nothing. It fails when
// the engine does not tell.
fn (a &App) obstacle(client &engine.Client, name string) !string {
	creation := client.container_creation(name)!
	if !creation.exists {
		return a.missing(name)
	}
	current := client.container_state(creation.id, name)!
	// The engine says that it runs, even while it waits to start it again.
	if current.restarting {
		return '${name} keeps restarting: `${engine_cli(a.state.socket)} logs ${name}` on ${a.host} may say why'
	}
	if current.running {
		return ''
	}
	// The command is there to be copied, and the image is what the engine says.
	if !is_plain_word(creation.image) {
		return '${name} is stopped'
	}
	// Some images stop every time, and `up` alone would then be tried for ever.
	return '${name} is stopped: `${a.command_on(name)} up ${with_registry(creation.image)}` starts it again, with its files. If it stops again, `${engine_cli(a.state.socket)} logs ${name}` on ${a.host} may say why'
}

fn (a &App) missing(name string) string {
	return '${name} does not exist on ${a.host}: create it with `${a.command_on(name)} up <distro>`'
}

// command_on starts a command that a message gives, for one container and no other.
fn (a &App) command_on(name string) string {
	return 'drc --host ${a.host} ${container_flag} ${name}'
}

// or_missing returns an error of the engine, unless its reason is that the container
// does not exist.
fn (a &App) or_missing(client &engine.Client, name string, refusal IError) IError {
	if !engine.is_not_found(refusal) {
		return refusal
	}
	creation := client.container_creation(name) or { return refusal }
	return if creation.exists { refusal } else { error(a.missing(name)) }
}

// removal is the command that a message gives to remove a container. It names the host,
// since another one may be remembered, with a container of the same name.
fn removal(host string, name string) string {
	return '`drc --host ${host} rm ${name}`'
}

// managed_name turns a user-supplied container name into one drc manages.
// The prefix is what `ls` lists and what `rm` is willing to delete, so a name
// that skipped it would create a container invisible to both.
fn managed_name(name string) !string {
	if name == '' || name == name_prefix {
		return error('a container name is required')
	}
	// The engine would take `drc---keep_cmd`, but nobody means it.
	if name.starts_with('-') {
		return error('container name `${name}` starts with a dash: an option must be one that drc knows, before the operands')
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
	return with_registry(image_aliases[name] or { name })
}

// with_registry does the same for a name that the engine gave. The aliases are those
// of drc: to the engine, `arch` is an image of that name.
fn with_registry(image string) string {
	slash := image.index('/') or { return 'docker.io/library/${image}' }
	registry := image[..slash]
	if registry.contains('.') || registry.contains(':') || registry == 'localhost' {
		return image // already carries a registry
	}
	return 'docker.io/${image}'
}
