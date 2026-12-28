// Module ustar writes archives in the POSIX ustar format.
//
// V's standard `archive.tar` reads archives but does not write them, and the
// container engine's copy endpoint expects a tar stream, so drc carries a
// writer of its own.
module ustar

import strconv

// block_size is the fixed size of every tar block, header or data.
pub const block_size = 512

// Field offsets and widths of the ustar header, as laid out by POSIX.
const name_offset = 0
pub const name_width = 100
const mode_offset = 100
const uid_offset = 108
const gid_offset = 116
pub const size_offset = 124
pub const size_width = 12
const mtime_offset = 136
const checksum_offset = 148
const checksum_width = 8
pub const typeflag_offset = 156
const magic_offset = 257
const magic_width = 6
const version_offset = 263
const version_width = 2
const prefix_offset = 345
const prefix_width = 155

// Type flags for the entries drc produces.
const type_file = u8(`0`)
const type_dir = u8(`5`)

// Writer accumulates tar blocks in memory. Archives sent to a container hold
// scripts and small trees, which keeps this comfortably bounded.
pub struct Writer {
mut:
	blocks []u8
}

// new_writer returns an empty archive.
pub fn new_writer() Writer {
	return Writer{}
}

// latest_mtime is the last date that fits its field, in the year 2242.
const latest_mtime = i64(0o77777777777)

// Dates holds when an entry was last modified, as a Unix time.
@[params]
pub struct Dates {
pub:
	mtime i64
}

// add_file appends a regular file entry.
pub fn (mut w Writer) add_file(name string, mode u32, content []u8, dates Dates) ! {
	w.add_header(name, mode, dates.mtime, u64(content.len), type_file)!
	w.blocks << content
	w.pad(content.len)
}

// add_dir appends a directory entry. Directories carry no content, but
// recording them preserves empty ones and their permissions.
pub fn (mut w Writer) add_dir(name string, mode u32, dates Dates) ! {
	w.add_header(name.trim_right('/') + '/', mode, dates.mtime, 0, type_dir)!
}

// bytes closes the archive with the two empty blocks that mark its end and
// returns it.
pub fn (w &Writer) bytes() []u8 {
	mut out := w.blocks.clone()
	out << []u8{len: 2 * block_size}
	return out
}

fn (mut w Writer) add_header(name string, mode u32, mtime i64, size u64, kind u8) ! {
	prefix, base := split_name(name)!

	mut header := []u8{len: block_size}
	put_text(mut header, name_offset, name_width, base)
	put_octal(mut header, mode_offset, 8, u64(mode))
	put_octal(mut header, uid_offset, 8, 0)
	put_octal(mut header, gid_offset, 8, 0)
	put_octal(mut header, size_offset, size_width, size)
	put_octal(mut header, mtime_offset, 12, representable(mtime))
	header[typeflag_offset] = kind
	put_text(mut header, magic_offset, magic_width, 'ustar\0')
	put_text(mut header, version_offset, version_width, '00')
	put_text(mut header, prefix_offset, prefix_width, prefix)

	// The checksum is computed with its own field filled with spaces, then
	// written back in its place.
	for index in checksum_offset .. checksum_offset + checksum_width {
		header[index] = ` `
	}
	put_checksum(mut header)

	w.blocks << header
}

// representable brings a date to the nearest one that its field can hold.
fn representable(mtime i64) u64 {
	if mtime < 0 {
		return 0
	}
	return u64(if mtime > latest_mtime { latest_mtime } else { mtime })
}

// pad completes the last data block with zeroes, since tar only ever moves
// whole blocks.
fn (mut w Writer) pad(length int) {
	remainder := length % block_size
	if remainder != 0 {
		w.blocks << []u8{len: block_size - remainder}
	}
}

// split_name divides a path between the header's prefix and name fields,
// which is how ustar accommodates paths longer than 100 characters.
fn split_name(name string) !(string, string) {
	if name.len <= name_width {
		return '', name
	}

	// The split must fall on a separator, and the tail must fit the name
	// field: look for the last slash that satisfies both.
	mut cut := -1
	for index := name.len - 1; index >= 0; index-- {
		if name[index] == `/` && name.len - index - 1 <= name_width && index <= prefix_width {
			cut = index
			break
		}
	}
	if cut < 0 {
		return error('path too long for a tar header: ${name}')
	}
	return name[..cut], name[cut + 1..]
}

fn put_text(mut header []u8, offset int, width int, text string) {
	limit := if text.len < width { text.len } else { width }
	for index in 0 .. limit {
		header[offset + index] = text[index]
	}
}

// put_octal writes a zero-padded octal number closed by a NUL, as every
// numeric ustar field is encoded.
fn put_octal(mut header []u8, offset int, width int, value u64) {
	digits := width - 1
	put_text(mut header, offset, digits, octal(value, digits))
	header[offset + digits] = 0
}

// octal renders a number as a zero-padded octal string of the given width.
fn octal(value u64, width int) string {
	text := strconv.format_uint(value, 8)
	if text.len >= width {
		return text
	}
	return '0'.repeat(width - text.len) + text
}

fn put_checksum(mut header []u8) {
	mut total := u64(0)
	for byte_value in header {
		total += byte_value
	}

	// Six octal digits, a NUL, then a space: the encoding readers expect.
	put_text(mut header, checksum_offset, 6, octal(total, 6))
	header[checksum_offset + 6] = 0
	header[checksum_offset + 7] = ` `
}
