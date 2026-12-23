// Text and identity helpers shared by the store, CLI, and MCP surfaces.
package util

import "core:crypto"
import "core:crypto/sha2"
import "core:encoding/endian"
import "core:encoding/hex"
import "core:fmt"
import "core:strings"
import "core:unicode/utf8"

// ctxdb's version, in the CLI, the MCP handshake and the HTTP API.
VERSION :: "0.2.0"

cat :: proc(parts: ..string) -> string {
	return strings.concatenate(parts)
}

// NormalizeProject applies Engram's canonical project-name normalization (CanonicalizeProjectName): NFC, lowercase,
// trim, NFC again, and single '-' and '_'.
NormalizeProject :: proc(project: string) -> (normalized: string, warning: string) {
	if project == "" {
		return "", ""
	}
	n := NFC(strings.trim_space(strings.to_lower(NFC(project))))
	for strings.contains(n, "--") {
		n, _ = strings.replace_all(n, "--", "-")
	}
	for strings.contains(n, "__") {
		n, _ = strings.replace_all(n, "__", "_")
	}
	if n == project {
		return n, ""
	}
	return n, cat("project name normalized: ", project, " -> ", n)
}

// ValidateProjectName is engram's normalizeProjectName: the canonical form of a name someone gave, or why it is not
// one: blank, a path, or with control characters.
ValidateProjectName :: proc(name: string) -> (normalized: string, reason: string) {
	trimmed := strings.trim_space(name)
	if trimmed == "" {
		return "", "project is required"
	}
	if strings.contains_any(trimmed, `/\`) {
		return "", "project must be a name, not a path"
	}
	for r in trimmed {
		if r < 0x20 || r == 0x7f {
			return "", "project contains control characters"
		}
	}
	normalized, _ = NormalizeProject(trimmed)
	return normalized, ""
}

NormalizeScope :: proc(scope: string) -> string {
	v := strings.to_lower(strings.trim_space(scope))
	switch v {
	case "personal", "global":
		return v
	case:
		return "project"
	}
}

NormalizeTopicKey :: proc(topic: string) -> string {
	v := strings.to_lower(strings.trim_space(topic))
	if v == "" {
		return ""
	}
	v = strings.join(strings.fields(v), "-")
	if len(v) > 120 {
		v = v[:120]
	}
	return v
}

private_open :: "<private>"
private_close :: "</private>"

// StripPrivateTags removes <private>...</private> sections (case-insensitive,
// multiline) replacing each complete section with [REDACTED]. An unterminated
// opening tag is left untouched, matching the Go implementation's regex.
StripPrivateTags :: proc(s: string) -> string {
	b := strings.builder_make()
	defer strings.builder_destroy(&b)

	rest := s
	for len(rest) > 0 {
		open := index_ci(rest, private_open)
		if open < 0 {
			strings.write_string(&b, rest)
			break
		}
		strings.write_string(&b, rest[:open])
		after_open := rest[open + len(private_open):]
		close := index_ci(after_open, private_close)
		if close < 0 {
			// Unterminated tag: keep the original text from the tag onward.
			strings.write_string(&b, rest[open:])
			break
		}
		strings.write_string(&b, "[REDACTED]")
		rest = after_open[close + len(private_close):]
	}
	return strings.clone(strings.trim_space(strings.to_string(b)))
}

// index_ci returns the byte index of needle in haystack using ASCII
// case-folding, or -1 when absent.
index_ci :: proc(haystack, needle: string) -> int {
	if len(needle) == 0 {
		return 0
	}
	if len(haystack) < len(needle) {
		return -1
	}
	for i in 0 ..= len(haystack) - len(needle) {
		ok := true
		for j in 0 ..< len(needle) {
			a := haystack[i + j]
			b := needle[j]
			if a >= 'A' && a <= 'Z' {
				a += 'a' - 'A'
			}
			if b >= 'A' && b <= 'Z' {
				b += 'a' - 'A'
			}
			if a != b {
				ok = false
				break
			}
		}
		if ok {
			return i
		}
	}
	return -1
}

MAX_OBSERVATION_LENGTH :: 50000
TRUNCATION_MARKER :: "... [truncated]"

// TruncateContent caps content at max bytes without splitting a UTF-8 rune.
TruncateContent :: proc(content: string, max: int = MAX_OBSERVATION_LENGTH) -> (result: string, truncated: bool) {
	if len(content) <= max {
		return content, false
	}
	return cat(CutBytes(content, max), TRUNCATION_MARKER), true
}

// CutBytes is the longest start of text within max bytes that does not split a character.
CutBytes :: proc(text: string, max: int) -> string {
	if len(text) <= max {
		return text
	}
	end := max
	for end > 0 && !utf8.rune_start(text[end]) {
		end -= 1
	}
	return text[:end]
}

// TruncateRunes returns at most max runes, appending "..." when shortened.
TruncateRunes :: proc(s: string, max: int) -> string {
	if max <= 0 {
		return ""
	}
	count := 0
	for _, byte_index in s {
		if count == max {
			return cat(s[:byte_index], "...")
		}
		count += 1
	}
	return s
}

// HashNormalized implements the exact-dedupe hash: lowercase, collapse all
// whitespace runs to one space, SHA-256, lowercase hex.
HashNormalized :: proc(content: string) -> string {
	return Sha256Hex(strings.to_lower(strings.join(strings.fields(content), " ")))
}

// NewSyncID returns prefix-<16 lowercase hex chars>.
NewSyncID :: proc(prefix: string) -> string {
	buf: [8]u8
	crypto.rand_bytes(buf[:])
	encoded, _ := hex.encode(buf[:])
	return cat(prefix, "-", string(encoded))
}

// SplitSearchTerms mirrors Engram's search term tokenization: split on
// whitespace, trim surrounding double quotes, drop empty terms.
SplitSearchTerms :: proc(query: string) -> [dynamic]string {
	fields := strings.fields(query)
	defer delete(fields)
	out := make([dynamic]string, 0, len(fields))
	for f in fields {
		t := strings.trim(f, `"`)
		if t != "" {
			append(&out, t)
		}
	}
	return out
}

// SanitizeFTS quotes each term so FTS5 treats operators as literal text.
SanitizeFTS :: proc(query: string) -> string {
	words := strings.fields(query)
	for i in 0 ..< len(words) {
		w := strings.trim(words[i], `"`)
		w, _ = strings.replace_all(w, `"`, `""`)
		words[i] = cat(`"`, w, `"`)
	}
	return strings.join(words, " ")
}

// HasShortFTSTerm reports whether any term is too short for trigram FTS.
HasShortFTSTerm :: proc(query: string) -> bool {
	terms := SplitSearchTerms(query)
	defer delete(terms)
	for term in terms {
		if utf8.rune_count_in_string(term) < 3 {
			return true
		}
	}
	return false
}

// The most an FTS query may be (engram 5cde7fd): 65536 raw bytes, and 768 terms where a short term sends it to the
// LIKE fallback, below where SQLite was seen to fail (990 terms) with headroom.
MAX_FTS_QUERY_BYTES :: 65_536
MAX_FTS_SHORT_TERM_QUERY_TERMS :: 768

// ValidateFTSQueryLength refuses a query over MAX_FTS_QUERY_BYTES with engram's message; "" when it fits.
ValidateFTSQueryLength :: proc(query: string) -> string {
	if len(query) > MAX_FTS_QUERY_BYTES {
		return fmt.tprintf("fts query too large: got %d bytes; maximum is %d bytes; shorten the query and retry", len(query), MAX_FTS_QUERY_BYTES)
	}
	return ""
}

// ValidateShortTermFTSQuery refuses a LIKE-fallback query of more than MAX_FTS_SHORT_TERM_QUERY_TERMS terms.
ValidateShortTermFTSQuery :: proc(query: string) -> string {
	terms := SplitSearchTerms(query)
	defer delete(terms)
	if len(terms) > MAX_FTS_SHORT_TERM_QUERY_TERMS {
		return fmt.tprintf("fts query too large: got %d terms; maximum is %d terms for short-term search; shorten the query and retry", len(terms), MAX_FTS_SHORT_TERM_QUERY_TERMS)
	}
	return ""
}

// EscapeLike escapes a term for a LIKE ... ESCAPE '\' pattern.
EscapeLike :: proc(term: string) -> string {
	t, _ := strings.replace_all(term, `\`, `\\`)
	t, _ = strings.replace_all(t, `%`, `\%`)
	out, _ := strings.replace_all(t, `_`, `\_`)
	return out
}

// ObservationFingerprint is the v1 canonical replay fingerprint used by
// observation_save_operations. It matches Engram's Go implementation:
// SHA-256 over length-prefixed fields in a fixed order.
ObservationFingerprint :: proc(
	session_id, typ, title, content, tool_name, project, scope, topic_key: string,
) -> string {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	length: [8]u8
	for value in ([]string{session_id, typ, title, content, tool_name, project, scope, topic_key}) {
		endian.unchecked_put_u64be(length[:], u64(len(value)))
		sha2.update(&ctx, length[:])
		sha2.update(&ctx, transmute([]u8)value)
	}
	digest: [32]u8
	sha2.final(&ctx, digest[:])
	encoded, _ := hex.encode(digest[:])
	return cat("v1:", string(encoded))
}

// Sha256Hex is the SHA-256 of text in lowercase hex.
Sha256Hex :: proc(text: string) -> string {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, transmute([]u8)text)
	digest: [32]u8
	sha2.final(&ctx, digest[:])
	encoded, _ := hex.encode(digest[:])
	return string(encoded)
}

// Sha256Hex8 returns the first eight lowercase hex characters of SHA-256.
Sha256Hex8 :: proc(data: []byte) -> string {
	return Sha256Hex(string(data))[:8]
}
