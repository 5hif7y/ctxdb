// The memory context: what a new session should know, as markdown, within a budget.
package store

import "core:fmt"
import "core:slice"
import "core:strings"
import "core:time"
import "core:time/datetime"

import "../util"

// The MCP and HTTP budget (engram agentops): the CLI's is unlimited unless --max-bytes says so.
CONTEXT_DEFAULT_BYTES :: 16384
CONTEXT_MAX_BYTES :: 65536
CONTEXT_MAX_PINNED :: 20

// ContextOptions sizes each section: 0 is its default (5 sessions, 10 prompts, 20 observations, every pinned one), a
// negative number leaves it out. compact drops the text of the observations; older_history adds counts and sampled
// titles of what falls outside the recent ones.
ContextOptions :: struct {
	sessions, pinned, observations, prompts: int,
	compact, older_history:                  bool,
	max_bytes:                               int, // 0 is no limit
}

// FormatContext renders the "## Memory from Previous Sessions" markdown block, "" when there is nothing.
FormatContext :: proc(s: ^STORE, project_name, scope: string, opts: ContextOptions) -> (string, string) {
	sessions: []SessionSummary
	prompts: []Prompt
	pinned, observations: []Observation
	older: []History_Group
	defer {
		delete(sessions)
		delete(prompts)
		delete(pinned)
		delete(observations)
	}
	err: string
	limit :: proc(asked, default: int) -> int {
		return asked if asked != 0 else default
	}
	if opts.sessions >= 0 {
		if sessions, err = RecentSessions(s, project_name, limit(opts.sessions, 5)); err != "" {
			return "", err
		}
	}
	if opts.prompts >= 0 {
		if prompts, err = RecentPrompts(s, project_name, limit(opts.prompts, 10)); err != "" {
			return "", err
		}
	}
	if opts.pinned >= 0 {
		if pinned, err = PinnedObservations(s, project_name, scope); err != "" {
			return "", err
		}
	}
	recent := limit(opts.observations, s.cfg.max_context_results)
	if opts.observations >= 0 {
		if observations, err = RecentUnpinnedObservations(s, project_name, scope, recent); err != "" {
			return "", err
		}
	}
	if opts.older_history {
		if older, err = older_history(s, project_name, scope, max(recent, 0)); err != "" {
			return "", err
		}
	}
	if len(sessions) == 0 && len(prompts) == 0 && len(pinned) == 0 && len(observations) == 0 && len(older) == 0 {
		return "", ""
	}

	b := strings.builder_make()
	strings.write_string(&b, "## Memory from Previous Sessions\n\n")
	if len(sessions) > 0 {
		strings.write_string(&b, "### Recent Sessions\n")
		for sess in sessions {
			summary := cat(": ", util.TruncateRunes(sess.summary, 200)) if sess.summary != "" else ""
			fmt.sbprintf(&b, "- **%s** (%s)%s [%d observations]\n", sess.project, util.FormatLocal(sess.started_at), summary, sess.observation_count)
		}
		strings.write_string(&b, "\n")
	}
	if len(prompts) > 0 {
		strings.write_string(&b, "### Recent User Prompts\n")
		for p in prompts {
			fmt.sbprintf(&b, "- %s: %s\n", util.FormatLocal(p.created_at), util.TruncateRunes(p.content, 200))
		}
		strings.write_string(&b, "\n")
	}
	write_observations(&b, "### Pinned\n", pinned[:min(len(pinned), opts.pinned)] if opts.pinned > 0 else pinned, opts.compact)
	write_observations(&b, "### Recent Observations\n", observations, opts.compact)
	text := strings.to_string(b)

	if len(older) > 0 {
		budget := 2048
		if opts.max_bytes > 0 {
			budget = min(budget, opts.max_bytes / 4)
		}
		if history := render_history(older, budget); history != "" {
			return cat(LimitContextBytes(text, opts.max_bytes - len(history) if opts.max_bytes > 0 else 0), history), ""
		}
	}
	return LimitContextBytes(text, opts.max_bytes), ""
}

@(private = "file")
write_observations :: proc(b: ^strings.Builder, header: string, observations: []Observation, compact: bool) {
	if len(observations) == 0 {
		return
	}
	strings.write_string(b, header)
	for obs in observations {
		if compact {
			fmt.sbprintf(b, "- [%s] **%s**\n", obs.type, obs.title)
		} else {
			fmt.sbprintf(b, "- [%s] **%s**: %s\n", obs.type, obs.title, util.TruncateRunes(obs.content, 300))
		}
	}
	strings.write_string(b, "\n")
}

// LimitContextBytes cuts text to max_bytes, no limit when it is 0, on a whole character and with a mark that says so
// when the mark fits (engram limitContextBytes).
LimitContextBytes :: proc(text: string, max_bytes: int) -> string {
	MARKER :: "\n[truncated]\n"
	if max_bytes <= 0 || len(text) <= max_bytes {
		return text
	}
	if max_bytes < len(MARKER) {
		return util.CutBytes(text, max_bytes)
	}
	return cat(util.CutBytes(text, max_bytes - len(MARKER)), MARKER)
}

// ─── Older history ──────────────────────────────────────────────────────────

// One stretch of calendar outside the recent observations: weeks of this month, earlier months of the quarter, earlier
// quarters of the year, and whole years before it.
@(private = "file")
History_Period :: struct {
	label:      string,
	start, end: datetime.Ordinal, // the end is outside
	samples:    int,
	monthly:    bool,
}

History_Group :: struct {
	label:   string,
	count:   int,
	types:   []string,
	samples: []string,
}

@(private = "file")
history_periods :: proc(today: datetime.Date) -> []History_Period {
	day :: proc(year: i64, month: i64, day: i64) -> datetime.Ordinal {
		return datetime.unsafe_date_to_ordinal({year, i8(month), i8(day)})
	}
	text :: proc(o: datetime.Ordinal) -> string {
		d := datetime.unsafe_ordinal_to_date(o)
		return fmt.aprintf("%04d-%02d-%02d", d.year, d.month, d.day)
	}
	year, month := today.year, i64(today.month)
	now := datetime.unsafe_date_to_ordinal(today)
	this_month := day(year, month, 1)
	next_month := day(year, month + 1, 1) if month < 12 else day(year + 1, 1, 1)
	out := make([dynamic]History_Period)

	for start := this_month; start < next_month; {
		// Weeks end on Sunday.
		days := (8 - i64(datetime.day_of_week(start))) % 7
		end := min(start + datetime.Ordinal(days if days != 0 else 7), next_month)
		append(&out, History_Period{cat(text(start), "–", text(end - 1)), start, end, 3 if now >= start && now < end else 1, false})
		start = end
	}
	quarter := (month - 1) / 3 * 3 + 1
	for m := quarter; m < month; m += 1 {
		append(&out, History_Period{fmt.aprintf("%04d-%02d", year, m), day(year, m, 1), day(year, m + 1, 1), 0, true})
	}
	for q := i64(1); q < quarter; q += 3 {
		append(&out, History_Period{fmt.aprintf("%d Q%d", year, (q - 1) / 3 + 1), day(year, q, 1), day(year, q + 3, 1), 0, false})
	}
	slice.sort_by(out[:], proc(a, b: History_Period) -> bool {
		return a.start > b.start
	})
	return out[:]
}

// older_history counts what the recent observations leave out (engram contextHistory), newest stretch first.
@(private = "file")
older_history :: proc(s: ^STORE, project_arg, scope_arg: string, recent: int) -> ([]History_Group, string) {
	project_name, _ := util.NormalizeProject(project_arg)
	scope := util.NormalizeScope(scope_arg) if scope_arg != "" else ""
	FILTER :: "deleted_at IS NULL AND pinned = 0 AND (?1 = '' OR LOWER(project) = ?1) AND (?2 = '' OR scope = ?2)"
	OLD :: "WITH old AS (SELECT id, type, title, datetime(created_at) AS at FROM observations WHERE " + FILTER +
		" AND id NOT IN (SELECT id FROM observations WHERE " + FILTER + " ORDER BY datetime(created_at) DESC, id DESC LIMIT ?3)) "
	today, _ := time.time_to_datetime(time.now())
	line :: proc(text: string) -> string {
		return strings.join(strings.fields(text), " ")
	}

	groups := make([dynamic]History_Group)
	for p in history_periods(today.date) {
		from, until := ordinal_text(p.start), ordinal_text(p.end)
		counts, err := query(s, OLD + "SELECT type, COUNT(*) FROM old WHERE at >= ?4 AND at < ?5 GROUP BY type ORDER BY type",
			project_name, scope, recent, from, until)
		if err != "" {
			return nil, err
		}
		if len(counts) == 0 {
			continue
		}
		g := History_Group{label = p.label}
		types := make([dynamic]string)
		for row in counts {
			g.count += atoi(row[1])
			append(&types, fmt.aprintf("%s: %s", line(row[0]), row[1]))
		}
		if p.monthly {
			g.types = types[:]
		}
		if p.samples > 0 {
			titles, terr := query(s, OLD + "SELECT id, title FROM old WHERE at >= ?4 AND at < ?5 ORDER BY at DESC, id DESC LIMIT ?6",
				project_name, scope, recent, from, until, p.samples)
			if terr != "" {
				return nil, terr
			}
			samples := make([]string, len(titles))
			for row, i in titles {
				samples[i] = fmt.aprintf("  - Sample #%s: %s\n", row[0], line(row[1]))
			}
			g.samples = samples
		}
		append(&groups, g)
	}
	years, err := query(s, OLD + "SELECT strftime('%Y', at) AS year, COUNT(*) FROM old WHERE at < ?4 GROUP BY year HAVING year IS NOT NULL ORDER BY year DESC",
		project_name, scope, recent, fmt.tprintf("%04d-01-01 00:00:00", today.year))
	if err != "" {
		return nil, err
	}
	for row in years {
		append(&groups, History_Group{label = row[0], count = atoi(row[1])})
	}
	return groups[:], ""
}

@(private = "file")
ordinal_text :: proc(o: datetime.Ordinal) -> string {
	d := datetime.unsafe_ordinal_to_date(o)
	return fmt.aprintf("%04d-%02d-%02d 00:00:00", d.year, d.month, d.day)
}

// Whole lines within the budget, and a note when some did not fit (engram renderContextHistory).
@(private = "file")
render_history :: proc(groups: []History_Group, budget: int) -> string {
	HEADER :: "### Older History\nSamples are titles, not summaries; get one by its id to read it.\n"
	OMITTED :: "- [older groups omitted]\n"
	lines := make([dynamic]string, context.temp_allocator)
	for g in groups {
		types := fmt.tprintf(" (%s)", strings.join(g.types, ", ", context.temp_allocator)) if len(g.types) > 0 else ""
		append(&lines, fmt.tprintf("- %s: %d observations%s\n", g.label, g.count, types))
		append(&lines, ..g.samples)
	}
	b := strings.builder_make()
	strings.write_string(&b, HEADER)
	useful := false
	for text, i in lines {
		reserve := 1 + (len(OMITTED) if i < len(lines) - 1 else 0)
		if strings.builder_len(b) + len(text) + reserve > budget {
			if useful {
				strings.write_string(&b, OMITTED)
			}
			break
		}
		strings.write_string(&b, text)
		useful = true
	}
	if !useful {
		return ""
	}
	strings.write_string(&b, "\n")
	return strings.to_string(b)
}
