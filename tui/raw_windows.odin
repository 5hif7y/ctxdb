#+build windows
package tui

import "core:os"
import win "core:sys/windows"
import "core:time"
import "core:unicode/utf16"
import "core:unicode/utf8"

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

// UTF-8 of the keys read and not taken yet: one key can be several bytes, and a paste many.
@(private = "file")
pending: [dynamic]u8

// Gives up to len(buf) bytes of the keys pressed, or 0 after a tenth of a second without any. It reads the console's
// events itself: a plain read loses what is not in the console's code page, and waits for a key when all that came
// was the release of the last one.
raw_read :: proc(buf: []u8) -> (int, os.Error) {
	input := win.GetStdHandle(win.STD_INPUT_HANDLE)
	start := time.tick_now()
	for len(pending) == 0 {
		left := 100 - time.duration_milliseconds(time.tick_since(start))
		if left <= 0 || win.WaitForSingleObject(input, win.DWORD(left) + 1) != win.WAIT_OBJECT_0 {
			return 0, nil
		}
		records: [64]win.INPUT_RECORD
		count: win.DWORD
		if !win.ReadConsoleInputW(input, &records[0], len(records), &count) {
			return 0, .Unknown
		}
		@(static) high: u16 // the first half of a character outside the basic plane
		for record in records[:count] {
			if record.EventType != .KEY_EVENT {
				continue
			}
			key := record.Event.KeyEvent
			unit := u16(key.uChar.UnicodeChar)
			// The release of Alt carries what was typed with it on the number pad.
			if unit == 0 || (!key.bKeyDown && key.wVirtualKeyCode != win.VK_MENU) {
				continue
			}
			for _ in 0 ..< max(key.wRepeatCount, 1) {
				if utf16.is_surrogate(rune(unit)) && unit < 0xdc00 {
					high = unit
					continue
				}
				r := rune(unit)
				if high != 0 {
					r = utf16.decode_surrogate_pair(rune(high), rune(unit))
					high = 0
				}
				encoded, size := utf8.encode_rune(r)
				append(&pending, ..encoded[:size])
			}
		}
	}
	n := copy(buf, pending[:])
	remove_range(&pending, 0, n)
	return n, nil
}

// copy_to_clipboard puts text on the Windows clipboard; the console of Windows 10 does not take it as a sequence.
copy_to_clipboard :: proc(text: string) -> bool {
	wide := win.utf8_to_utf16(text, context.temp_allocator)
	size := (len(wide) + 1) * size_of(u16)
	memory := win.HGLOBAL(win.GlobalAlloc(win.GMEM_MOVEABLE, uint(size)))
	if memory == nil {
		return false
	}
	target := ([^]u16)(win.GlobalLock(memory))
	copy(target[:len(wide)], wide)
	target[len(wide)] = 0
	win.GlobalUnlock(memory)
	if !win.OpenClipboard(nil) {
		win.GlobalFree(memory)
		return false
	}
	defer win.CloseClipboard()
	win.EmptyClipboard()
	if win.SetClipboardData(win.CF_UNICODETEXT, win.HANDLE(memory)) == nil {
		win.GlobalFree(memory)
		return false
	}
	return true
}
