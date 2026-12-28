module engine

import net.unix
import os
import ustar

// scratch returns an empty directory for one test.
fn scratch(name string) !string {
	root := os.join_path(os.temp_dir(), 'drc${os.getpid()}-${name}')
	os.rmdir_all(root) or {}
	os.mkdir_all(os.join_path(root, 'dest'))!
	return root
}

// extract unpacks an archive the way copy_from does and returns the failure,
// empty when there is none. The pieces do not line up with the tar blocks, as
// those of a socket do not.
fn extract(archive []u8, destination string) string {
	mut unpacker := new_unpacker(destination) or { return err.msg() }
	defer {
		unpacker.extractor.abandon()
	}
	for start := 0; start < archive.len; start += 700 {
		unpacker.write(archive[start..int_min(start + 700, archive.len)]) or { return err.msg() }
	}
	unpacker.finish() or { return err.msg() }
	return ''
}

fn archive_of(directories []string, file string) ![]u8 {
	mut writer := ustar.new_writer()
	for directory in directories {
		writer.add_dir(directory, 0o755)!
	}
	writer.add_file(file, 0o644, 'payload'.bytes())!
	return writer.bytes()
}

// The same directory, spelled in ways that path normalisation changes.
fn spellings(root string) []string {
	return ['${root}/dest', '${root}/dest/', '${root}/dest//', '${root}/dest/.', '${root}//dest']
}

fn test_a_symlink_is_never_written_through() {
	root := scratch('links')!
	defer {
		os.rmdir_all(root) or {}
	}
	link := os.join_path(root, 'dest', 'link')
	file := os.join_path(root, 'file')
	directory := os.join_path(root, 'directory')
	missing := os.join_path(root, 'missing')
	os.write_file(file, 'original')!
	os.mkdir(directory)!

	as_file := archive_of([], 'link')!
	as_parent := archive_of([], 'link/payload')!
	as_directory := archive_of(['link'], 'link/payload')!
	with_backslash := archive_of([], 'link\\payload')!

	for destination in spellings(root) {
		for target, archives in {
			file:      [as_file]
			directory: [as_parent, as_directory, with_backslash]
			missing:   [as_file, as_parent, as_directory, with_backslash]
		} {
			os.symlink(target, link)!
			for archive in archives {
				failure := extract(archive, destination)
				assert failure.starts_with('refusing to write through the symlink'), 'wrote to ${target} from ${destination}'
			}
			os.rm(link)!
		}
		assert os.read_file(file)! == 'original'
		assert os.ls(directory)! == []
		assert !os.exists(missing)
	}
}

fn test_a_nested_symlink_is_never_written_through() {
	root := scratch('nested')!
	defer {
		os.rmdir_all(root) or {}
	}
	link := os.join_path(root, 'dest', 'sub', 'link')
	directory := os.join_path(root, 'directory')
	missing := os.join_path(root, 'missing')
	os.mkdir(os.join_path(root, 'dest', 'sub'))!
	os.mkdir(directory)!

	archive := archive_of([], 'sub/link/payload')!
	for target in [directory, missing] {
		os.symlink(target, link)!
		failure := extract(archive, os.join_path(root, 'dest'))
		assert failure.starts_with('refusing to write through the symlink'), 'wrote to ${target}'
		os.rm(link)!
	}
	assert os.ls(directory)! == []
	assert !os.exists(missing)
}

fn test_a_tree_lands_in_the_destination() {
	root := scratch('tree')!
	defer {
		os.rmdir_all(root) or {}
	}
	archive := archive_of(['tree', 'tree/sub'], 'tree/sub/file')!
	// The destination itself may be a link: it is the user's choice.
	os.symlink(os.join_path(root, 'dest'), os.join_path(root, 'alias'))!

	mut destinations := spellings(root)
	destinations << os.join_path(root, 'alias')
	destinations << os.join_path(root, 'new')
	for destination in destinations {
		assert extract(archive, destination) == ''
		file := os.join_path(destination, 'tree', 'sub', 'file')
		assert os.read_file(file)! == 'payload', destination
		os.rmdir_all(os.join_path(destination, 'tree'))!
	}
}

fn test_a_new_destination_takes_the_shape_of_the_archive() {
	root := scratch('new')!
	defer {
		os.rmdir_all(root) or {}
	}
	file := os.join_path(root, 'file')
	assert extract(archive_of([], 'name')!, file) == ''
	assert os.read_file(file)! == 'payload'

	// With a slash, it can only be a directory.
	below := os.join_path(root, 'below')
	assert extract(archive_of([], 'name')!, below + '/') == ''
	assert os.read_file(os.join_path(below, 'name'))! == 'payload'
	// A file that is there already is neither a directory nor replaced.
	os.write_file(file, 'original')!
	assert extract(archive_of([], 'name')!, file + '/') != ''
	assert os.read_file(file)! == 'original'

	mut writer := ustar.new_writer()
	writer.add_dir('name', 0o755)!
	inside := os.join_path(root, 'inside')
	assert extract(writer.bytes(), inside + '/') == ''
	assert os.ls(inside)! == ['name']
	empty := os.join_path(root, 'empty')
	assert extract(writer.bytes(), empty) == ''
	assert os.ls(empty)! == []

	writer.add_dir('other', 0o755)!
	both := os.join_path(root, 'both')
	assert extract(writer.bytes(), both) == ''
	assert os.ls(both)!.sorted() == ['name', 'other']
}

fn test_a_local_directory_may_hold_a_backslash() {
	root := scratch('backslash')!
	defer {
		os.rmdir_all(root) or {}
	}
	directory := root + '/a\\b'
	defer {
		// V's path functions would look for `a/b`.
		os.exec(['rm', '-r', directory])
	}
	assert os.exec(['mkdir', directory]).exit_code == 0
	assert extract(archive_of([], 'file')!, directory + '/file') == ''
	assert os.read_file(directory + '/file')! == 'payload'
	assert os.ls(root)!.sorted() == ['a\\b', 'dest']
}

fn test_several_files_need_a_directory() {
	root := scratch('several')!
	defer {
		os.rmdir_all(root) or {}
	}
	mut writer := ustar.new_writer()
	writer.add_file('sub/first', 0o644, 'first'.bytes())!
	writer.add_file('second', 0o644, 'second'.bytes())!
	new := os.join_path(root, 'new')
	assert extract(writer.bytes(), new) == ''
	assert os.read_file(os.join_path(new, 'sub', 'first'))! == 'first'
	assert os.read_file(os.join_path(new, 'second'))! == 'second'

	file := os.join_path(root, 'file')
	os.write_file(file, 'original')!
	assert extract(writer.bytes(), file).starts_with('the archive holds several files')
	assert os.read_file(file)! == 'original'
	assert os.ls(root)!.sorted() == ['dest', 'file', 'new']

	link := os.join_path(root, 'link')
	os.symlink(file, link)!
	assert extract(writer.bytes(), link) == 'the archive holds several files, but ${link} is not a directory, and now holds sub/first'
}

fn test_an_interrupted_copy_leaves_the_previous_file_alone() {
	root := scratch('truncated')!
	defer {
		os.rmdir_all(root) or {}
	}
	mut writer := ustar.new_writer()
	writer.add_file('file', 0o644, 'x'.repeat(2000).bytes())!
	archive := writer.bytes()
	destination := os.join_path(root, 'dest')
	file := os.join_path(destination, 'file')
	os.write_file(file, 'original')!
	os.chmod(file, 0o640)!
	for target in [destination, file] {
		for length in [0, 700, 1536] {
			assert extract(archive[..length], target) == 'the engine sent a truncated archive'
			assert os.read_file(file)! == 'original'
			assert os.ls(destination)! == ['file']
		}
	}
	// The two closing blocks tell that nothing is missing.
	assert extract(archive[..archive.len - 512], file) == 'the engine sent a truncated archive'
	assert os.read_file(file)! == 'original'

	assert extract(archive, file) == ''
	assert os.read_file(file)! == 'x'.repeat(2000)
	assert os.stat(file)!.mode & 0o777 == 0o640
}

fn test_a_destination_that_is_not_a_plain_file_is_written_in_place() {
	root := scratch('place')!
	defer {
		os.rmdir_all(root) or {}
	}
	archive := archive_of([], 'file')!
	file := os.join_path(root, 'file')
	link := os.join_path(root, 'link')
	os.write_file(file, 'original')!
	os.symlink(file, link)!
	assert extract(archive, link) == ''
	assert os.is_link(link)
	assert os.read_file(file)! == 'payload'
	assert extract(archive[..515], link) == 'the engine sent a truncated archive; ${link} is incomplete'

	// What is missing here is not in the file.
	assert extract(archive[..1024], link) == 'the engine sent a truncated archive'

	pipe := os.join_path(root, 'pipe')
	assert os.exec(['mkfifo', pipe]).exit_code == 0
	reader := spawn fn (pipe string) string {
		return os.exec(['cat', pipe]).output
	}(pipe)
	assert extract(archive, pipe) == ''
	// A pipe that was replaced would leave the reader waiting forever.
	assert os.stat(pipe)!.get_filetype() == .fifo
	content := reader.wait()
	assert content == 'payload'

	// Only Linux has this device, which accepts nothing.
	if os.exists('/dev/full') {
		failure := extract(archive, '/dev/full')
		assert failure.starts_with('writing /dev/full: '), failure
		assert failure.ends_with('; /dev/full is incomplete'), failure
	}
}

fn test_a_file_that_cannot_be_replaced_is_written_in_place() {
	// Root may write everywhere.
	if os.geteuid() == 0 {
		return
	}
	root := scratch('permissions')!
	directory := os.join_path(root, 'dest')
	file := os.join_path(directory, 'file')
	defer {
		os.chmod(directory, 0o755) or {}
		os.rmdir_all(root) or {}
	}
	archive := archive_of([], 'file')!
	os.write_file(file, 'original')!

	os.chmod(file, 0o444)!
	for destination in [directory, file] {
		failure := extract(archive, destination)
		assert failure.starts_with('writing ${file}: '), failure
		assert os.read_file(file)! == 'original'
	}

	os.chmod(file, 0o644)!
	os.chmod(directory, 0o555)!
	assert extract(archive, file) == ''
	assert os.read_file(file)! == 'payload'
}

// extract_around changes the destination once the copy has started.
fn extract_around(archive []u8, destination string, change fn () !) !string {
	mut unpacker := new_unpacker(destination)!
	defer {
		unpacker.extractor.abandon()
	}
	unpacker.write(archive[..700])!
	change()!
	unpacker.write(archive[700..]) or { return err.msg() }
	unpacker.finish() or { return err.msg() }
	return ''
}

fn test_permissions_changed_during_the_copy_are_kept() {
	root := scratch('changed')!
	defer {
		os.rmdir_all(root) or {}
	}
	directory := os.join_path(root, 'dest')
	file := os.join_path(directory, 'file')
	archive := archive_of([], 'file')!
	for destination in [directory, file] {
		for existed in [true, false] {
			os.rm(file) or {}
			if existed {
				os.write_file(file, 'original')!
				os.chmod(file, 0o644)!
			}
			assert extract_around(archive, destination, fn [file] () ! {
				os.write_file(file, 'changed')!
				os.chmod(file, 0o600)!
			})! == ''
			assert os.read_file(file)! == 'payload'
			assert os.stat(file)!.mode & 0o777 == 0o600
			assert os.ls(directory)! == ['file']
		}
	}
}

fn test_a_partial_file_is_private_until_it_replaces_the_target() {
	root := scratch('private')!
	defer {
		os.rmdir_all(root) or {}
	}
	directory := os.join_path(root, 'dest')
	file := os.join_path(directory, 'file')
	os.write_file(file, 'original')!
	os.chmod(file, 0o604)!
	assert extract_around(archive_of([], 'file')!, directory, fn [directory, file] () ! {
		partials := os.ls(directory)!.filter(it.ends_with('.partial'))
		assert partials.len == 1
		assert os.stat(os.join_path(directory, partials[0]))!.mode & 0o777 == 0o600
		// The permissions of a file removed meanwhile are not forgotten.
		os.rm(file)!
	})! == ''
	assert os.read_file(file)! == 'payload'
	assert os.stat(file)!.mode & 0o777 == 0o604
}

fn test_a_change_made_while_the_partial_file_is_closed_is_not_lost() {
	root := scratch('sealed')!
	defer {
		os.rmdir_all(root) or {}
	}
	file := os.join_path(root, 'dest', 'file')
	other := os.join_path(root, 'other')
	for name, change in {
		'permissions': fn [file] () ! {
			os.chmod(file, 0o600)!
		}
		'hard link':   fn [file, other] () ! {
			os.link(file, other)!
		}
	} {
		os.write_file(file, 'original')!
		os.chmod(file, 0o644)!
		mut unpacker := new_unpacker(file)!
		unpacker.write(archive_of([], 'file')!)!
		unpacker.extractor.seal()!
		change()!
		unpacker.extractor.replace()
		unpacker.extractor.abandon()
		assert unpacker.extractor.failure == '${file} was not replaced: it changed during the copy', name
		assert os.read_file(file)! == 'original', name
		assert os.ls(os.dir(file))! == ['file'], name
	}
}

fn test_a_file_created_while_the_partial_file_is_closed_is_not_replaced() {
	root := scratch('created')!
	defer {
		os.rmdir_all(root) or {}
	}
	file := os.join_path(root, 'dest', 'file')
	mut unpacker := new_unpacker(file)!
	unpacker.write(archive_of([], 'file')!)!
	unpacker.extractor.seal()!
	os.write_file(file, 'original')!
	os.chmod(file, 0o600)!
	unpacker.extractor.replace()
	unpacker.extractor.abandon()
	assert unpacker.extractor.failure == '${file} was not replaced: it changed during the copy'
	assert os.read_file(file)! == 'original'
	assert os.stat(file)!.mode & 0o777 == 0o600
	assert os.ls(os.dir(file))! == ['file']
}

fn test_permissions_are_not_set_through_the_path_of_the_partial_file() {
	root := scratch('descriptor')!
	defer {
		os.rmdir_all(root) or {}
	}
	file := os.join_path(root, 'dest', 'file')
	victim := os.join_path(root, 'victim')
	moved := os.join_path(root, 'moved')
	os.write_file(file, 'original')!
	os.chmod(file, 0o644)!
	os.write_file(victim, 'secret')!
	os.chmod(victim, 0o600)!
	mut unpacker := new_unpacker(file)!
	unpacker.write(archive_of([], 'file')!)!
	os.mv(unpacker.extractor.partial, moved)!
	os.symlink(victim, unpacker.extractor.partial)!
	unpacker.extractor.seal()!
	unpacker.extractor.abandon()
	assert os.stat(victim)!.mode & 0o777 == 0o600
	assert os.stat(moved)!.mode & 0o777 == 0o644
}

fn test_a_new_file_does_not_get_the_permissions_of_the_previous_one() {
	root := scratch('inherited')!
	defer {
		os.rmdir_all(root) or {}
	}
	destination := os.join_path(root, 'dest')
	first := os.join_path(destination, 'first')
	os.write_file(first, 'original')!
	os.chmod(first, 0o600)!
	mut writer := ustar.new_writer()
	writer.add_file('first', 0o644, 'payload'.bytes())!
	writer.add_file('second', 0o644, 'payload'.bytes())!
	assert extract(writer.bytes(), destination) == ''

	usual := os.join_path(root, 'usual')
	os.write_file(usual, '')!
	assert os.stat(first)!.mode & 0o777 == 0o600
	assert os.stat(os.join_path(destination, 'second'))!.mode == os.stat(usual)!.mode
}

fn test_a_file_that_has_to_stay_since_the_copy_started_is_not_replaced() {
	root := scratch('stay')!
	defer {
		os.rmdir_all(root) or {}
	}
	directory := os.join_path(root, 'dest')
	file := os.join_path(directory, 'file')
	other := os.join_path(root, 'other')
	archive := archive_of([], 'file')!
	mut changes := {
		'symlink':   fn [file, other] () ! {
			os.mv(file, other)!
			os.symlink(other, file)!
		}
		'hard link': fn [file, other] () ! {
			os.link(file, other)!
		}
	}
	// Root may write everywhere, and only root may give a file away.
	if os.geteuid() == 0 {
		changes['owner'] = fn [file] () ! {
			os.chown(file, 1, -1)!
		}
	} else {
		changes['read-only'] = fn [file] () ! {
			os.chmod(file, 0o444)!
		}
	}
	os.write_file(file, 'original')!
	usual := os.stat(file)!.gid
	for group in os.exec(['id', '-G']).output.fields() {
		if group.u32() != usual {
			changes['group'] = fn [file, group] () ! {
				os.chown(file, -1, group.int())!
			}
			break
		}
	}
	for destination in [directory, file] {
		for name, change in changes {
			os.rm(file) or {}
			os.rm(other) or {}
			os.write_file(file, 'original')!
			assert extract_around(archive, destination, change)! == '${file} was not replaced: it changed during the copy', name
			assert os.read_file(file)! == 'original', name
			assert os.ls(directory)! == ['file'], name
		}
	}
}

fn test_a_directory_that_becomes_read_only_during_the_copy_is_reported() {
	// Root may write everywhere.
	if os.geteuid() == 0 {
		return
	}
	root := scratch('closed')!
	directory := os.join_path(root, 'dest')
	file := os.join_path(directory, 'file')
	defer {
		os.chmod(directory, 0o755) or {}
		os.rmdir_all(root) or {}
	}
	os.write_file(file, 'original')!
	failure := extract_around(archive_of([], 'file')!, file, fn [directory] () ! {
		os.chmod(directory, 0o555)!
	})!
	assert failure.starts_with('${file} is complete, but '), failure
	assert os.read_file(file)! == 'payload'
}

fn test_a_file_that_would_not_stay_the_same_is_written_in_place() {
	root := scratch('identity')!
	defer {
		os.rmdir_all(root) or {}
	}
	archive := archive_of([], 'file')!
	file := os.join_path(root, 'file')
	other := os.join_path(root, 'other')
	os.write_file(file, 'original')!
	os.link(file, other)!
	assert extract(archive, file) == ''
	assert os.read_file(other)! == 'payload'
	os.rm(other)!

	// A new file here would get the group of `before`.
	before := os.stat(file)!
	for group in os.exec(['id', '-G']).output.fields() {
		if group.u32() == before.gid {
			continue
		}
		os.chown(file, -1, group.int())!
		os.write_file(file, 'original')!
		assert extract(archive, file) == ''
		assert os.read_file(file)! == 'payload'
		after := os.stat(file)!
		assert after.inode == before.inode
		assert after.gid == group.u32()
		assert os.ls(root)!.sorted() == ['dest', 'file']
		break
	}
}

fn test_a_file_that_refuses_to_be_replaced_receives_the_content() {
	root := scratch('overwrite')!
	defer {
		os.rmdir_all(root) or {}
	}
	content := 'x'.repeat(3 * buffer_size + 10)
	source := os.join_path(root, 'source')
	target := os.join_path(root, 'target')
	os.write_file(source, content)!
	mut input := os.open(source)!
	fill_from(create_new(target, 0o600)!, mut input, u64(content.len))!
	input.close()
	assert os.read_file(target)! == content

	// Without anything to write, the target is left alone.
	mut lost := Extractor{
		target:  target
		partial: os.join_path(root, 'missing')
	}
	lost.overwrite('refused')
	assert lost.failure.starts_with('replacing ${target}: '), lost.failure
	assert os.read_file(target)! == content

	// Elsewhere, it takes a mount.
	$if macos {
		inode := os.stat(target)!.inode
		assert os.exec(['chmod', '+a', 'everyone deny delete', target]).exit_code == 0
		defer {
			os.exec(['chmod', '-N', target])
		}
		assert extract(archive_of([], 'file')!, target) == ''
		assert os.read_file(target)! == 'payload'
		assert os.stat(target)!.inode == inode
		assert os.ls(root)!.sorted() == ['dest', 'source', 'target']
	}
	// The only complete copy is not lost when that fails too.
	if os.exists('/dev/full') {
		mut extractor := Extractor{
			target:  '/dev/full'
			partial: source
		}
		extractor.overwrite('refused')
		extractor.abandon()
		assert extractor.failure.ends_with('it is incomplete, but ${source} is not'), extractor.failure
		assert os.read_file(source)! == content
	}
}

fn test_a_partial_file_is_never_an_existing_one() {
	root := scratch('partial')!
	defer {
		os.rmdir_all(root) or {}
	}
	victim := os.join_path(root, 'victim')
	destination := os.join_path(root, 'dest')
	file := os.join_path(destination, 'file')
	os.write_file(victim, 'original')!

	mut marks := []string{}
	for previous in ['', 'previous'] {
		if previous != '' {
			os.write_file(file, previous)!
		}
		mut unpacker := new_unpacker(destination)!
		partial := os.join_path(destination, '.drc-${unpacker.extractor.mark}.partial')
		os.symlink(victim, partial)!
		mut failure := ''
		unpacker.write(archive_of([], 'file')!) or { failure = err.msg() }
		unpacker.extractor.abandon()
		assert failure == 'writing ${file}: creating ${partial}: File exists'
		assert os.is_link(partial)
		assert os.read_file(victim)! == 'original'
		assert os.read_file(file) or { '' } == previous
		marks << unpacker.extractor.mark
	}
	assert marks[0] != marks[1]
}

// with_extension puts an extended header of the given kind before a file.
fn with_extension(kind u8, content string) ![]u8 {
	mut writer := ustar.new_writer()
	writer.add_file('extension', 0o644, content.bytes())!
	writer.add_file('file', 0o644, 'payload'.bytes())!
	mut archive := writer.bytes()
	archive[ustar.typeflag_offset] = kind
	return archive
}

fn test_a_size_the_reader_cannot_tell_is_refused() {
	root := scratch('huge')!
	defer {
		os.rmdir_all(root) or {}
	}
	destination := os.join_path(root, 'dest')
	name := 'p'.repeat(495)
	// The size record starts 7 bytes before the end of the first block, so
	// neither block holds all of it.
	extended := with_extension(`x`, '505 path=${name}\n19 size=8589934592\n')!
	assert extract(extended, destination) == '${name} is too large: files over 8 GB are not supported'

	mut binary := archive_of([], 'file')!
	binary[ustar.size_offset] = 0x80
	assert extract(binary, destination) == 'file is too large: files over 8 GB are not supported'

	// Any other size that makes no sense is no reason to talk about 8 GB.
	mut unreadable := archive_of([], 'file')!
	unreadable[ustar.size_offset] = `z`
	for malformed in [unreadable, with_extension(`x`, '11 size=99\n')!, '<html>'.repeat(300).bytes()] {
		assert extract(malformed, destination) == 'the engine sent a malformed archive'
	}
	assert os.ls(destination)! == []
}

fn test_extended_headers_do_not_disturb_the_entries() {
	root := scratch('extended')!
	defer {
		os.rmdir_all(root) or {}
	}
	destination := os.join_path(root, 'dest')
	file := os.join_path(destination, 'file')
	accents := 'é'.repeat(90)
	for archive in [
		with_extension(`x`, '30 mtime=1700000000.123456789\n')!,
		with_extension(`x`, '10 size=7\n')!,
		// A value may hold anything, so a record ends where its length says.
		with_extension(`x`, '24 comment=a\n9 size=1\nb\n')!,
		// Neither may what looks like a header in there count as one.
		with_extension(`x`, '300 comment=${'5'.repeat(287)}\n')!,
		with_extension(`g`, '192 comment=${accents}\n')!,
		with_extension(`K`, '0'.repeat(300))!,
	] {
		assert extract(archive, destination) == ''
		assert os.read_file(file)! == 'payload'
		os.rm(file)!
	}

	assert extract(with_extension(`L`, '${accents}\0')!, destination) == ''
	assert os.ls(destination)! == [accents]
}

fn test_a_name_may_come_from_an_extended_header() {
	root := scratch('names')!
	defer {
		os.rmdir_all(root) or {}
	}
	destination := os.join_path(root, 'dest')
	assert extract(with_extension(`x`, '19 path=t/é/été\n')!, destination) == ''
	assert os.read_file(os.join_path(destination, 't', 'é', 'été'))! == 'payload'

	// It is no more to be trusted than the one in the header.
	assert extract(with_extension(`x`, '17 path=../../up\n')!, destination) == ''
	assert os.read_file(os.join_path(destination, 'up'))! == 'payload'
	os.symlink(root, os.join_path(destination, 'link'))!
	failure := extract(with_extension(`x`, '13 path=link\n')!, destination)
	assert failure.starts_with('refusing to write through the symlink'), failure

	// It stands for a single entry, even one that is skipped.
	mut writer := ustar.new_writer()
	record := '11 path=é\n'.bytes()
	writer.add_file('extension', 0o644, record)!
	writer.add_file('skipped', 0o644, [])!
	writer.add_file('plain', 0o644, [])!
	writer.add_file('extension', 0o644, record)!
	writer.add_dir('directory', 0o755)!
	writer.add_file('other', 0o644, [])!
	mut archive := writer.bytes()
	for block, kind in {
		0: `x`
		2: `Z`
		4: `x`
	} {
		archive[block * ustar.block_size + ustar.typeflag_offset] = u8(kind)
	}
	new := os.join_path(root, 'new')
	assert extract(archive, new) == ''
	assert os.ls(new)!.sorted() == ['other', 'plain', 'é']
	assert os.is_dir(os.join_path(new, 'é'))
}

fn test_a_malformed_extended_header_is_refused() {
	root := scratch('malformed')!
	defer {
		os.rmdir_all(root) or {}
	}
	destination := os.join_path(root, 'dest')
	for records in ['size=1\n', '3 size=1\n', '99 size=1\n', '-9 size=1\n', '10 size=x\n', '8 path=\n',
		'12 path=a\0b\n', '7 path=', '9 path=ab'] {
		assert extract(with_extension(`x`, records)!, destination) == 'the archive holds a malformed pax header', records
	}
	for kind in [u8(`x`), `g`, `L`, `K`] {
		mut archive := with_extension(kind, '')!
		archive[ustar.size_offset] = `7`
		assert extract(archive, destination) == 'the archive holds an extended header of 7516192768 bytes'
	}
	assert os.ls(destination)! == []
}

fn test_a_copy_of_nothing_is_not_a_success() {
	root := scratch('nothing')!
	defer {
		os.rmdir_all(root) or {}
	}
	// What the engine sends for a symlink. V only checks the header of the kinds
	// it knows, and `Z` is not one.
	mut skipped := ustar.new_writer()
	skipped.add_file('link', 0o777, [])!
	mut archive := skipped.bytes()
	archive[ustar.typeflag_offset] = `Z`
	file := os.join_path(root, 'dest', 'file')
	os.write_file(file, 'original')!
	for nothing in [archive, []u8{len: 2 * ustar.block_size}] {
		assert extract(nothing, file) == 'nothing to copy: links and special files are skipped'
		assert os.read_file(file)! == 'original'
	}
}

fn test_a_lone_symlink_is_not_packed() {
	root := scratch('lone')!
	defer {
		os.rmdir_all(root) or {}
	}
	link := os.join_path(root, 'link')
	os.write_file(os.join_path(root, 'dest', 'file'), 'payload')!
	for target, hint in {
		'missing':   ''
		'dest/file': ''
		'dest':      ' (to copy the directory it leads to, write ${link}/)'
	} {
		os.symlink(target, link)!
		mut failure := ''
		pack(link) or { failure = err.msg() }
		assert failure == 'nothing to copy: ${link} is a symlink, and symlinks are skipped${hint}'
		os.rm(link)!
	}

	os.symlink('dest', link)!
	archive, skipped := pack('${link}/')!
	assert skipped == 0
	copied := os.join_path(root, 'copied')
	os.mkdir(copied)!
	assert extract(archive, copied) == ''
	assert os.read_file(os.join_path(copied, 'link', 'file'))! == 'payload'
}

fn test_the_symlinks_of_a_directory_are_counted() {
	root := scratch('counted')!
	defer {
		os.rmdir_all(root) or {}
	}
	source := os.join_path(root, 'source')
	nested := os.join_path(source, 'nested')
	os.mkdir_all(nested)!
	os.write_file(os.join_path(nested, 'file'), 'payload')!
	_, none_skipped := pack(source)!
	assert none_skipped == 0

	os.symlink('file', os.join_path(nested, 'link'))!
	os.symlink('nested', os.join_path(source, 'directory'))!
	os.symlink('missing', os.join_path(source, 'dangling'))!
	archive, skipped := pack(source)!
	assert skipped == 3

	destination := os.join_path(root, 'dest')
	assert extract(archive, destination) == ''
	assert os.ls(os.join_path(destination, 'source'))! == ['nested']
	assert os.ls(os.join_path(destination, 'source', 'nested'))! == ['file']
	assert os.read_file(os.join_path(destination, 'source', 'nested', 'file'))! == 'payload'
}

// serve_once answers one request with the given pieces and closes.
fn serve_once(mut listener unix.StreamListener, pieces [][]u8) {
	mut conn := listener.accept() or { return }
	defer {
		conn.close() or {}
	}
	mut buffer := []u8{len: buffer_size}
	conn.read(mut buffer) or { return }
	for piece in pieces {
		conn.write(piece) or { return }
	}
}

// copy_answered copies `/file` from an engine that gives this answer, and
// returns the error, empty when there is none.
fn copy_answered(root string, pieces [][]u8, destination string) !string {
	path := os.join_path(root, 'engine.sock')
	mut listener := unix.listen_stream(path)!
	defer {
		listener.close() or {}
		os.rm(path) or {}
	}
	server := spawn serve_once(mut listener, pieces)
	mut outcome := ''
	new(path).copy_from('container', '/file', destination) or { outcome = err.msg() }
	server.wait()
	return outcome
}

fn test_a_file_may_be_larger_than_what_is_held_in_memory() {
	root := scratch('large')!
	defer {
		os.rmdir_all(root) or {}
	}
	size := max_payload + 1000
	mut writer := ustar.new_writer()
	writer.add_file('large', 0o644, []u8{len: size, init: u8(index % 251)})!
	archive := writer.bytes()
	mut pieces := ['HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n'.bytes()]
	for start := 0; start < archive.len; start += 1_000_000 {
		chunk := archive[start..int_min(start + 1_000_000, archive.len)]
		pieces << '${chunk.len:x}\r\n'.bytes()
		pieces << chunk
		pieces << '\r\n'.bytes()
	}
	pieces << '0\r\n\r\n'.bytes()

	file := os.join_path(root, 'large')
	assert copy_answered(root, pieces, file)! == ''
	content := os.read_bytes(file)!
	assert content.len == size
	assert content[size - 1] == u8((size - 1) % 251)
	assert content[size / 2] == u8((size / 2) % 251)
}

fn test_a_failed_copy_says_which_side_stopped_it() {
	root := scratch('failed')!
	defer {
		os.rmdir_all(root) or {}
	}
	destination := os.join_path(root, 'dest')
	link := os.join_path(destination, 'file')
	archive := archive_of([], 'file')!
	head := 'HTTP/1.1 200 OK\r\nContent-Length: ${archive.len}\r\n\r\n'.bytes()

	assert copy_answered(root, [head, archive[..600]], destination)! == 'downloading from container: the engine sent 600 of 2048 expected bytes'
	assert os.ls(destination)! == []

	in_place := os.join_path(root, 'link')
	os.symlink(os.join_path(root, 'linked'), in_place)!
	assert copy_answered(root, [head, archive[..515]], in_place)! == 'downloading from container: the engine sent 515 of 2048 expected bytes; ${in_place} is incomplete'

	os.symlink('/nonexistent', link)!
	assert copy_answered(root, [head, archive], destination)! == 'refusing to write through the symlink ${link}'
	os.rm(link)!

	missing := 'HTTP/1.1 404 Not Found\r\n\r\n{"message":"no such file"}'.bytes()
	failure := copy_answered(root, [missing], destination)!
	assert failure.starts_with('downloading from container: '), failure
	assert failure.contains('no such file'), failure
	assert os.ls(destination)! == []
}

fn test_a_copy_into_a_container_keeps_the_dates() {
	root := scratch('dates')!
	defer {
		os.rmdir_all(root) or {}
	}
	directory := os.join_path(root, 'source')
	file := os.join_path(directory, 'file')
	os.mkdir(directory)!
	os.write_file(file, 'payload')!
	os.utime(file, 1_700_000_000, 1_700_000_000)!
	os.utime(directory, 1_600_000_000, 1_600_000_000)!

	archive, _ := pack(directory)!
	// Where the header of an entry holds its date.
	date := fn [archive] (entry int) i64 {
		start := entry * ustar.block_size + 136
		return archive[start..start + 11].bytestr().parse_int(8, 64) or { -1 }
	}
	assert date(0) == 1_600_000_000
	assert date(1) == 1_700_000_000
}
