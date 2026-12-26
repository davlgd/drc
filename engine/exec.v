module engine

import json2
import net
import net.unix
import os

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
	// stdin is forwarded to the command when present.
	stdin ?&os.File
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
	exit_code int  @[json: 'ExitCode']
	running   bool @[json: 'Running']
}

// exec runs a command in a container and returns its exit code. A non-zero
// exit code is reported as a value, not an error: only the plumbing failing
// counts as one.
pub fn (c &Client) exec(container string, options ExecOptions) !int {
	id := c.create_exec(container, options)!
	c.stream_exec(id, options)!
	return c.exec_exit_code(id)!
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
		return error('preparing command in ${container}: ${err.msg()}')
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

	// A command may stay silent for hours; the read timeout that guards the
	// short API calls would otherwise cut its stream and pass for an end.
	conn.set_read_timeout(net.infinite_timeout)

	mut reader := new_reader(mut conn)
	status, _ := reader.read_head()!
	if status != 101 && status != 200 {
		return error('engine refused to attach: HTTP ${status}')
	}

	// Input is forwarded on its own thread, so output is drained while it is
	// being written. Writing everything first deadlocks as soon as a command
	// echoes more than the socket buffers hold.
	//
	// The thread is joined before this function returns, because the `defer`
	// above closes the connection and the next request would reopen a socket
	// on the same descriptor number: a surviving thread would then write into
	// somebody else's connection.
	mut pumps := []thread{}
	if mut stdin := options.stdin {
		pumps << spawn forward_stdin(mut conn, stdin)
	}
	demultiplex(mut reader)!
	for pump in pumps {
		pump.wait()
	}
}

// forward_stdin sends the caller's input, then half-closes the connection so
// the command sees end of file.
//
// Errors are silent on purpose: a command that exits without reading its
// input is perfectly normal.
fn forward_stdin(mut conn unix.StreamConn, stdin &os.File) {
	mut input := unsafe { stdin }
	mut buffer := []u8{len: buffer_size}
	for {
		count := input.read(mut buffer) or { break }
		if count <= 0 {
			break
		}
		conn.write(buffer[..count]) or { break }
	}
	net.shutdown(conn.sock.handle, how: .write)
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
	inspected := json2.decode[ExecInspect](response.body.bytestr())!
	// The engine reports 0 for a command that has not finished. Returning it
	// would turn a lost stream into a false success.
	if inspected.running {
		return error('the command is still running: its output stream ended early')
	}
	return inspected.exit_code
}
