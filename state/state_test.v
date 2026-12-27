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
	record.acquire_within('myhost', 50 * time.millisecond, 300 * time.millisecond, fn [notices] () {
		notices <- true
	}) or { message = err.msg() }
	assert message.contains('still opening the tunnel or changing its ports'), message
	assert message.contains('drc --host myhost down'), message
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

fn test_a_child_process_does_not_keep_the_lock() {
	root := os.join_path(os.temp_dir(), 'drc${os.getpid()}-child')
	os.mkdir_all(root)!
	defer {
		os.rmdir_all(root) or {}
	}
	record := State{
		path: os.join_path(root, 'myhost.json')
	}
	first := record.acquire('myhost')!
	// As ssh is started while the lock is held.
	mut child := os.new_process(os.find_abs_path_of_executable('sleep')!)
	child.set_args(['30'])
	child.use_stdio_ctl = true
	child.run()
	defer {
		child.signal_kill()
		child.wait()
		child.close()
	}
	first.release()
	second := record.acquire_within('myhost', time.second, 500 * time.millisecond, fn () {})!
	assert child.is_alive()
	second.release()
}
