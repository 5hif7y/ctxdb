// Rows from elsewhere: a backup, or a chunk of git sync.
package store

import "core:fmt"
import "core:strings"

import "../sqlite"
import "../util"

Import_Result :: struct {
	sessions_imported:          int `json:"sessions_imported"`,
	observations_imported:      int `json:"observations_imported"`,
	observations_updated:       int `json:"observations_updated"`,
	observations_skipped_stale: int `json:"observations_skipped_stale"`,
	prompts_imported:           int `json:"prompts_imported"`,
	relations_imported:         int `json:"relations_imported"`,
}

// Import takes in a backup, whole or not at all. What the store holds stays, except observations of which the backup
// has a newer version.
Import :: proc(s: ^STORE, data: Export_Data) -> (Import_Result, string) {
	Job :: struct {
		data:   Export_Data,
		result: ^Import_Result,
	}
	result: Import_Result
	if data.version != "" && data.version != LEGACY_EXPORT_VERSION && data.version != EXPORT_VERSION {
		return result, cat("unsupported export version ", data.version)
	}
	err := in_tx(s, Job{data, &result}, proc(s: ^STORE, job: Job) -> string {
		data, r := job.data, job.result
		for sess in data.sessions {
			added, err := put_session(s, sess)
			if err != "" {
				return err
			}
			r.sessions_imported += int(added)
		}
		for obs in data.observations {
			outcome, err := put_observation(s, obs, .backup)
			switch {
			case err != "":
				return err
			case outcome == .added:
				r.observations_imported += 1
			case outcome == .updated:
				r.observations_updated += 1
			case:
				r.observations_skipped_stale += 1
			}
		}
		for p in data.prompts {
			added, err := put_prompt(s, p)
			if err != "" {
				return err
			}
			r.prompts_imported += int(added)
		}
		for rel in data.relations {
			outcome, err := put_relation(s, rel, .backup)
			if err != "" {
				return err
			}
			r.relations_imported += int(outcome == .added)
		}
		// Once all are in: the one that supersedes may come later.
		for rel in data.relations {
			if rel.superseded_by_relation_sync_id == "" {
				continue
			}
			if _, err := query(s, `UPDATE memory_relations SET superseded_by_relation_id = (SELECT id FROM memory_relations WHERE sync_id = ?1)
				WHERE sync_id = ?2 AND superseded_by_relation_id IS NULL`, rel.superseded_by_relation_sync_id, rel.sync_id); err != "" {
				return err
			}
		}
		for t in data.prompt_tombstones {
			if _, err := query(s, `INSERT OR IGNORE INTO prompt_tombstones (sync_id, session_id, project, source_inbox_id, deleted_at)
				VALUES (?, NULLIF(?, ''), ?, NULLIF(?, ''), ?)`, t.sync_id, t.session_id, t.project, t.source_inbox_id, t.deleted_at); err != "" {
				return err
			}
		}
		return ""
	})
	return result, err
}

// A backup is the store as it was, pins and review dates included. A chunk is what another person's store says of a
// memory: pins are each one's own, and a field an older engram left out says nothing.
Source :: enum {
	backup,
	chunk,
}

Outcome :: enum {
	stale, // the store has this version or a newer one
	added,
	updated,
}

// put_session adds a session. One the store has only gains what it lacks: its directory, its end, its summary.
put_session :: proc(s: ^STORE, sess: Session) -> (added: bool, err: string) {
	existing: int
	if existing, err = query_int(s, "SELECT COUNT(*) FROM sessions WHERE id = ?", sess.id); err != "" {
		return
	}
	_, err = query(s, `
		INSERT INTO sessions (id, project, ownership_mode, directory, started_at, ended_at, summary)
		VALUES (?, ?, coalesce(NULLIF(?, ''), 'shared'), ?, coalesce(NULLIF(?, ''), datetime('now')), NULLIF(?, ''), NULLIF(?, ''))
		ON CONFLICT(id) DO UPDATE SET
			directory = CASE WHEN trim(sessions.directory) = '' THEN excluded.directory ELSE sessions.directory END,
			ended_at = coalesce(sessions.ended_at, excluded.ended_at),
			summary = coalesce(sessions.summary, excluded.summary)`,
		sess.id, sess.project, sess.ownership_mode, sess.directory, sess.started_at, sess.ended_at, sess.summary)
	return existing == 0, err
}

// put_observation adds an observation, or replaces the one with its sync id when the incoming one is newer.
put_observation :: proc(s: ^STORE, incoming: Backup_Observation, source: Source, clear_review := false) -> (Outcome, string) {
	obs := incoming
	if obs.sync_id == "" {
		obs.sync_id = util.NewSyncID("obs")
	}
	if obs.updated_at == "" {
		obs.updated_at = obs.created_at
	}
	existing, gerr := GetObservationBySyncIDIncludingDeleted(s, obs.sync_id)
	if gerr != "" && gerr != ERR_OBSERVATION_NOT_FOUND {
		return .stale, gerr
	}
	found := gerr == ""
	if found {
		mine, theirs := ComparableTime(existing.updated_at), ComparableTime(obs.updated_at)
		// A review date taken away comes with the version that took it, which may be here already.
		if theirs == "" || mine == "" || theirs < mine || (theirs == mine && !(clear_review && existing.review_after != "")) {
			return .stale, ""
		}
		if source == .chunk {
			obs.pinned = existing.pinned
			if obs.review_after == "" && !clear_review {
				obs.review_after = existing.review_after
			}
		}
		if obs.org == nil && existing.org != "" {
			obs.org = existing.org
		}
	} else if source == .chunk {
		// Deleted here for good, after that version was written.
		buried, err := query(s, "SELECT deleted_at FROM sync_delete_tombstones WHERE entity = 'observation' AND entity_key = ? AND active = 1", obs.sync_id)
		if err != "" {
			return .stale, err
		}
		if len(buried) > 0 && ComparableTime(buried[0][0]) >= ComparableTime(obs.updated_at) {
			return .stale, ""
		}
		if obs.deleted_at != "" {
			return .stale, "" // gone before it was ever here
		}
		obs.pinned = false
		if obs.review_after == "" && !clear_review {
			// engram's date for a memory of its type, counted from when it was written.
			if months := review_after_months(obs.type); months > 0 {
				dates, derr := query(s, "SELECT datetime(?, ?)", obs.created_at, fmt.tprintf("+%d months", months))
				if derr != "" {
					return .stale, derr
				}
				obs.review_after = dates[0][0]
			}
		}
	}
	org, has_org := obs.org.?
	sql := `
		UPDATE observations
		SET session_id = ?2, type = ?3, title = ?4, content = ?5, tool_name = NULLIF(?6, ''), project = NULLIF(?7, ''), scope = ?8,
		    topic_key = NULLIF(?9, ''), normalized_hash = ?10, revision_count = ?11, duplicate_count = ?12, last_seen_at = NULLIF(?13, ''),
		    review_after = NULLIF(?14, ''), pinned = ?15, created_at = ?16, updated_at = ?17, deleted_at = NULLIF(?18, ''),
		    superseded_by_sync_id = NULLIF(?19, ''), org = CASE WHEN ?21 THEN ?20 END
		WHERE sync_id = ?1`
	if !found {
		sql = `
		INSERT INTO observations
			(sync_id, session_id, type, title, content, tool_name, project, scope, topic_key, normalized_hash, revision_count, duplicate_count,
			 last_seen_at, review_after, pinned, created_at, updated_at, deleted_at, superseded_by_sync_id, org)
		VALUES (?1, ?2, ?3, ?4, ?5, NULLIF(?6, ''), NULLIF(?7, ''), ?8, NULLIF(?9, ''), ?10, ?11, ?12,
			 NULLIF(?13, ''), NULLIF(?14, ''), ?15, ?16, ?17, NULLIF(?18, ''), NULLIF(?19, ''), CASE WHEN ?21 THEN ?20 END)`
	}
	if _, err := query(s, sql, obs.sync_id, obs.session_id, obs.type, obs.title, obs.content, obs.tool_name, obs.project, util.NormalizeScope(obs.scope),
		util.NormalizeTopicKey(obs.topic_key), util.HashNormalized(obs.content), max(1, obs.revision_count), max(1, obs.duplicate_count),
		obs.last_seen_at, obs.review_after, obs.pinned, obs.created_at, obs.updated_at, obs.deleted_at, obs.superseded_by_sync_id, org, has_org); err != "" {
		return .stale, err
	}
	if source == .chunk {
		if err := unbury(s, "observation", obs.sync_id); err != "" {
			return .stale, err
		}
	}
	return .updated if found else .added, ""
}

@(private = "file")
unbury :: proc(s: ^STORE, entity, key: string) -> string {
	_, err := query(s, "UPDATE sync_delete_tombstones SET active = 0 WHERE entity = ? AND entity_key = ?", entity, key)
	return err
}

// put_prompt adds a prompt the store does not have, by its sync id or by its session and inbox id, nor deleted.
put_prompt :: proc(s: ^STORE, p: Prompt) -> (added: bool, err: string) {
	sync_id := p.sync_id if p.sync_id != "" else util.NewSyncID("prompt")
	_, err = query(s, `
		INSERT INTO user_prompts (sync_id, session_id, content, project, created_at, source_inbox_id)
		SELECT ?1, ?2, ?3, ?4, ?5, NULLIF(?6, '')
		WHERE NOT EXISTS (SELECT 1 FROM user_prompts WHERE sync_id = ?1 OR (session_id = ?2 AND source_inbox_id = NULLIF(?6, '')))
		  AND NOT EXISTS (SELECT 1 FROM prompt_tombstones WHERE sync_id = ?1)`,
		sync_id, p.session_id, p.content, p.project, p.created_at, p.source_inbox_id)
	return err == "" && sqlite.changes(s.db) > 0, err
}

// put_relation adds a relation; from a chunk, a newer verdict also replaces the one here.
put_relation :: proc(s: ^STORE, rel: Backup_Relation, source: Source) -> (Outcome, string) {
	rows, err := query(s, "SELECT updated_at FROM memory_relations WHERE sync_id = ?", rel.sync_id)
	if err != "" {
		return .stale, err
	}
	if len(rows) > 0 && (source == .backup || ComparableTime(rel.updated_at) <= ComparableTime(rows[0][0])) {
		return .stale, ""
	}
	confidence, given := rel.confidence.?
	_, err = query(s, `
		INSERT INTO memory_relations
			(sync_id, source_id, target_id, relation, reason, evidence, confidence, judgment_status, marked_by_actor, marked_by_kind,
			 marked_by_model, session_id, superseded_at, created_at, updated_at)
		VALUES (?1, NULLIF(?2, ''), NULLIF(?3, ''), ?4, NULLIF(?5, ''), NULLIF(?6, ''), CASE WHEN ?8 THEN ?7 END, ?9, NULLIF(?10, ''), NULLIF(?11, ''),
			 NULLIF(?12, ''), NULLIF(?13, ''), NULLIF(?14, ''), ?15, ?16)
		ON CONFLICT(sync_id) DO UPDATE SET relation = excluded.relation, reason = excluded.reason, evidence = excluded.evidence,
			confidence = excluded.confidence, judgment_status = excluded.judgment_status, marked_by_actor = excluded.marked_by_actor,
			marked_by_kind = excluded.marked_by_kind, marked_by_model = excluded.marked_by_model, session_id = excluded.session_id,
			updated_at = excluded.updated_at`,
		rel.sync_id, rel.source_id, rel.target_id, rel.relation, rel.reason, rel.evidence, confidence, given, rel.judgment_status, rel.marked_by_actor,
		rel.marked_by_kind, rel.marked_by_model, rel.session_id, rel.superseded_at, rel.created_at, rel.updated_at)
	return .updated if len(rows) > 0 else .added, err
}

// ─── Deletions from a chunk ─────────────────────────────────────────────────

Deletion :: struct {
	entity, key, session_id, project: string,
	at:                               string, // when it was deleted there
	hard:                             bool,
	superseded_by:                    string,
}

// put_deletion deletes what was deleted elsewhere. An observation changed here after that stays, and the next export
// brings it back there; a session with something left in it stays too.
put_deletion :: proc(s: ^STORE, d: Deletion) -> (deleted: bool, err: string) {
	at := d.at if strings.trim_space(d.at) != "" else Now()
	switch d.entity {
	case "observation":
		obs, gerr := GetObservationBySyncIDIncludingDeleted(s, d.key)
		if gerr == ERR_OBSERVATION_NOT_FOUND {
			return false, ""
		}
		if gerr != "" || ComparableTime(obs.updated_at) > ComparableTime(at) {
			return false, gerr
		}
		if d.hard {
			if err = bury(s, "observation", d.key, obs.session_id, obs.project); err != "" {
				return
			}
			_, err = query(s, "DELETE FROM observations WHERE id = ?", obs.id)
			return err == "", err
		}
		if obs.deleted_at != "" {
			return false, ""
		}
		_, err = query(s, "UPDATE observations SET deleted_at = ?1, updated_at = ?1, superseded_by_sync_id = coalesce(NULLIF(?2, ''), superseded_by_sync_id) WHERE id = ?3", at, d.superseded_by, obs.id)
		return err == "", err
	case "prompt":
		if _, err = query(s, `INSERT OR IGNORE INTO prompt_tombstones (sync_id, session_id, project, deleted_at)
			VALUES (?, NULLIF(?, ''), ?, ?)`, d.key, d.session_id, d.project, at); err != "" {
			return
		}
		_, err = query(s, "DELETE FROM user_prompts WHERE sync_id = ?", d.key)
		return err == "" && sqlite.changes(s.db) > 0, err
	case "session":
		used: int
		if used, err = query_int(s, "SELECT (SELECT COUNT(*) FROM observations WHERE session_id = ?1) + (SELECT COUNT(*) FROM user_prompts WHERE session_id = ?1)", d.key); err != "" || used > 0 {
			return false, err
		}
		_, err = query(s, "DELETE FROM sessions WHERE id = ?", d.key)
		return err == "" && sqlite.changes(s.db) > 0, err
	}
	return false, ""
}
