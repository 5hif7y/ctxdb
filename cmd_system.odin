// Commands about ctxdb itself: init, doctor, compatibility, migrate-copy, setup, and the servers and the TUI.
package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"

import "diagnostic"
import "mcp"
import "server"
import "setup"
import "store"
import "tui"
import "util"

MCP_USAGE :: "mcp [--project NAME]"

run_mcp :: proc(args: []string) {
	a := parse_args(MCP_USAGE, args, {"--project"}, {})
	s := open_store()
	defer store.Close(s)
	mcp.Serve(s, flag(a, "--project"))
}

TUI_USAGE :: "tui [--project NAME]"

run_tui :: proc(args: []string) {
	a := parse_args(TUI_USAGE, args, {"--project"}, {})
	s := open_store()
	defer store.Close(s)
	if err := tui.Run(s, read_project(s, flag(a, "--project"), false)); err != "" {
		fail(err)
	}
}

SERVE_USAGE :: "serve [port] [--project NAME]"

run_serve :: proc(args: []string) {
	a := parse_args(SERVE_USAGE, args, {"--project"}, {}, 1)
	port := server.DEFAULT_PORT
	if raw := strings.trim_space(os.get_env_alloc("ENGRAM_PORT", context.allocator)); raw != "" {
		if n, ok := strconv.parse_int(raw, 10); ok && n > 0 && n < 65536 {
			port = n
		}
	}
	// The port given wins over ENGRAM_PORT.
	if len(a.positionals) == 1 {
		n, ok := strconv.parse_int(a.positionals[0], 10)
		if !ok || n < 1 || n > 65535 {
			usage_error(a, fmt.tprintf("invalid port: %q", a.positionals[0]))
		}
		port = n
	}
	s := open_store()
	defer store.Close(s)
	if err := server.Serve(s, port, flag(a, "--project")); err != "" {
		fail(err)
	}
}

SETUP_USAGE :: "setup [agent] [--install-skill] [--skill-dir DIR] [--force] [--print]"

run_setup :: proc(args: []string) {
	if len(args) == 0 {
		setup.list()
		return
	}
	a := parse_args(SETUP_USAGE, args, {"--skill-dir"}, {"--install-skill", "--force", "--print"}, 1)
	code, err := setup.run(setup.Run_Options{
		agent = a.positionals[0] if len(a.positionals) > 0 else "generic",
		install_skill = has_flag(a, "--install-skill"),
		skill_parent = flag(a, "--skill-dir"),
		force = has_flag(a, "--force"),
		print_only = has_flag(a, "--print"),
	})
	if err != "" {
		fmt.eprintln(err)
		os.exit(code)
	}
}

INIT_USAGE :: "init [name] [--force]"

// The project of this directory from now on, in .engram/config.json (engram cmdInit). It opens no store.
run_init :: proc(args: []string) {
	a := parse_args(INIT_USAGE, args, {}, {"--force", "-f"}, 1)
	name := strings.trim_space(a.positionals[0] if len(a.positionals) > 0 else filepath.base(cwd()))
	if _, reason := util.ValidateProjectName(name); reason != "" {
		fail(cat("error: ", reason))
	}
	directory :: ".engram"
	path :: ".engram/config.json"
	if info, err := os.stat(directory, context.temp_allocator); err != nil {
		if merr := os.make_directory(directory); merr != nil {
			fail(cat("cannot create .engram: ", os.error_string(merr)))
		}
	} else if info.type != .Directory {
		fail(".engram must be a directory")
	}
	if _, err := os.stat(path, context.temp_allocator); err == nil && !(has_flag(a, "--force") || has_flag(a, "-f")) {
		fail(cat(path, " already exists (use --force to overwrite)"))
	}
	data, _ := json.marshal(struct {
		project_name: string `json:"project_name"`,
	}{name}, json.Marshal_Options{pretty = true, use_spaces = true, spaces = 2})
	if err := os.write_entire_file_from_string(path, cat(string(data), "\n")); err != nil {
		fail(fmt.tprintf("cannot write %s: %s", path, os.error_string(err)))
	}
	fmt.printf("Initialized ctxdb project %q in %s\n", name, path)
}

COMPATIBILITY_USAGE :: "compatibility [--data-dir DIR] [--json]"

run_compatibility :: proc(args: []string) {
	a := parse_args(COMPATIBILITY_USAGE, args, {"--data-dir"}, {"--json"})
	data_dir := flag(a, "--data-dir")
	if data_dir == "" {
		cfg, cerr := store.DefaultConfig()
		if cerr != "" {
			fail(cerr)
		}
		data_dir = cfg.data_dir
	}
	report, err := store.Compatibility(data_dir)
	if err != "" {
		fail(err)
	}
	if has_flag(a, "--json") {
		print_json(report)
		return
	}
	fmt.printf("Compatibility: %s\n", report.status)
	fmt.printf("  Database:     %s\n", report.database)
	fmt.printf("  Schema OK:    %v\n", report.schema_ok)
	fmt.printf("  Sessions:     %d\n", report.sessions)
	fmt.printf("  Observations: %d\n", report.observations)
	fmt.printf("  Prompts:      %d\n", report.prompts)
	for issue in report.issues {
		fmt.printf("  Issue:        %s\n", issue)
	}
}

MIGRATE_COPY_USAGE :: "migrate-copy --data-dir SRC --output-dir DST --confirm-quiescent [--json]"

run_migrate_copy :: proc(args: []string) {
	a := parse_args(MIGRATE_COPY_USAGE, args, {"--data-dir", "--output-dir"}, {"--confirm-quiescent", "--json"})
	source, destination := flag(a, "--data-dir"), flag(a, "--output-dir")
	if source == "" || destination == "" {
		usage_error(a, "--data-dir and --output-dir are required")
	}
	if !has_flag(a, "--confirm-quiescent") {
		usage_error(a, "migrate-copy requires --confirm-quiescent")
	}
	message, err := store.CopyDatabase(source, destination)
	if err != "" {
		fail(err)
	}
	if has_flag(a, "--json") {
		print_json(struct {
			status:  string `json:"status"`,
			message: string `json:"message"`,
		}{status = "ok", message = message})
	} else {
		fmt.println(message)
	}
}

DOCTOR_USAGE :: "doctor [--project NAME] [--check CODE] [--json]\n       ctxdb doctor repair --check CODE [--project NAME] (--plan|--dry-run|--apply) [--replacement-id ID [--source-id=ID]]"

// It exits 1 when something is blocked or a check fails; warnings are only told.
run_doctor :: proc(args: []string) {
	if len(args) > 0 && args[0] == "repair" {
		run_doctor_repair(args[1:])
		return
	}
	a := parse_args(DOCTOR_USAGE, args, {"--project", "--check"}, {"--json"})
	s := open_store()
	defer store.Close(s)
	report, err := diagnostic.Run(s, flag(a, "--project"), flag(a, "--check"))
	if err != "" {
		fail(err)
	}
	if has_flag(a, "--json") {
		print_json(report)
	} else {
		print_report(report)
	}
	if report.status == "blocked" || report.status == "error" {
		os.exit(1)
	}
}

@(private = "file")
print_report :: proc(report: diagnostic.Report) {
	fmt.printf("ctxdb Doctor: %s\n", report.status)
	if report.project != "" {
		fmt.printf("Project:  %s\n", report.project)
	}
	fmt.printf("Database: %s (SQLite %s)\n", report.database, report.sqlite)
	fmt.printf("Checks:   %d ok=%d warnings=%d blocked=%d errors=%d\n\n", report.summary.total, report.summary.ok,
		report.summary.warnings, report.summary.blocked, report.summary.errors)
	for check in report.checks {
		fmt.printf("[%s] %s — %s\n", check.result, check.check_id, check.message)
		if len(check.findings) > 0 {
			fmt.printf("  why: %s\n", check.why)
		}
		for f in check.findings {
			fmt.printf("  - %s\n    next: %s\n", f.message, f.safe_next_step)
		}
	}
}

// What it would do or did, always in JSON: it is what a review or a script reads (engram's doctor repair).
@(private = "file")
run_doctor_repair :: proc(args: []string) {
	a := parse_args(cat("doctor repair --check CODE [--project NAME] (--plan|--dry-run|--apply) [--replacement-id ID [--source-id=ID]]\nchecks: ", strings.join(diagnostic.REPAIRABLE, ", ")),
		args, {"--project", "--check", "--replacement-id", "--source-id"}, {"--plan", "--dry-run", "--apply"})
	options := diagnostic.Repair_Options{project = flag(a, "--project"), check = flag(a, "--check"), replacement_id = flag(a, "--replacement-id")}
	if options.check == "" {
		usage_error(a, "--check is required")
	}
	if has_flag(a, "--source-id") {
		options.source_id = flag(a, "--source-id")
	}
	modes := 0
	for name, mode in ([diagnostic.Mode]string{.plan = "--plan", .dry_run = "--dry-run", .apply = "--apply"}) {
		if has_flag(a, name) {
			options.mode = mode
			modes += 1
		}
	}
	if modes != 1 {
		usage_error(a, "pass one of --plan, --dry-run and --apply")
	}
	s := open_store()
	defer store.Close(s)
	repair, err := diagnostic.RunRepair(s, options)
	if err != "" {
		fail(err)
	}
	print_json(repair)
	if repair.status == "blocked" {
		os.exit(1)
	}
}
