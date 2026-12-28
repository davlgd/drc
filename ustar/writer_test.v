module ustar

import strconv

// The header layout is written by hand, so these tests pin down the byte
// positions an archive reader relies on.
fn test_file_entry_has_a_valid_header() {
	mut writer := new_writer()
	writer.add_file('hello.txt', 0o644, 'hi'.bytes())!
	archive := writer.bytes()

	assert archive.len == 4 * block_size // header, data, two closing blocks

	assert archive[..9].bytestr() == 'hello.txt'
	assert archive[magic_offset..magic_offset + 5].bytestr() == 'ustar'
	assert archive[typeflag_offset] == type_file
	assert archive[block_size..block_size + 2].bytestr() == 'hi'
}

fn test_checksum_matches_the_header_content() {
	mut writer := new_writer()
	writer.add_file('a', 0o644, []u8{})!
	header := writer.bytes()[..block_size]

	mut expected := u64(0)
	for index, value in header {
		// The checksum is defined over a header whose own checksum field
		// reads as eight spaces.
		expected += if index >= checksum_offset && index < checksum_offset + checksum_width {
			u64(` `)
		} else {
			u64(value)
		}
	}
	recorded := strconv.parse_uint(header[checksum_offset..checksum_offset + 6].bytestr(), 8, 64)!
	assert recorded == expected
}

fn test_size_is_octal_and_nul_terminated() {
	mut writer := new_writer()
	writer.add_file('a', 0o644, []u8{len: 1234})!
	header := writer.bytes()[..block_size]

	assert header[size_offset..size_offset + 11].bytestr() == '00000002322'
	assert header[size_offset + 11] == 0
}

fn test_content_is_padded_to_a_whole_block() {
	mut writer := new_writer()
	writer.add_file('a', 0o644, []u8{len: block_size + 1})!
	assert writer.bytes().len == 5 * block_size // header, two data, two closing
}

fn test_long_paths_use_the_prefix_field() {
	directory := 'd'.repeat(120)
	mut writer := new_writer()
	writer.add_file('${directory}/file.txt', 0o644, []u8{})!
	header := writer.bytes()[..block_size]

	assert header[..8].bytestr() == 'file.txt'
	assert header[prefix_offset..prefix_offset + 120].bytestr() == directory
}

fn test_a_path_that_cannot_be_split_is_refused() {
	mut writer := new_writer()
	writer.add_file('x'.repeat(300), 0o644, []u8{}) or {
		assert err.msg().contains('too long')
		return
	}
	assert false, 'an unsplittable path should be refused'
}

fn test_a_date_is_kept_within_what_the_field_holds() {
	for mtime, field in {
		i64(1_700_000_000): '14524770400'
		0:                  '00000000000'
		-1:                 '00000000000'
		1 << 40:            '77777777777'
	} {
		mut writer := new_writer()
		writer.add_file('a', 0o644, []u8{}, mtime: mtime)!
		writer.add_dir('b', 0o755, mtime: mtime)!
		archive := writer.bytes()
		for header in [archive[..block_size], archive[block_size..2 * block_size]] {
			assert header[mtime_offset..mtime_offset + 11].bytestr() == field
			assert header[mtime_offset + 11] == 0
		}
	}
}
