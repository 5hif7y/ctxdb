// Strings as Go's encoding/json writes them, for hashes that must equal engram's.
package util

import "core:fmt"
import "core:strings"
import "core:unicode/utf8"

// WriteGoString appends text as json.Marshal does with its default HTML escaping: <, > and & as \u003c, \u003e and
// \u0026, U+2028 and U+2029 escaped, and what is not UTF-8 as \ufffd.
WriteGoString :: proc(b: ^strings.Builder, text: string) {
	strings.write_byte(b, '"')
	for i := 0; i < len(text); {
		c := text[i]
		if c < utf8.RUNE_SELF {
			i += 1
			switch c {
			case '"', '\\':
				strings.write_byte(b, '\\')
				strings.write_byte(b, c)
			case '\b':
				strings.write_string(b, `\b`)
			case '\f':
				strings.write_string(b, `\f`)
			case '\n':
				strings.write_string(b, `\n`)
			case '\r':
				strings.write_string(b, `\r`)
			case '\t':
				strings.write_string(b, `\t`)
			case 0 ..< 0x20, '<', '>', '&':
				fmt.sbprintf(b, `\u%04x`, c)
			case:
				strings.write_byte(b, c)
			}
			continue
		}
		r, size := utf8.decode_rune_in_string(text[i:])
		switch {
		case r == utf8.RUNE_ERROR && size == 1:
			strings.write_string(b, `\ufffd`)
		case r == 0x2028 || r == 0x2029:
			fmt.sbprintf(b, `\u%04x`, int(r))
		case:
			strings.write_string(b, text[i:i + size])
		}
		i += size
	}
	strings.write_byte(b, '"')
}
