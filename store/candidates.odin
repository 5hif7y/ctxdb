// Conflict candidates: observations that may speak of the same thing as another one.
package store

import "core:slice"
import "core:strconv"
import "core:strings"
import "core:unicode"

import "../util"

DEFAULT_CANDIDATES :: 3

Candidate :: struct {
	id:          i64    `json:"id"`,
	sync_id:     string `json:"sync_id"`,
	title:       string `json:"title"`,
	type:        string `json:"type"`,
	topic_key:   string `json:"topic_key,omitempty"`,
	score:       f64    `json:"score"`,
	judgment_id: string `json:"judgment_id,omitempty"`, // the pending relation, when one was recorded
}

// candidate_terms are the quoted FTS phrases of a title; a document that has any of them is a candidate.
candidate_terms :: proc(title: string) -> []string {
	out := make([dynamic]string)
	for word in strings.fields(title, context.temp_allocator) {
		w := strings.trim(word, `"`)
		if w == "" {
			continue
		}
		escaped, _ := strings.replace_all(w, `"`, `""`)
		phrase := cat(`"`, escaped, `"`)
		if !slice.contains(out[:], phrase) {
			append(&out, phrase)
		}
	}
	return out[:]
}

// FindCandidates looks for observations of the same project and scope whose title or topic says they are about what
// the saved one is about, best match first, without those already judged against it (engram FindCandidates with
// RequireSaveRelevance). With record, each becomes a pending relation, whose id is the candidate's judgment_id.
FindCandidates :: proc(s: ^STORE, saved: Observation, limit: int, record: bool) -> ([]Candidate, string) {
	if verr := util.ValidateFTSQueryLength(saved.title); verr != "" {
		return nil, verr
	}
	terms := candidate_terms(saved.title)
	if len(terms) == 0 {
		return nil, ""
	}
	rows, err := query(s, `
		SELECT o.id, ifnull(o.sync_id, ''), o.title, o.type, ifnull(o.topic_key, ''), CAST(fts.rank AS TEXT)
		FROM observations_fts fts
		CROSS JOIN observations o ON o.id = fts.rowid
		WHERE observations_fts MATCH ?1 AND o.id != ?2 AND o.deleted_at IS NULL
		  AND ifnull(o.project, '') = ?4 AND o.scope = ?5
		  AND NOT EXISTS (
			SELECT 1 FROM memory_relations r
			WHERE ((r.source_id = ?3 AND r.target_id = o.sync_id) OR (r.source_id = o.sync_id AND r.target_id = ?3))
			  AND r.judgment_status = 'judged')
		ORDER BY fts.rank`, strings.join(terms, " OR "), saved.id, saved.sync_id, saved.project, saved.scope)
	if err != "" {
		return nil, err
	}
	source_terms := relevant_terms(saved.title)
	out := make([dynamic]Candidate)
	for row in rows {
		if len(out) >= limit {
			break
		}
		if !(saved.topic_key != "" && saved.topic_key == row[4]) && !titles_related(source_terms, row[2]) {
			continue
		}
		c := Candidate{id = i64(atoi(row[0])), sync_id = row[1], title = row[2], type = row[3], topic_key = row[4], score = parse_score(row[5])}
		if record {
			exists, eerr := relation_pair_exists(s, saved.sync_id, c.sync_id)
			if eerr != "" {
				return out[:], eerr
			}
			if exists {
				continue
			}
			judgment_id, ierr := insert_pending_relation(s, saved.sync_id, c.sync_id)
			if ierr != "" {
				return out[:], ierr
			}
			c.judgment_id = judgment_id
		}
		append(&out, c)
	}
	return out[:], ""
}

@(private = "file")
parse_score :: proc(text: string) -> f64 {
	value, _ := strconv.parse_f64(text)
	return value
}

// The words of a title that tell its subject: letters, digits, '+' and '#' (C++ is not C#), without the connectives
// and the verbs every change has (engram saveCandidateTerms).
@(private = "file")
relevant_terms :: proc(title: string) -> []string {
	STOP :: []string{"a", "an", "the", "and", "or", "for", "to", "of", "in", "on", "with", "from", "by", "at", "as", "is", "are", "be", "was", "were", "we", "it", "this", "that", "use", "used", "using", "add", "added", "update", "updated", "fix", "fixed", "implement", "implemented"}
	words := strings.fields_proc(strings.to_lower(title), proc(r: rune) -> bool {
		return !unicode.is_letter(r) && !unicode.is_digit(r) && r != '+' && r != '#'
	})
	out := make([dynamic]string)
	for word in words {
		has_letter := false
		for r in word {
			has_letter ||= unicode.is_letter(r) || unicode.is_digit(r)
		}
		if has_letter && !slice.contains(STOP, word) && !slice.contains(out[:], word) {
			append(&out, word)
		}
	}
	return out[:]
}

// Two shared words make two titles related; a title of a single word needs exactly that word.
@(private = "file")
titles_related :: proc(source: []string, title: string) -> bool {
	target := relevant_terms(title)
	if len(source) == 1 {
		return len(target) == 1 && target[0] == source[0]
	}
	shared := 0
	for word in target {
		if slice.contains(source, word) {
			shared += 1
		}
	}
	return shared >= 2
}
