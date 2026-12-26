module engine

import archive.tar
import os
import ustar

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
// container.
pub fn (c &Client) copy_to(container string, local_path string, remote_dir string) ! {
	if !os.exists(local_path) {
		return error('${local_path} does not exist')
	}

	mut writer := ustar.new_writer()
	add_entry(mut writer, local_path, os.base(local_path.trim_right('/')))!

	path := '/containers/${escape(container)}/archive?path=${escape(remote_dir)}'
	c.do(method: 'PUT', path: path, content_type: 'application/x-tar', body: writer.bytes()) or {
		return error('uploading to ${container}: ${err.msg()}')
	}
}

// copy_from downloads remote_path out of a container. When local_path is an
// existing directory the content is extracted inside it; otherwise a single
// file is written to local_path itself.
pub fn (c &Client) copy_from(container string, remote_path string, local_path string) ! {
	path := '/containers/${escape(container)}/archive?path=${escape(remote_path)}'
	response := c.do(path: path) or {
		return error('downloading from ${container}: ${err.msg()}')
	}

	// A destination that does not exist yet is treated as a directory when
	// the archive holds more than one entry, so pulling a tree into a fresh
	// path does not collapse into a single file.
	//
	// The reader is passed as a reference: an interface built from a value
	// receives a copy, and every write the extractor records — the current
	// target, the first failure — would be lost.
	mut extractor := &Extractor{
		destination:    local_path
		into_directory: os.is_dir(local_path) || holds_several_entries(response.body)
	}
	mut untar := tar.new_untar(extractor)
	untar.read_all_blocks(response.body)!

	if extractor.failure != '' {
		return error(extractor.failure)
	}
}

// holds_several_entries reports whether a tar stream carries more than one
// header block, which is what tells a single file apart from a tree.
fn holds_several_entries(archive []u8) bool {
	mut counter := &EntryCounter{}
	mut untar := tar.new_untar(counter)
	untar.read_all_blocks(archive) or { return false }
	return counter.entries > 1
}

// EntryCounter is a reader that records nothing but how many entries it saw.
struct EntryCounter {
mut:
	entries int
}

fn (mut c EntryCounter) dir_block(mut _read tar.Read, _size u64) {
	c.entries++
}

fn (mut c EntryCounter) file_block(mut _read tar.Read, _size u64) {
	c.entries++
}

fn (mut c EntryCounter) data_block(mut _read tar.Read, _data []u8, _pending int) {}

fn (mut c EntryCounter) other_block(mut _read tar.Read, _details string) {}

// add_entry appends a path to the archive under name, recursing into
// directories.
fn add_entry(mut writer ustar.Writer, path string, name string) ! {
	// Only regular files and directories are carried. A symlink would need
	// its target recorded, and following one could walk out of the tree or
	// loop; neither is worth it for copying build inputs.
	if os.is_link(path) {
		return
	}
	if os.is_dir(path) {
		writer.add_dir(name, executable_mode)!
		for child in os.ls(path)! {
			add_entry(mut writer, os.join_path(path, child), '${name}/${child}')!
		}
		return
	}

	mode := if os.is_executable(path) { executable_mode } else { file_mode }
	writer.add_file(name, mode, os.read_bytes(path)!)!
}

// Extractor unpacks a tar stream to disk. The reader interface cannot
// propagate errors, so the first failure is recorded and reported afterwards.
struct Extractor {
	destination    string
	into_directory bool
mut:
	failure   string
	target    string
	remaining u64
}

fn (mut e Extractor) dir_block(mut read tar.Read, _size u64) {
	if e.failure != '' {
		return
	}
	name := read.get_path()
	directory := e.resolve(name)
	if refusal := e.symlink_component(name) {
		e.fail(refusal)
		return
	}
	os.mkdir_all(directory) or { e.fail('creating ${directory}: ${err.msg()}') }
}

fn (mut e Extractor) file_block(mut read tar.Read, size u64) {
	if e.failure != '' {
		return
	}
	name := read.get_path()
	e.target = e.resolve(name)
	e.remaining = size

	if refusal := e.symlink_component(name) {
		e.fail(refusal)
		return
	}

	parent := os.dir(e.target)
	os.mkdir_all(parent) or {
		e.fail('creating ${parent}: ${err.msg()}')
		return
	}
	os.write_file(e.target, '') or {
		e.fail('writing ${e.target}: ${err.msg()}')
		return
	}
}

fn (mut e Extractor) data_block(mut _read tar.Read, data []u8, _pending int) {
	if e.failure != '' || e.target == '' || e.remaining == 0 {
		return
	}

	// The last block of a file is padded to 512 bytes; only the bytes the
	// header announced belong to the file.
	take := if u64(data.len) > e.remaining { int(e.remaining) } else { data.len }
	mut file := os.open_append(e.target) or {
		e.fail('writing ${e.target}: ${err.msg()}')
		return
	}
	defer {
		file.close()
	}

	file.write(data[..take]) or {
		e.fail('writing ${e.target}: ${err.msg()}')
		return
	}
	e.remaining -= u64(take)
}

// other_block covers the entry kinds drc does not create — symlinks,
// devices, pax records. They are skipped rather than reported: an archive
// holding them is still usable for what was asked.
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
