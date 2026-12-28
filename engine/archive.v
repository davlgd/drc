module engine

import archive.tar
import crypto.rand
import os
import strconv
import ustar

#include <sys/stat.h>

fn C.fchmod(descriptor i32, mode u32) i32

// executable_mode and file_mode are the permissions drc records on the way
// out. Only the executable bit is worth carrying: it is what makes a pushed
// script runnable.
//
// Nothing is restored on the way back, because `archive.tar` hands its reader
// the path and the size and nothing else — the header mode is not exposed. A
// file pulled out of a container therefore arrives with the default mode,
// where the Go implementation restores it.
const executable_mode = u32(0o755)
const file_mode = u32(0o644)

// copy_to uploads a local file or directory into remote_dir inside a
// container. It returns how many symlinks of the directory were skipped.
pub fn (c &Client) copy_to(container string, local_path string, remote_dir string) !int {
	archive, skipped := pack(local_path)!

	path := '/containers/${escape(container)}/archive?path=${escape(remote_dir)}'
	c.do(method: 'PUT', path: path, content_type: 'application/x-tar', body: archive) or {
		return within('uploading to ${container}', err)
	}
	return skipped
}

// pack archives a local file or directory, and counts the symlinks it skips.
fn pack(local_path string) !([]u8, int) {
	// Checked first: `os.exists` follows links, and a dangling one would be
	// reported as missing.
	if os.is_link(local_path) {
		// With a trailing slash, the path is the directory itself.
		hint := if os.is_dir(local_path) {
			' (to copy the directory it leads to, write ${local_path}/)'
		} else {
			''
		}
		return error('nothing to copy: ${local_path} is a symlink, and symlinks are skipped${hint}')
	}
	if !os.exists(local_path) {
		return error('${local_path} does not exist')
	}

	mut writer := ustar.new_writer()
	skipped := add_entry(mut writer, local_path, os.base(local_path.trim_right('/')))!
	return writer.bytes(), skipped
}

// copy_from downloads remote_path out of a container. When local_path is an
// existing directory, or ends with a slash, the content is extracted inside it;
// otherwise a single file is written to local_path itself.
pub fn (c &Client) copy_from(container string, remote_path string, local_path string) ! {
	path := '/containers/${escape(container)}/archive?path=${escape(remote_path)}'
	mut unpacker := new_unpacker(local_path)!
	defer {
		unpacker.extractor.abandon()
	}
	c.receive(Request{ path: path }, mut unpacker) or {
		// What stopped the copy may be on this side.
		if unpacker.extractor.failure != '' {
			return error(unpacker.extractor.failure)
		}
		failure := within('downloading from ${container}', err)
		return error_with_code('${failure.msg()}${unpacker.extractor.leftover()}', failure.code())
	}
	unpacker.finish()!
}

// max_extended_header bounds the headers that describe the entry that follows
// them. They hold a path and a few attributes.
const max_extended_header = 1024 * 1024

// max_size is the largest size that fits the field of a header.
const max_size = u64(0o77777777777)

const malformed_archive = error('the engine sent a malformed archive')

// Unpacker extracts an archive while it is being received, one tar block at a
// time, so its size is only limited by the disk.
struct Unpacker {
mut:
	extractor &Extractor
	untar     &tar.Untar
	block     []u8
	ended     bool

	// extension is the kind of the extended header being read, of which
	// `missing` bytes are still to come. `records` collects those of a pax
	// header, `size` and `path` are what it announced for the next entry.
	extension u8
	missing   u64
	records   []u8
	size      ?u64
	path      ?string
}

fn new_unpacker(destination string) !&Unpacker {
	// The reader is passed as a reference: an interface built from a value
	// receives a copy, and every write the extractor records — the current
	// target, the first failure — would be lost.
	extractor := &Extractor{
		destination:    destination
		into_directory: destination.ends_with('/') || os.is_dir(destination)
		mark:           rand.bytes(8)!.hex()
	}
	return &Unpacker{
		extractor: extractor
		untar:     tar.new_untar(extractor)
		block:     []u8{cap: ustar.block_size}
	}
}

fn (mut u Unpacker) write(data []u8) !int {
	mut start := 0
	for start < data.len && !u.ended {
		take := int_min(ustar.block_size - u.block.len, data.len - start)
		u.block << data[start..start + take]
		start += take
		if u.block.len == ustar.block_size {
			u.unpack()!
			u.block.clear()
		}
	}
	return data.len
}

fn (mut u Unpacker) unpack() ! {
	if u.missing > 0 {
		u.read_extension()!
		if u.extension in own_kinds {
			return
		}
	} else if u.extractor.remaining == 0 {
		u.check_header()!
		if u.block[ustar.typeflag_offset] in own_kinds {
			return
		}
	}

	result := u.untar.read_single_block(u.block)!
	if u.extractor.failure != '' {
		return error(u.extractor.failure)
	}
	u.ended = result == .end_archive
}

// Type flags of the headers whose content describes other entries.
const pax_header = u8(`x`)
const pax_global_header = u8(`g`)
const gnu_long_name = u8(`L`)
const gnu_long_link = u8(`K`)

// own_kinds are the headers that V's reader never sees, nor their content. Depending
// on its version, it reads them too or takes their content for the header of an entry.
const own_kinds = [pax_header, gnu_long_link]!

// check_header looks for what V's reader does not handle. It ignores a size
// that does not fit the field of the header, which is the case above 8 GB: it
// would create an empty file and take the content for headers. It also
// reserves whatever memory a long name asks for.
fn (mut u Unpacker) check_header() ! {
	field := u.block[ustar.size_offset..ustar.size_offset + ustar.size_width].clone()
	size := strconv.parse_uint(field.bytestr().trim(' \0'), 8, 64) or {
		// An empty field stands for 0, as in the blocks that end the archive.
		if field.any(it !in [` `, 0]) {
			// A size that needs more than octal digits sets the first bit.
			return if field[0] & 0x80 != 0 { u.too_large() } else { malformed_archive }
		}
		u64(0)
	}
	kind := u.block[ustar.typeflag_offset]
	if kind in [pax_header, pax_global_header, gnu_long_name, gnu_long_link] {
		if size > max_extended_header {
			return error('the archive holds an extended header of ${size} bytes')
		}
		u.extension = kind
		u.missing = size
		u.records.clear()
		return
	}
	if announced := u.size {
		if announced != size {
			return if announced > max_size { u.too_large() } else { malformed_archive }
		}
	}
	u.size = none
	u.extractor.path = u.path
	u.path = none
}

fn (u &Unpacker) too_large() IError {
	return error('${u.entry_name()} is too large: files over 8 GB are not supported')
}

// entry_name returns the name of the current entry, for error messages.
fn (u &Unpacker) entry_name() string {
	return u.path or { u.block[..ustar.name_width].bytestr().all_before('\0') }
}

fn (mut u Unpacker) read_extension() ! {
	take := if u.missing < u64(u.block.len) { int(u.missing) } else { u.block.len }
	u.missing -= u64(take)
	if u.extension != pax_header {
		return
	}
	u.records << u.block[..take]
	if u.missing == 0 {
		u.read_records()!
	}
}

// read_records looks for a size and a path in the pax header. A record is its
// own length in decimal, a space, `key=value` and a newline. The value may hold
// newlines too, so only the length tells where a record ends.
fn (mut u Unpacker) read_records() ! {
	mut start := 0
	for start < u.records.len {
		// Ten digits are more than the longest header takes.
		length := u.records[start..int_min(start + 10, u.records.len)].bytestr().all_before(' ')
		end := start + int(strconv.parse_uint(length, 10, 31) or { 0 })
		if end <= start + length.len + 1 || end > u.records.len || u.records[end - 1] != `\n` {
			return error('the archive holds a malformed pax header')
		}
		record := u.records[start + length.len + 1..end].bytestr()
		if record.starts_with('size=') {
			u.size = strconv.parse_uint(record.all_after('=').trim_right('\n'), 10, 64) or {
				return error('the archive holds a malformed pax header')
			}
		} else if record.starts_with('path=') {
			// The engine puts names that are long or not plain ASCII here, and
			// what is left of them in the header.
			path := record['path='.len..record.len - 1]
			if path == '' || path.contains('\0') {
				return error('the archive holds a malformed pax header')
			}
			u.path = path
		}
		start = end
	}
}

// finish checks that the archive was complete. An engine that fails halfway
// may still end its answer cleanly, and only the two closing blocks tell.
fn (mut u Unpacker) finish() ! {
	if !u.ended {
		return error('the engine sent a truncated archive${u.extractor.leftover()}')
	}
	if u.extractor.entries == 0 {
		return error('nothing to copy: links and special files are skipped')
	}
	u.extractor.settle()
	if u.extractor.failure != '' {
		return error(u.extractor.failure)
	}
}

// add_entry appends a path to the archive under name, recursing into
// directories. It returns how many symlinks it skipped.
fn add_entry(mut writer ustar.Writer, path string, name string) !int {
	// Only regular files and directories are carried. A symlink would need
	// its target recorded, and following one could walk out of the tree or
	// loop; neither is worth it for copying build inputs.
	if os.is_link(path) {
		return 1
	}
	// Tools such as make compare dates to know what changed since the last copy.
	mtime := os.file_last_mod_unix(path)
	if os.is_dir(path) {
		writer.add_dir(name, executable_mode, mtime: mtime)!
		mut skipped := 0
		for child in os.ls(path)! {
			skipped += add_entry(mut writer, os.join_path(path, child), '${name}/${child}')!
		}
		return skipped
	}

	mode := if os.is_executable(path) { executable_mode } else { file_mode }
	writer.add_file(name, mode, os.read_bytes(path)!, mtime: mtime)!
	return 0
}

// Extractor unpacks a tar stream to disk. The reader interface cannot
// propagate errors, so the first failure is recorded and reported afterwards.
struct Extractor {
	destination string
mut:
	// into_directory tells whether entries go below the destination or are the
	// destination itself. When nothing exists there yet, and the destination does
	// not end with a slash, it depends on whether a second entry follows the first.
	into_directory bool
	entries        int
	first          string

	// path is the name of the current entry when its header does not hold it.
	path ?string

	failure string
	// A file is written to `partial`, next to its target, and takes its place
	// once it is complete. An interrupted copy leaves the previous file alone.
	target  string
	partial string
	mark    string // tells the partial files of this copy from others
	// permissions are those the target had when last looked at, or -1 when there
	// was never anything there.
	permissions int = -1
	output      int = -1
	remaining   u64
	// unfinished is set while the current file lacks some of its content.
	unfinished bool
}

// admit counts an entry in, and settles where the archive goes.
fn (mut e Extractor) admit(name string) {
	e.entries++
	if e.entries == 1 {
		e.first = name
		return
	}
	if e.into_directory || e.failure != '' {
		return
	}

	// The first entry was taken for the destination itself. More of them need
	// a directory, where the first one goes under its own name.
	if e.target == '' {
		e.into_directory = true
		e.make_directory(e.first)
		return
	}
	if e.partial == '' || os.exists(e.destination) {
		// Without a partial file, the first entry is already in there.
		written := if e.partial == '' { ', and now holds ${e.first}' } else { '' }
		e.fail('the archive holds several files, but ${e.destination} is not a directory${written}')
		return
	}
	e.into_directory = true
	e.target = e.resolve(e.first)
	parent := os.dir(e.target)
	os.mkdir_all(parent) or {
		e.fail('creating ${parent}: ${err.msg()}')
		return
	}
	e.settle()
}

fn (mut e Extractor) make_directory(name string) {
	directory := e.resolve(name)
	if refusal := e.symlink_component(name) {
		e.fail(refusal)
		return
	}
	os.mkdir_all(directory) or { e.fail('creating ${directory}: ${err.msg()}') }
}

fn (mut e Extractor) dir_block(mut read tar.Read, _size u64) {
	name := e.path or { read.get_path() }
	e.admit(name)
	if e.failure == '' {
		e.make_directory(name)
	}
}

fn (mut e Extractor) file_block(mut read tar.Read, size u64) {
	name := e.path or { read.get_path() }
	e.admit(name)
	if e.failure != '' {
		return
	}
	if refusal := e.symlink_component(name) {
		e.fail(refusal)
		return
	}
	e.target = e.resolve(name)
	parent := os.dir(e.target)
	os.mkdir_all(parent) or {
		e.fail('creating ${parent}: ${err.msg()}')
		return
	}
	e.open() or {
		e.fail('writing ${e.target}: ${err.msg()}')
		return
	}
	e.remaining = size
	if size == 0 {
		e.complete()
	}
}

// open prepares the file that receives the content of the target.
fn (mut e Extractor) open() ! {
	if e.is_written_in_place() || !e.open_partial()! {
		e.output = open_descriptor(e.target, C.O_CREAT | C.O_TRUNC, 0o666)!
	}
	e.unfinished = true
}

// open_partial creates a partial file that can take the place of the target. It
// reports false when that would change who owns the target.
fn (mut e Extractor) open_partial() !bool {
	// Not `os.join_path`, which turns a backslash into a slash.
	partial := os.dir(e.target) + '/.drc-${e.mark}.partial'
	e.permissions = -1
	previous := os.stat(e.target) or {
		e.output = create_new(partial, 0o666)!
		e.partial = partial
		return true
	}

	// Closed to others while the content is received, since the target may
	// become private meanwhile. `seal` gives it the permissions of the target
	// just before closing it, as that takes an open descriptor.
	e.output = create_new(partial, 0o600)!
	e.partial = partial
	created := os.stat(partial)!
	if created.uid == previous.uid && created.gid == previous.gid {
		e.permissions = int(previous.mode & 0o777)
		return true
	}
	e.abandon()
	return false
}

fn open_descriptor(path string, flags int, mode int) !int {
	descriptor := C.open(&char(path.str), C.O_WRONLY | C.O_CLOEXEC | flags, mode)
	if descriptor < 0 {
		return error(os.posix_get_error_msg(C.errno))
	}
	return descriptor
}

// create_new creates a file, and fails if there is already something at this
// path. In a shared directory, it could be a symlink that leads elsewhere.
fn create_new(path string, mode int) !int {
	return open_descriptor(path, C.O_CREAT | C.O_EXCL, mode) or {
		return error('creating ${path}: ${err.msg()}')
	}
}

// is_written_in_place tells whether the target must not be replaced. A device
// or a pipe takes the content itself, so does what the destination links to, and
// a file with several names has to stay the same under all of them. A file may
// also be writable in a directory that is not. The other way round, replacing a
// read-only file would work, where opening it is refused.
fn (e &Extractor) is_written_in_place() bool {
	return e.has_to_stay() || (os.exists(e.target) && !os.is_writable(os.dir(e.target)))
}

// has_to_stay tells whether what is at the target now must not be replaced,
// whatever its directory allows.
fn (e &Extractor) has_to_stay() bool {
	if os.is_link(e.target) {
		return true
	}
	// Not `os.is_file`, which is true for anything but a directory.
	current := os.stat(e.target) or { return false }
	return current.get_filetype() != .regular || current.nlink > 1 || !os.is_writable(e.target)
}

fn (mut e Extractor) data_block(mut _read tar.Read, data []u8, _pending int) {
	if e.failure != '' || e.remaining == 0 {
		return
	}

	// The last block of a file is padded to 512 bytes; only the bytes the
	// header announced belong to the file.
	take := if u64(data.len) > e.remaining { int(e.remaining) } else { data.len }
	write_all(e.output, data[..take]) or {
		e.fail('writing ${e.target}: ${err.msg()}${e.leftover()}')
		return
	}
	e.remaining -= u64(take)
	if e.remaining == 0 {
		e.complete()
	}
}

fn write_all(descriptor int, data []u8) ! {
	mut start := 0
	for start < data.len {
		written := int(C.write(descriptor, unsafe { &data[start] }, data.len - start))
		if written < 0 {
			if C.errno == C.EINTR {
				continue
			}
			return error(os.posix_get_error_msg(C.errno))
		}
		start += written
	}
}

// close_output reports what a write could not: some filesystems only send the
// content, and learn that the disk is full, at this point.
fn close_output(descriptor int) ! {
	if C.close(descriptor) != 0 {
		return error(os.posix_get_error_msg(C.errno))
	}
}

// complete ends a file. One that is the destination itself still has to wait,
// since another entry would turn the destination into a directory.
fn (mut e Extractor) complete() {
	if e.partial == '' {
		e.close() or { return }
	}
	e.unfinished = false
	if e.into_directory {
		e.settle()
	}
}

fn (mut e Extractor) close() ! {
	output := e.output
	e.output = -1
	close_output(output) or {
		e.fail('writing ${e.target}: ${err.msg()}${e.leftover()}')
		return err
	}
}

// settle puts a complete file in its place.
fn (mut e Extractor) settle() {
	if e.partial == '' {
		return
	}
	e.seal() or {
		e.fail('${e.target} was not replaced: ${err.msg()}')
		return
	}
	e.replace()
}

// seal gives the partial file its permissions, and closes it.
fn (mut e Extractor) seal() ! {
	e.look_at_target()!
	// Through the descriptor: in a shared directory, the path could lead to
	// another file by now.
	if e.permissions >= 0 && C.fchmod(e.output, u32(e.permissions)) != 0 {
		return error(os.posix_get_error_msg(C.errno))
	}
	e.close()!
}

// replace renames the partial file over the target. Closing it may have taken
// long enough for the target to change again.
fn (mut e Extractor) replace() {
	given := e.permissions
	e.look_at_target() or {
		e.fail('${e.target} was not replaced: ${err.msg()}')
		return
	}
	if e.permissions != given {
		e.fail('${e.target} was not replaced: ${target_changed.msg()}')
		return
	}
	os.rename(e.partial, e.target) or { e.overwrite(err.msg()) }
	if e.failure == '' {
		e.partial = ''
	}
}

const target_changed = error('it changed during the copy')

// look_at_target records the permissions of the target, since the user may have
// changed them while its content was being received. It fails when the target
// can no longer be replaced.
fn (mut e Extractor) look_at_target() ! {
	if e.has_to_stay() {
		return target_changed
	}
	// The permissions of a target that is gone are still those to give.
	current := os.stat(e.target) or { return }
	created := os.stat(e.partial)!
	if created.uid != current.uid || created.gid != current.gid {
		return target_changed
	}
	e.permissions = int(current.mode & 0o777)
}

// overwrite copies the partial file into a target that can be written and
// refuses to be replaced, for the given reason. One that is mounted in a
// container does.
fn (mut e Extractor) overwrite(reason string) {
	// Nothing is truncated unless there is something to write instead.
	mut source := os.open(e.partial) or {
		e.fail('replacing ${e.target}: ${reason}')
		return
	}
	defer {
		source.close()
	}
	output := open_descriptor(e.target, C.O_TRUNC, 0) or {
		e.fail('replacing ${e.target}: ${reason}; writing it: ${err.msg()}')
		return
	}
	fill_from(output, mut source, os.file_size(e.partial)) or {
		e.fail('writing ${e.target}: ${err.msg()}; it is incomplete, but ${e.partial} is not')
		// The only complete copy has to stay.
		e.partial = ''
		return
	}
	os.rm(e.partial) or {
		e.fail('${e.target} is complete, but ${e.partial} cannot be removed: ${err.msg()}')
	}
}

// fill_from writes the content of a file to a descriptor, and closes it.
fn fill_from(output int, mut source os.File, size u64) ! {
	copy_all(output, mut source, size) or {
		os.fd_close(output)
		return err
	}
	close_output(output)!
}

fn copy_all(output int, mut source os.File, size u64) ! {
	mut buffer := []u8{len: buffer_size}
	mut missing := size
	for missing > 0 {
		count := source.read(mut buffer)!
		write_all(output, buffer[..count])!
		missing -= u64(count)
	}
}

// abandon drops the file that an interrupted copy leaves unfinished.
fn (mut e Extractor) abandon() {
	if e.output >= 0 {
		os.fd_close(e.output)
		e.output = -1
	}
	if e.partial != '' {
		// The copy has already failed for a reason that matters more, and what
		// stays there cannot be taken for the target.
		os.rm(e.partial) or {}
		e.partial = ''
	}
}

// leftover completes the error that interrupts a file written in place, which
// cannot be dropped.
fn (e &Extractor) leftover() string {
	return if e.unfinished && e.partial == '' { '; ${e.target} is incomplete' } else { '' }
}

// other_block covers the entry kinds drc does not create: links, devices and
// pipes. They are skipped rather than reported, unless there is nothing else: an
// archive holding them is still usable for what was asked.
fn (mut e Extractor) other_block(mut _read tar.Read, _details string) {}

// resolve maps an archive entry to a local path that always stays under the
// destination. Archives come from the remote host and cannot be trusted.
//
// Leading slashes and `..` segments are dropped rather than refused, which is
// what tar readers conventionally do: `../outside` and `/etc/passwd` alike
// land inside the destination. A name like `notes..txt` is untouched, since
// only a whole `..` segment can climb out.
fn (e &Extractor) resolve(name string) string {
	if !e.into_directory {
		return e.destination
	}
	return os.join_path(e.destination, safe_segments(name).join('/'))
}

// safe_segments splits an entry name, without the segments that would leave
// the destination or stay in place.
//
// A backslash separates too: `os.join_path` turns it into a slash, so `..\up`
// left as a single segment would climb out.
fn safe_segments(name string) []string {
	return name.replace('\\', '/').split('/').filter(it != '' && it != '.' && it != '..')
}

// symlink_component returns a refusal when an element of an entry name is
// already a symlink below the destination.
//
// Cleaning a name keeps it lexically inside the destination, which is not the
// same as staying inside it on disk: an existing `dest/link -> /elsewhere`
// would let the entry `link/payload` be written outside. Archives come from
// the remote host, and so does whatever created those links.
//
// The name is walked rather than the resolved path, which is normalised and
// may no longer start with the destination as it was typed.
fn (e &Extractor) symlink_component(name string) ?string {
	if !e.into_directory {
		return none
	}

	mut current := e.destination
	for segment in safe_segments(name) {
		current = os.join_path(current, segment)
		// Checked first: `os.exists` follows links, so a dangling one looks
		// like a path that is free to create.
		if os.is_link(current) {
			return 'refusing to write through the symlink ${current}'
		}
		if !os.exists(current) {
			return none // does not exist yet, so nothing can be followed
		}
	}
	return none
}

fn (mut e Extractor) fail(message string) {
	if e.failure == '' {
		e.failure = message
	}
}
