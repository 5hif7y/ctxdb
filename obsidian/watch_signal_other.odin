#+build windows
package obsidian

import "core:sync"
import win "core:sys/windows"

// Windows has no SIGINT or SIGTERM: Ctrl+C, Ctrl+Break and a closing console come as console control events, which
// a handler turns into the same stop the POSIX signals set.
@(private)
handler_installed: bool

@(private)
watch_control :: proc "system" (event: win.DWORD) -> win.BOOL {
	switch event {
	case win.CTRL_C_EVENT, win.CTRL_BREAK_EVENT, win.CTRL_CLOSE_EVENT:
		sync.atomic_store(&watch_stop, 1)
		return true
	}
	return false
}

install_watch_signals :: proc() -> bool {
	if !win.SetConsoleCtrlHandler(watch_control, true) {
		return false
	}
	handler_installed = true
	return true
}

restore_watch_signals :: proc() {
	if !handler_installed {
		return
	}
	win.SetConsoleCtrlHandler(watch_control, false)
	handler_installed = false
}
