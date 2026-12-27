module state

import os
import time

fn test_a_lock_is_held_until_it_is_released() {
	root := os.join_path(os.temp_dir(), 'drc${os.getpid()}-lock')
	os.mkdir_all(root)!
	defer {
		os.rmdir_all(root) or {}
	}
	record := State{
		path: os.join_path(root, 'myhost.json')
	}
	first := record.acquire('myhost')!

	notices := chan bool{cap: 10}
	mut message := ''
	record.acquire_within(50 * time.millisecond, 300 * time.millisecond, fn [notices] () {
		notices <- true
	}) or { message = err.msg() }
	assert message.contains('still opening the tunnel'), message
	assert notices.len == 1

	taken := chan bool{cap: 1}
	waiter := spawn fn (record State, taken chan bool) {
		second := record.acquire('myhost') or { return }
		taken <- true
		second.release()
	}(record, taken)
	time.sleep(100 * time.millisecond)
	assert taken.len == 0
	first.release()
	waiter.wait()
	assert taken.len == 1
}
