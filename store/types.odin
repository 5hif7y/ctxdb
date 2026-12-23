package store

import "core:fmt"
import "core:strings"
import "core:time"

import "../sqlite"

Config :: struct {
	data_dir:               string,
	max_observation_length: int,
	max_context_results:    int,
	max_search_results:     int,
	dedupe_window_minutes:  int,
}

DEFAULT_MAX_OBSERVATION_LENGTH :: 50000
DEFAULT_MAX_CONTEXT_RESULTS :: 20
DEFAULT_MAX_SEARCH_RESULTS :: 20
DEFAULT_DEDUPE_WINDOW_MINUTES :: 15

STORE :: struct {
	db:   ^sqlite.DB,
	cfg:  Config,
	path: string,
}

Session :: struct {
	id:                    string `json:"id"`,
	project:               string `json:"project"`,
	ownership_mode:        string `json:"ownership_mode,omitempty"`,
	directory:             string `json:"directory"`,
	started_at:            string `json:"started_at"`,
	ended_at:              string `json:"ended_at,omitempty"`,
	summary:               string `json:"summary,omitempty"`,
	runtime_lease_expires: string `json:"-"`,
}

SessionSummary :: struct {
	id:                string `json:"id"`,
	project:           string `json:"project"`,
	started_at:        string `json:"started_at"`,
	ended_at:          string `json:"ended_at,omitempty"`,
	summary:           string `json:"summary,omitempty"`,
	observation_count: int    `json:"observation_count"`,
}

Observation :: struct {
	id:                    i64    `json:"id"`,
	sync_id:               string `json:"sync_id"`,
	session_id:            string `json:"session_id"`,
	type:                  string `json:"type"`,
	title:                 string `json:"title"`,
	content:               string `json:"content"`,
	tool_name:             string `json:"tool_name,omitempty"`,
	project:               string `json:"project,omitempty"`,
	scope:                 string `json:"scope"`,
	org:                   string `json:"org,omitempty"`, // engram #776: free-text grouping axis orthogonal to scope; "" unset
	topic_key:             string `json:"topic_key,omitempty"`,
	revision_count:        int    `json:"revision_count"`,
	duplicate_count:       int    `json:"duplicate_count"`,
	last_seen_at:          string `json:"last_seen_at,omitempty"`,
	review_after:          string `json:"review_after,omitempty"`,
	superseded_by_sync_id: string `json:"superseded_by_sync_id,omitempty"`,
	pinned:                bool   `json:"-"`,
	created_at:            string `json:"created_at"`,
	updated_at:            string `json:"updated_at"`,
	deleted_at:            string `json:"deleted_at,omitempty"`,
}

// The lifecycle engram derives from review_after: active, or needs_review once that date is past.
STATE_ACTIVE :: "active"
STATE_NEEDS_REVIEW :: "needs_review"

// Both times are "YYYY-MM-DD HH:MM:SS", with or without a fraction, so they compare as text.
observation_state :: proc(o: Observation, now: string) -> string {
	return STATE_NEEDS_REVIEW if o.review_after != "" && o.review_after <= now else STATE_ACTIVE
}

SearchResult :: struct {
	using _: Observation,
	rank:    f64 `json:"rank"`,
}

SearchPreviewResult :: struct {
	id:           i64                   `json:"id"`,
	sync_id:      string                `json:"sync_id"`,
	type:         string                `json:"type"`,
	title:        string                `json:"title"`,
	preview:      string                `json:"preview"`,
	truncated:    bool                  `json:"truncated"`,
	project:      string                `json:"project,omitempty"`,
	topic_key:    string                `json:"topic_key,omitempty"`,
	scope:        string                `json:"scope"`,
	org:          string                `json:"org,omitempty"`,
	state:        string                `json:"state"`,
	review_after: string                `json:"review_after,omitempty"`,
	pinned:       bool                  `json:"pinned"`,
	created_at:   string                `json:"created_at"`,
	rank:         f64                   `json:"rank"`,
	relations:    [dynamic]Annotation   `json:"relations,omitempty"`,
}

TimelineEntry :: struct {
	id:                    i64    `json:"id"`,
	session_id:            string `json:"session_id"`,
	type:                  string `json:"type"`,
	title:                 string `json:"title"`,
	content:               string `json:"content"`,
	tool_name:             string `json:"tool_name,omitempty"`,
	project:               string `json:"project,omitempty"`,
	scope:                 string `json:"scope"`,
	topic_key:             string `json:"topic_key,omitempty"`,
	revision_count:        int    `json:"revision_count"`,
	duplicate_count:       int    `json:"duplicate_count"`,
	last_seen_at:          string `json:"last_seen_at,omitempty"`,
	superseded_by_sync_id: string `json:"superseded_by_sync_id,omitempty"`,
	created_at:            string `json:"created_at"`,
	updated_at:            string `json:"updated_at"`,
	deleted_at:            string `json:"deleted_at,omitempty"`,
	is_focus:              bool   `json:"is_focus"`,
}

TimelineResult :: struct {
	focus:          Observation     `json:"focus"`,
	before:         []TimelineEntry `json:"before"`,
	after:          []TimelineEntry `json:"after"`,
	session_info:   Maybe(Session)  `json:"session_info"`,
	total_in_range: int             `json:"total_in_range"`,
}

SearchOptions :: struct {
	type:       string,
	project:    string,
	scope:      string,
	limit:      int,
	match_mode: string, // "" | "all" | "any"
	org:        string, // "" no filter
}

AddObservationParams :: struct {
	session_id:   string,
	type:         string,
	title:        string,
	content:      string,
	tool_name:    string,
	project:      string,
	scope:        string,
	topic_key:    string,
	operation_id: string,
	org:          string, // trimmed; "" stores NULL
}

AddObservationResult :: struct {
	id:             i64,
	replayed:       bool,
	original_bytes: int, // of the content once redacted; over the store's limit it was cut
	truncated:      bool,
}

UpdateObservationParams :: struct {
	type:      Maybe(string),
	title:     Maybe(string),
	content:   Maybe(string),
	find:      Maybe(string),
	replace:   Maybe(string),
	project:   Maybe(string),
	scope:     Maybe(string),
	topic_key: Maybe(string),
}

Prompt :: struct {
	source_inbox_id: string `json:"source_inbox_id,omitempty"`,
	id:              i64    `json:"id"`,
	sync_id:         string `json:"sync_id"`,
	session_id:      string `json:"session_id"`,
	content:         string `json:"content"`,
	project:         string `json:"project,omitempty"`,
	created_at:      string `json:"created_at"`,
}

AddPromptParams :: struct {
	session_id:      string,
	content:         string,
	project:         string,
	source_inbox_id: string,
}

Stats :: struct {
	total_sessions:     int      `json:"total_sessions"`,
	total_observations: int      `json:"total_observations"`,
	total_prompts:      int      `json:"total_prompts"`,
	projects:           []string `json:"projects"`,
}

ProjectStats :: struct {
	name:              string   `json:"name"`,
	observation_count: int      `json:"observation_count"`,
	session_count:     int      `json:"session_count"`,
	prompt_count:      int      `json:"prompt_count"`,
	directories:       []string `json:"directories"`,
}

// Stable error strings are part of ctxdb's CLI/MCP contract.
ERR_OBSERVATION_NOT_FOUND :: "observation not found"
ERR_SESSION_NOT_FOUND :: "session not found"
ERR_TITLE_REQUIRED :: "observation title is required"
ERR_CONTENT_REQUIRED :: "observation content is required"
ERR_PROJECT_REQUIRED :: "project is required"
ERR_OPERATION_CONFLICT :: "observation operation conflict"
ERR_OPERATION_EXPIRED :: "observation operation expired"

// Now is the time in UTC as engram's Now writes it, with nanoseconds: it orders the writes of one second, and still
// sorts together with SQLite's datetime().
Now :: proc() -> string {
	now := time.now()
	y, mo, d := time.date(now)
	h, mi, s := time.clock(now)
	return fmt.aprintf("%04d-%02d-%02d %02d:%02d:%02d.%09d", y, int(mo), d, h, mi, s, time.to_unix_nanoseconds(now) % 1_000_000_000)
}

// ComparableTime puts the timestamps a store may hold in one order as text (engram normalizeComparableTimestamp):
// SQLite's shape and RFC 3339, with or without a fraction, become UTC with nanoseconds. Anything else stays as it is.
ComparableTime :: proc(text: string) -> string {
	value := strings.trim_space(text)
	if len(value) < 19 {
		return value
	}
	fraction, rest := "", value[19:]
	if strings.has_prefix(rest, ".") {
		end := 1
		for end < len(rest) && rest[end] >= '0' && rest[end] <= '9' {
			end += 1
		}
		fraction, rest = rest[1:end], rest[end:]
	}
	seconds := strings.concatenate({value[:10], "T", value[11:19], rest if rest != "" else "Z"}, context.temp_allocator)
	t, consumed := time.rfc3339_to_time_utc(seconds)
	if consumed == 0 || consumed != len(seconds) {
		return value
	}
	y, mo, d := time.date(t)
	h, mi, s := time.clock(t)
	fraction = strings.concatenate({fraction, "000000000"}, context.temp_allocator)[:9]
	return fmt.aprintf("%04d-%02d-%02d %02d:%02d:%02d.%s", y, int(mo), d, h, mi, s, fraction)
}
