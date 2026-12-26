// Module engine is a small client for the HTTP API a rootless Podman socket
// exposes. The API is Docker-compatible, but drc targets Podman only: the
// socket path and `enter` are Podman-specific.
//
// The connection is a Unix socket, forwarded from the remote host. Its file
// permissions are what keeps the engine out of reach of other processes.
//
// It covers only what drc needs — images, containers, exec and archives —
// which is why it speaks HTTP directly rather than pulling in a full SDK.
module engine

import io
import net
import net.unix
import strconv

#include <poll.h>

struct C.pollfd {
mut:
	fd      i32
	events  i16
	revents i16
}

fn C.poll(fds &C.pollfd, count uint, timeout i32) i32

// api_version is the oldest API revision exposing everything drc uses.
// Asking for it explicitly keeps the client working against newer engines.
const api_version = 'v1.41'

// buffer_size is the socket read granularity.
const buffer_size = 32 * 1024

// max_payload bounds anything the engine says it is about to send. Nothing
// drc asks for comes close; the cap is there so a corrupt length cannot
// make the client reserve arbitrary memory — or, in V, panic outright on a
// negative capacity.
const max_payload = 64 * 1024 * 1024

// longest_sleep bounds a single wait for the engine, in milliseconds, not the
// time it may stay silent: another wait follows.
//
// macOS sometimes leaves a blocked read asleep when the other side half-closes
// the socket, as ssh does at the end of the output. The next wait sees it.
const longest_sleep = 1000

// Response is a complete HTTP answer, body included.
pub struct Response {
pub:
	status int
	body   []u8
}

// Reader buffers a socket so headers can be read line by line and the body
// byte-exactly, without ever reading past what a request owns.
struct Reader {
mut:
	conn    &unix.StreamConn
	buffer  []u8
	start   int
	end     int
	drained bool
}

fn new_reader(mut conn unix.StreamConn) Reader {
	return Reader{
		conn:   unsafe { conn }
		buffer: []u8{len: buffer_size}
	}
}

// is_end_of_stream reports whether a read failed because the peer closed
// cleanly. V 0.5.3 says so with the message `none`, later versions with
// `io.Eof`.
fn is_end_of_stream(err IError) bool {
	return err is io.Eof || err.msg() == 'none'
}

// fill tops the buffer up, reporting false once the peer has closed.
fn (mut r Reader) fill() !bool {
	if r.start < r.end {
		return true
	}
	if r.drained {
		return false
	}

	wait_for_data(r.conn.sock.handle)
	count := r.conn.read(mut r.buffer) or {
		r.drained = true
		// Treating a real failure as an end of stream would present a
		// truncated answer as a complete one.
		if !is_end_of_stream(err) {
			return error_with_code('reading from the engine: ${err.msg()}', err.code())
		}
		return false
	}
	if count <= 0 {
		r.drained = true
		return false
	}

	r.start = 0
	r.end = count
	return true
}

// wait_for_data blocks until a socket has something to read.
fn wait_for_data(handle int) {
	for !has_data(handle, longest_sleep) {
	}
}

// has_data tells whether a socket has something to read, be it the end of the
// stream or an error, and waits for it at most `timeout` milliseconds.
fn has_data(handle int, timeout int) bool {
	mut watched := C.pollfd{
		fd:     i32(handle)
		events: i16(C.POLLIN)
	}
	ready := C.poll(&watched, 1, timeout)
	return ready > 0 || (ready < 0 && C.errno != C.EINTR)
}

// read_line returns the next line without its trailing CRLF.
fn (mut r Reader) read_line() !string {
	mut line := []u8{}
	for {
		if !r.fill()! {
			return error('the engine closed the connection mid-header')
		}
		byte_read := r.buffer[r.start]
		r.start++
		if byte_read == `\n` {
			break
		}
		line << byte_read
	}
	return line.bytestr().trim_right('\r')
}

// read_exact returns exactly count bytes.
fn (mut r Reader) read_exact(count int) ![]u8 {
	// A negative or oversized count is a panic in V, not an error, so it is
	// refused here rather than at every call site.
	if count < 0 || count > max_payload {
		return error('the engine announced a payload of ${count} bytes')
	}
	mut out := []u8{cap: count}
	for out.len < count {
		if !r.fill()! {
			return error('the engine sent ${out.len} of ${count} expected bytes')
		}
		take := int_min(count - out.len, r.end - r.start)
		out << r.buffer[r.start..r.start + take]
		r.start += take
	}
	return out
}

// at_frame_boundary reports whether more bytes are coming. It is the only
// place a clean end of stream is allowed: everywhere else, running out of
// bytes means the stream was truncated.
//
// Linux reports a reset instead when the engine closes the connection with
// input left unread, as it does when a command ends without taking all of it.
// The exit code, asked for next, tells whether the command really finished.
fn (mut r Reader) at_frame_boundary() !bool {
	return r.fill() or {
		if err.code() == C.ECONNRESET {
			return false
		}
		return err
	}
}

// read_to_end returns everything up to the close of the connection.
fn (mut r Reader) read_to_end() ![]u8 {
	mut out := []u8{}
	for r.fill()! {
		out << r.buffer[r.start..r.end]
		r.start = r.end
	}
	return out
}

// Client issues requests to a container engine reachable through a Unix
// socket.
pub struct Client {
pub:
	socket string
}

// new returns a client for the engine listening on the given socket path.
pub fn new(socket string) Client {
	return Client{
		socket: socket
	}
}

// dial opens a connection to the engine.
fn (c &Client) dial() !&unix.StreamConn {
	mut conn := unix.connect_stream(c.socket) or {
		return error('contacting the engine on ${c.socket}: ${err.msg()}')
	}
	// Silence is not a failure: a command may say nothing for hours, and a
	// slow pull, copy or removal may still complete. V would otherwise apply a
	// default limit, which its 0.5.3 release ignored.
	conn.set_read_timeout(net.infinite_timeout)
	conn.set_write_timeout(net.infinite_timeout)
	return conn
}

// url builds the path of an API endpoint. Endpoints starting with an
// underscore exist outside the versioned namespace.
fn url(path string) string {
	if path.starts_with('/_') {
		return path
	}
	return '/${api_version}${path}'
}

// Request is one call to the API.
@[params]
struct Request {
	method       string = 'GET'
	path         string
	content_type string
	body         []u8
	// upgrade asks the engine to hand the raw connection over, which is how
	// exec streams are attached.
	upgrade bool
}

// send writes a request onto an open connection.
fn send(mut conn unix.StreamConn, request Request) ! {
	mut head := '${request.method} ${url(request.path)} HTTP/1.1\r\nHost: engine\r\n'
	if request.content_type != '' {
		head += 'Content-Type: ${request.content_type}\r\n'
	}
	head += 'Content-Length: ${request.body.len}\r\n'
	head += if request.upgrade {
		'Connection: Upgrade\r\nUpgrade: tcp\r\n\r\n'
	} else {
		'Connection: close\r\n\r\n'
	}

	conn.write_string(head) or { return error('sending the request: ${err.msg()}') }
	if request.body.len > 0 {
		conn.write(request.body) or { return error('sending the request body: ${err.msg()}') }
	}
}

// read_head consumes the status line and headers.
fn (mut r Reader) read_head() !(int, map[string]string) {
	status_line := r.read_line()!
	parts := status_line.split(' ')
	if parts.len < 2 {
		return error('unexpected answer from the engine: ${status_line}')
	}

	mut headers := map[string]string{}
	for {
		line := r.read_line()!
		if line == '' {
			break
		}
		colon := line.index(':') or { continue }
		headers[line[..colon].to_lower()] = line[colon + 1..].trim_space()
	}
	return parts[1].int(), headers
}

// read_body decodes the body according to the framing the headers announce.
fn (mut r Reader) read_body(headers map[string]string) ![]u8 {
	if headers['transfer-encoding'].to_lower().contains('chunked') {
		return r.read_chunked()
	}
	if length := headers['content-length'] {
		announced := strconv.parse_uint(length.trim_space(), 10, 64) or {
			return error('unreadable Content-Length from the engine: ${length}')
		}
		if announced > u64(max_payload) {
			return error('the engine announced ${announced} bytes, over the ${max_payload} byte limit')
		}
		return r.read_exact(int(announced))
	}
	return r.read_to_end()
}

fn (mut r Reader) read_chunked() ![]u8 {
	mut out := []u8{}
	for {
		size := r.read_line()!.all_before(';').trim_space()
		announced := strconv.parse_uint(size, 16, 64) or {
			return error('malformed chunk size from the engine: ${size}')
		}
		if announced == 0 {
			break
		}
		if announced > u64(max_payload) || u64(out.len) + announced > u64(max_payload) {
			return error('chunked body over the ${max_payload} byte limit')
		}
		out << r.read_exact(int(announced))!
		r.read_line()! // the CRLF closing the chunk
	}
	return out
}

// do performs one complete request and returns the answer, turning error
// statuses into V errors so callers never inspect status codes themselves.
fn (c &Client) do(request Request) !Response {
	mut conn := c.dial()!
	defer {
		conn.close() or {}
	}

	send(mut conn, request)!
	mut reader := new_reader(mut conn)
	status, headers := reader.read_head()!
	// These two never carry a body, whatever the headers say (RFC 9112, 6.3).
	// Reading one would wait for the engine to close the connection.
	payload := if status in [204, 304] { []u8{} } else { reader.read_body(headers)! }

	if status >= 400 {
		return api_error(status, payload)
	}
	return Response{
		status: status
		body:   payload
	}
}

// int_min is spelled out rather than imported: pulling in `math` for a
// two-line comparison would be the only dependency of this module.
fn int_min(a int, b int) int {
	return if a < b { a } else { b }
}
