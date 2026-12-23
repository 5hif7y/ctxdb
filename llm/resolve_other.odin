#+build !windows
package llm

import "core:os"

// The command as given: exec finds a program by its name in PATH.
resolve_command :: proc(command: []string) -> []string {
	return command
}

@(private)
kill_tree :: proc(process: os.Process) {
	_ = os.process_kill(process)
}
