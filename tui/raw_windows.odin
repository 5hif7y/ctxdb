#+build windows
package tui

import "core:os"
import win "core:sys/windows"

// The console in raw mode: no echo, no line input, Ctrl+C as a key, and keys and output as VT sequences (the same
// bytes a POSIX terminal sends and takes); reads return after a tenth of a second with nothing, as VTIME 1 does.
Raw_State :: struct {
	input, output:           win.HANDLE,
	input_mode, output_mode: win.DWORD,
}

enable_raw :: proc() -> (Raw_State, string) {
	state := Raw_State {
		input  = win.GetStdHandle(win.STD_INPUT_HANDLE),
		output = win.GetStdHandle(win.STD_OUTPUT_HANDLE),
	}
	if !win.GetConsoleMode(state.input, &state.input_mode) || !win.GetConsoleMode(state.output, &state.output_mode) {
		return {}, "cannot read console modes"
	}
	input := (state.input_mode &~ (win.ENABLE_ECHO_INPUT | win.ENABLE_LINE_INPUT | win.ENABLE_PROCESSED_INPUT)) | win.ENABLE_VIRTUAL_TERMINAL_INPUT
	output := state.output_mode | win.ENABLE_VIRTUAL_TERMINAL_PROCESSING | win.ENABLE_PROCESSED_OUTPUT
	if !win.SetConsoleMode(state.input, input) || !win.SetConsoleMode(state.output, output) {
		_ = win.SetConsoleMode(state.input, state.input_mode)
		return {}, "cannot enable raw console mode"
	}
	return state, ""
}

disable_raw :: proc(state: ^Raw_State) {
	_ = win.SetConsoleMode(state.input, state.input_mode)
	_ = win.SetConsoleMode(state.output, state.output_mode)
}

// Reads what the console has, up to len(buf) bytes; 0 after a tenth of a second with nothing.
raw_read :: proc(buf: []u8) -> (int, os.Error) {
	input := win.GetStdHandle(win.STD_INPUT_HANDLE)
	if win.WaitForSingleObject(input, 100) != win.WAIT_OBJECT_0 {
		return 0, nil
	}
	return os.read(os.stdin, buf)
}
