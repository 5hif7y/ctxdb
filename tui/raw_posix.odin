#+build !windows
package tui

import "core:encoding/base64"
import "core:fmt"
import "core:os"
import "core:sys/posix"

// The terminal in raw mode: no echo, no line buffering, no signals from keys; reads return after a tenth of a
// second with nothing (VMIN 0, VTIME 1).
Raw_State :: struct {
	fd:       posix.FD,
	original: posix.termios,
}

enable_raw :: proc() -> (Raw_State, string) {
	fd := posix.FD(os.fd(os.stdin))
	original: posix.termios
	if posix.tcgetattr(fd, &original) != .OK {
		return {}, "cannot read terminal attributes"
	}
	raw := original
	raw.c_lflag &~= {.ICANON, .ECHO, .ISIG}
	raw.c_iflag &~= {.ICRNL, .IXON}
	raw.c_oflag &~= {.OPOST}
	raw.c_cc[posix.Control_Char.VMIN] = 0
	raw.c_cc[posix.Control_Char.VTIME] = 1
	if posix.tcsetattr(fd, .TCSANOW, &raw) != .OK {
		return {}, "cannot enable raw terminal mode"
	}
	return Raw_State{fd = fd, original = original}, ""
}

disable_raw :: proc(state: ^Raw_State) {
	_ = posix.tcsetattr(state.fd, .TCSANOW, &state.original)
}

// Reads what the terminal has, up to len(buf) bytes; 0 after a tenth of a second with nothing.
raw_read :: proc(buf: []u8) -> (int, os.Error) {
	return os.read(os.stdin, buf)
}

// copy_to_clipboard asks the terminal to put text on the clipboard, with OSC 52, as engram does: it works over SSH too.
copy_to_clipboard :: proc(text: string) -> bool {
	encoded, err := base64.encode(transmute([]u8)text, allocator = context.temp_allocator)
	if err != nil {
		return false
	}
	fmt.printf("\x1b]52;c;%s\a", encoded)
	return true
}
