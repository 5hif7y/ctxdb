// Upgrades of stores that an older engram or ctxdb wrote: the table rebuilds and row repairs of engram's migrate.
package store

import "core:fmt"
import "core:strings"

import "../sqlite"
import "../util"

// table_columns lists a table's columns with their place in the primary key (0 outside it); empty when it is not there.
@(private)
Table_Column :: struct {
	name: string,
	pk:   int,
}

@(private)
table_columns :: proc(s: ^STORE, table: string) -> ([]Table_Column, string) {
	stmt, err := sqlite.prepare(s.db, cat("PRAGMA table_info(", table, ")"))
	if err != "" {
		return nil, err
	}
	defer sqlite.finalize(&stmt)
	out := make([dynamic]Table_Column, context.temp_allocator)
	for {
		has, serr := sqlite.step(&stmt)
		if serr != "" {
			return nil, serr
		}
		if !has {
			return out[:], ""
		}
		append(&out, Table_Column{sqlite.column_text(&stmt, 1), int(sqlite.column_int(&stmt, 5))})
	}
}

@(private)
column_pk :: proc(columns: []Table_Column, name: string) -> (pk: int, found: bool) {
	for column in columns {
		if column.name == name {
			return column.pk, true
		}
	}
	return 0, false
}

// exec_tx runs a script in one transaction, whole or not at all.
@(private)
exec_tx :: proc(s: ^STORE, sql: string) -> string {
	if err := sqlite.exec(s.db, "BEGIN IMMEDIATE"); err != "" {
		return err
	}
	if err := sqlite.exec(s.db, sql); err != "" {
		_ = sqlite.exec(s.db, "ROLLBACK")
		return err
	}
	if err := sqlite.exec(s.db, "COMMIT"); err != "" {
		_ = sqlite.exec(s.db, "ROLLBACK")
		return err
	}
	return ""
}

// ctxdb used to create sync_apply_deferred, a queue only cloud sync fills, in a shape of its own that engram cannot
// index, so engram refused to open a store ctxdb had created. That table goes, and the schema creates engram's; rows,
// which no ctxdb ever wrote, would be kept under another name.
@(private)
migrate_deferred_table :: proc(s: ^STORE) -> string {
	columns, err := table_columns(s, "sync_apply_deferred")
	if err != "" || len(columns) == 0 {
		return err
	}
	if _, engram := column_pk(columns, "sync_id"); engram {
		return ""
	}
	if fts_count(s, "sync_apply_deferred", "") > 0 {
		return exec_tx(s, "ALTER TABLE sync_apply_deferred RENAME TO sync_apply_deferred_ctxdb_old")
	}
	return exec_tx(s, "DROP TABLE sync_apply_deferred")
}

// engram migrateSyncChunksTable: a table from before chunks had a target, keyed by the chunk alone.
@(private)
migrate_sync_chunks_table :: proc(s: ^STORE) -> string {
	columns, err := table_columns(s, "sync_chunks")
	if err != "" || len(columns) == 0 {
		return err
	}
	target_pk, has_target := column_pk(columns, "target_key")
	chunk_pk, _ := column_pk(columns, "chunk_id")
	if has_target && target_pk == 1 && chunk_pk == 2 {
		return ""
	}
	target := "CASE WHEN trim(ifnull(target_key, '')) = '' THEN 'local' ELSE trim(target_key) END" if has_target else "'local'"
	return exec_tx(s, fmt.tprintf(`
		CREATE TABLE sync_chunks_new (
			target_key  TEXT NOT NULL DEFAULT 'local',
			chunk_id    TEXT NOT NULL,
			imported_at TEXT NOT NULL DEFAULT (datetime('now')),
			PRIMARY KEY (target_key, chunk_id)
		);
		INSERT OR IGNORE INTO sync_chunks_new (target_key, chunk_id, imported_at)
		SELECT %s, chunk_id, imported_at FROM sync_chunks;
		DROP TABLE sync_chunks;
		ALTER TABLE sync_chunks_new RENAME TO sync_chunks;`, target))
}

// engram migrateLegacyObservationsTable: the first engram declared observations.id as a plain INT, so ids could be
// null or repeated. The rows move to a table with a real key: the first row of each id keeps it, the rest get new ones.
@(private)
migrate_legacy_observations_table :: proc(s: ^STORE) -> string {
	columns, err := table_columns(s, "observations")
	if err != "" {
		return err
	}
	if pk, has := column_pk(columns, "id"); !has || pk == 1 {
		return ""
	}
	// Off around the swap, as SQLite asks for a table others refer to; a pragma has no effect inside a transaction.
	if ferr := sqlite.exec(s.db, "PRAGMA foreign_keys=OFF"); ferr != "" {
		return ferr
	}
	defer _ = sqlite.exec(s.db, "PRAGMA foreign_keys=ON")
	return exec_tx(s, `
		CREATE TABLE observations_migrated (
			id         INTEGER PRIMARY KEY AUTOINCREMENT,
			sync_id    TEXT,
			session_id TEXT    NOT NULL,
			type       TEXT    NOT NULL,
			title      TEXT    NOT NULL,
			content    TEXT    NOT NULL,
			tool_name  TEXT,
			project    TEXT,
			scope      TEXT    NOT NULL DEFAULT 'project',
			org        TEXT,
			topic_key  TEXT,
			normalized_hash TEXT,
			revision_count INTEGER NOT NULL DEFAULT 1,
			duplicate_count INTEGER NOT NULL DEFAULT 1,
			last_seen_at TEXT,
			pinned     BOOLEAN NOT NULL DEFAULT 0,
			created_at TEXT    NOT NULL DEFAULT (datetime('now')),
			updated_at TEXT    NOT NULL DEFAULT (datetime('now')),
			deleted_at TEXT,
			review_after TEXT,
			superseded_by_sync_id TEXT,
			expires_at TEXT,
			embedding BLOB,
			embedding_model TEXT,
			embedding_created_at TEXT,
			FOREIGN KEY (session_id) REFERENCES sessions(id)
		);
		INSERT INTO observations_migrated (
			id, sync_id, session_id, type, title, content, tool_name, project, scope, org, topic_key,
			normalized_hash, revision_count, duplicate_count, last_seen_at, pinned, created_at, updated_at,
			deleted_at, review_after, superseded_by_sync_id, expires_at, embedding, embedding_model, embedding_created_at
		)
		SELECT
			CASE WHEN id IS NOT NULL AND ROW_NUMBER() OVER (PARTITION BY id ORDER BY rowid) = 1 THEN CAST(id AS INTEGER) END,
			COALESCE(NULLIF(sync_id, ''), 'obs-' || lower(hex(randomblob(16)))),
			session_id,
			COALESCE(NULLIF(type, ''), 'manual'),
			COALESCE(NULLIF(title, ''), 'Untitled observation'),
			COALESCE(content, ''),
			tool_name,
			project,
			COALESCE(NULLIF(scope, ''), 'project'),
			org,
			NULLIF(topic_key, ''),
			normalized_hash,
			MAX(1, ifnull(revision_count, 1)),
			MAX(1, ifnull(duplicate_count, 1)),
			last_seen_at,
			ifnull(pinned, 0),
			COALESCE(NULLIF(created_at, ''), datetime('now')),
			COALESCE(NULLIF(updated_at, ''), NULLIF(created_at, ''), datetime('now')),
			deleted_at,
			review_after,
			superseded_by_sync_id,
			expires_at,
			embedding,
			embedding_model,
			embedding_created_at
		FROM observations
		ORDER BY id IS NULL, rowid;
		DROP TABLE observations;
		ALTER TABLE observations_migrated RENAME TO observations;
		DROP TABLE IF EXISTS observations_fts;
		CREATE INDEX IF NOT EXISTS idx_obs_session  ON observations(session_id);
		CREATE INDEX IF NOT EXISTS idx_obs_type     ON observations(type);
		CREATE INDEX IF NOT EXISTS idx_obs_project  ON observations(project);
		CREATE INDEX IF NOT EXISTS idx_obs_created  ON observations(created_at DESC);`)
}

// engram's normalizeLegacyObservations and the row repairs of its migrate: what later code takes for granted in a row.
@(private)
normalize_legacy_rows :: proc(s: ^STORE) -> string {
	if err := backfill_session_ownership(s); err != "" {
		return err
	}
	return exec_tx(s, `
		UPDATE observations SET scope = 'project' WHERE scope IS NULL OR scope = '';
		UPDATE observations SET topic_key = NULL WHERE topic_key = '';
		UPDATE observations SET revision_count = 1 WHERE revision_count IS NULL OR revision_count < 1;
		UPDATE observations SET duplicate_count = 1 WHERE duplicate_count IS NULL OR duplicate_count < 1;
		UPDATE observations SET updated_at = created_at WHERE updated_at IS NULL OR updated_at = '';
		UPDATE observations SET sync_id = 'obs-' || lower(hex(randomblob(16))) WHERE sync_id IS NULL OR sync_id = '';
		UPDATE observations SET project = CAST(project AS TEXT) WHERE typeof(project) = 'blob';
		UPDATE user_prompts SET project = '' WHERE project IS NULL;
		UPDATE prompt_tombstones SET project = '' WHERE project IS NULL;
		UPDATE user_prompts SET sync_id = 'prompt-' || lower(hex(randomblob(16))) WHERE sync_id IS NULL OR sync_id = '';`)
}

// engram backfillLegacySessionOwnershipModes: a session from before the column is shared, or project_owned when its id
// is the manual-save one of its own project. One without a project stays unclassified, for the doctor to report.
@(private)
backfill_session_ownership :: proc(s: ^STORE) -> string {
	if err := sqlite.exec(s.db, `
		UPDATE sessions SET ownership_mode = 'shared'
		WHERE ownership_mode IS NULL AND id NOT LIKE 'manual-save-%' AND ifnull(trim(project), '') <> ''`); err != "" {
		return err
	}
	stmt, err := sqlite.prepare(s.db, "SELECT id, project FROM sessions WHERE ownership_mode IS NULL AND ifnull(trim(project), '') <> ''")
	if err != "" {
		return err
	}
	owned := make([dynamic]string, context.temp_allocator)
	for {
		has, serr := sqlite.step(&stmt)
		if serr != "" {
			sqlite.finalize(&stmt)
			return serr
		}
		if !has {
			break
		}
		id := sqlite.column_text(&stmt, 0)
		if strings.has_prefix(id, MANUAL_SESSION_PREFIX) {
			owner, _ := util.NormalizeProject(sqlite.column_text(&stmt, 1))
			named, _ := util.NormalizeProject(id[len(MANUAL_SESSION_PREFIX):])
			if owner != "" && owner == named {
				append(&owned, id)
			}
		}
	}
	sqlite.finalize(&stmt)
	for id in owned {
		if uerr := exec_param(s.db, "UPDATE sessions SET ownership_mode = 'project_owned' WHERE id = ? AND ownership_mode IS NULL", id); uerr != "" {
			return uerr
		}
	}
	return ""
}
