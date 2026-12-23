// The command line of one subcommand: flags with a value, switches and positionals, checked before any store opens.
package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"

Args :: struct {
	usage:       string,
	values:      map[string][dynamic]string, // in the order given
	switches:    map[string]bool,
	positionals: [dynamic]string,
}

// parse_args takes "--flag value" and "--flag=value" for the names in value_flags, "--flag" for those in switches, and
// up to max_positionals other arguments (-1 for any number); after "--" everything is positional. Anything else, a
// missing value included, ends the command with its usage. "--help" prints the usage and exits 0.
parse_args :: proc(usage: string, args: []string, value_flags: []string, switches: []string, max_positionals := 0) -> Args {
	contains :: proc(names: []string, name: string) -> bool {
		for n in names {
			if n == name {
				return true
			}
		}
		return false
	}
	out := Args{usage = usage}
	only_positionals := false
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if only_positionals || !is_flag(arg) {
			append(&out.positionals, arg)
			continue
		}
		if arg == "--" {
			only_positionals = true
			continue
		}
		if arg == "--help" || arg == "-h" {
			fmt.println(cat("usage: ctxdb ", usage))
			os.exit(0)
		}
		name, value := arg, ""
		inline := strings.index_byte(arg, '=')
		if inline > 0 {
			name, value = arg[:inline], arg[inline + 1:]
		}
		switch {
		case contains(value_flags, name):
			if inline < 0 {
				if i + 1 >= len(args) || is_flag(args[i + 1]) {
					usage_error(out, cat(name, " requires a value"))
				}
				i += 1
				value = args[i]
			}
			// --source-id=" " names a session whose id is blank, which is what is wrong with it.
			if strings.trim_space(value) == "" && !(name == "--source-id" && inline > 0) {
				usage_error(out, cat(name, " requires a value"))
			}
			list := out.values[name]
			append(&list, value)
			out.values[name] = list
		case contains(switches, name) && inline < 0:
			out.switches[name] = true
		case:
			usage_error(out, cat("unknown argument: ", arg))
		}
	}
	if max_positionals >= 0 && len(out.positionals) > max_positionals {
		usage_error(out, cat("unexpected argument: ", out.positionals[max_positionals]))
	}
	return out
}

// "-" alone is a value (standard output), and "-5" a number; "--flag=-value" gives a value that looks like a flag.
@(private = "file")
is_flag :: proc(arg: string) -> bool {
	return len(arg) > 1 && arg[0] == '-' && !(arg[1] >= '0' && arg[1] <= '9')
}

usage_error :: proc(a: Args, message: string) -> ! {
	fail(cat("error: ", message, "\nusage: ctxdb ", a.usage))
}

// The last value given for a flag.
flag :: proc(a: Args, name: string, fallback := "") -> string {
	list := a.values[name]
	return list[len(list) - 1] if len(list) > 0 else fallback
}

has_flag :: proc(a: Args, name: string) -> bool {
	return a.switches[name] || len(a.values[name]) > 0
}

int_flag :: proc(a: Args, name: string, fallback: int, least := 0) -> int {
	text := flag(a, name)
	if text == "" {
		return fallback
	}
	n, ok := strconv.parse_int(strings.trim_space(text), 10)
	if !ok || n < least {
		usage_error(a, fmt.tprintf("%s must be a whole number of at least %d, not %q", name, least, text))
	}
	return n
}

float_flag :: proc(a: Args, name: string, fallback: f64) -> f64 {
	text := flag(a, name)
	if text == "" {
		return fallback
	}
	n, ok := strconv.parse_f64(strings.trim_space(text))
	if !ok {
		usage_error(a, fmt.tprintf("%s must be a number, not %q", name, text))
	}
	return n
}

// time_flag takes an RFC 3339 time or a plain date or time in UTC, and gives it as the store writes its own.
time_flag :: proc(a: Args, name: string) -> string {
	text := strings.trim_space(flag(a, name))
	if text == "" {
		return ""
	}
	if t, consumed := time.rfc3339_to_time_utc(text); consumed == len(text) && consumed > 0 {
		y, mo, d := time.date(t)
		h, mi, s := time.clock(t)
		return fmt.aprintf("%04d-%02d-%02d %02d:%02d:%02d", y, int(mo), d, h, mi, s)
	}
	shape := "0000-00-00 00:00:00"
	if len(text) == 10 || len(text) == 19 {
		ok := true
		for c, i in text {
			ok &&= (c >= '0' && c <= '9') if shape[i] == '0' else u8(c) == shape[i]
		}
		if ok {
			return text
		}
	}
	usage_error(a, fmt.tprintf("%s must be a date (2026-01-31) or an RFC 3339 time (2026-01-31T10:00:00Z), not %q", name, text))
}

// The id of a positional, "12" or "#12".
id_argument :: proc(a: Args, index: int) -> i64 {
	if index >= len(a.positionals) {
		usage_error(a, "an id is required")
	}
	text := strings.trim_prefix(a.positionals[index], "#")
	n, ok := strconv.parse_i64(text, 10)
	if !ok || n <= 0 {
		usage_error(a, fmt.tprintf("invalid id: %q", a.positionals[index]))
	}
	return n
}
