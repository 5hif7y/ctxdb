// Git-friendly local sync: content-addressed gzipped JSON chunks plus a manifest, in engram's format. Each export
// writes one chunk with what the ones before it do not have; each import applies the chunks this store has not seen.
package syncer

import "core:compress/deflate"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"

import "../store"
import "../util"

cat :: proc(parts: ..string) -> string {
	return strings.concatenate(parts)
}

// From this version on, sessions say how they are owned (engram ownershipModeManifestVersion).
MANIFEST_VERSION :: 2

Manifest :: struct {
	version: int           `json:"version"`,
	chunks:  []Chunk_Entry `json:"chunks"`,
}

Chunk_Entry :: struct {
	id:         string `json:"id"`,
	created_by: string `json:"created_by"`,
	created_at: string `json:"created_at"`,
	sessions:   int    `json:"sessions"`,
	memories:   int    `json:"memories"`,
	prompts:    int    `json:"prompts"`,
}

// Chunk is engram's ChunkData. Relations, deletions and review dates taken away travel as mutations.
Chunk :: struct {
	sessions:      []store.Session            `json:"sessions"`,
	observations:  []store.Backup_Observation `json:"observations"`,
	prompts:       []store.Prompt             `json:"prompts"`,
	mutations:     []Mutation                 `json:"mutations,omitempty"`,
	// "<sync id>:<event>:<key>" of each review date taken away that this chunk carries.
	review_clears: []string                   `json:"review_clears,omitempty"`,
}

Mutation :: struct {
	seq:         i64    `json:"seq"`,
	target_key:  string `json:"target_key"`,
	entity:      string `json:"entity"`, // session, observation, prompt or relation
	entity_key:  string `json:"entity_key"`,
	op:          string `json:"op"`, // upsert or delete
	payload:     string `json:"payload"`, // JSON in a string
	source:      string `json:"source"`,
	project:     string `json:"project"`,
	occurred_at: string `json:"occurred_at"`,
	disposition: string `json:"disposition"`,
}

Export_Options :: struct {
	project:         string, // "" is every project
	// Prompts are what a person typed: they are shared only when asked for (engram).
	include_prompts: bool,
}

Sync_Result :: struct {
	empty:        bool   `json:"empty,omitempty"`,
	chunk_id:     string `json:"chunk_id,omitempty"`,
	sessions:     int    `json:"sessions"`,
	observations: int    `json:"observations"`,
	prompts:      int    `json:"prompts"`,
	relations:    int    `json:"relations"`,
	deletions:    int    `json:"deletions"`,
}

Import_Result :: struct {
	chunks_imported:   int `json:"chunks_imported"`,
	chunks_missing:    int `json:"chunks_missing"`, // named by the manifest, not in the directory
	sessions:          int `json:"sessions"`,
	observations:      int `json:"observations"`,
	prompts:           int `json:"prompts"`,
	relations:         int `json:"relations"`,
	deletions:         int `json:"deletions"`,
	relations_skipped: int `json:"relations_skipped"`, // of observations that did not come
}

Status :: struct {
	manifest_chunks: int `json:"manifest_chunks"`,
	local_chunks:    int `json:"local_chunks"`,
	pending:         int `json:"pending_import"`,
}

// ─── Files ──────────────────────────────────────────────────────────────────

@(private)
join :: proc(parts: ..string) -> string {
	path, _ := filepath.join(parts)
	return path
}

@(private)
chunk_path :: proc(dir, id: string) -> string {
	return join(dir, "chunks", cat(id, ".jsonl.gz"))
}

@(private)
read_manifest :: proc(dir: string) -> (Manifest, string) {
	path := join(dir, "manifest.json")
	if !os.exists(path) {
		return Manifest{version = MANIFEST_VERSION}, ""
	}
	data, err := os.read_entire_file_from_path(path, context.allocator)
	if err != nil {
		return {}, fmt.aprintf("cannot read %s: %s", path, os.error_string(err))
	}
	defer delete(data)
	m: Manifest
	if jerr := json.unmarshal(data, &m); jerr != nil {
		return {}, fmt.aprintf("invalid sync manifest %s", path)
	}
	for entry in m.chunks {
		// An id names a file: nothing but the hex it is made of.
		for c in entry.id {
			if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') {
				return {}, fmt.aprintf("invalid chunk id %q in %s", entry.id, path)
			}
		}
	}
	return m, ""
}

@(private)
write_manifest :: proc(dir: string, manifest: Manifest) -> string {
	data, err := json.marshal(manifest, json.Marshal_Options{pretty = true, use_spaces = true, spaces = 2})
	if err != nil {
		return "cannot encode the sync manifest"
	}
	if werr := os.write_entire_file_from_string(join(dir, "manifest.json"), string(data)); werr != nil {
		return cat("cannot write the sync manifest: ", os.error_string(werr))
	}
	return ""
}

// read_chunk gives found = false for a chunk the manifest names and the directory lacks: git may bring it later.
@(private)
read_chunk :: proc(dir, id: string) -> (chunk: Chunk, found: bool, err: string) {
	path := chunk_path(dir, id)
	if !os.exists(path) {
		return {}, false, ""
	}
	raw, rerr := os.read_entire_file_from_path(path, context.allocator)
	if rerr != nil {
		return {}, false, fmt.aprintf("cannot read chunk %s: %s", id, os.error_string(rerr))
	}
	defer delete(raw)
	text: [dynamic]u8
	defer delete(text)
	if derr := deflate.decompress_gzip(&text, raw); derr != nil {
		return {}, false, fmt.aprintf("cannot decompress chunk %s: %v", id, derr)
	}
	if jerr := json.unmarshal(text[:], &chunk); jerr != nil {
		return {}, false, fmt.aprintf("invalid JSON in chunk %s: %v", id, jerr)
	}
	return chunk, true, ""
}

// ─── What the chunks already say ────────────────────────────────────────────

// History is the last each chunk so far said of every row, in the manifest's order.
@(private)
History :: struct {
	observations: map[string]string, // sync id to the newest time seen, comparable
	sessions:     map[string]store.Session,
	prompts:      map[string]bool,
	relations:    map[string]string,
	deleted:      map[string]bool, // "entity:key", until something brings it back
	review_clear: map[string]bool,
}

@(private)
read_history :: proc(dir: string, manifest: Manifest) -> (h: History, err: string) {
	saw_observation :: proc(h: ^History, sync_id, updated, created: string) {
		at := max(store.ComparableTime(updated), store.ComparableTime(created))
		if known, has := h.observations[sync_id]; !has || at > known {
			h.observations[sync_id] = at
		}
		delete_key(&h.deleted, cat("observation:", sync_id))
	}
	for entry in manifest.chunks {
		chunk, found, cerr := read_chunk(dir, entry.id)
		if cerr != "" {
			return h, cerr
		}
		if !found {
			continue // at worst a row is exported again, which changes nothing
		}
		for sess in chunk.sessions {
			h.sessions[sess.id] = sess
			delete_key(&h.deleted, cat("session:", sess.id))
		}
		for o in chunk.observations {
			saw_observation(&h, o.sync_id, o.updated_at, o.created_at)
			if o.deleted_at != "" {
				h.deleted[cat("observation:", o.sync_id)] = true
			}
		}
		for p in chunk.prompts {
			h.prompts[p.sync_id] = true
		}
		for receipt in chunk.review_clears {
			h.review_clear[receipt] = true
		}
		for m in chunk.mutations {
			key := cat(m.entity, ":", m.entity_key)
			if m.op == "delete" {
				h.deleted[key] = true
				if m.entity == "prompt" {
					h.prompts[m.entity_key] = true
				}
				if m.entity == "observation" {
					h.observations[m.entity_key] = max(h.observations[m.entity_key], store.ComparableTime(m.occurred_at))
				}
				continue
			}
			payload, perr := parse_payload(m)
			if perr != "" {
				return h, fmt.aprintf("chunk %s: %s", entry.id, perr)
			}
			switch m.entity {
			case "session":
				h.sessions[m.entity_key] = {id = m.entity_key, ended_at = text(payload, "ended_at"), summary = text(payload, "summary")}
				delete_key(&h.deleted, key)
			case "observation":
				saw_observation(&h, m.entity_key, text(payload, "updated_at"), text(payload, "created_at"))
			case "prompt":
				h.prompts[m.entity_key] = true
			case "relation":
				h.relations[m.entity_key] = max(h.relations[m.entity_key], store.ComparableTime(text(payload, "updated_at")))
			}
		}
	}
	return h, ""
}

// ─── Export ─────────────────────────────────────────────────────────────────

Export :: proc(s: ^store.STORE, dir: string, options: Export_Options) -> (Sync_Result, string) {
	chunks := join(dir, "chunks")
	if !os.is_dir(chunks) {
		if err := os.make_directory_all(chunks); err != nil {
			return {}, fmt.aprintf("cannot create %s: %s", chunks, os.error_string(err))
		}
	}
	manifest, merr := read_manifest(dir)
	if merr != "" {
		return {}, merr
	}
	history, herr := read_history(dir, manifest)
	if herr != "" {
		return {}, herr
	}
	data, xerr := store.Export(s, options.project)
	if xerr != "" {
		return {}, xerr
	}
	chunk, berr := build_chunk(s, data, &history, options)
	if berr != "" {
		return {}, berr
	}
	result := Sync_Result{sessions = len(chunk.sessions), observations = len(chunk.observations), prompts = len(chunk.prompts)}
	for m in chunk.mutations {
		result.relations += int(m.entity == "relation")
		result.deletions += int(m.op == "delete")
	}
	if len(chunk.sessions) == 0 && len(chunk.observations) == 0 && len(chunk.prompts) == 0 && len(chunk.mutations) == 0 {
		return {empty = true}, ""
	}

	encoded, jerr := json.marshal(chunk)
	if jerr != nil {
		return {}, "cannot encode the sync chunk"
	}
	defer delete(encoded)
	result.chunk_id = util.Sha256Hex8(encoded)
	compressed: [dynamic]u8
	defer delete(compressed)
	if derr := deflate.compress_gzip(&compressed, encoded); derr != nil {
		return {}, fmt.aprintf("cannot compress the sync chunk: %v", derr)
	}
	if werr := os.write_entire_file_from_bytes(chunk_path(dir, result.chunk_id), compressed[:]); werr != nil {
		return {}, cat("cannot write the sync chunk: ", os.error_string(werr))
	}

	listed := false
	for entry in manifest.chunks {
		listed ||= entry.id == result.chunk_id // its file had been lost
	}
	if !listed {
		entries := make([dynamic]Chunk_Entry, 0, len(manifest.chunks) + 1)
		append(&entries, ..manifest.chunks)
		append(&entries, Chunk_Entry{
			id = result.chunk_id,
			created_by = created_by(),
			created_at = rfc3339(store.Now()),
			sessions = result.sessions,
			memories = result.observations,
			prompts = result.prompts,
		})
		manifest.chunks = entries[:]
		manifest.version = max(manifest.version, MANIFEST_VERSION)
		if err := write_manifest(dir, manifest); err != "" {
			return {}, err
		}
	}
	return result, store.RecordSyncedChunk(s, store.SYNC_LOCAL_TARGET, result.chunk_id)
}

@(private)
build_chunk :: proc(s: ^store.STORE, data: store.Export_Data, h: ^History, options: Export_Options) -> (chunk: Chunk, err: string) {
	observations := make([dynamic]store.Backup_Observation)
	prompts := make([dynamic]store.Prompt)
	sessions := make([dynamic]store.Session)
	mutations := make([dynamic]Mutation)
	clears := make([dynamic]string)
	parents := make(map[string]bool) // sessions that something in the chunk refers to
	// Live observations the reader will have, from here or from before: what a relation may join.
	available := make(map[string]bool)

	live := make(map[string]store.Backup_Observation)
	for o in data.observations {
		// A project's chunk is for whoever works on it: personal and global memories stay out (engram).
		if options.project != "" && o.scope != "project" {
			continue
		}
		live[o.sync_id] = o
		seen, known := h.observations[o.sync_id]
		if !known && o.deleted_at != "" {
			continue // no one has it
		}
		if o.deleted_at == "" {
			available[o.sync_id] = true
		}
		if known && max(store.ComparableTime(o.updated_at), store.ComparableTime(o.created_at)) <= seen {
			continue
		}
		append(&observations, o)
		parents[o.session_id] = true
	}
	if options.include_prompts {
		for p in data.prompts {
			if !h.prompts[p.sync_id] {
				append(&prompts, p)
				parents[p.session_id] = true
			}
		}
	}
	for sess in data.sessions {
		shared, known := h.sessions[sess.id]
		news := known && ((sess.ended_at != "" && shared.ended_at == "") || (sess.summary != "" && shared.summary == ""))
		if news || (!known && (parents[sess.id] || options.project == "" || sess.project == options.project)) {
			append(&sessions, sess)
		}
	}

	for r in data.relations {
		if r.judgment_status == store.JUDGMENT_ORPHANED || !available[r.source_id] || !available[r.target_id] {
			continue
		}
		if seen, known := h.relations[r.sync_id]; known && store.ComparableTime(r.updated_at) <= seen {
			continue
		}
		payload: struct {
			sync_id:         string     `json:"sync_id"`,
			source_id:       string     `json:"source_id"`,
			target_id:       string     `json:"target_id"`,
			relation:        string     `json:"relation"`,
			reason:          string     `json:"reason,omitempty"`,
			evidence:        string     `json:"evidence,omitempty"`,
			confidence:      Maybe(f64) `json:"confidence,omitempty"`,
			judgment_status: string     `json:"judgment_status"`,
			marked_by_actor: string     `json:"marked_by_actor,omitempty"`,
			marked_by_kind:  string     `json:"marked_by_kind,omitempty"`,
			marked_by_model: string     `json:"marked_by_model,omitempty"`,
			session_id:      string     `json:"session_id,omitempty"`,
			project:         string     `json:"project"`,
			created_at:      string     `json:"created_at"`,
			updated_at:      string     `json:"updated_at"`,
		} = {r.sync_id, r.source_id, r.target_id, r.relation, r.reason, r.evidence, r.confidence, r.judgment_status, r.marked_by_actor,
			r.marked_by_kind, r.marked_by_model, r.session_id, live[r.source_id].project, r.created_at, r.updated_at}
		append(&mutations, mutation("relation", r.sync_id, "upsert", payload, live[r.source_id].project, r.updated_at))
	}

	// What was deleted for good here and some chunk still says.
	buried, berr := store.query(s, `
		SELECT entity, entity_key, ifnull(session_id, ''), project, deleted_at FROM sync_delete_tombstones
		WHERE active = 1 AND hard_delete = 1 AND entity IN ('observation', 'session') AND (?1 = '' OR project = ?1)
		UNION ALL SELECT 'prompt', sync_id, ifnull(session_id, ''), ifnull(project, ''), deleted_at FROM prompt_tombstones WHERE ?1 = '' OR project = ?1
		ORDER BY 5`, options.project)
	if berr != "" {
		return {}, berr
	}
	for row in buried {
		entity, key := row[0], row[1]
		known := false
		switch entity {
		case "observation":
			known = key in h.observations
		case "session":
			known = key in h.sessions
		case "prompt":
			known = key in h.prompts
		}
		if !known || h.deleted[cat(entity, ":", key)] {
			continue
		}
		payload: struct {
			id:          string `json:"id,omitempty"`,
			sync_id:     string `json:"sync_id,omitempty"`,
			session_id:  string `json:"session_id,omitempty"`,
			project:     string `json:"project"`,
			deleted:     bool   `json:"deleted"`,
			deleted_at:  string `json:"deleted_at"`,
			hard_delete: bool   `json:"hard_delete"`,
		} = {key if entity == "session" else "", key if entity != "session" else "", row[2], row[3], true, row[4], true}
		append(&mutations, mutation(entity, key, "delete", payload, row[3], row[4]))
	}

	// A review date taken away looks in a row like one never set, so the chunk says it.
	events, eerr := store.query(s, "SELECT id, event_key, sync_id FROM review_clear_events ORDER BY id")
	if eerr != "" {
		return {}, eerr
	}
	for row in events {
		receipt := fmt.aprintf("%s:%s:%s", row[2], row[0], row[1])
		o, here := live[row[2]]
		if !here || o.deleted_at != "" || h.review_clear[receipt] {
			continue
		}
		append(&clears, receipt)
		if o.review_after != "" {
			continue // set again since
		}
		append(&mutations, mutation("observation", o.sync_id, "upsert", review_cleared_payload(o), o.project, o.updated_at))
	}
	return {sessions[:], observations[:], prompts[:], mutations[:], clears[:]}, ""
}

@(private)
mutation :: proc(entity, key, op: string, payload: $T, project_name, at: string) -> Mutation {
	encoded, _ := json.marshal(payload)
	return {target_key = "", entity = entity, entity_key = key, op = op, payload = string(encoded), project = project_name, occurred_at = at}
}

// The whole observation with its review date as null: a reader that finds the field absent keeps its own date.
@(private)
review_cleared_payload :: proc(o: store.Backup_Observation) -> json.Value {
	encoded, _ := json.marshal(o)
	defer delete(encoded)
	value, _ := json.parse(encoded, .JSON, true)
	object := value.(json.Object)
	delete_key(&object, "pinned")
	object["review_after"] = nil
	return object
}

// ─── Import ─────────────────────────────────────────────────────────────────

Import :: proc(s: ^store.STORE, dir: string) -> (result: Import_Result, err: string) {
	manifest, merr := read_manifest(dir)
	if merr != "" {
		return {}, merr
	}
	known, kerr := store.GetSyncedChunks(s, store.SYNC_LOCAL_TARGET)
	if kerr != "" {
		return {}, kerr
	}
	defer delete(known)
	// Relations whose observations may come in a later chunk.
	waiting := make([dynamic]store.Backup_Relation)
	for entry in manifest.chunks {
		if known[entry.id] {
			continue
		}
		chunk, found, cerr := read_chunk(dir, entry.id)
		if cerr != "" {
			return result, cerr
		}
		if !found {
			result.chunks_missing += 1
			continue
		}
		Job :: struct {
			chunk:   ^Chunk,
			id:      string,
			result:  ^Import_Result,
			waiting: ^[dynamic]store.Backup_Relation,
		}
		// A chunk goes in whole, together with the note that it did.
		before := result
		if err = store.in_tx(s, Job{&chunk, entry.id, &result, &waiting}, proc(s: ^store.STORE, job: Job) -> string {
			if err := apply_chunk(s, job.chunk, job.result, job.waiting); err != "" {
				return err
			}
			return store.RecordSyncedChunk(s, store.SYNC_LOCAL_TARGET, job.id)
		}); err != "" {
			return before, fmt.aprintf("chunk %s: %s", entry.id, err)
		}
		result.chunks_imported += 1
	}
	for relation in waiting {
		applied, rerr := apply_relation(s, relation, &result)
		if rerr != "" {
			return result, rerr
		}
		result.relations_skipped += int(!applied)
	}
	return result, ""
}

@(private)
apply_chunk :: proc(s: ^store.STORE, chunk: ^Chunk, result: ^Import_Result, waiting: ^[dynamic]store.Backup_Relation) -> string {
	for sess in chunk.sessions {
		if err := apply_session(s, sess, result); err != "" {
			return err
		}
	}
	// A mutation says more than the row of the same observation, so it is the one that counts (engram
	// buildImportMutations).
	said := make(map[string]bool, context.temp_allocator)
	for m in chunk.mutations {
		if m.entity == "observation" {
			said[m.entity_key] = true
		}
	}
	for o in chunk.observations {
		if said[o.sync_id] {
			continue
		}
		if o.deleted_at != "" {
			if err := apply_deletion(s, {entity = "observation", key = o.sync_id, at = o.deleted_at, superseded_by = o.superseded_by_sync_id}, result); err != "" {
				return err
			}
			continue
		}
		if err := apply_observation(s, o, false, result); err != "" {
			return err
		}
	}
	for p in chunk.prompts {
		if err := apply_prompt(s, p, result); err != "" {
			return err
		}
	}
	for m in chunk.mutations {
		if err := apply_mutation(s, m, result, waiting); err != "" {
			return fmt.aprintf("%s %s of %s: %s", m.entity, m.op, m.entity_key, err)
		}
	}
	return ""
}

@(private)
apply_mutation :: proc(s: ^store.STORE, m: Mutation, result: ^Import_Result, waiting: ^[dynamic]store.Backup_Relation) -> string {
	payload: json.Object
	if m.op != "delete" || strings.trim_space(m.payload) != "" {
		err: string
		if payload, err = parse_payload(m); err != "" {
			return err
		}
	}
	project_name := m.project if m.project != "" else text(payload, "project")
	if m.op == "delete" || flag(payload, "deleted") {
		at := text(payload, "deleted_at")
		return apply_deletion(s, {
			entity = m.entity, key = m.entity_key, session_id = text(payload, "session_id"), project = project_name,
			at = at if at != "" else m.occurred_at, hard = flag(payload, "hard_delete"), superseded_by = text(payload, "superseded_by_sync_id"),
		}, result)
	}
	switch m.entity {
	case "session":
		return apply_session(s, {
			id = m.entity_key, project = project_name, ownership_mode = text(payload, "ownership_mode"), directory = text(payload, "directory"),
			started_at = text(payload, "started_at"), ended_at = text(payload, "ended_at"), summary = text(payload, "summary"),
		}, result)
	case "observation":
		o: store.Backup_Observation
		if err := decode_payload(m, &o); err != "" {
			return err
		}
		o.sync_id = m.entity_key
		review, present := payload["review_after"]
		_, null := review.(json.Null)
		return apply_observation(s, o, present && (null || review == nil), result)
	case "prompt":
		p: store.Prompt
		if err := decode_payload(m, &p); err != "" {
			return err
		}
		p.sync_id = m.entity_key
		return apply_prompt(s, p, result)
	case "relation":
		r: store.Backup_Relation
		if err := decode_payload(m, &r); err != "" {
			return err
		}
		r.sync_id = m.entity_key
		applied, err := apply_relation(s, r, result)
		if err == "" && !applied {
			append(waiting, r)
		}
		return err
	}
	return "" // an entity of a newer engram
}

@(private)
apply_session :: proc(s: ^store.STORE, sess: store.Session, result: ^Import_Result) -> string {
	if err := store.validate_session_id(sess.id); err != "" {
		return err
	}
	added, err := store.put_session(s, sess)
	result.sessions += int(added)
	return err
}

// The session of a row, when no chunk brought it: a placeholder, as engram's recovered ones.
@(private)
require_session :: proc(s: ^store.STORE, id, project_name: string) -> string {
	n, err := store.query_int(s, "SELECT COUNT(*) FROM sessions WHERE id = ?", id)
	if err != "" || n > 0 {
		return err
	}
	_, err = store.put_session(s, {id = id, project = project_name, directory = "(recovered-missing-session)", started_at = "1970-01-01 00:00:00"})
	return err
}

@(private)
apply_observation :: proc(s: ^store.STORE, o: store.Backup_Observation, clear_review: bool, result: ^Import_Result) -> string {
	if o.sync_id == "" {
		return "an observation has no sync id"
	}
	if err := require_session(s, o.session_id, o.project); err != "" {
		return err
	}
	outcome, err := store.put_observation(s, o, .chunk, clear_review)
	result.observations += int(outcome != .stale)
	return err
}

@(private)
apply_prompt :: proc(s: ^store.STORE, p: store.Prompt, result: ^Import_Result) -> string {
	if err := require_session(s, p.session_id, p.project); err != "" {
		return err
	}
	added, err := store.put_prompt(s, p)
	result.prompts += int(added)
	return err
}

@(private)
apply_relation :: proc(s: ^store.STORE, r: store.Backup_Relation, result: ^Import_Result) -> (applied: bool, err: string) {
	ends: int
	if ends, err = store.query_int(s, "SELECT COUNT(*) FROM observations WHERE sync_id IN (?, ?)", r.source_id, r.target_id); err != "" || ends < 2 {
		return false, err
	}
	outcome, perr := store.put_relation(s, r, .chunk)
	result.relations += int(outcome != .stale)
	return true, perr
}

@(private)
apply_deletion :: proc(s: ^store.STORE, d: store.Deletion, result: ^Import_Result) -> string {
	deleted, err := store.put_deletion(s, d)
	result.deletions += int(deleted)
	return err
}

// ─── Payloads ───────────────────────────────────────────────────────────────

// Some engram wrote the payload as a JSON string that holds the JSON.
@(private)
payload_text :: proc(m: Mutation) -> string {
	raw := strings.trim_space(m.payload)
	if strings.has_prefix(raw, `"`) {
		inner: string
		if json.unmarshal_string(raw, &inner) == nil {
			return inner
		}
	}
	return raw
}

@(private)
parse_payload :: proc(m: Mutation) -> (json.Object, string) {
	value, err := json.parse_string(payload_text(m), .JSON, true)
	object, is_object := value.(json.Object)
	if err != nil || !is_object {
		return nil, fmt.aprintf("invalid payload for %s %s", m.entity, m.entity_key)
	}
	return object, ""
}

@(private)
decode_payload :: proc(m: Mutation, into: ^$T) -> string {
	if err := json.unmarshal_string(payload_text(m), into); err != nil {
		return fmt.aprintf("invalid payload: %v", err)
	}
	return ""
}

@(private)
text :: proc(object: json.Object, name: string) -> string {
	value, _ := object[name].(json.String)
	return string(value)
}

@(private)
flag :: proc(object: json.Object, name: string) -> bool {
	value, _ := object[name].(json.Boolean)
	return bool(value)
}

// ─── Status ─────────────────────────────────────────────────────────────────

GetStatus :: proc(s: ^store.STORE, dir: string) -> (Status, string) {
	manifest, merr := read_manifest(dir)
	if merr != "" {
		return {}, merr
	}
	local, lerr := store.GetSyncedChunks(s, store.SYNC_LOCAL_TARGET)
	if lerr != "" {
		return {}, lerr
	}
	defer delete(local)
	status := Status{manifest_chunks = len(manifest.chunks), local_chunks = len(local)}
	for entry in manifest.chunks {
		if !local[entry.id] {
			status.pending += 1
		}
	}
	return status, ""
}

@(private)
created_by :: proc() -> string {
	for name in ([]string{"USER", "USERNAME"}) {
		if user := strings.trim_space(os.get_env_alloc(name, context.allocator)); user != "" {
			return user
		}
	}
	return "unknown"
}

@(private)
rfc3339 :: proc(stored: string) -> string {
	out, _ := strings.replace(stored, " ", "T", 1)
	return cat(out, "Z")
}
