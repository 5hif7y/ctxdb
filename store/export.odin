// Direct JSON backup export/import (Engram backup version 0.2.0).
package store

import "core:encoding/json"
import "core:strconv"
import "../sqlite"
import "../util"

EXPORT_VERSION :: "0.2.0"
LEGACY_EXPORT_VERSION :: "0.1.0"

Backup_Observation :: struct {
	id:                    i64    `json:"id"`,
	sync_id:               string `json:"sync_id"`,
	session_id:            string `json:"session_id"`,
	type:                  string `json:"type"`,
	title:                 string `json:"title"`,
	content:               string `json:"content"`,
	tool_name:             string `json:"tool_name,omitempty"`,
	project:               string `json:"project,omitempty"`,
	scope:                 string `json:"scope"`,
	// engram #776: absent (nil) in a backup from before org existed, which keeps the stored org on import; a value,
	// even "", wins.
	org:                   Maybe(string) `json:"org,omitempty"`,
	topic_key:             string `json:"topic_key,omitempty"`,
	revision_count:        int    `json:"revision_count"`,
	duplicate_count:       int    `json:"duplicate_count"`,
	last_seen_at:          string `json:"last_seen_at,omitempty"`,
	review_after:          string `json:"review_after,omitempty"`,
	superseded_by_sync_id: string `json:"superseded_by_sync_id,omitempty"`,
	pinned:                bool   `json:"pinned"`,
	created_at:            string `json:"created_at"`,
	updated_at:            string `json:"updated_at"`,
	deleted_at:            string `json:"deleted_at,omitempty"`,
}

Prompt_Tombstone :: struct {
	sync_id:         string `json:"sync_id"`,
	session_id:      string `json:"session_id"`,
	project:         string `json:"project,omitempty"`,
	source_inbox_id: string `json:"source_inbox_id,omitempty"`,
	deleted_at:      string `json:"deleted_at"`,
}

// A relation as engram backs it up: known by its sync id, its number left behind, and a confidence of 0 told from none.
Backup_Relation :: struct {
	sync_id:                        string     `json:"sync_id"`,
	source_id:                      string     `json:"source_id"`,
	target_id:                      string     `json:"target_id"`,
	relation:                       string     `json:"relation"`,
	reason:                         string     `json:"reason,omitempty"`,
	evidence:                       string     `json:"evidence,omitempty"`,
	confidence:                     Maybe(f64) `json:"confidence,omitempty"`,
	judgment_status:                string     `json:"judgment_status"`,
	marked_by_actor:                string     `json:"marked_by_actor,omitempty"`,
	marked_by_kind:                 string     `json:"marked_by_kind,omitempty"`,
	marked_by_model:                string     `json:"marked_by_model,omitempty"`,
	session_id:                     string     `json:"session_id,omitempty"`,
	superseded_at:                  string     `json:"superseded_at,omitempty"`,
	superseded_by_relation_sync_id: string     `json:"superseded_by_relation_sync_id,omitempty"`,
	created_at:                     string     `json:"created_at"`,
	updated_at:                     string     `json:"updated_at"`,
}

Export_Data :: struct {
	version:           string               `json:"version"`,
	exported_at:       string               `json:"exported_at"`,
	sessions:          []Session            `json:"sessions"`,
	observations:      []Backup_Observation `json:"observations"`,
	prompts:           []Prompt             `json:"prompts"`,
	relations:         []Backup_Relation    `json:"relations,omitempty"`,
	prompt_tombstones: []Prompt_Tombstone   `json:"prompt_tombstones,omitempty"`,
}

backup_observation :: proc(obs: Observation) -> Backup_Observation {
	return Backup_Observation{
		id = obs.id,
		sync_id = obs.sync_id,
		session_id = obs.session_id,
		type = obs.type,
		title = obs.title,
		content = obs.content,
		tool_name = obs.tool_name,
		project = obs.project,
		scope = obs.scope,
		org = obs.org if obs.org != "" else nil,
		topic_key = obs.topic_key,
		revision_count = obs.revision_count,
		duplicate_count = obs.duplicate_count,
		last_seen_at = obs.last_seen_at,
		review_after = obs.review_after,
		superseded_by_sync_id = obs.superseded_by_sync_id,
		pinned = obs.pinned,
		created_at = obs.created_at,
		updated_at = obs.updated_at,
		deleted_at = obs.deleted_at,
	}
}

Export :: proc(s: ^STORE, project_arg: string) -> (Export_Data, string) {
	project_name, _ := util.NormalizeProject(project_arg)
	data := Export_Data{
		version = EXPORT_VERSION,
		exported_at = Now(),
	}

	session_sql := "SELECT id, ifnull(project,''), ifnull(ownership_mode,''), directory, started_at, ifnull(ended_at,''), ifnull(summary,'') FROM sessions"
	if project_name != "" {
		session_sql = cat(session_sql, ` WHERE id IN (
			SELECT id FROM sessions WHERE project = ?
			UNION SELECT session_id FROM observations WHERE project = ?
			UNION SELECT session_id FROM user_prompts WHERE project = ?)`)
	}
	session_sql = cat(session_sql, " ORDER BY started_at")
	stmt, err := sqlite.prepare(s.db, session_sql)
	if err != "" {
		return data, err
	}
	if project_name != "" {
		_ = sqlite.bind_text(&stmt, 1, project_name)
		_ = sqlite.bind_text(&stmt, 2, project_name)
		_ = sqlite.bind_text(&stmt, 3, project_name)
	}
	sessions := make([dynamic]Session)
	for {
		has, serr := sqlite.step(&stmt)
		if serr != "" {
			sqlite.finalize(&stmt)
			delete(sessions)
			return data, serr
		}
		if !has {
			break
		}
		sess: Session
		sess.id = sqlite.column_text(&stmt, 0)
		sess.project = sqlite.column_text(&stmt, 1)
		sess.ownership_mode = sqlite.column_text(&stmt, 2)
		sess.directory = sqlite.column_text(&stmt, 3)
		sess.started_at = sqlite.column_text(&stmt, 4)
		sess.ended_at = sqlite.column_text(&stmt, 5)
		sess.summary = sqlite.column_text(&stmt, 6)
		append(&sessions, sess)
	}
	sqlite.finalize(&stmt)
	data.sessions = exact_slice(sessions)

	obs_sql := cat("SELECT ", OBS_COLUMNS, " FROM observations o")
	if project_name != "" {
		obs_sql = cat(obs_sql, ` WHERE o.id IN (
			SELECT id FROM observations WHERE project = ?
			UNION ALL SELECT o.id FROM sessions s JOIN observations o ON o.session_id = s.id
			WHERE s.project = ? AND (o.project IS NULL OR o.project = ''))`)
	}
	obs_sql = cat(obs_sql, " ORDER BY o.id")
	stmt, err = sqlite.prepare(s.db, obs_sql)
	if err != "" {
		return data, err
	}
	if project_name != "" {
		_ = sqlite.bind_text(&stmt, 1, project_name)
		_ = sqlite.bind_text(&stmt, 2, project_name)
	}
	observations := make([dynamic]Backup_Observation)
	for {
		has, serr := sqlite.step(&stmt)
		if serr != "" {
			sqlite.finalize(&stmt)
			delete(observations)
			return data, serr
		}
		if !has {
			break
		}
		append(&observations, backup_observation(scan_observation(&stmt)))
	}
	sqlite.finalize(&stmt)
	data.observations = exact_slice(observations)

	prompt_sql := "SELECT id, ifnull(sync_id,''), session_id, content, ifnull(project,''), created_at, ifnull(source_inbox_id,'') FROM user_prompts"
	if project_name != "" {
		prompt_sql = cat(prompt_sql, " WHERE project = ?")
	}
	prompt_sql = cat(prompt_sql, " ORDER BY id")
	stmt, err = sqlite.prepare(s.db, prompt_sql)
	if err != "" {
		return data, err
	}
	if project_name != "" {
		_ = sqlite.bind_text(&stmt, 1, project_name)
	}
	prompts := make([dynamic]Prompt)
	for {
		has, serr := sqlite.step(&stmt)
		if serr != "" {
			sqlite.finalize(&stmt)
			delete(prompts)
			return data, serr
		}
		if !has {
			break
		}
		p: Prompt
		p.id = sqlite.column_int(&stmt, 0)
		p.sync_id = sqlite.column_text(&stmt, 1)
		p.session_id = sqlite.column_text(&stmt, 2)
		p.content = sqlite.column_text(&stmt, 3)
		p.project = sqlite.column_text(&stmt, 4)
		p.created_at = sqlite.column_text(&stmt, 5)
		p.source_inbox_id = sqlite.column_text(&stmt, 6)
		append(&prompts, p)
	}
	sqlite.finalize(&stmt)
	data.prompts = exact_slice(prompts)

	rows, rerr := query(s, `
		SELECT r.sync_id, ifnull(r.source_id, ''), ifnull(r.target_id, ''), r.relation, ifnull(r.reason, ''), ifnull(r.evidence, ''),
		       r.confidence IS NOT NULL, ifnull(r.confidence, 0), r.judgment_status, ifnull(r.marked_by_actor, ''), ifnull(r.marked_by_kind, ''),
		       ifnull(r.marked_by_model, ''), ifnull(r.session_id, ''), ifnull(r.superseded_at, ''), ifnull(ss.sync_id, ''), r.created_at, r.updated_at
		FROM memory_relations r
		LEFT JOIN memory_relations ss ON ss.id = r.superseded_by_relation_id
		WHERE ?1 = '' OR (r.source_id IN (SELECT sync_id FROM observations WHERE project = ?1)
			AND r.target_id IN (SELECT sync_id FROM observations WHERE project = ?1))
		ORDER BY r.created_at, r.sync_id`, project_name)
	if rerr != "" {
		return data, rerr
	}
	data.relations = make([]Backup_Relation, len(rows))
	for r, i in rows {
		confidence: Maybe(f64)
		if r[6] == "1" {
			confidence = strconv.parse_f64(r[7]) or_else 0
		}
		data.relations[i] = {r[0], r[1], r[2], r[3], r[4], r[5], confidence, r[8], r[9], r[10], r[11], r[12], r[13], r[14], r[15], r[16]}
	}

	stmt, err = sqlite.prepare(s.db, "SELECT sync_id, ifnull(session_id,''), ifnull(project,''), ifnull(source_inbox_id,''), deleted_at FROM prompt_tombstones ORDER BY sync_id")
	if err == "" {
		tombstones := make([dynamic]Prompt_Tombstone)
		for {
			has, serr := sqlite.step(&stmt)
			if serr != "" || !has {
				break
			}
			t: Prompt_Tombstone
			t.sync_id = sqlite.column_text(&stmt, 0)
			t.session_id = sqlite.column_text(&stmt, 1)
			t.project = sqlite.column_text(&stmt, 2)
			t.source_inbox_id = sqlite.column_text(&stmt, 3)
			t.deleted_at = sqlite.column_text(&stmt, 4)
			append(&tombstones, t)
		}
		sqlite.finalize(&stmt)
		data.prompt_tombstones = exact_slice(tombstones)
	}
	return data, ""
}

GetObservationBySyncIDIncludingDeleted :: proc(s: ^STORE, sync_id: string) -> (Observation, string) {
	sql := cat("SELECT ", OBS_COLUMNS, " FROM observations o WHERE o.sync_id = ?")
	stmt, err := sqlite.prepare(s.db, sql)
	if err != "" {
		return {}, err
	}
	defer sqlite.finalize(&stmt)
	_ = sqlite.bind_text(&stmt, 1, sync_id)
	has, serr := sqlite.step(&stmt)
	if serr != "" {
		return {}, serr
	}
	if !has {
		return {}, ERR_OBSERVATION_NOT_FOUND
	}
	return scan_observation(&stmt), ""
}

Marshal_Export :: proc(data: Export_Data) -> ([]byte, json.Marshal_Error) {
	return json.marshal(data, json.Marshal_Options{pretty = true, use_spaces = true, spaces = 2})
}

GetObservationSaveResult :: proc(s: ^STORE, operation_id: string) -> (i64, string) {
	if operation_id == "" {
		return 0, ""
	}
	stmt, err := sqlite.prepare(s.db, `
		SELECT operation.fingerprint, ifnull(o.id, 0)
		FROM observation_save_operations operation
		LEFT JOIN observations o ON o.id = operation.observation_id AND o.deleted_at IS NULL
		WHERE operation.operation_id = ?`)
	if err != "" {
		return 0, err
	}
	defer sqlite.finalize(&stmt)
	_ = sqlite.bind_text(&stmt, 1, operation_id)
	has, serr := sqlite.step(&stmt)
	if serr != "" {
		return 0, serr
	}
	if !has {
		return 0, ""
	}
	fingerprint := sqlite.column_text(&stmt, 0)
	id := sqlite.column_int(&stmt, 1)
	if fingerprint == "" {
		return 0, ERR_OPERATION_EXPIRED
	}
	if id == 0 {
		return 0, ERR_OPERATION_EXPIRED
	}
	return id, ""
}
