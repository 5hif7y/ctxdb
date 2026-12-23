package main

import "core:strconv"

import "llm"
import "store"

CONFLICTS_USAGE :: "conflicts list|show|stats|scan|judge|compare [options]"

run_conflicts :: proc(args: []string) {
	if len(args) < 1 {
		fail("usage: ctxdb conflicts list|show|stats|scan|judge|compare")
	}
	action := args[0]
	s := open_store()
	defer store.Close(s)
	switch action {
	case "list":
		project_flag := ""
		status := ""
		limit := 0
		for i := 1; i < len(args); i += 1 {
			switch args[i] {
			case "--project":
				if i + 1 < len(args) { project_flag = args[i + 1]; i += 1 }
			case "--status":
				if i + 1 < len(args) { status = args[i + 1]; i += 1 }
			case "--limit":
				if i + 1 < len(args) { limit = parse_int(args[i + 1], 0); i += 1 }
			}
		}
		items, err := store.ListRelations(s, project_flag, status, limit)
		if err != "" { fail(err) }
		defer delete(items)
		print_json(items)
	case "show":
		if len(args) < 2 { fail("usage: ctxdb conflicts show <relation_sync_id>") }
		rel, err := store.GetRelation(s, args[1])
		if err != "" { fail(err) }
		print_json(rel)
	case "stats":
		project_flag := ""
		for i := 1; i < len(args); i += 1 {
			if args[i] == "--project" && i + 1 < len(args) { project_flag = args[i + 1]; i += 1 }
		}
		stats, err := store.RelationStats(s, project_flag)
		if err != "" { fail(err) }
		print_json(stats)
	case "scan":
		project_flag := ""
		limit := 100
		apply := false
		max_insert := 100
		semantic := false
		runner := ""
		max_semantic := 100
		for i := 1; i < len(args); i += 1 {
			switch args[i] {
			case "--project":
				if i + 1 < len(args) { project_flag = args[i + 1]; i += 1 }
			case "--limit":
				if i + 1 < len(args) { limit = parse_int(args[i + 1], 100); i += 1 }
			case "--apply":
				apply = true
			case "--max-insert":
				if i + 1 < len(args) { max_insert = parse_int(args[i + 1], 100); i += 1 }
			case "--semantic":
				semantic = true
			case "--runner":
				if i + 1 < len(args) { runner = args[i + 1]; i += 1 }
			case "--max-semantic":
				if i + 1 < len(args) { max_semantic = parse_int(args[i + 1], 100); i += 1 }
			}
		}
		if project_flag == "" { project_flag = write_project("") }
		if semantic {
			run_semantic_scan(s, project_flag, limit, apply, runner, max_semantic)
			return
		}
		result, err := store.ScanProject(s, store.Scan_Options{project = project_flag, limit = limit, apply = apply, max_insert = max_insert})
		if err != "" { fail(err) }
		print_json(result)
	case "judge":
		if len(args) < 3 { fail("usage: ctxdb conflicts judge <judgment_id> <relation> [--reason TEXT] [--confidence N]") }
		params := store.Judge_Relation_Params{judgment_id = args[1], relation = args[2], marked_by_actor = "user", marked_by_kind = "human"}
		for i := 3; i < len(args); i += 1 {
			switch args[i] {
			case "--reason":
				if i + 1 < len(args) { params.reason = args[i + 1]; i += 1 }
			case "--evidence":
				if i + 1 < len(args) { params.evidence = args[i + 1]; i += 1 }
			case "--confidence":
				if i + 1 < len(args) { params.confidence = parse_float(args[i + 1], 0); params.has_confidence = true; i += 1 }
			}
		}
		rel, err := store.JudgeRelation(s, params)
		if err != "" { fail(err) }
		print_json(rel)
	case "compare":
		if len(args) < 5 { fail("usage: ctxdb conflicts compare <id_a> <id_b> <relation> <confidence> [--reason TEXT] [--model NAME]") }
		a, err := store.GetObservation(s, i64(parse_int(args[1], 0)))
		if err != "" { fail(err) }
		b, berr := store.GetObservation(s, i64(parse_int(args[2], 0)))
		if berr != "" { fail(berr) }
		reason := ""
		model := ""
		for i := 5; i < len(args); i += 1 {
			switch args[i] {
			case "--reason":
				if i + 1 < len(args) { reason = args[i + 1]; i += 1 }
			case "--model":
				if i + 1 < len(args) { model = args[i + 1]; i += 1 }
			}
		}
		sync_id, jerr := store.JudgeBySemantic(s, store.Judge_By_Semantic_Params{
			source_id = a.sync_id, target_id = b.sync_id, relation = args[3],
			confidence = parse_float(args[4], 0), reasoning = reason, model = model,
		})
		if jerr != "" { fail(jerr) }
		print_json(struct{ sync_id: string `json:"sync_id"` }{sync_id = sync_id})
	case:
		fail("usage: ctxdb conflicts list|show|stats|scan|judge|compare")
	}
}

run_semantic_scan :: proc(s: ^store.STORE, project_name: string, limit: int, apply: bool, runner: string, max_semantic: int) {
	pairs, err := store.FindCandidatePairs(s, project_name, limit, 3)
	if err != "" { fail(err) }
	defer delete(pairs)
	if max_semantic > 0 && len(pairs) > max_semantic {
		pairs = pairs[:max_semantic]
	}
	Semantic_Result :: struct {
		source_id:   i64    `json:"source_id"`,
		target_id:   i64    `json:"target_id"`,
		relation:    string `json:"relation"`,
		confidence:  f64    `json:"confidence"`,
		reasoning:   string `json:"reasoning"`,
		model:       string `json:"model"`,
		applied:     bool   `json:"applied"`,
		error:       string `json:"error,omitempty"`,
	}
	results := make([dynamic]Semantic_Result, 0, len(pairs))
	defer delete(results)
	judged := 0
	for pair in pairs {
		prompt := llm.BuildPrompt(
			pair.source_sync_id, pair.source_title, pair.source_content,
			pair.target_sync_id, pair.target_title, pair.target_content,
		)
		verdict, verr := llm.Compare(prompt, runner)
		item := Semantic_Result{source_id = pair.source_id, target_id = pair.target_id}
		if verr != "" {
			item.error = verr
			append(&results, item)
			continue
		}
		item.relation = verdict.relation
		item.confidence = verdict.confidence
		item.reasoning = verdict.reasoning
		item.model = verdict.model
		if apply {
			_, jerr := store.JudgeBySemantic(s, store.Judge_By_Semantic_Params{
				source_id = pair.source_sync_id,
				target_id = pair.target_sync_id,
				relation = verdict.relation,
				confidence = verdict.confidence,
				reasoning = verdict.reasoning,
				model = verdict.model,
			})
			if jerr != "" {
				item.error = jerr
			} else {
				item.applied = true
				judged += 1
			}
		}
		append(&results, item)
	}
	print_json(struct {
		project:          string            `json:"project"`,
		dry_run:          bool              `json:"dry_run"`,
		candidates_found: int               `json:"candidates_found"`,
		judged:           int               `json:"judged"`,
		results:          []Semantic_Result `json:"results"`,
	}{
		project = project_name,
		dry_run = !apply,
		candidates_found = len(pairs),
		judged = judged,
		results = results[:],
	})
}

parse_int :: proc(text: string, fallback: int) -> int {
	n := 0
	sign := 1
	i := 0
	if len(text) > 0 && text[0] == '-' {
		sign = -1
		i = 1
	}
	if i >= len(text) {
		return fallback
	}
	for ; i < len(text); i += 1 {
		c := text[i]
		if c < '0' || c > '9' {
			return fallback
		}
		n = n * 10 + int(c - '0')
	}
	return n * sign
}

parse_float :: proc(text: string, fallback: f64) -> f64 {
	value, ok := strconv.parse_f64(text)
	if !ok {
		return fallback
	}
	return value
}
