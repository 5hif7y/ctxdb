// One process migrates a store at a time (engram migration_lock.go): an exclusive advisory lock on .migrate.lock in the
// data directory, the same file and kind of lock engram takes, so the two exclude each other too.
package store

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"

MIGRATION_LOCK_FILENAME :: ".migrate.lock"
MIGRATION_LOCK_TIMEOUT :: 60 * time.Second

// Tests shorten the wait with CTXDB_MIGRATION_LOCK_TIMEOUT_MS.
@(private = "file")
migration_lock_timeout :: proc() -> time.Duration {
	raw := os.get_env("CTXDB_MIGRATION_LOCK_TIMEOUT_MS", context.temp_allocator)
	ms := 0
	for c in raw {
		if c < '0' || c > '9' || ms > 1_000_000 {
			return MIGRATION_LOCK_TIMEOUT
		}
		ms = ms * 10 + int(c - '0')
	}
	return time.Duration(ms) * time.Millisecond if ms > 0 else MIGRATION_LOCK_TIMEOUT
}

// acquire_migration_lock tries, without blocking, with a growing wait, until it holds the lock or the time is up: a
// stuck holder is then an error that names the file, not a silent hang. The file stays in place after the release:
// removing it would let a third process lock another file at the same path.
acquire_migration_lock :: proc(data_dir: string) -> (lock: Migration_Lock, err: string) {
	path, _ := filepath.join({data_dir, MIGRATION_LOCK_FILENAME}, context.temp_allocator)
	open_err: string
	lock, open_err = migration_lock_open(path)
	if open_err != "" {
		return {}, fmt.aprintf("engram: open migration lock file %s: %s", path, open_err)
	}
	limit := migration_lock_timeout()
	start := time.tick_now()
	wait := 10 * time.Millisecond
	for {
		acquired, lock_err := migration_lock_try(lock)
		if lock_err != "" {
			migration_lock_close(lock)
			return {}, fmt.aprintf("engram: lock migration lock file %s: %s", path, lock_err)
		}
		if acquired {
			return lock, ""
		}
		if time.tick_since(start) >= limit {
			migration_lock_close(lock)
			return {}, fmt.aprintf(
				"engram: timed out after %v waiting for migration lock %s — another ctxdb or engram process holds it; check for a stuck one before retrying",
				limit, path,
			)
		}
		time.sleep(wait)
		wait = min(wait * 2, 100 * time.Millisecond)
	}
}

release_migration_lock :: proc(lock: Migration_Lock) {
	migration_lock_unlock(lock)
	migration_lock_close(lock)
}

@(private)
clone_cpath :: proc(path: string) -> cstring {
	return strings.clone_to_cstring(path, context.temp_allocator)
}
