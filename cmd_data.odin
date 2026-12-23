// Commands that move memories in and out of the store: export, import, sync and obsidian-export.
package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"

import "obsidian"
import "store"
import "sync"

EXPORT_USAGE :: "export [file.json] [--project NAME|--all]        (- writes to standard output)"

run_export :: proc(args: []string) {
	a := parse_args(EXPORT_USAGE, args, {"--project"}, {"--all"}, 1)
	out_file := a.positionals[0] if len(a.positionals) > 0 else "engram-export.json"
	s := open_store()
	defer store.Close(s)
	data, err := store.Export(s, flags_project(s, a))
	if err != "" {
		fail(err)
	}
	encoded, jerr := store.Marshal_Export(data)
	if jerr != nil {
		fail("cannot encode export JSON")
	}
	if out_file == "-" {
		fmt.print(string(encoded))
		return
	}
	if werr := os.write_entire_file_from_string(out_file, string(encoded)); werr != nil {
		fail(fmt.tprintf("cannot write %s: %s", out_file, os.error_string(werr)))
	}
	fmt.printf("Exported to %s\n", out_file)
	fmt.printf("  Sessions:     %d\n", len(data.sessions))
	fmt.printf("  Observations: %d\n", len(data.observations))
	fmt.printf("  Prompts:      %d\n", len(data.prompts))
}

IMPORT_USAGE :: "import <file.json> [--json]"

run_import :: proc(args: []string) {
	a := parse_args(IMPORT_USAGE, args, {}, {"--json"}, 1)
	if len(a.positionals) != 1 {
		usage_error(a, "a file is required")
	}
	in_file := a.positionals[0]
	raw, rerr := os.read_entire_file_from_path(in_file, context.allocator)
	if rerr != nil {
		fail(fmt.tprintf("cannot read %s: %s", in_file, os.error_string(rerr)))
	}
	defer delete(raw)
	data: store.Export_Data
	if err := json.unmarshal(raw, &data); err != nil {
		fail(fmt.tprintf("invalid export JSON in %s: %v", in_file, err))
	}
	s := open_store()
	defer store.Close(s)
	result, err := store.Import(s, data)
	if err != "" {
		fail(err)
	}
	if has_flag(a, "--json") {
		print_json(result)
		return
	}
	fmt.printf("Imported from %s\n", in_file)
	fmt.printf("  Sessions:     %d\n", result.sessions_imported)
	fmt.printf("  Observations: %d imported, %d updated, %d skipped stale\n", result.observations_imported, result.observations_updated, result.observations_skipped_stale)
	fmt.printf("  Prompts:      %d\n", result.prompts_imported)
	fmt.printf("  Relations:    %d\n", result.relations_imported)
}

SYNC_USAGE :: "sync [--import|--status] [--project NAME|--all] [--dir .engram] [--json]"

run_sync :: proc(args: []string) {
	a := parse_args(SYNC_USAGE, args, {"--project", "--dir"}, {"--import", "--status", "--all", "--json"})
	if has_flag(a, "--import") && has_flag(a, "--status") {
		usage_error(a, "--import and --status cannot be used together")
	}
	dir := flag(a, "--dir", ".engram")
	as_json := has_flag(a, "--json")
	s := open_store()
	defer store.Close(s)
	switch {
	case has_flag(a, "--import"):
		result, err := sync.Import(s, dir)
		if err != "" {
			fail(err)
		}
		if as_json {
			print_json(result)
			return
		}
		if result.chunks_imported == 0 {
			fmt.println("No new chunks to import.")
			return
		}
		fmt.printf("Imported %d new chunk(s) from %s\n", result.chunks_imported, dir)
		fmt.printf("  Sessions:     %d\n", result.sessions)
		fmt.printf("  Observations: %d\n", result.observations)
		fmt.printf("  Prompts:      %d\n", result.prompts)
	case has_flag(a, "--status"):
		status, err := sync.GetStatus(s, dir)
		if err != "" {
			fail(err)
		}
		if as_json {
			print_json(status)
			return
		}
		fmt.println("Sync status:")
		fmt.printf("  Local chunks:    %d\n", status.local_chunks)
		fmt.printf("  Remote chunks:   %d\n", status.manifest_chunks)
		fmt.printf("  Pending import:  %d\n", status.pending)
	case:
		project_name := ""
		if has_flag(a, "--all") {
			project_name = read_project(s, flag(a, "--project"), true)
		} else {
			project_name = write_project(flag(a, "--project"))
		}
		result, err := sync.Export(s, dir, project_name)
		if err != "" {
			fail(err)
		}
		if as_json {
			print_json(result)
			return
		}
		if result.empty {
			fmt.println("Nothing new to sync — all memories already exported.")
			return
		}
		fmt.printf("Created chunk %s\n", result.chunk_id)
		fmt.printf("  Sessions:     %d\n", result.sessions)
		fmt.printf("  Observations: %d\n", result.observations)
		fmt.printf("  Prompts:      %d\n", result.prompts)
		fmt.printf("\nReview %s before sharing it: what is committed stays in Git's history.\n", dir)
	}
}

OBSIDIAN_USAGE :: "obsidian-export --vault DIR [--project NAME|--all] [--org ORG] [--limit N] [--since DATE] [--force] [--graph-config preserve|force|skip] [--watch [--interval 10m]] [--json]"

run_obsidian_export :: proc(args: []string) {
	a := parse_args(OBSIDIAN_USAGE, args,
		{"--vault", "--project", "--org", "--limit", "--since", "--graph-config", "--interval"},
		{"--all", "--force", "--watch", "--json"})
	vault := flag(a, "--vault")
	if vault == "" {
		usage_error(a, "obsidian-export requires --vault")
	}
	watch := has_flag(a, "--watch")
	interval := 10 * time.Minute
	if text := flag(a, "--interval"); text != "" {
		if !watch {
			usage_error(a, "--interval requires --watch")
		}
		parsed, ok := parse_interval(text)
		if !ok {
			usage_error(a, cat("invalid --interval value: ", text, " (expected e.g. 90s, 5m, 1h)"))
		}
		if parsed < time.Minute {
			usage_error(a, "--interval must be at least 1m")
		}
		interval = parsed
	}
	limit := int_flag(a, "--limit", 0)
	since := flag(a, "--since")
	org := strings.trim_space(flag(a, "--org"))
	force := has_flag(a, "--force")
	graph_mode := flag(a, "--graph-config", "preserve")

	s := open_store()
	defer store.Close(s)
	project_name := flags_project(s, a)
	if watch {
		cycles, werr := obsidian.Watch(s, obsidian.Watch_Options{
			vault = vault,
			project = project_name,
			limit = limit,
			since = since,
			force = force,
			graph_mode = graph_mode,
			interval = interval,
			org = org,
		})
		if werr != "" {
			fail(werr)
		}
		fmt.eprintfln("[ctxdb] obsidian watch stopped after %d cycle(s)", cycles)
		return
	}
	result, err := obsidian.Export(s, vault, project_name, limit, since, force, graph_mode, org)
	if err != "" {
		fail(err)
	}
	print_json(result)
}

parse_interval :: proc(text: string) -> (time.Duration, bool) {
	value := strings.trim_space(text)
	if len(value) < 2 {
		return 0, false
	}
	unit := ""
	number := ""
	if strings.has_suffix(value, "ms") {
		unit = "ms"
		number = value[:len(value) - 2]
	} else if strings.has_suffix(value, "s") || strings.has_suffix(value, "m") || strings.has_suffix(value, "h") {
		unit = value[len(value) - 1:]
		number = value[:len(value) - 1]
	} else {
		return 0, false
	}
	n, ok := strconv.parse_int(number, 10)
	if !ok || n <= 0 {
		return 0, false
	}
	switch unit {
	case "ms":
		return time.Duration(n) * time.Millisecond, true
	case "s":
		return time.Duration(n) * time.Second, true
	case "m":
		return time.Duration(n) * time.Minute, true
	case "h":
		return time.Duration(n) * time.Hour, true
	}
	return 0, false
}
