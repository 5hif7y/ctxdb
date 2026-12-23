# ctxdb

`ctxdb` is an incremental **Odin port of Engram's local memory core**. It keeps
Engram's local-first contract: sessions, observations, prompts, FTS5 search,
topic-key upserts, deduplication, review dates, soft deletes, a CLI, and a
stdio MCP server over one SQLite database.

The project prefers pure Odin:

- Odin standard library for arguments, environment, files, JSON, text, hashing,
  process I/O, and the MCP transport.
- Direct `foreign import` bindings to the **system SQLite** library for
  persistence and FTS5. Odin's standard library does not ship SQLite, and
  vendoring a SQLite amalgamation would contradict the single-binary,
  no-embedded-scripting goal.
- Python is used only for auxiliary black-box tests under `scripts/`. No Python
  (or any other language) is embedded in the binary.

## Status

A local command-line tool over Engram's store: everything of Engram that serves one is here, and
[PARITY.md](PARITY.md) says what is left out and why (the cloud, the daemon, agent hooks and installers).

- The same SQLite schema, FTS5 indexes, schema version and migration lock as Engram; stores of older versions are
  upgraded in place.
- Project detection: explicit project, `ENGRAM_PROJECT`, `.engram/config.json`, Git origin remote / repository root
  (linked worktrees are their main checkout), single child repository, directory basename.
- Sessions, observations, prompts, topic upserts, exact dedupe, review dates, pin/unpin, soft/hard delete, earlier
  versions, timeline, bounded context, stats, project curation.
- Conflicts: candidates at each save, paged scans, verdicts by hand, by an agent, or by an external `claude` or
  `opencode` CLI with Engram's prompt; search shows what supersedes or contradicts each result.
- `doctor`: read-only checks with evidence, and repairs that can be planned first and back the store up.
- Local JSON export/import, incremental Git sync in Engram's chunk format, and incremental Obsidian export with
  session/topic hubs, graph configuration and an optional polling watch mode.
- Interactive terminal UI (`tui`), local HTTP JSON API (`serve`) and MCP stdio server (`mcp`, 27 memory tools) over
  the same store.
- Portable Agent Skills memory protocol and a `setup` command that prints MCP snippets for most hosts; `setup pi`
  writes Pi's user MCP config and skill.

## Requirements

- Odin `dev-2026-12` or newer (`core:compress/deflate`).
- System SQLite 3 with FTS5 and the `trigram` tokenizer. On Debian/Ubuntu:

  ```sh
  sudo apt install libsqlite3-dev sqlite3
  ```

  Verify FTS5 trigram support:

  ```sh
  sqlite3 :memory: "CREATE VIRTUAL TABLE t USING fts5(x, tokenize='trigram');"
  ```

On Windows, the SQLite the system ships (`System32\winsqlite3.dll`, 3.43 on Windows 10 22H2, with FTS5 and
`trigram`) through `winsqlite3.lib` of the Windows SDK: nothing to install beyond the SDK.

## Build

```sh
make build
./ctxdb version
```

or directly, `odin build . -out:ctxdb` (`-out:ctxdb.exe` on Windows, where an agent CLI is found by `PATHEXT`, as Go's
`exec.LookPath` does, and Ctrl+Break stops `obsidian-export --watch`).

## Use

The data directory defaults to `~/.engram` and uses the same `engram.db`
filename as the Go implementation. A nonblank `ENGRAM_DATA_DIR` must be an
absolute path.

```sh
export ENGRAM_DATA_DIR="$HOME/.engram"

ctxdb init my-project                    # names this directory's project, in .engram/config.json
ctxdb projects current                   # which project a command here works on, and why
ctxdb save "JWT auth middleware" "**What**: ..." --type architecture --topic architecture/auth
ctxdb search "auth" --compact
ctxdb get 1 --history                    # with its earlier versions
ctxdb context --max-bytes 4000 --older-history
ctxdb timeline 1
ctxdb conflicts scan --apply             # a page of 100; --cursor goes on from where it says
ctxdb conflicts list
ctxdb doctor
ctxdb doctor repair --project my-project --check session_project_directory_mismatch --dry-run
ctxdb projects merge --from My_Project --to my-project --dry-run
ctxdb export backup.json --all
ctxdb import backup.json
ctxdb obsidian-export --vault ~/vault --all --watch --interval 10m
ctxdb sync                               # what is new, as a chunk in .engram/ to commit
ctxdb sync --import                      # what others committed
ctxdb serve 7437
```

A command works on the project of the current directory; `--project NAME` or `--all` say otherwise. `--help` after a
command prints its arguments, and an unknown one is an error. Most commands print text, and JSON with `--json`. The exit
code is 0 when it worked, 1 when it did not, or when the doctor finds something blocked.

`sync` leaves prompts out unless `--include-prompts` says so, and a project's chunk has no personal memories. What is
committed stays in Git's history: review `.engram/` first.

Semantic scan requires one of the external agent CLIs already installed and
authenticated, and spends calls of its account: it asks first, unless `--yes`. Selection uses `--runner` or
`ENGRAM_AGENT_CLI`:

```sh
ENGRAM_AGENT_CLI=claude ./ctxdb conflicts scan --semantic --project my-project --apply
ENGRAM_AGENT_CLI=opencode ./ctxdb conflicts scan --semantic --project my-project --apply
```

Agent setup / skill:

```sh
./ctxdb setup                         # list targets
./ctxdb setup generic                 # print an MCP snippet, no writes
./ctxdb setup claude-code             # print the Claude CLI command
./ctxdb setup --install-skill         # install ~/.agents/skills/ctxdb/SKILL.md
./ctxdb setup opencode --install-skill --skill-dir ~/.config/opencode/skills
./ctxdb setup pi                      # write Pi's mcp.json + user skill
./ctxdb setup pi --print              # preview Pi changes without writing
```

`ctxdb setup` is print-only for most agents: it does not rewrite
`~/.claude.json`, `opencode.json`, `config.toml`, or any other host config. The
portable skill uses logical `mem_*` names and works with any Agent Skills
client; register `ctxdb` as a separate MCP server.

Pi is the exception: `ctxdb setup pi` writes
`<PI_CODING_AGENT_DIR or ~/.pi/agent>/mcp.json` and
`<agent-dir>/skills/ctxdb/SKILL.md`. It preserves unrelated top-level keys and
other MCP servers and uses `exposure: "direct"` so the `mem_*` tools are
available to the memory skill. Restart Pi or run `/reload` after setup.

MCP stdio (newline-delimited JSON-RPC):

```sh
./ctxdb mcp --project my-project
```

Example request:

```json
{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"mem_search","arguments":{"query":"auth"}}}
```

## Test

```sh
make test
```

`scripts/smoke.py` and `scripts/parity_smoke.py` drive the built binary as a black box over temporary stores, the second
one function per subject (`--only NAME` runs some of them). `scripts/tui_smoke.py` drives the TUI through a terminal of
its own, a pty or a Windows pseudoconsole. They use only Python's standard library, and `git` for real worktrees.

## Layout

```text
main.odin              entry point, command table and project resolution
cli_args.odin          the arguments of a command
cmd_*.odin             the commands: memory, projects, conflicts, data, system
project/detect.odin    project identity resolution (Git metadata read directly)
store/                 SQLite schema and migrations, sessions, observations, search, context, prompts,
                       relations and scans, consolidation, export/import, maintenance
sqlite/                minimal SQLite3 bindings and statement wrapper
diagnostic/            the doctor's checks and repairs
conflicts/             the conflict scan, with or without an agent CLI
llm/                   external agent CLI semantic runner
sync/                  incremental Git chunks
mcp/                   stdio MCP server and tool contract
server/                local HTTP JSON API over core:net
obsidian/              incremental markdown vault exporter + hubs/graph/watch
tui/                   interactive ANSI terminal UI
setup/                 MCP snippets, portable skill, Pi config installer
skills/ctxdb/          portable Agent Skills memory protocol
util/                  normalization (NFC tables generated by scripts/gen_nfc.py), redaction, hashing, times
scripts/               auxiliary tests and the table generator (not embedded)
```

## Design notes

- **One writer path:** the store opens one SQLite connection per process and
  serializes writes with `BEGIN IMMEDIATE`. FTS triggers mirror the Go schema.
- **Compatibility:** every open takes `.migrate.lock`, creates what is missing and
  stamps `PRAGMA user_version`; the first one over an old or large store also builds
  indexes and can take some seconds. It does not drop data. A store of a newer
  schema version is used as it is.
- **Redaction:** `<private>...</private>` content is replaced by `[REDACTED]`
  before persistence, as in Engram.
- **Replay safety:** `mem_save` accepts an optional `operation_id`; the
  `observation_save_operations` ledger returns an identical replay and rejects
  a changed payload.
- **HTTP server:** `serve` binds `127.0.0.1` by default and exposes the local
  JSON route subset used by CLI/MCP integrations. It is a local API, not the
  cloud sync transport.
- **TUI:** ANSI rendering, termios raw mode and Windows console events are
  implemented directly in Odin.
- **Semantic LLM:** the runner shells out to `claude` or `opencode`; no model
  SDK or HTTP/TLS client is embedded. Each call has a timeout, after which the CLI
  is ended with what it started.
- **Agent setup:** print-only by design for most hosts. The portable skill is
  the agnostic layer; each host owns its MCP registration. `setup pi` is the
  deliberate exception: it writes Pi's user MCP file and skill, preserving
  unrelated config and using direct MCP exposure.
- **Obsidian watch:** polling loop with an immediate first cycle, atomic state
  replacement and `SIGINT`/`SIGTERM` shutdown on POSIX. `--force` and graph
  config apply only to the first cycle. Run one exporter per vault; scoped
  exports cannot retire notes for rows outside their snapshot.
- **Git identity:** `.git/config` and `.git` worktree files are parsed directly
  instead of spawning `git`, keeping identity resolution dependency-free.
