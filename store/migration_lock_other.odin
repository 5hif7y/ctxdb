#+build !windows
package store

import "core:c"
import "core:fmt"
import "core:sys/posix"

foreign import libc "system:c"

@(private = "file")
foreign libc {
	flock :: proc "c" (fd: c.int, operation: c.int) -> c.int ---
}

@(private = "file")
LOCK_EX :: 2
@(private = "file")
LOCK_NB :: 4
@(private = "file")
LOCK_UN :: 8

Migration_Lock :: struct {
	fd: posix.FD,
}

@(private)
migration_lock_open :: proc(path: string) -> (Migration_Lock, string) {
	fd := posix.open(clone_cpath(path), {.CREAT, .RDWR}, {.IRUSR, .IWUSR, .IRGRP, .IROTH})
	if fd < 0 {
		return {}, fmt.aprintf("%s", posix.strerror(posix.errno()))
	}
	return {fd}, ""
}

// engram's flock(LOCK_EX | LOCK_NB).
@(private)
migration_lock_try :: proc(lock: Migration_Lock) -> (bool, string) {
	for {
		if flock(c.int(lock.fd), LOCK_EX | LOCK_NB) == 0 {
			return true, ""
		}
		#partial switch err := posix.errno(); err {
		case .EINTR:
			continue
		case .EWOULDBLOCK:
			return false, ""
		case:
			return false, fmt.aprintf("%s", posix.strerror(err))
		}
	}
}

@(private)
migration_lock_unlock :: proc(lock: Migration_Lock) {
	flock(c.int(lock.fd), LOCK_UN)
}

@(private)
migration_lock_close :: proc(lock: Migration_Lock) {
	posix.close(lock.fd)
}
