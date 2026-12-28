module engine

import json2
import net
import net.unix
import os
import time

// Frames of the multiplexed stream the engine returns when no TTY is
// attached: one byte naming the stream, three reserved bytes, then a
// big-endian payload length.
const frame_header_size = 8
const stream_stdout = u8(1)
const stream_stderr = u8(2)

// max_frame_size bounds what a single frame may claim. The engine sends far
// smaller ones; the cap is there so a corrupt or hostile length cannot make
// the client reserve arbitrary memory.
const max_frame_size = 16 * 1024 * 1024

// ExecOptions describes a single command to run inside a container.
//
// `cmd` is passed to the engine as an argument vector, so no shell ever sees
// it and nothing needs escaping.
pub struct ExecOptions {
pub:
	cmd []string
	// stdin is the descriptor forwarded to the command when present.
	stdin ?int
}

pub struct ExecRequest {
	cmd           []string @[json: 'Cmd']
	attach_stdin  bool     @[json: 'AttachStdin']
	attach_stdout bool     @[json: 'AttachStdout']
	attach_stderr bool     @[json: 'AttachStderr']
	tty           bool     @[json: 'Tty']
}

pub struct ExecCreated {
	id string @[json: 'Id']
}

pub struct ExecInspect {
	exit_code ?int @[json: 'ExitCode']
	running   bool @[json: 'Running']
}

// exec runs a command in a container and returns its exit code. A non-zero
// exit code is reported as a value, not an error: only the plumbing failing
// counts as one.
pub fn (c &Client) exec(container string, options ExecOptions) !int {
	// Found out before the command runs. Afterwards, whether the command or the
	// failed read ends first would decide what is reported.
	if stdin := options.stdin {
		if is_directory(stdin) {
			return error('reading standard input: ${os.posix_get_error_msg(C.EISDIR)}')
		}
	}
	id := c.create_exec(container, options)!
	c.stream_exec(id, options)!
	return c.exec_exit_code(id)!
}

fn is_directory(descriptor int) bool {
	mut info := C.stat{}
	return C.fstat(descriptor, &info) == 0 && u32(info.st_mode) & u32(C.S_IFMT) == u32(C.S_IFDIR)
}

fn (c &Client) create_exec(container string, options ExecOptions) !string {
	body := json2.encode(ExecRequest{
		cmd:           options.cmd
		attach_stdin:  options.stdin != none
		attach_stdout: true
		attach_stderr: true
		tty:           false
	},
		escape_unicode: true
	)

	response := c.do(
		method:       'POST'
		path:         '/containers/${escape(container)}/exec'
		content_type: 'application/json'
		body:         body.bytes()
	) or {
		return within('preparing command in ${container}', err)
	}
	return json2.decode[ExecCreated](response.body.bytestr())!.id
}

// stream_exec starts the command and pumps its streams. The engine upgrades
// the connection to a raw byte stream, so this happens on a bare socket
// rather than through the request helper.
fn (c &Client) stream_exec(id string, options ExecOptions) ! {
	mut conn := c.dial()!
	defer {
		conn.close() or {}
	}

	send(mut conn,
		method:       'POST'
		path:         '/exec/${escape(id)}/start'
		content_type: 'application/json'
		body:         '{"Detach":false,"Tty":false}'.bytes()
		upgrade:      true
	)!

	mut reader := new_reader(mut conn)
	status, _ := reader.read_head()!
	if status != 101 && status != 200 {
		return error_with_code('engine refused to attach: HTTP ${status}', status)
	}

	// Input is forwarded on its own thread, so output is drained while it is
	// being written. Writing everything first deadlocks as soon as a command
	// echoes more than the socket buffers hold.
	//
	// The thread is not waited for. The input may stay open long after the
	// command has finished, and nothing interrupts a read in progress. So it
	// gets a descriptor of its own: the one closed above goes to the next
	// request, and the thread must not write into somebody else's connection.
	failure := chan string{cap: 1}
	if stdin := options.stdin {
		mut input := *conn
		input.sock.handle = os.fd_dup(conn.sock.handle)
		if input.sock.handle == -1 {
			return error('preparing the input: ${os.posix_get_error_msg(C.errno)}')
		}
		spawn forward_stdin(input, stdin, failure)
	}
	demultiplex(mut reader)!

	// The command took what it received for the whole input.
	select {
		message := <-failure {
			return error('reading standard input: ${message}')
		}
		else {
		}
	}
}

// forward_stdin sends the caller's input, then half-closes the connection so
// the command sees end of file.
//
// The descriptor is read directly: a buffered read would hold a line back
// until the buffer is full.
//
// Write errors are silent on purpose: a command that exits without reading its
// input is perfectly normal. A read error goes to `failure` before the command
// sees the end of its input, or a truncated one would pass for complete.
fn forward_stdin(input unix.StreamConn, stdin int, failure chan string) {
	mut conn := input
	for {
		data, count := os.fd_read(stdin, buffer_size)
		if count < 0 {
			code := C.errno
			// Another process sharing the input may have made it non-blocking.
			if code == C.EAGAIN {
				time.sleep(10 * time.millisecond)
				continue
			}
			failure <- os.posix_get_error_msg(code)
			break
		}
		if count == 0 {
			break
		}
		conn.write_string(data) or { break }
	}
	net.shutdown(conn.sock.handle, how: .write)
	// Not `conn.close()`, which would end the output too.
	os.fd_close(conn.sock.handle)
}

// demultiplex splits the framed stream back into stdout and stderr.
fn demultiplex(mut reader Reader) ! {
	mut out := os.stdout()
	mut errors := os.stderr()
	defer {
		out.flush()
		errors.flush()
	}

	for {
		// Only a clean end between two frames means the command closed its
		// streams. A header cut in half is a truncated stream, and saying
		// `done` there would report a partial result as a complete one.
		if !reader.at_frame_boundary()! {
			return
		}
		header := reader.read_exact(frame_header_size)!

		// Compared before any conversion: an int would go negative on the
		// top half of the u32 range and slip past the limit.
		size := u32(header[4]) << 24 | u32(header[5]) << 16 | u32(header[6]) << 8 | u32(header[7])
		if size > u32(max_frame_size) {
			return error('frame of ${size} bytes exceeds the ${max_frame_size} byte limit')
		}
		if size == 0 {
			continue
		}

		payload := reader.read_exact(int(size))!
		match header[0] {
			stream_stdout { out.write(payload)! }
			stream_stderr { errors.write(payload)! }
			else {
				return error('unknown stream ${header[0]}')
			}
		}
	}
}

fn (c &Client) exec_exit_code(id string) !int {
	response := c.do(path: '/exec/${escape(id)}/json') or {
		return error('reading exit code: ${err.msg()}')
	}
	return decode_exit_code(response.body.bytestr())
}

fn decode_exit_code(body string) !int {
	inspected := json2.decode[ExecInspect](body)!
	// The engine reports 0 for a command that has not finished. Returning it
	// would turn a lost stream into a false success.
	if inspected.running {
		return error('the command is still running: its output stream ended early')
	}
	code := inspected.exit_code or {
		return error('the engine did not give the exit code of the command')
	}
	// A process only has 8 bits for it: 256 would pass for a success.
	if code < 0 || code > 255 {
		return error('the engine gave an impossible exit code: ${code}')
	}
	return code
}
