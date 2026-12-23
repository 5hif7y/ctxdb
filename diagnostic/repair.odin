// Repairs of what the checks find: planned from the store as it is, applied in one transaction after a backup.
package diagnostic

import "core:fmt"
import "core:strings"

import "../project"
import "../sqlite"
import "../store"
import "../util"

Mode :: enum {
	plan,
	dry_run,
	apply,
}

// One thing the repair does, or did.
Action :: struct {
	kind:         string `json:"kind"`, // move_session, create_placeholder_session, rename_session or mark_orphaned
	session_id:   string `json:"session_id,omitempty"`,
	from:         string `json:"from,omitempty"`,
	to:           string `json:"to,omitempty"`,
	evidence:     string `json:"evidence,omitempty"`,
	sessions:     int    `json:"sessions"`,
	observations: int    `json:"observations"`,
	prompts:      int    `json:"prompts"`,
	relations:    int    `json:"relations"`,
}

Skip :: struct {
	session_id:  string `json:"session_id,omitempty"`,
	reason_code: string `json:"reason_code"`,
	message:     string `json:"message"`,
}

Repair :: struct {
	project:     string   `json:"project,omitempty"`,
	check:       string   `json:"check"`,
	mode:        string   `json:"mode"`,
	status:      string   `json:"status"`, // noop, planned, dry_run, applied or blocked
	actions:     []Action `json:"actions"`,
	skipped:     []Skip   `json:"skipped,omitempty"`,
	backup_path: string   `json:"backup_path,omitempty"`,
}

Repair_Options :: struct {
	project, check: string,
	mode:           Mode,
	// Only for SESSION_IDENTITY: the id to give, and which blank one when there are several.
	replacement_id: string,
	source_id:      Maybe(string),
}

REPAIRABLE :: []string{SESSION_DIRECTORY, SESSION_NAME, SESSION_IDENTITY, SESSION_ORPHAN, RELATION_ORPHAN}

// RunRepair plans the repair of one check and, in .apply, does it: a copy of the store goes to backups/ first, and
// the plan is made again inside the transaction, so what is applied is what the store holds then.
RunRepair :: proc(s: ^store.STORE, o: Repair_Options) -> (Repair, string) {
	o := o
	o.project, _ = util.NormalizeProject(o.project)
	if o.project == "" && o.check != RELATION_ORPHAN {
		return {}, "--project is required for this check"
	}
	Job :: struct {
		options: Repair_Options,
		repair:  ^Repair,
	}
	repair: Repair
	err := make_plan(s, o, &repair)
	if err != "" || o.mode != .apply || len(repair.actions) == 0 {
		return repair, err
	}
	err = store.in_tx(s, Job{o, &repair}, proc(s: ^store.STORE, job: Job) -> string {
		repair := job.repair
		if err := make_plan(s, job.options, repair); err != "" || len(repair.actions) == 0 {
			return err
		}
		backup, berr := store.BackupStore(s)
		if berr != "" {
			return berr
		}
		for action in repair.actions {
			if err := apply_action(s, action); err != "" {
				return err
			}
		}
		repair.backup_path = backup
		repair.status = "applied"
		return ""
	})
	return repair, err
}

@(private = "file")
make_plan :: proc(s: ^store.STORE, o: Repair_Options, repair: ^Repair) -> string {
	actions := make([dynamic]Action)
	skipped := make([dynamic]Skip)
	err: string
	switch o.check {
	case SESSION_DIRECTORY, SESSION_NAME:
		err = plan_moves(s, o, &actions, &skipped)
	case SESSION_ORPHAN:
		err = plan_placeholders(s, o, &actions, &skipped)
	case SESSION_IDENTITY:
		err = plan_identity(s, o, &actions, &skipped)
	case RELATION_ORPHAN:
		rows, qerr := store.query(s, "SELECT COUNT(*) FROM memory_relations r WHERE r.judgment_status = 'pending' AND " + SOURCE_GONE + " AND " + TARGET_GONE)
		err = qerr
		if err == "" && rows[0][0] != "0" {
			append(&actions, Action{kind = "mark_orphaned", relations = store.atoi(rows[0][0])})
		}
	case:
		return fmt.aprintf("no repair for check %q; the checks with one are %s", o.check, strings.join(REPAIRABLE, ", "))
	}
	repair^ = {
		project = o.project,
		check = o.check,
		mode = fmt.aprint(o.mode),
		actions = actions[:],
		skipped = skipped[:],
		status = "noop",
	}
	if len(actions) > 0 {
		repair.status = "dry_run" if o.mode == .dry_run else "planned"
	} else if o.check == SESSION_IDENTITY && len(skipped) > 0 {
		repair.status = "blocked"
	}
	return err
}

@(private = "file")
count_rows :: proc(s: ^store.STORE, action: ^Action, project_name: string) -> string {
	err: string
	if action.observations, err = store.query_int(s, "SELECT COUNT(*) FROM observations WHERE session_id = ?1 AND (?2 = '' OR project = ?2)", action.session_id, project_name); err != "" {
		return err
	}
	action.prompts, err = store.query_int(s, "SELECT COUNT(*) FROM user_prompts WHERE session_id = ?1 AND (?2 = '' OR project = ?2)", action.session_id, project_name)
	return err
}

// Sessions of o.project that belong to another one by their repository or their name.
@(private = "file")
plan_moves :: proc(s: ^store.STORE, o: Repair_Options, actions: ^[dynamic]Action, skipped: ^[dynamic]Skip) -> string {
	rows, err := sessions(s, o.project)
	if err != "" {
		return err
	}
	known, kerr := known_projects(s)
	if kerr != "" {
		return kerr
	}
	for session in rows {
		a := authority(&known, session)
		target, evidence := a.from_directory, a.directory.path
		if o.check == SESSION_NAME {
			target, evidence = a.from_name, "session id"
			if named := named_project(session.id); target == "" && named != "" && named != o.project {
				switch {
				case a.corroborated:
					append(skipped, Skip{session.id, "directory_basename_corroborates_persisted_project", "the directory's name is the session's project, so its id does not move it"})
				case !known.projects[named]:
					append(skipped, Skip{session.id, "manual_name_unknown_project", "no session belongs to the project in its id"})
				}
			}
		}
		if target == "" {
			continue
		}
		vetoed, verr := alias_vetoes(s, session.directory, target)
		if verr != "" {
			return verr
		}
		if vetoed {
			append(skipped, Skip{session.id, "project_alias_contradicts_reclassification", "a project alias of this store gives that directory or project another name"})
			continue
		}
		action := Action{kind = "move_session", session_id = session.id, from = o.project, to = target, evidence = evidence, sessions = 1}
		if cerr := count_rows(s, &action, o.project); cerr != "" {
			return cerr
		}
		append(actions, action)
	}
	return ""
}

// Whether an alias engram recorded says the directory, or the project its repository's root is named after, is some
// other project than target. Aliases never move anything by themselves (engram vetoProjectAliasMoves).
@(private = "file")
alias_vetoes :: proc(s: ^store.STORE, directory, target: string) -> (bool, string) {
	key := ""
	if result, err := project.detect(directory); err == "" && (result.source == project.SOURCE_GIT_REMOTE || result.source == project.SOURCE_GIT_ROOT) {
		key = result.path
		if slash := strings.last_index_any(key, `/\`); slash >= 0 {
			key = key[slash + 1:]
		}
		key, _ = util.NormalizeProject(key)
	}
	rows, err := store.query(s, "SELECT project FROM project_aliases WHERE (kind = 'cwd' AND alias_key = ?1) OR (kind = 'key' AND alias_key = ?2)", directory, key)
	for row in rows {
		if row[0] != target {
			return true, ""
		}
	}
	return false, err
}

@(private = "file")
plan_placeholders :: proc(s: ^store.STORE, o: Repair_Options, actions: ^[dynamic]Action, skipped: ^[dynamic]Skip) -> string {
	// Over every project: a session id that two of them refer to belongs to neither.
	rows, err := store.query(s, ORPHANED_SESSIONS_SQL, "")
	if err != "" {
		return err
	}
	for row, i in rows {
		if row[1] != o.project {
			continue
		}
		if (i > 0 && rows[i - 1][0] == row[0]) || (i + 1 < len(rows) && rows[i + 1][0] == row[0]) {
			append(skipped, Skip{row[0], "ambiguous_orphaned_session_project", "observations of several projects refer to the same missing session"})
			continue
		}
		append(actions, Action{kind = "create_placeholder_session", session_id = row[0], to = o.project, evidence = row[3], sessions = 1, observations = store.atoi(row[2])})
	}
	return ""
}

@(private = "file")
plan_identity :: proc(s: ^store.STORE, o: Repair_Options, actions: ^[dynamic]Action, skipped: ^[dynamic]Skip) -> string {
	rows, err := store.query(s, "SELECT id FROM sessions WHERE trim(id, char(9, 10, 11, 12, 13, 32)) = '' AND project = ? ORDER BY id", o.project)
	if err != "" || len(rows) == 0 {
		return err
	}
	chosen := make([dynamic]string, context.temp_allocator)
	for row in rows {
		if wanted, given := o.source_id.?; !given || wanted == row[0] {
			append(&chosen, row[0])
		}
	}
	replacement := o.replacement_id
	reason, message: string
	switch {
	case strings.trim_space(replacement) == "":
		reason, message = "cannot_repair_without_explicit_canonical_session_id", "give the session an id with --replacement-id"
	case len(chosen) != 1:
		reason, message = "ambiguous_or_missing_source", "choose one blank id with --source-id=<id>, exactly as the check shows it"
	case store.validate_session_id(replacement) != "":
		reason, message = "identity_repair_blocked", store.validate_session_id(replacement)
	case:
		used, uerr := store.query_int(s, "SELECT COUNT(*) FROM sessions WHERE id = ?", replacement)
		if uerr != "" {
			return uerr
		}
		if used > 0 {
			reason, message = "identity_repair_blocked", "another session already has that id"
		}
	}
	if reason != "" {
		append(skipped, Skip{chosen[0] if len(chosen) == 1 else "", reason, message})
		return ""
	}
	action := Action{kind = "rename_session", session_id = chosen[0], from = chosen[0], to = replacement, sessions = 1}
	if cerr := count_rows(s, &action, ""); cerr != "" {
		return cerr
	}
	append(actions, action)
	return ""
}

@(private = "file")
apply_action :: proc(s: ^store.STORE, a: Action) -> string {
	run :: proc(s: ^store.STORE, sql: string, binds: ..any) -> string {
		_, err := store.query(s, sql, ..binds)
		return err
	}
	switch a.kind {
	case "move_session":
		mode := store.SESSION_OWNERSHIP_PROJECT_OWNED if named_project(a.session_id) == a.to else store.SESSION_OWNERSHIP_SHARED
		if err := run(s, "UPDATE sessions SET project = ?, ownership_mode = ? WHERE id = ? AND project = ?", a.to, mode, a.session_id, a.from); err != "" {
			return err
		}
		if err := run(s, "UPDATE observations SET project = ? WHERE session_id = ? AND project = ?", a.to, a.session_id, a.from); err != "" {
			return err
		}
		return run(s, "UPDATE user_prompts SET project = ? WHERE session_id = ? AND project = ?", a.to, a.session_id, a.from)
	case "create_placeholder_session":
		return run(s, `INSERT INTO sessions (id, project, ownership_mode, directory, started_at, ended_at, summary)
			VALUES (?1, ?2, 'project_owned', '', ?3, ?3, 'Recovered local placeholder for orphaned observations.')`, a.session_id, a.to, a.evidence)
	case "rename_session":
		// The new row first: the others refer to it.
		if err := run(s, `INSERT INTO sessions (id, project, ownership_mode, directory, started_at, ended_at, summary, runtime_lease_expires_at, local_creation_project)
			SELECT ?, project, ownership_mode, directory, started_at, ended_at, summary, runtime_lease_expires_at, local_creation_project
			FROM sessions WHERE id = ?`, a.to, a.from); err != "" {
			return err
		}
		for table in ([]string{"observations", "user_prompts", "session_finalizations", "memory_relations", "prompt_tombstones"}) {
			if err := run(s, fmt.tprintf("UPDATE %s SET session_id = ? WHERE session_id = ?", table), a.to, a.from); err != "" {
				return err
			}
		}
		return run(s, "DELETE FROM sessions WHERE id = ?", a.from)
	case "mark_orphaned":
		return sqlite.exec(s.db, "UPDATE memory_relations AS r SET judgment_status = 'orphaned', updated_at = datetime('now') WHERE r.judgment_status = 'pending' AND " + SOURCE_GONE + " AND " + TARGET_GONE)
	}
	return fmt.aprintf("unknown repair %q", a.kind)
}
