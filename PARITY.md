# Parity with Engram (Go)

This table tracks the Odin port's current surface. Source of truth for the Go
behavior is the `engram/` repository; when this table and the source disagree,
the source wins.

## Implemented

| Area | Status | Notes |
|---|---|---|
| Local store schema | ✅ core | Sessions, observations, prompts, FTS5 trigram, triggers, review columns, operation ledger table |
| Schema migration | ⚠️ additive | Creates missing core objects and columns; FTS tables and triggers checked and rebuilt as engram's `migrateFTS`. No `user_version`, no `.migrate.lock`, no legacy table rebuilds (tasks 2-3) |
| Project normalization | ⚠️ partial | lowercase/trim/collapse `--`/`__`; no NFC, remote-derived names not lowercased (task 5) |
| Project detection | ⚠️ core | explicit, `ENGRAM_PROJECT`, config, git origin/root, single child, basename; no worktree → main checkout, repository identity binding or implicit-git collision advisory (task 5) |
| Save observation | ✅ | redaction, truncation, scope, dedupe, topic upsert, review dates, sync id |
| Replay-safe saves | ✅ v1 ledger | same fingerprint algorithm and conflict/expiry errors |
| Search | ⚠️ | topic direct hit, FTS5 trigram, short-term LIKE fallback, bm25 composite rank, filters; tokenizer `trigram remove_diacritics 1` where SQLite has it (3.45 on; Windows 10's winsqlite3 3.43 does not, so plain `trigram` there); no `response_format=compact` or relation annotations (tasks 2, 7) |
| Relations / judgments | ✅ core | `mem_judge`, `mem_judge_many`, `mem_compare`, conflict list/show/stats, lexical candidate scan |
| Semantic conflict scan | ✅ | locked prompt, `claude`/`opencode` external runner, dry-run/apply, CLI + HTTP |
| TUI | ✅ core | dashboard, search, recent, detail, timeline, sessions, session detail; ANSI/termios |
| Agent skill / setup | ✅ minimal | portable `SKILL.md`; print-only MCP snippets for most hosts; `setup pi` writes Pi `mcp.json` + skill (atomic, preserves unrelated config) |
| Consolidation | ✅ core | preview/confirm merge, provenance footer, internal fingerprint |
| Passive capture | ⚠️ core | Key Learnings / Aprendizajes parsing; saves type `learning` where engram saves `passive` with `tool_name`; title cut can split UTF-8 (task 13) |
| Session finalization | ✅ | summary observation + ended session + local finalization journal |
| Export / import | ✅ core | Engram backup shape 0.2.0; stale/duplicate handling |
| Local git sync | ⚠️ core | gzipped content-addressed chunks + manifest + synced-chunk tracking; every chunk is a full export, manifest v2 ownership and chunk `mutations`/`review_clears` ignored (task 11) |
| Compatibility / migrate-copy | ✅ | read-only inspection and `VACUUM INTO` copy migration |
| Obsidian export | ✅ | incremental state (the same file as engram's: decimal-ID keys, `pending_retirements`), markdown notes/frontmatter, session/topic hubs (session hubs pruned within a scoped run, topic hubs only on full scope; a scoped run never replaces a shared topic hub), `--org`, graph.json preserve/force/skip, polling `--watch` |
| Org grouping axis | ✅ | engram 820c7ba, 0efd6ad, a4e8592: `observations.org` + index; save/upsert/dedupe per org; search, project list, CLI `--org`, MCP `org`, HTTP `?org=`, `/project/current` and `mem_current_project` org; config `org`; backups keep the stored org when they omit it |
| HTTP serve API | ⚠️ subset | local JSON routes for sessions, observations, search, context, prompts, stats, export/import, conflicts, review, passive, consolidate; response shapes, `?expected_project=` on PATCH/DELETE and several routes differ (tasks 12-13) |
| Project maintenance | ✅ core | merge variants, prune empty projects, delete session/prompt/project |
| Context | ✅ | sessions, prompts, pinned, recent unpinned observations |
| Timeline | ✅ | before/after/session/total |
| Prompts | ✅ | add, recent, FTS/LIKE search |
| Stats / projects | ✅ | global and per-project counts |
| Pin / review / delete | ✅ | soft/hard delete, review list and mark-reviewed |
| CLI | ✅ subset | see README |
| MCP stdio | ⚠️ | 27 tools, newline JSON-RPC; `mem_session_summary`, `mem_save_prompt`, `mem_timeline` and `mem_consolidate` take engram's arguments and answer in its forms; no project envelope, structured errors (other than `mem_consolidate`'s) or context budgets (tasks 4, 7) |
| Prompt capture on save | ✅ | `capture_prompt` (default true): the prompt `mem_save_prompt` recorded for the session and project, kept once |
| Owner assertions | ✅ | `mem_update`/`mem_delete` require `expected_project`, checked in the write's transaction |
| Windows | ✅ | `winsqlite3`, console raw mode, `PATHEXT` lookup of agent CLIs, Ctrl+Break for `--watch`; `tui_smoke.py` needs a POSIX pty |
| Local time | ✅ | `util.FormatLocal`: `ENGRAM_TIMEZONE`, else the system zone (Odin `core:time/timezone`), in the CLI's `get`, `session get`, `timeline` and prompt listings |

## Deferred / not yet ported

| Area | Why deferred |
|---|---|
| Cloud sync mutations / delivery | Local chunk sync works, but mutation ledgers, deferred relations, tombstones and cloud acknowledgements are not ported |
| Cloud transport/autosync | Depends on the cloud backend, Postgres, and auth; out of this phase |
| Full per-agent installers | The print-only setup and portable skill cover the agnostic path; plugin/marketplace/npm installers are intentionally not ported |
| TUI cloud/setup screens | Local memory screens only; cloud/setup UI remains out of scope |
| `doctor` | A stub: reports ok without running checks; engram's local checks and `repair --plan/--dry-run/--apply` are task 6 |
| Full legacy migration matrix | Core additive columns only; Go migration branches are not all reproduced |
| Unicode NFC project names | No normalization tables in Odin stdlib; a pure-Odin table can be added later |

## Deliberate differences

- SQLite is linked from the **system** library (`system:sqlite3`, `winsqlite3` on Windows) instead of a
  vendored Go driver. Windows 10's winsqlite3 is 3.43, without trigram's `remove_diacritics` (3.45): its FTS
  tables are plain `trigram`, and an engram store opened there has them rebuilt so.
- MCP results may wrap full observations in an `{"observation": …, "state": …}`
  object where the Go server returns a flatter shape. Tool names match.
- Conflict scan uses local FTS similarity unless `--semantic` is set; the
  semantic path shells out to an external agent CLI.
- The Obsidian exporter does not compare physical file identities (Go `os.SameFile`) before
  retiring a path: a case-only alias of a live note is protected only by its cleaned path.
- An explicit empty `org` in a backup imports as `''`, but exports back omitted (as NULL does).
- `setup` is print-only and skill-oriented for most hosts, unlike Go's
  per-agent installers. `setup pi` is the exception: it writes Pi's user
  `mcp.json` and skill, preserving unrelated configuration.
- Obsidian `--watch` is a polling loop (default 10m, minimum 1m). It applies
  `--force` and graph config only on the first cycle and runs one exporter per
  vault.
- The HTTP API implements the local route subset and does not implement cloud
  auth/dashboard routes.
- Python scripts are auxiliary tests only. They are never invoked by the binary.

## Local parity tasks (SQLite, Windows)

Measured against engram on 2026-12-09; cloud, Postgres, auth and marketplace installers are out of scope.
Sizes: S under 50 lines, M 50-200, L over 200. In order of impact for a local user.

1. ~~**MCP argument contracts**~~ — done: summary, prompt, timeline (MCP and HTTP) and consolidate as engram (S-M each): `mem_session_summary` takes `content` (session optional, does not
   end it); `mem_timeline` takes `observation_id` and `project` (and HTTP `/timeline`); `mem_consolidate`
   takes `ids_to_delete`, `new_title`, `new_content`, `expected_project`, `confirm`, `fingerprint` and returns
   `{status, plan, survivor, soft_deleted_ids}`; `mem_save_prompt` has `session_id` optional, `directory`/`cwd`.
2. **FTS and migration safety** (M): ~~tokenizer `trigram remove_diacritics 1`; compare FTS DDL, columns and
   triggers and rebuild them as engram's `migrateFTS`~~ (done; the tokenizer only where SQLite has it); left:
   `PRAGMA user_version` (refuse a newer store) and the `.migrate.lock` around migrations.
3. **Old engram.db upgrades** (M): rebuild a legacy observations table, migrate `sync_chunks`, normalize
   legacy rows (`updated_at`, `sync_id`, scope, counts), fill NULL prompt `project`/`sync_id`; the missing
   indexes (topic, dedupe, deleted, sync_id, scope, `LOWER(project)`, unique `idx_prompts_source_inbox`);
   Unicode topic identity (`appendUnicodeTopicIdentity`).
4. **Project envelope and errors** (L): `{project, project_source, project_path, result, warning}` on every
   tool; `mem_save`'s `id`, `sync_id`, `state`, `review_after`, `truncation`, `judgment_required`,
   `candidates[]`; `error_code`/`available_projects`/`hint` for engram's codes; `project_choice_reason` and the
   5-minute `recovery_token`.
5. **Project detection** (M): lowercase remote-derived names, NFC, worktrees to the main checkout, the
   repository identity binding, noise directories skipped in the child scan, config names with path or
   control characters rejected, the implicit-git collision advisory.
6. **Doctor** (L, ~600-900): engram's local checks (session/project mismatches, invalid identity, orphaned
   observations and relations, unowned projects, SQLite lock contention, ambiguous runtime sessions),
   `--project`/`--check`, `repair --plan|--dry-run|--apply` with a backup, MCP `mem_doctor` arguments.
7. **Context and search** (M): `mem_context` `max_bytes` (16384, cap 65536), `compact`, `older_history`,
   pinned cap 20; `mem_search` `response_format=compact`, relation annotations, `scope=personal` across
   projects; `mem_get_observation` `include_history`/`history_cursor`.
8. **Fingerprints** (M): consolidation v2 as engram (SHA-256 of Go's HTML-escaping `json.Marshal` over all its
   fields; today ctxdb's preview and engram's are not interchangeable, and a change to type, topic, org,
   review date or counts does not invalidate a preview); the replay fingerprint over the project as requested,
   before owner resolution.
9. **Windows CLI** (S-M): `init` splits paths on backslashes too; a positional `serve` port wins over
   `ENGRAM_PORT`; unknown arguments rejected; SQLite temp directory pinned under the data dir;
   USERPROFILE/LOCALAPPDATA home fallback; relative `ENGRAM_DATA_DIR` accepted; no arguments exits 1.
10. **Conflict scan** (M): `--cursor`, `--since`, `--all`, `next_cursor` (today only the first 100 rows),
    `--concurrency`, `--timeout-per-call`, `--yes`, `--dry-run`, `conflicts prune`.
11. **Local git sync** (M-L): incremental chunks (new rows only), manifest v2 ownership, chunk `mutations` and
    `review_clears` applied.
12. **Local lifecycle** (L): `hook` subcommands (Claude, Codex, resolve-hook-project); daemon verbs `run [-d]`,
    `ps`, `stop`, `logs [-f]`, `restart`; managed runtime sessions, generation fence, identity repair;
    `mcp --tools=PROFILE`/`ENGRAM_TOOLS`, instructions, annotations; `test`, `protocol-mode`, `instance-id`;
    `projects alias|consolidate|rescue-ownership`, `prune --paths-only`, `merge` requiring `--dry-run|--apply`.
13. **Small fixes** (S each): HTTP shapes (`/sessions/{id}/end` "completed", `POST /sessions` 409 codes,
    `/projects` `{projects, count}`, `/health` `instance_id`/`capabilities`, error `code`, `/search` without
    `q` 400), `?expected_project=` on PATCH/DELETE, PATCH keeping explicit `""`, `%XX` at the end of a value;
    remaining local routes; passive capture as engram (type `passive`, `##`/`###` only, UTF-8-safe title);
    prompts truncated at 50,000 bytes; microsecond timestamps and `FormatLocal` reading fractional ones; text
    output where engram prints text (conflicts, sync, import, merge); TUI Unicode search, clipboard, session
    delete; export without relation `id` and keeping `confidence: 0`.

Already matching: the 15-minute dedupe window, topic upsert, 50,000-byte truncation and its marker, `<private>`
redaction, FTS sanitizing and the LIKE fallback, the v1 save fingerprint, pragmas, the Obsidian exporter, and the
consolidation plan and footer.
