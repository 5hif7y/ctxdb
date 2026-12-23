// The projects command: list and current, and the curation of names and owners.
package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"

import "project"
import "store"
import "util"

PROJECTS_USAGE :: "projects list [--org ORG] [--json]\n       ctxdb projects current [--json]\n       ctxdb projects merge --from A,B --to CANONICAL (--dry-run|--apply) [--json]\n       ctxdb projects consolidate [--all] (--dry-run|--apply)\n       ctxdb projects prune [--paths-only] (--dry-run|--apply)\n       ctxdb projects rescue-ownership --project NAME [--session ID]... [--observation ID]... [--prompt ID]... [--json]"

run_projects :: proc(args: []string) {
	action := args[0] if len(args) > 0 else "list"
	rest := args[1:] if len(args) > 0 else nil
	switch action {
	case "list":
		projects_list(rest)
	case "current":
		projects_current(rest)
	case "merge":
		projects_merge(rest)
	case "consolidate":
		projects_consolidate(rest)
	case "prune":
		projects_prune(rest)
	case "rescue-ownership":
		projects_rescue(rest)
	case "--help", "-h":
		fmt.println(cat("usage: ctxdb ", PROJECTS_USAGE))
	case:
		fail(cat("unknown projects command: ", action, "\nusage: ctxdb ", PROJECTS_USAGE))
	}
}

@(private = "file")
projects_list :: proc(args: []string) {
	a := parse_args("projects list [--org ORG] [--json]", args, {"--org"}, {"--json"})
	org := strings.trim_space(flag(a, "--org"))
	s := open_store()
	defer store.Close(s)
	projects, err := store.ListProjectsWithStats(s, org)
	if err != "" {
		fail(err)
	}
	defer delete(projects)
	if has_flag(a, "--json") {
		print_json(projects)
		return
	}
	if len(projects) == 0 {
		fmt.println("No projects found.")
		return
	}
	if org != "" {
		fmt.printf("Projects (%d) — org: %s\n", len(projects), org)
	} else {
		fmt.printf("Projects (%d):\n", len(projects))
	}
	for p in projects {
		fmt.printf("  %-30s %4d obs   %3d %-9s  %3d %s\n", p.name, p.observation_count,
			p.session_count, plural(p.session_count, "session", "sessions"),
			p.prompt_count, plural(p.prompt_count, "prompt", "prompts"))
	}
}

// What a command run here without --project works on, and why; the directory's candidates when it cannot tell. It does
// not open the store.
@(private = "file")
projects_current :: proc(args: []string) {
	a := parse_args("projects current [--json]", args, {}, {"--json"})
	directory := cwd()
	result, err := project.Resolve("", directory)
	// An override never reads .engram/config.json: the org of the directory's config still shows (engram #776).
	if err == "" && result.source != project.SOURCE_CONFIG {
		result.org = project.ConfigOrg(directory)
	}
	if has_flag(a, "--json") {
		Report :: struct {
			using _:    project.Result,
			error:      string `json:"error,omitempty"`,
			error_code: string `json:"error_code,omitempty"`,
			hint:       string `json:"hint,omitempty"`,
		}
		report: Report
		report.project, report.source, report.path = result.project, result.source, result.path
		report.warning, report.org, report.available_projects = result.warning, result.org, result.available_projects
		report.error = err
		if err != "" {
			report.error_code, report.hint = project_error(result, err)
		}
		print_json(report)
		if err != "" {
			os.exit(1)
		}
		return
	}
	if err != "" {
		_, hint := project_error(result, err)
		fail(cat(err, "\n", hint))
	}
	fmt.printf("Project: %s\n", result.project)
	fmt.printf("  Source: %s\n", result.source)
	fmt.printf("  Path:   %s\n", result.path)
	if result.org != "" {
		fmt.printf("  Org:    %s\n", result.org)
	}
	if result.warning != "" {
		fmt.printf("  Note:   %s\n", result.warning)
	}
}

// engram's error codes for a project that does not resolve, and what to do about each.
@(private = "file")
project_error :: proc(result: project.Result, err: string) -> (code, hint: string) {
	switch {
	case result.source == project.SOURCE_AMBIGUOUS:
		return "ambiguous_project", "Pass --project with one of the listed names, run from inside its directory, or name one here with `ctxdb init <name>`."
	case result.source == project.SOURCE_CONFIG:
		return "invalid_project_config", "Fix .engram/config.json, or write it again with `ctxdb init <name> --force`."
	case strings.has_prefix(err, project.ERR_BINDING):
		return "repository_binding_unavailable", "Name the project with `ctxdb init <name>`."
	}
	return "invalid_project", "Set ENGRAM_PROJECT to a name, not a path."
}

// Exactly one of --dry-run and --apply: what changes many rows says so.
@(private = "file")
applies :: proc(a: Args) -> bool {
	dry_run, apply := has_flag(a, "--dry-run"), has_flag(a, "--apply")
	if dry_run == apply {
		usage_error(a, "pass one of --dry-run and --apply")
	}
	return apply
}

@(private = "file")
projects_merge :: proc(args: []string) {
	a := parse_args("projects merge --from A,B --to CANONICAL (--dry-run|--apply) [--json]", args, {"--from", "--to"}, {"--dry-run", "--apply", "--json"})
	from, to := flag(a, "--from"), flag(a, "--to")
	if from == "" || to == "" {
		usage_error(a, "--from and --to are required")
	}
	apply := applies(a)
	sources := strings.split(from, ",")
	defer delete(sources)

	s := open_store()
	defer store.Close(s)
	result: store.Merge_Result
	err: string
	if apply {
		result, err = store.MergeProjects(s, sources, to)
	} else {
		result, err = store.PreviewMergeProjects(s, sources, to)
	}
	if err != "" {
		fail(err)
	}
	if has_flag(a, "--json") {
		print_json(result)
		return
	}
	print_merge(result, apply)
}

@(private = "file")
print_merge :: proc(result: store.Merge_Result, applied: bool) {
	if len(result.sources) == 0 {
		fmt.printf("Nothing to merge into %q.\n", result.canonical)
		return
	}
	fmt.printf("%s %s into %q: %d observations, %d sessions, %d prompts\n",
		"Merged" if applied else "[dry-run] Would merge", strings.join(result.sources, ", "), result.canonical,
		result.observations_updated, result.sessions_updated, result.prompts_updated)
}

// Names that normalize to the same project, merged into that one: those of the current project, or every group with
// --all (engram groupSimilarProjects; names that only look alike are left to projects merge).
@(private = "file")
projects_consolidate :: proc(args: []string) {
	a := parse_args("projects consolidate [--all] (--dry-run|--apply)", args, {}, {"--all", "--dry-run", "--apply"})
	apply := applies(a)
	only := write_project("") if !has_flag(a, "--all") else ""
	s := open_store()
	defer store.Close(s)
	names, err := store.ListProjectNames(s)
	if err != "" {
		fail(err)
	}
	defer delete(names)
	groups := make(map[string][dynamic]string)
	defer delete(groups)
	order := make([dynamic]string)
	defer delete(order)
	for name in names {
		canonical, _ := util.NormalizeProject(name)
		if canonical == "" || canonical == name || (only != "" && canonical != only) {
			continue
		}
		if canonical not_in groups {
			append(&order, canonical)
			groups[canonical] = make([dynamic]string)
		}
		list := &groups[canonical]
		append(list, name)
	}
	if len(order) == 0 {
		fmt.println("No other spelling of a project name found. Nothing to consolidate.")
		return
	}
	for canonical in order {
		sources := groups[canonical][:]
		result: store.Merge_Result
		if apply {
			result, err = store.MergeProjects(s, sources, canonical)
		} else {
			result, err = store.PreviewMergeProjects(s, sources, canonical)
		}
		if err != "" {
			fail(err)
		}
		print_merge(result, apply)
	}
}

@(private = "file")
projects_prune :: proc(args: []string) {
	a := parse_args("projects prune [--paths-only] (--dry-run|--apply)", args, {}, {"--paths-only", "--dry-run", "--apply"})
	apply := applies(a)
	s := open_store()
	defer store.Close(s)
	projects, err := store.ListProjectsWithStats(s)
	if err != "" {
		fail(err)
	}
	defer delete(projects)
	pruned, sessions, prompts := 0, 0, 0
	for p in projects {
		// --paths-only: names an old version took from a path.
		if p.observation_count != 0 || (has_flag(a, "--paths-only") && !strings.contains_any(p.name, `/\`)) {
			continue
		}
		if !apply {
			fmt.printf("  %-30s %3d sessions  %3d prompts\n", p.name, p.session_count, p.prompt_count)
			pruned += 1
			continue
		}
		result, perr := store.PruneProject(s, p.name)
		if perr != "" {
			fmt.eprintfln("Error pruning %q: %s", p.name, perr)
			continue
		}
		pruned += 1
		sessions += result.sessions_deleted
		prompts += result.prompts_deleted
	}
	if apply {
		fmt.printf("Pruned %d project(s): %d sessions, %d prompts removed.\n", pruned, sessions, prompts)
	} else {
		fmt.printf("[dry-run] Would prune %d project(s) without observations.\n", pruned)
	}
}

@(private = "file")
projects_rescue :: proc(args: []string) {
	a := parse_args("projects rescue-ownership --project NAME [--session ID]... [--observation ID]... [--prompt ID]... [--json]",
		args, {"--project", "--session", "--observation", "--prompt"}, {"--json"})
	target := flag(a, "--project")
	if target == "" {
		usage_error(a, "--project is required")
	}
	name, reason := util.ValidateProjectName(target)
	if reason != "" {
		usage_error(a, reason)
	}
	ids :: proc(a: Args, name: string) -> []i64 {
		out := make([]i64, len(a.values[name]))
		for text, i in a.values[name] {
			id, ok := strconv.parse_i64(text, 10)
			if !ok || id <= 0 {
				usage_error(a, fmt.tprintf("invalid %s id %q", name, text))
			}
			out[i] = id
		}
		return out
	}
	params := store.Rescue_Params{
		project = name,
		sessions = a.values["--session"][:],
		observations = ids(a, "--observation"),
		prompts = ids(a, "--prompt"),
	}
	if len(params.sessions) == 0 && len(params.observations) == 0 && len(params.prompts) == 0 {
		usage_error(a, "select at least one --session, --observation or --prompt to rescue")
	}
	s := open_store()
	defer store.Close(s)
	result, err := store.RescueOwnership(s, params)
	if err != "" {
		fail(err)
	}
	if has_flag(a, "--json") {
		print_json(result)
		return
	}
	fmt.printf("Rescued ownership into %q: %d sessions, %d observations, %d prompts\n", name, result.sessions, result.observations, result.prompts)
	if len(result.blocked) == 0 {
		fmt.println("Everything selected now belongs to the target project.")
		return
	}
	fmt.printf("%d selected item(s) were left behind:\n", len(result.blocked))
	for b in result.blocked {
		fmt.printf("  %-11s %-24s %s (owner: %s)\n", b.kind, b.id, b.reason, b.owned_by if b.owned_by != "" else "-")
	}
}
