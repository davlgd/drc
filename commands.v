module main

import engine
import os
import state
import time
import tunnel

// container_marker is the prefix a `cp` argument uses to mean "inside the
// container", mirroring the familiar host:path notation of scp.
const container_marker = ':'

// column_gap is the space between two columns of `ls` output.
const column_gap = 3

// up_action creates or restarts a container and makes it the session one, unless
// it was selected: a client that selects its container leaves alone everything
// the others rely on.
fn up_action(mut app App, args []string) !int {
	image := qualify_image(args[0])
	mut name := app.selection.named(args[1..])!
	if name == '' {
		name = container_name(image)!
	}

	asked := parse_ports(app.published_ports)!

	mut client := app.connect()!
	// Recorded as soon as the host has proved reachable, not at the end: a
	// failure below would otherwise leave `status` and `doctor` unable to say
	// which host was being worked on.
	app.remember_host()!

	own, promised := app.start(mut client, name, image, asked) or {
		// Nothing uses the ports reserved for it. Why it failed matters more
		// than a failure here, which is only said.
		app.announce_ports(client, name, [])
		return err
	}
	previous := app.move_session(name) or {
		return error('${name} was started, but could not be recorded as the session, and any port it publishes may not be reachable here: ${err.msg()} (run the same command again)')
	}

	// Before anything that fails: the container runs and the session has moved.
	for note in up_notes(app.selection, name, previous, app.host, resolve_host('')) {
		eprintln('drc: ${note}')
	}
	if app.selection.name == '' && is_agent(os.getenv(agent_variable)) {
		eprintln('drc: ${shared_note(name, app.host)}')
	}

	// The ports asked for are part of what `up` promises.
	silent := app.announce_ports(client, name, host_ports(own))
	unreachable := promised.filter(it.host in silent)
	if unreachable.len > 0 {
		// Without the list, the error is only less precise: `up` fails anyway.
		containers := client.list_containers(name_prefix) or { [] }
		if containers.any(it.name == name && !it.is_running) {
			return error('${name} stopped as soon as it was started, so nothing it publishes is reachable')
		}
		return error('${name} was started, but not everything it publishes is reachable here: ${join_ports(unreachable)}')
	}

	println('${name} (${image}) ready on ${app.host}')
	for line in picked_lines(name, asked, promised) {
		println(line)
	}
	return 0
}

// start runs a container, creating it if needed, and returns the ports it
// publishes, then those among them that were asked for.
//
// One that already exists is reused, but only if it came from the image being
// asked for. Otherwise `drc up debian build` would report a Debian and hand back
// the Alpine created earlier under the same name. The same goes for its ports.
fn (mut a App) start(mut client engine.Client, name string, image string, asked []engine.Port) !([]engine.Port, []engine.Port) {
	existing := client.container_creation(name)!
	if !existing.exists {
		ports := a.create(mut client, name, image, asked)!
		return ports, ports
	}
	if existing.image == '' {
		return error('${name} already exists, and was not made from an image: remove the container and what it holds with ${removal(a.host, name)} or pick another name')
	}
	// Another client may have used a short name, which Docker keeps.
	if with_registry(existing.image) !in [image, '${image}:latest'] {
		return error('${name} already exists, from ${existing.image}: remove the container and what it holds with ${removal(a.host, name)} or pick another name')
	}
	if a.keep_cmd {
		a.check_command(client, name, existing)!
	}
	ports := a.existing_ports(name, asked, existing.ports)!
	// Said before what may fail, since the errors tell how to remove the container.
	if is_agent(os.getenv(agent_variable)) {
		eprintln('drc: ${existed_note(name)}')
	}
	a.reserve_ports(client, name, ports) or {
		if ports.any(it.host !in a.state.ports && (tunnel.is_open(it.host) || tunnel.is_answered(it.host))) {
			return error('${err.msg()} (free that port here, or remove the container and what it holds with ${removal(a.host, name)})')
		}
		return err
	}
	a.restart(client, existing.id, name) or {
		if engine.is_not_found(err) {
			return error('${name} was removed by someone else before it could start: run the same command again (${err.msg()})')
		}
		return err
	}
	// Even one that ran already: another drc may have just started it.
	if a.keep_cmd || existing.cmd != keep_alive[..] {
		a.watch_command(client, existing.id, name)!
	}
	return existing.ports, ports
}

// restart starts a container that exists, unless it runs already. The user may not
// have chosen its ports, and cannot change them.
fn (a &App) restart(client &engine.Client, id string, name string) ! {
	client.start_container(id, name) or {
		if engine.is_port_taken(err) {
			return error('${a.start_failure(err).msg()} (free that port on ${a.host}, or remove the container and what it holds with ${removal(a.host, name)})')
		}
		return err
	}
}

// check_command refuses a container that has another command than its image, since
// only a new one can run it. An image may well have the same command as drc.
fn (a &App) check_command(client &engine.Client, name string, existing engine.Creation) ! {
	advice := 'remove the container and what it holds with ${removal(a.host, name)} or pick another name'
	own := client.image_command(existing.image_id) or {
		if !engine.is_not_found(err) {
			return error('looking at the image of ${name}: ${err.msg()}')
		}
		return error('${name} already exists, and its image does not say whether it has its command (${err.msg()}): ${advice}')
	}
	if existing.cmd != own {
		return error('${name} already exists, without the command of its image, and only a new container can run it: ${advice}')
	}
}

// watch_command makes sure that a container lasts, when it does not run the command
// of drc. Many images have a shell for command, which ends at once without a
// terminal.
fn (a &App) watch_command(client &engine.Client, id string, name string) ! {
	watch := time.new_stopwatch()
	mut started_at := ''
	for {
		// Before asking, since the answer may take long and tell an old state.
		is_last := watch.elapsed() >= settling_time
		current := client.container_state(id, name) or {
			return error('${err.msg()} (${name} was started, but its command may not last: run the same command again)')
		}
		a.check_lasts(current, name)!
		// Another client may have asked the engine to do so.
		if started_at !in ['', current.started_at] {
			return error('${name} does not last: its command ended and was started again. ${a.logs_advice(name)}')
		}
		if is_last {
			return
		}
		started_at = current.started_at
		time.sleep(100 * time.millisecond)
	}
}

// check_lasts refuses a container whose command has ended just after its start.
fn (a &App) check_lasts(current engine.ContainerState, name string) ! {
	if !current.running || current.restarting {
		return error('${name} stopped at once: its command ended with exit code ${current.exit_code}. ${a.logs_advice(name)}')
	}
}

fn (a &App) logs_advice(name string) string {
	return '`${engine_cli(a.state.socket)} logs ${name}` on ${a.host} may say why, and ${removal(a.host, name)} removes the container and what it holds'
}

// start_failure makes clear on which machine a port is in use, for an error that
// is_port_taken recognises.
fn (a &App) start_failure(err IError) IError {
	return error('a port is already in use on ${a.host}: ${err.msg()}')
}

// create creates a container and starts it.
//
// Only the engine knows whether a port is free on the host, and it only says so
// when the container starts. A container that cannot is removed, since its ports
// can no longer change, and drc tries others if it had picked them.
fn (mut a App) create(mut client engine.Client, name string, image string, asked []engine.Port) ![]engine.Port {
	mut attempts := if asked.any(it.host == 0) { 3 } else { 1 }
	for {
		attempts--
		mut ports := a.reserve_ports(client, name, asked) or { return with_way_out(err, asked) }
		client.ensure_image(image)!
		// Another drc may have closed them during a long pull. One that drc had picked
		// and that was taken since is picked again; one that was asked for fails again.
		ports = a.reserve_ports(client, name, ports) or {
			if ports == asked {
				return with_way_out(err, asked)
			}
			a.reserve_ports(client, name, asked) or { return with_way_out(err, asked) }
		}
		command := if a.keep_cmd { []string{} } else { keep_alive[..] }
		id := client.create_container(name, image, command, ports)!
		// By its identifier: another client may have replaced it under the same name.
		client.start_container(id, name) or {
			if engine.is_not_found(err) {
				return error('${name} was removed by someone else before it could start: run the same command again (${err.msg()})')
			}
			if !engine.is_port_taken(err) {
				return error('${err.msg()} (${name} was created but may not be running: ${removal(a.host, name)} removes it, to try again with something else)')
			}
			busy := engine.taken_port(err)
			failure := with_way_out(PortConflict{
				port:   busy
				reason: a.start_failure(err).msg()
			}, asked)
			client.discard_container(id) or {
				return error('${failure.msg()}, and ${err.msg()} (${name} may still exist: unless another drc uses it, ${removal(a.host, name)} removes it)')
			}
			// Another number for the others would not help one that was asked for.
			if attempts > 0 && (busy == 0 || !asked.any(it.host == busy)) {
				continue
			}
			return failure
		}
		if a.keep_cmd {
			a.watch_command(client, id, name)!
		}
		return ports
	}
	return []
}

// announce_ports updates the ports after a change to a container that has the
// ports `own`, and says on stderr which of them do not answer here. Those of the
// other containers are left to `status`. It returns the ones that are not known to
// answer.
fn (mut a App) announce_ports(client &engine.Client, name string, own []int) []int {
	failures := a.sync_ports(client, own) or {
		eprintln('drc: the published ports are not up to date here: ${err.msg()}')
		return own
	}
	for failure in failures.filter(it.concerns(name)) {
		eprintln('drc: ${failure.msg()}')
	}
	// One that failed may still be recorded, when it could not be closed.
	failed := failures.map(it.port)
	return own.filter(it in failed || it !in a.state.ports)
}

// up_notes says where the next commands go when that may surprise: this client,
// or the others that share the session.
fn up_notes(selection Selection, name string, session string, host string, default_host string) []string {
	if selection.name == '' {
		if session == '' || session == name {
			return []
		}
		return ['session moved from ${session} to ${name}']
	}

	mut notes := []string{}
	if selection.name != name {
		notes << 'commands still go to ${selection.name}, because of ${selection.origin}'
	}
	if default_host != host {
		notes << 'commands still go to ${default_host} by default: for ${host}, pass --host or set DRC_HOST'
	}
	return notes
}

// agent_variable is set by coding agents, and by those who run them. drc does not look
// for each agent by its own variables, and never prints the value.
const agent_variable = 'AI_AGENT'

// is_agent tells whether a value of this variable stands for an agent.
fn is_agent(value string) bool {
	return value.trim_space().to_lower() !in ['', '0', 'false', 'no', 'off']
}

// An agent is told what it may not expect of its container. A person knows it, and would
// not want to read it each time.
fn shared_note(name string, host string) string {
	return '${name} is now the session container of ${host}, which is shared: others may change or remove it, or make your next commands go to another one. `drc help agents` tells how to have your own'
}

fn existed_note(name string) string {
	return '${name} existed already, with what was done in it before: if it is not yours, choose another name'
}

// exec_action runs a command in the target container, arguments untouched.
fn exec_action(mut app App, args []string) !int {
	return app.exec(args)
}

// shell_action runs a shell line in the target container. It takes exactly
// one operand: joining several would silently collapse the spacing and
// quoting the caller's shell had already resolved.
fn shell_action(mut app App, args []string) !int {
	return app.exec(['sh', '-c', args[0]])
}

// exec runs a command in the target container and mirrors its exit code.
fn (mut a App) exec(command []string) !int {
	// Looked at first: opening the tunnel would reuse the descriptor of a
	// standard input that is closed.
	stdin := redirected_stdin()
	container := a.target_container()!
	mut client := a.connect()!

	return client.exec(container, engine.ExecOptions{
		cmd:   command
		stdin: stdin
	}) or {
		// The words of the engine differ from one to the other, and do not tell what
		// to do.
		said := err
		if engine.is_about_the_target(said) {
			return error(a.not_ready(client, container) or { return said })
		}
		return said
	}
}

// copy_action copies between the local machine and the target container.
// Exactly one side must be prefixed with ":".
fn copy_action(mut app App, args []string) !int {
	source, destination := args[0], args[1]
	from_container := source.starts_with(container_marker)
	to_container := destination.starts_with(container_marker)
	if from_container == to_container {
		return error('exactly one path must start with ":", as in `drc cp ./run.sh :/tmp/`')
	}

	container := app.target_container()!
	mut client := app.connect()!

	if to_container {
		remote := destination.trim_string_left(container_marker)
		skipped := client.copy_to(container, source, remote) or {
			return app.upload_failure(client, container, source, remote, err)
		}
		println('${source} -> ${container}:${remote}')
		if skipped > 0 {
			eprintln(skipped_symlinks(source, skipped))
		}
	} else {
		remote := source.trim_string_left(container_marker)
		client.copy_from(container, remote, destination) or {
			return app.or_missing(client, container, err)
		}
		println('${container}:${remote} -> ${destination}')
	}
	return 0
}

// upload_failure explains why a copy into a container failed. The engine speaks of a
// missing file, which reads as if it were the one to copy.
fn (a &App) upload_failure(client &engine.Client, name string, source string, destination string, refusal IError) IError {
	// The engine starts from the root, but `mkdir` from the directory of the image.
	directory := if destination.starts_with('/') { destination } else { '/' + destination }
	target := directory.trim_right('/')
	copied := os.base(source.trim_right('/'))
	plain := is_plain_word(directory)
	// These two copy what the directory holds, and have no name of their own.
	nameless := copied in ['.', '..']
	// Only the parent is suggested, so the name itself may hold any character.
	same_name := !nameless && os.base(target) == copied && is_plain_word(os.dir(target))
	if !engine.is_not_found(refusal) {
		// The status is that of any failure, so the words of the engine come first.
		if same_name && refusal.code() >= 400 {
			return error('${refusal.msg()}. If ${target} is a file, give `:${os.dir(target)}` instead: `cp` copies into a directory, without renaming')
		}
		return refusal
	}
	creation := client.container_creation(name) or { return refusal }
	if !creation.exists {
		return error(a.missing(name))
	}
	reason := '${directory} is not a directory of ${name}: `cp` copies into one that exists, without renaming'
	// `mkdir` would create a directory with the name of the source, for `cp` to put it in.
	if same_name {
		return error('${reason}. Give `:${os.dir(target)}` instead')
	}
	if stopped := a.not_ready(client, name) {
		return error('${reason}. ${stopped}')
	}
	if !plain {
		return error(reason)
	}
	// Where the copy lands shows someone who wanted another name that it is not what they get.
	landing := if nameless { '' } else { ', for a copy at ${target}/${copied}' }
	return error('${reason}. `${a.command_on(name)} x mkdir -p ${directory}` creates it${landing}')
}

// skipped_symlinks says what a copy into a container left behind.
fn skipped_symlinks(source string, count int) string {
	symlinks := if count == 1 { '1 symlink' } else { '${count} symlinks' }
	return 'drc: skipped ${symlinks} in ${source}'
}

// enter_action opens an interactive shell in the target container.
//
// Unlike every other verb this one goes through ssh rather than the API: a
// real terminal needs raw mode and window-resize handling, and the ssh client
// already does both correctly on every platform.
fn enter_action(mut app App, _args []string) !int {
	container := app.target_container()!
	if !is_safe_name(container) {
		return error('refusing to open a shell for container name `${container}`')
	}

	// Make sure the container is running before handing over to ssh, which
	// would otherwise report the engine's error instead of drc's.
	mut client := app.connect()!
	app.restart(client, container, container) or { return app.or_missing(client, container, err) }
	// One that was stopped had its ports closed.
	creation := client.container_creation(container) or {
		// The shell does not need them, so this is not a reason to refuse it.
		eprintln('drc: the ports of ${container} could not be read, so they may not be reachable here: ${err.msg()}')
		engine.Creation{}
	}
	app.announce_ports(client, container, host_ports(creation.ports))

	// Which shell to run is decided here, over the API, rather than with a
	// `sh -c 'exec bash || exec sh'` on the far side. ssh flattens its
	// arguments into a remote shell, so that `||` would be the host's: when
	// the engine failed, the fallback opened a shell on the host instead of in
	// the container. This is the very flattening the README warns about.
	mut shell := '/bin/sh'
	probe := client.exec(container, engine.ExecOptions{
		cmd: ['test', '-x', '/bin/bash']
	}) or {
		// The command of the container may have ended at once. When the engine does not
		// say so, the shell is still worth a try.
		if current := client.container_state(container, container) {
			app.check_lasts(current, container) or {
				// Its ports may have been opened while it still ran.
				app.announce_ports(client, container, [])
				return err
			}
		}
		1
	}
	if probe == 0 {
		shell = '/bin/bash'
	}

	cli := engine_cli(app.state.socket)
	return os.system_args(['ssh', '-t', '--', app.host, cli, 'exec', '-it', container, shell])
}

// list_action shows the containers drc manages on this host.
fn list_action(mut app App, _args []string) !int {
	mut client := app.connect()!
	if app.json {
		reports := app.container_reports(client, client.list_containers(name_prefix)!)!
		// Another engine would not know the containers that were listed. No socket only
		// means that the record was lost.
		if app.with_current_record().state.socket !in ['', app.state.socket] {
			return error('another drc connected to another engine of ${app.host} meanwhile: run the same command again')
		}
		println(as_json(reports)!)
		return 0
	}

	containers := client.list_containers(name_prefix)!
	if containers.len == 0 {
		println('no drc container on ${app.host}')
		return 0
	}

	mut rows := [['NAME', 'IMAGE', 'STATUS']]
	for container in containers {
		marker := list_marker(container.name, app.state.container, app.selection.name)
		rows << [container.name, container.image, container.status + marker]
	}
	print_table(rows)
	return 0
}

// list_marker tells which containers commands may go to.
fn list_marker(name string, session string, selected string) string {
	mut roles := []string{}
	if name == session {
		roles << 'session'
	}
	if name == selected {
		roles << 'selected'
	}
	return if roles.len > 0 { '  (${roles.join(', ')})' } else { '' }
}

// status_action summarises what drc currently holds for this host.
fn status_action(mut app App, _args []string) !int {
	if app.json {
		println(as_json(app.status_report())!)
		return 0
	}

	container := if app.state.container == '' { '-' } else { app.state.container }
	println('host       ${app.host}')
	println('state      ${state.directory() or { '?' }}')
	println('session    ${container}')
	if app.selection.name != '' {
		println('selected   ${app.selection.name} (${app.selection.origin})')
	}

	// Everything above is read from disk and always available. The lines below
	// depend on a tunnel, and this command never opens one.
	if !tunnel.alive(app.state.local_socket(), app.state.pid) {
		println('tunnel     closed')
		println('engine     not reached — run `drc --host ${app.host} up <distro>` or `drc --host ${app.host} doctor`')
		return 0
	}
	println('tunnel     ${app.state.local_socket()} -> ${app.state.socket} (ssh pid ${app.state.pid})')

	mut client := engine.new(app.state.local_socket())
	engine_version := client.version() or {
		println('engine     unreachable — ${err.msg()}')
		println('           run `drc --host ${app.host} doctor` for the details')
		return 0
	}
	println('engine     ${engine_name(app.state.socket)} ${engine_version}')
	// Its ports are no reason to hide the rest, as for the engine above.
	for line in app.port_report(client) or { ['unknown — ${err.msg()}'] } {
		println('published  ${line}')
	}
	for name in app.described_containers() {
		reason := app.obstacle(client, name) or { 'the state of ${name} is not known: ${err.msg()}' }
		if reason != '' {
			println('note       ${reason}')
		}
	}
	return 0
}

// remove_action deletes a container, defaulting to the target one.
fn remove_action(mut app App, args []string) !int {
	// Only drc's own containers may be removed. Without this, a mistyped
	// name would force-delete something the user runs for other reasons.
	mut name := app.selection.named(args)!
	if name == '' {
		name = app.target_container()!
	}

	mut client := app.connect()!
	// Only used to close its ports here, which must not prevent the removal: the
	// recorded ones that no container publishes are closed without it.
	creation := client.container_creation(name) or { engine.Creation{} }
	client.remove_container(name) or {
		// It may be gone already, with its ports still open here. Why the removal
		// failed matters more than a failure here, which is only said.
		app.announce_ports(client, name, [])
		return err
	}

	// First, since the container is gone whatever happens next.
	app.announce_ports(client, name, host_ports(creation.ports))

	app.forget_container(name) or {
		return error('${name} was removed, but is still recorded as the session: ${err.msg()}')
	}
	println('${name} removed')
	return 0
}

// down_action closes every SSH tunnel to the host, including any left
// behind by a lost state file, and leaves containers untouched.
fn down_action(mut app App, _args []string) !int {
	closed := tunnel.close_all(app.host, app.state.local_socket(), app.state.pid)

	app.forget_tunnel(app.state.pid)!

	match closed {
		0 { println('no tunnel to ${app.host} was open') }
		1 { println('tunnel to ${app.host} closed') }
		else { println('${closed} tunnels to ${app.host} closed') }
	}
	return 0
}

// doctor_action checks the prerequisites in order and says how to fix the
// first one that fails. Each check depends on the previous one, so it stops
// rather than cascading errors the user cannot act on yet.
fn doctor_action(mut app App, _args []string) !int {
	println('checking ${app.host}\n')

	os.find_abs_path_of_executable('ssh') or {
		return report_failure('ssh client available', 'not found in PATH', 'install OpenSSH, or add ssh to PATH')
	}
	report_success('ssh client available')

	engine_socket := tunnel.discover_socket(app.host) or {
		if err is tunnel.NoEngineSocket {
			report_success('ssh reaches the host')
			return report_failure('engine socket found', err.msg(), 'on ${app.host}, run `systemctl --user enable --now podman.socket`, or start Docker')
		}
		return report_failure('ssh reaches the host', err.msg(), 'check `ssh -S none ${app.host}` and your ~/.ssh/config')
	}
	report_success('ssh reaches the host')

	mut client := app.connect() or {
		return report_failure('engine reachable through ${engine_socket}', err.msg(), 'check that `ssh -S none ${app.host}` can forward a socket, and that on ${app.host} the engine socket is enabled: systemctl --user enable --now podman.socket, or start Docker')
	}
	report_success('engine reachable through ${engine_socket}')

	engine_version := client.version() or {
		return report_failure('engine answers', err.msg(), 'check the container engine service on ${app.host}')
	}
	report_success('engine answers')

	// Reaching a rootful Docker socket is as good as being root on the host:
	// a privileged container can mount the whole filesystem. Whoever runs
	// this should know which of the two they just forwarded.
	if grants_host_root(engine_socket) {
		println('\n${engine_name(engine_socket)} ${engine_version}, ready.')
		println('\nnote: ${engine_socket} grants root on ${app.host} — anything able to')
		println('      reach ~/.drc can start a privileged container there.')
		return 0
	}
	println('\n${engine_name(engine_socket)} ${engine_version}, ready.')
	return 0
}

fn report_success(label string) {
	println('  ok    ${label}')
}

fn report_failure(label string, failure string, remedy string) int {
	println('  FAIL  ${label}\n        ${failure}\n        ${remedy}')
	return 1
}

// redirected_stdin returns the descriptor of standard input when it has been
// redirected, and nothing when it is a terminal. Attaching a terminal to a
// non-interactive command would make it wait for input that is never coming.
//
// Nothing either when it cannot be read: `nohup` opens it for writing only,
// and one that is closed leaves its descriptor to the connection to the
// engine, so forwarding would read the output of the command.
fn redirected_stdin() ?int {
	flags := C.fcntl(0, C.F_GETFL)
	if os.is_atty(0) > 0 || flags == -1 || flags & C.O_ACCMODE == C.O_WRONLY {
		return none
	}
	return 0
}

// print_table aligns rows on their widest cell.
fn print_table(rows [][]string) {
	mut widths := []int{len: rows[0].len}
	for row in rows {
		for index, cell in row {
			if cell.len > widths[index] {
				widths[index] = cell.len
			}
		}
	}

	for row in rows {
		mut line := ''
		for index, cell in row {
			line += cell
			if index < row.len - 1 {
				line += ' '.repeat(widths[index] + column_gap - cell.len)
			}
		}
		println(line.trim_right(' '))
	}
}
