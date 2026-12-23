// Read-only checks of a store, each with its evidence and a safe next step (engram internal/diagnostic, the local ones).
package diagnostic

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

import "../project"
import "../store"
import "../util"

SESSION_DIRECTORY :: "session_project_directory_mismatch"
SESSION_NAME :: "manual_session_name_project_mismatch"
SESSION_IDENTITY :: "invalid_session_identity"
SESSION_ORPHAN :: "orphaned_observation_session"
RELATION_ORPHAN :: "orphaned_pending_relations"
SESSION_UNOWNED :: "unowned_session_project"
SQLITE_LOCK :: "sqlite_lock_contention"

// Rows of a backlog shown as evidence; the count is always whole.
SAMPLE :: 10

Finding :: struct {
	check_id:              string      `json:"check_id"`,
	severity:              string      `json:"severity"`, // warning, error or blocking
	reason_code:           string      `json:"reason_code"`,
	message:               string      `json:"message"`,
	why:                   string      `json:"why"`,
	evidence:              json.Object `json:"evidence"`,
	safe_next_step:        string      `json:"safe_next_step"`,
	requires_confirmation: bool        `json:"requires_confirmation"`,
}

Check_Result :: struct {
	check_id:              string      `json:"check_id"`,
	result:                string      `json:"result"`, // ok, warning, blocked or error
	severity:              string      `json:"severity"`,
	reason_code:           string      `json:"reason_code"`,
	message:               string      `json:"message"`,
	why:                   string      `json:"why"`,
	evidence:              json.Object `json:"evidence"`,
	safe_next_step:        string      `json:"safe_next_step"`,
	requires_confirmation: bool        `json:"requires_confirmation"`,
	findings:              []Finding   `json:"findings,omitempty"`,
}

Report :: struct {
	status:   string `json:"status"`,
	project:  string `json:"project,omitempty"`,
	version:  string `json:"version"`,
	sqlite:   string `json:"sqlite"`,
	database: string `json:"database"`,
	summary:  struct {
		total:    int `json:"total"`,
		ok:       int `json:"ok"`,
		warnings: int `json:"warnings"`,
		blocked:  int `json:"blocked"`,
		errors:   int `json:"errors"`,
	} `json:"summary"`,
	checks:   []Check_Result `json:"checks"`,
}

Check :: struct {
	code: string,
	// Its findings, and what it looked at when there are none.
	run:  proc(s: ^store.STORE, project_name: string) -> ([]Finding, json.Object, string),
}

CHECKS := []Check{
	{SESSION_IDENTITY, check_session_identity},
	{SESSION_NAME, check_session_name},
	{SESSION_ORPHAN, check_orphaned_sessions},
	{RELATION_ORPHAN, check_orphaned_relations},
	{SESSION_DIRECTORY, check_session_directory},
	{SQLITE_LOCK, check_sqlite_lock},
	{SESSION_UNOWNED, check_unowned_sessions},
}

Codes :: proc() -> string {
	names := make([]string, len(CHECKS))
	for check, i in CHECKS {
		names[i] = check.code
	}
	return strings.join(names, ", ")
}

// Run runs every check, or the one named, over one project or, with "", the whole store. Findings that belong to no
// project show whatever the project is.
Run :: proc(s: ^store.STORE, project_arg, only: string) -> (Report, string) {
	project_name, _ := util.NormalizeProject(project_arg)
	report := Report{
		project = project_name,
		version = util.VERSION,
		sqlite = store.SQLiteVersion(),
		database = store.DBPath(s),
		status = "ok",
	}
	results := make([dynamic]Check_Result)
	for check in CHECKS {
		if only != "" && check.code != only {
			continue
		}
		findings, evidence, err := check.run(s, project_name)
		if err != "" {
			return report, fmt.aprintf("%s: %s", check.code, err)
		}
		append(&results, check_result(check.code, findings, evidence))
	}
	if len(results) == 0 {
		return report, fmt.aprintf("invalid diagnostic check: %q; the checks are %s", only, Codes())
	}
	report.checks = results[:]
	report.summary.total = len(results)
	for r in results {
		switch r.result {
		case "error":
			report.summary.errors += 1
		case "blocked":
			report.summary.blocked += 1
		case "warning":
			report.summary.warnings += 1
		case:
			report.summary.ok += 1
		}
	}
	switch {
	case report.summary.errors > 0:
		report.status = "error"
	case report.summary.blocked > 0:
		report.status = "blocked"
	case report.summary.warnings > 0:
		report.status = "warning"
	}
	return report, ""
}

@(private)
check_result :: proc(code: string, findings: []Finding, evidence: json.Object) -> Check_Result {
	if len(findings) == 0 {
		return {
			check_id = code,
			result = "ok",
			severity = "info",
			reason_code = strings.concatenate({code, "_ok"}),
			message = "No issues detected.",
			why = "What was looked at is as expected.",
			evidence = evidence,
			safe_next_step = "No action required.",
		}
	}
	first := findings[0]
	out := Check_Result{
		check_id = code,
		result = "warning",
		severity = "warning",
		reason_code = first.reason_code,
		message = fmt.aprintf("%d finding(s) detected.", len(findings)),
		why = first.why,
		evidence = evidence,
		safe_next_step = first.safe_next_step,
		findings = findings,
	}
	for f in findings {
		if f.severity == "blocking" {
			out.result, out.severity = "blocked", "blocking"
			break
		}
		if f.severity == "error" {
			out.result, out.severity = "error", "error"
		}
	}
	return out
}

// facts builds the JSON object of an evidence from name, value pairs of strings, integers, booleans and string lists.
@(private)
facts :: proc(pairs: ..any) -> json.Object {
	out := make(json.Object)
	for i := 0; i + 1 < len(pairs); i += 2 {
		name := pairs[i].(string)
		switch v in pairs[i + 1] {
		case string:
			out[name] = json.String(v)
		case int:
			out[name] = json.Integer(v)
		case bool:
			out[name] = json.Boolean(v)
		case []string:
			list := make(json.Array, 0, len(v))
			for text in v {
				append(&list, json.Value(json.String(strings.clone(text))))
			}
			out[name] = list
		case json.Array:
			out[name] = v
		case:
			panic("facts: a value of an unknown type")
		}
	}
	return out
}

// ─── Sessions and their project ─────────────────────────────────────────────

@(private)
Session_Row :: struct {
	id, project, mode, directory: string,
}

@(private)
sessions :: proc(s: ^store.STORE, project_name: string) -> ([]Session_Row, string) {
	rows, err := store.query(s, `
		SELECT id, ifnull(project, ''), ifnull(ownership_mode, ''), ifnull(directory, '') FROM sessions
		WHERE ?1 = '' OR project = ?1 ORDER BY started_at DESC, id`, project_name)
	out := make([]Session_Row, len(rows))
	for row, i in rows {
		out[i] = {row[0], row[1], row[2], row[3]}
	}
	return out, err
}

// Who a session belongs to when its row, its directory and its manual-save name do not agree (engram
// decideSessionProjectAuthority). A repository says it; the plain name of a directory can only confirm the row, and
// then the session's name moves nothing.
@(private)
Authority :: struct {
	from_directory, from_name: string, // the project the row should have, by each evidence; "" when it says nothing
	directory:                 project.Result,
	corroborated:              bool, // the directory's name is the row's project
}

@(private)
Known :: struct {
	projects:    map[string]bool,
	directories: map[string]project.Result,
}

@(private)
known_projects :: proc(s: ^store.STORE) -> (known: Known, err: string) {
	all, serr := sessions(s, "")
	if serr != "" {
		return {}, serr
	}
	for session in all {
		if name, _ := util.NormalizeProject(session.project); name != "" {
			known.projects[name] = true
		}
	}
	return known, ""
}

@(private)
authority :: proc(known: ^Known, session: Session_Row) -> (out: Authority) {
	persisted, _ := util.NormalizeProject(session.project)
	if persisted == "" {
		return
	}
	directory := strings.trim_space(session.directory)
	if directory not_in known.directories {
		found: project.Result
		if directory != "" && os.is_dir(directory) {
			result, err := project.detect(directory)
			switch result.source {
			case project.SOURCE_GIT_REMOTE, project.SOURCE_GIT_ROOT, project.SOURCE_DIR_BASENAME:
				found = result if err == "" else {}
			}
		}
		known.directories[directory] = found
	}
	out.directory = known.directories[directory]
	if out.directory.source == project.SOURCE_DIR_BASENAME {
		out.corroborated = out.directory.project == persisted
		return
	}
	if out.directory.project != "" {
		out.from_directory = out.directory.project if out.directory.project != persisted else ""
		return
	}
	if target := named_project(session.id); known.projects[target] && target != persisted {
		out.from_name = target
	}
	return
}

// The project in a "manual-save-<project>" session id, "" for any other id.
@(private)
named_project :: proc(session_id: string) -> string {
	if !strings.has_prefix(session_id, store.MANUAL_SESSION_PREFIX) {
		return ""
	}
	name, _ := util.NormalizeProject(session_id[len(store.MANUAL_SESSION_PREFIX):])
	return name
}

@(private)
check_session_directory :: proc(s: ^store.STORE, project_name: string) -> ([]Finding, json.Object, string) {
	return session_findings(s, project_name, proc(session: Session_Row, a: Authority) -> (Finding, bool) {
		if a.from_directory == "" {
			return {}, false
		}
		return {
			check_id = SESSION_DIRECTORY,
			severity = "warning",
			reason_code = SESSION_DIRECTORY,
			message = fmt.aprintf("Session %q belongs to %q, but its directory is of %q.", session.id, session.project, a.from_directory),
			why = "Memories saved or looked for from that directory go to another project than the session's.",
			evidence = facts("session_id", session.id, "session_project", session.project, "directory", session.directory,
				"directory_project", a.from_directory, "directory_project_source", a.directory.source, "directory_project_path", a.directory.path),
			safe_next_step = fmt.aprintf("Review it, then `ctxdb doctor repair --project %s --check %s --dry-run`.", session.project, SESSION_DIRECTORY),
			requires_confirmation = true,
		}, true
	})
}

@(private)
check_session_name :: proc(s: ^store.STORE, project_name: string) -> ([]Finding, json.Object, string) {
	return session_findings(s, project_name, proc(session: Session_Row, a: Authority) -> (Finding, bool) {
		if a.from_name == "" {
			return {}, false
		}
		return {
			check_id = SESSION_NAME,
			severity = "warning",
			reason_code = SESSION_NAME,
			message = fmt.aprintf("Manual session %q is named after %q but belongs to %q.", session.id, a.from_name, session.project),
			why = "The name was given with the project; one of the two changed since.",
			evidence = facts("session_id", session.id, "session_project", session.project, "ownership_mode", session.mode, "name_project", a.from_name),
			safe_next_step = fmt.aprintf("Review it, then `ctxdb doctor repair --project %s --check %s --dry-run`.", session.project, SESSION_NAME),
			requires_confirmation = true,
		}, true
	})
}

@(private)
session_findings :: proc(s: ^store.STORE, project_name: string, look: proc(session: Session_Row, a: Authority) -> (Finding, bool)) -> ([]Finding, json.Object, string) {
	rows, err := sessions(s, project_name)
	if err != "" {
		return nil, nil, err
	}
	known, kerr := known_projects(s)
	if kerr != "" {
		return nil, nil, kerr
	}
	out := make([dynamic]Finding)
	for session in rows {
		if finding, found := look(session, authority(&known, session)); found {
			append(&out, finding)
		}
	}
	return out[:], facts("sessions_evaluated", len(rows)), ""
}

// A session with no project, or no valid way of owning one. It shows whatever the project asked about: it has none.
@(private)
check_unowned_sessions :: proc(s: ^store.STORE, project_name: string) -> ([]Finding, json.Object, string) {
	rows, err := sessions(s, "")
	if err != "" {
		return nil, nil, err
	}
	out := make([dynamic]Finding)
	for session in rows {
		name, _ := util.NormalizeProject(session.project)
		mode := strings.trim_space(session.mode)
		if name != "" && (mode == store.SESSION_OWNERSHIP_SHARED || mode == store.SESSION_OWNERSHIP_PROJECT_OWNED) {
			continue
		}
		append(&out, Finding{
			check_id = SESSION_UNOWNED,
			severity = "warning",
			reason_code = SESSION_UNOWNED,
			message = fmt.aprintf("Session %q has no project, or no valid ownership.", session.id),
			why = "Rows from an old store kept what they had; no command guesses whose they are.",
			evidence = facts("session_id", session.id, "session_project", session.project, "ownership_mode", session.mode, "directory", session.directory),
			safe_next_step = fmt.aprintf("Once you know whose it is, `ctxdb projects rescue-ownership --project <name> --session %q`.", session.id),
			requires_confirmation = true,
		})
	}
	return out[:], facts("sessions_evaluated", len(rows)), ""
}

@(private)
check_session_identity :: proc(s: ^store.STORE, project_name: string) -> ([]Finding, json.Object, string) {
	rows, err := store.query(s, `
		SELECT s.id, ifnull(s.project, ''), (SELECT COUNT(*) FROM observations WHERE session_id = s.id), (SELECT COUNT(*) FROM user_prompts WHERE session_id = s.id)
		FROM sessions s WHERE trim(s.id, char(9, 10, 11, 12, 13, 32)) = '' AND (?1 = '' OR s.project = ?1) ORDER BY s.id`, project_name)
	if err != "" {
		return nil, nil, err
	}
	out := make([dynamic]Finding)
	for row in rows {
		append(&out, Finding{
			check_id = SESSION_IDENTITY,
			severity = "blocking",
			reason_code = SESSION_IDENTITY,
			message = fmt.aprintf("A session of %q has a blank id, with %s observations and %s prompts.", row[1], row[2], row[3]),
			why = "Nothing can name it, and neither engram nor git sync takes it.",
			evidence = facts("session_id", row[0], "project", row[1], "observation_count", store.atoi(row[2]), "prompt_count", store.atoi(row[3])),
			safe_next_step = fmt.aprintf("Choose an id for it: `ctxdb doctor repair --project %s --check %s --replacement-id <id> --dry-run`.", row[1], SESSION_IDENTITY),
			requires_confirmation = true,
		})
	}
	return out[:], facts("invalid_source_sessions", len(rows)), ""
}

@(private)
ORPHANED_SESSIONS_SQL :: `
	SELECT o.session_id, ifnull(o.project, ''), COUNT(*), MIN(o.created_at)
	FROM observations o LEFT JOIN sessions s ON s.id = o.session_id
	WHERE s.id IS NULL AND trim(o.session_id, char(9, 10, 11, 12, 13, 32)) <> '' AND (?1 = '' OR o.project = ?1)
	GROUP BY o.session_id, ifnull(o.project, '') ORDER BY o.session_id, 2`

@(private)
check_orphaned_sessions :: proc(s: ^store.STORE, project_name: string) -> ([]Finding, json.Object, string) {
	rows, err := store.query(s, ORPHANED_SESSIONS_SQL, project_name)
	if err != "" {
		return nil, nil, err
	}
	out := make([dynamic]Finding)
	for row in rows {
		append(&out, Finding{
			check_id = SESSION_ORPHAN,
			severity = "warning",
			reason_code = SESSION_ORPHAN,
			message = fmt.aprintf("%s observation(s) of %q refer to session %q, which does not exist.", row[2], row[1], row[0]),
			why = "The timeline and the exports of those observations have no session to hang from.",
			evidence = facts("project", row[1], "session_id", row[0], "observation_count", store.atoi(row[2]), "first_observed_at", row[3]),
			safe_next_step = fmt.aprintf("To give them an ended placeholder session, `ctxdb doctor repair --project %s --check %s --dry-run`.", row[1], SESSION_ORPHAN),
			requires_confirmation = true,
		})
	}
	return out[:], facts("orphaned_session_references", len(rows)), ""
}

// ─── Relations and the database ─────────────────────────────────────────────

@(private)
SOURCE_GONE :: "(NOT EXISTS (SELECT 1 FROM observations o WHERE o.sync_id = r.source_id AND o.deleted_at IS NULL))"
@(private)
TARGET_GONE :: "(NOT EXISTS (SELECT 1 FROM observations o WHERE o.sync_id = r.target_id AND o.deleted_at IS NULL))"

@(private)
check_orphaned_relations :: proc(s: ^store.STORE, project_name: string) -> ([]Finding, json.Object, string) {
	rows, err := store.query(s, "SELECT " + SOURCE_GONE + " + " + TARGET_GONE + " AS gone, COUNT(*) FROM memory_relations r WHERE r.judgment_status = 'pending' GROUP BY gone")
	if err != "" {
		return nil, nil, err
	}
	counts: [3]int
	for row in rows {
		counts[store.atoi(row[0])] = store.atoi(row[1])
	}
	evidence := facts("candidate_count", counts[2], "one_endpoint_missing", counts[1], "live_pending", counts[0])
	if counts[2] == 0 {
		return nil, evidence, ""
	}
	sample, serr := store.query(s, "SELECT r.sync_id FROM memory_relations r WHERE r.judgment_status = 'pending' AND " + SOURCE_GONE + " AND " + TARGET_GONE + " ORDER BY r.id LIMIT ?", SAMPLE)
	if serr != "" {
		return nil, nil, serr
	}
	ids := make([]string, len(sample))
	for row, i in sample {
		ids[i] = row[0]
	}
	return slice.clone([]Finding{{
		check_id = RELATION_ORPHAN,
		severity = "warning",
		reason_code = RELATION_ORPHAN,
		message = fmt.aprintf("%d pending relation(s) are between observations that are both gone and can never be judged.", counts[2]),
		why = "They only make the list of conflicts to judge longer. Repair marks them orphaned, which keeps the rows.",
		evidence = facts("candidate_count", counts[2], "one_endpoint_missing", counts[1], "live_pending", counts[0], "sample", ids),
		safe_next_step = "`ctxdb doctor repair --check " + RELATION_ORPHAN + " --dry-run`.",
		requires_confirmation = true,
	}}), evidence, ""
}

@(private)
check_sqlite_lock :: proc(s: ^store.STORE, project_name: string) -> ([]Finding, json.Object, string) {
	mode, merr := store.query(s, "PRAGMA journal_mode")
	timeout, terr := store.query(s, "PRAGMA busy_timeout")
	checkpoint, cerr := store.query(s, "PRAGMA wal_checkpoint(PASSIVE)")
	for err in ([]string{merr, terr, cerr}) {
		if err != "" {
			return slice.clone([]Finding{{
				check_id = SQLITE_LOCK,
				severity = "error",
				reason_code = "sqlite_lock_probe_failed",
				message = err,
				why = "The state of SQLite's locks could not be read, so contention cannot be ruled out.",
				evidence = facts("error", err),
				safe_next_step = "Close other ctxdb and engram processes and run `ctxdb doctor --check " + SQLITE_LOCK + "` again.",
			}}), facts("probe", "failed"), ""
		}
	}
	busy, busy_timeout := store.atoi(checkpoint[0][0]), store.atoi(timeout[0][0])
	evidence := facts("journal_mode", mode[0][0], "busy_timeout_ms", busy_timeout, "checkpoint_busy", busy,
		"checkpoint_log", store.atoi(checkpoint[0][1]), "checkpointed_frames", store.atoi(checkpoint[0][2]))
	if busy == 0 && busy_timeout > 0 {
		return nil, evidence, ""
	}
	return slice.clone([]Finding{{
		check_id = SQLITE_LOCK,
		severity = "warning",
		reason_code = "sqlite_lock_contention_detected",
		message = "Another process holds the database.",
		why = "Writes wait for it, and fail when it takes longer than the timeout.",
		evidence = evidence,
		safe_next_step = "Let other ctxdb and engram processes finish and run `ctxdb doctor --check " + SQLITE_LOCK + "` again.",
	}}), evidence, ""
}
