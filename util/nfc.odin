// Unicode normalization form C, for project names: two spellings of "café" are one project (engram norm.NFC).
package util

import "core:slice"
import "core:strings"

NFC_Pair :: struct {
	composed, first, second: rune,
	composes:                bool,
}

NFC_Class_Run :: struct {
	first, last: rune,
	class:       u8,
}

@(private = "file")
HANGUL_S :: rune(0xac00)
@(private = "file")
HANGUL_L :: rune(0x1100)
@(private = "file")
HANGUL_V :: rune(0x1161)
@(private = "file")
HANGUL_T :: rune(0x11a7)
@(private = "file")
HANGUL_VT :: 21 * 28
@(private = "file")
HANGUL_COUNT :: 19 * HANGUL_VT

// NFC returns text in normalization form C, the text itself when nothing in it can change.
NFC :: proc(text: string, allocator := context.allocator) -> string {
	plain := true
	for r in text {
		// Nothing below the first combining mark decomposes for good or combines.
		if r >= 0x300 {
			plain = false
			break
		}
	}
	if plain {
		return text
	}

	runes := make([dynamic]rune, context.temp_allocator)
	for r in text {
		decompose(&runes, r)
	}
	// Marks after a starter go by class, equal ones in the order they came.
	for i := 0; i < len(runes); {
		if combining_class(runes[i]) == 0 {
			i += 1
			continue
		}
		j := i
		for j < len(runes) && combining_class(runes[j]) != 0 {
			j += 1
		}
		slice.stable_sort_by(runes[i:j], proc(a, b: rune) -> bool {
			return combining_class(a) < combining_class(b)
		})
		i = j
	}

	out := make([dynamic]rune, 0, len(runes), context.temp_allocator)
	starter := -1
	last_class := u8(0)
	for r in runes {
		class := combining_class(r)
		// A mark reaches the starter when no mark of its class or a higher one is between them.
		if starter >= 0 && (starter == len(out) - 1 || last_class < class) {
			if composed, ok := compose(out[starter], r); ok {
				out[starter] = composed
				continue
			}
		}
		if class == 0 {
			starter = len(out)
		}
		last_class = class
		append(&out, r)
	}

	b := strings.builder_make(allocator)
	for r in out {
		strings.write_rune(&b, r)
	}
	return strings.to_string(b)
}

@(private = "file")
combining_class :: proc(r: rune) -> u8 {
	if r < NFC_CLASSES[0].first {
		return 0
	}
	lo, hi := 0, len(NFC_CLASSES)
	for lo < hi {
		mid := (lo + hi) / 2
		run := NFC_CLASSES[mid]
		switch {
		case r < run.first:
			hi = mid
		case r > run.last:
			lo = mid + 1
		case:
			return run.class
		}
	}
	return 0
}

@(private = "file")
decompose :: proc(out: ^[dynamic]rune, r: rune) {
	if s := r - HANGUL_S; s >= 0 && s < HANGUL_COUNT {
		append(out, HANGUL_L + s / HANGUL_VT, HANGUL_V + (s % HANGUL_VT) / 28)
		if t := s % 28; t != 0 {
			append(out, HANGUL_T + t)
		}
		return
	}
	if i, found := slice.binary_search_by(NFC_PAIRS[:], r, proc(p: NFC_Pair, r: rune) -> slice.Ordering {
		return slice.cmp(p.composed, r)
	}); found {
		decompose(out, NFC_PAIRS[i].first)
		decompose(out, NFC_PAIRS[i].second)
		return
	}
	if i, found := slice.binary_search_by(NFC_SINGLES[:], r, proc(s: [2]rune, r: rune) -> slice.Ordering {
		return slice.cmp(s[0], r)
	}); found {
		decompose(out, NFC_SINGLES[i][1])
		return
	}
	append(out, r)
}

@(private = "file")
compose :: proc(a, b: rune) -> (rune, bool) {
	if l := a - HANGUL_L; l >= 0 && l < 19 {
		if v := b - HANGUL_V; v >= 0 && v < 21 {
			return HANGUL_S + (l * 21 + v) * 28, true
		}
		return 0, false
	}
	if s := a - HANGUL_S; s >= 0 && s < HANGUL_COUNT && s % 28 == 0 {
		if t := b - HANGUL_T; t > 0 && t < 28 {
			return a + t, true
		}
		return 0, false
	}
	// Project names are short: a scan of the pairs is enough.
	for p in NFC_PAIRS {
		if p.composes && p.first == a && p.second == b {
			return p.composed, true
		}
	}
	return 0, false
}
