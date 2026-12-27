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
	first := record.acquire()!
	taken := chan bool{cap: 1}
	waiter := spawn fn (record State, taken chan bool) {
		second := record.acquire() or { return }
		taken <- true
		second.release()
	}(record, taken)
	select {
		_ := <-taken {
			assert false, 'two locks at once'
		}
		200 * time.millisecond {
		}
	}
	first.release()
	waiter.wait()
	assert taken.len == 1
}
