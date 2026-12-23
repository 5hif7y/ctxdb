#+build windows
package llm

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"

// The command with its program found as Go's exec.LookPath finds it on Windows: a bare name is looked for in each
// folder of PATH with each extension of PATHEXT (.COM;.EXE;.BAT;.CMD when unset), as an agent CLI installed by npm is
// claude.cmd. A batch file runs through cmd.exe /d /c, as CreateProcess cannot run one by itself.
resolve_command :: proc(command: []string) -> []string {
	if len(command) == 0 {
		return command
	}
	name := command[0]
	if strings.contains_any(name, `/\:`) || filepath.ext(name) != "" {
		return command
	}
	exts := os.get_env("PATHEXT", context.temp_allocator)
	if exts == "" {
		exts = ".COM;.EXE;.BAT;.CMD"
	}
	folders := os.get_env("PATH", context.temp_allocator)
	for folder in strings.split(folders, ";", context.temp_allocator) {
		if folder == "" {
			continue
		}
		for ext in strings.split(exts, ";", context.temp_allocator) {
			if ext == "" {
				continue
			}
			candidate := strings.concatenate({folder, "\\", name, strings.to_lower(ext, context.temp_allocator)}, context.temp_allocator)
			if !os.exists(candidate) {
				continue
			}
			lower := strings.to_lower(ext, context.temp_allocator)
			if lower == ".bat" || lower == ".cmd" {
				out := make([]string, len(command) + 3, context.temp_allocator)
				out[0], out[1], out[2], out[3] = "cmd.exe", "/d", "/c", candidate
				copy(out[4:], command[1:])
				return out
			}
			out := make([]string, len(command), context.temp_allocator)
			out[0] = candidate
			copy(out[1:], command[1:])
			return out
		}
	}
	return command
}

// A CLI installed by npm is cmd.exe running node: ending the first leaves the second at work, so the whole tree goes.
@(private)
kill_tree :: proc(process: os.Process) {
	pid := fmt.tprintf("%d", process.pid)
	_, _, _, _ = os.process_exec({command = {"taskkill", "/T", "/F", "/PID", pid}}, context.temp_allocator)
	_ = os.process_kill(process)
}
