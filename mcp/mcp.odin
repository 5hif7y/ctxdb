// MCP stdio server for ctxdb.
//
// Messages are newline-delimited JSON-RPC 2.0, matching the stdio transport
// used by Engram's Go server. The implementation is intentionally synchronous:
// a single SQLite connection serializes local writes.
#+feature dynamic-literals
package mcp

import "core:bufio"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"

import "../project"
import "../sqlite"
import "../store"
import "../util"

cat :: proc(parts: ..string) -> string {
	return strings.concatenate(parts)
}

SERVER_NAME :: "ctxdb"
SERVER_VERSION :: util.VERSION
PROTOCOL_VERSION :: "2025-06-18"

RPC_Request :: struct {
	jsonrpc: string     `json:"jsonrpc"`,
	id:      json.Value `json:"id"`,
	method:  string     `json:"method"`,
	params:  json.Value `json:"params"`,
}

Property :: struct {
	type:        string `json:"type"`,
	description: string `json:"description,omitempty"`,
}

Schema :: struct {
	type:       string              `json:"type"`,
	properties: map[string]Property `json:"properties"`,
	required:   []string            `json:"required,omitempty"`,
}

Tool :: struct {
	name:        string `json:"name"`,
	description: string `json:"description"`,
	inputSchema: Schema `json:"inputSchema"`,
}

Tool_List :: struct {
	tools: []Tool `json:"tools"`,
}

Text_Content :: struct {
	type: string `json:"type"`,
	text: string `json:"text"`,
}

Call_Result :: struct {
	content: []Text_Content `json:"content"`,
	isError: bool           `json:"isError,omitempty"`,
}

Server_Info :: struct {
	name:    string `json:"name"`,
	version: string `json:"version"`,
}

Capabilities :: struct {
	tools: map[string]bool `json:"tools"`,
}

Init_Result :: struct {
	protocolVersion: string       `json:"protocolVersion"`,
	capabilities:    Capabilities `json:"capabilities"`,
	serverInfo:      Server_Info  `json:"serverInfo"`,
}

JSON_Object_Result :: struct {
	value: string
}

arg_string :: proc(args: json.Object, key: string) -> string {
	v, ok := args[key]
	if !ok {
		return ""
	}
	#partial switch x in v {
	case json.String:
		return string(x)
	case json.Integer:
		return fmt.tprintf("%d", x)
	case json.Float:
		return fmt.tprintf("%g", x)
	case json.Boolean:
		return x ? "true" : "false"
	}
	return ""
}

arg_int :: proc(args: json.Object, key: string, fallback: int) -> int {
	v, ok := args[key]
	if !ok {
		return fallback
	}
	#partial switch x in v {
	case json.Integer:
		return int(x)
	case json.Float:
		return int(x)
	case json.String:
		return store_parse_int(string(x), fallback)
	}
	return fallback
}

arg_float :: proc(args: json.Object, key: string, fallback: f64) -> f64 {
	v, ok := args[key]
	if !ok {
		return fallback
	}
	#partial switch x in v {
	case json.Float:
		return x
	case json.Integer:
		return f64(x)
	case json.String:
		value, parsed := strconv.parse_f64(string(x))
		if parsed { return value }
	}
	return fallback
}

arg_bool :: proc(args: json.Object, key: string, fallback: bool) -> bool {
	v, ok := args[key]
	if !ok {
		return fallback
	}
	#partial switch x in v {
	case json.Boolean:
		return x
	case json.String:
		return string(x) == "true" || string(x) == "1"
	case json.Integer:
		return x != 0
	}
	return fallback
}

arg_present :: proc(args: json.Object, key: string) -> bool {
	_, ok := args[key]
	return ok
}

store_parse_int :: proc(value: string, fallback: int) -> int {
	n := 0
	sign := 1
	i := 0
	if len(value) > 0 && value[0] == '-' {
		sign = -1
		i = 1
	}
	for ; i < len(value); i += 1 {
		c := value[i]
		if c < '0' || c > '9' {
			return fallback
		}
		n = n * 10 + int(c - '0')
	}
	return n * sign
}

schema :: proc(props: map[string]Property, required: []string = nil) -> Schema {
	// A dynamic slice literal is backed by temporary storage; copy it to the
	// heap so schemas remain valid after the tool list construction returns.
	required_slice := required
	if len(required) > 0 {
		required_slice = make([]string, len(required))
		copy(required_slice, required)
	}
	return Schema{type = "object", properties = props, required = required_slice}
}

str_prop :: proc(description: string) -> Property {
	return Property{type = "string", description = description}
}

int_prop :: proc(description: string) -> Property {
	return Property{type = "integer", description = description}
}

bool_prop :: proc(description: string) -> Property {
	return Property{type = "boolean", description = description}
}

tool_list :: proc() -> [dynamic]Tool {
	tools := make([dynamic]Tool, 0, 24)
	append(&tools, Tool{
		name = "mem_save",
		description = "Save an important observation (decision, bugfix, pattern, discovery, config, session summary) to persistent memory.",
		inputSchema = schema(map[string]Property{
			"title" = str_prop("Short, searchable title"),
			"content" = str_prop("Structured content; What / Why / Where / Learned"),
			"type" = str_prop("Category: decision, architecture, bugfix, pattern, config, discovery, learning (default: manual)"),
			"session_id" = str_prop("Existing session identity"),
			"scope" = str_prop("project (default), personal, or global"),
			"topic_key" = str_prop("Topic key for upserts (e.g. architecture/auth-model)"),
			"project" = str_prop("Explicit project name"),
			"operation_id" = str_prop("Optional replay-safe operation id"),
			"org" = str_prop("Optional org — a free-text grouping axis orthogonal to scope. Overrides the org inherited from .engram/config.json for the current directory, if any."),
			"capture_prompt" = bool_prop("Automatically capture the current user prompt when available. Omission defaults to true; false skips capture for automated saves. If present, must be a boolean; other values return capture_prompt must be a boolean before project resolution or writes."),
		}, []string{"title"}),
	})
	append(&tools, Tool{
		name = "mem_search",
		description = "Search past memories. Returns compact results; use mem_get_observation for full content.",
		inputSchema = schema(map[string]Property{
			"query" = str_prop("Search query"),
			"type" = str_prop("Optional observation type filter"),
			"project" = str_prop("Known project; omit for current project"),
			"all_projects" = bool_prop("Search every project"),
			"scope" = str_prop("Optional scope filter"),
			"match_mode" = str_prop("all (default) or any"),
			"org" = str_prop("Filter by org — a free-text grouping axis orthogonal to scope. Omit to apply no org filter."),
			"limit" = int_prop("Max results (default 10)"),
			"response_format" = str_prop("compact: the only form, previews with their state and relations"),
		}, []string{"query"}),
	})
	append(&tools, Tool{
		name = "mem_get_observation",
		description = "Get the full untruncated observation by numeric ID.",
		inputSchema = schema(map[string]Property{
			"id" = int_prop("Observation ID"),
			"include_history" = bool_prop("Add its earlier versions, oldest first, 50 at a time"),
			"history_cursor" = int_prop("The history_cursor of the previous page, for the versions before it"),
		}, []string{"id"}),
	})
	append(&tools, Tool{
		name = "mem_context",
		description = "Get recent session context for the current project.",
		inputSchema = schema(map[string]Property{
			"project" = str_prop("Project name"),
			"all_projects" = bool_prop("Cross-project context"),
			"scope" = str_prop("Optional scope filter: project, personal (in every project unless one is named) or global"),
			"max_bytes" = int_prop("Total context budget in bytes. Default 16384; values above 65536 are clamped to 65536."),
			"compact" = bool_prop("Drop the inline content preview from observation bullets to save tokens."),
			"older_history" = bool_prop("Include a bounded Older History overview with counts and sampled titles outside the recent window."),
		}),
	})
	append(&tools, Tool{
		name = "mem_session_start",
		description = "Register or renew a runtime session.",
		inputSchema = schema(map[string]Property{
			"id" = str_prop("Session ID"),
			"project" = str_prop("Project name"),
			"directory" = str_prop("Working directory"),
		}, []string{"id"}),
	})
	append(&tools, Tool{
		name = "mem_session_end",
		description = "Mark a session as ended and store its summary.",
		inputSchema = schema(map[string]Property{
			"id" = str_prop("Session ID"),
			"summary" = str_prop("Session summary"),
		}, []string{"id"}),
	})
	append(&tools, Tool{
		name = "mem_session_summary",
		description = "Save a session summary as an observation (Goal / Instructions / Discoveries / Accomplished / Next Steps / Relevant Files). It does not end the session: mem_session_finalize does.",
		inputSchema = schema(map[string]Property{
			"content" = str_prop("Full session summary using the Goal/Instructions/Discoveries/Accomplished/Next Steps/Relevant Files format"),
			"session_id" = str_prop("Session ID; omitted, the active session of this project and directory"),
			"project" = str_prop("Optional explicit project for this memory"),
		}, []string{"content"}),
	})
	append(&tools, Tool{
		name = "mem_save_prompt",
		description = "Save a user prompt to persistent memory. Use this to record what the user asked — their intent, questions, and requests — so future sessions have context about the user's goals.",
		inputSchema = schema(map[string]Property{
			"content" = str_prop("The user's prompt text"),
			"directory" = str_prop("Absolute workspace directory for this call when the server starts elsewhere"),
			"cwd" = str_prop("Alias for directory; directory takes precedence."),
			"session_id" = str_prop("Session ID; omitted, the active session of this project and directory"),
			"project" = str_prop("Project name"),
			"source_inbox_id" = str_prop("Optional inbox identity"),
		}, []string{"content"}),
	})
	append(&tools, Tool{
		name = "mem_search_prompts",
		description = "Search stored prompts and return their original content.",
		inputSchema = schema(map[string]Property{
			"query" = str_prop("Prompt search query"),
			"project" = str_prop("Known project"),
			"all_projects" = bool_prop("Search every project"),
			"limit" = int_prop("Max results (default 10)"),
		}, []string{"query"}),
	})
	append(&tools, Tool{
		name = "mem_current_project",
		description = "Detect the current project from the working directory.",
		inputSchema = schema(map[string]Property{}),
	})
	append(&tools, Tool{
		name = "mem_list_projects",
		description = "List every known project with observation, session, and prompt counts.",
		inputSchema = schema(map[string]Property{
			"org" = str_prop("Filter by org — a free-text grouping axis orthogonal to scope. Omit to apply no org filter."),
		}),
	})
	append(&tools, Tool{
		name = "mem_timeline",
		description = "Show chronological context around a specific observation. Use after mem_search to drill into the timeline of events surrounding a search result.",
		inputSchema = schema(map[string]Property{
			"observation_id" = int_prop("The observation ID to center the timeline on (from mem_search results)"),
			"before" = int_prop("Number of observations to show before the focus (default: 5)"),
			"after" = int_prop("Number of observations to show after the focus (default: 5)"),
			"project" = str_prop("Filter by project name (omit for auto-detect)"),
		}, []string{"observation_id"}),
	})
	append(&tools, Tool{
		name = "mem_delete",
		description = "Delete an observation by ID. Soft-delete by default; hard_delete=true is permanent.",
		inputSchema = schema(map[string]Property{
			"id" = int_prop("Observation ID to delete"),
			"expected_project" = str_prop("Explicit expected owner of the observation"),
			"hard_delete" = bool_prop("If true, permanently deletes the observation"),
		}, []string{"id", "expected_project"}),
	})
	append(&tools, Tool{
		name = "mem_update",
		description = "Update an existing observation by ID. Only provided fields change.",
		inputSchema = schema(map[string]Property{
			"id" = int_prop("Observation ID to update"),
			"expected_project" = str_prop("Required expected owner, checked atomically against the observation; independent of the server's current project"),
			"title" = str_prop("New title"),
			"content" = str_prop("New content"),
			"find" = str_prop("Literal text to replace (requires replace)"),
			"replace" = str_prop("Replacement text (requires find)"),
			"type" = str_prop("New type"),
			"scope" = str_prop("New scope"),
			"topic_key" = str_prop("New topic key"),
		}, []string{"id", "expected_project"}),
	})
	append(&tools, Tool{
		name = "mem_stats",
		description = "Return memory-system counters and known projects.",
		inputSchema = schema(map[string]Property{
			"project" = str_prop("Optional project scope"),
		}),
	})
	append(&tools, Tool{
		name = "mem_suggest_topic_key",
		description = "Suggest a stable topic_key for an observation save.",
		inputSchema = schema(map[string]Property{
			"type" = str_prop("Observation type"),
			"title" = str_prop("Observation title"),
			"content" = str_prop("Observation content"),
		}),
	})
	append(&tools, Tool{
		name = "mem_pin",
		description = "Pin an observation so it appears in context.",
		inputSchema = schema(map[string]Property{"id" = int_prop("Observation ID")}, []string{"id"}),
	})
	append(&tools, Tool{
		name = "mem_unpin",
		description = "Unpin an observation.",
		inputSchema = schema(map[string]Property{"id" = int_prop("Observation ID")}, []string{"id"}),
	})
	append(&tools, Tool{
		name = "mem_review",
		description = "List observations due for review or reset one observation's review date.",
		inputSchema = schema(map[string]Property{
			"action" = str_prop("list | mark_reviewed"),
			"project" = str_prop("Project filter for list"),
			"limit" = int_prop("Max results for list"),
			"observation_id" = int_prop("Observation id for mark_reviewed"),
		}, []string{"action"}),
	})
	append(&tools, Tool{
		name = "mem_judge",
		description = "Record a verdict for a pending memory relation (conflict).",
		inputSchema = schema(map[string]Property{
			"judgment_id" = str_prop("Relation sync_id"),
			"relation" = str_prop("related, compatible, scoped, conflicts_with, supersedes, not_conflict"),
			"reason" = str_prop("Optional explanation"),
			"evidence" = str_prop("Optional evidence"),
			"confidence" = Property{type = "number", description = "0.0..1.0"},
			"session_id" = str_prop("Session where the judgment was made"),
		}, []string{"judgment_id", "relation"}),
	})
	append(&tools, Tool{
		name = "mem_judge_many",
		description = "Record 1..32 independent relation verdicts and return ordered outcomes.",
		inputSchema = schema(map[string]Property{
			"judgments" = Property{type = "array", description = "Array of {judgment_id, relation, reason?, evidence?, confidence?}"},
			"session_id" = str_prop("Session id"),
		}, []string{"judgments"}),
	})
	append(&tools, Tool{
		name = "mem_compare",
		description = "Persist a semantic verdict between two observations by integer ID.",
		inputSchema = schema(map[string]Property{
			"memory_id_a" = int_prop("First observation ID"),
			"memory_id_b" = int_prop("Second observation ID"),
			"relation" = str_prop("Verdict verb"),
			"reasoning" = str_prop("Short explanation"),
			"confidence" = Property{type = "number", description = "0.0..1.0"},
			"model" = str_prop("Model identifier"),
		}, []string{"memory_id_a", "memory_id_b", "relation", "reasoning", "confidence"}),
	})
	append(&tools, Tool{
		name = "mem_consolidate",
		description = "Atomically consolidate at least two live observations owned by expected_project. Preview by default without writes; inspect the returned plan, then repeat the exact arguments with confirm=true and its opaque fingerprint. Drift refuses without writes and returns a new preview. Never automatically confirm a replacement plan or retry an uncertain write. Session/scope are inherited; this guarantees local atomicity, not remote visibility.",
		inputSchema = schema(map[string]Property{
			"ids_to_delete" = Property{type = "array", description = "At least two distinct positive integer observation IDs, each at most 9007199254740991"},
			"new_title" = str_prop("Non-empty consolidated survivor title"),
			"new_content" = str_prop("Non-empty summary; store appends the provenance footer"),
			"expected_project" = str_prop("Explicit expected canonical owner of every source, not a target-project override"),
			"type" = str_prop("Optional survivor type; defaults to newest source"),
			"topic_key" = str_prop("Optional explicit survivor topic key"),
			"confirm" = bool_prop("Default false: preview only; true requires the preview fingerprint"),
			"fingerprint" = str_prop("Opaque preview fingerprint, required when confirm=true"),
		}, []string{"ids_to_delete", "new_title", "new_content", "expected_project"}),
	})
	append(&tools, Tool{
		name = "mem_capture_passive",
		description = "Extract Key Learnings / Aprendizajes items from text and save them.",
		inputSchema = schema(map[string]Property{
			"session_id" = str_prop("Session ID"),
			"content" = str_prop("Agent output to scan"),
			"project" = str_prop("Project name"),
			"source" = str_prop("Source label"),
		}, []string{"session_id", "content"}),
	})
	append(&tools, Tool{
		name = "mem_session_finalize",
		description = "Atomically save a session summary observation and end the session.",
		inputSchema = schema(map[string]Property{
			"session_id" = str_prop("Session ID"),
			"project" = str_prop("Project name"),
			"summary" = str_prop("Structured session summary"),
		}, []string{"session_id", "summary"}),
	})
	append(&tools, Tool{
		name = "mem_merge_projects",
		description = "Merge legacy project-name variants into one canonical project.",
		inputSchema = schema(map[string]Property{
			"from" = str_prop("Comma-separated source project names"),
			"to" = str_prop("Canonical project name"),
		}, []string{"from", "to"}),
	})
	append(&tools, Tool{
		name = "mem_doctor",
		description = "Read-only operational diagnostics for the local store.",
		inputSchema = schema(map[string]Property{}),
	})
	return tools
}

result_text :: proc(text: string, is_error := false) -> Call_Result {
	content := make([]Text_Content, 1)
	content[0] = Text_Content{type = "text", text = text}
	return Call_Result{content = content, isError = is_error}
}

json_text :: proc(value: any) -> (string, bool) {
	data, err := json.marshal(value)
	if err != nil {
		return "", false
	}
	return string(data), true
}

// Serve runs the stdio MCP loop until stdin closes.
Serve :: proc(s: ^store.STORE, default_project: string) {
	r: bufio.Reader
	bufio.reader_init(&r, os.to_reader(os.stdin))
	defer bufio.reader_destroy(&r)

	for {
		line, rerr := bufio.reader_read_string(&r, '\n')
		if rerr != nil {
			break
		}
		trimmed := strings.trim_space(line)
		if trimmed == "" {
			continue
		}
		handle_line(s, default_project, trimmed)
	}
}

handle_line :: proc(s: ^store.STORE, default_project: string, line: string) {
	req: RPC_Request
	if err := json.unmarshal_string(line, &req); err != nil {
		write_error(json.Value{}, -32700, "parse error")
		return
	}
	defer json.destroy_value(req.id)
	defer json.destroy_value(req.params)

	if req.method == "notifications/initialized" || req.method == "notifications/cancelled" {
		return
	}
	switch req.method {
	case "initialize":
		write_result(req.id, Init_Result{
			protocolVersion = PROTOCOL_VERSION,
			capabilities = Capabilities{tools = map[string]bool{"listChanged" = false}},
			serverInfo = Server_Info{name = SERVER_NAME, version = SERVER_VERSION},
		})
	case "ping":
		write_result(req.id, struct{}{})
	case "tools/list":
		tools := tool_list()
		write_result(req.id, Tool_List{tools = tools[:]})
		for i in 0 ..< len(tools) {
			delete(tools[i].inputSchema.properties)
			if tools[i].inputSchema.required != nil {
				delete(tools[i].inputSchema.required)
			}
		}
		delete(tools)
	case "tools/call":
		handle_tool_call(s, default_project, req.id, req.params)
	case "resources/list":
		write_result(req.id, struct{ resources: []string } {resources = []string{}})
	case "prompts/list":
		write_result(req.id, struct{ prompts: []string } {prompts = []string{}})
	case:
		write_error(req.id, -32601, cat("method not found: ", req.method))
	}
}

handle_tool_call :: proc(s: ^store.STORE, default_project: string, id: json.Value, params: json.Value) {
	name_value, name_err := json.match(params, "name", flags = {.Ignore_Key_Not_Found})
	if name_err != .None {
		write_tool_error(id, "missing tool name")
		return
	}
	name: string
	#partial switch v in name_value {
	case json.String:
		name = string(v)
	case:
		write_tool_error(id, "tool name must be a string")
		return
	}
	args_value, args_err := json.match(params, "arguments", flags = {.Ignore_Key_Not_Found})
	args: json.Object
	if args_err == .None {
		if object, ok := args_value.(json.Object); ok {
			args = object
		}
	}

	switch name {
	case "mem_current_project":
		cwd, _ := os.getwd(context.allocator)
		result, err := project.Resolve(default_project, cwd)
		if err != "" {
			write_tool_error(id, err)
			return
		}
		// An override never reads .engram/config.json: the org of the directory's config still shows (engram #776).
		if result.source != project.SOURCE_CONFIG {
			result.org = project.ConfigOrg(cwd)
		}
		text, _ := json_text(result)
		write_tool_result(id, text)
	case "mem_save":
		handle_save(s, default_project, id, args)
	case "mem_search":
		handle_search(s, default_project, id, args)
	case "mem_get_observation":
		obs_id := i64(arg_int(args, "id", 0))
		obs, err := store.GetObservation(s, obs_id)
		if err != "" {
			write_tool_error(id, err)
			return
		}
		state := store.observation_state(obs, store.Now())
		if !arg_bool(args, "include_history", false) {
			text, _ := json_text(struct {
				using observation: store.Observation,
				state:             string `json:"state"`,
			}{observation = obs, state = state})
			write_tool_result(id, text)
			return
		}
		page, perr := store.GetObservationVersions(s, obs_id, max(arg_int(args, "history_cursor", 0), 0))
		if perr != "" {
			write_tool_error(id, perr)
			return
		}
		text, _ := json_text(struct {
			using observation: store.Observation,
			state:             string `json:"state"`,
			using _:           store.Version_Page,
		}{obs, state, page})
		write_tool_result(id, text)
	case "mem_context":
		write_context(s, default_project, id, args)
	case "mem_session_start":
		handle_session_start(s, default_project, id, args)
	case "mem_session_end":
		session_id := arg_string(args, "id")
		if err := store.EndSession(s, session_id, arg_string(args, "summary")); err != "" {
			write_tool_error(id, err)
			return
		}
		write_tool_result(id, cat("Session ended: ", session_id))
	case "mem_session_summary":
		handle_session_summary(s, default_project, id, args)
	case "mem_save_prompt":
		handle_save_prompt(s, default_project, id, args)
	case "mem_search_prompts":
		handle_search_prompts(s, default_project, id, args)
	case "mem_list_projects":
		projects, err := store.ListProjectsWithStats(s, strings.trim_space(arg_string(args, "org")))
		if err != "" {
			write_tool_error(id, err)
			return
		}
		defer delete(projects)
		text, _ := json_text(projects)
		write_tool_result(id, text)
	case "mem_timeline":
		handle_timeline(s, default_project, id, args)
	case "mem_delete":
		// The caller asserts the owner, checked in the same transaction as the delete (engram handleDelete).
		expected := arg_string(args, "expected_project")
		if _, verr := store.ValidateExpectedProject(expected); verr != "" {
			write_tool_error(id, verr)
			return
		}
		target := i64(arg_int(args, "id", 0))
		if target == 0 {
			write_tool_error(id, "id is required")
			return
		}
		hard := arg_bool(args, "hard_delete", false)
		if err := store.DeleteObservationForProject(s, target, expected, hard); err != "" {
			write_tool_error(id, cat("Failed to delete memory: ", err))
			return
		}
		write_tool_result(id, fmt.tprintf("Memory #%d %s", target, "permanently deleted" if hard else "soft-deleted"))
	case "mem_update":
		handle_update(s, id, args)
	case "mem_stats":
		handle_stats(s, default_project, id, args)
	case "mem_suggest_topic_key":
		write_tool_result(id, store.SuggestTopicKey(
			arg_string(args, "type"), arg_string(args, "title"), arg_string(args, "content"),
		))
	case "mem_pin":
		if err := store.PinObservation(s, i64(arg_int(args, "id", 0)), true); err != "" {
			write_tool_error(id, err)
			return
		}
		write_tool_result(id, "Observation pinned")
	case "mem_unpin":
		if err := store.PinObservation(s, i64(arg_int(args, "id", 0)), false); err != "" {
			write_tool_error(id, err)
			return
		}
		write_tool_result(id, "Observation unpinned")
	case "mem_review":
		handle_review(s, default_project, id, args)
	case "mem_judge":
		handle_judge(s, id, args)
	case "mem_judge_many":
		handle_judge_many(s, id, args)
	case "mem_compare":
		handle_compare(s, id, args)
	case "mem_consolidate":
		handle_consolidate(s, id, args)
	case "mem_capture_passive":
		handle_capture_passive(s, default_project, id, args)
	case "mem_session_finalize":
		handle_session_finalize(s, default_project, id, args)
	case "mem_merge_projects":
		handle_merge_projects(s, id, args)
	case "mem_doctor":
		handle_doctor(s, id)
	case:
		write_tool_error(id, cat("unknown tool: ", name))
	}
}

resolve_project_arg :: proc(s: ^store.STORE, default_project: string, args: json.Object) -> (string, string) {
	explicit := arg_string(args, "project")
	if explicit == "" {
		explicit = default_project
	}
	cwd, _ := os.getwd(context.allocator)
	return store.ResolveCurrentProject(s, explicit, cwd)
}

handle_save :: proc(s: ^store.STORE, default_project: string, id: json.Value, args: json.Object) {
	title := arg_string(args, "title")
	content := arg_string(args, "content")
	if content == "" {
		content = arg_string(args, "observation")
	}
	if strings.trim_space(title) == "" {
		write_tool_error(id, store.ERR_TITLE_REQUIRED)
		return
	}
	// capture_prompt: omitted is true; anything but a boolean is refused before project resolution or writes.
	capture_prompt := true
	if value, present := args["capture_prompt"]; present {
		option, is_bool := value.(json.Boolean)
		if !is_bool {
			write_tool_error(id, "capture_prompt must be a boolean")
			return
		}
		capture_prompt = bool(option)
	}
	project_name, err := resolve_project_arg(s, default_project, args)
	if err != "" {
		write_tool_error(id, err)
		return
	}
	cwd, _ := os.getwd(context.allocator)
	session_id := arg_string(args, "session_id")
	if session_id == "" {
		session_id, err = store.ActiveSessionForDirectory(s, project_name, cwd)
		if err != "" {
			write_tool_error(id, err)
			return
		}
	}
	typ := arg_string(args, "type")
	if typ == "" {
		typ = "manual"
	}
	// An org given wins; otherwise the nearest .engram/config.json's, however the project was resolved (engram #776).
	org := strings.trim_space(arg_string(args, "org"))
	if org == "" {
		org = project.ConfigOrg(cwd)
	}
	result, aerr := store.AddObservation(s, store.AddObservationParams{
		org = org,
		session_id = session_id,
		type = typ,
		title = title,
		content = content,
		project = project_name,
		scope = arg_string(args, "scope"),
		topic_key = arg_string(args, "topic_key"),
		operation_id = arg_string(args, "operation_id"),
	})
	if aerr != "" {
		write_tool_error(id, aerr)
		return
	}
	// The prompt mem_save_prompt last recorded for this session and project, kept as a prompt of its own unless the
	// session already has it; a failure does not fail the save (engram CapturePromptForSave).
	if capture_prompt {
		if current, known := current_prompts[session_id]; known && current.project == project_name && current.content != "" {
			if _, _, perr := store.AddPromptIfMissing(s, store.AddPromptParams{session_id = session_id, content = current.content, project = project_name}); perr != "" {
				fmt.eprintfln("ctxdb: auto prompt capture error (non-fatal): %s", perr)
			}
		}
	}
	message := fmt.tprintf("%s: #%d %q (%s)", "Memory save replayed" if result.replayed else "Memory saved", result.id, title, typ)
	report, derr := store.DescribeSave(s, result, true)
	if derr != "" {
		// The save is done; only the look for conflicts is not.
		fmt.eprintfln("ctxdb: conflict detection error (non-fatal): %s", derr)
		message = cat(message, "\nCONFLICT DETECTION INCOMPLETE — the observation is saved.")
	}
	if result.truncated {
		message = fmt.tprintf("%s\nWARNING: content was truncated from %d to %d bytes. Consider splitting into smaller observations.", message, result.original_bytes, s.cfg.max_observation_length)
	}
	if len(report.candidates) > 0 {
		message = fmt.tprintf("%s\nCONFLICT REVIEW PENDING — %d candidate(s); use mem_judge with each judgment_id to record verdicts.", message, len(report.candidates))
	}
	text, _ := json_text(struct {
		result:  string `json:"result"`,
		using _: store.Save_Report,
	}{message, report})
	write_tool_result(id, text)
}

handle_search :: proc(s: ^store.STORE, default_project: string, id: json.Value, args: json.Object) {
	query := arg_string(args, "query")
	// Results are previews already; the argument is engram's.
	if format := arg_string(args, "response_format"); format != "" && format != "compact" {
		write_tool_error(id, fmt.tprintf("invalid response_format %q: must be \"compact\"", format))
		return
	}
	all_projects := arg_bool(args, "all_projects", false) || personal_everywhere(args)
	project_name := ""
	err := ""
	if !all_projects {
		project_name, err = resolve_project_arg(s, default_project, args)
		if err != "" {
			write_tool_error(id, err)
			return
		}
	}
	results, serr := store.Search(s, query, store.SearchOptions{
		type = arg_string(args, "type"),
		project = project_name,
		scope = arg_string(args, "scope"),
		limit = arg_int(args, "limit", 10),
		// engram's name is match_mode; match stays as an alias for callers of earlier ctxdb.
		match_mode = arg_string(args, "match_mode") if arg_present(args, "match_mode") else arg_string(args, "match"),
		org = strings.trim_space(arg_string(args, "org")),
	})
	if serr != "" {
		write_tool_error(id, serr)
		return
	}
	defer delete(results)

	previews, perr := store.SearchPreviews(s, results)
	if perr != "" {
		write_tool_error(id, perr)
		return
	}
	text, _ := json_text(previews)
	write_tool_result(id, text)
}

// scope=personal is about the person: without a project it is asked of all of them (engram REQ-391).
personal_everywhere :: proc(args: json.Object) -> bool {
	return arg_string(args, "scope") == "personal" && strings.trim_space(arg_string(args, "project")) == ""
}

write_context :: proc(s: ^store.STORE, default_project: string, id: json.Value, args: json.Object) {
	project_name := ""
	if !arg_bool(args, "all_projects", false) && !personal_everywhere(args) {
		err := ""
		project_name, err = resolve_project_arg(s, default_project, args)
		if err != "" {
			write_tool_error(id, err)
			return
		}
	}
	max_bytes := arg_int(args, "max_bytes", 0)
	max_bytes = min(max_bytes, store.CONTEXT_MAX_BYTES) if max_bytes > 0 else store.CONTEXT_DEFAULT_BYTES
	stats, serr := store.GetStatsScope(s, project_name)
	if serr != "" {
		write_tool_error(id, serr)
		return
	}
	names := stats.projects[:min(len(stats.projects), 8)]
	more := fmt.tprintf(", +%d more", len(stats.projects) - len(names)) if len(stats.projects) > len(names) else ""
	suffix := fmt.tprintf("\n---\nMemory stats: %d sessions, %d observations across projects: %s%s", stats.total_sessions, stats.total_observations,
		strings.join(names, ", ") if len(names) > 0 else "none", more)
	rendered, err := store.FormatContext(s, project_name, arg_string(args, "scope"), store.ContextOptions{
		pinned = store.CONTEXT_MAX_PINNED,
		compact = arg_bool(args, "compact", false),
		older_history = arg_bool(args, "older_history", false),
		max_bytes = max(max_bytes - len(suffix), 1),
	})
	if err != "" {
		write_tool_error(id, err)
		return
	}
	text := cat(rendered, suffix) if rendered != "" else "No previous session memories found."
	write_tool_result(id, store.LimitContextBytes(text, max_bytes))
}

handle_session_start :: proc(s: ^store.STORE, default_project: string, id: json.Value, args: json.Object) {
	project_name, err := resolve_project_arg(s, default_project, args)
	if err != "" {
		write_tool_error(id, err)
		return
	}
	cwd, _ := os.getwd(context.allocator)
	directory := arg_string(args, "directory")
	if directory == "" {
		directory = cwd
	}
	session_id := arg_string(args, "id")
	if serr := store.StartSession(s, session_id, project_name, directory, store.SESSION_OWNERSHIP_SHARED); serr != "" {
		write_tool_error(id, serr)
		return
	}
	write_tool_result(id, cat("Session started: ", session_id))
}

summary_cwd :: proc() -> string {
	cwd, _ := os.getwd(context.temp_allocator)
	return cwd
}

// engram handleSessionSummary: the summary is an observation of the session (the active one of this project and
// directory when none is named); the session stays open (mem_session_finalize ends it).
handle_session_summary :: proc(s: ^store.STORE, default_project: string, id: json.Value, args: json.Object) {
	content := arg_string(args, "content")
	if strings.trim_space(content) == "" {
		write_tool_error(id, "content is required for mem_session_summary")
		return
	}
	project_name, err := resolve_project_arg(s, default_project, args)
	if err != "" {
		write_tool_error(id, err)
		return
	}
	session_id := arg_string(args, "session_id")
	if session_id == "" {
		session_id, err = store.ActiveSessionForDirectory(s, project_name, summary_cwd())
		if err != "" {
			write_tool_error(id, cat("Failed to save session summary: ", err))
			return
		}
	}
	_, aerr := store.AddObservation(s, store.AddObservationParams{
		session_id = session_id,
		type = "session_summary",
		title = fmt.tprintf("Session summary: %s", project_name),
		content = content,
		project = project_name,
		org = project.ConfigOrg(summary_cwd()), // no org argument: the config's is the only source (engram #776)
	})
	if aerr != "" {
		write_tool_error(id, cat("Failed to save session summary: ", aerr))
		return
	}
	write_tool_result(id, fmt.tprintf("Session summary saved for project %q", project_name))
}

// The latest prompt mem_save_prompt saw for each session, with its project (engram SessionActivity.RecordPrompt): what
// a later mem_save of the same session and project captures. It lives as long as the server.
Current_Prompt :: struct {
	project, content: string,
}
current_prompts: map[string]Current_Prompt

record_current_prompt :: proc(session_id, project, content: string) {
	current := Current_Prompt{strings.clone(project), strings.clone(content)}
	if old, had := current_prompts[session_id]; had {
		delete(old.project)
		delete(old.content)
		current_prompts[session_id] = current
		return
	}
	current_prompts[strings.clone(session_id)] = current
}

// engram promptWorkspaceDirectory: directory (or its alias cwd) must be an absolute, existing directory; blank is
// omitted.
prompt_workspace_directory :: proc(args: json.Object) -> (string, string) {
	for key in ([]string{"directory", "cwd"}) {
		raw, provided := args[key]
		if !provided {
			continue
		}
		directory, is_string := raw.(json.String)
		if !is_string {
			return "", fmt.tprintf("%s must be a string", key)
		}
		if strings.trim_space(string(directory)) == "" {
			continue
		}
		if !filepath.is_abs(string(directory)) {
			return "", fmt.tprintf("%s must be an absolute directory", key)
		}
		if !os.exists(string(directory)) {
			return "", fmt.tprintf("%s is unavailable", key)
		}
		if !os.is_dir(string(directory)) {
			return "", fmt.tprintf("%s must name a directory", key)
		}
		return string(directory), ""
	}
	return "", ""
}

// engram handleSavePrompt: session_id is optional (the active session of the project and the workspace directory),
// and a directory names the workspace when the server runs elsewhere.
handle_save_prompt :: proc(s: ^store.STORE, default_project: string, id: json.Value, args: json.Object) {
	content := arg_string(args, "content")
	workspace, werr := prompt_workspace_directory(args)
	if werr != "" {
		write_tool_error(id, cat("Invalid workspace directory: ", werr))
		return
	}
	directory := workspace
	if directory == "" {
		directory = summary_cwd()
	}
	explicit := arg_string(args, "project")
	if explicit == "" {
		explicit = default_project
	}
	project_name, err := store.ResolveCurrentProject(s, explicit, directory)
	if err != "" {
		write_tool_error(id, err)
		return
	}
	session_id := arg_string(args, "session_id")
	if session_id == "" {
		session_id, err = store.ActiveSessionForDirectory(s, project_name, directory)
		if err != "" {
			write_tool_error(id, cat("Failed to save prompt: ", err))
			return
		}
	}
	_, perr := store.AddPrompt(s, store.AddPromptParams{
		session_id = session_id,
		content = content,
		project = project_name,
		source_inbox_id = arg_string(args, "source_inbox_id"),
	})
	if perr != "" {
		write_tool_error(id, cat("Failed to save prompt: ", perr))
		return
	}
	record_current_prompt(session_id, project_name, content)
	write_tool_result(id, fmt.tprintf("Prompt saved: %q", truncate_runes_mcp(content, 80)))
}

// engram truncate: the first max runes, and "..." when cut.
truncate_runes_mcp :: proc(text: string, max: int) -> string {
	count := 0
	for _, i in text {
		if count == max {
			return fmt.tprintf("%s...", text[:i])
		}
		count += 1
	}
	return text
}

// engram handleTimeline: observation_id, the focus checked against the resolved project, and its text form.
handle_timeline :: proc(s: ^store.STORE, default_project: string, id: json.Value, args: json.Object) {
	observation_id := i64(arg_int(args, "observation_id", 0))
	if observation_id == 0 {
		write_tool_error(id, "observation_id is required")
		return
	}
	project_name, err := resolve_project_arg(s, default_project, args)
	if err != "" {
		write_tool_error(id, err)
		return
	}
	focus, ferr := store.GetObservation(s, observation_id)
	if ferr != "" {
		write_tool_error(id, "Timeline error: observation not found")
		return
	}
	if !strings.equal_fold(strings.trim_space(focus.project), project_name) {
		write_tool_error(id, "Timeline error: observation not found in resolved project")
		return
	}
	result, terr := store.Timeline(s, observation_id, arg_int(args, "before", 5), arg_int(args, "after", 5))
	if terr != "" {
		write_tool_error(id, fmt.tprintf("Timeline error: %s", terr))
		return
	}
	defer delete(result.before)
	defer delete(result.after)
	b := strings.builder_make(context.temp_allocator)
	if session, has := result.session_info.?; has {
		summary := ""
		if session.summary != "" {
			summary = fmt.tprintf(" — %s", truncate_runes_mcp(session.summary, 100))
		}
		fmt.sbprintf(&b, "Session: %s (%s)%s\n", session.project, session.started_at, summary)
		fmt.sbprintf(&b, "Total observations in session: %d\n\n", result.total_in_range)
	}
	if len(result.before) > 0 {
		strings.write_string(&b, "─── Before ───\n")
		for e in result.before {
			fmt.sbprintf(&b, "  #%d [%s] %s — %s\n", e.id, e.type, e.title, truncate_runes_mcp(e.content, 150))
		}
		strings.write_string(&b, "\n")
	}
	fmt.sbprintf(&b, ">>> #%d [%s] %s <<<\n", result.focus.id, result.focus.type, result.focus.title)
	fmt.sbprintf(&b, "    %s\n", truncate_runes_mcp(result.focus.content, 500))
	fmt.sbprintf(&b, "    %s\n\n", util.FormatLocal(result.focus.created_at, context.temp_allocator))
	if len(result.after) > 0 {
		strings.write_string(&b, "─── After ───\n")
		for e in result.after {
			fmt.sbprintf(&b, "  #%d [%s] %s — %s\n", e.id, e.type, e.title, truncate_runes_mcp(e.content, 150))
		}
	}
	write_tool_result(id, strings.to_string(b))
}

handle_search_prompts :: proc(s: ^store.STORE, default_project: string, id: json.Value, args: json.Object) {
	project_name := ""
	if !arg_bool(args, "all_projects", false) {
		err := ""
		project_name, err = resolve_project_arg(s, default_project, args)
		if err != "" {
			write_tool_error(id, err)
			return
		}
	}
	prompts, err := store.SearchPrompts(s, arg_string(args, "query"), project_name, arg_int(args, "limit", 10))
	if err != "" {
		write_tool_error(id, err)
		return
	}
	defer delete(prompts)
	text, _ := json_text(prompts)
	write_tool_result(id, text)
}

handle_update :: proc(s: ^store.STORE, id: json.Value, args: json.Object) {
	// The caller asserts the owner, checked in the same transaction as the update (engram handleUpdate).
	expected := arg_string(args, "expected_project")
	if _, verr := store.ValidateExpectedProject(expected); verr != "" {
		write_tool_error(id, verr)
		return
	}
	target := i64(arg_int(args, "id", 0))
	if target == 0 {
		write_tool_error(id, "id is required")
		return
	}
	params: store.UpdateObservationParams
	if arg_present(args, "title") {
		params.title = arg_string(args, "title")
	}
	if arg_present(args, "content") {
		params.content = arg_string(args, "content")
	}
	if arg_present(args, "find") {
		params.find = arg_string(args, "find")
	}
	if arg_present(args, "replace") {
		params.replace = arg_string(args, "replace")
	}
	if arg_present(args, "type") {
		params.type = arg_string(args, "type")
	}
	if arg_present(args, "scope") {
		params.scope = arg_string(args, "scope")
	}
	if arg_present(args, "topic_key") {
		params.topic_key = arg_string(args, "topic_key")
	}
	if params.title == nil && params.content == nil && params.find == nil && params.replace == nil && params.type == nil && params.scope == nil && params.topic_key == nil {
		write_tool_error(id, "provide at least one field to update")
		return
	}
	updated, err := store.UpdateObservationForProject(s, target, expected, params)
	if err != "" {
		write_tool_error(id, cat("Failed to update memory: ", err))
		return
	}
	text, _ := json_text(updated)
	write_tool_result(id, text)
}

handle_stats :: proc(s: ^store.STORE, default_project: string, id: json.Value, args: json.Object) {
	project_name := arg_string(args, "project")
	if project_name == "" {
		project_name = default_project
	}
	stats: store.Stats
	err: string
	if strings.trim_space(project_name) != "" {
		stats, err = store.GetStatsProject(s, project_name)
	} else {
		stats, err = store.GetStats(s)
	}
	if err != "" {
		write_tool_error(id, err)
		return
	}
	text, _ := json_text(stats)
	write_tool_result(id, text)
}

handle_review :: proc(s: ^store.STORE, default_project: string, id: json.Value, args: json.Object) {
	action := arg_string(args, "action")
	switch action {
	case "list":
		project_name := arg_string(args, "project")
		observations, err := store.ObservationsNeedingReview(s, project_name, arg_int(args, "limit", 10))
		if err != "" {
			write_tool_error(id, err)
			return
		}
		defer delete(observations)
		text, _ := json_text(observations)
		write_tool_result(id, text)
	case "mark_reviewed":
		obs_id := arg_int(args, "observation_id", 0)
		if obs_id == 0 {
			obs_id = arg_int(args, "id", 0)
		}
		if err := store.MarkReviewed(s, i64(obs_id)); err != "" {
			write_tool_error(id, err)
			return
		}
		write_tool_result(id, fmt.tprintf("Observation #%d marked reviewed", obs_id))
	case:
		write_tool_error(id, "action must be list or mark_reviewed")
	}
}

Judgment_Outcome :: struct {
	index:       int    `json:"index"`,
	judgment_id: string `json:"judgment_id"`,
	status:      string `json:"status"`,
	relation:    string `json:"relation,omitempty"`,
	error:       string `json:"error,omitempty"`,
}

handle_judge :: proc(s: ^store.STORE, id: json.Value, args: json.Object) {
	confidence := arg_float(args, "confidence", 0)
	params := store.Judge_Relation_Params{
		judgment_id = arg_string(args, "judgment_id"),
		relation = arg_string(args, "relation"),
		reason = arg_string(args, "reason"),
		evidence = arg_string(args, "evidence"),
		confidence = confidence,
		has_confidence = arg_present(args, "confidence"),
		marked_by_actor = "agent",
		marked_by_kind = "agent",
		session_id = arg_string(args, "session_id"),
	}
	rel, err := store.JudgeRelation(s, params)
	if err != "" {
		write_tool_error(id, err)
		return
	}
	text, _ := json_text(struct{ relation: store.Relation `json:"relation"` }{relation = rel})
	write_tool_result(id, text)
}

handle_judge_many :: proc(s: ^store.STORE, id: json.Value, args: json.Object) {
	raw, ok := args["judgments"]
	if !ok {
		write_tool_error(id, "judgments is required")
		return
	}
	array, is_array := raw.(json.Array)
	if !is_array {
		write_tool_error(id, "judgments must be an array")
		return
	}
	session_id := arg_string(args, "session_id")
	outcomes := make([dynamic]Judgment_Outcome)
	defer delete(outcomes)
	for item, index in array {
		outcome: Judgment_Outcome
		outcome.index = index
		outcome.status = "error"
		object, is_object := item.(json.Object)
		if !is_object {
			outcome.error = "judgment item must be an object"
			append(&outcomes, outcome)
			continue
		}
		outcome.judgment_id = arg_string(object, "judgment_id")
		confidence := arg_float(object, "confidence", 0)
		params := store.Judge_Relation_Params{
			judgment_id = outcome.judgment_id,
			relation = arg_string(object, "relation"),
			reason = arg_string(object, "reason"),
			evidence = arg_string(object, "evidence"),
			confidence = confidence,
			has_confidence = arg_present(object, "confidence"),
			marked_by_actor = "agent",
			marked_by_kind = "agent",
			session_id = session_id,
		}
		rel, err := store.JudgeRelation(s, params)
		if err != "" {
			outcome.error = err
		} else {
			outcome.status = "success"
			outcome.relation = rel.relation
		}
		append(&outcomes, outcome)
	}
	text, _ := json_text(struct{ outcomes: []Judgment_Outcome `json:"outcomes"` }{outcomes = outcomes[:]})
	write_tool_result(id, text)
}

handle_compare :: proc(s: ^store.STORE, id: json.Value, args: json.Object) {
	a, aerr := store.GetObservation(s, i64(arg_int(args, "memory_id_a", 0)))
	if aerr != "" {
		write_tool_error(id, aerr)
		return
	}
	b, berr := store.GetObservation(s, i64(arg_int(args, "memory_id_b", 0)))
	if berr != "" {
		write_tool_error(id, berr)
		return
	}
	sync_id, err := store.JudgeBySemantic(s, store.Judge_By_Semantic_Params{
		source_id = a.sync_id,
		target_id = b.sync_id,
		relation = arg_string(args, "relation"),
		confidence = arg_float(args, "confidence", 0),
		reasoning = arg_string(args, "reasoning"),
		model = arg_string(args, "model"),
	})
	if err != "" {
		write_tool_error(id, err)
		return
	}
	text, _ := json_text(struct{ sync_id: string `json:"sync_id"` }{sync_id = sync_id})
	write_tool_result(id, text)
}

CONSOLIDATE_MAX_JSON_ID :: 9007199254740991

// engram agentops.ParseConsolidate: only its arguments; new_title, new_content and expected_project non-empty;
// ids_to_delete at least two exact positive JSON integers; confirm needs the preview's fingerprint.
parse_consolidate :: proc(args: json.Object) -> (p: store.Consolidate_Params, err: string) {
	for key in args {
		switch key {
		case "ids_to_delete", "new_title", "new_content", "expected_project", "type", "topic_key", "confirm", "fingerprint":
		case:
			return p, fmt.tprintf("unsupported argument %q; source project/session/scope cannot be overridden", key)
		}
	}
	required: [3]string
	for key, i in ([]string{"new_title", "new_content", "expected_project"}) {
		value, is_string := args[key].(json.String)
		if !is_string || strings.trim_space(string(value)) == "" {
			return p, fmt.tprintf("%s must be a non-empty string", key)
		}
		required[i] = string(value)
	}
	p.overrides.title = required[0]
	p.overrides.content = required[1]
	p.expected_project = required[2]
	array, is_array := args["ids_to_delete"].(json.Array)
	if !is_array || len(array) < 2 {
		return p, "ids_to_delete must be an array of at least two positive integer IDs"
	}
	ids := make([]i64, len(array))
	for item, i in array {
		n: f64
		exact := false
		#partial switch value in item {
		case json.Integer:
			n, exact = f64(value), value >= 1 && value <= CONSOLIDATE_MAX_JSON_ID
		case json.Float:
			n = f64(value)
			exact = n == n && n >= 1 && n <= CONSOLIDATE_MAX_JSON_ID && n == f64(i64(n))
		}
		if !exact {
			delete(ids)
			return p, "ids_to_delete must contain positive exact JSON integers"
		}
		ids[i] = i64(n)
	}
	p.ids = ids
	optional := [3]^string{&p.overrides.typ, &p.overrides.topic_key, &p.fingerprint}
	for key, i in ([]string{"type", "topic_key", "fingerprint"}) {
		if raw, exists := args[key]; exists {
			value, is_string := raw.(json.String)
			if !is_string {
				return p, fmt.tprintf("%s must be a string", key)
			}
			optional[i]^ = string(value)
		}
	}
	if raw, exists := args["confirm"]; exists {
		value, is_bool := raw.(json.Boolean)
		if !is_bool {
			return p, "confirm must be a boolean"
		}
		p.confirm = bool(value)
	}
	if p.confirm && strings.trim_space(p.fingerprint) == "" {
		return p, "fingerprint is required when confirm is true"
	}
	return p, ""
}

// engram agentops.ConsolidationPlanJSON, its keys in the order Go writes a map's (sorted).
Consolidate_Survivor_Wire :: struct {
	content:    string `json:"content"`,
	project:    string `json:"project"`,
	scope:      string `json:"scope"`,
	session_id: string `json:"session_id"`,
	title:      string `json:"title"`,
	topic_key:  string `json:"topic_key"`,
	type:       string `json:"type"`,
}
Consolidate_Plan_Wire :: struct {
	fingerprint: string                    `json:"fingerprint"`,
	project:     string                    `json:"project"`,
	source_ids:  []i64                     `json:"source_ids"`,
	sources:     []store.Observation       `json:"sources"`,
	survivor:    Consolidate_Survivor_Wire `json:"survivor"`,
}

consolidate_plan_wire :: proc(plan: store.Consolidate_Plan) -> Consolidate_Plan_Wire {
	s := plan.survivor
	return {
		fingerprint = plan.fingerprint,
		project = plan.project,
		source_ids = plan.ids,
		sources = plan.sources,
		survivor = {content = s.content, project = s.project, scope = s.scope, session_id = s.session_id, title = s.title, topic_key = s.topic_key, type = s.type},
	}
}

Consolidate_Error_Wire :: struct {
	code:    string `json:"code"`,
	message: string `json:"message"`,
}

// engram consolidationToolError: {"error": {code, message}} and, on a fingerprint mismatch, the fresh plan.
write_consolidate_error :: proc(id: json.Value, code, message: string, plan: Maybe(store.Consolidate_Plan)) {
	text: string
	if fresh, has := plan.?; has {
		text, _ = json_text(struct {
			error: Consolidate_Error_Wire `json:"error"`,
			plan:  Consolidate_Plan_Wire  `json:"plan"`,
		}{{code, message}, consolidate_plan_wire(fresh)})
	} else {
		text, _ = json_text(struct {
			error: Consolidate_Error_Wire `json:"error"`,
		}{{code, message}})
	}
	write_tool_error(id, text)
}

// engram handleConsolidate: {status: preview, plan} or {status: consolidated, plan, survivor, soft_deleted_ids}.
handle_consolidate :: proc(s: ^store.STORE, id: json.Value, args: json.Object) {
	params, perr := parse_consolidate(args)
	defer if params.ids != nil { delete(params.ids) }
	if perr != "" {
		write_consolidate_error(id, "invalid_arguments", perr, nil)
		return
	}
	result, err := store.ConsolidateObservations(s, params)
	if err != "" {
		switch err {
		case store.ERR_CONSOLIDATE_FINGERPRINT_MISMATCH:
			write_consolidate_error(id, "fingerprint_mismatch", err, result.plan)
		case store.ERR_OBSERVATION_PROJECT_MISMATCH:
			write_consolidate_error(id, "project_mismatch", err, nil)
		case store.ERR_EXPECTED_PROJECT_REQUIRED:
			write_consolidate_error(id, "invalid_arguments", err, nil)
		case:
			write_consolidate_error(id, "consolidation_refused", err, nil)
		}
		return
	}
	plan := consolidate_plan_wire(result.plan)
	text: string
	if survivor, done := result.survivor.?; done {
		text, _ = json_text(struct {
			plan:             Consolidate_Plan_Wire `json:"plan"`,
			soft_deleted_ids: []i64                 `json:"soft_deleted_ids"`,
			status:           string                `json:"status"`,
			survivor:         store.Observation     `json:"survivor"`,
		}{plan, result.plan.ids, "consolidated", survivor})
	} else {
		text, _ = json_text(struct {
			plan:   Consolidate_Plan_Wire `json:"plan"`,
			status: string                `json:"status"`,
		}{plan, "preview"})
	}
	write_tool_result(id, text)
}

handle_capture_passive :: proc(s: ^store.STORE, default_project: string, id: json.Value, args: json.Object) {
	project_name, err := resolve_project_arg(s, default_project, args)
	if err != "" {
		write_tool_error(id, err)
		return
	}
	result, perr := store.PassiveCapture(s, store.Passive_Capture_Params{
		session_id = arg_string(args, "session_id"),
		content = arg_string(args, "content"),
		project = project_name,
		source = arg_string(args, "source"),
	})
	if perr != "" {
		write_tool_error(id, perr)
		return
	}
	text, _ := json_text(result)
	write_tool_result(id, text)
}

handle_session_finalize :: proc(s: ^store.STORE, default_project: string, id: json.Value, args: json.Object) {
	project_name, err := resolve_project_arg(s, default_project, args)
	if err != "" {
		write_tool_error(id, err)
		return
	}
	result, ferr := store.FinalizeSession(s, store.Finalize_Session_Params{
		session_id = arg_string(args, "session_id"),
		project = project_name,
		summary = arg_string(args, "summary"),
	})
	if ferr != "" {
		write_tool_error(id, ferr)
		return
	}
	text, _ := json_text(result)
	write_tool_result(id, text)
}

handle_merge_projects :: proc(s: ^store.STORE, id: json.Value, args: json.Object) {
	canonical := arg_string(args, "to")
	from := arg_string(args, "from")
	if canonical == "" || from == "" {
		write_tool_error(id, "both from and to are required")
		return
	}
	sources := strings.split(from, ",")
	defer delete(sources)
	result, err := store.MergeProjects(s, sources, canonical)
	if err != "" {
		write_tool_error(id, err)
		return
	}
	text, _ := json_text(result)
	write_tool_result(id, text)
}

handle_doctor :: proc(s: ^store.STORE, id: json.Value) {
	stats, err := store.GetStats(s)
	if err != "" {
		write_tool_error(id, err)
		return
	}
	report := struct {
		status:       string      `json:"status"`,
		version:      string      `json:"version"`,
		sqlite:       string      `json:"sqlite"`,
		database:     string      `json:"database"`,
		tables_ok:    bool        `json:"tables_ok"`,
		stats:        store.Stats `json:"stats"`,
	}{
		status = "ok",
		version = SERVER_VERSION,
		sqlite = sqlite.libversion(),
		database = store.DBPath(s),
		tables_ok = store.table_exists(s, "observations") && store.table_exists(s, "observations_fts"),
		stats = stats,
	}
	text, _ := json_text(report)
	write_tool_result(id, text)
}

write_result :: proc(id: json.Value, value: any) {
	data, err := json.marshal(value)
	if err != nil {
		write_error(id, -32603, "internal error: cannot encode result")
		return
	}
	id_text, ierr := json.unparse(id)
	if ierr != nil {
		id_text = "null"
	}
	line := cat(`{"jsonrpc":"2.0","id":`, id_text, `,"result":`, string(data), `}`)
	fmt.println(line)
}

write_error :: proc(id: json.Value, code: int, message: string) {
	id_text, ierr := json.unparse(id)
	if ierr != nil {
		id_text = "null"
	}
	escaped, _ := json.marshal(message)
	// Joined, not formatted: fmt reads "{" as the start of a verb.
	line := cat(`{"jsonrpc":"2.0","id":`, id_text, `,"error":{"code":`, fmt.tprintf("%d", code), `,"message":`, string(escaped), `}}`)
	fmt.println(line)
}

write_tool_result :: proc(id: json.Value, text: string) {
	write_result(id, result_text(text, false))
}

write_tool_error :: proc(id: json.Value, message: string) {
	write_result(id, result_text(message, true))
}
