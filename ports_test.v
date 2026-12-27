module main

import engine
import net
import net.unix
import os
import state
import time

// These run the commands against a fake ssh and a fake engine. Each container is
// a file that holds its status and its ports, and each port open on this machine
// is a file too.

const fake_ssh = r'#!/bin/sh
root=${0%/*}
if [ "$1" = -N ]; then
	while [ $# -gt 1 ]; do
		case "$1" in
		-S) control=$2 ;;
		-L) ln -s "$root/engine.sock" "${2%%:*}" ;;
		esac
		shift
	done
	: > "$control"
	exec sleep 30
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
	rm -f "$root/open/$forward"
elif grep -qxF -- "$forward" "$root/busy"; then
	echo "mux_client_forward: forwarding request failed: Port forwarding failed"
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
		mut buffer := []u8{len: 65536}
		count := conn.read(mut buffer) or { 0 }
		if count > 0 {
			status, body := answer(root, buffer[..count].bytestr())
			conn.write_string('HTTP/1.1 ${status} Whatever\r\nContent-Length: ${body.len}\r\nConnection: close\r\n\r\n${body}') or {}
		}
		conn.close() or {}
	}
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
		mut listed := []string{}
		for name in os.ls(directory) or { [] } {
			status := (os.read_file(os.join_path(directory, name)) or { '' }).all_before(' ')
			listed << '{"Names":["/${name}"],"Image":"docker.io/library/alpine","State":"${status}","Status":"${status}"}'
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
	if !path.starts_with('/containers/') {
		return 200, '{}'
	}
	name := path.all_after('/containers/').all_before('?').all_before('/')
	file := os.join_path(directory, name)
	content := os.read_file(file) or { return 404, '{"message":"No such container"}' }
	if method == 'DELETE' {
		os.rm(file) or {}
		return 204, ''
	}
	if path.ends_with('/start') {
		// This one ends as soon as it starts.
		status := if name == 'drc-short' { 'exited' } else { 'running' }
		os.write_file(file, '${status} ${content.all_after(' ')}') or {}
		return 204, ''
	}
	bindings := content.all_after(' ').fields().map('"${it}/tcp":[{"HostIp":"127.0.0.1","HostPort":"${it}"}]')
	return 200, '{"Config":{"Image":"docker.io/library/alpine"},"HostConfig":{"PortBindings":{${bindings.join(',')}}}}'
}

fn client_of(app &App) &engine.Client {
	client := engine.new(app.state.local_socket())
	return &client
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

fn test_up_adds_its_ports_and_rm_only_closes_those() {
	with_host([], fn (host Host, mut app App) ! {
		app.published_ports = [8080]
		assert up_action(mut app, ['alpine', 'a'])! == 0
		app.published_ports = [5432]
		assert up_action(mut app, ['alpine', 'b'])! == 0
		assert host.open() == both(8080, 5432)
		// Neither closes them nor asks for others.
		app.published_ports = []
		assert up_action(mut app, ['alpine', 'c'])! == 0
		assert host.open() == both(8080, 5432)

		assert remove_action(mut app, ['a'])! == 0
		assert host.open() == both(5432)
		assert state.load('myhost')!.ports == [5432]
	})!
}

fn test_up_can_be_repeated_and_restarts_what_had_stopped() {
	with_host([], fn (host Host, mut app App) ! {
		host.has('drc-a', 'exited', 8080)!
		up_action(mut app, ['alpine', 'a'])!
		assert host.open() == both(8080)
		app.published_ports = [8080]
		up_action(mut app, ['alpine', 'a'])!
		assert host.open() == both(8080)
	})!
}

fn test_a_container_does_not_get_ports_after_its_creation() {
	with_host([], fn (host Host, mut app App) ! {
		host.runs('drc-a', 5432)!
		app.published_ports = [5432, 8080]
		message := failure_of(fn [mut app] () ! {
			up_action(mut app, ['alpine', 'a'])!
		})
		assert message.contains('does not publish 8080'), message
	})!
}

fn test_a_port_that_is_taken_stops_up_before_anything_is_created() {
	with_host([], fn (host Host, mut app App) ! {
		host.runs('drc-a', 5432)!
		app.published_ports = [5432]
		up := fn [mut app] () ! {
			up_action(mut app, ['alpine', 'b'])!
		}
		mut message := failure_of(up)
		assert message.contains('already published by drc-a'), message

		port, mut listener := taken(.ip, '127.0.0.1')!
		host.refuses(['127.0.0.1:${port}'])!
		app.published_ports = [9090, port]
		message = failure_of(fn [mut app] () ! {
			up_action(mut app, ['alpine', 'b'])!
		})
		listener.close()!
		assert message.contains('${port} is already in use on this machine'), message
		assert !os.exists(os.join_path(host.root, 'containers', 'drc-b'))
		// Neither the one that could be opened, nor the other half of the port.
		assert host.open() == both(5432)
		assert state.load('myhost')!.ports == [5432]
	})!
}

fn test_up_does_not_succeed_when_a_port_it_was_asked_for_is_closed() {
	with_host([], fn (host Host, mut app App) ! {
		app.published_ports = [8080]
		message := failure_of(fn [mut app] () ! {
			up_action(mut app, ['alpine', 'short'])!
		})
		assert message.contains('8080'), message
		assert host.open() == []
	})!
}

fn test_a_port_is_refused_when_another_program_has_half_of_it() {
	with_host([], fn (host Host, mut app App) ! {
		// `localhost` would lead to that program.
		port, mut listener := taken(.ip6, '[::1]') or { return }
		host.refuses(['[::1]:${port}'])!
		message := failure_of(fn [mut app, port] () ! {
			app.open_port(port)!
		})
		listener.close()!
		assert message.contains('already in use'), message
		assert host.open() == []
		assert app.state.ports == []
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

fn test_a_port_in_use_here_does_not_prevent_the_others() {
	with_host([], fn (host Host, mut app App) ! {
		port, mut listener := taken(.ip, '127.0.0.1')!
		host.refuses(['127.0.0.1:${port}'])!
		host.runs('drc-a', port)!
		host.runs('drc-b', 5432)!
		failures := app.sync_ports(client_of(app), [5432])!
		listener.close()!
		assert failures.map(it.container) == ['drc-a']
		assert host.open() == both(5432)
		assert state.load('myhost')!.ports == [5432]
	})!
}

fn test_what_an_interrupted_drc_left_is_repaired() {
	// Recorded, but closed or never opened.
	with_host([8080], fn (host Host, mut app App) ! {
		app.published_ports = [8080]
		up_action(mut app, ['alpine', 'a'])!
		assert host.open() == both(8080)
	})!
	// Recorded for an `up` that never created its container.
	with_host([8080], fn (host Host, mut app App) ! {
		app.sync_ports(client_of(app), [])!
		assert state.load('myhost')!.ports == []
	})!
	// Open, but not recorded.
	with_host([], fn (host Host, mut app App) ! {
		host.runs('drc-a', 8080)!
		for address in both(8080) {
			os.write_file(os.join_path(host.root, 'open', address), '')!
		}
		remove_action(mut app, ['a'])!
		assert host.open() == []
	})!
}

fn test_the_ports_come_back_with_the_tunnel() {
	with_host([9090], fn (host Host, mut app App) ! {
		host.runs('drc-a', 8080)!
		host.has('drc-b', 'exited', 5432)!
		app.state.pid = 0
		app.state.save()!
		app.connect()!
		pid := state.load('myhost')!.pid
		os.system_args(['kill', pid.str()])
		assert host.open() == both(8080)
		assert state.load('myhost')!.ports == [8080]
	})!
}

fn test_a_container_without_ports_does_not_wait_for_the_lock() {
	with_host([8080], fn (host Host, mut app App) ! {
		host.runs('drc-a', 8080)!
		// Not up to this command.
		host.runs('drc-b', 5432)!
		host.runs('drc-c')!
		turn := app.state.acquire('myhost')!
		defer {
			turn.release()
		}
		app.selection = Selection{'drc-c', container_variable}
		remove_action(mut app, [])!
		up_action(mut app, ['alpine'])!
		assert host.was_asked_nothing()
	})!
}

fn test_two_drc_do_not_change_the_ports_at_once() {
	with_host([8080], fn (host Host, mut app App) ! {
		host.runs('drc-a', 8080)!
		turn := app.state.acquire('myhost')!
		// Even when the state looks right: the other drc may be about to change it.
		waiter := spawn fn () ! {
			mut late := new_app('myhost')!
			late.sync_ports(client_of(late), [8080])!
		}()
		time.sleep(100 * time.millisecond)
		assert host.was_asked_nothing()
		// What changes meanwhile counts, on both sides.
		host.loses('drc-a')!
		host.runs('drc-b', 5432)!
		app.state.ports = [8080, 9090]
		app.state.save()!
		turn.release()
		waiter.wait()!
		assert host.open() == both(5432)
		assert state.load('myhost')!.ports == [5432]
	})!
}

fn test_ports_are_not_recorded_for_a_tunnel_that_is_closed() {
	with_host([], fn (host Host, mut app App) ! {
		// `down` does not take the lock.
		mut other := new_app('myhost')!
		other.forget_tunnel(app.state.pid)!
		app.record_ports([8080])!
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

fn test_status_tells_the_ports_that_answer_from_the_others() {
	containers := [
		Published{'drc-a', 'alpine', [8080, 8081]},
		Published{'drc-c', 'alpine', [5432]},
	]
	lines := published_lines(containers, [8080, 8081, 9090])
	assert lines.len == 3
	assert lines[0] == '8080, 8081 by drc-a, reachable on localhost here'
	assert lines[1].starts_with('5432 by drc-c, not reachable here: `drc --container c up alpine`')
	assert lines[2].starts_with('9090 by no container')
	assert published_lines(containers[..1], [8080, 8081]).len == 1
}
