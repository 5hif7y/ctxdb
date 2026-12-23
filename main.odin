package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"

import "project"
import "store"
import "util"

cat :: proc(parts: ..string) -> string {
	return strings.concatenate(parts)
}

VERSION :: util.VERSION

Command :: struct {
	name: string,
	run:  proc(args: []string),
}

COMMANDS := []Command{
	{"save", run_save},
	{"search", run_search},
	{"get", run_get},
	{"context", run_context},
	{"timeline", run_timeline},
	{"stats", run_stats},
	{"projects", run_projects},
	{"delete", run_delete},
	{"session", run_session},
	{"prompt", run_prompt},
	{"export", run_export},
	{"import", run_import},
	{"conflicts", run_conflicts},
	{"obsidian-export", run_obsidian_export},
	{"setup", run_setup},
	{"tui", run_tui},
	{"serve", run_serve},
	{"sync", run_sync},
	{"init", run_init},
	{"doctor", run_doctor},
	{"compatibility", run_compatibility},
	{"migrate-copy", run_migrate_copy},
	{"mcp", run_mcp},
}

main :: proc() {
	if len(os.args) < 2 {
		print_usage()
		os.exit(1)
	}
	switch name := os.args[1]; name {
	case "help", "--help", "-h":
		print_usage()
	case "version", "--version", "-v":
		fmt.println(cat("ctxdb ", VERSION))
	case:
		for command in COMMANDS {
			if command.name == name {
				command.run(os.args[2:])
				return
			}
		}
		print_usage()
		fail(cat("unknown command: ", name))
	}
}

print_usage :: proc() {
	fmt.println(`ctxdb ` + VERSION + ` — Odin port of Engram's local memory core

Usage:
  ctxdb <command> [arguments]        (--help after a command prints its usage)

Commands:`)
	for usage in ([]string{
		SAVE_USAGE, SEARCH_USAGE, GET_USAGE, CONTEXT_USAGE, TIMELINE_USAGE, STATS_USAGE,
		PROJECTS_USAGE, DELETE_USAGE, SESSION_USAGE, PROMPT_USAGE, EXPORT_USAGE, IMPORT_USAGE, CONFLICTS_USAGE,
		OBSIDIAN_USAGE, SETUP_USAGE, TUI_USAGE, SERVE_USAGE, SYNC_USAGE, INIT_USAGE, DOCTOR_USAGE,
		COMPATIBILITY_USAGE, MIGRATE_COPY_USAGE, MCP_USAGE,
	}) {
		lines, _ := strings.replace_all(usage, "\n       ctxdb ", "\n  ")
		fmt.println(cat("  ", lines))
	}
	fmt.println(`  version
  help

Without --project or --all, a command works on the project of the current directory.

Environment:
  ENGRAM_DATA_DIR  Absolute data directory (default: ~/.engram)
  ENGRAM_PROJECT   Process-level project override
  ENGRAM_TIMEZONE  Time zone of the times shown (default: the system's)
  ENGRAM_PORT      Port of serve when none is given
  ENGRAM_AGENT_CLI claude or opencode, for conflicts scan --semantic`)
}

// open_store opens the store of ENGRAM_DATA_DIR, or ends the command with its error.
open_store :: proc() -> ^store.STORE {
	cfg, cfg_err := store.DefaultConfig()
	if cfg_err != "" {
		fail(cfg_err)
	}
	s, err := store.Open(cfg)
	if err != "" {
		fail(err)
	}
	return s
}

fail :: proc(message: string) -> ! {
	fmt.eprintln(message)
	os.exit(1)
}

cwd :: proc() -> string {
	dir, err := os.getwd(context.allocator)
	return dir if err == nil else "."
}

// The project a write goes to: the one given, ENGRAM_PROJECT, or the current directory's. A new name is fine.
write_project :: proc(explicit: string) -> string {
	result, err := project.Resolve(explicit, cwd())
	if err != "" {
		fail(cat(err, "; use --project <name>"))
	}
	if result.warning != "" {
		fmt.eprintln(result.warning)
	}
	return result.project
}

// The project a read is about, "" for all of them with --all. One that was named must be in the store: a typo is an
// error, not an empty answer (engram resolveCLIProjectScope).
read_project :: proc(s: ^store.STORE, explicit: string, all: bool) -> string {
	if all {
		if explicit != "" {
			fail("--all and --project cannot be used together")
		}
		return ""
	}
	result, err := project.Resolve(explicit, cwd())
	if err != "" {
		fail(cat(err, "; use --project <name> or --all") if explicit == "" else err)
	}
	if result.source == project.SOURCE_EXPLICIT || result.source == project.SOURCE_PROCESS {
		known, kerr := store.ProjectExists(s, result.project)
		if kerr != "" {
			fail(kerr)
		}
		if !known {
			fail(cat("unknown project: ", result.project))
		}
	}
	return result.project
}

flags_project :: proc(s: ^store.STORE, a: Args) -> string {
	return read_project(s, flag(a, "--project"), has_flag(a, "--all"))
}

plural :: proc(n: int, one, many: string) -> string {
	return one if n == 1 else many
}

preview_content :: proc(content: string, limit: int) -> string {
	return util.TruncateRunes(content, limit)
}

print_json :: proc(value: any) {
	data, err := json.marshal(value, json.Marshal_Options{pretty = true, use_spaces = true, spaces = 2})
	if err != nil {
		fail("cannot encode JSON output")
	}
	fmt.println(string(data))
}
