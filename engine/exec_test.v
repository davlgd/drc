module engine

import net
import net.unix
import os
import time

const attached = 'HTTP/1.1 101 UPGRADED\r\n\r\n'

// Behaviour is what a fake engine does once a command is attached.
type Behaviour = fn (mut conn unix.StreamConn)

// run_attached streams a command served by `behave` and returns its error,
// empty when there is none. The engine then keeps the connection open unless
// `closes` is set, so nothing but the end of the output can end the call.
fn run_attached(stdin int, closes bool, behave Behaviour) !string {
	path := os.join_path(os.temp_dir(), 'drc${os.getpid()}-exec.sock')
	os.rm(path) or {}
	mut listener := unix.listen_stream(path)!
	defer {
		listener.close() or {}
		os.rm(path) or {}
	}
	returned := chan string{cap: 1}
	spawn fn (path string, stdin int, returned chan string) {
		new(path).stream_exec('id', stdin: stdin) or {
			returned <- err.msg()
			return
		}
		returned <- ''
	}(path, stdin, returned)

	mut conn := listener.accept()!
	// The head and the body of the request are written separately. What is left
	// of them would pass for input.
	mut request := ''
	for !request.ends_with('"Tty":false}') {
		mut buffer := []u8{len: buffer_size}
		count := conn.read(mut buffer)!
		request += buffer[..count].bytestr()
	}
	conn.write_string(attached)!
	behave(mut conn)
	if closes {
		conn.close()!
	}
	mut outcome := 'still running'
	select {
		message := <-returned {
			outcome = message
		}
		5 * time.second {
		}
	}
	if !closes {
		conn.close()!
	}
	return outcome
}

// read_some reads what the client sends, and gives up when nothing comes.
fn read_some(mut conn unix.StreamConn, mut buffer []u8) !int {
	for _ in 0 .. 5 {
		if has_data(conn.sock.handle, 1000) {
			return conn.read(mut buffer)
		}
	}
	return error('nothing to read')
}

fn end_output(mut conn unix.StreamConn) {
	net.shutdown(conn.sock.handle, how: .write)
}

fn test_a_refusal_to_start_the_command_keeps_its_status() {
	path := os.join_path(os.temp_dir(), 'drc${os.getpid()}-exec.sock')
	os.rm(path) or {}
	mut listener := unix.listen_stream(path)!
	defer {
		listener.close() or {}
		os.rm(path) or {}
	}
	server := spawn fn (mut listener unix.StreamListener) {
		mut conn := listener.accept() or { return }
		mut request := ''
		for !request.ends_with('"Tty":false}') {
			mut buffer := []u8{len: buffer_size}
			count := conn.read(mut buffer) or { break }
			request += buffer[..count].bytestr()
		}
		conn.write_string('HTTP/1.1 409 Conflict\r\nContent-Length: 0\r\n\r\n') or {}
		conn.close() or {}
	}(mut listener)
	mut refused := false
	new(path).stream_exec('id', stdin: -1) or { refused = is_about_the_target(err) }
	server.wait()
	assert refused
}

fn test_a_finished_command_does_not_wait_for_its_input_to_close() {
	mut input := os.pipe()!
	defer {
		input.close()
	}
	assert run_attached(input.read_fd, false, end_output)! == ''
}

fn test_a_finished_command_does_not_wait_for_its_input_to_be_taken() {
	// More than the socket buffers hold, and nobody reads it.
	stdin := os.open('/dev/zero')!
	for closes in [false, true] {
		assert run_attached(stdin.fd, closes, fn (mut conn unix.StreamConn) {
			time.sleep(100 * time.millisecond)
			end_output(mut conn)
		})! == ''
	}
}

fn test_an_engine_that_goes_away_with_input_unread_ends_the_output() {
	// Linux calls this a reset, macOS an end of stream.
	mut input := os.pipe()!
	defer {
		input.close()
	}
	input.write_string('unread')!
	assert run_attached(input.read_fd, true, fn (mut conn unix.StreamConn) {
		time.sleep(100 * time.millisecond)
	})! == ''
}

fn test_input_arrives_as_it_is_written() {
	mut input := os.pipe()!
	defer {
		input.close()
	}
	input.write_string('line\n')!
	received := chan string{cap: 1}
	assert run_attached(input.read_fd, false, fn [received] (mut conn unix.StreamConn) {
		mut buffer := []u8{len: 64}
		count := read_some(mut conn, mut buffer) or { 0 }
		received <- buffer[..count].bytestr()
		end_output(mut conn)
	})! == ''
	line := <-received
	assert line == 'line\n'
}

fn test_the_whole_input_arrives_and_then_ends() {
	path := os.join_path(os.temp_dir(), 'drc${os.getpid()}-input')
	os.write_file(path, 'x'.repeat(3_000_000))!
	defer {
		os.rm(path) or {}
	}
	stdin := os.open(path)!
	received := chan int{cap: 1}
	outcome := run_attached(stdin.fd, false, fn [received] (mut conn unix.StreamConn) {
		mut total := 0
		mut buffer := []u8{len: buffer_size}
		for {
			total += read_some(mut conn, mut buffer) or {
				received <- if is_end_of_stream(err) { total } else { -1 }
				break
			}
		}
		// The output goes on after the input has ended. A frame that is refused
		// shows that it is still read.
		time.sleep(100 * time.millisecond)
		conn.write([u8(9), 0, 0, 0, 0, 0, 0, 1, 0]) or {}
	})!
	total := <-received
	assert total == 3_000_000
	assert outcome == 'unknown stream 9'
}

fn test_a_directory_as_input_stops_before_the_command() {
	directory := os.open(os.temp_dir())!
	mut failure := ''
	// Nothing listens there, so any request would give another error.
	new('/nonexistent').exec('container', stdin: directory.fd) or { failure = err.msg() }
	assert failure == 'reading standard input: Is a directory'
}

fn test_looking_at_the_input_takes_nothing_from_it() {
	mut input := os.pipe()!
	defer {
		input.close()
	}
	input.write_string('line')!
	mut failure := ''
	new('/nonexistent').exec('container', stdin: input.read_fd) or { failure = err.msg() }
	assert failure.starts_with('preparing command in container: '), failure
	assert os.fd_is_pending(input.read_fd)
	left, _ := os.fd_read(input.read_fd, 64)
	assert left == 'line'
}

fn test_an_input_that_cannot_be_read_is_not_a_complete_one() {
	directory := os.open(os.temp_dir())!
	outcome := run_attached(directory.fd, false, fn (mut conn unix.StreamConn) {
		// The command reads its input to the end, as `cat` does, and goes on
		// running without one.
		mut buffer := []u8{len: 64}
		mut ended := false
		read_some(mut conn, mut buffer) or { ended = is_end_of_stream(err) }
		if ended {
			end_output(mut conn)
		}
	})!
	assert outcome == 'reading standard input: Is a directory'
}

fn test_an_input_without_data_yet_is_waited_for() {
	mut input := os.pipe()!
	defer {
		input.close()
		// The thread polls this descriptor. It must find it closed, and end,
		// before the next test gets the same number.
		time.sleep(100 * time.millisecond)
	}
	assert C.fcntl(input.read_fd, C.F_SETFL, voidptr(C.O_NONBLOCK)) == 0
	received := chan string{cap: 1}
	late := input
	assert run_attached(input.read_fd, false, fn [received, late] (mut conn unix.StreamConn) {
		time.sleep(50 * time.millisecond)
		late.write_string('late') or {}
		mut buffer := []u8{len: 64}
		count := read_some(mut conn, mut buffer) or { 0 }
		received <- buffer[..count].bytestr()
		end_output(mut conn)
	})! == ''
	text := <-received
	assert text == 'late'
}

// The thread is left behind, and the descriptors of its connection go to the
// next one.
fn test_input_that_comes_late_does_not_reach_the_next_connection() {
	mut input := os.pipe()!
	defer {
		input.close()
	}
	assert run_attached(input.read_fd, false, end_output)! == ''

	path := os.join_path(os.temp_dir(), 'drc${os.getpid()}-next.sock')
	mut listener := unix.listen_stream(path)!
	defer {
		listener.close() or {}
		os.rm(path) or {}
	}
	mut next := unix.connect_stream(path)!
	mut accepted := listener.accept()!
	input.write_string('late')!
	time.sleep(100 * time.millisecond)
	assert !os.fd_is_pending(next.sock.handle)
	assert !os.fd_is_pending(accepted.sock.handle)
	next.close()!
	accepted.close()!
}

fn test_a_result_that_is_not_known_is_not_a_success() {
	assert decode_exit_code('{"ExitCode":0,"Running":false}')! == 0
	assert decode_exit_code('{"ExitCode":42,"Running":false}')! == 42
	for body in ['{"ExitCode":0,"Running":true}', '{"ExitCode":null,"Running":false}',
		'{"ExitCode":256,"Running":false}', '{"ExitCode":-1,"Running":false}', '{}', ''] {
		if code := decode_exit_code(body) {
			assert false, '`${body}` gives ${code}'
		}
	}
}
