// Ownership rescue: an explicit project for selected rows that have none.
package store

import "core:fmt"
import "core:strings"

import "../sqlite"
import "../util"

Rescue_Params :: struct {
	project:              string,
	sessions:             []string,
	observations, prompts: []i64,
}

Rescue_Blocked :: struct {
	kind:     string `json:"kind"`,
	id:       string `json:"id"`,
	reason:   string `json:"reason"`,
	owned_by: string `json:"owned_by,omitempty"`,
}

Rescue_Result :: struct {
	sessions:     int              `json:"rescued_sessions"`,
	observations: int              `json:"rescued_observations"`,
	prompts:      int              `json:"rescued_prompts"`,
	complete:     bool             `json:"complete"`, // nothing selected was left behind
	blocked:      []Rescue_Blocked `json:"blocked"`,
}

RESCUE_MISSING :: "missing"
RESCUE_OTHER_OWNER :: "owned_by_other_project"
RESCUE_FOREIGN_RECORDS :: "dependent_record_owned_by_other_project"
RESCUE_SESSION_OUTSIDE :: "session_owned_by_other_project"

// RescueOwnership gives p.project the selected rows that belong to no project, with the sessions they hang from (engram
// RescueNullProjectOwnership). A row another project owns never moves, and neither does a session whose records
// another project owns, nor a record whose session stays with another: what is left behind is reported. One transaction.
RescueOwnership :: proc(s: ^STORE, p: Rescue_Params) -> (Rescue_Result, string) {
	target, _ := util.NormalizeProject(p.project)
	if target == "" {
		return {}, ERR_PROJECT_REQUIRED
	}
	Job :: struct {
		params: Rescue_Params,
		target: string,
		result: ^Rescue_Result,
	}
	result: Rescue_Result
	if err := in_tx(s, Job{p, target, &result}, proc(s: ^STORE, job: Job) -> string {
		err: string
		job.result^, err = rescue_tx(s, job.params, job.target)
		return err
	}); err != "" {
		return {}, err
	}
	return result, ""
}

@(private = "file")
Rescue_Record :: struct {
	table, kind, session, owner: string,
	id:                          i64,
}

@(private = "file")
rescue_tx :: proc(s: ^STORE, p: Rescue_Params, target: string) -> (result: Rescue_Result, err: string) {
	blocked := make([dynamic]Rescue_Blocked)
	records := make([dynamic]Rescue_Record, context.temp_allocator)
	sessions := make([dynamic]string, context.temp_allocator)
	chosen := make(map[string]bool, context.temp_allocator) // sessions in scope; true when the caller named them
	for id in p.sessions {
		if id not_in chosen {
			append(&sessions, id)
		}
		chosen[id] = true
	}
	for group in ([]struct {
		table, kind: string,
		ids:         []i64,
	}{{"observations", "observation", p.observations}, {"user_prompts", "prompt", p.prompts}}) {
		for id in group.ids {
			rows, qerr := query(s, fmt.tprintf("SELECT session_id, ifnull(trim(project), '') FROM %s WHERE id = ?", group.table), id)
			if qerr != "" {
				return {}, qerr
			}
			if len(rows) == 0 {
				append(&blocked, Rescue_Blocked{group.kind, fmt.aprintf("%d", id), RESCUE_MISSING, ""})
				continue
			}
			row := rows[0]
			append(&records, Rescue_Record{group.table, group.kind, row[0], row[1], id})
			if row[0] not_in chosen {
				chosen[row[0]] = false
				append(&sessions, row[0])
			}
		}
	}

	// Which sessions end up the target's, decided before anything is written.
	owned := make(map[string]bool, context.temp_allocator)
	for id in sessions {
		rows, qerr := query(s, "SELECT ifnull(trim(project), ''), ifnull(trim(ownership_mode), '') FROM sessions WHERE id = ?", id)
		if qerr != "" {
			return {}, qerr
		}
		if len(rows) == 0 {
			append(&blocked, Rescue_Blocked{"session", id, RESCUE_MISSING, ""})
			continue
		}
		row := rows[0]
		owner, _ := util.NormalizeProject(row[0])
		if owner != "" && owner != target {
			append(&blocked, Rescue_Blocked{"session", id, RESCUE_OTHER_OWNER, owner})
			continue
		}
		if owner == "" {
			other, oerr := query(s, `
				SELECT project FROM observations WHERE session_id = ?1 AND ifnull(trim(project), '') NOT IN ('', ?2)
				UNION ALL SELECT project FROM user_prompts WHERE session_id = ?1 AND ifnull(trim(project), '') NOT IN ('', ?2)
				LIMIT 1`, id, target)
			if oerr != "" {
				return {}, oerr
			}
			if len(other) > 0 {
				append(&blocked, Rescue_Blocked{"session", id, RESCUE_FOREIGN_RECORDS, other[0][0]})
				continue
			}
		}
		owned[id] = true
		if owner == target && row[1] != "" {
			continue // already whole
		}
		mode := SESSION_OWNERSHIP_SHARED
		if strings.has_prefix(id, MANUAL_SESSION_PREFIX) {
			if named, _ := util.NormalizeProject(id[len(MANUAL_SESSION_PREFIX):]); named == target {
				mode = SESSION_OWNERSHIP_PROJECT_OWNED
			}
		}
		if _, uerr := query(s, "UPDATE sessions SET project = ?, ownership_mode = CASE WHEN ifnull(trim(ownership_mode), '') = '' THEN ? ELSE ownership_mode END WHERE id = ?", target, mode, id); uerr != "" {
			return {}, uerr
		}
		result.sessions += 1
	}

	for r in records {
		owner, _ := util.NormalizeProject(r.owner)
		switch {
		case owner == target:
		case owner != "":
			append(&blocked, Rescue_Blocked{r.kind, fmt.aprintf("%d", r.id), RESCUE_OTHER_OWNER, owner})
		case !owned[r.session]:
			append(&blocked, Rescue_Blocked{r.kind, fmt.aprintf("%d", r.id), RESCUE_SESSION_OUTSIDE, ""})
		case:
			if _, uerr := query(s, fmt.tprintf("UPDATE %s SET project = ? WHERE id = ?", r.table), target, r.id); uerr != "" {
				return {}, uerr
			}
			if r.kind == "prompt" {
				result.prompts += 1
			} else {
				result.observations += 1
			}
		}
	}
	result.blocked = exact_slice(blocked)
	result.complete = len(result.blocked) == 0
	return result, ""
}
