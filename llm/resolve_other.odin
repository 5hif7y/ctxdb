#+build !windows
package llm

// The command as given: exec finds a program by its name in PATH.
resolve_command :: proc(command: []string) -> []string {
	return command
}
