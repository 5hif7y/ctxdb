package store

import "core:fmt"
import win "core:sys/windows"

Migration_Lock :: struct {
	handle: win.HANDLE,
}

@(private)
migration_lock_open :: proc(path: string) -> (Migration_Lock, string) {
	handle := win.CreateFileW(
		win.utf8_to_wstring(path), win.GENERIC_READ | win.GENERIC_WRITE,
		win.FILE_SHARE_READ | win.FILE_SHARE_WRITE, nil, win.OPEN_ALWAYS, win.FILE_ATTRIBUTE_NORMAL, nil,
	)
	if handle == win.INVALID_HANDLE_VALUE {
		return {}, fmt.aprintf("Windows error %d", win.GetLastError())
	}
	return {handle}, ""
}

// engram's tryLockMigrationFile: byte 0, exclusive, failing at once when another process holds it.
@(private)
migration_lock_try :: proc(lock: Migration_Lock) -> (bool, string) {
	overlapped: win.OVERLAPPED
	if win.LockFileEx(lock.handle, win.LOCKFILE_EXCLUSIVE_LOCK | win.LOCKFILE_FAIL_IMMEDIATELY, 0, 1, 0, &overlapped) {
		return true, ""
	}
	code := win.GetLastError()
	if code == win.ERROR_LOCK_VIOLATION {
		return false, ""
	}
	return false, fmt.aprintf("Windows error %d", code)
}

@(private)
migration_lock_unlock :: proc(lock: Migration_Lock) {
	overlapped: win.OVERLAPPED
	win.UnlockFileEx(lock.handle, 0, 1, 0, &overlapped)
}

@(private)
migration_lock_close :: proc(lock: Migration_Lock) {
	win.CloseHandle(lock.handle)
}
