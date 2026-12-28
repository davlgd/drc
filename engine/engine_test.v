module engine

import json2

// These cover the decisions that guard the filesystem and the registry:
// where an archive entry is allowed to land, and how a reference is split.
fn test_a_digest_is_not_a_tag() {
	// `image@sha256:abc` must stay whole, or the pull would ask for an image
	// called `image@sha256` tagged `abc`.
	name, tag := split_reference('ghcr.io/owner/image@sha256:abc')
	assert name == 'ghcr.io/owner/image@sha256:abc'
	assert tag == ''
}

fn test_a_registry_port_is_not_a_tag() {
	name, tag := split_reference('registry:5000/team/app')
	assert name == 'registry:5000/team/app'
	assert tag == 'latest'
}

fn test_a_tag_is_separated() {
	name, tag := split_reference('docker.io/library/alpine:3.20')
	assert name == 'docker.io/library/alpine'
	assert tag == '3.20'
}

fn test_a_bare_name_gets_the_default_tag() {
	name, tag := split_reference('alpine')
	assert name == 'alpine'
	assert tag == 'latest'
}

// resolve maps an archive entry to a local path. The property that matters is
// containment: whatever the remote host calls an entry, it lands under the
// destination.
fn test_every_archive_entry_stays_under_the_destination() {
	extractor := Extractor{
		destination:    '/tmp/dest'
		into_directory: true
	}
	for name in ['../outside', 'a/../../outside', '/etc/passwd', 'a/b/../../../outside', './././x',
		'..\\outside', 'a\\..\\..\\outside'] {
		resolved := extractor.resolve(name)
		assert resolved.starts_with('/tmp/dest'), '${name} resolved to ${resolved}'
		assert !resolved.contains('/..'), '${name} resolved to ${resolved}'
	}
}

fn test_ordinary_names_are_left_intact() {
	extractor := Extractor{
		destination:    '/tmp/dest'
		into_directory: true
	}
	// A name that merely starts with dots is not an escape.
	assert extractor.resolve('notes..txt') == '/tmp/dest/notes..txt'
	assert extractor.resolve('a/b.txt') == '/tmp/dest/a/b.txt'
	assert extractor.resolve('..hidden') == '/tmp/dest/..hidden'
}

fn test_a_single_file_ignores_the_entry_name() {
	// Pulling one file names the destination itself, so the archive cannot
	// choose where it goes.
	extractor := Extractor{
		destination:    '/tmp/out.txt'
		into_directory: false
	}
	assert extractor.resolve('../../anything') == '/tmp/out.txt'
}

fn test_an_oversized_payload_is_refused_rather_than_fatal() {
	// A negative or huge count is a panic in V, not an error, so read_exact
	// has to refuse it before allocating.
	mut reader := Reader{
		conn: unsafe { nil }
	}
	for count in [-1, max_payload + 1] {
		reader.read_exact(count) or { continue }
		assert false, 'a payload of ${count} bytes should have been refused'
	}
}

fn test_published_ports_bind_to_the_host_loopback_only() {
	// Binding to 0.0.0.0 on the host would put the container on its network;
	// reaching it is the tunnel's job.
	request := create_request('drc-a', 'alpine', ['true'], [Port{8080, 8080}])
	encoded := json2.encode(request, escape_unicode: true)
	assert encoded.contains('"ExposedPorts":{"8080/tcp":{}}')
	assert encoded.contains('"HostIp":"127.0.0.1"')
	assert encoded.contains('"HostPort":"8080"')
	assert !encoded.contains('0.0.0.0')
}

fn test_a_port_can_have_another_number_on_the_host() {
	ports := [Port{8082, 80}, Port{8081, 80}, Port{5432, 5432}]
	request := create_request('drc-a', 'alpine', ['true'], ports)
	encoded := json2.encode(request, escape_unicode: true)
	assert encoded.contains('"80/tcp":[{"HostIp":"127.0.0.1","HostPort":"8082"},{"HostIp":"127.0.0.1","HostPort":"8081"}]'), encoded
	creation := decode_creation('{"Config":{"Image":"alpine"},"HostConfig":${encoded.all_after('"HostConfig":')}')!
	// Sorted by their number on the host, whatever the order of the engine.
	assert creation.ports == [Port{5432, 5432}, Port{8081, 80}, Port{8082, 80}]
	assert creation.ports.map(it.str()) == ['5432', '8081 -> 80', '8082 -> 80']
}

fn test_a_port_taken_on_the_host_is_told_from_the_other_failures() {
	for message in [
		'driver failed programming external connectivity on endpoint drc-a: Bind for 127.0.0.1:8080 failed: port is already allocated',
		'failed to bind host port for 127.0.0.1:8080:172.17.0.2:80/tcp: address already in use',
		'rootlessport listen tcp 127.0.0.1:8080: bind: address already in use',
		"pasta failed with exit code 1: Failed to bind port 8080 (Address already in use) for option '-t 127.0.0.1/8080-8080:80-80', exiting",
	] {
		assert is_port_taken(error(message)), message
		assert taken_port(error(message)) == 8080, message
	}
	assert !is_port_taken(error('the container name "/drc-a" is already in use'))
	assert taken_port(error('port is already allocated')) == 0
}

fn test_the_command_of_the_image_is_kept_by_not_asking_for_any() {
	asked := json2.encode(create_request('drc-a', 'alpine', ['tail', '-f'], []))
	assert asked.contains('"Cmd":["tail","-f"]')
	alone := json2.encode(create_request('drc-a', 'alpine', [], []))
	assert !alone.contains('Cmd')
	// Even an empty one would replace that of the image.
	assert !asked.contains('Entrypoint') && !alone.contains('Entrypoint')
	for command, expected in {
		'["a","b"]': ['a', 'b']
		'null':      []string{}
		'[]':        []string{}
	} {
		body := '{"State":{"Running":true},"Config":{"Image":"alpine","Cmd":${command}},"HostConfig":{}}'
		assert decode_creation(body)!.cmd == expected
	}
	// The key itself is optional in the configuration of an image.
	assert decode_creation('{"Config":{"Image":"alpine"},"HostConfig":{}}')!.cmd == []string{}
}

fn test_a_container_that_does_not_run_is_told_from_the_others() {
	containers := decode_containers('[
		{"Names":["/drc-a"],"Image":"alpine","State":"running","Status":"Up 2 days"},
		{"Names":["/drc-b"],"Image":"alpine","State":"exited","Status":"Exited (0)"}]')!
	assert containers.map(it.name) == ['drc-a', 'drc-b']
	assert containers.map(it.is_running) == [true, false]
}

fn test_the_ports_a_container_was_created_with_are_read_back() {
	creation := decode_creation('{"Config":{"Image":"alpine"},"HostConfig":{"PortBindings":{
		"8080/tcp":[{"HostIp":"127.0.0.1","HostPort":"8080"}],
		"80/tcp":[{"HostIp":"0.0.0.0","HostPort":"80"}],
		"53/udp":[{"HostIp":"127.0.0.1","HostPort":"53"}],
		"70/tcp":[{"HostIp":"127.0.0.1","HostPort":"8000-8010"}],
		"71/tcp":[{"HostIp":"127.0.0.1","HostPort":"99999"}],
		"90/tcp":[{"HostIp":"127.0.0.1","HostPort":""}]}}}')!
	assert creation.image == 'alpine'
	assert creation.ports == [Port{8080, 8080}]
	for bindings in ['{}', 'null', '{"80/tcp":null}'] {
		assert decode_creation('{"Config":{"Image":"alpine"},"HostConfig":{"PortBindings":${bindings}}}')!.ports == []
	}
}
