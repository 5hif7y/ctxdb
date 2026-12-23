// The conflict scan as the CLI and the HTTP API run it: by words alone, or with each pair judged by an agent CLI.
package conflicts

import "core:sync"
import "core:thread"
import "core:time"

import "../llm"
import "../store"

DEFAULT_MAX_INSERT :: 100
DEFAULT_MAX_SEMANTIC :: 100
DEFAULT_CONCURRENCY :: 5
MAX_CONCURRENCY :: 20
DEFAULT_TIMEOUT :: 60 * time.Second

Options :: struct {
	using page:   store.Scan_Options,
	apply:        bool, // without it nothing is written
	max_insert:   int,
	semantic:     bool,
	runner:       string, // claude or opencode; "" is ENGRAM_AGENT_CLI
	max_semantic: int,
	concurrency:  int,
	timeout:      time.Duration, // of each call
}

Verdict :: struct {
	source_id:  i64    `json:"source_id"`,
	target_id:  i64    `json:"target_id"`,
	relation:   string `json:"relation"`,
	confidence: f64    `json:"confidence"`,
	reasoning:  string `json:"reasoning"`,
	model:      string `json:"model"`,
	applied:    bool   `json:"applied"`,
	error:      string `json:"error,omitempty"`,
}

Result :: struct {
	project:          string    `json:"project,omitempty"`,
	dry_run:          bool      `json:"dry_run"`,
	inspected:        int       `json:"inspected"`,
	candidates_found: int       `json:"candidates_found"`,
	already_related:  int       `json:"already_related"`,
	inserted:         int       `json:"inserted"`,
	// More pairs than max_insert or max_semantic: the page is not done, and has no continuation.
	capped:           bool      `json:"capped"`,
	next_cursor:      Maybe(i64) `json:"next_cursor,omitempty"`,
	judged:           int       `json:"judged,omitempty"`,
	skipped:          int       `json:"skipped,omitempty"`, // unrelated, in a dry run
	errors:           int       `json:"errors,omitempty"`,
	results:          []Verdict `json:"results,omitempty"`,
}

// Scan looks at one page. Without semantic, apply records each new pair as pending; with it, an agent CLI judges each
// pair and apply records the verdict.
Scan :: proc(s: ^store.STORE, options: Options) -> (result: Result, err: string) {
	o := options
	o.max_insert = o.max_insert if o.max_insert > 0 else DEFAULT_MAX_INSERT
	o.max_semantic = o.max_semantic if o.max_semantic > 0 else DEFAULT_MAX_SEMANTIC
	o.concurrency = clamp(o.concurrency, 1, MAX_CONCURRENCY) if o.concurrency > 0 else DEFAULT_CONCURRENCY
	o.timeout = o.timeout if o.timeout > 0 else DEFAULT_TIMEOUT
	if o.semantic {
		// Before any work: which CLI, and that it is one of the two.
		if _, rerr := llm.select_runner(o.runner); rerr != "" {
			return {}, rerr
		}
	}
	page, perr := store.ScanPage(s, o.page)
	if perr != "" {
		return {}, perr
	}
	result = {project = o.project, dry_run = !o.apply, inspected = page.inspected, candidates_found = len(page.pairs)}
	for pair in page.pairs {
		result.already_related += 1 if pair.related else 0
	}
	if o.semantic {
		err = judge_pairs(s, o, page.pairs, &result)
	} else if o.apply {
		for pair in page.pairs {
			if pair.related {
				continue
			}
			if result.inserted == o.max_insert {
				result.capped = true
				break
			}
			if err = store.AddPendingRelation(s, pair); err != "" {
				return
			}
			result.inserted += 1
		}
	}
	if !result.capped && page.next_cursor != 0 {
		result.next_cursor = page.next_cursor
	}
	return
}

// What the workers share. The store has one connection: a verdict is written with the lock held, as soon as it is
// known, so that an interrupted scan keeps what it paid for.
@(private = "file")
Work :: struct {
	s:       ^store.STORE,
	options: Options,
	pairs:   []store.Scan_Pair,
	next:    int,
	lock:    sync.Mutex,
	results: []Verdict,
	skipped: []bool,
}

@(private = "file")
judge_pairs :: proc(s: ^store.STORE, o: Options, pairs: []store.Scan_Pair, result: ^Result) -> string {
	pairs := pairs
	if len(pairs) > o.max_semantic {
		pairs = pairs[:o.max_semantic]
		result.capped = true
	}
	work := Work{s = s, options = o, pairs = pairs, results = make([]Verdict, len(pairs)), skipped = make([]bool, len(pairs))}
	threads := make([]^thread.Thread, min(o.concurrency, len(pairs)))
	defer delete(threads)
	for &t in threads {
		t = thread.create_and_start_with_poly_data(&work, judge_worker)
	}
	for t in threads {
		thread.join(t)
		thread.destroy(t)
	}
	llm.Cleanup()
	for v, i in work.results {
		switch {
		case v.error != "":
			result.errors += 1
		case work.skipped[i]:
			result.skipped += 1
		case:
			result.judged += 1
		}
	}
	result.results = work.results
	return ""
}

@(private = "file")
judge_worker :: proc(work: ^Work) {
	for {
		i := sync.atomic_add(&work.next, 1)
		if i >= len(work.pairs) {
			return
		}
		judge_pair(work, i)
		free_all(context.temp_allocator)
	}
}

@(private = "file")
judge_pair :: proc(work: ^Work, i: int) {
	pair := work.pairs[i]
	out := &work.results[i]
	out.source_id, out.target_id = pair.source.id, pair.target.id

	sync.lock(&work.lock)
	source, serr := store.GetObservation(work.s, pair.source.id)
	target, terr := store.GetObservation(work.s, pair.target.id)
	sync.unlock(&work.lock)
	if serr != "" || terr != "" {
		out.error = serr if serr != "" else terr
		return
	}
	verdict, verr := llm.Compare(
		llm.BuildPrompt(source.sync_id, source.title, source.content, target.sync_id, target.title, target.content),
		work.options.runner, work.options.timeout,
	)
	if verr != "" {
		out.error = verr
		return
	}
	out.relation, out.confidence, out.reasoning, out.model = verdict.relation, verdict.confidence, verdict.reasoning, verdict.model
	if !work.options.apply {
		work.skipped[i] = verdict.relation == store.RELATION_NOT_CONFLICT
		return
	}
	sync.lock(&work.lock)
	defer sync.unlock(&work.lock)
	if _, jerr := store.JudgeBySemantic(work.s, {
		source_id = source.sync_id,
		target_id = target.sync_id,
		relation = verdict.relation,
		confidence = verdict.confidence,
		reasoning = verdict.reasoning,
		model = verdict.model,
	}); jerr != "" {
		out.error = jerr
		return
	}
	out.applied = true
}
