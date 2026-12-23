// What goes along with an observation: its relations to others and its earlier versions.
package store

import "core:fmt"
import "core:strings"

// One relation seen from an observation: the other end, by its number and title.
Annotation :: struct {
	kind:            string `json:"kind"`, // supersedes, superseded_by, conflicts or pending
	relation_id:     string `json:"relation_id"`,
	observation_id:  i64    `json:"observation_id"`, // 0 when it is gone
	title:           string `json:"title"`,
}

// AnnotateObservations finds the verdicts that change how each observation should be read, and the pending ones, by
// sync id (engram GetRelationsForObservations, as mem_search shows them). Judged relations that only say two
// observations are related, compatible or scoped are not among them, nor orphaned ones.
AnnotateObservations :: proc(s: ^STORE, sync_ids: []string) -> (map[string][dynamic]Annotation, string) {
	out := make(map[string][dynamic]Annotation)
	for sync_id in sync_ids {
		if sync_id == "" || sync_id in out {
			continue
		}
		rows, err := query(s, `
			SELECT r.sync_id, r.relation, r.judgment_status, r.source_id = ?1,
			       ifnull(other.id, 0), CASE WHEN other.id IS NULL OR other.deleted_at IS NOT NULL OR other.title = '' THEN 'deleted' ELSE other.title END
			FROM memory_relations r
			LEFT JOIN observations other ON other.sync_id = CASE WHEN r.source_id = ?1 THEN r.target_id ELSE r.source_id END
			WHERE (r.source_id = ?1 OR r.target_id = ?1)
			  AND (r.judgment_status = 'pending' OR (r.judgment_status = 'judged' AND r.relation IN ('supersedes', 'conflicts_with')))
			ORDER BY r.id`, sync_id)
		if err != "" {
			return out, err
		}
		if len(rows) == 0 {
			continue
		}
		list := make([dynamic]Annotation)
		for row in rows {
			kind := "conflicts"
			switch {
			case row[2] == JUDGMENT_PENDING:
				kind = "pending"
			case row[1] == RELATION_SUPERSEDES:
				kind = "supersedes" if row[3] == "1" else "superseded_by"
			}
			append(&list, Annotation{kind, row[0], i64(atoi(row[4])), row[5]})
		}
		out[sync_id] = list
	}
	return out, ""
}

AnnotationText :: proc(a: Annotation) -> string {
	if a.kind == "pending" {
		return fmt.aprintf("conflict: contested by #%d (pending)", a.observation_id)
	}
	return fmt.aprintf("%s: #%d (%s)", a.kind, a.observation_id, strings.trim_space(a.title))
}

// ─── Versions ───────────────────────────────────────────────────────────────

VERSION_PAGE :: 50

Observation_Version :: struct {
	version:    int    `json:"version"`,
	title:      string `json:"title"`,
	content:    string `json:"content"`,
	created_at: string `json:"created_at"`, // when a later save or update replaced it
}

Version_Page :: struct {
	history:           []Observation_Version `json:"history"`,
	version_count:     int                   `json:"version_count"`,
	history_truncated: bool                  `json:"history_truncated,omitempty"`,
	history_cursor:    int                   `json:"history_cursor,omitempty"`, // for the page before this one
}

// GetObservationVersions gives the newest VERSION_PAGE versions before cursor, oldest first; cursor 0 starts from the
// last one (engram GetObservationVersionPage). The current text is not a version.
GetObservationVersions :: proc(s: ^STORE, id: i64, cursor: int) -> (page: Version_Page, err: string) {
	page.version_count, err = query_int(s, "SELECT COUNT(*) FROM observation_versions WHERE observation_id = ?", id)
	if err != "" {
		return
	}
	rows, qerr := query(s, `
		SELECT version, ifnull(title, ''), content, ifnull(created_at, '') FROM observation_versions
		WHERE observation_id = ?1 AND (?2 = 0 OR version < ?2) ORDER BY version DESC LIMIT ?3`, id, cursor, VERSION_PAGE + 1)
	if qerr != "" {
		return page, qerr
	}
	n := min(len(rows), VERSION_PAGE)
	page.history = make([]Observation_Version, n)
	for row, i in rows[:n] {
		page.history[n - 1 - i] = {atoi(row[0]), row[1], row[2], row[3]}
	}
	if len(rows) > VERSION_PAGE {
		page.history_truncated = true
		page.history_cursor = page.history[0].version
	}
	return page, ""
}
