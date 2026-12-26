module engine

import archive.tar
import os
import ustar

// scratch returns an empty directory for one test.
fn scratch(name string) !string {
	root := os.join_path(os.temp_dir(), 'drc${os.getpid()}-${name}')
	os.rmdir_all(root) or {}
	os.mkdir_all(os.join_path(root, 'dest'))!
	return root
}

// extract unpacks an archive the way copy_from does and returns the failure it
// recorded, empty when there is none.
fn extract(archive []u8, destination string) !string {
	mut extractor := &Extractor{
		destination:    destination
		into_directory: os.is_dir(destination) || holds_several_entries(archive)
	}
	mut untar := tar.new_untar(extractor)
	untar.read_all_blocks(archive)!
	return extractor.failure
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
				failure := extract(archive, destination)!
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
		failure := extract(archive, os.join_path(root, 'dest'))!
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
		assert extract(archive, destination)! == ''
		file := os.join_path(destination, 'tree', 'sub', 'file')
		assert os.read_file(file)! == 'payload', destination
		os.rmdir_all(os.join_path(destination, 'tree'))!
	}
}
