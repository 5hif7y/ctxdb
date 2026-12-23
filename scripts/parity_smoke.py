#!/usr/bin/env python3
"""Black-box tests of the tasks in PARITY.md, one function per subject, each over its own temporary store.

Usage:
    python3 scripts/parity_smoke.py [--binary ./ctxdb] [--only NAME] [--jobs N] [--keep]
"""

from __future__ import annotations

import argparse
import concurrent.futures
import contextlib
import hashlib
import json
import os
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import time
import traceback
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BINARY = ROOT / ("ctxdb.exe" if os.name == "nt" else "ctxdb")


class Box:
    """One temporary store and working directory, and the ways to drive the binary over them."""

    def __init__(self, base: Path):
        self.base = base
        self.data = base / "data"
        self.cwd = base / "work"
        self.data.mkdir()
        self.cwd.mkdir()

    def env(self, extra: dict | None = None) -> dict:
        env = {k: v for k, v in os.environ.items() if not k.startswith(("ENGRAM_", "CTXDB_"))}
        env["ENGRAM_DATA_DIR"] = str(self.data)
        env.update(extra or {})
        return env

    def raw(self, *args: str, cwd: Path | None = None, env: dict | None = None, stdin: str | None = None,
            timeout: float = 60) -> subprocess.CompletedProcess:
        return subprocess.run([str(BINARY), *map(str, args)], cwd=cwd or self.cwd, env=self.env(env), input=stdin,
                              text=True, encoding="utf-8", capture_output=True, timeout=timeout)

    def run(self, *args: str, **kw) -> str:
        done = self.raw(*args, **kw)
        assert done.returncode == 0, (args, done.returncode, done.stdout, done.stderr)
        return done.stdout

    def json(self, *args: str, **kw):
        return json.loads(self.run(*args, **kw))

    def fails(self, *args: str, code: int = 1, **kw) -> str:
        done = self.raw(*args, **kw)
        assert done.returncode == code, (args, done.returncode, done.stdout, done.stderr)
        return done.stderr + done.stdout

    def mcp(self, *calls: tuple[str, dict], server_args: tuple[str, ...] = (), **kw) -> list[dict]:
        lines = "".join(json.dumps({"jsonrpc": "2.0", "id": i, "method": "tools/call",
                                    "params": {"name": name, "arguments": arguments}}) + "\n"
                        for i, (name, arguments) in enumerate(calls, 1))
        out = self.run("mcp", *server_args, stdin=lines, **kw)
        answers = [json.loads(line)["result"] for line in out.splitlines() if line.strip()]
        assert len(answers) == len(calls), out
        return answers

    def text(self, name: str, arguments: dict, **kw) -> str:
        answer = self.mcp((name, arguments), **kw)[0]
        assert not answer.get("isError"), answer
        return answer["content"][0]["text"]

    @contextlib.contextmanager
    def db(self):
        conn = sqlite3.connect(self.data / "engram.db")
        try:
            yield conn
            conn.commit()
        finally:
            conn.close()

    def rows(self, sql: str, *binds) -> list[tuple]:
        with self.db() as conn:
            return conn.execute(sql, binds).fetchall()


TESTS = []


def test(fn):
    TESTS.append(fn)
    return fn


# ─── Migrations ─────────────────────────────────────────────────────────────

@test
def schema_version(box: Box):
    box.run("save", "One", "a memory", "--project", "p")
    assert box.rows("pragma user_version") == [(1,)]
    assert (box.data / ".migrate.lock").exists()
    # A store of a newer engram: read and written as it is, its schema untouched.
    with box.db() as conn:
        conn.execute("pragma user_version = 99")
        conn.execute("drop index idx_obs_topic")
    done = box.raw("search", "memory", "--project", "p")
    assert done.returncode == 0 and "One" in done.stdout, done
    assert "newer than this binary" in done.stderr, done.stderr
    assert box.rows("pragma user_version") == [(99,)]
    assert box.rows("select 1 from sqlite_master where name = 'idx_obs_topic'") == []


@test
def migration_lock(box: Box):
    # Many first starts at once: every one waits for its turn and none fails.
    procs = [subprocess.Popen([str(BINARY), "save", f"Title {i}", f"body {i}", "--project", "p"], cwd=box.cwd,
                              env=box.env(), stdout=subprocess.PIPE, stderr=subprocess.PIPE) for i in range(12)]
    for proc in procs:
        out, err = proc.communicate(timeout=60)
        assert proc.returncode == 0, (out, err)
    assert box.rows("select count(*) from observations") == [(12,)]
    # A stuck holder is an error that names the lock, not a hang.
    with open(box.data / ".migrate.lock", "r+b") as held:
        if os.name == "nt":
            import msvcrt
            held.seek(0)
            msvcrt.locking(held.fileno(), msvcrt.LK_NBLCK, 1)
        else:
            import fcntl
            fcntl.flock(held, fcntl.LOCK_EX)
        message = box.fails("stats", "--all", env={"CTXDB_MIGRATION_LOCK_TIMEOUT_MS": "300"})
        assert "waiting for migration lock" in message and ".migrate.lock" in message, message
        if os.name == "nt":
            held.seek(0)
            msvcrt.locking(held.fileno(), msvcrt.LK_UNLCK, 1)
    box.run("stats", "--all")


@test
def legacy_store(box: Box):
    # The first engram: observations.id is a plain INT, chunks have no target, sessions no ownership.
    with box.db() as conn:
        conn.executescript("""
            CREATE TABLE sessions (id TEXT PRIMARY KEY, project TEXT, directory TEXT NOT NULL,
                started_at TEXT NOT NULL DEFAULT (datetime('now')), ended_at TEXT, summary TEXT);
            CREATE TABLE observations (id INT, session_id TEXT, type TEXT, title TEXT, content TEXT, tool_name TEXT,
                project TEXT, created_at TEXT);
            CREATE TABLE user_prompts (id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT NOT NULL,
                content TEXT NOT NULL, project TEXT, created_at TEXT NOT NULL DEFAULT (datetime('now')));
            CREATE TABLE sync_chunks (chunk_id TEXT PRIMARY KEY, imported_at TEXT NOT NULL DEFAULT (datetime('now')));
            CREATE VIRTUAL TABLE observations_fts USING fts5(title, content, tool_name, type, project,
                content='observations', content_rowid='id');
            CREATE TRIGGER obs_fts_insert AFTER INSERT ON observations BEGIN
                INSERT INTO observations_fts(rowid, title, content, tool_name, type, project)
                VALUES (new.id, new.title, new.content, new.tool_name, new.type, new.project); END;
            INSERT INTO sessions(id, project, directory) VALUES
                ('s1', 'old', '/x'), ('manual-save-old', 'old', '/x'), ('manual-save-other', 'old', '/x'), ('nobody', NULL, '/x');
            INSERT INTO observations(id, session_id, type, title, content, project, created_at) VALUES
                (7, 's1', 'decision', 'Legacy seven', 'kept under its id', 'old', '2024-01-01 00:00:00');
            DROP TRIGGER obs_fts_insert;
            INSERT INTO observations(id, session_id, type, title, content, project, created_at) VALUES
                (7, 's1', '', '', 'the same id again', 'old', '2024-01-02 00:00:00'),
                (NULL, 's1', 'bugfix', 'No id', 'a null id', 'old', '');
            INSERT INTO user_prompts(session_id, content, project) VALUES ('s1', 'an old prompt', NULL);
            INSERT INTO sync_chunks(chunk_id) VALUES ('abcd1234');
        """)
    out = box.run("search", "kept under", "--project", "old")
    assert "#7 (decision) — Legacy seven" in out, out
    rows = box.rows("select id, type, title, scope, revision_count, duplicate_count, created_at = updated_at, sync_id like 'obs-%', "
                    "created_at <> '' from observations order by id")
    assert rows[0] == (7, "decision", "Legacy seven", "project", 1, 1, 1, 1, 1), rows
    assert rows[1][1:3] == ("manual", "Untitled observation") and rows[2][2] == "No id", rows
    assert len({r[0] for r in rows}) == 3 and all(r[8] for r in rows), rows
    assert box.rows("select target_key, chunk_id from sync_chunks") == [("local", "abcd1234")]
    assert box.rows("select project, sync_id like 'prompt-%' from user_prompts") == [("", 1)]
    assert box.rows("select id, ownership_mode from sessions order by id") == [
        ("manual-save-old", "project_owned"), ("manual-save-other", None), ("nobody", None), ("s1", "shared")]
    assert "No id" in box.run("search", "null id", "--project", "old")
    # A row added after the upgrade goes on from the highest id, and the index follows it.
    box.run("save", "After", "written after the upgrade", "--project", "old")
    assert "After" in box.run("search", "after the upgrade", "--project", "old")
    assert box.rows("pragma foreign_key_check") == []


@test
def engram_opens_ctxdb_stores(box: Box):
    # What engram's migrate runs over sync_apply_deferred and user_prompts must succeed on a store of ctxdb's.
    box.run("save", "One", "a memory", "--project", "p")
    with box.db() as conn:
        conn.executescript("""
            CREATE INDEX IF NOT EXISTS idx_sad_status_seen ON sync_apply_deferred(apply_status, first_seen_at);
            CREATE INDEX IF NOT EXISTS idx_sad_scope_status_seen ON sync_apply_deferred(target_key, project, apply_status, first_seen_at);
            CREATE INDEX IF NOT EXISTS idx_sad_payload_sync ON sync_apply_deferred(payload_sync_id, entity);
        """)
        # A store of an older ctxdb: its own shape of the table, and one inbox id captured twice.
        conn.executescript("""
            PRAGMA user_version = 0;
            DROP TABLE sync_apply_deferred;
            CREATE TABLE sync_apply_deferred (seq INTEGER PRIMARY KEY AUTOINCREMENT, entity TEXT NOT NULL, entity_key TEXT NOT NULL,
                op TEXT NOT NULL, payload TEXT NOT NULL, error TEXT, apply_status TEXT NOT NULL DEFAULT 'pending',
                attempts INTEGER NOT NULL DEFAULT 0, created_at TEXT, updated_at TEXT);
            DROP INDEX idx_prompts_source_inbox;
            INSERT INTO user_prompts(sync_id, session_id, content, project, source_inbox_id) VALUES
                ('prompt-1', 'manual-save-p', 'first', 'p', 'in-1'), ('prompt-2', 'manual-save-p', 'second', 'p', 'in-1');
        """)
    box.run("stats", "--all")
    columns = [r[1] for r in box.rows("pragma table_info(sync_apply_deferred)")]
    assert columns[0] == "sync_id" and "first_seen_at" in columns, columns
    assert box.rows("select content, source_inbox_id from user_prompts order by id") == [("first", "in-1"), ("second", None)]
    names = {r[0] for r in box.rows("select name from sqlite_master where type = 'index'")}
    assert {"idx_prompts_source_inbox", "idx_obs_topic", "idx_obs_dedupe", "idx_obs_deleted", "idx_obs_sync_id",
            "idx_obs_scope", "idx_obs_project_lower"} <= names, names


@test
def unicode_topic_identity(box: Box):
    def suggest(title):
        return box.text("mem_suggest_topic_key", {"type": "decision", "title": title, "content": title})
    assert suggest("Plain title") == "decision/plain-title"
    for title, segment in (("Año nuevo", "a-o-nuevo"), ("日本語", "general")):
        expected = f"decision/{segment}-u-" + hashlib.sha256(title.encode()).hexdigest()[:12]
        assert suggest(title) == expected, (suggest(title), expected)
    assert suggest("日本語") != suggest("中文")


def main() -> int:
    global BINARY
    parser = argparse.ArgumentParser()
    parser.add_argument("--binary", default=str(BINARY))
    parser.add_argument("--only", help="run the tests whose name contains this")
    parser.add_argument("--jobs", type=int, default=4, help="tests at a time")
    parser.add_argument("--keep", action="store_true", help="keep the temporary stores")
    args = parser.parse_args()
    BINARY = Path(args.binary).resolve()
    if not BINARY.exists():
        raise SystemExit(f"binary not found: {BINARY} (run `make build`)")

    def one(fn) -> str | None:
        base = Path(tempfile.mkdtemp(prefix=f"ctxdb-{fn.__name__}-")).resolve()
        start = time.perf_counter()
        try:
            fn(Box(base))
            print(f"ok   {fn.__name__} ({time.perf_counter() - start:.1f} s)", flush=True)
            return None
        except Exception:  # every test reports; the run fails at the end
            print(f"FAIL {fn.__name__}\n{traceback.format_exc()[-3000:]}", flush=True)
            return fn.__name__
        finally:
            if args.keep:
                print(f"     {base}")
            else:
                shutil.rmtree(base, ignore_errors=True)

    # Each test has a store of its own, so they run side by side.
    with concurrent.futures.ThreadPoolExecutor(args.jobs) as pool:
        failed = [name for name in pool.map(one, [t for t in TESTS if not args.only or args.only in t.__name__]) if name]
    print("parity smoke: " + ("OK" if not failed else "FAILED " + ", ".join(failed)))
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
