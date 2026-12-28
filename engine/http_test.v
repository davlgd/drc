module engine

import io
import net
import net.unix
import os
import time

// answer_once accepts one connection, sends a canned answer and closes.
fn answer_once(mut listener unix.StreamListener, answer string) {
	mut conn := listener.accept() or { return }
	mut buffer := []u8{len: buffer_size}
	conn.read(mut buffer) or {}
	conn.write_string(answer) or {}
	conn.close() or {}
}

fn request_answered_with(answer string) !Response {
	path := os.join_path(os.temp_dir(), 'drc${os.getpid()}.sock')
	mut listener := unix.listen_stream(path)!
	defer {
		listener.close() or {}
		os.rm(path) or {}
	}
	server := spawn answer_once(mut listener, answer)
	client := new(path)
	response := client.do(path: '/_ping') or {
		server.wait()
		return err
	}
	server.wait()
	return response
}

// The engine answers `start` and `rm` with a 204, or a 304 when there was
// nothing to do. Neither has a body, so the connection may stay open.
fn test_an_answer_without_a_body_does_not_wait_for_the_connection_to_close() {
	for status in [204, 304] {
		path := os.join_path(os.temp_dir(), 'drc${os.getpid()}.sock')
		mut listener := unix.listen_stream(path)!
		answered := chan int{cap: 1}
		client := spawn fn (path string, answered chan int) {
			response := new(path).do(path: '/_ping') or { return }
			answered <- response.status
		}(path, answered)
		mut conn := listener.accept()!
		mut buffer := []u8{len: buffer_size}
		conn.read(mut buffer)!
		// A length describes the body a 304 leaves out, and must not be waited for.
		conn.write_string('HTTP/1.1 ${status} Whatever\r\nContent-Length: 10\r\n\r\n')!

		mut received := 0
		select {
			received = <-answered {
			}
			5 * time.second {
			}
		}
		conn.close()!
		client.wait()
		listener.close()!
		os.rm(path) or {}
		assert received == status
	}
}

fn test_a_closed_connection_ends_an_answer_without_a_length() {
	text := request_answered_with('HTTP/1.1 200 OK\r\n\r\nOK')!
	assert text.body.bytestr() == 'OK'
}

fn test_a_closed_connection_does_not_complete_a_truncated_answer() {
	request_answered_with('HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nOK') or {
		assert err.msg() == 'the engine sent 2 of 10 expected bytes'
		return
	}
	assert false, 'a truncated answer was accepted'
}

fn test_a_failed_read_does_not_end_an_answer_without_a_length() {
	path := os.join_path(os.temp_dir(), 'drc${os.getpid()}.sock')
	mut listener := unix.listen_stream(path)!
	defer {
		listener.close() or {}
		os.rm(path) or {}
	}
	mut conn := new(path).dial()!
	mut reader := new_reader(mut conn)
	// Reading a closed descriptor fails, which is not the peer closing.
	conn.close()!
	mut body := &Body{}
	reader.read_body({}, mut body) or { return }
	assert false, 'a failed read was taken for the end of the answer'
}

fn test_a_reset_does_not_end_an_answer_without_a_length() {
	path := os.join_path(os.temp_dir(), 'drc${os.getpid()}.sock')
	mut listener := unix.listen_stream(path)!
	defer {
		listener.close() or {}
		os.rm(path) or {}
	}
	mut conn := new(path).dial()!
	defer {
		conn.close() or {}
	}
	mut peer := listener.accept()!
	conn.write_string('unread')!
	peer.write_string('part of an answer')!
	peer.close()!
	mut reader := new_reader(mut conn)
	mut failure := ''
	mut body := &Body{}
	reader.read_body(map[string]string{}, mut body) or { failure = err.msg() }
	// macOS does not tell the client that something was left unread.
	$if linux {
		assert failure.starts_with('reading from the engine: '), failure
	} $else {
		assert failure == ''
	}
}

fn test_a_silent_engine_is_waited_for() {
	path := os.join_path(os.temp_dir(), 'drc${os.getpid()}.sock')
	mut listener := unix.listen_stream(path)!
	defer {
		listener.close() or {}
		os.rm(path) or {}
	}
	mut conn := new(path).dial()!
	defer {
		conn.close() or {}
	}
	// Only the latest V applies these to reads.
	assert conn.read_timeout() == net.infinite_timeout
	assert conn.write_timeout() == net.infinite_timeout

	mut peer := listener.accept()!
	speaker := spawn fn (mut peer unix.StreamConn) {
		time.sleep((longest_sleep + 200) * time.millisecond)
		peer.write_string('late') or {}
		peer.close() or {}
	}(mut peer)
	// A read would wait too, and hide a wait that ends too early.
	wait_for_data(conn.sock.handle)
	assert has_data(conn.sock.handle, 0)
	mut reader := new_reader(mut conn)
	answer := reader.read_exact(4)!
	speaker.wait()
	assert answer.bytestr() == 'late'
}

fn test_only_a_clean_close_is_an_end_of_stream() {
	assert is_end_of_stream(io.Eof{})
	assert is_end_of_stream(error('none'))
	assert !is_end_of_stream(error('connection reset'))
	assert !is_end_of_stream(error(''))
}

fn test_a_failed_read_between_two_frames_is_not_the_end_of_the_output() {
	path := os.join_path(os.temp_dir(), 'drc${os.getpid()}.sock')
	mut listener := unix.listen_stream(path)!
	defer {
		listener.close() or {}
		os.rm(path) or {}
	}
	mut conn := new(path).dial()!
	mut reader := new_reader(mut conn)
	conn.close()!
	reader.at_frame_boundary() or { return }
	assert false, 'a failed read was taken for the end of the output'
}

fn test_an_answer_held_in_memory_is_bounded() {
	mut body := &Body{
		content: []u8{len: max_payload - 1}
	}
	body.write([u8(0)])!
	body.write([u8(0)]) or { return }
	assert false, 'the limit was not applied'
}

fn test_a_large_body_refused_early_keeps_the_reason() {
	for answer, expected in {
		'HTTP/1.1 404 Not Found\r\nContent-Length: 21\r\n\r\n{"message":"No path"}': 'engine: No path'
		'HTTP/1.1 404 Not Found\r\nContent-Length: 99\r\n\r\n{"mess':                'sending the request body: '
		'HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n':                              'sending the request body: '
		'':                                                                          'sending the request body: '
	} {
		path := os.join_path(os.temp_dir(), 'drc${os.getpid()}.sock')
		mut listener := unix.listen_stream(path)!
		// It reads the start of the request only, then closes the connection.
		server := spawn answer_once(mut listener, answer)
		mut message := ''
		new(path).do(method: 'PUT', path: '/_ping', body: []u8{len: 20_000_000}) or {
			message = err.msg()
			assert is_not_found(err) == expected.starts_with('engine')
		}
		server.wait()
		listener.close() or {}
		os.rm(path) or {}
		assert message.starts_with(expected), message
	}
}
