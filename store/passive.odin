// Passive learning extraction from agent output.
package store

import "core:strings"

import "../project"
import "../sqlite"
import "../util"

Passive_Capture_Params :: struct {
	session_id: string,
	content:    string,
	project:    string,
	source:     string,
}

Passive_Capture_Result :: struct {
	extracted:  int `json:"extracted"`,
	saved:      int `json:"saved"`,
	duplicates: int `json:"duplicates"`,
}

MIN_LEARNING_LENGTH :: 20
MIN_LEARNING_WORDS :: 4

// ExtractLearnings returns the items under the last "## Key Learnings" or "## Aprendizajes" heading that has any,
// numbered ones or, without them, bullets (engram ExtractLearnings).
ExtractLearnings :: proc(text: string) -> []string {
	lines := strings.split_lines(text)
	defer delete(lines)
	#reverse for line, header in lines {
		if !is_learning_header(line) {
			continue
		}
		end := header + 1
		for end < len(lines) && heading_level(lines[end]) == 0 {
			end += 1
		}
		for parse in ([]proc(line: string) -> (string, bool){parse_numbered_item, parse_bullet_item}) {
			items := make([dynamic]string)
			for candidate in lines[header + 1:end] {
				item := parse(candidate) or_continue
				cleaned := clean_markdown(item)
				if len(cleaned) >= MIN_LEARNING_LENGTH && len(strings.fields(cleaned)) >= MIN_LEARNING_WORDS {
					append(&items, cleaned)
				}
			}
			if len(items) > 0 {
				return exact_slice(items)
			}
			delete(items)
		}
	}
	return nil
}

// 1 to 3 for a heading of that many hashes at the start of the line and a space, 0 for anything else.
@(private = "file")
heading_level :: proc(line: string) -> int {
	hashes := 0
	for hashes < len(line) && line[hashes] == '#' {
		hashes += 1
	}
	return hashes if hashes >= 1 && hashes <= 3 && hashes < len(line) && line[hashes] == ' ' else 0
}

@(private = "file")
is_learning_header :: proc(line: string) -> bool {
	hashes := strings.trim_left(line, "#")
	level := len(line) - len(hashes)
	if (level != 2 && level != 3) || hashes == "" || !strings.is_space(rune(hashes[0])) {
		return false
	}
	words := strings.fields(strings.to_lower(hashes, context.temp_allocator), context.temp_allocator)
	name := strings.trim_suffix(strings.join(words, " ", context.temp_allocator), ":")
	switch name {
	case "key learnings", "key learning", "learnings", "learning", "aprendizajes", "aprendizajes clave":
		return true
	}
	return false
}

@(private = "file")
parse_numbered_item :: proc(line: string) -> (string, bool) {
	rest := strings.trim_left_space(line)
	digits := 0
	for digits < len(rest) && rest[digits] >= '0' && rest[digits] <= '9' {
		digits += 1
	}
	if digits == 0 || digits + 1 >= len(rest) || (rest[digits] != '.' && rest[digits] != ')') || !strings.is_space(rune(rest[digits + 1])) {
		return "", false
	}
	item := strings.trim_space(rest[digits + 1:])
	return item, item != ""
}

@(private = "file")
parse_bullet_item :: proc(line: string) -> (string, bool) {
	rest := strings.trim_left_space(line)
	if len(rest) < 2 || (rest[0] != '-' && rest[0] != '*') || !strings.is_space(rune(rest[1])) {
		return "", false
	}
	item := strings.trim_space(rest[1:])
	return item, item != ""
}

// Bold, code and italics without their marks; a mark with no partner is text.
@(private = "file")
clean_markdown :: proc(text: string) -> string {
	out := text
	for mark in ([]string{"**", "`", "*"}) {
		out = strip_marks(out, mark)
	}
	return strings.join(strings.fields(out), " ")
}

@(private = "file")
strip_marks :: proc(text, mark: string) -> string {
	b := strings.builder_make()
	rest := text
	for {
		open := strings.index(rest, mark)
		if open < 0 {
			break
		}
		inner := rest[open + len(mark):]
		// What is between two marks has none of the mark's characters.
		close := strings.index_byte(inner, mark[0])
		if close <= 0 || !strings.has_prefix(inner[close:], mark) {
			strings.write_string(&b, rest[:open + 1])
			rest = rest[open + 1:]
			continue
		}
		strings.write_string(&b, rest[:open])
		strings.write_string(&b, inner[:close])
		rest = inner[close + len(mark):]
	}
	strings.write_string(&b, rest)
	return strings.to_string(b)
}

// PassiveCapture saves each learning in the text that its project does not already hold, as an observation of type
// "passive" that names its source (engram PassiveCapture).
PassiveCapture :: proc(s: ^STORE, p: Passive_Capture_Params) -> (Passive_Capture_Result, string) {
	project_name, _ := util.NormalizeProject(p.project)
	learnings := ExtractLearnings(p.content)
	defer delete(learnings)
	result := Passive_Capture_Result{extracted = len(learnings)}
	if len(learnings) == 0 {
		return result, ""
	}
	// The org of the directory the session was started in, as a save from there would have.
	org := ""
	if session, err := GetSession(s, p.session_id); err == "" && strings.trim_space(session.directory) != "" {
		org = project.ConfigOrg(session.directory)
	}
	for learning in learnings {
		exists, err := observation_hash_exists(s, util.HashNormalized(learning), project_name)
		if err != "" {
			return result, err
		}
		if exists {
			result.duplicates += 1
			continue
		}
		title := cat(util.CutBytes(learning, 60), "...") if len(learning) > 60 else learning
		if _, aerr := AddObservation(s, AddObservationParams{
			session_id = p.session_id,
			type = "passive",
			title = title,
			content = learning,
			tool_name = p.source,
			project = project_name,
			scope = "project",
			org = org,
		}); aerr != "" {
			return result, aerr
		}
		result.saved += 1
	}
	return result, ""
}

@(private = "file")
observation_hash_exists :: proc(s: ^STORE, norm_hash, project_name: string) -> (bool, string) {
	stmt, err := sqlite.prepare(s.db, `
		SELECT 1 FROM observations
		WHERE normalized_hash = ? AND ifnull(project,'') = ifnull(?, '') AND deleted_at IS NULL
		LIMIT 1`)
	if err != "" {
		return false, err
	}
	defer sqlite.finalize(&stmt)
	_ = sqlite.bind_text(&stmt, 1, norm_hash)
	_ = bind_nullable(&stmt, 2, project_name)
	has, serr := sqlite.step(&stmt)
	if serr != "" {
		return false, serr
	}
	return has, ""
}
