// Local maintenance operations: destructive deletes and project curation.
package store

import "core:fmt"
import "core:strings"

import "../sqlite"
import "../util"

Delete_Project_Result :: struct {
	project:               string `json:"project"`,
	hard_delete:           bool   `json:"hard_delete"`,
	observations_deleted:  int    `json:"observations_deleted"`,
	prompts_deleted:       int    `json:"prompts_deleted"`,
	sessions_deleted:      int    `json:"sessions_deleted"`,
}

Merge_Result :: struct {
	canonical:            string   `json:"canonical"`,
	sources:              []string `json:"sources"`,
	observations_updated: int      `json:"observations_updated"`,
	sessions_updated:     int      `json:"sessions_updated"`,
	prompts_updated:      int      `json:"prompts_updated"`,
}

Prune_Result :: struct {
	project:          string `json:"project"`,
	prompts_deleted:  int    `json:"prompts_deleted"`,
	sessions_deleted: int    `json:"sessions_deleted"`,
}

DeleteSession :: proc(s: ^STORE, id: string) -> string {
	if err := validate_session_id(id); err != "" {
		return err
	}
	if err := sqlite.exec(s.db, "BEGIN IMMEDIATE"); err != "" {
		return err
	}
	stmt, err := sqlite.prepare(s.db, "SELECT ifnull(project,'') FROM sessions WHERE id = ?")
	if err != "" {
		_ = sqlite.exec(s.db, "ROLLBACK")
		return err
	}
	_ = sqlite.bind_text(&stmt, 1, id)
	has, serr := sqlite.step(&stmt)
	owner := sqlite.column_text(&stmt, 0) if has else ""
	sqlite.finalize(&stmt)
	if serr != "" {
		_ = sqlite.exec(s.db, "ROLLBACK")
		return serr
	}
	if !has {
		_ = sqlite.exec(s.db, "ROLLBACK")
		return cat("session not found: ", id)
	}
	count, cerr := count_where(s, "observations", "session_id = ?", id)
	if cerr != "" {
		_ = sqlite.exec(s.db, "ROLLBACK")
		return cerr
	}
	if count > 0 {
		_ = sqlite.exec(s.db, "ROLLBACK")
		return "session has observations; delete or consolidate them first"
	}
	if prompt_err := exec_param(s.db, "DELETE FROM user_prompts WHERE session_id = ?", id); prompt_err != "" {
		_ = sqlite.exec(s.db, "ROLLBACK")
		return prompt_err
	}
	if terr := bury(s, "session", id, "", owner); terr != "" {
		_ = sqlite.exec(s.db, "ROLLBACK")
		return terr
	}
	if del_err := exec_param(s.db, "DELETE FROM sessions WHERE id = ?", id); del_err != "" {
		_ = sqlite.exec(s.db, "ROLLBACK")
		return del_err
	}
	if commit_err := sqlite.exec(s.db, "COMMIT"); commit_err != "" {
		_ = sqlite.exec(s.db, "ROLLBACK")
		return commit_err
	}
	return ""
}

DeletePrompt :: proc(s: ^STORE, id: i64) -> string {
	if err := sqlite.exec(s.db, "BEGIN IMMEDIATE"); err != "" {
		return err
	}
	stmt, err := sqlite.prepare(s.db, "SELECT ifnull(sync_id,''), session_id, ifnull(project,''), ifnull(source_inbox_id,'') FROM user_prompts WHERE id = ?")
	if err != "" {
		_ = sqlite.exec(s.db, "ROLLBACK")
		return err
	}
	_ = sqlite.bind_int(&stmt, 1, id)
	has, serr := sqlite.step(&stmt)
	if serr != "" || !has {
		sqlite.finalize(&stmt)
		_ = sqlite.exec(s.db, "ROLLBACK")
		return "prompt not found"
	}
	sync_id := sqlite.column_text(&stmt, 0)
	session_id := sqlite.column_text(&stmt, 1)
	project_name := sqlite.column_text(&stmt, 2)
	inbox := sqlite.column_text(&stmt, 3)
	sqlite.finalize(&stmt)
	if project_name == "" {
		project_name, _ = session_project(s, session_id)
	}
	project_name, _ = util.NormalizeProject(project_name)
	tomb, terr := sqlite.prepare(s.db, `
		INSERT OR REPLACE INTO prompt_tombstones (sync_id, session_id, project, source_inbox_id, deleted_at)
		VALUES (?, ?, ?, ?, datetime('now'))`)
	if terr != "" {
		_ = sqlite.exec(s.db, "ROLLBACK")
		return terr
	}
	_ = sqlite.bind_text(&tomb, 1, sync_id)
	_ = bind_nullable(&tomb, 2, session_id)
	_ = bind_nullable(&tomb, 3, project_name)
	_ = bind_nullable(&tomb, 4, inbox)
	_, tde := sqlite.step(&tomb)
	sqlite.finalize(&tomb)
	if tde != "" {
		_ = sqlite.exec(s.db, "ROLLBACK")
		return tde
	}
	if del_err := exec_int(s.db, "DELETE FROM user_prompts WHERE id = ?", id); del_err != "" {
		_ = sqlite.exec(s.db, "ROLLBACK")
		return del_err
	}
	if commit_err := sqlite.exec(s.db, "COMMIT"); commit_err != "" {
		_ = sqlite.exec(s.db, "ROLLBACK")
		return commit_err
	}
	return ""
}

DeleteProject :: proc(s: ^STORE, project_arg: string, hard: bool) -> (Delete_Project_Result, string) {
	project_name, _ := util.NormalizeProject(project_arg)
	result := Delete_Project_Result{project = project_name, hard_delete = hard}
	if project_name == "" {
		return result, "project name must not be empty"
	}
	if err := sqlite.exec(s.db, "BEGIN IMMEDIATE"); err != "" {
		return result, err
	}
	sessions, _ := count_where(s, "sessions", "project = ?", project_name)
	observations, _ := count_where(s, "observations", "project = ?", project_name)
	if sessions == 0 && observations == 0 {
		_ = sqlite.exec(s.db, "ROLLBACK")
		return result, "project not found"
	}
	if hard {
		if _, terr := query(s, BURY_PROJECT_OBSERVATIONS, project_name, Now()); terr != "" {
			_ = sqlite.exec(s.db, "ROLLBACK")
			return result, terr
		}
		result.observations_deleted = exec_changes(s.db, "DELETE FROM observations WHERE project = ?", project_name)
	} else {
		result.observations_deleted = exec_changes(s.db, `
			UPDATE observations SET deleted_at = ?2, updated_at = ?2
			WHERE project = ?1 AND deleted_at IS NULL`, project_name, Now())
	}
	result.prompts_deleted = exec_changes(s.db, "DELETE FROM user_prompts WHERE project = ?", project_name)
	if hard {
		result.sessions_deleted = exec_changes(s.db, `
			DELETE FROM sessions WHERE project = ?
			  AND NOT EXISTS (SELECT 1 FROM observations WHERE observations.session_id = sessions.id)
			  AND NOT EXISTS (SELECT 1 FROM user_prompts WHERE user_prompts.session_id = sessions.id)`, project_name)
	}
	if err := sqlite.exec(s.db, "COMMIT"); err != "" {
		_ = sqlite.exec(s.db, "ROLLBACK")
		return result, err
	}
	return result, ""
}

RESERVED_INBOX_PROJECT :: "inbox"

// Whether a source project may merge into canonical (engram mergeProjectEligible): the same normalized name, or, named
// explicitly, a name that differs only by ASCII spaces and '-' and '_' separators.
merge_project_eligible :: proc(source, canonical: string, explicit: bool) -> bool {
	if source == canonical {
		return true
	}
	if !explicit {
		return false
	}
	strip :: proc(name: string) -> string {
		out := strings.builder_make(context.temp_allocator)
		for r in name {
			if r != '-' && r != '_' && r != ' ' {
				strings.write_rune(&out, r)
			}
		}
		return strings.to_string(out)
	}
	return strip(source) == strip(canonical)
}

// The sources of a merge, normalized and checked as engram's mergeProjects checks them before any write.
@(private)
merge_sources_check :: proc(sources: []string, canonical_arg: string, explicit: bool) -> (canonical: string, err: string) {
	canonical, _ = util.NormalizeProject(canonical_arg)
	if canonical == "" {
		return "", "canonical project name must not be empty"
	}
	if canonical == RESERVED_INBOX_PROJECT {
		return "", "reserved inbox project cannot be a merge destination"
	}
	for source in sources {
		normalized, _ := util.NormalizeProject(source)
		if normalized == "" {
			return "", "source project name must not be empty"
		}
		if !merge_project_eligible(normalized, canonical, explicit) {
			if explicit {
				return "", fmt.tprintf("source project %q must normalize to canonical project %q or differ only by ASCII spaces, '-' and '_' separators", source, canonical)
			}
			return "", fmt.tprintf("source project %q must normalize to canonical project %q", source, canonical)
		}
	}
	return canonical, ""
}

// MergeProjects moves the rows stored under each source spelling onto canonical, in one transaction (engram
// mergeProjects; explicit is MergeExplicitProjectVariants, what the CLI and MCP name). An explicit source must exist;
// the rows matched are those of its exact spelling.
MergeProjects :: proc(s: ^STORE, sources: []string, canonical_arg: string, explicit := true) -> (Merge_Result, string) {
	canonical, cerr := merge_sources_check(sources, canonical_arg, explicit)
	result := Merge_Result{canonical = canonical}
	if cerr != "" {
		return result, cerr
	}
	source_names := make([dynamic]string)
	if err := sqlite.exec(s.db, "BEGIN IMMEDIATE"); err != "" {
		delete(source_names)
		return result, err
	}
	seen := make(map[string]bool, context.temp_allocator)
	for src in sources {
		if seen[src] {
			continue
		}
		seen[src] = true
		source := strings.trim_space(src)
		if explicit {
			total := 0
			for table in ([]string{"observations", "sessions", "user_prompts"}) {
				n, _ := count_where(s, table, "project = ?", source)
				total += n
			}
			if total == 0 {
				_ = sqlite.exec(s.db, "ROLLBACK")
				delete(source_names)
				return result, fmt.tprintf("source project %q does not exist", source)
			}
		}
		if src == canonical || source == "" || source == canonical {
			continue
		}
		obs := exec_changes_pair(s.db, "UPDATE observations SET project = ? WHERE project = ?", canonical, source)
		sess := exec_changes_pair(s.db, "UPDATE sessions SET project = ? WHERE project = ?", canonical, source)
		prompts := exec_changes_pair(s.db, "UPDATE user_prompts SET project = ? WHERE project = ?", canonical, source)
		result.observations_updated += obs
		result.sessions_updated += sess
		result.prompts_updated += prompts
		if obs + sess + prompts > 0 {
			append(&source_names, source)
		}
	}
	if err := sqlite.exec(s.db, "COMMIT"); err != "" {
		_ = sqlite.exec(s.db, "ROLLBACK")
		delete(source_names)
		return result, err
	}
	result.sources = exact_slice(source_names)
	return result, ""
}

PruneProject :: proc(s: ^STORE, project_arg: string) -> (Prune_Result, string) {
	project_name, _ := util.NormalizeProject(project_arg)
	result := Prune_Result{project = project_name}
	if project_name == "" {
		return result, "project name must not be empty"
	}
	observations, _ := count_where(s, "observations", "LOWER(project) = ?", project_name)
	if observations > 0 {
		return result, "project still has observations — cannot prune"
	}
	if err := sqlite.exec(s.db, "BEGIN IMMEDIATE"); err != "" {
		return result, err
	}
	result.prompts_deleted = exec_changes(s.db, "DELETE FROM user_prompts WHERE LOWER(project) = ?", project_name)
	result.sessions_deleted = exec_changes(s.db, "DELETE FROM sessions WHERE LOWER(project) = ?", project_name)
	if err := sqlite.exec(s.db, "COMMIT"); err != "" {
		_ = sqlite.exec(s.db, "ROLLBACK")
		return result, err
	}
	return result, ""
}

// ─── Small SQL helpers ──────────────────────────────────────────────────────

count_where :: proc(s: ^STORE, table, filter: string, value: string) -> (int, string) {
	sql := cat("SELECT COUNT(*) FROM ", table, " WHERE ", filter)
	stmt, err := sqlite.prepare(s.db, sql)
	if err != "" {
		return 0, err
	}
	defer sqlite.finalize(&stmt)
	_ = sqlite.bind_text(&stmt, 1, value)
	has, serr := sqlite.step(&stmt)
	if serr != "" || !has {
		return 0, serr
	}
	return int(sqlite.column_int(&stmt, 0)), ""
}

exec_param :: proc(db: ^sqlite.DB, sql, value: string) -> string {
	stmt, err := sqlite.prepare(db, sql)
	if err != "" {
		return err
	}
	defer sqlite.finalize(&stmt)
	_ = sqlite.bind_text(&stmt, 1, value)
	_, serr := sqlite.step(&stmt)
	return serr
}

exec_int :: proc(db: ^sqlite.DB, sql: string, value: i64) -> string {
	stmt, err := sqlite.prepare(db, sql)
	if err != "" {
		return err
	}
	defer sqlite.finalize(&stmt)
	_ = sqlite.bind_int(&stmt, 1, value)
	_, serr := sqlite.step(&stmt)
	return serr
}

exec_changes :: proc(db: ^sqlite.DB, sql: string, values: ..string) -> int {
	stmt, err := sqlite.prepare(db, sql)
	if err != "" {
		return 0
	}
	defer sqlite.finalize(&stmt)
	for value, i in values {
		_ = sqlite.bind_text(&stmt, i + 1, value)
	}
	_, serr := sqlite.step(&stmt)
	if serr != "" {
		return 0
	}
	return sqlite.changes(db)
}

exec_changes_pair :: proc(db: ^sqlite.DB, sql, a, b: string) -> int {
	stmt, err := sqlite.prepare(db, sql)
	if err != "" {
		return 0
	}
	defer sqlite.finalize(&stmt)
	_ = sqlite.bind_text(&stmt, 1, a)
	_ = sqlite.bind_text(&stmt, 2, b)
	_, serr := sqlite.step(&stmt)
	if serr != "" {
		return 0
	}
	return sqlite.changes(db)
}

// PreviewMergeProjects counts, with no write, the rows MergeProjects would move (engram PreviewExplicitProjectMerge).
PreviewMergeProjects :: proc(s: ^STORE, sources: []string, canonical: string, explicit := true) -> (Merge_Result, string) {
	canonical_name, cerr := merge_sources_check(sources, canonical, explicit)
	result := Merge_Result{canonical = canonical_name}
	if cerr != "" {
		return result, cerr
	}
	source_names := make([dynamic]string)
	for src in sources {
		source := strings.trim_space(src)
		if source == "" || source == canonical_name {
			continue
		}
		append(&source_names, source)
		obs, _ := count_where(s, "observations", "project = ?", source)
		sess, _ := count_where(s, "sessions", "project = ?", source)
		prompts, _ := count_where(s, "user_prompts", "project = ?", source)
		result.observations_updated += obs
		result.sessions_updated += sess
		result.prompts_updated += prompts
	}
	result.sources = exact_slice(source_names)
	return result, ""
}

// ─── Sync chunk bookkeeping (local target) ──────────────────────────────────
SYNC_LOCAL_TARGET :: "local"

GetSyncedChunks :: proc(s: ^STORE, target_key: string) -> (map[string]bool, string) {
	out := make(map[string]bool)
	stmt, err := sqlite.prepare(s.db, "SELECT chunk_id FROM sync_chunks WHERE target_key = ?")
	if err != "" {
		return out, err
	}
	defer sqlite.finalize(&stmt)
	_ = sqlite.bind_text(&stmt, 1, target_key)
	for {
		has, serr := sqlite.step(&stmt)
		if serr != "" {
			return out, serr
		}
		if !has {
			break
		}
		out[sqlite.column_text(&stmt, 0)] = true
	}
	return out, ""
}

RecordSyncedChunk :: proc(s: ^STORE, target_key, chunk_id: string) -> string {
	stmt, err := sqlite.prepare(s.db, `
		INSERT OR IGNORE INTO sync_chunks (target_key, chunk_id) VALUES (?, ?)`)
	if err != "" {
		return err
	}
	defer sqlite.finalize(&stmt)
	_ = sqlite.bind_text(&stmt, 1, target_key)
	_ = sqlite.bind_text(&stmt, 2, chunk_id)
	_, serr := sqlite.step(&stmt)
	return serr
}

// ─── Tombstones ─────────────────────────────────────────────────────────────
// What is deleted for good leaves its sync id behind, as in engram, so that git sync can delete it elsewhere too.

// bury records the tombstone of an observation or a session, inside the caller's transaction.
bury :: proc(s: ^STORE, entity, key, session_id, project_name: string) -> string {
	if strings.trim_space(key) == "" {
		return ""
	}
	_, err := query(s, `
		INSERT INTO sync_delete_tombstones (entity, entity_key, session_id, project, deleted_at, hard_delete, active)
		VALUES (?, ?, NULLIF(?, ''), ?, ?, 1, 1)
		ON CONFLICT(entity, entity_key) DO UPDATE SET session_id = excluded.session_id, project = excluded.project,
			deleted_at = excluded.deleted_at, hard_delete = 1, active = 1`, entity, key, session_id, project_name, Now())
	return err
}

@(private = "file")
BURY_PROJECT_OBSERVATIONS :: `
	INSERT INTO sync_delete_tombstones (entity, entity_key, session_id, project, deleted_at, hard_delete, active)
	SELECT 'observation', sync_id, session_id, ?1, ?2, 1, 1 FROM observations WHERE project = ?1 AND ifnull(sync_id, '') <> ''
	ON CONFLICT(entity, entity_key) DO UPDATE SET deleted_at = excluded.deleted_at, hard_delete = 1, active = 1`
