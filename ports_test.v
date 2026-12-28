module main

import engine
import net
import net.unix
import net.urllib
import os
import state
import time
import tunnel
import x.json2

// These run the commands against a fake ssh and a fake engine. Each container is
// a file that holds its status and its ports, and each port open on this machine
// is a file too.

const fake_ssh = r'#!/bin/sh
root=${0%/*}
[ "$1" = -t ] && exit 0
if [ "$1" = -N ]; then
	line="$0 $*"
	while [ $# -gt 1 ]; do
		case "$1" in
		-S) control=$2 ;;
		-L) ln -s "$root/engine.sock" "${2%%:*}" || exit 1 ;;
		esac
		shift
	done
	# The real one goes on without a control socket when another left its own, and
	# takes a moment to create it.
	[ -e "$control" ] && exit 1
	sleep 0.3
	# Under the command line by which drc recognises its tunnels, before the
	# control socket says that it is ready.
	exec perl -e "\$0 = shift; open(F, q(>), shift); close(F); sleep 30" "$line" "$control"
fi
while [ $# -gt 1 ]; do
	case "$1" in
	-O) operation=$2 ;;
	-L) forward=${2%:127.0.0.1:*} ;;
	esac
	shift
done
echo "$operation $forward" >> "$root/requests"
if [ "$operation" = cancel ]; then
	if grep -qxF -- "stuck $forward" "$root/busy"; then
		echo "mux_client_forward: read from master failed"
		exit 255
	fi
	rm -f "$root/open/$forward"
elif grep -qxF -- "$forward" "$root/busy"; then
	echo "mux_client_forward: forwarding request failed: Port forwarding failed"
	exit 255
elif grep -qxF -- "once $forward" "$root/busy"; then
	grep -vxF -- "once $forward" "$root/busy" > "$root/still-busy"
	mv "$root/still-busy" "$root/busy"
	echo "mux_client_forward: forwarding request failed: Port forwarding failed"
	exit 255
elif grep -qxF -- "broken $forward" "$root/busy"; then
	echo "mux_client_forward: read from master failed"
	exit 255
else
	: > "$root/open/$forward"
fi
'

struct Host {
	root string
}

// with_host runs the body with a tunnel that is open, and whose state says that
// it forwards these ports.
fn with_host(recorded []int, body fn (host Host, mut app App) !) ! {
	home := os.getenv('HOME')
	path := os.getenv('PATH')
	// Another host would add a note to what `up` says.
	default_host := os.getenv('DRC_HOST')
	// Short, since a socket path is limited.
	root := os.join_path(os.real_path('/tmp'), 'drc${os.getpid()}')
	host := Host{
		root: root
	}
	for directory in ['open', 'containers', 'commands'] {
		os.mkdir_all(os.join_path(root, directory))!
	}
	os.write_file(os.join_path(root, 'ssh'), fake_ssh)!
	os.chmod(os.join_path(root, 'ssh'), 0o700)!
	os.setenv('HOME', root, true)
	os.setenv('DRC_HOST', '', true)
	os.setenv('PATH', '${root}:${path}', true)
	defer {
		os.setenv('HOME', home, true)
		os.setenv('PATH', path, true)
		os.setenv('DRC_HOST', default_host, true)
		os.rmdir_all(root) or {}
	}
	host.refuses([])!
	mut listener := unix.listen_stream(os.join_path(root, 'engine.sock'))!
	server := spawn serve(mut listener, root)
	defer {
		listener.close() or {}
		server.wait()
	}
	mut app := new_app('myhost')!
	os.symlink(os.join_path(root, 'engine.sock'), app.state.local_socket())!
	defer {
		// rmdir_all leaves a link to a socket that is gone.
		os.rm(app.state.local_socket()) or {}
	}
	os.write_file(app.state.local_socket().replace('.sock', '.ctl'), '')!
	app.state.pid = os.getpid()
	app.state.socket = '/run/docker.sock'
	app.state.ports = recorded
	app.state.save()!
	body(host, mut app)!
}

fn (h Host) runs(name string, ports ...int) ! {
	h.has(name, 'running', ...ports)!
}

fn (h Host) has(name string, status string, ports ...int) ! {
	os.write_file(os.join_path(h.root, 'containers', name), '${status} ${ports.map('${it}:${it}').join(' ')}')!
}

fn (h Host) loses(name string) ! {
	os.rm(os.join_path(h.root, 'containers', name))!
}

// refuses makes ssh fail to open these addresses.
fn (h Host) refuses(addresses []string) ! {
	os.write_file(os.join_path(h.root, 'busy'), addresses.join('\n'))!
}

// sees_the_program_on makes ssh refuse a port that a program has on every
// interface, which the real one does everywhere but on macOS and the BSDs.
fn (h Host) sees_the_program_on(port int) ! {
	$if linux {
		h.refuses(both(port))!
	}
}

// fails_to_start gives the reasons why the next containers do not start.
fn (h Host) fails_to_start(reasons ...string) ! {
	os.write_file(os.join_path(h.root, 'failures'), reasons.join('\n'))!
}

// publishes creates a container with ports as `host:container`.
fn (h Host) publishes(name string, status string, ports ...string) ! {
	os.write_file(os.join_path(h.root, 'containers', name), '${status} ${ports.join(' ')}')!
}

// opened marks ports as open on this machine.
fn (h Host) opened(ports ...int) ! {
	for address in both(...ports) {
		os.write_file(os.join_path(h.root, 'open', address), '')!
	}
}

fn (h Host) open() []string {
	mut addresses := os.ls(os.join_path(h.root, 'open')) or { [] }
	addresses.sort()
	return addresses
}

fn (h Host) was_asked_nothing() bool {
	return !os.exists(os.join_path(h.root, 'requests'))
}

fn serve(mut listener unix.StreamListener, root string) {
	for {
		mut conn := listener.accept() or { return }
		request := whole_request(mut conn)
		if request != '' {
			status, body := answer(root, request)
			// 0 stands for a connection that is lost.
			if status != 0 {
				conn.write_string('HTTP/1.1 ${status} Whatever\r\nContent-Length: ${body.len}\r\nConnection: close\r\n\r\n${body}') or {}
			}
		}
		conn.close() or {}
	}
}

// whole_request reads the body too, which drc sends apart. Closing before it arrives
// would make drc fail.
fn whole_request(mut conn unix.StreamConn) string {
	mut buffer := []u8{len: 65536}
	mut request := ''
	for {
		length := request.all_after('Content-Length: ').int()
		if request.contains('\r\n\r\n') && request.all_after('\r\n\r\n').len >= length {
			return request
		}
		count := conn.read(mut buffer) or { return '' }
		if count == 0 {
			return ''
		}
		request += buffer[..count].bytestr()
	}
	return ''
}

fn answer(root string, request string) (int, string) {
	method := request.all_before(' ')
	target := request.all_after(' ').all_before(' ')
	// Without the version of the API.
	path := if target.starts_with('/v1.') {
		target[target.index_after('/', 1) or { 0 }..]
	} else {
		target
	}
	directory := os.join_path(root, 'containers')
	// The tunnel is closed during this request.
	if path == os.read_file(os.join_path(root, 'closes-at')) or { '' } {
		closed := state.load('myhost') or { return 500, '{}' }
		os.rm(closed.local_socket()) or {}
		return 0, ''
	}
	// Another drc opens another tunnel during this one.
	if path == os.read_file(os.join_path(root, 'replaced-at')) or { '' } {
		mut other := state.load('myhost') or { return 500, '{}' }
		other.pid = os.getppid()
		other.socket = '/run/podman/podman.sock'
		other.container = 'drc-b'
		other.save() or { return 500, '{}' }
	}
	// Another drc closes the ports during this one.
	if path == os.read_file(os.join_path(root, 'closes-ports-at')) or { '' } {
		mut other := state.load('myhost') or { return 500, '{}' }
		other.ports = []
		other.save() or { return 500, '{}' }
	}
	if path.starts_with('/containers/json') {
		if os.exists(os.join_path(directory, 'drc-wedges')) {
			return 500, '{"message":"no answer"}'
		}
		if os.exists(os.join_path(root, 'down')) {
			mut other := new_app('myhost') or { return 500, '{}' }
			other.forget_tunnel(other.state.pid) or { return 500, '{}' }
		}
		// Another drc has just started one that publishes this port.
		if started := os.read_file(os.join_path(root, 'started-meanwhile')) {
			mut other := state.load('myhost') or { return 500, '{}' }
			other.ports = [started.int()]
			other.save() or { return 500, '{}' }
			os.write_file(os.join_path(directory, 'drc-a'), 'running ${started}:80') or {}
		}
		mut listed := []string{}
		for name in os.ls(directory) or { [] } {
			status := (os.read_file(os.join_path(directory, name)) or { '' }).all_before(' ')
			// What Docker lists once the tag has moved to another image.
			listed << '{"Names":["/${name}"],"Image":"sha256:0123","State":"${status}","Status":"${status}"}'
		}
		return 200, '[${listed.join(',')}]'
	}
	if path.starts_with('/containers/create') {
		// What the engine takes from the image when it is not asked for another.
		command := if request.contains('"Cmd":') {
			request.all_after('"Cmd":').all_before(']') + ']'
		} else {
			own_command(root)
		}
		os.write_file(os.join_path(root, 'commands', path.all_after('name=')), command) or {}
		mut ports := []string{}
		parts := request.all_after('"PortBindings":{').split('/tcp":[')
		for i in 1 .. parts.len {
			for binding in parts[i].split('"HostPort":"')[1..] {
				ports << binding.all_before('"') + ':' + parts[i - 1].all_after_last('"')
			}
		}
		os.write_file(os.join_path(directory, path.all_after('name=')), 'created ${ports.join(' ')}') or {}
		if os.exists(os.join_path(root, 'replace-it')) {
			// By another container of the same name.
			os.write_file(os.join_path(root, 'replaced'), '') or {}
		}
		return 201, os.read_file(os.join_path(root, 'created')) or {
			'{"Id":"id-of-${path.all_after('name=')}"}'
		}
	}
	if path.starts_with('/images/') {
		os.write_file(os.join_path(root, 'image-wanted'), '') or {}
		// Another drc acts during the pull.
		interlude := os.join_path(root, 'interlude')
		if os.exists(interlude) {
			mut other := state.load('myhost') or { return 500, '{}' }
			if os.read_file(interlude) or { '' } == 'takes them' {
				// Then a program takes the ports.
				os.write_file(interlude, both(...other.ports).join('\n')) or {}
				for address in both(...other.ports) {
					os.rm(os.join_path(root, 'open', address)) or {}
				}
			}
			other.ports = []
			other.save() or { return 500, '{}' }
			os.mv(interlude, os.join_path(root, 'busy')) or {}
		}
	}
	if path.starts_with('/images/') && path.ends_with('/json') {
		// By its identifier, unless it is asked for to be pulled.
		if path.contains('sha256') && os.exists(os.join_path(root, 'image-removed')) {
			return 404, '{"message":"No such image"}'
		}
		return 200, '{"Config":{"Cmd":${own_command(root)}}}'
	}
	if path == '/version' {
		if os.exists(os.join_path(root, 'no-version')) {
			return 500, '{"message":"no answer"}'
		}
		return 200, '{"Version":"1.2.3"}'
	}
	if !path.starts_with('/containers/') {
		return 200, '{}'
	}
	escaped := path.all_after('/containers/').all_before('?').all_before('/')
	identifier := urllib.query_unescape(escaped) or { return 400, '{}' }
	name := identifier.trim_string_left('id-of-')
	if name != identifier && os.exists(os.join_path(root, 'replaced')) {
		return 404, '{"message":"No such container"}'
	}
	file := os.join_path(directory, name)
	content := os.read_file(file) or { return 404, '{"message":"No such container"}' }
	if method == 'DELETE' {
		if content.starts_with('running') && !path.contains('force=true') {
			return 409, '{"message":"cannot remove a running container"}'
		}
		if !path.contains('v=true') {
			return 500, '{"message":"its anonymous volumes would stay"}'
		}
		os.rm(file) or {}
		return 204, ''
	}
	if path.ends_with('/exec') {
		// Podman has another status than Docker.
		status := if os.exists(os.join_path(root, 'podman')) { 500 } else { 409 }
		return status, '{"message":"cannot run a command in it"}'
	}
	if path.contains('/archive?') {
		if os.exists(os.join_path(root, 'not-a-directory')) {
			return 500, '{"message":"extraction point is not a directory"}'
		}
		return 404, '{"message":"Could not find the file"}'
	}
	if path.ends_with('/start') {
		if content.starts_with('running') {
			return 304, ''
		}
		if os.exists(os.join_path(root, 'no-network')) {
			return 404, '{"message":"network not found"}'
		}
		// The reasons why the next ones do not start.
		failures := os.join_path(root, 'failures')
		reasons := os.read_lines(failures) or { [] }
		if reasons.len > 0 {
			os.write_file(failures, reasons[1..].join('\n')) or {}
			if reasons[0].starts_with('Another drc') {
				os.write_file(file, 'running ${content.all_after(' ')}') or {}
			}
			if reasons[0].starts_with('Replaced') {
				// By another container of the same name.
				os.write_file(os.join_path(root, 'replaced'), '') or {}
			}
			return 500, '{"message":"${reasons[0]}"}'
		}
		// This one ends as soon as it starts.
		status := if name == 'drc-short' { 'exited' } else { 'running' }
		os.write_file(file, '${status} ${content.all_after(' ')}') or {}
		return 204, ''
	}
	if os.exists(os.join_path(root, 'gone')) {
		return 404, '{"message":"No such container"}'
	}
	damaged := os.read_file(os.join_path(root, 'damaged')) or { 'none' }
	if damaged in ['', name] {
		return 500, '{"message":"cannot inspect it"}'
	}
	image := os.read_file(os.join_path(root, 'image')) or { 'docker.io/library/alpine' }
	mut by_port := map[string][]string{}
	for port in content.all_after(' ').fields() {
		by_port[port.all_after(':')] << '{"HostIp":"127.0.0.1","HostPort":"${port.all_before(':')}"}'
	}
	mut bindings := []string{}
	for port, hosts in by_port {
		bindings << '"${port}/tcp":[${hosts.join(',')}]'
	}
	command := os.read_file(os.join_path(root, 'commands', name)) or {
		'["tail","-f","/dev/null"]'
	}
	mut is_running := content.starts_with('running')
	if left := os.read_file(os.join_path(root, 'lasts')) {
		// Ends after this many looks.
		is_running = left.int() > 0
		os.write_file(os.join_path(root, 'lasts'), (left.int() - 1).str()) or {}
		if !is_running {
			os.write_file(file, 'exited ${content.all_after(' ')}') or {}
		}
	}
	if os.exists(os.join_path(root, 'slow')) {
		// What it tells is old when it arrives.
		time.sleep(settling_time + 100 * time.millisecond)
	}
	mut start := 0
	if count := os.read_file(os.join_path(root, 'starts')) {
		// Started again before each look.
		start = count.int() + 1
		os.write_file(os.join_path(root, 'starts'), start.str()) or {}
	}
	is_restarting := os.exists(os.join_path(root, 'restarting'))
	exit_code := if is_running { 0 } else { 3 }
	condition := '{"Running":${is_running},"Restarting":${is_restarting},"ExitCode":${exit_code},"StartedAt":"${start}"}'
	return 200, '{"Id":"id-of-${name}","Image":"sha256:1234","State":${condition},"Config":{"Image":"${image}","Cmd":${command}},"HostConfig":{"PortBindings":{${bindings.join(',')}}}}'
}

fn own_command(root string) string {
	return os.read_file(os.join_path(root, 'own-command')) or { '["serve","--all"]' }
}

fn client_of(app &App) &engine.Client {
	client := engine.new(app.state.local_socket())
	return &client
}

// Ports for the tests. Only ssh and the engine are fake: a program that already has
// one of these on this machine would be noticed. Each run has its own, because
// looking whether a port is free takes it for a moment.
const web = free_from(0)
const database = free_from(10)
const spare = free_from(20)
const second_web = free_from(30)

fn free_from(offset int) int {
	// Below those that drc picks.
	first := 12000 + os.getpid() % 200 * 40 + offset
	for port in first .. first + 10 {
		if !tunnel.is_open(port) && !tunnel.is_answered(port) {
			return port
		}
	}
	return first
}

// taken returns a port of this machine that a program listens on.
fn taken(family net.AddrFamily, address string) !(int, &net.TcpListener) {
	mut listener := net.listen_tcp(family, '${address}:0')!
	return listener.addr()!.port()!, listener
}

fn both(ports ...int) []string {
	mut addresses := []string{}
	for port in ports {
		addresses << ['127.0.0.1:${port}', '[::1]:${port}']
	}
	addresses.sort()
	return addresses
}

fn failure_of(action fn () !) string {
	action() or { return err.msg() }
	return ''
}

// said_by returns what an action says on stderr, whether it succeeds or not.
fn said_by(action fn () !) !string {
	mut capture := os.stdio_capture()!
	action() or {}
	_, errors := capture.finish()
	return errors.join('\n')
}

fn test_up_adds_its_ports_and_rm_only_closes_those() {
	with_host([], fn (host Host, mut app App) ! {
		app.published_ports = [web.str()]
		assert up_action(mut app, ['alpine', 'a'])! == 0
		app.published_ports = [database.str()]
		assert up_action(mut app, ['alpine', 'b'])! == 0
		assert host.open() == both(web, database)
		// Through the same tunnel: a new one would interrupt the other commands.
		assert state.load('myhost')!.pid == os.getpid()
		// Neither closes them nor asks for others.
		app.published_ports = []
		assert up_action(mut app, ['alpine', 'c'])! == 0
		assert host.open() == both(web, database)

		assert remove_action(mut app, ['a'])! == 0
		assert host.open() == both(database)
		assert state.load('myhost')!.ports == [database]
	})!
}

fn test_a_forwarded_port_that_answers_is_left_open() {
	with_host([], fn (host Host, mut app App) ! {
		// Stands for the ssh that listens, with a server behind it.
		port, mut listener := taken(.ip, '127.0.0.1')!
		host.runs('drc-a', port)!
		host.opened(port)!
		app.state.ports = [port]
		app.state.save()!
		app.published_ports = [port.str()]
		assert up_action(mut app, ['alpine', 'a'])! == 0
		app.published_ports = [database.str()]
		assert up_action(mut app, ['alpine', 'b'])! == 0
		listener.close()!
		assert host.open() == both(port, database)
		// Closing it, even for a moment, would interrupt what goes through it.
		assert !os.read_file(os.join_path(host.root, 'requests'))!.contains('cancel')
	})!
}

fn test_up_can_be_repeated_and_restarts_what_had_stopped() {
	with_host([], fn (host Host, mut app App) ! {
		host.has('drc-a', 'exited', web)!
		up_action(mut app, ['alpine', 'a'])!
		assert host.open() == both(web)
		app.published_ports = [web.str()]
		up_action(mut app, ['alpine', 'a'])!
		assert host.open() == both(web)
	})!
}

fn test_a_container_does_not_get_ports_after_its_creation() {
	with_host([], fn (host Host, mut app App) ! {
		host.runs('drc-a', database)!
		app.published_ports = [database.str(), web.str()]
		message := failure_of(fn [mut app] () ! {
			up_action(mut app, ['alpine', 'a'])!
		})
		assert message.contains('does not publish its port ${web}'), message
		assert message.contains('drc --host myhost rm drc-a'), message
	})!
}

fn test_a_port_that_is_taken_stops_up_before_anything_is_created() {
	with_host([], fn (host Host, mut app App) ! {
		host.runs('drc-a', database)!
		app.published_ports = [database.str()]
		up := fn [mut app] () ! {
			up_action(mut app, ['alpine', 'b'])!
		}
		mut message := failure_of(up)
		assert message.contains('already published by drc-a'), message

		port, mut listener := taken(.ip, '127.0.0.1')!
		host.refuses(['127.0.0.1:${port}'])!
		app.published_ports = [spare.str(), port.str()]
		message = failure_of(fn [mut app] () ! {
			up_action(mut app, ['alpine', 'b'])!
		})
		listener.close()!
		assert message.contains('${port} is already in use on this machine'), message
		assert !os.exists(os.join_path(host.root, 'image-wanted'))
		assert app.state.container == ''
		assert !os.exists(os.join_path(host.root, 'containers', 'drc-b'))
		// Neither the one that could be opened, nor the other half of the port.
		assert host.open() == both(database)
		assert state.load('myhost')!.ports == [database]
	})!
}

fn test_up_does_not_succeed_when_a_port_it_was_asked_for_is_closed() {
	for value in [web.str(), ':80'] {
		with_host([], fn [value] (host Host, mut app App) ! {
			app.published_ports = [value]
			message := failure_of(fn [mut app] () ! {
				up_action(mut app, ['alpine', 'short'])!
			})
			assert message.contains('stopped as soon as'), message
			assert host.open() == []
		})!
	}
	// Nothing is known of the ports once the engine fails.
	with_host([], fn (host Host, mut app App) ! {
		app.published_ports = [web.str()]
		message := failure_of(fn [mut app] () ! {
			up_action(mut app, ['alpine', 'wedges'])!
		})
		assert message.contains('${web}'), message
	})!
}

fn test_a_port_is_refused_when_a_program_has_it_on_every_interface() {
	// ssh would take the loopback from it on macOS.
	with_host([], fn (host Host, mut app App) ! {
		port, mut listener := taken(.ip, '0.0.0.0')!
		message := failure_of(fn [mut app, port] () ! {
			app.open_port(port)!
		})
		listener.close()!
		assert message.contains('already in use'), message
		assert host.was_asked_nothing()
	})!
}

fn test_an_address_does_not_stay_open_without_the_other() {
	with_host([], fn (host Host, mut app App) ! {
		host.refuses(['broken [::1]:${web}'])!
		message := failure_of(fn [mut app] () ! {
			app.open_port(web)!
		})
		assert message.contains('read from master failed'), message
		assert host.open() == []
		assert state.load('myhost')!.ports == []
	})!
}

fn test_the_ports_of_a_tunnel_opened_by_an_older_drc_are_kept() {
	with_host([web], fn (host Host, mut app App) ! {
		os.rm(app.state.local_socket().replace('.sock', '.ctl'))!
		host.has('drc-a', 'exited', web)!
		app.published_ports = [web.str()]
		up_action(mut app, ['alpine', 'a'])!
		assert state.load('myhost')!.ports == [web]

		app.published_ports = [database.str()]
		message := failure_of(fn [mut app] () ! {
			up_action(mut app, ['alpine', 'b'])!
		})
		assert message.contains('drc --host myhost down'), message
		assert state.load('myhost')!.ports == [web]
	})!
}

fn test_a_port_that_cannot_be_closed_stays_recorded() {
	with_host([web], fn (host Host, mut app App) ! {
		host.refuses(['stuck 127.0.0.1:${web}'])!
		failures := app.sync_ports(client_of(app), [])!
		assert failures.map(it.container) == ['']
		assert failures[0].msg().contains('port ${web} is still open here'), failures[0].msg()
		assert state.load('myhost')!.ports == [web]
	})!
}

fn test_a_port_closed_with_the_tunnel_is_not_said_to_be_open() {
	with_host([web], fn (host Host, mut app App) ! {
		// What `down` does while this drc closes the port.
		mut other := new_app('myhost')!
		other.forget_tunnel(app.state.pid)!
		os.rm(app.state.local_socket().replace('.sock', '.ctl'))!
		os.rm(app.state.local_socket())!
		app.close_port(web)!
		assert state.load('myhost')!.ports == []
		// Put back for the end of the test.
		os.symlink(os.join_path(host.root, 'engine.sock'), app.state.local_socket())!
	})!
}

fn test_a_port_that_a_failed_command_leaves_open_is_said() {
	with_host([], fn (host Host, mut app App) ! {
		host.refuses(['stuck 127.0.0.1:${web}'])!
		host.fails_to_start('no such runtime')!
		app.published_ports = [web.str()]
		said := said_by(fn [mut app] () ! {
			up_action(mut app, ['alpine', 'a'])!
		})!
		assert said.contains('port ${web} is still open here'), said
		assert state.load('myhost')!.ports == [web]
	})!
	with_host([web], fn (host Host, mut app App) ! {
		host.refuses(['stuck 127.0.0.1:${web}'])!
		// Already gone.
		said := said_by(fn [mut app] () ! {
			remove_action(mut app, ['a'])!
		})!
		assert said.contains('port ${web} is still open here'), said
	})!
}

fn test_a_port_is_recorded_before_it_is_opened() {
	with_host([], fn (host Host, mut app App) ! {
		// One address opens, the other fails, and the first cannot be closed.
		host.refuses(['broken [::1]:${web}', 'stuck 127.0.0.1:${web}'])!
		message := failure_of(fn [mut app] () ! {
			app.open_port(web)!
		})
		assert message.contains('closing port ${web}'), message
		assert host.open() == ['127.0.0.1:${web}']
		// So that the next drc closes it.
		assert state.load('myhost')!.ports == [web]
	})!
}

fn test_a_port_that_failed_is_not_said_to_answer() {
	with_host([web], fn (host Host, mut app App) ! {
		// Neither opened again nor closed, so still recorded.
		host.refuses(['broken 127.0.0.1:${web}', 'stuck 127.0.0.1:${web}'])!
		host.runs('drc-a', web)!
		assert app.announce_ports(client_of(app), 'drc-a', [web]) == [web]
		assert state.load('myhost')!.ports == [web]
	})!
}

fn test_a_port_that_is_only_recorded_does_not_escape_the_check() {
	with_host([], fn (host Host, mut app App) ! {
		// Left by a drc that was interrupted, and taken since by a program that
		// ssh would not notice on macOS.
		port, mut listener := taken(.ip, '0.0.0.0')!
		host.sees_the_program_on(port)!
		app.state.ports = [port]
		app.state.save()!
		app.published_ports = [port.str().str()]
		message := failure_of(fn [mut app] () ! {
			up_action(mut app, ['alpine', 'a'])!
		})
		listener.close()!
		assert message.contains('already in use'), message
		assert !os.exists(os.join_path(host.root, 'containers', 'drc-a'))
	})!
}

fn test_a_port_that_is_only_recorded_is_checked_for_a_container_that_runs() {
	with_host([], fn (host Host, mut app App) ! {
		port, mut listener := taken(.ip, '0.0.0.0')!
		host.sees_the_program_on(port)!
		host.runs('drc-a', port)!
		app.state.ports = [port]
		app.state.save()!
		failures := app.sync_ports(client_of(app), [port])!
		listener.close()!
		assert failures.len == 1
		assert failures[0].msg().contains('already in use'), failures[0].msg()
		assert state.load('myhost')!.ports == []
	})!
}

fn test_a_port_lost_during_the_pull_stops_up_before_the_creation() {
	with_host([], fn (host Host, mut app App) ! {
		os.write_file(os.join_path(host.root, 'interlude'), 'broken 127.0.0.1:${web}')!
		app.published_ports = [web.str()]
		message := failure_of(fn [mut app] () ! {
			up_action(mut app, ['alpine', 'a'])!
		})
		assert message.contains('read from master failed'), message
		assert !os.exists(os.join_path(host.root, 'containers', 'drc-a'))
		// It only fails once, since nothing else can be picked.
		requests := os.read_lines(os.join_path(host.root, 'requests'))!
		assert requests.filter(it == 'cancel 127.0.0.1:${web}').len == 1, requests.str()
	})!
}

fn test_a_selected_container_publishes_ports_too() {
	with_host([], fn (host Host, mut app App) ! {
		app.published_ports = [web.str()]
		up_action(mut app, ['alpine', 'a'])!
		mut other := new_app('myhost')!
		other.selection = Selection{'drc-b', container_variable}
		other.published_ports = [database.str()]
		up_action(mut other, ['alpine'])!
		assert host.open() == both(web, database)
		assert state.load('myhost')!.container == 'drc-a'
	})!
}

fn test_the_next_command_opens_the_ports_that_an_interrupted_one_left() {
	with_host([], fn (host Host, mut app App) ! {
		host.runs('drc-a', web)!
		app.state.ports_pending = true
		app.state.save()!
		app.connect()!
		assert host.open() == both(web)
		assert !state.load('myhost')!.ports_pending
	})!
}

fn test_an_address_that_was_busy_for_a_moment_is_opened() {
	with_host([], fn (host Host, mut app App) ! {
		host.refuses(['once 127.0.0.1:${web}', 'once [::1]:${web}'])!
		app.open_port(web)!
		assert host.open() == both(web)
	})!
}

fn test_status_does_not_trust_a_port_that_is_only_recorded() {
	port, mut listener := taken(.ip, '127.0.0.1')!
	with_host([port], fn [port, mut listener] (host Host, mut app App) ! {
		host.runs('drc-a', port)!
		assert app.port_report(client_of(app))![0].contains(', reachable on localhost here')
		listener.close()!
		assert app.port_report(client_of(app))![0].contains('not reachable here')
	})!
}

// Printed is what a command wrote, on each stream.
struct Printed {
	out string
	err string
}

fn printed_by(action Action, mut app App) !Printed {
	mut capture := os.stdio_capture()!
	action(mut app, []) or {
		capture.stop()
		capture.close()
		return err
	}
	capture.stop()
	out := capture.stdout.slurp().join('\n')
	errors := capture.stderr.slurp().join('\n')
	capture.close()
	return Printed{out.trim_space(), errors.trim_space()}
}

fn test_the_json_list_tells_what_leads_to_each_container() {
	with_host([], fn (host Host, mut app App) ! {
		app.json = true
		assert printed_by(list_action, mut app)! == Printed{'[]', ''}

		// Really listened on, as ssh would.
		port, mut listener := taken(.ip, '127.0.0.1')!
		app.state.ports = [port, web]
		app.state.save()!
		app.state.container = 'drc-a'
		app.selection = Selection{'drc-c', container_variable}
		image := '"image":"docker.io/library/alpine"'
		a := fn [image, port] (reachable bool) string {
			return '{"name":"drc-a",${image},"status":"running","running":true,"session":true,"selected":false,"ports":[{"local":${port},"container":80,"reachable":${reachable}}]}'
		}
		host.publishes('drc-a', 'running', '${port}:80')!
		assert printed_by(list_action, mut app)! == Printed{'[${a(true)}]', ''}
		// The same number, but this one does not run.
		host.publishes('drc-b', 'exited', '${port}:80')!
		// Recorded, but nothing listens on it.
		host.publishes('drc-c', 'running', '${web}:81', '${port}:82')!
		client := client_of(app)
		mut reports := app.container_reports(client, client.list_containers(name_prefix)!)!
		reports.sort(a.name < b.name)
		mut c := ['{"local":${web},"container":81,"reachable":false}',
			'{"local":${port},"container":82,"reachable":true}']
		if port < web {
			c.reverse_in_place()
		}
		c_ports := c.join(',')
		assert reports.map(as_json(it)!) == [
			a(true),
			'{"name":"drc-b",${image},"status":"exited","running":false,"session":false,"selected":false,"ports":[{"local":${port},"container":80,"reachable":false}]}',
			'{"name":"drc-c",${image},"status":"running","running":true,"session":false,"selected":true,"ports":[${c_ports}]}',
		]
		listener.close()!

		// The table is for people.
		app.json = false
		assert printed_by(list_action, mut app)!.out.starts_with('NAME')
	})!
}

fn test_the_json_list_keeps_a_container_that_cannot_be_described() {
	with_host([], fn (host Host, mut app App) ! {
		app.json = true
		host.runs('drc-a')!
		start := '[{"name":"drc-a","image":null,"status":"running","running":true,"session":false,"selected":false,"ports":'
		os.write_file(os.join_path(host.root, 'image'), '')!
		assert printed_by(list_action, mut app)! == Printed{start + '[]}]', ''}

		os.write_file(os.join_path(host.root, 'damaged'), '')!
		printed := printed_by(list_action, mut app)!
		assert printed.out == start + 'null}]'
		assert printed.err.contains('drc-a are not known'), printed.err

		// Removed once the list was made.
		os.write_file(os.join_path(host.root, 'gone'), '')!
		assert printed_by(list_action, mut app)! == Printed{'[]', ''}
	})!
}

fn test_a_port_opened_since_drc_started_is_reachable() {
	with_host([], fn (host Host, mut app App) ! {
		port, mut listener := taken(.ip, '127.0.0.1')!
		app.state.save()!
		os.write_file(os.join_path(host.root, 'started-meanwhile'), port.str())!
		app.json = true
		assert printed_by(list_action, mut app)!.out.contains('"running":true,"session":false,"selected":false,"ports":[{"local":${port},"container":80,"reachable":true}]')
		// The other output tells the same.
		os.rm(os.join_path(host.root, 'containers', 'drc-a'))!
		app.state.ports = []
		app.state.save()!
		app.json = false
		assert printed_by(status_action, mut app)!.out.contains('reachable on localhost here')
		listener.close()!
	})!
}

fn test_a_port_closed_during_the_inspections_is_not_reachable() {
	with_host([], fn (host Host, mut app App) ! {
		port, mut listener := taken(.ip, '127.0.0.1')!
		app.json = true
		for name in ['drc-a', 'drc-b'] {
			host.publishes(name, 'running', '${port}:80')!
		}
		// Whichever comes last.
		for name in ['drc-a', 'drc-b'] {
			app.state.ports = [port]
			app.state.save()!
			os.write_file(os.join_path(host.root, 'closes-ports-at'), '/containers/${name}/json')!
			printed := printed_by(list_action, mut app)!
			assert printed.out.count('"reachable":false') == 2, printed.out
		}
		listener.close()!
	})!
}

fn test_the_json_list_fails_when_the_connection_is_lost() {
	with_host([], fn (host Host, mut app App) ! {
		app.json = true
		host.runs('drc-a')!
		host.runs('drc-b')!
		for name in ['drc-a', 'drc-b'] {
			os.write_file(os.join_path(host.root, 'closes-at'), '/containers/${name}/json')!
			message := failure_of(fn [mut app] () ! {
				list_action(mut app, [])!
			})
			assert message.contains('looking at drc-'), message
			os.symlink(os.join_path(host.root, 'engine.sock'), app.state.local_socket())!
		}
	})!
}

fn test_the_json_list_is_about_a_single_engine() {
	with_host([], fn (host Host, mut app App) ! {
		app.json = true
		host.runs('drc-a')!
		os.write_file(os.join_path(host.root, 'gone'), '')!
		os.write_file(os.join_path(host.root, 'replaced-at'), '/containers/drc-a/json')!
		message := failure_of(fn [mut app] () ! {
			list_action(mut app, [])!
		})
		assert message.contains('another engine of myhost'), message

		// A record that is lost changes nothing.
		os.rm(os.join_path(host.root, 'replaced-at'))!
		os.rm(os.join_path(host.root, 'gone'))!
		app.state.socket = ''
		app.state.save()!
		app.state.socket = '/run/docker.sock'
		assert printed_by(list_action, mut app)!.out.contains('"drc-a"')
	})!
}

fn test_the_json_status_is_about_a_single_tunnel() {
	with_host([], fn (host Host, mut app App) ! {
		app.json = true
		// Another drc opened it since this one started.
		app.state.pid = 0
		app.state.socket = ''
		start := '{"host":"myhost","tunnel_open":true,'
		assert printed_by(status_action, mut app)!.out.starts_with(start +
			'"engine":"Docker 1.2.3","engine_socket":"/run/docker.sock"')

		// Another drc replaces it by one to another engine, where its session is.
		host.runs('drc-b')!
		os.write_file(os.join_path(host.root, 'replaced-at'), '/version')!
		assert printed_by(status_action, mut app)!.out.starts_with(start +
			'"engine":"Podman 1.2.3","engine_socket":"/run/podman/podman.sock","session":{"name":"drc-b","image":"docker.io/library/alpine"')
		os.rm(os.join_path(host.root, 'replaced-at'))!

		// `down` closes it.
		app.state.container = 'drc-b'
		app.state.pid = os.getpid()
		app.state.save()!
		os.write_file(os.join_path(host.root, 'down'), '')!
		assert printed_by(status_action, mut app)!.out.starts_with('{"host":"myhost","tunnel_open":false,"engine":null,')
	})!
}

fn test_the_json_status_only_looks_at_what_it_describes() {
	with_host([], fn (host Host, mut app App) ! {
		app.json = true
		app.state.container = 'drc-a'
		app.state.save()!
		host.runs('drc-a')!
		host.runs('drc-b')!
		os.write_file(os.join_path(host.root, 'damaged'), 'drc-b')!
		mut printed := printed_by(status_action, mut app)!
		assert printed.err == ''
		assert printed.out.contains('"image":"docker.io/library/alpine"'), printed.out
		app.selection = Selection{'drc-b', container_variable}
		printed = printed_by(status_action, mut app)!
		assert printed.err.contains('drc-b are not known'), printed.err

		// Nothing to look for.
		app.state.container = ''
		app.state.save()!
		app.selection = Selection{}
		host.runs('drc-wedges')!
		printed = printed_by(status_action, mut app)!
		assert printed.err == ''
		assert printed.out.ends_with('"session":null,"selected":null}'), printed.out
	})!
}

fn test_the_json_status_notices_that_the_tunnel_closes() {
	with_host([], fn (host Host, mut app App) ! {
		app.json = true
		app.state.container = 'drc-a'
		app.state.save()!
		host.runs('drc-a')!
		for path, engine in {
			'/version':               'null'
			'/containers/drc-a/json': '"Docker 1.2.3"'
		} {
			os.write_file(os.join_path(host.root, 'closes-at'), path)!
			printed := printed_by(status_action, mut app)!
			assert printed.out.starts_with('{"host":"myhost","tunnel_open":false,"engine":${engine},'), printed.out
			assert printed.err != ''
			os.symlink(os.join_path(host.root, 'engine.sock'), app.state.local_socket())!
		}
	})!
}

fn test_the_json_status_tells_what_is_not_known_from_what_is_not_there() {
	with_host([], fn (host Host, mut app App) ! {
		app.json = true
		app.state.container = 'drc-a'
		app.state.socket = '/run/docker.sock'
		app.state.save()!
		host.runs('drc-a')!
		start := '{"host":"myhost","tunnel_open":true,"engine":"Docker 1.2.3","engine_socket":"/run/docker.sock","session":{"name":"drc-a",'
		end := '"session":true,"selected":false,"ports":[]},"selected":null}'
		assert printed_by(status_action, mut app)! == Printed{start +
			'"image":"docker.io/library/alpine","status":"running","running":true,' + end, ''}

		// Someone else removed it.
		os.rm(os.join_path(host.root, 'containers', 'drc-a'))!
		assert printed_by(status_action, mut app)! == Printed{start +
			'"image":null,"status":null,"running":false,' + end, ''}

		// The engine does not answer, then the tunnel is closed.
		unknown := '"engine":null,"engine_socket":"/run/docker.sock","session":{"name":"drc-a","image":null,"status":null,"running":null,"session":true,"selected":false,"ports":null},"selected":null}'
		os.write_file(os.join_path(host.root, 'no-version'), '')!
		printed := printed_by(status_action, mut app)!
		assert printed.out == '{"host":"myhost","tunnel_open":true,' + unknown
		assert printed.err.contains('drc --host myhost doctor'), printed.err
		// Nor is the selected one lost, whether it is the session or not.
		for name in ['drc-a', 'drc-b'] {
			app.selection = Selection{name, container_variable}
			report := app.status_report()
			assert as_json(report.selected or { ContainerReport{} })! == '{"name":"${name}","image":null,"status":null,"running":null,"session":${name == 'drc-a'},"selected":true,"ports":null}'
		}
		app.selection = Selection{}
		app.state.pid = 0
		app.state.save()!
		assert printed_by(status_action, mut app)! == Printed{'{"host":"myhost","tunnel_open":false,' + unknown, ''}

		app.json = false
		assert printed_by(status_action, mut app)!.out.contains('tunnel     closed')
	})!
}

fn test_json_does_not_invent_containers_that_the_engine_does_not_list() {
	with_host([], fn (host Host, mut app App) ! {
		app.json = true
		app.state.container = 'drc-a'
		app.state.socket = '/run/docker.sock'
		app.state.save()!
		host.runs('drc-a')!
		host.runs('drc-wedges')!
		message := failure_of(fn [mut app] () ! {
			list_action(mut app, [])!
		})
		assert message.contains('listing containers'), message
		// The rest is known.
		printed := printed_by(status_action, mut app)!
		assert printed.out == '{"host":"myhost","tunnel_open":true,"engine":"Docker 1.2.3","engine_socket":"/run/docker.sock","session":{"name":"drc-a","image":null,"status":null,"running":null,"session":true,"selected":false,"ports":null},"selected":null}'
		assert printed.err.contains('listing containers'), printed.err
	})!
}

fn test_the_json_status_describes_the_selected_container() {
	with_host([], fn (host Host, mut app App) ! {
		app.state.socket = '/run/user/1000/podman/podman.sock'
		app.state.save()!
		host.runs('drc-b')!
		app.selection = Selection{'drc-b', container_variable}
		mut report := app.status_report()
		assert report.engine or { '' } == 'Podman 1.2.3'
		assert report.session == none
		mut selected := report.selected or { ContainerReport{} }
		assert selected.name == 'drc-b' && selected.selected && !selected.session
		assert selected.running or { false }

		// It may be the session too, or not be there.
		app.state.container = 'drc-b'
		app.state.save()!
		report = app.status_report()
		selected = report.selected or { ContainerReport{} }
		assert selected.selected && selected.session
		app.selection = Selection{'drc-gone', container_variable}
		report = app.status_report()
		selected = report.selected or { ContainerReport{} }
		assert as_json(selected)! == '{"name":"drc-gone","image":null,"status":null,"running":false,"session":false,"selected":true,"ports":[]}'

		// A session name that drc did not write is not looked for.
		app.state.container = 'web'
		app.state.socket = ''
		app.state.save()!
		report = app.status_report()
		assert report.engine_socket == none
		session := report.session or { ContainerReport{} }
		assert session.name == 'web'
		assert session.running == none && session.ports == none
	})!
}

fn test_json_is_valid_or_missing() {
	odd := 'a"\\\n\t\x01é'
	assert as_json(PortReport{})! == '{"local":0,"container":0,"reachable":false}'
	document := as_json(StatusReport{ host: odd })!
	assert json2.decode[HostOnly](document)!.host == odd
	message := failure_of(fn () ! {
		as_json(StatusReport{ host: 'a\xffb' })!
	})
	assert message.contains('UTF-8'), message
}

struct HostOnly {
	host string
}

fn test_a_command_only_speaks_of_its_own_container() {
	failures := [PortFailure{'drc-a', 1, ''}, PortFailure{'drc-b', 2, ''}, PortFailure{'', 3, ''}]
	// The last one is still open here, whoever had it.
	assert failures.filter(it.concerns('drc-a')).map(it.port) == [1, 3]
}

fn test_a_port_that_is_only_recorded_is_not_open() {
	port, mut listener := taken(.ip, '127.0.0.1')!
	assert tunnel.is_open(port)
	listener.close()!
	assert !tunnel.is_open(port)
}

fn test_a_port_that_a_tunnel_of_an_older_drc_carries_is_reachable() {
	with_host([database], fn (host Host, mut app App) ! {
		os.rm(app.state.local_socket().replace('.sock', '.ctl'))!
		// That drc only forwarded the ports of the last `up`.
		host.runs('drc-a', web)!
		host.runs('drc-b', database)!
		app.published_ports = [database.str()]
		up_action(mut app, ['alpine', 'b'])!
		failures := app.sync_ports(client_of(app), [database])!
		assert failures.map(it.container) == ['drc-a']
		assert failures[0].msg().contains('drc --host myhost down'), failures[0].msg()

		os.rm(os.join_path(host.root, 'containers', 'drc-b'))!
		assert app.sync_ports(client_of(app), [database])!.map(it.port) == [database, web]
		assert state.load('myhost')!.ports == [database]
	})!
}

fn test_a_damaged_container_is_named() {
	with_host([web], fn (host Host, mut app App) ! {
		host.runs('drc-broken', web)!
		os.write_file(os.join_path(host.root, 'damaged'), '')!
		message := failure_of(fn [mut app] () ! {
			app.sync_ports(client_of(app), [web])!
		})
		assert message.contains('reading the ports of drc-broken'), message
		assert message.contains('remove the container and what it holds with `drc --host myhost rm drc-broken`'), message
		// It may still use it.
		assert state.load('myhost')!.ports == [web]
	})!
}

fn test_a_tunnel_that_is_forgotten_meanwhile_is_not_recorded_again() {
	with_host([], fn (host Host, mut app App) ! {
		app.state.ports_pending = true
		app.state.save()!
		// `down` runs while the containers are listed.
		os.write_file(os.join_path(host.root, 'down'), '')!
		app.change_ports(client_of(app), [])!
		assert state.load('myhost')!.pid == 0
	})!
}

fn test_a_port_in_use_here_does_not_let_a_stopped_container_start() {
	with_host([], fn (host Host, mut app App) ! {
		port, mut listener := taken(.ip, '127.0.0.1')!
		host.has('drc-a', 'exited', port)!
		app.published_ports = [port.str()]
		message := failure_of(fn [mut app] () ! {
			up_action(mut app, ['alpine', 'a'])!
		})
		listener.close()!
		assert message.contains('already in use'), message
		assert os.read_file(os.join_path(host.root, 'containers', 'drc-a'))!.starts_with('exited')
		assert state.load('myhost')!.container == ''
	})!
}

fn test_a_port_that_cannot_be_opened_does_not_stop_the_other_commands() {
	with_host([], fn (host Host, mut app App) ! {
		port, mut listener := taken(.ip, '127.0.0.1')!
		// Both orders, since either could be the first one.
		host.runs('drc-a', port)!
		host.runs('drc-b', web)!
		host.runs('drc-c', port)!
		app.state.ports_pending = true
		app.state.save()!
		said := said_by(fn [mut app] () ! {
			app.connect()!
		})!
		listener.close()!
		assert said.contains('localhost:${port} does not lead to drc-a'), said
		assert said.contains('localhost:${port} does not lead to drc-c'), said
		assert host.open() == both(web)
		assert !state.load('myhost')!.ports_pending
	})!
	with_host([], fn (host Host, mut app App) ! {
		// The list of the containers fails.
		os.write_file(os.join_path(host.root, 'containers', 'drc-wedges'), 'running ')!
		app.state.ports_pending = true
		app.state.save()!
		said := said_by(fn [mut app] () ! {
			app.connect()!
		})!
		assert said.contains('the published ports are not reachable here'), said
		// To be tried again.
		assert state.load('myhost')!.ports_pending
	})!
}

fn test_a_command_says_what_its_own_container_misses() {
	with_host([], fn (host Host, mut app App) ! {
		port, mut listener := taken(.ip, '127.0.0.1')!
		host.runs('drc-a', port)!
		host.runs('drc-b', web)!
		own := said_by(fn [mut app, port] () ! {
			assert app.announce_ports(client_of(app), 'drc-a', [port]) == [port]
		})!
		other := said_by(fn [mut app] () ! {
			assert app.announce_ports(client_of(app), 'drc-b', [web]) == []
		})!
		listener.close()!
		assert own.contains('localhost:${port} does not lead to drc-a'), own
		assert other == '', other

		// The list of the containers fails.
		os.write_file(os.join_path(host.root, 'containers', 'drc-wedges'), 'running ')!
		unknown := said_by(fn [mut app] () ! {
			assert app.announce_ports(client_of(app), 'drc-b', [web]) == [web]
		})!
		assert unknown.contains('the published ports are not up to date here'), unknown
	})!
}

fn test_a_creation_without_identifier_is_said_to_be_there() {
	for reply in ['', 'OK', '{}'] {
		with_host([], fn [reply] (host Host, mut app App) ! {
			os.write_file(os.join_path(host.root, 'created'), reply)!
			message := failure_of(fn [mut app] () ! {
				up_action(mut app, ['alpine', 'a'])!
			})
			assert message.contains('creating drc-a: the engine gave no identifier'), message
			assert message.contains('the container may exist'), message
		})!
	}
}

fn test_a_container_that_did_not_start_is_said_to_be_there() {
	with_host([], fn (host Host, mut app App) ! {
		host.fails_to_start('no such runtime')!
		message := failure_of(fn [mut app] () ! {
			up_action(mut app, ['alpine', 'a'])!
		})
		assert message.contains('no such runtime'), message
		// The engine may have started it before its answer was lost.
		assert message.contains('may not be running'), message
		assert message.contains('drc --host myhost rm drc-a'), message
	})!
}

fn test_enter_opens_the_ports_of_a_container_that_had_stopped() {
	with_host([], fn (host Host, mut app App) ! {
		host.has('drc-a', 'exited', web)!
		app.selection = Selection{'drc-a', container_variable}
		enter_action(mut app, [])!
		assert host.open() == both(web)
	})!
}

fn test_enter_says_that_it_could_not_read_the_ports() {
	with_host([], fn (host Host, mut app App) ! {
		// Nothing is forwarded yet, so nothing else would complain.
		host.has('drc-a', 'exited', web)!
		os.write_file(os.join_path(host.root, 'damaged'), '')!
		app.selection = Selection{'drc-a', container_variable}
		said := said_by(fn [mut app] () ! {
			enter_action(mut app, [])!
		})!
		assert said.contains('the ports of drc-a could not be read'), said
	})!
}

fn test_a_container_that_cannot_be_inspected_can_be_entered_and_removed() {
	with_host([web], fn (host Host, mut app App) ! {
		host.opened(web)!
		host.runs('drc-a', web)!
		os.write_file(os.join_path(host.root, 'damaged'), '')!
		app.selection = Selection{'drc-a', container_variable}
		enter_action(mut app, [])!
		remove_action(mut app, [])!
		assert !os.exists(os.join_path(host.root, 'containers', 'drc-a'))
		assert host.open() == []
	})!
}

fn test_a_container_made_with_a_short_image_name_is_the_same() {
	with_host([], fn (host Host, mut app App) ! {
		host.has('drc-a', 'exited', web)!
		for image in ['alpine', 'alpine:latest', 'docker.io/library/alpine:latest'] {
			os.write_file(os.join_path(host.root, 'image'), image)!
			up_action(mut app, ['alpine', 'a'])!
		}
		for image in ['alpine:3.20', 'debian', 'ghcr.io/me/alpine'] {
			os.write_file(os.join_path(host.root, 'image'), image)!
			message := failure_of(fn [mut app] () ! {
				up_action(mut app, ['alpine', 'a'])!
			})
			assert message.contains('already exists, from ${image}'), message
			// Another host may be the one of the next command.
			assert message.contains('remove the container and what it holds with `drc --host myhost rm drc-a`'), message
		}

		// Podman can make one from a mere directory.
		os.write_file(os.join_path(host.root, 'image'), '')!
		os.rm(os.join_path(host.root, 'image-wanted')) or {}
		app.published_ports = ['${spare}:80']
		refusal := failure_of(fn [mut app] () ! {
			up_action(mut app, ['alpine', 'a'])!
		})
		app.published_ports = []
		assert refusal.contains('not made from an image: remove the container and what it holds with `drc --host myhost rm drc-a`'), refusal
		assert !os.exists(os.join_path(host.root, 'image-wanted'))

		// To the engine, this is no alias of Arch Linux.
		os.write_file(os.join_path(host.root, 'image'), 'arch')!
		message := failure_of(fn [mut app] () ! {
			up_action(mut app, ['arch', 'a'])!
		})
		assert message.contains('already exists, from arch'), message
		up_action(mut app, ['docker.io/library/arch', 'a'])!
		// So `status` spells it out.
		host.runs('drc-a', web)!
		assert published_lines('myhost', app.published_containers(client_of(app))!, [])[0].contains(' up docker.io/library/arch`')
	})!
}

fn test_a_host_that_forwards_nothing_is_not_asked_about_its_ports() {
	with_host([], fn (host Host, mut app App) ! {
		// The list of the containers would fail.
		os.write_file(os.join_path(host.root, 'containers', 'drc-wedges'), 'running ')!
		assert app.sync_ports(client_of(app), [])! == []
	})!
}

fn (h Host) command(name string) string {
	return os.read_file(os.join_path(h.root, 'commands', name)) or { 'none' }
}

fn test_a_container_runs_the_command_of_drc_or_that_of_its_image() {
	with_host([], fn (host Host, mut app App) ! {
		mut watch := time.new_stopwatch()
		up_action(mut app, ['alpine', 'a'])!
		// Nothing to watch.
		assert watch.elapsed() < settling_time
		assert host.command('drc-a') == '["tail","-f","/dev/null"]'

		app.keep_cmd = true
		watch.restart()
		up_action(mut app, ['alpine', 'b'])!
		assert watch.elapsed() >= settling_time
		assert host.command('drc-b') == '["serve","--all"]'

		// It runs already, but may have just started.
		watch.restart()
		up_action(mut app, ['alpine', 'b'])!
		assert watch.elapsed() >= settling_time

		// A stopped one runs the same command again, whatever `up` says.
		app.keep_cmd = false
		host.has('drc-a', 'exited')!
		watch.restart()
		up_action(mut app, ['alpine', 'a'])!
		assert watch.elapsed() < settling_time
		host.has('drc-b', 'exited')!
		watch.restart()
		up_action(mut app, ['alpine', 'b'])!
		assert watch.elapsed() >= settling_time
		assert host.command('drc-b') == '["serve","--all"]'
	})!
}

fn test_up_says_that_the_command_of_the_image_has_ended() {
	for looks in ['0', '3'] {
		with_host([], fn [looks] (host Host, mut app App) ! {
			app.state.container = 'drc-before'
			app.state.save()!
			app.keep_cmd = true
			app.published_ports = [web.str()]
			os.write_file(os.join_path(host.root, 'lasts'), looks)!
			message := failure_of(fn [mut app] () ! {
				up_action(mut app, ['alpine', 'a'])!
			})
			assert message.contains('stopped at once: its command ended with exit code 3'), message
			assert message.contains('docker logs drc-a'), message
			assert message.contains('`drc --host myhost rm drc-a` removes the container and what it holds'), message
			assert state.load('myhost')!.container == 'drc-before'
			assert host.open() == []
			// The user may want to know why.
			assert os.exists(os.join_path(host.root, 'containers', 'drc-a'))
		})!
	}
}

fn test_a_service_is_reachable_on_its_port() {
	// What docs/reference.md and docs/design.md say.
	assert settling_time == time.second
	with_host([], fn (host Host, mut app App) ! {
		app.keep_cmd = true
		app.published_ports = ['${web}:6379']
		assert up_action(mut app, ['redis', 'a'])! == 0
		assert client_of(app).container_creation('drc-a')!.ports == [engine.Port{web, 6379}]
		assert host.open() == both(web)
	})!
	// Its port is lost while drc watches the command.
	with_host([], fn (host Host, mut app App) ! {
		app.keep_cmd = true
		app.published_ports = ['${web}:6379']
		loser := spawn fn (host Host) ! {
			for !os.exists(os.join_path(host.root, 'containers', 'drc-a')) {
				time.sleep(10 * time.millisecond)
			}
			host.refuses(both(web))!
			mut other := new_app('myhost')!
			other.close_port(web)!
		}(host)
		message := failure_of(fn [mut app] () ! {
			up_action(mut app, ['redis', 'a'])!
		})
		loser.wait()!
		assert message.contains('not everything it publishes is reachable'), message
	})!
}

fn test_a_command_that_restarts_in_a_loop_does_not_last() {
	with_host([], fn (host Host, mut app App) ! {
		host.runs('drc-a')!
		os.write_file(os.join_path(host.root, 'commands', 'drc-a'), '["bash"]')!
		os.write_file(os.join_path(host.root, 'restarting'), '')!
		message := failure_of(fn [mut app] () ! {
			up_action(mut app, ['alpine', 'a'])!
		})
		assert message.contains('stopped at once'), message
	})!
	// The engine is so quick that every look finds it running.
	with_host([], fn (host Host, mut app App) ! {
		app.keep_cmd = true
		os.write_file(os.join_path(host.root, 'starts'), '0')!
		message := failure_of(fn [mut app] () ! {
			up_action(mut app, ['alpine', 'a'])!
		})
		assert message.contains('ended and was started again'), message
		assert message.contains('docker logs drc-a'), message
	})!
}

fn test_enter_says_that_the_command_has_ended() {
	// At once, or once its port is open.
	for looks in ['0', '2'] {
		with_host([], fn [looks] (host Host, mut app App) ! {
			host.has('drc-a', 'exited', web)!
			app.state.container = 'drc-a'
			app.state.save()!
			os.write_file(os.join_path(host.root, 'lasts'), looks)!
			message := failure_of(fn [mut app] () ! {
				enter_action(mut app, [])!
			})
			assert message.contains('stopped at once: its command ended with exit code 3'), message
			assert message.contains('docker logs drc-a'), message
			assert host.open() == []
			requests := os.read_lines(os.join_path(host.root, 'requests'))!
			assert requests.any(it.starts_with('forward')) == (looks == '2'), requests.str()
		})!
	}
}

fn test_a_slow_answer_is_not_the_last_look() {
	with_host([], fn (host Host, mut app App) ! {
		app.keep_cmd = true
		os.write_file(os.join_path(host.root, 'slow'), '')!
		os.write_file(os.join_path(host.root, 'lasts'), '1')!
		message := failure_of(fn [mut app] () ! {
			up_action(mut app, ['alpine', 'a'])!
		})
		assert message.contains('stopped at once'), message
	})!
}

fn test_up_does_not_take_another_container_for_the_one_it_started() {
	// Replaced while drc watches it.
	for exists in [false, true] {
		with_host([], fn [exists] (host Host, mut app App) ! {
			if exists {
				host.has('drc-a', 'exited')!
				os.write_file(os.join_path(host.root, 'commands', 'drc-a'), own_command(host.root))!
			}
			app.state.container = 'drc-before'
			app.state.save()!
			app.keep_cmd = true
			other := spawn fn (host Host) ! {
				path := os.join_path(host.root, 'containers', 'drc-a')
				for !(os.read_file(path) or { '' }).starts_with('running') {
					time.sleep(10 * time.millisecond)
				}
				os.write_file(os.join_path(host.root, 'replaced'), '')!
			}(host)
			message := failure_of(fn [mut app] () ! {
				up_action(mut app, ['alpine', 'a'])!
			})
			other.wait()!
			assert message.contains('No such container'), message
			assert message.contains('drc-a was started, but its command may not last: run the same command again'), message
			assert state.load('myhost')!.container == 'drc-before'
		})!
	}
	// Replaced since drc looked at it.
	with_host([], fn (host Host, mut app App) ! {
		host.has('drc-a', 'exited')!
		os.write_file(os.join_path(host.root, 'replaced'), '')!
		message := failure_of(fn [mut app] () ! {
			up_action(mut app, ['alpine', 'a'])!
		})
		assert message.contains('removed by someone else'), message
		assert message.contains('No such container'), message
		assert os.read_file(os.join_path(host.root, 'containers', 'drc-a'))!.starts_with('exited')
	})!
}

fn test_up_says_that_a_service_does_not_start_again() {
	with_host([], fn (host Host, mut app App) ! {
		host.has('drc-a', 'exited')!
		// An image that only has an entrypoint.
		os.write_file(os.join_path(host.root, 'commands', 'drc-a'), 'null')!
		app.state.socket = '/run/podman/podman.sock'
		os.write_file(os.join_path(host.root, 'lasts'), '1')!
		message := failure_of(fn [mut app] () ! {
			up_action(mut app, ['alpine', 'a'])!
		})
		assert message.contains('podman logs drc-a'), message
	})!
}

fn test_a_command_that_ends_is_noticed_every_time() {
	for own in ['["serve"]', '["tail","-f","/dev/null"]'] {
		for status in ['running', 'exited'] {
			with_host([], fn [own, status] (host Host, mut app App) ! {
				host.has('drc-a', status)!
				os.write_file(os.join_path(host.root, 'own-command'), own)!
				os.write_file(os.join_path(host.root, 'commands', 'drc-a'), own)!
				// Once for its creation, once for its state.
				os.write_file(os.join_path(host.root, 'lasts'), '2')!
				app.keep_cmd = true
				message := failure_of(fn [mut app] () ! {
					up_action(mut app, ['alpine', 'a'])!
				})
				assert message.contains('stopped at once'), message
				assert state.load('myhost')!.container == ''
			})!
		}
	}
}

fn test_keep_cmd_wants_the_command_of_the_image() {
	with_host([], fn (host Host, mut app App) ! {
		app.keep_cmd = true
		up := fn [mut app] () ! {
			up_action(mut app, ['alpine', 'a'])!
		}
		has := fn [host] (command string, own string) ! {
			host.has('drc-a', 'exited')!
			os.write_file(os.join_path(host.root, 'commands', 'drc-a'), command)!
			os.write_file(os.join_path(host.root, 'own-command'), own)!
		}
		kept := '["tail","-f","/dev/null"]'
		for command, own in {
			kept:                   '["serve"]'
			'["sleep","infinity"]': '["serve"]'
			'["sleep"]':            'null'
			'null':                 '["serve"]'
		} {
			has(command, own)!
			message := failure_of(up)
			assert message.contains('without the command of its image'), message
			assert message.contains('remove the container and what it holds with `drc --host myhost rm drc-a`'), message
			// Nothing is done to it.
			assert os.read_file(os.join_path(host.root, 'containers', 'drc-a'))!.starts_with('exited')
		}
		for command, own in {
			kept:        kept
			'["serve"]': '["serve"]'
			'null':      'null'
		} {
			has(command, own)!
			assert failure_of(up) == ''
		}

		// Nothing is wrong with the container when the connection is lost.
		os.write_file(os.join_path(host.root, 'closes-at'), '/images/sha256%3A1234/json')!
		lost := failure_of(up)
		assert lost.contains('looking at the image of drc-a'), lost
		assert !lost.contains('rm drc-a'), lost
		os.symlink(os.join_path(host.root, 'engine.sock'), app.state.local_socket())!
		os.rm(os.join_path(host.root, 'closes-at'))!

		// The tag may lead to another image since then, or the image be gone.
		has(kept, '["serve"]')!
		os.write_file(os.join_path(host.root, 'image-removed'), '')!
		message := failure_of(up)
		assert message.contains('No such image'), message
		assert message.contains('drc --host myhost rm drc-a'), message
		assert state.load('myhost')!.container == 'drc-a'
	})!
}

fn test_rm_closes_the_ports_of_a_container_that_is_already_gone() {
	with_host([web], fn (host Host, mut app App) ! {
		host.opened(web)!
		message := failure_of(fn [mut app] () ! {
			remove_action(mut app, ['a'])!
		})
		assert message.contains('No such container'), message
		assert host.open() == []
	})!
}

fn test_up_says_that_the_container_runs_when_the_session_cannot_move() {
	with_host([], fn (host Host, mut app App) ! {
		path := os.join_path(state.directory()!, 'myhost.json')
		// Nothing can be written any more.
		os.mkdir('${path}.${os.getpid()}.tmp')!
		message := failure_of(fn [mut app] () ! {
			up_action(mut app, ['alpine', 'a'])!
		})
		assert message.contains('drc-a was started, but could not be recorded as the session'), message
	})!
}

fn test_rm_closes_the_ports_even_if_the_session_stays_recorded() {
	with_host([web], fn (host Host, mut app App) ! {
		host.runs('drc-a', web)!
		host.opened(web)!
		app.move_session('drc-a')!
		path := os.join_path(state.directory()!, 'myhost.json')
		// Nothing can be written any more.
		os.mkdir('${path}.${os.getpid()}.tmp')!
		mut capture := os.stdio_capture()!
		message := failure_of(fn [mut app] () ! {
			remove_action(mut app, ['a'])!
		})
		_, errors := capture.finish()
		said := errors.join('\n')
		assert message.contains('was removed, but'), message
		assert host.open() == []
		assert said.contains('port ${web} is closed here, but still recorded'), said
		assert !said.contains('still open here'), said
	})!
}

fn test_a_port_is_refused_when_another_program_has_half_of_it() {
	with_host([], fn (host Host, mut app App) ! {
		// `localhost` would lead to that program.
		port, mut listener := taken(.ip6, '[::1]') or { return }
		host.refuses(['[::1]:${port}'])!
		// Seen before ssh is asked or, for a port already recorded, once ssh has
		// refused it.
		for recorded in [[]int{}, [port]] {
			app.state.ports = recorded
			app.state.save()!
			message := failure_of(fn [mut app, port] () ! {
				app.open_port(port)!
			})
			assert message.contains('already in use'), message
			assert host.was_asked_nothing() == (recorded.len == 0)
			assert host.open() == []
			assert state.load('myhost')!.ports == []
		}
		listener.close()!
	})!
}

fn test_one_address_is_enough_when_nothing_has_the_other() {
	// Without IPv6, or with an ssh told to use nothing else.
	with_host([], fn (host Host, mut app App) ! {
		port, mut listener := taken(.ip, '127.0.0.1')!
		listener.close()!
		for address in both(port) {
			host.refuses([address])!
			app.open_port(port)!
			assert host.open() == both(port).filter(it != address)
			app.close_port(port)!
		}
		host.refuses(both(port))!
		message := failure_of(fn [mut app, port] () ! {
			app.open_port(port)!
		})
		assert message.contains('could not open port'), message
	})!
}

fn test_an_up_that_did_not_ask_for_a_port_succeeds_without_it() {
	with_host([], fn (host Host, mut app App) ! {
		port, mut listener := taken(.ip, '127.0.0.1')!
		host.runs('drc-a', port)!
		// The container publishes it, but this command does not mention it.
		code := up_action(mut app, ['alpine', 'a'])!
		listener.close()!
		assert code == 0
		assert host.open() == []
	})!
}

fn test_a_port_in_use_here_does_not_prevent_the_others() {
	with_host([], fn (host Host, mut app App) ! {
		port, mut listener := taken(.ip, '127.0.0.1')!
		host.refuses(['127.0.0.1:${port}'])!
		host.runs('drc-a', port)!
		host.runs('drc-b', database)!
		failures := app.sync_ports(client_of(app), [database])!
		listener.close()!
		assert failures.map(it.container) == ['drc-a']
		assert host.open() == both(database)
		assert state.load('myhost')!.ports == [database]
	})!
}

fn test_what_an_interrupted_drc_left_is_repaired() {
	// Recorded, but closed or never opened.
	with_host([web], fn (host Host, mut app App) ! {
		app.published_ports = [web.str()]
		up_action(mut app, ['alpine', 'a'])!
		assert host.open() == both(web)
	})!
	// Recorded for an `up` that never created its container.
	with_host([web], fn (host Host, mut app App) ! {
		app.sync_ports(client_of(app), [])!
		assert state.load('myhost')!.ports == []
	})!
	// Open, but not recorded.
	with_host([], fn (host Host, mut app App) ! {
		host.runs('drc-a', web)!
		host.opened(web)!
		remove_action(mut app, ['a'])!
		assert host.open() == []
	})!
}

fn test_the_ports_come_back_with_the_tunnel() {
	with_host([spare], fn (host Host, mut app App) ! {
		host.runs('drc-a', web)!
		host.has('drc-b', 'exited', database)!
		app.state.pid = 0
		app.state.save()!
		app.connect()!
		assert host.open() == both(web)
		assert state.load('myhost')!.ports == [web]
		assert !state.load('myhost')!.ports_pending

		// A tunnel that no state names any more would keep them.
		lost := state.load('myhost')!.pid
		assert tunnel.is_ours(lost, 'myhost', app.state.local_socket())
		os.rm(os.join_path(state.directory()!, 'myhost.json'))!
		mut late := new_app('myhost')!
		late.state.socket = '/run/docker.sock'
		late.connect()!
		defer {
			tunnel.close(late.state.pid)
		}
		assert late.state.pid != lost
		assert !tunnel.is_ours(lost, 'myhost', app.state.local_socket())
	})!
}

fn test_a_container_without_ports_does_not_wait_for_the_lock() {
	with_host([web], fn (host Host, mut app App) ! {
		host.runs('drc-a', web)!
		// Not up to this command.
		host.runs('drc-b', database)!
		host.runs('drc-c')!
		turn := app.state.acquire('myhost')!
		defer {
			turn.release()
		}
		app.selection = Selection{'drc-c', container_variable}
		watch := time.new_stopwatch()
		remove_action(mut app, [])!
		up_action(mut app, ['alpine'])!
		// A lock that is not obtained is only a warning for both of them.
		assert watch.elapsed() < 30 * time.second
		assert host.was_asked_nothing()
	})!
}

fn test_two_drc_do_not_change_the_ports_at_once() {
	with_host([web], fn (host Host, mut app App) ! {
		host.runs('drc-a', web)!
		turn := app.state.acquire('myhost')!
		// Even when the state looks right: the other drc may be about to change it.
		waiter := spawn fn () ! {
			mut late := new_app('myhost')!
			late.sync_ports(client_of(late), [web])!
		}()
		host.opened(web, spare)!
		time.sleep(100 * time.millisecond)
		assert host.was_asked_nothing()
		// What changes meanwhile counts, on both sides.
		host.loses('drc-a')!
		host.runs('drc-b', database)!
		app.state.ports = [web, spare]
		app.state.save()!
		turn.release()
		waiter.wait()!
		assert host.open() == both(database)
		assert state.load('myhost')!.ports == [database]
	})!
}

fn test_up_reserves_its_ports_after_the_other_drc() {
	with_host([], fn (host Host, mut app App) ! {
		turn := app.state.acquire('myhost')!
		waiter := spawn fn () ! {
			mut late := new_app('myhost')!
			late.reserve_ports(client_of(late), 'drc-a', [engine.Port{web, web}])!
		}()
		time.sleep(100 * time.millisecond)
		assert host.was_asked_nothing()
		app.state.ports = [spare]
		app.state.save()!
		turn.release()
		waiter.wait()!
		// Forgotten, the port of the other one could not be closed any more.
		assert state.load('myhost')!.ports == [spare, web]
	})!
}

fn test_up_notices_a_container_that_started_during_the_wait() {
	with_host([], fn (host Host, mut app App) ! {
		turn := app.state.acquire('myhost')!
		waiter := spawn fn () string {
			mut late := new_app('myhost') or { return err.msg() }
			late.reserve_ports(client_of(late), 'drc-a', [engine.Port{web, web}]) or { return err.msg() }
			return ''
		}()
		time.sleep(100 * time.millisecond)
		host.runs('drc-b', web)!
		turn.release()
		message := waiter.wait()
		assert message.contains('port ${web} is already published by drc-b'), message
		assert host.open() == []
	})!
}

fn test_the_ports_of_a_new_tunnel_are_opened_after_the_other_drc() {
	with_host([], fn (host Host, mut app App) ! {
		host.runs('drc-a', web)!
		app.state.ports_pending = true
		app.state.save()!
		turn := app.state.acquire('myhost')!
		waiter := spawn fn () ! {
			mut late := new_app('myhost')!
			late.connect()!
		}()
		time.sleep(100 * time.millisecond)
		assert host.was_asked_nothing()
		turn.release()
		waiter.wait()!
		assert host.open() == both(web)
	})!
}

fn test_status_goes_on_when_the_ports_cannot_be_read() {
	with_host([], fn (host Host, mut app App) ! {
		host.runs('drc-a', web)!
		os.write_file(os.join_path(host.root, 'damaged'), '')!
		mut capture := os.stdio_capture()!
		code := status_action(mut app, []) or {
			capture.finish()
			return err
		}
		lines, _ := capture.finish()
		printed := lines.join('\n')
		assert code == 0
		assert printed.contains('published  unknown — reading the ports of drc-a'), printed
	})!
}

fn test_ports_are_not_recorded_for_a_tunnel_that_is_closed() {
	with_host([], fn (host Host, mut app App) ! {
		// `down` does not take the lock.
		mut other := new_app('myhost')!
		other.forget_tunnel(app.state.pid)!
		app.record_ports([web])!
		// The first call has seen that the tunnel is gone.
		app.record_ports([web])!
		assert state.load('myhost')!.ports == []
		assert state.load('myhost')!.pid == 0
	})!
}

fn test_only_ports_that_exist_are_accepted() {
	assert parse_ports(['8080', '5432', '8080', '8081:80', ':80', ':81'])! == [
		engine.Port{8080, 8080},
		engine.Port{5432, 5432},
		engine.Port{8081, 80},
		engine.Port{0, 80},
		engine.Port{0, 81},
	]
	for value in ['', ':', '0', '-1', '65536', '8080:', '0:80', ':0', '8081:65536', 'http', '80x',
		'127.0.0.1:8080:80', '8080/udp', ' 80', '99999999999'] {
		message := failure_of(fn [value] () ! {
			parse_ports([value])!
		})
		assert message.contains('not `${value}`'), message
	}
	message := failure_of(fn () ! {
		parse_ports(['8080', '8080:80'])!
	})
	assert message.contains('for two ports'), message
}

fn test_an_existing_container_must_lead_to_the_port_asked_for() {
	with_host([], fn (host Host, mut app App) ! {
		host.publishes('drc-a', 'running', '${second_web}:8080')!
		for value, expected in {
			'${web}:8080':      'publishes its port 8080 on ${second_web}, not on ${web}'
			'${second_web}:80': 'does not publish its port 80'
			':80':              'does not publish its port 80'
		} {
			app.published_ports = [value]
			message := failure_of(fn [mut app] () ! {
				up_action(mut app, ['alpine', 'a'])!
			})
			assert message.contains(expected), message
		}
	})!
}

fn test_a_port_that_is_already_forwarded_is_preferred() {
	with_host([second_web], fn (host Host, mut app App) ! {
		// The first one by a program of this machine, the second one by drc.
		mut program := net.listen_tcp(.ip, '127.0.0.1:${web}')!
		mut forward := net.listen_tcp(.ip, '127.0.0.1:${second_web}')!
		published := [engine.Port{web, 80}, engine.Port{second_web, 80}]
		found := app.existing_ports('drc-a', [engine.Port{0, 80}], published)!
		program.close()!
		forward.close()!
		assert found == published[1..]
	})!
}

fn test_the_same_up_finds_both_ports_again() {
	for values in [['${web}:80', ':80'], [':80', '${web}:80']] {
		with_host([], fn [values] (host Host, mut app App) ! {
			asked := parse_ports(values)!
			published := [engine.Port{web, 80}, engine.Port{second_web, 80}]
			assert app.existing_ports('drc-a', asked, published)! == published
			// Even when it cannot be opened: `up` then says so.
			mut listener := net.listen_tcp(.ip, '127.0.0.1:${second_web}')!
			found := app.existing_ports('drc-a', asked, published)!
			listener.close()!
			assert found == published
			// One port that leads there is enough.
			assert app.existing_ports('drc-a', asked, published[..1])! == published[..1]
		})!
	}
}

fn test_a_port_leads_to_another_one_of_the_container() {
	with_host([], fn (host Host, mut app App) ! {
		app.published_ports = ['${web}:80']
		up_action(mut app, ['alpine', 'a'])!
		app.published_ports = ['${second_web}:80']
		up_action(mut app, ['alpine', 'b'])!
		assert host.open() == both(web, second_web)
		client := client_of(app)
		assert client.container_creation('drc-a')!.ports == [engine.Port{web, 80}]
		assert client.container_creation('drc-b')!.ports == [engine.Port{second_web, 80}]
	})!
}

fn test_a_container_that_has_the_port_elsewhere_is_not_to_be_removed() {
	published := [engine.Port{8081, 8080}, engine.Port{8082, 8080}]
	elsewhere := refusal('myhost', 'drc-a', engine.Port{8080, 8080}, published)
	assert elsewhere.contains('publishes its port 8080 on 8081, 8082, not on 8080: use that one, or remove the container and what it holds with'), elsewhere

	missing := refusal('myhost', 'drc-a', engine.Port{0, 9090}, published)
	assert missing.contains('does not publish its port 9090 on a fixed port of 127.0.0.1, which only a new container can: remove the container and what it holds with'), missing
}

fn test_drc_picks_a_free_port_and_keeps_it() {
	with_host([], fn (host Host, mut app App) ! {
		app.published_ports = [':80', database.str()]
		printed := printed_by(fn (mut app App, _args []string) !int {
			return up_action(mut app, ['alpine', 'a'])
		}, mut app)!.out
		client := client_of(app)
		ports := client.container_creation('drc-a')!.ports
		assert ports.len == 2
		assert engine.Port{database, database} in ports
		picked := ports.filter(it.container == 80)[0].host
		assert host.open() == both(picked, database)
		assert printed.contains('port 80 of drc-a is ${picked} on localhost here'), printed

		// Not picked again, neither for this container nor for another one.
		app.published_ports = [':80']
		again := printed_by(fn (mut app App, _args []string) !int {
			return up_action(mut app, ['alpine', 'a'])
		}, mut app)!.out
		assert again.contains('port 80 of drc-a is ${picked} on localhost here'), again
		up_action(mut app, ['alpine', 'b'])!
		assert client.container_creation('drc-a')!.ports == ports
		assert client.container_creation('drc-b')!.ports[0].host !in [0, picked]
		assert state.load('myhost')!.ports.len == 3
	})!
}

fn test_the_ports_that_drc_picked_are_said() {
	ports := [engine.Port{40000, 80}, engine.Port{5432, 5432}]
	asked := [engine.Port{0, 80}, engine.Port{5432, 5432}]
	assert picked_lines('drc-a', asked, ports) == ['port 80 of drc-a is 40000 on localhost here']
	// The user knows about the one asked for by its number.
	both_asked := [engine.Port{8081, 80}, engine.Port{0, 80}]
	found := [engine.Port{8081, 80}, engine.Port{40000, 80}]
	assert picked_lines('drc-a', both_asked, found) == ['port 80 of drc-a is 40000 on localhost here']
	// Unless it is the only one that leads there.
	assert picked_lines('drc-a', both_asked, found[..1]) == ['port 80 of drc-a is 8081 on localhost here']
}

fn test_an_existing_container_whose_port_is_taken_here_can_be_removed() {
	with_host([], fn (host Host, mut app App) ! {
		mut listener := net.listen_tcp(.ip, '127.0.0.1:${web}')!
		host.refuses(both(web))!
		host.publishes('drc-a', 'exited', '${web}:80')!
		app.published_ports = [':80']
		taken_here := failure_of(fn [mut app] () ! {
			up_action(mut app, ['alpine', 'a'])!
		})
		listener.close()!
		assert taken_here.contains('port ${web} is already in use on this machine'), taken_here
		assert taken_here.contains('`drc --host myhost rm drc-a`'), taken_here

		// It would not help here.
		host.refuses(['broken 127.0.0.1:${web}'])!
		other := failure_of(fn [mut app] () ! {
			up_action(mut app, ['alpine', 'a'])!
		})
		assert other.contains('read from master failed'), other
		assert !other.contains('rm drc-a'), other
	})!
}

fn test_the_ports_already_used_are_not_picked() {
	with_host([spare], fn (host Host, mut app App) ! {
		host.has('drc-a', 'exited', web)!
		host.runs('drc-b', database)!
		first_free := fn (excluded []int) !int {
			for port in [web, database, spare, 40001, 40002, 40003] {
				if port !in excluded {
					return port
				}
			}
			return error('none')
		}
		// Neither those of the containers, even stopped, nor the one still open
		// here, nor the one asked for, nor the one picked just before.
		asked := [engine.Port{0, 80}, engine.Port{40001, 81}, engine.Port{0, 82}]
		assert app.pick_ports(client_of(app), asked, first_free)! == [
			engine.Port{40002, 80},
			engine.Port{40001, 81},
			engine.Port{40003, 82},
		]
	})!
}

fn test_any_port_that_works_will_do_when_drc_picks() {
	for busy, usable in {
		web:        second_web
		second_web: web
	} {
		with_host([], fn [busy, usable] (host Host, mut app App) ! {
			mut listener := net.listen_tcp(.ip, '127.0.0.1:${busy}')!
			host.refuses(both(busy))!
			host.publishes('drc-a', 'exited', '${web}:80', '${second_web}:80')!
			app.published_ports = [':80']
			up_action(mut app, ['alpine', 'a'])!
			listener.close()!
			assert host.open() == both(usable)
		})!
	}
}

fn test_another_port_is_picked_when_the_host_uses_the_first_one() {
	with_host([], fn (host Host, mut app App) ! {
		// Engines usually name the port, which is not one that was asked for.
		host.fails_to_start('Bind for 127.0.0.1:20000 failed: port is already allocated',
			'Address already in use')!
		app.published_ports = [':80']
		up_action(mut app, ['alpine', 'a'])!
		ports := client_of(app).container_creation('drc-a')!.ports
		assert host.open() == both(ports[0].host)
		assert state.load('myhost')!.ports == [ports[0].host]
		// A different one each time, or the host would refuse it again.
		mut tried := []string{}
		for request in os.read_lines(os.join_path(host.root, 'requests'))! {
			if request.starts_with('forward 127.0.0.1:') && request !in tried {
				tried << request
			}
		}
		assert tried.len == 3, tried.str()
	})!
}

fn test_another_port_is_picked_when_the_first_one_is_taken_during_the_pull() {
	with_host([], fn (host Host, mut app App) ! {
		os.write_file(os.join_path(host.root, 'interlude'), 'takes them')!
		app.published_ports = [':80']
		up_action(mut app, ['alpine', 'a'])!
		ports := client_of(app).container_creation('drc-a')!.ports
		taken_since := os.read_lines(os.join_path(host.root, 'busy'))!
		assert taken_since.len == 2
		assert host.open() == both(ports[0].host)
		assert host.open() != taken_since
	})!
}

fn test_a_port_taken_on_the_host_leaves_no_container() {
	for value, times in {
		'${web}:80': 1
		':80':       3
	} {
		with_host([], fn [value, times] (host Host, mut app App) ! {
			host.fails_to_start(...['port is already allocated'].repeat(times))!
			app.published_ports = [value]
			message := failure_of(fn [mut app] () ! {
				up_action(mut app, ['alpine', 'a'])!
			})
			assert message.contains('already in use on myhost'), message
			assert os.ls(os.join_path(host.root, 'containers'))! == []
			assert host.open() == []
		})!
	}
}

fn test_no_other_port_is_picked_for_one_that_was_asked_for() {
	with_host([], fn (host Host, mut app App) ! {
		reason := 'Bind for 127.0.0.1:${web} failed: port is already allocated'
		host.fails_to_start(reason, reason, reason)!
		app.published_ports = ['${web}:5432', ':80']
		message := failure_of(fn [mut app] () ! {
			up_action(mut app, ['alpine', 'a'])!
		})
		assert message.contains('already in use on myhost'), message
		assert message.contains('`--publish :5432` lets drc pick'), message
		assert os.read_lines(os.join_path(host.root, 'failures'))!.len == 2
	})!
}

fn test_a_new_container_is_told_that_another_port_can_be_picked() {
	with_host([], fn (host Host, mut app App) ! {
		host.runs('drc-b', web)!
		mut listener := net.listen_tcp(.ip, '127.0.0.1:${database}')!
		host.refuses(both(database))!
		mut messages := []string{}
		for port in [web, database] {
			app.published_ports = ['${port}:80']
			messages << failure_of(fn [mut app] () ! {
				up_action(mut app, ['alpine', 'a'])!
			})
		}
		listener.close()!
		assert messages[0].contains('already published by drc-b (`--publish :80` lets'), messages[0]
		assert messages[1].contains('already in use on this machine'), messages[1]
		assert messages[1].contains('(`--publish :80` lets'), messages[1]
		// Not when the tests run as root, nor when a program has it.
		if !tunnel.is_free(81) && !tunnel.is_open(81) && !tunnel.is_answered(81) {
			host.refuses(both(81))!
			app.published_ports = ['81:80']
			privileged := failure_of(fn [mut app] () ! {
				up_action(mut app, ['alpine', 'a'])!
			})
			assert privileged.contains('more privileges'), privileged
			assert privileged.contains('(`--publish :80` lets'), privileged
			app.published_ports = ['${database}:80']
		}
		// Not for a reason that another number would not change.
		host.refuses(['broken 127.0.0.1:${database}'])!
		other := failure_of(fn [mut app] () ! {
			up_action(mut app, ['alpine', 'a'])!
		})
		assert other.contains('read from master failed') && !other.contains('--publish'), other
	})!
}

fn test_only_a_new_container_is_removed_when_it_cannot_start() {
	// It existed.
	with_host([], fn (host Host, mut app App) ! {
		host.publishes('drc-a', 'exited', '${web}:80')!
		host.fails_to_start('port is already allocated')!
		app.published_ports = [':80']
		message := failure_of(fn [mut app] () ! {
			up_action(mut app, ['alpine', 'a'])!
		})
		assert message.contains('already in use on myhost'), message
		assert message.contains('`drc --host myhost rm drc-a`'), message
		assert os.exists(os.join_path(host.root, 'containers', 'drc-a'))
		// Nor by `enter`, which says as much.
		host.fails_to_start('port is already allocated')!
		app.state.container = 'drc-a'
		entered := failure_of(fn [mut app] () ! {
			enter_action(mut app, [])!
		})
		assert entered == message
	})!
	// Another drc created one under the same name meanwhile.
	with_host([], fn (host Host, mut app App) ! {
		host.fails_to_start('Replaced: port is already allocated')!
		app.published_ports = ['${web}:80']
		message := failure_of(fn [mut app] () ! {
			up_action(mut app, ['alpine', 'a'])!
		})
		assert message.contains('already in use on myhost'), message
		assert os.exists(os.join_path(host.root, 'containers', 'drc-a'))
	})!
	// Even before the start.
	with_host([], fn (host Host, mut app App) ! {
		os.write_file(os.join_path(host.root, 'replace-it'), '')!
		message := failure_of(fn [mut app] () ! {
			up_action(mut app, ['alpine', 'a'])!
		})
		assert message.contains('removed by someone else'), message
		assert !message.contains('drc --host myhost rm'), message
		assert os.read_file(os.join_path(host.root, 'containers', 'drc-a'))!.starts_with('created')
	})!
	// Another drc started it meanwhile.
	with_host([], fn (host Host, mut app App) ! {
		host.fails_to_start('Another drc was faster: port is already allocated')!
		app.published_ports = ['${web}:80']
		message := failure_of(fn [mut app] () ! {
			up_action(mut app, ['alpine', 'a'])!
		})
		assert message.contains('cannot remove a running container'), message
		assert message.contains('unless another drc uses it, `drc --host myhost rm drc-a`'), message
		assert os.exists(os.join_path(host.root, 'containers', 'drc-a'))
	})!
	// The ports have nothing to do with it.
	with_host([], fn (host Host, mut app App) ! {
		host.fails_to_start('no such runtime', 'asked again')!
		app.published_ports = [':80']
		message := failure_of(fn [mut app] () ! {
			up_action(mut app, ['alpine', 'a'])!
		})
		assert message.contains('no such runtime') && !message.contains('in use'), message
		assert os.exists(os.join_path(host.root, 'containers', 'drc-a'))
	})!
}

fn test_status_names_the_image_that_up_expects() {
	with_host([], fn (host Host, mut app App) ! {
		host.runs('drc-a', web)!
		assert app.published_containers(client_of(app))!.map(it.image) == ['docker.io/library/alpine']
	})!
}

fn test_status_tells_the_ports_that_answer_from_the_others() {
	containers := [
		Published{'drc-a', 'alpine', [engine.Port{8080, 8080}, engine.Port{8081, 80}]},
		Published{'drc-c', 'alpine', [engine.Port{5433, 5432}]},
	]
	lines := published_lines('myhost', containers, [8080, 8081, 9090])
	assert lines.len == 3
	assert lines[0] == '8080, 8081 -> 80 by drc-a, reachable on localhost here'
	assert lines[1].starts_with('5433 -> 5432 by drc-c, not reachable here: `drc --host myhost --container drc-c up docker.io/library/alpine`')
	assert lines[2] == '9090 by no container that runs, but open here: an `up` is still at work, or the next one will close it or say why it cannot'
	assert published_lines('myhost', containers[..1], [8080, 8081]).len == 1
}

fn test_a_suggested_command_holds_nothing_that_a_shell_would_run() {
	for image in ['alpine;id', 'alpine`id`', 'alpine\nid', r'alpine$(id)', 'alpine id', ''] {
		lines := published_lines('myhost', [Published{'drc-a', image, [engine.Port{web, web}]}], [])
		assert lines == ['${web} by drc-a, not reachable here']
	}
	image := 'ghcr.io/Some_one/a-b:1.0@sha256:0a'
	lines := published_lines('myhost', [Published{'drc-a', image, [engine.Port{web, web}]}], [])
	assert lines[0].contains(' up ${image}`'), lines[0]
}

fn test_a_container_with_a_name_that_a_shell_would_run_is_left_out() {
	with_host([], fn (host Host, mut app App) ! {
		host.runs(r'drc-a$(id)', web)!
		host.runs('drc-b', database)!
		assert app.published_containers(client_of(app))!.map(it.name) == ['drc-b']
	})!
}

fn test_a_command_that_cannot_run_says_what_to_do() {
	with_host([], fn (host Host, mut app App) ! {
		host.runs('drc-a')!
		host.has('drc-b', 'exited')!
		file := os.join_path(host.root, 'file')
		os.write_file(file, '')!
		missing := 'drc-c does not exist on myhost: create it with `drc --host myhost --container drc-c up <distro>`'
		stopped := 'drc-b is stopped: `drc --host myhost --container drc-b up docker.io/library/alpine` starts it again, with its files. If it stops again, `docker logs drc-b` on myhost may say why'
		for name, expected in {
			// The engine has the last word when the container is not the reason.
			'drc-a': 'preparing command in drc-a: engine: cannot run a command in it'
			'drc-b': stopped
			'drc-c': missing
		} {
			app.state.container = name
			for action in [exec_action, shell_action] {
				assert failure_of(fn [action, mut app] () ! {
					action(mut app, ['true'])!
				}) == expected
			}
			os.write_file(os.join_path(host.root, 'podman'), '')!
			assert failure_of(fn [mut app] () ! {
				exec_action(mut app, ['true'])!
			}) == expected
			os.rm(os.join_path(host.root, 'podman'))!
		}
		for action in [exec_action, enter_action] {
			assert failure_of(fn [action, mut app] () ! {
				action(mut app, ['true'])!
			}) == missing
		}
		for arguments in [[file, ':/work'], [':/work', host.root]] {
			assert failure_of(fn [arguments, mut app] () ! {
				copy_action(mut app, arguments)!
			}) == missing
		}
		app.state.container = 'drc-a'
		assert failure_of(fn [file, mut app] () ! {
			copy_action(mut app, [file, ':/work'])!
		}) == '/work is not a directory of drc-a: `cp` copies into one that exists, without renaming. `drc --host myhost --container drc-a x mkdir -p /work` creates it, for a copy at /work/file'
		assert failure_of(fn [file, mut app] () ! {
			copy_action(mut app, [file, ':/a b'])!
		}) == '/a b is not a directory of drc-a: `cp` copies into one that exists, without renaming'
		// As with the `cp` of the system, but `mkdir` would create a directory there.
		for destination in [':/work/file', ':work/file', ':/work/file/'] {
			assert failure_of(fn [file, destination, mut app] () ! {
				copy_action(mut app, [file, destination])!
			}).ends_with('`cp` copies into one that exists, without renaming. Give `:/work` instead')
		}
		assert failure_of(fn [host, mut app] () ! {
			copy_action(mut app, [':/work', host.root])!
		}) == 'downloading from drc-a: engine: Could not find the file'
		assert failure_of(fn [file, mut app] () ! {
			copy_action(mut app, [file, ':work'])!
		}).ends_with(' x mkdir -p /work` creates it, for a copy at /work/file')
		spaced := os.join_path(host.root, 'a b')
		os.write_file(spaced, '')!
		for name in ['drc-a', 'drc-b'] {
			app.state.container = name
			assert failure_of(fn [spaced, mut app] () ! {
				copy_action(mut app, [spaced, ':/work/a b'])!
			}).ends_with(' Give `:/work` instead')
		}
		app.state.container = 'drc-a'
		// The parent would be in the advice, so it has to be a plain word.
		assert failure_of(fn [file, mut app] () ! {
			copy_action(mut app, [file, ':/a b/file'])!
		}) == '/a b/file is not a directory of drc-a: `cp` copies into one that exists, without renaming'
		src := os.join_path(host.root, 'src')
		os.mkdir(src)!
		for source in [src, src + '/'] {
			assert failure_of(fn [source, mut app] () ! {
				copy_action(mut app, [source, ':/work/src'])!
			}).ends_with(' Give `:/work` instead')
		}
		assert failure_of(fn [src, mut app] () ! {
			copy_action(mut app, [src + '/.', ':/work'])!
		}).ends_with(' x mkdir -p /work` creates it')
		assert failure_of(fn [src, mut app] () ! {
			copy_action(mut app, [src + '/.', ':/work/.'])!
		}).contains(' x mkdir -p /work/.` creates it')
		// The file is there already.
		os.write_file(os.join_path(host.root, 'not-a-directory'), '')!
		for destination, hint in {
			':/work/file': '. If /work/file is a file, give `:/work` instead: `cp` copies into a directory, without renaming'
			':/work/b':    ''
		} {
			assert failure_of(fn [file, destination, mut app] () ! {
				copy_action(mut app, [file, destination])!
			}) == 'uploading to drc-a: engine: extraction point is not a directory${hint}'
		}
		assert failure_of(fn [src, mut app] () ! {
			copy_action(mut app, [src + '/.', ':/'])!
		}) == 'uploading to drc-a: engine: extraction point is not a directory'
		os.rm(os.join_path(host.root, 'not-a-directory'))!
		// This failure is not one of the container.
		nope := os.join_path(host.root, 'nope')
		assert failure_of(fn [nope, mut app] () ! {
			copy_action(mut app, [nope, ':/work/nope'])!
		}) == '${nope} does not exist'
		// Being stopped does not prevent a copy, and is not why a start fails.
		app.state.container = 'drc-b'
		assert failure_of(fn [file, mut app] () ! {
			copy_action(mut app, [file, ':/work'])!
		}) == '/work is not a directory of drc-b: `cp` copies into one that exists, without renaming. ${stopped}'
		assert failure_of(fn [host, mut app] () ! {
			copy_action(mut app, [':/work', host.root])!
		}) == 'downloading from drc-b: engine: Could not find the file'
		// An image that a shell would interpret is not in a command to copy.
		os.write_file(os.join_path(host.root, 'image'), r'alpine;$(id)')!
		assert failure_of(fn [mut app] () ! {
			exec_action(mut app, ['true'])!
		}) == 'drc-b is stopped'
		os.write_file(os.join_path(host.root, 'no-network'), '')!
		assert failure_of(fn [mut app] () ! {
			enter_action(mut app, [])!
		}) == 'starting drc-b: engine: network not found'
		// Nor is it known what to do when the container cannot be looked at.
		app.state.container = 'drc-a'
		os.write_file(os.join_path(host.root, 'damaged'), 'drc-a')!
		assert failure_of(fn [mut app] () ! {
			exec_action(mut app, ['true'])!
		}) == 'preparing command in drc-a: engine: cannot run a command in it'
		assert failure_of(fn [file, mut app] () ! {
			copy_action(mut app, [file, ':/work'])!
		}) == 'uploading to drc-a: engine: Could not find the file'
		assert failure_of(fn [host, mut app] () ! {
			copy_action(mut app, [':/work', host.root])!
		}) == 'downloading from drc-a: engine: Could not find the file'
	})!
}

fn test_status_says_which_containers_cannot_run_a_command() {
	with_host([], fn (host Host, mut app App) ! {
		host.runs('drc-a')!
		host.has('drc-b', 'exited')!
		app.state.container = 'drc-a'
		assert !printed_by(status_action, mut app)!.out.contains('note ')
		app.state.container = 'drc-b'
		app.selection = Selection{'drc-c', container_flag}
		notes := printed_by(status_action, mut app)!.out.split_into_lines().filter(it.starts_with('note       '))
		assert notes.len == 2
		assert notes[0].contains('drc-b is stopped: ')
		assert notes[1].contains('drc-c does not exist on myhost: ')
		// Once is enough when both are the same one.
		app.selection = Selection{'drc-b', container_flag}
		assert printed_by(status_action, mut app)!.out.count('note  ') == 1
		// Written in the state by someone else than drc.
		app.selection = Selection{}
		app.state.container = r'drc-$(id)'
		assert !printed_by(status_action, mut app)!.out.contains('note  ')
		app.state.save()!
		written := app.status_report().session or { ContainerReport{} }
		assert written.running or { true } == false
		app.state.container = 'drc-b'
		// The engine says that it runs, but refuses the commands.
		os.write_file(os.join_path(host.root, 'restarting'), '')!
		app.state.container = 'drc-a'
		assert printed_by(status_action, mut app)!.out.contains('note       drc-a keeps restarting: `docker logs drc-a` on myhost may say why')
		os.rm(os.join_path(host.root, 'restarting'))!
		app.state.container = 'drc-b'
		// Saying nothing would mean that it runs.
		os.write_file(os.join_path(host.root, 'damaged'), '')!
		assert printed_by(status_action, mut app)!.out.contains('note       the state of drc-b is not known: ')
	})!
}

fn test_up_speaks_to_agents_on_stderr() {
	with_host([], fn (host Host, mut app App) ! {
		saved := os.getenv(agent_variable)
		defer {
			os.setenv(agent_variable, saved, true)
		}
		up := fn (mut app App, _args []string) !int {
			return up_action(mut app, ['alpine'])
		}
		os.setenv(agent_variable, '', true)
		created := printed_by(up, mut app)!
		repeated := printed_by(up, mut app)!
		assert created == Printed{'drc-alpine (docker.io/library/alpine) ready on myhost', ''}
		assert repeated == created
		os.setenv(agent_variable, 'secret', true)
		told := printed_by(up, mut app)!
		assert told.out == created.out
		assert told.err == 'drc: ${existed_note('drc-alpine')}\ndrc: ${shared_note('drc-alpine', 'myhost')}'
		host.loses('drc-alpine')!
		assert !printed_by(up, mut app)!.err.contains('existed already')
		app.selection = Selection{'drc-alpine', container_variable}
		assert printed_by(up, mut app)!.err == 'drc: ' + existed_note('drc-alpine')
		// Its error tells how to remove the container, which may be the one of someone else.
		host.has('drc-short', 'exited')!
		os.write_file(os.join_path(host.root, 'commands', 'drc-short'), '["bash"]')!
		app.selection = Selection{'drc-short', container_variable}
		said_at_failure := said_by(fn [up, mut app] () ! {
			up(mut app, []) or { eprintln(err.msg()) }
		})!
		assert said_at_failure.starts_with('drc: ${existed_note('drc-short')}\ndrc-short stopped at once')
		app.selection = Selection{'drc-alpine', container_variable}
		// The others say nothing about it.
		for action in [list_action, status_action, exec_action] {
			said := said_by(fn [action, mut app] () ! {
				action(mut app, ['true'])!
			})!
			assert said == ''
		}
	})!
}
