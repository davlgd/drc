module main

import engine
import net
import net.unix
import net.urllib
import os
import state
import time
import tunnel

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
	// Short, since a socket path is limited.
	root := os.join_path(os.real_path('/tmp'), 'drc${os.getpid()}')
	host := Host{
		root: root
	}
	for directory in ['open', 'containers'] {
		os.mkdir_all(os.join_path(root, directory))!
	}
	os.write_file(os.join_path(root, 'ssh'), fake_ssh)!
	os.chmod(os.join_path(root, 'ssh'), 0o700)!
	os.setenv('HOME', root, true)
	os.setenv('PATH', '${root}:${path}', true)
	defer {
		os.setenv('HOME', home, true)
		os.setenv('PATH', path, true)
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
	os.write_file(os.join_path(h.root, 'containers', name), '${status} ${ports.map(it.str()).join(' ')}')!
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
			conn.write_string('HTTP/1.1 ${status} Whatever\r\nContent-Length: ${body.len}\r\nConnection: close\r\n\r\n${body}') or {}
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
	if path.starts_with('/containers/json') {
		if os.exists(os.join_path(directory, 'drc-wedges')) {
			return 500, '{"message":"no answer"}'
		}
		if os.exists(os.join_path(root, 'down')) {
			mut other := new_app('myhost') or { return 500, '{}' }
			other.forget_tunnel(other.state.pid) or { return 500, '{}' }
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
		mut ports := []string{}
		for part in request.split('"HostPort":"')[1..] {
			ports << part.all_before('"')
		}
		os.write_file(os.join_path(directory, path.all_after('name=')), 'created ${ports.join(' ')}') or {}
		return 201, '{}'
	}
	if path.starts_with('/images/') {
		os.write_file(os.join_path(root, 'image-wanted'), '') or {}
		// Another drc acts during the pull.
		interlude := os.join_path(root, 'interlude')
		if os.exists(interlude) {
			mut other := state.load('myhost') or { return 500, '{}' }
			other.ports = []
			other.save() or { return 500, '{}' }
			os.mv(interlude, os.join_path(root, 'busy')) or {}
		}
	}
	if !path.starts_with('/containers/') {
		return 200, '{}'
	}
	escaped := path.all_after('/containers/').all_before('?').all_before('/')
	name := urllib.query_unescape(escaped) or { return 400, '{}' }
	file := os.join_path(directory, name)
	content := os.read_file(file) or { return 404, '{"message":"No such container"}' }
	if method == 'DELETE' {
		os.rm(file) or {}
		return 204, ''
	}
	if path.ends_with('/start') {
		if os.exists(os.join_path(root, 'does-not-start')) {
			return 500, '{"message":"no such runtime"}'
		}
		// This one ends as soon as it starts.
		status := if name == 'drc-short' { 'exited' } else { 'running' }
		os.write_file(file, '${status} ${content.all_after(' ')}') or {}
		return 204, ''
	}
	bindings := content.all_after(' ').fields().map('"${it}/tcp":[{"HostIp":"127.0.0.1","HostPort":"${it}"}]')
	if os.exists(os.join_path(root, 'damaged')) {
		return 500, '{"message":"cannot inspect it"}'
	}
	image := os.read_file(os.join_path(root, 'image')) or { 'docker.io/library/alpine' }
	return 200, '{"Config":{"Image":"${image}"},"HostConfig":{"PortBindings":{${bindings.join(',')}}}}'
}

fn client_of(app &App) &engine.Client {
	client := engine.new(app.state.local_socket())
	return &client
}

// Ports for the tests. Only ssh and the engine are fake: a program that already has
// one of these on this machine would be noticed.
const web = free_from(8080)
const database = free_from(5432)
const spare = free_from(9090)

fn free_from(first int) int {
	for port in first .. first + 200 {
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
		app.published_ports = [web]
		assert up_action(mut app, ['alpine', 'a'])! == 0
		app.published_ports = [database]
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
		app.published_ports = [port]
		assert up_action(mut app, ['alpine', 'a'])! == 0
		app.published_ports = [database]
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
		app.published_ports = [web]
		up_action(mut app, ['alpine', 'a'])!
		assert host.open() == both(web)
	})!
}

fn test_a_container_does_not_get_ports_after_its_creation() {
	with_host([], fn (host Host, mut app App) ! {
		host.runs('drc-a', database)!
		app.published_ports = [database, web]
		message := failure_of(fn [mut app] () ! {
			up_action(mut app, ['alpine', 'a'])!
		})
		assert message.contains('does not publish ${web}'), message
		assert message.contains('drc --host myhost rm drc-a'), message
	})!
}

fn test_a_port_that_is_taken_stops_up_before_anything_is_created() {
	with_host([], fn (host Host, mut app App) ! {
		host.runs('drc-a', database)!
		app.published_ports = [database]
		up := fn [mut app] () ! {
			up_action(mut app, ['alpine', 'b'])!
		}
		mut message := failure_of(up)
		assert message.contains('already published by drc-a'), message

		port, mut listener := taken(.ip, '127.0.0.1')!
		host.refuses(['127.0.0.1:${port}'])!
		app.published_ports = [spare, port]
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
	with_host([], fn (host Host, mut app App) ! {
		app.published_ports = [web]
		message := failure_of(fn [mut app] () ! {
			up_action(mut app, ['alpine', 'short'])!
		})
		assert message.contains('stopped as soon as'), message
		assert host.open() == []
	})!
	// Nothing is known of the ports once the engine fails.
	with_host([], fn (host Host, mut app App) ! {
		app.published_ports = [web]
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
		app.published_ports = [web]
		up_action(mut app, ['alpine', 'a'])!
		assert state.load('myhost')!.ports == [web]

		app.published_ports = [database]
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
		os.write_file(os.join_path(host.root, 'does-not-start'), '')!
		app.published_ports = [web]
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
		app.published_ports = [port]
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
		app.published_ports = [web]
		message := failure_of(fn [mut app] () ! {
			up_action(mut app, ['alpine', 'a'])!
		})
		assert message.contains('read from master failed'), message
		assert !os.exists(os.join_path(host.root, 'containers', 'drc-a'))
	})!
}

fn test_a_selected_container_publishes_ports_too() {
	with_host([], fn (host Host, mut app App) ! {
		app.published_ports = [web]
		up_action(mut app, ['alpine', 'a'])!
		mut other := new_app('myhost')!
		other.selection = Selection{'drc-b', container_variable}
		other.published_ports = [database]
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
		app.published_ports = [database]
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
		assert message.contains('drc --host myhost rm drc-broken'), message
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
		app.published_ports = [port]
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
		assert said.contains('port ${port} of drc-a is not reachable here'), said
		assert said.contains('port ${port} of drc-c is not reachable here'), said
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
		assert own.contains('port ${port} of drc-a is not reachable here'), own
		assert other == '', other

		// The list of the containers fails.
		os.write_file(os.join_path(host.root, 'containers', 'drc-wedges'), 'running ')!
		unknown := said_by(fn [mut app] () ! {
			assert app.announce_ports(client_of(app), 'drc-b', [web]) == [web]
		})!
		assert unknown.contains('the published ports are not up to date here'), unknown
	})!
}

fn test_a_container_that_did_not_start_is_said_to_be_there() {
	with_host([], fn (host Host, mut app App) ! {
		os.write_file(os.join_path(host.root, 'does-not-start'), '')!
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
			assert message.contains('drc --host myhost rm drc-a'), message
		}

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
		app.published_ports = [web]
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
			late.reserve_ports(client_of(late), 'drc-a', [web])!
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
			late.reserve_ports(client_of(late), 'drc-a', [web]) or { return err.msg() }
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
	assert check_ports([8080, 5432, 8080])! == [8080, 5432]
	for port in [0, -1, 65536] {
		message := failure_of(fn [port] () ! {
			check_ports([port])!
		})
		assert message.contains('between 1 and 65535'), port.str()
	}
}

fn test_status_names_the_image_that_up_expects() {
	with_host([], fn (host Host, mut app App) ! {
		host.runs('drc-a', web)!
		assert app.published_containers(client_of(app))!.map(it.image) == ['docker.io/library/alpine']
	})!
}

fn test_status_tells_the_ports_that_answer_from_the_others() {
	containers := [
		Published{'drc-a', 'alpine', [8080, 8081]},
		Published{'drc-c', 'alpine', [5432]},
	]
	lines := published_lines('myhost', containers, [8080, 8081, 9090])
	assert lines.len == 3
	assert lines[0] == '8080, 8081 by drc-a, reachable on localhost here'
	assert lines[1].starts_with('5432 by drc-c, not reachable here: `drc --host myhost --container drc-c up docker.io/library/alpine`')
	assert lines[2] == '9090 by no container that runs, but open here: an `up` is still at work, or the next one will close it or say why it cannot'
	assert published_lines('myhost', containers[..1], [8080, 8081]).len == 1
}

fn test_a_suggested_command_holds_nothing_that_a_shell_would_run() {
	for image in ['alpine;id', 'alpine`id`', 'alpine\nid', r'alpine$(id)', 'alpine id', ''] {
		lines := published_lines('myhost', [Published{'drc-a', image, [web]}], [])
		assert lines == ['${web} by drc-a, not reachable here']
	}
	image := 'ghcr.io/Some_one/a-b:1.0@sha256:0a'
	lines := published_lines('myhost', [Published{'drc-a', image, [web]}], [])
	assert lines[0].contains(' up ${image}`'), lines[0]
}

fn test_a_container_with_a_name_that_a_shell_would_run_is_left_out() {
	with_host([], fn (host Host, mut app App) ! {
		host.runs(r'drc-a$(id)', web)!
		host.runs('drc-b', database)!
		assert app.published_containers(client_of(app))!.map(it.name) == ['drc-b']
	})!
}
