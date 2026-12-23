// Commands over memories: save, search, get, context, timeline, stats, delete, session and prompt.
package main

import "core:fmt"
import "core:strings"

import "project"
import "store"
import "util"

SAVE_USAGE :: "save <title> <content> [--type TYPE] [--project NAME] [--scope SCOPE] [--topic KEY] [--org ORG]"

run_save :: proc(args: []string) {
	a := parse_args(SAVE_USAGE, args, {"--type", "--project", "--scope", "--topic", "--org"}, {}, 2)
	if len(a.positionals) != 2 {
		usage_error(a, "save takes a title and a content")
	}
	title, content := a.positionals[0], a.positionals[1]
	typ := flag(a, "--type", "manual")
	// Before the store opens, so that a bad name or an ambiguous directory leaves no trace.
	project_name := write_project(flag(a, "--project"))
	directory := cwd()
	// --org wins; otherwise the nearest .engram/config.json's, however the project was resolved (engram #776).
	org := strings.trim_space(flag(a, "--org"))
	if org == "" {
		org = project.ConfigOrg(directory)
	}

	s := open_store()
	defer store.Close(s)
	session_id, err := store.ResolveManualSession(s, project_name, directory)
	if err != "" {
		fail(err)
	}
	result, aerr := store.AddObservation(s, store.AddObservationParams{
		org = org,
		session_id = session_id,
		type = typ,
		title = title,
		content = content,
		project = project_name,
		scope = flag(a, "--scope", "project"),
		topic_key = flag(a, "--topic"),
	})
	if aerr != "" {
		fail(aerr)
	}
	fmt.printf("Memory saved: #%d %q (%s)\n", result.id, title, typ)
}

SEARCH_USAGE :: "search <query> [--type TYPE] [--project NAME|--all] [--scope SCOPE] [--org ORG] [--limit N] [--match all|any] [--json]"

run_search :: proc(args: []string) {
	a := parse_args(SEARCH_USAGE, args, {"--type", "--project", "--scope", "--org", "--limit", "--match"}, {"--all", "--json"}, -1)
	query := strings.join(a.positionals[:], " ")
	if strings.trim_space(query) == "" {
		usage_error(a, "search query is required")
	}
	opts := store.SearchOptions{
		type = flag(a, "--type"),
		scope = flag(a, "--scope"),
		org = strings.trim_space(flag(a, "--org")),
		match_mode = flag(a, "--match"),
		limit = int_flag(a, "--limit", 10, 1),
	}

	s := open_store()
	defer store.Close(s)
	opts.project = flags_project(s, a)
	results, err := store.Search(s, query, opts)
	if err != "" {
		fail(err)
	}
	defer delete(results)
	if has_flag(a, "--json") {
		print_json(results)
		return
	}
	if len(results) == 0 {
		fmt.printf("No memories found for: %q\n", query)
		return
	}
	fmt.printf("Found %d memories:\n\n", len(results))
	for r, index in results {
		project_suffix := cat(" | project: ", r.project) if r.project != "" else ""
		org_suffix := cat(" | org: ", r.org) if r.org != "" else ""
		fmt.printf("[%d] #%d (%s) — %s\n    %s\n    %s%s | scope: %s%s\n\n",
			index + 1, r.id, r.type, r.title,
			preview_content(r.content, 300),
			util.FormatLocal(r.created_at), project_suffix, r.scope, org_suffix,
		)
	}
}

GET_USAGE :: "get <id> [--json]"

run_get :: proc(args: []string) {
	a := parse_args(GET_USAGE, args, {}, {"--json"}, 1)
	id := id_argument(a, 0)
	s := open_store()
	defer store.Close(s)
	obs, err := store.GetObservation(s, id)
	if err != "" {
		fail(err)
	}
	if has_flag(a, "--json") {
		print_json(obs)
		return
	}
	fmt.printf("#%d [%s] %s\n", obs.id, obs.type, obs.title)
	fmt.printf("session: %s | project: %s | scope: %s | topic: %s\n", obs.session_id, obs.project, obs.scope, obs.topic_key)
	fmt.printf("created: %s | updated: %s | revisions: %d | duplicates: %d\n\n", util.FormatLocal(obs.created_at), util.FormatLocal(obs.updated_at), obs.revision_count, obs.duplicate_count)
	fmt.println(obs.content)
}

CONTEXT_USAGE :: "context [project] [--project NAME|--all] [--scope SCOPE]"

run_context :: proc(args: []string) {
	a := parse_args(CONTEXT_USAGE, args, {"--project", "--scope"}, {"--all"}, 1)
	explicit := flag(a, "--project")
	if len(a.positionals) == 1 {
		if explicit != "" {
			usage_error(a, "the project is given twice")
		}
		explicit = a.positionals[0]
	}
	s := open_store()
	defer store.Close(s)
	project_name := read_project(s, explicit, has_flag(a, "--all"))
	rendered, err := store.FormatContext(s, project_name, flag(a, "--scope"), store.context_options_default())
	if err != "" {
		fail(err)
	}
	if rendered == "" {
		fmt.println("No previous session memories found.")
		return
	}
	fmt.print(rendered)
}

TIMELINE_USAGE :: "timeline <id> [--before N] [--after N]"

run_timeline :: proc(args: []string) {
	a := parse_args(TIMELINE_USAGE, args, {"--before", "--after"}, {}, 1)
	id := id_argument(a, 0)
	before, after := int_flag(a, "--before", 5), int_flag(a, "--after", 5)
	s := open_store()
	defer store.Close(s)
	result, err := store.Timeline(s, id, before, after)
	if err != "" {
		fail(err)
	}
	defer delete(result.before)
	defer delete(result.after)
	if session, session_ok := result.session_info.?; session_ok {
		fmt.printf("Session: %s (%s)\n", session.project, util.FormatLocal(session.started_at))
		fmt.printf("Total observations in session: %d\n\n", result.total_in_range)
	}
	if len(result.before) > 0 {
		fmt.println("─── Before ───")
		for entry in result.before {
			fmt.printf("  #%d [%s] %s — %s\n", entry.id, entry.type, entry.title, preview_content(entry.content, 150))
		}
		fmt.println()
	}
	fmt.printf(">>> #%d [%s] %s <<<\n", result.focus.id, result.focus.type, result.focus.title)
	fmt.printf("    %s\n", preview_content(result.focus.content, 500))
	fmt.printf("    %s\n\n", util.FormatLocal(result.focus.created_at))
	if len(result.after) > 0 {
		fmt.println("─── After ───")
		for entry in result.after {
			fmt.printf("  #%d [%s] %s — %s\n", entry.id, entry.type, entry.title, preview_content(entry.content, 150))
		}
	}
}

STATS_USAGE :: "stats [--project NAME|--all]"

run_stats :: proc(args: []string) {
	a := parse_args(STATS_USAGE, args, {"--project"}, {"--all"})
	s := open_store()
	defer store.Close(s)
	project_name := flags_project(s, a)
	stats, err := store.GetStatsScope(s, project_name)
	if err != "" {
		fail(err)
	}
	projects := "none yet"
	if len(stats.projects) > 0 {
		projects = strings.join(stats.projects, ", ")
	}
	fmt.println("ctxdb Memory Stats")
	fmt.printf("  Sessions:     %d\n", stats.total_sessions)
	fmt.printf("  Observations: %d\n", stats.total_observations)
	fmt.printf("  Prompts:      %d\n", stats.total_prompts)
	fmt.printf("  Projects:     %s\n", projects)
	fmt.printf("  Database:     %s\n", store.DBPath(s))
}

DELETE_USAGE :: "delete <id> [--hard]\n       ctxdb delete session <id>\n       ctxdb delete prompt <id>\n       ctxdb delete project <name> [--hard]"

run_delete :: proc(args: []string) {
	kind := args[0] if len(args) > 0 else ""
	switch kind {
	case "session":
		a := parse_args("delete session <id>", args[1:], {}, {}, 1)
		if len(a.positionals) != 1 {
			usage_error(a, "a session id is required")
		}
		s := open_store()
		defer store.Close(s)
		if err := store.DeleteSession(s, a.positionals[0]); err != "" {
			fail(err)
		}
		fmt.printf("Session %q deleted\n", a.positionals[0])
	case "prompt":
		a := parse_args("delete prompt <id>", args[1:], {}, {}, 1)
		id := id_argument(a, 0)
		s := open_store()
		defer store.Close(s)
		if err := store.DeletePrompt(s, id); err != "" {
			fail(err)
		}
		fmt.printf("Prompt #%d deleted\n", id)
	case "project":
		a := parse_args("delete project <name> [--hard] [--json]", args[1:], {}, {"--hard", "--json"}, 1)
		if len(a.positionals) != 1 {
			usage_error(a, "a project name is required")
		}
		s := open_store()
		defer store.Close(s)
		result, err := store.DeleteProject(s, a.positionals[0], has_flag(a, "--hard"))
		if err != "" {
			fail(err)
		}
		if has_flag(a, "--json") {
			print_json(result)
			return
		}
		fmt.printf("Project %q %s: %d observations, %d prompts, %d sessions\n", result.project,
			"hard-deleted" if result.hard_delete else "soft-deleted",
			result.observations_deleted, result.prompts_deleted, result.sessions_deleted)
	case:
		a := parse_args(DELETE_USAGE, args, {}, {"--hard"}, 1)
		id := id_argument(a, 0)
		hard := has_flag(a, "--hard")
		s := open_store()
		defer store.Close(s)
		if err := store.DeleteObservation(s, id, hard); err != "" {
			fail(err)
		}
		fmt.printf("Observation #%d %s\n", id, "hard-deleted" if hard else "soft-deleted")
	}
}

SESSION_USAGE :: "session start <id> [--project NAME] [--directory DIR] [--mode shared|project_owned]\n       ctxdb session end <id> [summary]\n       ctxdb session get <id>\n       ctxdb session finalize <id> <summary> [--project NAME]"

run_session :: proc(args: []string) {
	if len(args) == 0 {
		fail(cat("usage: ctxdb ", SESSION_USAGE))
	}
	a := parse_args(SESSION_USAGE, args[1:], {"--project", "--directory", "--mode"}, {}, -1)
	if len(a.positionals) == 0 {
		usage_error(a, "a session id is required")
	}
	id := a.positionals[0]
	rest := strings.join(a.positionals[1:], " ")
	only :: proc(a: Args, flags: ..string) {
		next: for name in a.values {
			for allowed in flags {
				if name == allowed {
					continue next
				}
			}
			usage_error(a, cat("unknown argument: ", name))
		}
	}
	switch args[0] {
	case "start":
		if rest != "" {
			usage_error(a, cat("unexpected argument: ", rest))
		}
		project_name := write_project(flag(a, "--project"))
		s := open_store()
		defer store.Close(s)
		if err := store.StartSession(s, id, project_name, flag(a, "--directory", cwd()), flag(a, "--mode", store.SESSION_OWNERSHIP_SHARED)); err != "" {
			fail(err)
		}
		fmt.println(cat("Session started: ", id))
	case "end":
		only(a)
		s := open_store()
		defer store.Close(s)
		if err := store.EndSession(s, id, rest); err != "" {
			fail(err)
		}
		fmt.println(cat("Session ended: ", id))
	case "get":
		only(a)
		s := open_store()
		defer store.Close(s)
		session, err := store.GetSession(s, id)
		if err != "" {
			fail(err)
		}
		print_json(session)
	case "finalize":
		only(a, "--project")
		project_name := write_project(flag(a, "--project"))
		s := open_store()
		defer store.Close(s)
		result, err := store.FinalizeSession(s, store.Finalize_Session_Params{session_id = id, project = project_name, summary = rest})
		if err != "" {
			fail(err)
		}
		print_json(result)
	case:
		usage_error(a, cat("unknown session command: ", args[0]))
	}
}

PROMPT_USAGE :: "prompt save <session_id> <content> [--project NAME] [--inbox ID]\n       ctxdb prompt search <query> [--project NAME|--all] [--limit N]"

run_prompt :: proc(args: []string) {
	action := args[0] if len(args) > 0 else ""
	switch action {
	case "save":
		a := parse_args("prompt save <session_id> <content> [--project NAME] [--inbox ID]", args[1:], {"--project", "--inbox"}, {}, 2)
		if len(a.positionals) != 2 {
			usage_error(a, "a session id and a content are required")
		}
		project_name := write_project(flag(a, "--project"))
		s := open_store()
		defer store.Close(s)
		id, err := store.AddPrompt(s, store.AddPromptParams{
			session_id = a.positionals[0],
			content = a.positionals[1],
			project = project_name,
			source_inbox_id = flag(a, "--inbox"),
		})
		if err != "" {
			fail(err)
		}
		fmt.printf("Prompt saved: #%d\n", id)
	case "search":
		a := parse_args("prompt search <query> [--project NAME|--all] [--limit N]", args[1:], {"--project", "--limit"}, {"--all"}, -1)
		query := strings.join(a.positionals[:], " ")
		if strings.trim_space(query) == "" {
			usage_error(a, "a query is required")
		}
		limit := int_flag(a, "--limit", 10, 1)
		s := open_store()
		defer store.Close(s)
		prompts, err := store.SearchPrompts(s, query, flags_project(s, a), limit)
		if err != "" {
			fail(err)
		}
		defer delete(prompts)
		if len(prompts) == 0 {
			fmt.printf("No prompts found for: %q\n", query)
			return
		}
		for p in prompts {
			fmt.printf("#%d [%s] %s\n%s\n\n", p.id, p.project, util.FormatLocal(p.created_at), p.content)
		}
	case:
		fail(cat("usage: ctxdb ", PROMPT_USAGE))
	}
}
