package util

import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"
import "core:time/datetime"
import "core:time/timezone"

// FormatLocal shows a UTC timestamp in the configured display time zone, as engram's timeutil.FormatLocal does:
// the zone of ENGRAM_TIMEZONE (an IANA name), or the system's own when it is unset or unknown, in the layout
// "2006-01-02 15:04:05". It takes SQLite's "YYYY-MM-DD HH:MM:SS" and RFC 3339; anything else comes back unchanged.
FormatLocal :: proc(utc: string, allocator := context.allocator) -> string {
	t, parsed := parse_timestamp(utc)
	if !parsed {
		return utc
	}
	dt, valid := time.time_to_datetime(t)
	if !valid {
		return utc
	}
	if region := display_region(); region != nil {
		if local, converted := timezone.datetime_to_tz(dt, region); converted {
			dt = local
		}
	}
	return fmt.aprintf("%04d-%02d-%02d %02d:%02d:%02d", dt.year, dt.month, dt.day, dt.hour, dt.minute, dt.second, allocator = allocator)
}

@(private)
parse_timestamp :: proc(text: string) -> (time.Time, bool) {
	text := text
	if len(text) > 20 && text[19] == '.' {
		// A fraction of a second, which is not shown: SQLite's shape ends there, RFC 3339 goes on with its zone.
		end := 20
		for end < len(text) && text[end] >= '0' && text[end] <= '9' {
			end += 1
		}
		text = strings.concatenate({text[:19], text[end:]}, context.temp_allocator)
	}
	if len(text) == 19 && text[4] == '-' && text[7] == '-' && text[10] == ' ' && text[13] == ':' && text[16] == ':' {
		n :: proc(s: string) -> (v: i64, ok: bool) {
			for c in s {
				if c < '0' || c > '9' {
					return 0, false
				}
				v = v * 10 + i64(c - '0')
			}
			return v, true
		}
		y, a := n(text[0:4])
		mo, b := n(text[5:7])
		d, c := n(text[8:10])
		h, e := n(text[11:13])
		mi, f := n(text[14:16])
		s, g := n(text[17:19])
		if !(a && b && c && e && f && g) {
			return {}, false
		}
		return time.components_to_time(y, mo, d, h, mi, s)
	}
	t, consumed := time.rfc3339_to_time_utc(text)
	if consumed == 0 || consumed != len(text) {
		return {}, false
	}
	return t, true
}

// The zone timestamps are shown in, loaded once: ENGRAM_TIMEZONE's, else the system's; nil when neither loads (UTC).
@(private)
display_zone: ^datetime.TZ_Region
@(private)
display_zone_loaded: bool

@(private)
display_region :: proc() -> ^datetime.TZ_Region {
	if display_zone_loaded {
		return display_zone
	}
	display_zone_loaded = true
	if name := os.get_env("ENGRAM_TIMEZONE", context.temp_allocator); name != "" {
		if region, ok := timezone.region_load(name); ok {
			display_zone = region
			return display_zone
		}
	}
	if region, ok := timezone.region_load("local"); ok {
		display_zone = region
	}
	return display_zone
}
