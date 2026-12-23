// Project identity detection.
//
// The resolution order mirrors Engram's documented contract:
//   explicit request project > ENGRAM_PROJECT > .engram/config.json (this
//   directory, then up to the checkout's root) > the repository's identity
//   binding, origin remote or root > single child repository >
//   working-directory basename.
//
// Git metadata is read directly from .git instead of spawning git. This is
// deliberately pure Odin and avoids a runtime process dependency for identity
// resolution.
package project

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:time"

import "../util"

ENV_PROJECT :: "ENGRAM_PROJECT"

SOURCE_CONFIG :: "config"
SOURCE_GIT_REMOTE :: "git_remote"
SOURCE_GIT_ROOT :: "git_root"
SOURCE_GIT_CHILD :: "git_child"
SOURCE_DIR_BASENAME :: "dir_basename"
SOURCE_AMBIGUOUS :: "ambiguous"
SOURCE_EXPLICIT :: "explicit_override"
SOURCE_PROCESS :: "process_override"

ERR_AMBIGUOUS :: "ambiguous project: multiple git repos found in cwd"
ERR_INVALID_CONFIG :: "invalid .engram/config.json"
ERR_INVALID_NAME :: "invalid project name"
ERR_BINDING :: "repository identity binding unavailable"

// How long the search for child repositories may take before the directory's own name is used.
CHILD_SCAN_TIMEOUT :: 200 * time.Millisecond

Config_File :: struct {
	project_name: string `json:"project_name"`,
	// engram #776: a free-text grouping label, trimmed and nothing more.
	org:          string `json:"org"`,
}

Result :: struct {
	project:            string `json:"project"`,
	source:             string `json:"source"`,
	path:               string `json:"path"`,
	warning:            string `json:"warning,omitempty"`,
	org:                string `json:"org,omitempty"`, // of .engram/config.json, only when source is SOURCE_CONFIG
	available_projects: []string `json:"available_projects,omitempty"`, // the candidates, only when source is SOURCE_AMBIGUOUS
}

// detect resolves the project of dir from the file system alone (engram DetectProjectFull). With an error the result
// still says where it stopped, and which projects there were to choose from.
detect :: proc(dir: string) -> (Result, string) {
	cwd := dir if dir != "" else "."
	if abs, err := filepath.abs(cwd); err == nil {
		cwd = abs
	}

	repo, in_repo := find_repository(cwd)
	if in_repo {
		if config_dir, ok := find_config(cwd, repo.worktree); ok {
			return resolve_config(config_dir)
		}
		return resolve_repository(repo)
	}

	// Outside git, only the current directory's config is authoritative.
	if path_exists(join(cwd, ".engram", "config.json")) {
		return resolve_config(cwd)
	}

	children, timed_out := child_repositories(cwd)
	if len(children) == 1 && !timed_out {
		result, err := detect(children[0])
		if err != "" {
			return result, err
		}
		result.source = SOURCE_GIT_CHILD
		result.org = ""
		result.warning = cat("auto-promoted child repository: ", result.project)
		return result, ""
	}
	if len(children) > 1 {
		names := make([]string, len(children))
		for child, i in children {
			names[i] = strings.to_lower(strings.trim_space(filepath.base(child)))
		}
		slice.sort(names)
		return Result{source = SOURCE_AMBIGUOUS, path = cwd, available_projects = names}, cat(ERR_AMBIGUOUS, ": ", strings.join(names, ", "))
	}
	return Result{project = directory_name(cwd), source = SOURCE_DIR_BASENAME, path = cwd}, ""
}

// Resolve applies the process-level precedence rules and canonicalizes names.
Resolve :: proc(explicit: string, dir: string) -> (Result, string) {
	raw := strings.trim_space(explicit)
	source := SOURCE_EXPLICIT
	if raw == "" {
		raw = strings.trim_space(os.get_env_alloc(ENV_PROJECT, context.allocator))
		source = SOURCE_PROCESS
	}
	if raw != "" {
		name, reason := util.ValidateProjectName(raw)
		if reason != "" {
			return Result{source = source}, fmt.aprintf("%s: %s (%s)", ERR_INVALID_NAME, raw, reason)
		}
		_, warning := util.NormalizeProject(raw)
		return Result{project = name, source = source, path = dir, warning = warning}, ""
	}
	return detect(dir)
}

// ConfigOrg is the org label of the nearest .engram/config.json for dir, as engram's InspectProject(cwd).Org: the
// config's own when it decides the project there, "" otherwise or when it cannot be read.
ConfigOrg :: proc(dir: string) -> string {
	result, err := detect(dir)
	if err != "" || result.source != SOURCE_CONFIG {
		return ""
	}
	return result.org
}

// ─── .engram/config.json ────────────────────────────────────────────────────

@(private)
resolve_config :: proc(dir: string) -> (Result, string) {
	result := Result{source = SOURCE_CONFIG, path = dir}
	config_path := join(dir, ".engram", "config.json")
	data, err := os.read_entire_file_from_path(config_path, context.allocator)
	if err != nil {
		// Unreadable is not invalid: engram 4b83f53 tells them apart, with the OS error.
		return result, fmt.aprintf("cannot read .engram/config.json: %s", os.error_string(err))
	}
	defer delete(data)
	cfg: Config_File
	if json.unmarshal(data, &cfg) != nil {
		return result, fmt.aprintf("%s: cannot parse %s", ERR_INVALID_CONFIG, config_path)
	}
	name, reason := util.ValidateProjectName(cfg.project_name)
	if reason != "" {
		message, _ := strings.replace(reason, "project", "project_name", 1)
		return result, fmt.aprintf("%s: %s", ERR_INVALID_CONFIG, message)
	}
	_, result.warning = util.NormalizeProject(cfg.project_name)
	result.project = name
	result.org = strings.clone(strings.trim_space(cfg.org))
	return result, ""
}

// The nearest directory with a config, from start up to stop: a config is a repository's, never an ancestor's.
@(private)
find_config :: proc(start, stop: string) -> (string, bool) {
	current := start
	for {
		if path_exists(join(current, ".engram", "config.json")) {
			return current, true
		}
		parent := filepath.dir(current)
		if same_path(current, stop) || parent == current {
			return "", false
		}
		current = parent
	}
}

// ─── Git ────────────────────────────────────────────────────────────────────

// Repository is one checkout and the metadata it may share with others: worktree is the directory that holds .git,
// common the metadata directory (git rev-parse --git-common-dir), root the directory that names the repository, which
// for a linked worktree is the main checkout's.
@(private)
Repository :: struct {
	worktree, common, root: string,
}

// find_repository walks upward to the nearest directory whose .git is a repository's.
@(private)
find_repository :: proc(start: string) -> (Repository, bool) {
	current := start
	for {
		if repo, ok := open_repository(current); ok {
			return repo, true
		}
		parent := filepath.dir(current)
		if parent == current {
			return {}, false
		}
		current = parent
	}
}

@(private)
open_repository :: proc(dir: string) -> (Repository, bool) {
	git_path := join(dir, ".git")
	info, err := os.stat(git_path, context.temp_allocator)
	if err != nil {
		return {}, false
	}
	if info.type == .Directory {
		if !path_exists(join(git_path, "HEAD")) {
			return {}, false
		}
		return {worktree = dir, common = git_path, root = dir}, true
	}
	// A file, "gitdir: <path>": a submodule's checkout or a linked worktree.
	text, ok := read_line(git_path)
	if !ok || !strings.has_prefix(text, "gitdir:") {
		return {}, false
	}
	git_dir := resolve_path(dir, strings.trim_space(text[len("gitdir:"):]))
	if !path_exists(join(git_dir, "HEAD")) {
		return {}, false
	}
	// A linked worktree's metadata points at the shared one; a submodule's stands alone.
	shared, linked := read_line(join(git_dir, "commondir"))
	if !linked {
		return {worktree = dir, common = git_dir, root = dir}, true
	}
	common := resolve_path(git_dir, shared)
	root := filepath.dir(common) if filepath.base(common) == ".git" else strings.trim_suffix(common, ".git")
	return {worktree = dir, common = common, root = root}, true
}

@(private)
resolve_repository :: proc(repo: Repository) -> (Result, string) {
	result := Result{project = directory_name(repo.root), source = SOURCE_GIT_ROOT, path = repo.root}
	if remote := origin_repository_name(repo.common); remote != "" {
		// A remote that yields no usable name does not replace the root's.
		if name, reason := util.ValidateProjectName(remote); reason == "" {
			result.project = name
			result.source = SOURCE_GIT_REMOTE
		}
	}
	bound, has_binding, err := read_binding(repo.common)
	if err != "" {
		result.project = ""
		return result, err
	}
	if has_binding {
		result.project = bound
	}
	return result, ""
}

// The name engram bound this repository to when it first saw it, which a renamed remote or directory does not change
// (engram identity.go). ctxdb honors a binding but never writes one: a query leaves no file in a repository's .git.
@(private)
read_binding :: proc(common: string) -> (name: string, found: bool, err: string) {
	path := join(common, "engram-project-identity.json")
	if !path_exists(path) {
		return "", false, ""
	}
	data, rerr := os.read_entire_file_from_path(path, context.temp_allocator)
	if rerr != nil {
		return "", false, cat(ERR_BINDING, ": cannot read the binding; check Git metadata permissions or configure project_name explicitly")
	}
	binding: struct {
		version: int    `json:"version"`,
		id:      string `json:"id"`,
		project: string `json:"project"`,
	}
	valid := json.unmarshal(data, &binding) == nil && binding.version == 1 && len(binding.id) == 32
	for c in binding.id {
		valid &&= (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')
	}
	normalized, reason := util.ValidateProjectName(binding.project)
	if !valid || reason != "" || normalized != util.NFC(binding.project) {
		return "", false, cat(ERR_BINDING, ": binding is invalid; configure project_name explicitly before retrying")
	}
	return normalized, true, ""
}

// The repository name in the origin remote's URL, from the shared config.
@(private)
origin_repository_name :: proc(common: string) -> string {
	data, err := os.read_entire_file_from_path(join(common, "config"), context.temp_allocator)
	if err != nil {
		return ""
	}
	in_origin := false
	text := string(data)
	for line in strings.split_lines_iterator(&text) {
		trimmed := strings.trim_space(line)
		if strings.has_prefix(trimmed, "[") {
			in_origin = strings.has_prefix(trimmed, `[remote "origin"]`)
			continue
		}
		eq := strings.index_byte(trimmed, '=')
		if in_origin && eq > 0 && strings.equal_fold(strings.trim_space(trimmed[:eq]), "url") {
			return repository_name(strings.trim(strings.trim_space(trimmed[eq + 1:]), `"`))
		}
	}
	return ""
}

// The last part of a remote: git@host:user/repo.git, https://host/user/repo.git, C:\repos\repo.git.
@(private)
repository_name :: proc(url: string) -> string {
	parts := strings.fields_proc(strings.trim_suffix(url, ".git"), proc(r: rune) -> bool {
		return r == '/' || r == ':' || r == '\\'
	})
	defer delete(parts)
	return strings.clone(strings.trim_space(parts[len(parts) - 1])) if len(parts) > 0 else ""
}

// Directories that hold repositories of others: they never stand for the project of the directory above.
@(private)
NOISE :: [?]string{"node_modules", "vendor", ".venv", "__pycache__", "target", "dist", "build", ".idea", ".vscode"}

// child_repositories lists the git checkouts right below dir, without hidden and noise directories; timed_out when the
// listing took too long to be complete.
@(private)
child_repositories :: proc(dir: string) -> (children: []string, timed_out: bool) {
	start := time.tick_now()
	entries, err := os.read_all_directory_by_path(dir, context.allocator)
	if err != nil {
		return nil, false
	}
	found := make([dynamic]string)
	next: for entry in entries {
		if entry.type != .Directory || strings.has_prefix(entry.name, ".") {
			continue
		}
		for noise in NOISE {
			if entry.name == noise {
				continue next
			}
		}
		if time.tick_since(start) > CHILD_SCAN_TIMEOUT {
			return found[:], true
		}
		child := join(dir, entry.name)
		if path_exists(join(child, ".git")) {
			append(&found, child)
		}
	}
	return found[:], false
}

// ─── Paths ──────────────────────────────────────────────────────────────────

@(private)
cat :: proc(parts: ..string) -> string {
	return strings.concatenate(parts)
}

@(private)
join :: proc(parts: ..string) -> string {
	path, _ := filepath.join(parts)
	return path
}

@(private)
resolve_path :: proc(base, path: string) -> string {
	if filepath.is_abs(path) {
		cleaned, _ := filepath.clean(path)
		return cleaned
	}
	return join(base, path)
}

@(private)
same_path :: proc(a, b: string) -> bool {
	when ODIN_OS == .Windows {
		return strings.equal_fold(a, b)
	} else {
		return a == b
	}
}

// The first line of a small file, trimmed.
@(private)
read_line :: proc(path: string) -> (string, bool) {
	data, err := os.read_entire_file_from_path(path, context.allocator)
	if err != nil {
		return "", false
	}
	text := string(data)
	if end := strings.index_byte(text, '\n'); end >= 0 {
		text = text[:end]
	}
	return strings.trim_space(text), true
}

@(private)
directory_name :: proc(dir: string) -> string {
	name, reason := util.ValidateProjectName(filepath.base(dir))
	return name if reason == "" && name != "." else "unknown"
}

@(private)
path_exists :: proc(path: string) -> bool {
	_, err := os.stat(path, context.temp_allocator)
	return err == nil
}
