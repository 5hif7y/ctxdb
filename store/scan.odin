// The conflict scan: one page of observations at a time, and what each may contradict.
package store

import "core:fmt"
import "core:slice"
import "core:strings"

import "../util"

SCAN_PAGE :: 100 // the most observations one scan looks at (engram DefaultScanLimit)
SCAN_CANDIDATES :: 10 // for each of them

Scan_Options :: struct {
	project: string, // "" is every project
	since:   string, // observations created from this UTC time on; "" is all
	limit:   int,    // of the page: 0 or more than SCAN_PAGE is SCAN_PAGE
	cursor:  i64,    // start after this observation
}

Scan_Observation :: struct {
	id:                            i64,
	sync_id, title, project, scope: string,
}

// A pair to look at: an observation of the page and one that shares words with its title.
Scan_Pair :: struct {
	source, target: Scan_Observation,
	score:          int, // of the source's title words that the target has
	related:        bool, // a relation between them exists already, judged or not
}

Scan_Page :: struct {
	inspected:   int,
	pairs:       []Scan_Pair, // by source, best first; each pair once
	next_cursor: i64, // where the next page starts, 0 on the last one
}

// ScanPage walks the live observations by id and finds, for each, the ones of the same project and scope that have any
// word of its title, most words first (engram ScanProject and scanCandidateBatch). Each word is looked up once for the
// whole page. Pairs already judged are left out. Nothing is written.
ScanPage :: proc(s: ^STORE, o: Scan_Options) -> (page: Scan_Page, err: string) {
	project_name, _ := util.NormalizeProject(o.project)
	limit := o.limit if o.limit > 0 && o.limit < SCAN_PAGE else SCAN_PAGE
	rows, qerr := query(s, `
		SELECT id, ifnull(sync_id, ''), title, ifnull(project, ''), scope FROM observations
		WHERE deleted_at IS NULL AND id > ?1 AND (?2 = '' OR LOWER(project) = ?2) AND (?3 = '' OR julianday(created_at) >= julianday(?3))
		ORDER BY id LIMIT ?4`, o.cursor, project_name, o.since, limit + 1)
	if qerr != "" {
		return {}, qerr
	}
	if len(rows) > limit {
		rows = rows[:limit]
		page.next_cursor = i64(atoi(rows[limit - 1][0]))
	}
	sources := make([]Scan_Observation, len(rows))
	for r, i in rows {
		sources[i] = {i64(atoi(r[0])), r[1], r[2], r[3], r[4]}
		if verr := util.ValidateFTSQueryLength(r[2]); verr != "" {
			return {}, fmt.aprintf("observation #%s: %s", r[0], verr)
		}
	}
	page.inspected = len(sources)

	matches := make(map[string][]i64)
	known := make(map[i64]Scan_Observation)
	defer delete(matches)
	defer delete(known)
	for source in sources {
		for term in candidate_terms(source.title) {
			if term in matches {
				continue
			}
			found, ferr := query(s, "SELECT rowid FROM observations_fts WHERE observations_fts MATCH ?", term)
			if ferr != "" {
				return {}, ferr
			}
			ids := make([]i64, len(found))
			for r, i in found {
				ids[i] = i64(atoi(r[0]))
				known[ids[i]] = {}
			}
			matches[term] = ids
		}
	}
	if err = load_scan_observations(s, &known); err != "" {
		return {}, err
	}

	pairs := make([dynamic]Scan_Pair)
	seen := make(map[[2]i64]bool)
	defer delete(seen)
	for source in sources {
		scores := make(map[i64]int)
		defer delete(scores)
		for term in candidate_terms(source.title) {
			for id in matches[term] {
				o := known[id]
				if id != source.id && o.id == id && o.project == source.project && o.scope == source.scope {
					scores[id] += 1
				}
			}
		}
		related, judged, rerr := relations_of(s, source.sync_id)
		if rerr != "" {
			return {}, rerr
		}
		mine := make([dynamic]Scan_Pair, context.temp_allocator)
		for id, score in scores {
			if target := known[id]; !judged[target.sync_id] {
				append(&mine, Scan_Pair{source, target, score, related[target.sync_id]})
			}
		}
		slice.sort_by(mine[:], proc(a, b: Scan_Pair) -> bool {
			return a.score > b.score if a.score != b.score else a.target.id < b.target.id
		})
		for pair in mine[:min(len(mine), SCAN_CANDIDATES)] {
			key := [2]i64{min(source.id, pair.target.id), max(source.id, pair.target.id)}
			if !seen[key] {
				seen[key] = true
				append(&pairs, pair)
			}
		}
	}
	page.pairs = pairs[:]
	return page, ""
}

// Fills in the live observations among the ids; the others stay zero.
@(private = "file")
load_scan_observations :: proc(s: ^STORE, known: ^map[i64]Scan_Observation) -> string {
	ids := make([dynamic]i64, 0, len(known), context.temp_allocator)
	for id in known {
		append(&ids, id)
	}
	slice.sort(ids[:])
	CHUNK :: 500
	for start := 0; start < len(ids); start += CHUNK {
		b := strings.builder_make(context.temp_allocator)
		for id, i in ids[start:min(start + CHUNK, len(ids))] {
			fmt.sbprintf(&b, "%s%d", "," if i > 0 else "", id)
		}
		rows, err := query(s, fmt.tprintf("SELECT id, ifnull(sync_id, ''), title, ifnull(project, ''), scope FROM observations WHERE deleted_at IS NULL AND sync_id <> '' AND id IN (%s)", strings.to_string(b)))
		if err != "" {
			return err
		}
		for r in rows {
			id := i64(atoi(r[0]))
			known[id] = {id, r[1], r[2], r[3], r[4]}
		}
	}
	return ""
}

@(private = "file")
relations_of :: proc(s: ^STORE, sync_id: string) -> (related, judged: map[string]bool, err: string) {
	rows, qerr := query(s, `
		SELECT CASE WHEN source_id = ?1 THEN ifnull(target_id, '') ELSE ifnull(source_id, '') END, judgment_status
		FROM memory_relations WHERE source_id = ?1 OR target_id = ?1`, sync_id)
	for r in rows {
		related[r[0]] = true
		if r[1] == JUDGMENT_JUDGED {
			judged[r[0]] = true
		}
	}
	return related, judged, qerr
}

// AddPendingRelation records a pair for someone to judge.
AddPendingRelation :: proc(s: ^STORE, pair: Scan_Pair) -> string {
	_, err := insert_pending_relation(s, pair.source.sync_id, pair.target.sync_id)
	return err
}
