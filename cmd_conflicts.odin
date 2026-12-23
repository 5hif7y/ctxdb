// The conflicts command: relations between memories, and the scan that finds pairs to judge.
package main

import "core:bufio"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"

import "conflicts"
import "store"

CONFLICTS_USAGE :: "conflicts list [--project NAME|--all] [--status pending|judged|orphaned|ignored] [--since TIME] [--limit N] [--json]\n       ctxdb conflicts show <relation> [--json]\n       ctxdb conflicts stats [--project NAME|--all] [--json]\n       ctxdb conflicts scan [--project NAME|--all] [--since TIME] [--limit N] [--cursor ID] [--dry-run|--apply] [--max-insert N]\n              [--semantic [--runner claude|opencode] [--concurrency N] [--timeout-per-call SECONDS] [--max-semantic N] [--yes]] [--json]\n       ctxdb conflicts judge <relation> <verdict> [--reason TEXT] [--evidence TEXT] [--confidence N]\n       ctxdb conflicts compare <id> <id> <verdict> <confidence> [--reason TEXT] [--model NAME]"

run_conflicts :: proc(args: []string) {
	action := args[0] if len(args) > 0 else ""
	rest := args[1:] if len(args) > 0 else nil
	switch action {
	case "list":
		conflicts_list(rest)
	case "show":
		conflicts_show(rest)
	case "stats":
		conflicts_stats(rest)
	case "scan":
		conflicts_scan(rest)
	case "judge":
		conflicts_judge(rest)
	case "compare":
		conflicts_compare(rest)
	case "--help", "-h":
		fmt.println(cat("usage: ctxdb ", CONFLICTS_USAGE))
	case:
		fail(cat("usage: ctxdb ", CONFLICTS_USAGE))
	}
}

@(private = "file")
scope_name :: proc(project_name: string) -> string {
	return project_name if project_name != "" else "all"
}

@(private = "file")
conflicts_list :: proc(args: []string) {
	a := parse_args("conflicts list [--project NAME|--all] [--status STATUS] [--since TIME] [--limit N] [--json]", args,
		{"--project", "--status", "--since", "--limit"}, {"--all", "--json"})
	options := store.List_Relations_Options{status = flag(a, "--status"), since = time_flag(a, "--since"), limit = int_flag(a, "--limit", 50), actionable = true}
	s := open_store()
	defer store.Close(s)
	options.project = flags_project(s, a)
	items, total, err := store.ListRelations(s, options)
	if err != "" {
		fail(err)
	}
	defer delete(items)
	if has_flag(a, "--json") {
		print_json(items)
		return
	}
	fmt.printf("Conflicts (project: %s): %d, showing %d\n", scope_name(options.project), total, len(items))
	for item in items {
		fmt.printf("\n")
		print_relation(item)
	}
}

@(private = "file")
print_relation :: proc(item: store.Relation_Item) {
	fmt.printf("  #%d %s [%s] %s\n", item.id, item.relation, item.judgment_status, item.sync_id)
	fmt.printf("    source: %s — %s\n", item.source_id, preview_content(item.source_title, 60) if item.source_title != "" else "(gone)")
	fmt.printf("    target: %s — %s\n", item.target_id, preview_content(item.target_title, 60) if item.target_title != "" else "(gone)")
	fmt.printf("    created: %s\n", item.created_at)
}

@(private = "file")
conflicts_show :: proc(args: []string) {
	a := parse_args("conflicts show <relation> [--json]        (its number or its sync id)", args, {}, {"--json"}, 1)
	if len(a.positionals) != 1 {
		usage_error(a, "a relation is required")
	}
	s := open_store()
	defer store.Close(s)
	sync_id, ierr := store.RelationSyncID(s, strings.trim_prefix(a.positionals[0], "#"))
	if ierr != "" {
		fail(ierr)
	}
	r, err := store.GetRelation(s, sync_id)
	if err != "" {
		fail(err)
	}
	if has_flag(a, "--json") {
		print_json(r)
		return
	}
	fmt.printf("Relation #%d %s\n", r.id, r.sync_id)
	fmt.printf("  %s [%s]\n", r.relation, r.judgment_status)
	for end in ([][2]string{{"source", r.source_id}, {"target", r.target_id}}) {
		if o, oerr := store.GetObservationBySyncID(s, end[1]); oerr == "" {
			fmt.printf("  %s: #%d %s\n", end[0], o.id, o.title)
		} else {
			fmt.printf("  %s: %s (gone)\n", end[0], end[1])
		}
	}
	confidence := ""
	if value, given := r.confidence.?; given {
		confidence = fmt.tprintf("%g", value)
	}
	for field in ([][2]string{{"confidence", confidence}, {"reason", r.reason}, {"evidence", r.evidence}, {"judged by", r.marked_by_actor}, {"model", r.marked_by_model},
		{"created", r.created_at}, {"updated", r.updated_at}}) {
		if field[1] != "" {
			fmt.printf("  %s: %s\n", field[0], field[1])
		}
	}
}

@(private = "file")
conflicts_stats :: proc(args: []string) {
	a := parse_args("conflicts stats [--project NAME|--all] [--json]", args, {"--project"}, {"--all", "--json"})
	s := open_store()
	defer store.Close(s)
	project_name := flags_project(s, a)
	stats, err := store.RelationStats(s, project_name)
	if err != "" {
		fail(err)
	}
	if has_flag(a, "--json") {
		print_json(stats)
		return
	}
	fmt.printf("Conflicts (project: %s)\n", scope_name(project_name))
	if len(stats.by_judgment_status) == 0 {
		fmt.println("  No relations found.")
	}
	print_counts("By judgment status:", stats.by_judgment_status)
	print_counts("By relation:", stats.by_relation)
}

@(private = "file")
print_counts :: proc(title: string, counts: map[string]int) {
	if len(counts) == 0 {
		return
	}
	names := make([dynamic]string)
	defer delete(names)
	for name in counts {
		append(&names, name)
	}
	slice.sort(names[:])
	fmt.printf("  %s\n", title)
	for name in names {
		fmt.printf("    %-20s %d\n", name, counts[name])
	}
}

@(private = "file")
conflicts_scan :: proc(args: []string) {
	a := parse_args("conflicts scan [--project NAME|--all] [--since TIME] [--limit N] [--cursor ID] [--dry-run|--apply] [--max-insert N] [--semantic [--runner claude|opencode] [--concurrency N] [--timeout-per-call SECONDS] [--max-semantic N] [--yes]] [--json]",
		args, {"--project", "--since", "--limit", "--cursor", "--max-insert", "--runner", "--concurrency", "--timeout-per-call", "--max-semantic"},
		{"--all", "--dry-run", "--apply", "--semantic", "--yes", "--json"})
	if has_flag(a, "--dry-run") && has_flag(a, "--apply") {
		usage_error(a, "--dry-run and --apply cannot be used together")
	}
	options := conflicts.Options{
		since = time_flag(a, "--since"),
		limit = int_flag(a, "--limit", store.SCAN_PAGE, 1),
		cursor = i64(int_flag(a, "--cursor", 0)),
		apply = has_flag(a, "--apply"),
		max_insert = int_flag(a, "--max-insert", conflicts.DEFAULT_MAX_INSERT, 1),
		semantic = has_flag(a, "--semantic"),
		runner = flag(a, "--runner"),
		concurrency = int_flag(a, "--concurrency", conflicts.DEFAULT_CONCURRENCY, 1),
		timeout = time.Duration(int_flag(a, "--timeout-per-call", 60, 1)) * time.Second,
		max_semantic = int_flag(a, "--max-semantic", conflicts.DEFAULT_MAX_SEMANTIC, 1),
	}
	if options.limit > store.SCAN_PAGE {
		usage_error(a, fmt.tprintf("--limit must be between 1 and %d; the next page is at the next_cursor", store.SCAN_PAGE))
	}
	if options.concurrency > conflicts.MAX_CONCURRENCY {
		usage_error(a, fmt.tprintf("--concurrency must be between 1 and %d", conflicts.MAX_CONCURRENCY))
	}
	s := open_store()
	defer store.Close(s)
	options.project = flags_project(s, a)
	if options.semantic && !has_flag(a, "--yes") && !confirm_calls(options.max_semantic) {
		fail("Aborted: no call was made. --yes skips the question.")
	}
	r, err := conflicts.Scan(s, options)
	if err != "" {
		fail(err)
	}
	if has_flag(a, "--json") {
		print_json(r)
		return
	}
	fmt.printf("Conflicts scan (project: %s%s)\n", scope_name(options.project), ", dry run" if r.dry_run else "")
	fmt.printf("  Inspected:       %d\n", r.inspected)
	fmt.printf("  Candidates:      %d, %d of them already related\n", r.candidates_found, r.already_related)
	if options.semantic {
		fmt.printf("  Judged:          %d, unrelated %d, errors %d\n", r.judged, r.skipped, r.errors)
		for v in r.results {
			if v.error != "" {
				fmt.printf("    #%d and #%d: error: %s\n", v.source_id, v.target_id, v.error)
			} else {
				fmt.printf("    #%d %s #%d (%.2f) %s\n", v.source_id, v.relation, v.target_id, v.confidence, v.reasoning)
			}
		}
	} else {
		fmt.printf("  Inserted:        %d\n", r.inserted)
	}
	if next, more := r.next_cursor.?; more {
		fmt.printf("  Next page:       --cursor %d\n", next)
	}
	if r.capped {
		name, value := "--max-insert", options.max_insert
		if options.semantic {
			name, value = "--max-semantic", options.max_semantic
		}
		fmt.printf("WARNING: %s %d was reached, so this page is not done; run it again with --cursor %d and a higher one.\n", name, value, options.cursor)
	}
}

// The calls cost the user's quota: the question goes to standard error, and only a "y" is a yes.
@(private = "file")
confirm_calls :: proc(calls: int) -> bool {
	fmt.eprintf("The semantic scan makes up to %d calls to the agent CLI (about %d input and %d output tokens), on its account.\nContinue? [y/N] ", calls, calls * 300, calls * 50)
	r: bufio.Reader
	bufio.reader_init(&r, os.to_reader(os.stdin))
	defer bufio.reader_destroy(&r)
	answer, _ := bufio.reader_read_string(&r, '\n')
	return strings.to_lower(strings.trim_space(answer)) == "y"
}

@(private = "file")
conflicts_judge :: proc(args: []string) {
	a := parse_args("conflicts judge <relation> <verdict> [--reason TEXT] [--evidence TEXT] [--confidence N]", args, {"--reason", "--evidence", "--confidence"}, {}, 2)
	if len(a.positionals) != 2 {
		usage_error(a, "a relation and a verdict are required")
	}
	params := store.Judge_Relation_Params{
		relation = a.positionals[1],
		reason = flag(a, "--reason"),
		evidence = flag(a, "--evidence"),
		confidence = float_flag(a, "--confidence", 0),
		has_confidence = has_flag(a, "--confidence"),
		marked_by_actor = "user",
		marked_by_kind = "human",
	}
	s := open_store()
	defer store.Close(s)
	err: string
	if params.judgment_id, err = store.RelationSyncID(s, strings.trim_prefix(a.positionals[0], "#")); err != "" {
		fail(err)
	}
	r, jerr := store.JudgeRelation(s, params)
	if jerr != "" {
		fail(jerr)
	}
	print_json(r)
}

@(private = "file")
conflicts_compare :: proc(args: []string) {
	a := parse_args("conflicts compare <id> <id> <verdict> <confidence> [--reason TEXT] [--model NAME]", args, {"--reason", "--model"}, {}, 4)
	if len(a.positionals) != 4 {
		usage_error(a, "two ids, a verdict and a confidence are required")
	}
	ids := [2]i64{id_argument(a, 0), id_argument(a, 1)}
	confidence, ok := strconv.parse_f64(a.positionals[3])
	if !ok {
		usage_error(a, fmt.tprintf("the confidence must be a number, not %q", a.positionals[3]))
	}
	s := open_store()
	defer store.Close(s)
	ends: [2]string
	for id, i in ids {
		o, err := store.GetObservation(s, id)
		if err != "" {
			fail(fmt.tprintf("#%d: %s", id, err))
		}
		ends[i] = o.sync_id
	}
	sync_id, err := store.JudgeBySemantic(s, {
		source_id = ends[0], target_id = ends[1], relation = a.positionals[2],
		confidence = confidence, reasoning = flag(a, "--reason"), model = flag(a, "--model"),
	})
	if err != "" {
		fail(err)
	}
	print_json(struct {
		sync_id: string `json:"sync_id"`,
	}{sync_id})
}
