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


# ─── Project detection ──────────────────────────────────────────────────────

def git_dir(path: Path, remote: str | None = None) -> Path:
    """The least of a repository that detection reads: .git with HEAD and config."""
    (path / ".git").mkdir(parents=True)
    (path / ".git" / "HEAD").write_text("ref: refs/heads/main\n")
    (path / ".git" / "config").write_text(f'[remote "origin"]\n\turl = {remote}\n' if remote else "[core]\n")
    return path


def current(box: Box, where: Path, **kw) -> dict:
    return json.loads(box.raw("projects", "current", "--json", cwd=where, **kw).stdout)


@test
def detection_git(box: Box):
    here = box.cwd
    repo = git_dir(here / "Checkout", "git@example.com:Someone/My-Repo.git")
    (repo / "sub").mkdir()
    assert current(box, repo / "sub")["project"] == "my-repo", "a remote's name is lowercase"
    assert current(box, repo)["source"] == "git_remote"
    local = git_dir(here / "Local", r"C:\\repos\\Thing.git")
    assert current(box, local)["project"] == "thing"
    plain = git_dir(here / "Some--Name")
    assert (current(box, plain)["project"], current(box, plain)["source"]) == ("some-name", "git_root")
    # An empty .git is no repository.
    (here / "fake" / ".git").mkdir(parents=True)
    assert current(box, here / "fake")["source"] == "dir_basename"
    # A binding engram left decides the name; an invalid one is an error, and ctxdb writes none.
    assert not (repo / ".git" / "engram-project-identity.json").exists()
    binding = repo / ".git" / "engram-project-identity.json"
    binding.write_text(json.dumps({"version": 1, "id": "0" * 32, "project": "first-name"}))
    assert current(box, repo)["project"] == "first-name"
    binding.write_text(json.dumps({"version": 1, "id": "nothex", "project": "first-name"}))
    assert current(box, repo)["error_code"] == "repository_binding_unavailable"


@test
def detection_worktree(box: Box):
    git = shutil.which("git")
    assert git, "git is needed to make a real linked worktree"
    def run_git(*args, cwd):
        subprocess.run([git, "-c", "user.name=t", "-c", "user.email=t@example.com", *args], cwd=cwd, check=True, capture_output=True)
    main = box.cwd / "Main-Checkout"
    main.mkdir()
    run_git("init", "-q", cwd=main)
    run_git("commit", "-q", "--allow-empty", "-m", "first", cwd=main)
    linked = box.cwd / "wt-feature"
    run_git("worktree", "add", "-q", str(linked), cwd=main)
    found = current(box, linked)
    assert (found["project"], found["source"]) == ("main-checkout", "git_root"), found
    run_git("remote", "add", "origin", "https://example.com/x/Real-Name", cwd=main)
    found = current(box, linked)
    assert (found["project"], found["source"]) == ("real-name", "git_remote"), found
    # A config belongs to its checkout, and wins there only.
    (linked / ".engram").mkdir()
    (linked / ".engram" / "config.json").write_text('{"project_name": "just-this-one", "org": " acme "}')
    (linked / "deep").mkdir()
    found = current(box, linked / "deep")
    assert (found["project"], found["source"], found["org"]) == ("just-this-one", "config", "acme"), found
    assert current(box, main)["project"] == "real-name"


@test
def detection_children(box: Box):
    here = box.cwd
    for name in ("node_modules", ".hidden", "vendor"):
        git_dir(here / name)
    assert current(box, here)["source"] == "dir_basename", "noise and hidden directories are not projects"
    git_dir(here / "Only")
    found = current(box, here)
    assert (found["project"], found["source"]) == ("only", "git_child"), found
    git_dir(here / "Another")
    found = current(box, here)
    assert found["error_code"] == "ambiguous_project" and found["available_projects"] == ["another", "only"], found
    message = box.fails("save", "t", "c")
    assert "another, only" in message and "--project" in message, message
    assert not (box.data / "engram.db").exists(), "nothing is opened before the project is known"
    box.run("save", "t", "c", "--project", "only")


@test
def project_names(box: Box):
    import unicodedata
    # Two spellings of one name are one project.
    box.run("save", "One", "composed", "--project", "Caf\u00e9")
    box.run("save", "Two", "decomposed", "--project", "cafe\u0301")
    assert box.rows("select distinct project from observations") == [("caf\u00e9",)]
    # NFC against Python's own, over many combinations of bases and marks.
    bases = "aeiouncsdhy" + "\u03b1\u0438\u1100\u1112\u1161\u11a8\uac00\u0915\u0f40\u1ea1\u01b0\u00fc"
    marks = "\u0300\u0301\u0308\u0323\u0327\u0328\u031b\u0302\u0304\u0307\u05b0\u093c\u1161\u11a8\u11c2\u0345\u0334"
    names = [b + m1 + m2 + m3 for i, b in enumerate(bases) for j, m1 in enumerate(marks) for m2, m3 in [(marks[(3 * i + 5 * j) % len(marks)], marks[(i + j) % len(marks)] * (j % 2))]]
    assert len(names) > 250, len(names)
    calls = [("mem_save", {"title": str(i), "content": f"body {i}", "project": name, "capture_prompt": False}) for i, name in enumerate(names)]
    box.mcp(*calls)
    stored = dict(box.rows("select title, project from observations where title not in ('One', 'Two')"))
    wrong = [(names[i], stored[str(i)]) for i in range(len(names)) if unicodedata.normalize("NFC", names[i]) != stored[str(i)]]
    assert not wrong, (len(wrong), [(ascii(a), ascii(b)) for a, b in wrong[:5]])
    # A path or a control character is not a name, wherever it comes from.
    for bad in ("a/b", "a\\b", "a\tb"):
        assert "invalid project name" in box.fails("save", "t", "c", "--project", bad)
        (box.cwd / ".engram").mkdir(exist_ok=True)
        (box.cwd / ".engram" / "config.json").write_text(json.dumps({"project_name": bad}))
        assert current(box, box.cwd)["error_code"] == "invalid_project_config"
    # A read of a project nobody saved to is a typo.
    assert "unknown project: nope" in box.fails("search", "x", "--project", "nope")


# ─── The command line ───────────────────────────────────────────────────────

@test
def arguments(box: Box):
    done = box.raw()
    assert done.returncode == 1 and "Commands:" in done.stdout, done
    box.run("save", "--project", "p", "--", "--title", "-content")
    assert box.rows("select title, content from observations") == [("--title", "-content")]
    for args in (["search", "x", "--limt", "3"], ["search", "x", "--limit", "many"], ["search", "x", "--limit"], ["search", "x", "--type", "--all"],
                 ["delete", "1", "--dry-run"], ["delete", "one"], ["get"], ["stats", "extra"], ["save", "only a title"],
                 ["import"], ["sync", "--import", "--status"], ["projects", "merge", "--from", "a", "--to", "b"], ["projects", "nothing"],
                 ["session", "end", "s", "--project", "p"], ["serve", "seven"], ["doctor", "--jsn"], ["nonsense"]):
        box.fails(*args)
    assert box.rows("select count(*) from observations where deleted_at is null") == [(1,)]
    assert "usage: ctxdb search" in box.run("search", "--help")
    assert "--title" in box.run("search", "content", "--project=p", "--limit=3")
    assert "Total observations" in box.run("timeline", "#1")
    assert "must be an absolute path" in box.fails("stats", "--all", env={"ENGRAM_DATA_DIR": "relative"})


@test
def init_and_home(box: Box):
    where = box.cwd / "My Project"
    where.mkdir()
    assert '"My Project"' in box.run("init", cwd=where)
    config = json.loads((where / ".engram" / "config.json").read_text())
    assert config == {"project_name": "My Project"}, config
    assert current(box, where)["project"] == "my project"
    box.fails("init", "other", cwd=where)
    box.run("init", "other", "--force", cwd=where)
    assert current(box, where)["project"] == "other"
    box.fails("init", "a/b", "--force", cwd=where)
    if os.name == "nt":
        # USERPROFILE names the home, as in Go; LOCALAPPDATA stands in for it.
        home = box.base / "home"
        home.mkdir()
        env = {k: v for k, v in box.env().items() if k != "ENGRAM_DATA_DIR"} | {"USERPROFILE": str(home)}
        done = subprocess.run([str(BINARY), "stats", "--all"], env=env, capture_output=True, text=True, encoding="utf-8", cwd=box.cwd)
        assert done.returncode == 0 and (home / ".engram" / "engram.db").exists(), done
        assert (home / ".engram" / "tmp" / "sqlite").is_dir()


@contextlib.contextmanager
def serving(box: Box, port_env: int | None = None):
    """A running ctxdb serve, and a function that calls it: (method, path, body) to (status, answer)."""
    import socket
    import urllib.error
    import urllib.request
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    server = subprocess.Popen([str(BINARY), "serve", str(port)], cwd=box.cwd, env=box.env({"ENGRAM_PORT": str(port_env)} if port_env else None),
                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    def call(method: str, path: str, body=None):
        request = urllib.request.Request(f"http://127.0.0.1:{port}{path}", method=method, data=None if body is None else json.dumps(body).encode())
        try:
            with urllib.request.urlopen(request, timeout=5) as answer:
                return answer.status, json.loads(answer.read() or b"null")
        except urllib.error.HTTPError as error:
            return error.code, json.loads(error.read() or b"null")

    try:
        for _ in range(100):
            try:
                call("GET", "/health")
                break
            except OSError:
                time.sleep(0.05)
        else:
            raise AssertionError("the server does not answer")
        yield call
    finally:
        server.kill()
        server.wait()


@test
def http_api(box: Box):
    box.run("save", "Café", "first text", "--project", "p", "--topic", "a/b")
    with serving(box, port_env=1) as call:  # the port given wins over ENGRAM_PORT
        assert call("GET", "/health")[1]["status"] == "ok"
        assert call("GET", "/search?project=p")[0] == 400 and call("GET", "/search?q=%20&project=p")[0] == 400
        assert [o["title"] for o in call("GET", "/search?project=p&q=caf%C3%A9")[1]] == ["Café"], "an escape at the end of a value"
        # Only what the body has changes, and an empty string is something.
        status, obs = call("PATCH", "/observations/1", {"topic_key": ""})
        assert status == 200 and "topic_key" not in obs and obs["content"] == "first text", obs
        assert call("PATCH", "/observations/1", {"title": ""})[0] == 400
        assert call("PATCH", "/observations/1?expected_project=q", {"title": "X"})[0] == 409
        assert call("PATCH", "/observations/1?expected_project=", {"title": "X"})[0] == 400
        assert call("PATCH", "/observations/1?expected_project=p", {"title": "Y"})[1]["title"] == "Y"
        assert call("DELETE", "/observations/1?expected_project=q")[0] == 409 and call("DELETE", "/observations/77")[0] == 404
        assert call("DELETE", "/observations/1?expected_project=p")[0] == 200
        assert call("POST", "/observations", {"title": "T", "content": "C", "project": "p", "org": "acme"})[0] == 201
        assert box.rows("select org from observations where title = 'T'") == [("acme",)]
        assert call("GET", "/context?project=p&max_bytes=100")[1]["context"].endswith("[truncated]\n")
        assert call("GET", "/doctor?check=sqlite_lock_contention")[1]["summary"]["total"] == 1
        assert call("POST", "/conflicts/scan", {"project": "p"})[1]["inspected"] == 1 and call("POST", "/conflicts/scan", {})[0] == 400


@test
def rescue_ownership(box: Box):
    box.run("save", "Mine", "of p", "--project", "p")
    with box.db() as conn:
        conn.executescript("""
            INSERT INTO sessions(id, project, directory) VALUES ('lost', '', '/x'), ('mixed', '', '/x'), ('theirs', 'q', '/x');
            INSERT INTO observations(sync_id, session_id, type, title, content, project) VALUES
                ('obs-a', 'lost', 'manual', 'A', 'a', NULL), ('obs-b', 'mixed', 'manual', 'B', 'b', NULL),
                ('obs-c', 'mixed', 'manual', 'C', 'c', 'q'), ('obs-d', 'theirs', 'manual', 'D', 'd', NULL);
            INSERT INTO user_prompts(sync_id, session_id, content, project) VALUES ('prompt-a', 'lost', 'asked', '');
        """)
    ids = dict(box.rows("select title, id from observations"))
    result = box.json("projects", "rescue-ownership", "--project", "p", "--observation", ids["A"], "--observation", ids["B"],
                      "--observation", ids["D"], "--prompt", "1", "--prompt", "77", "--json")
    assert (result["rescued_sessions"], result["rescued_observations"], result["rescued_prompts"]) == (1, 1, 1), result
    assert not result["complete"]
    assert {(b["kind"], b["id"], b["reason"]) for b in result["blocked"]} == {
        ("session", "mixed", "dependent_record_owned_by_other_project"), ("observation", str(ids["B"]), "session_owned_by_other_project"),
        ("session", "theirs", "owned_by_other_project"), ("observation", str(ids["D"]), "session_owned_by_other_project"),
        ("prompt", "77", "missing")}, result
    assert box.rows("select project, ownership_mode from sessions where id = 'lost'") == [("p", "shared")]
    assert box.rows("select title from observations where project = 'p' order by title") == [("A",), ("Mine",)]


@test
def projects_curation(box: Box):
    box.run("save", "One", "first", "--project", "app-one")
    with box.db() as conn:
        conn.executescript("""
            INSERT INTO sessions(id, project, ownership_mode, directory) VALUES ('s1', 'App-One', 'shared', '/x'), ('s2', 'c:/some/path', 'shared', '/x'), ('s3', 'empty', 'shared', '/x');
            INSERT INTO observations(sync_id, session_id, type, title, content, project) VALUES ('obs-x', 's1', 'manual', 'Two', 'second', 'App-One');
        """)
    assert "Would merge App-One" in box.run("projects", "consolidate", "--all", "--dry-run")
    assert box.rows("select count(distinct project) from observations") == [(2,)]
    assert "Merged App-One" in box.run("projects", "consolidate", "--all", "--apply")
    assert box.rows("select distinct project from observations") == [("app-one",)]
    assert "Nothing to consolidate" in box.run("projects", "consolidate", "--all", "--apply")
    out = box.run("projects", "prune", "--paths-only", "--dry-run")
    assert "c:/some/path" in out and "empty" not in out, out
    box.run("projects", "prune", "--paths-only", "--apply")
    assert box.rows("select project from sessions where project like '%/%'") == []
    assert box.rows("select count(*) from sessions where project = 'empty'") == [(1,)]
    box.run("projects", "prune", "--apply")
    assert box.rows("select count(*) from sessions where project = 'empty'") == [(0,)]


# ─── Saving, searching, context ─────────────────────────────────────────────

@test
def save_report(box: Box):
    first = box.json("save", "Cache eviction policy", "LRU by default", "--type", "decision", "--project", "p", "--json")
    assert first["id"] == 1 and first["sync_id"].startswith("obs-") and first["state"] == "active" and first["review_after"], first
    assert first["truncation"] == {"truncated": False, "original_bytes": 14, "limit_bytes": 50000}, first
    assert not first["judgment_required"] and "candidates" not in first, first
    # A command lists what a save may contradict; MCP records each as a pending relation.
    second = box.json("save", "Eviction policy of the cache", "LFU instead", "--type", "decision", "--project", "p", "--json")
    assert [c["id"] for c in second["candidates"]] == [1] and not second["judgment_required"], second
    assert box.rows("select count(*) from memory_relations") == [(0,)]
    answer = json.loads(box.text("mem_save", {"title": "Cache policy: eviction", "content": "FIFO", "type": "decision", "project": "p"}))
    assert answer["id"] == 3 and answer["judgment_required"] and "CONFLICT REVIEW PENDING" in answer["result"], answer
    ids = {c["id"]: c["judgment_id"] for c in answer["candidates"]}
    assert set(ids) == {1, 2} and all(j.startswith("rel-") for j in ids.values()), answer
    assert box.rows("select count(*) from memory_relations where judgment_status = 'pending'") == [(2,)]
    # One shared word is not a subject, and another project's memory is not a candidate.
    assert "candidates" not in box.json("save", "Cache warming", "at start", "--project", "p", "--json")
    assert "candidates" not in box.json("save", "Cache eviction policy", "elsewhere", "--project", "q", "--json")
    # The verdict shows in the next search, from both ends.
    box.text("mem_judge", {"judgment_id": ids[1], "relation": "supersedes"})
    out = box.run("search", "eviction policy", "--project", "p")
    assert "supersedes: #1 (Cache eviction policy)" in out and "superseded_by: #3 (Cache policy: eviction)" in out, out
    assert "conflict: contested by #2 (pending)" in out and "conflict: contested by #3 (pending)" in out, out
    # What is over the limit is cut on a whole character, and said.
    done = box.raw("save", "Long", "ñ" * 15000 + "x", "--project", "p")
    assert "WARNING" not in done.stderr, done.stderr
    big = json.loads(box.text("mem_save", {"title": "Long two", "content": "x" + "ñ" * 30000, "project": "p"}))
    assert big["truncation"] == {"truncated": True, "original_bytes": 60001, "limit_bytes": 50000} and "truncated from 60001" in big["result"], big
    content = box.rows("select content from observations where title = 'Long two'")[0][0]
    assert content == "x" + "ñ" * 24999 + "... [truncated]", (len(content), content[-20:])


@test
def replay_fingerprint(box: Box):
    # A replay is the same request, whoever owns the session by then.
    box.run("session", "start", "s1", "--project", "p")
    save = {"title": "T", "content": "C", "session_id": "s1", "operation_id": "op-1", "project": "p"}
    first = json.loads(box.text("mem_save", save))
    again = json.loads(box.text("mem_save", save))
    assert again["replayed"] and again["id"] == first["id"], again
    h = hashlib.sha256()
    for field in ("s1", "manual", "T", "C", "", "p", "project", ""):
        h.update(len(field.encode()).to_bytes(8, "big") + field.encode())
    assert box.rows("select fingerprint from observation_save_operations") == [("v1:" + h.hexdigest(),)]


@test
def search_forms(box: Box):
    box.run("save", "Editor", "prefers dark mode", "--project", "p", "--scope", "personal")
    box.run("save", "Theme", "dark mode of the site " + "y" * 400, "--project", "q", "--type", "decision")
    with box.db() as conn:
        conn.execute("update observations set review_after = '2020-01-01 00:00:00' where title = 'Theme'")
    # A personal memory is found from any project; naming one narrows it again.
    where = box.cwd / "q"
    where.mkdir()
    assert "Editor" in box.run("search", "dark mode", "--scope", "personal", cwd=where)
    assert "Editor" not in box.run("search", "dark mode", cwd=where)
    assert "Editor" not in box.run("search", "dark mode", "--scope", "personal", "--project", "q", cwd=where)
    assert box.run("search", "dark mode", "--compact", cwd=where).strip() == "#2 (decision) Theme [needs review]"
    assert "| needs review" in box.run("search", "dark mode", cwd=where)
    full, = box.json("search", "dark mode", "--json", cwd=where)
    assert full["state"] == "needs_review" and full["truncated"] and len(full["content"]) > 400 > len(full["preview"]), full
    short, = box.json("search", "dark mode", "--json", "--compact", cwd=where)
    assert "content" not in short and short["pinned"] is False, short
    results = json.loads(box.text("mem_search", {"query": "dark mode", "scope": "personal", "response_format": "compact"}, cwd=where))
    assert [r["title"] for r in results] == ["Editor"], results
    assert box.mcp(("mem_search", {"query": "x", "response_format": "long"}))[0]["isError"]


@test
def short_words_rank(box: Box):
    # The best match is the oldest, so an order by date would put it last.
    box.run("save", "Group commit", "commit en grupo con un solo fsync; el commit en grupo ahorra fsync", "--project", "p")
    box.run("save", "Commit queue", "la cola usa prioridad para cada commit " + "abc " * 60, "--project", "p")
    box.run("save", "Unrelated", "un texto en otra parte de la casa", "--project", "p")
    titles = lambda *args: [line.split(") ", 1)[1] for line in box.run("search", *args, "--project", "p", "--compact").splitlines() if line.strip()]
    assert titles("commit en grupo", "--match", "any") == ["Group commit", "Commit queue"], titles("commit en grupo", "--match", "any")
    # Every word must match, the short ones too: "en" is in the first only.
    assert titles("commit en") == ["Group commit"], titles("commit en")
    # With nothing but short words there is no index to rank by: newest first.
    assert titles("en un") == ["Unrelated", "Group commit"], titles("en un")


@test
def context_limits(box: Box):
    import datetime
    for i in range(30):
        box_title = f"Note {i:02}"
        if i == 0:
            box.run("save", box_title, "ñandú " * 80, "--project", "p", "--type", "decision")
    with box.db() as conn:
        now = datetime.datetime.now(datetime.timezone.utc)
        old = now.year - 2
        conn.executemany("insert into observations(sync_id, session_id, type, title, content, project, created_at, pinned) values (?, 'manual-save-p', ?, ?, ?, 'p', ?, ?)",
                         [(f"obs-{i}", "bugfix" if i % 2 else "decision", f"Note {i:02}", "ñandú " * 80, now.strftime("%Y-%m-%d %H:%M:%S"), i >= 25) for i in range(1, 30)]
                         + [(f"obs-old-{i}", "decision", f"Old {i}", "x", f"{old}-03-0{i + 1}T10:00:00Z", 0) for i in range(4)])
    out = box.run("context", "p")
    assert out.count("- [") == 25 and "ñandú" in out and "[truncated]" not in out, out[:400]
    assert box.run("context", "p", "--pinned", "2", "--observations", "3").count("- [") == 5
    assert "### Recent Sessions" not in box.run("context", "p", "--sessions", "0")
    compact = box.run("context", "p", "--compact")
    assert "ñandú" not in compact and "- [bugfix] **Note 11**\n" in compact, compact[:400]
    cut = box.run("context", "p", "--max-bytes", "1000")
    assert len(cut.encode()) <= 1000 and cut.endswith("[truncated]\n"), cut[-60:]
    history = box.run("context", "p", "--older-history")
    assert "### Older History" in history and f"- {old}: 4 observations" in history, history[-700:]
    this_week = [line for line in history.splitlines() if line.startswith("- ") and " observations" in line and "–" in line]
    assert len(this_week) == 1 and this_week[0].endswith(": 5 observations") and history.count("Sample #") == 3, history[-700:]
    # Over MCP the whole answer has a budget, statistics included.
    text = box.text("mem_context", {"project": "p", "max_bytes": 2000})
    assert len(text.encode()) <= 2000 and "Memory stats:" in text and "[truncated]" in text, text[-300:]
    assert len(box.text("mem_context", {"project": "p"}).encode()) <= 16384


@test
def versions(box: Box):
    for i in range(1, 54):
        if i == 1:
            box.run("save", "Plan 1", "text 1", "--project", "p", "--topic", "plan")
    box.mcp(*[("mem_save", {"title": f"Plan {i}", "content": f"text {i}", "project": "p", "topic_key": "plan"}) for i in range(2, 54)])
    out = box.run("get", "1", "--history")
    assert "52 earlier version(s)" in out and "v52, until" in out and "\nv3, until" in out and "\nv2, until" not in out, out[-300:]
    assert "--cursor 3" in out, out[-200:]
    older = box.json("get", "1", "--history", "--cursor", "3", "--json")
    assert [v["title"] for v in older["versions"]["history"]] == ["Plan 1", "Plan 2"] and older["observation"]["title"] == "Plan 53", older
    answer = json.loads(box.text("mem_get_observation", {"id": 1, "include_history": True}))
    assert answer["version_count"] == 52 and answer["history_cursor"] == 3 and answer["history_truncated"] and answer["state"] == "active", answer.keys()
    assert "history" not in json.loads(box.text("mem_get_observation", {"id": 1}))


@test
def consolidation_fingerprint(box: Box):
    def go_string(text: str) -> str:
        out = json.dumps(text, ensure_ascii=False)
        for c in "<>&\u2028\u2029":
            out = out.replace(c, f"\\u{ord(c):04x}")
        return out
    box.run("save", 'First <a> & "b"', "tab\there \\ back\nñ \u2028 \x01", "--project", "p", "--type", "decision", "--topic", "one")
    box.run("save", "Second", "plain", "--project", "p", "--org", "acme")
    ask = {"ids_to_delete": [2, 1], "new_title": "Both", "new_content": "merged > split", "expected_project": "p"}
    preview = json.loads(box.text("mem_consolidate", ask))["plan"]
    with box.db() as conn:
        conn.row_factory = sqlite3.Row
        rows = conn.execute("select * from observations order by id").fetchall()
    sources = []
    for r in rows:
        fields = []
        for name in ("id", "sync_id", "session_id", "type", "title", "content", "tool_name", "project", "scope", "org", "topic_key",
                     "revision_count", "duplicate_count", "last_seen_at", "review_after", "superseded_by_sync_id", "created_at", "updated_at"):
            if r[name] is not None:
                fields.append(f'"{name}":' + (str(r[name]) if isinstance(r[name], int) else go_string(r[name])))
        sources.append("{" + ",".join(fields) + ',"pinned":false}')
    s = preview["survivor"]
    survivor = ",".join(f'"{go}":{go_string(s[key])}' for go, key in (("SessionID", "session_id"), ("Title", "title"), ("Content", "content"),
                        ("Type", "type"), ("Scope", "scope"), ("Project", "project"), ("TopicKey", "topic_key")))
    payload = '{"Version":"consolidate:v2","Sources":[' + ",".join(sources) + '],"Survivor":{' + survivor + "}}"
    assert preview["fingerprint"] == hashlib.sha256(payload.encode()).hexdigest(), payload
    # Any change of a source since the preview refuses the confirmation, its type or its review date included.
    for change in ("type = 'bugfix'", "review_after = '2030-01-01'", "pinned = 1", "duplicate_count = 9"):
        fresh = json.loads(box.text("mem_consolidate", ask))["plan"]["fingerprint"]
        with box.db() as conn:
            conn.execute(f"update observations set {change} where id = 2")
        refused = box.mcp(("mem_consolidate", ask | {"confirm": True, "fingerprint": fresh}))[0]
        assert refused["isError"] and "fingerprint_mismatch" in refused["content"][0]["text"], (change, refused)
    fresh = json.loads(box.text("mem_consolidate", ask))["plan"]["fingerprint"]
    done = json.loads(box.text("mem_consolidate", ask | {"confirm": True, "fingerprint": fresh}))
    assert done["status"] == "consolidated", done
    # A source that says it was made of another one of the batch is refused.
    with box.db() as conn:
        listed, = conn.execute("select sync_id from observations where id = 3").fetchone()
    box.run("save", "Tampered", f"## consolidated_from\n- {listed}\n", "--project", "p")
    refused = box.mcp(("mem_consolidate", ask | {"ids_to_delete": [3, 4]}))[0]
    assert "provenance cycle" in refused["content"][0]["text"], refused


@test
def passive_capture(box: Box):
    work = box.cwd / "app"
    (work / ".engram").mkdir(parents=True)
    (work / ".engram" / "config.json").write_text('{"project_name": "app", "org": "acme"}')
    box.run("session", "start", "s1", cwd=work)
    text = ("# Key Learnings\n- a heading of one hash is not a section of them\n"
            "## Aprendizajes Clave:\n1. **La** caché `lru` pierde * entradas cuando el tamaño cambia así ñoñamente\n2) too short\n"
            "- a bullet does not count next to numbered items here\n### Next\n1. outside of the section, so it is not taken\n"
            "## Learnings\n\nnothing listed here\n")
    result = json.loads(box.text("mem_capture_passive", {"session_id": "s1", "content": text, "source": "session-end"}, cwd=work))
    assert result == {"extracted": 1, "saved": 1, "duplicates": 0}, result
    learned = "La caché lru pierde * entradas cuando el tamaño cambia así ñoñamente"
    title = learned.encode()[:60].decode("utf-8", "ignore") + "..."
    assert box.rows("select type, title, content, tool_name, org from observations") == [("passive", title, learned, "session-end", "acme")]
    assert json.loads(box.text("mem_capture_passive", {"session_id": "s1", "content": text}, cwd=work))["duplicates"] == 1


@test
def times_and_prompts(box: Box):
    import re
    box.run("save", "One", "a", "--project", "p", "--topic", "t")
    box.run("save", "One", "b", "--project", "p", "--topic", "t")
    updated, = box.rows("select updated_at from observations")[0]
    assert re.fullmatch(r"\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d{9}", updated), updated
    with box.db() as conn:
        conn.execute("update observations set updated_at = '2026-01-02 03:04:05.123456789', created_at = '2026-01-02T03:04:05.5Z'")
    out = box.run("get", "1", env={"ENGRAM_TIMEZONE": "UTC"})
    assert "created: 2026-01-02 03:04:05 | updated: 2026-01-02 03:04:05 |" in out, out
    box.mcp(("mem_save_prompt", {"content": "p" * 60000, "project": "p"}))
    stored, = box.rows("select content from user_prompts")[0]
    assert len(stored) == 50000 + len("... [truncated]") and stored.endswith("... [truncated]"), len(stored)


@test
def mcp_errors(box: Box):
    out = box.run("mcp", stdin='{"jsonrpc":"2.0","id":7,"method":"nope"}\nnot json\n')
    unknown, broken = (json.loads(line) for line in out.splitlines())
    assert unknown["id"] == 7 and unknown["error"]["code"] == -32601 and "nope" in unknown["error"]["message"], unknown
    assert broken["id"] is None and broken["error"]["code"] == -32700, broken


# ─── Doctor ─────────────────────────────────────────────────────────────────

@test
def doctor(box: Box):
    repo = git_dir(box.cwd / "right-name")
    plain = box.cwd / "kept"
    plain.mkdir()
    box.run("save", "Fine", "all well", "--project", "p")
    healthy = box.json("doctor", "--json")
    assert healthy["status"] == "ok" and healthy["summary"]["total"] == 7 and healthy["database"].endswith("engram.db"), healthy
    with box.db() as conn:
        conn.execute("pragma foreign_keys = off")
        conn.executemany("insert into sessions(id, project, ownership_mode, directory) values (?, ?, ?, ?)", [
            ("moved", "wrong", "shared", str(repo)), ("manual-save-kept", "kept", "project_owned", str(plain)),
            ("manual-save-nobody", "wrong", "project_owned", ""), ("manual-save-P", "wrong", "project_owned", ""),
            ("adrift", "", None, ""), (" ", "wrong", "shared", "")])
        conn.executemany("insert into observations(sync_id, session_id, type, title, content, project, created_at) values (?, ?, 'manual', ?, 'c', ?, '2024-05-06 07:08:09')", [
            ("obs-1", "moved", "M", "wrong"), ("obs-2", "gone", "G1", "wrong"), ("obs-3", "gone", "G2", "wrong"),
            ("obs-4", "shared-gone", "S1", "wrong"), ("obs-5", "shared-gone", "S2", "p"), ("obs-6", " ", "B", "wrong")])
        conn.executemany("insert into memory_relations(sync_id, source_id, target_id) values (?, ?, ?)", [
            ("rel-dead", "obs-x", "obs-y"), ("rel-half", "obs-1", "obs-y"), ("rel-live", "obs-1", "obs-2")])
    done = box.raw("doctor", "--json")
    report = json.loads(done.stdout)
    assert done.returncode == 1 and report["status"] == "blocked", report["status"]
    found = {c["check_id"]: [f["evidence"] for f in c.get("findings", [])] for c in report["checks"]}
    assert [e["session_id"] for e in found["session_project_directory_mismatch"]] == ["moved"], found
    assert found["session_project_directory_mismatch"][0]["directory_project"] == "right-name", found
    assert [e["session_id"] for e in found["manual_session_name_project_mismatch"]] == ["manual-save-P"], found
    assert found["invalid_session_identity"][0]["observation_count"] == 1, found
    assert [(e["session_id"], e["project"], e["observation_count"]) for e in found["orphaned_observation_session"]] == [
        ("gone", "wrong", 2), ("shared-gone", "p", 1), ("shared-gone", "wrong", 1)], found
    assert found["orphaned_pending_relations"][0]["sample"] == ["rel-dead"] and found["orphaned_pending_relations"][0]["one_endpoint_missing"] == 1, found
    assert [e["session_id"] for e in found["unowned_session_project"]] == ["adrift"], found
    assert found["sqlite_lock_contention"] == [], found
    text = box.raw("doctor", "--project", "p", "--check", "orphaned_observation_session").stdout
    assert "1 finding(s)" in text and "shared-gone" in text and "Checks:   1" in text, text
    assert "invalid diagnostic check" in box.fails("doctor", "--check", "nothing")
    assert json.loads(box.text("mem_doctor", {"check": "sqlite_lock_contention"}))["status"] == "ok"


@test
def doctor_repair(box: Box):
    repo = git_dir(box.cwd / "right-name")
    other = git_dir(box.cwd / "aliased-repo")
    box.run("save", "Fine", "all well", "--project", "p")
    with box.db() as conn:
        conn.execute("pragma foreign_keys = off")
        conn.executemany("insert into sessions(id, project, ownership_mode, directory) values (?, ?, ?, ?)", [
            ("moved", "wrong", "shared", str(repo)), ("vetoed", "wrong", "shared", str(other)), ("manual-save-P", "wrong", "project_owned", ""),
            ("manual-save-nobody", "wrong", "project_owned", ""), ("\t", "wrong", "shared", "")])
        conn.executemany("insert into observations(sync_id, session_id, type, title, content, project, created_at) values (?, ?, 'manual', ?, 'c', ?, '2024-05-06 07:08:09')", [
            ("obs-1", "moved", "M", "wrong"), ("obs-2", "gone", "G1", "wrong"), ("obs-3", "moved", "Other", "p"),
            ("obs-4", "shared-gone", "S1", "wrong"), ("obs-5", "shared-gone", "S2", "p"), ("obs-6", "\t", "B", "wrong")])
        conn.execute("insert into project_aliases(kind, alias_key, project) values ('cwd', ?, 'elsewhere')", (str(other),))
        conn.execute("insert into memory_relations(sync_id, source_id, target_id) values ('rel-dead', 'obs-x', 'obs-y'), ('rel-half', 'obs-1', 'obs-y')")
    def repair(check, *args, code=0):
        done = box.raw("doctor", "repair", "--check", check, *args)
        assert done.returncode == code, done
        return json.loads(done.stdout)
    everything = lambda: box.rows("select id, project from sessions order by id") + box.rows("select sync_id, session_id, project from observations order by id")
    before = everything()
    for mode, status in (("--plan", "planned"), ("--dry-run", "dry_run")):
        plan = repair("session_project_directory_mismatch", "--project", "wrong", mode)
        assert plan["status"] == status and "backup_path" not in plan, plan
        move, = plan["actions"]
        assert (move["session_id"], move["to"], move["observations"]) == ("moved", "right-name", 1), plan
        assert [s["reason_code"] for s in plan["skipped"]] == ["project_alias_contradicts_reclassification"], plan
    assert everything() == before and not (box.data / "backups").exists(), "a plan writes nothing"
    applied = repair("session_project_directory_mismatch", "--project", "wrong", "--apply")
    assert applied["status"] == "applied", applied
    assert box.rows("select project from sessions where id = 'moved'") == [("right-name",)]
    assert box.rows("select title, project from observations where session_id = 'moved' order by id") == [("M", "right-name"), ("Other", "p")]
    with sqlite3.connect(applied["backup_path"]) as backup:
        assert backup.execute("select project from sessions where id = 'moved'").fetchone() == ("wrong",), "the backup is of before"
    backup.close()
    assert repair("session_project_directory_mismatch", "--project", "wrong", "--apply")["status"] == "noop"

    named = repair("manual_session_name_project_mismatch", "--project", "wrong", "--apply")
    assert [a["to"] for a in named["actions"]] == ["p"] and [s["reason_code"] for s in named["skipped"]] == ["manual_name_unknown_project"], named
    assert box.rows("select project, ownership_mode from sessions where id = 'manual-save-P'") == [("p", "project_owned")]

    placed = repair("orphaned_observation_session", "--project", "wrong", "--apply")
    assert [a["session_id"] for a in placed["actions"]] == ["gone"] and [s["session_id"] for s in placed["skipped"]] == ["shared-gone"], placed
    assert box.rows("select started_at, ended_at from sessions where id = 'gone'") == [("2024-05-06 07:08:09",) * 2]

    assert repair("invalid_session_identity", "--project", "wrong", "--dry-run", code=1)["status"] == "blocked"
    assert repair("invalid_session_identity", "--project", "wrong", "--dry-run", "--replacement-id", "gone", code=1)["skipped"][0]["reason_code"] == "identity_repair_blocked"
    renamed = repair("invalid_session_identity", "--project", "wrong", "--apply", "--replacement-id", "found-again", "--source-id=\t")
    assert renamed["status"] == "applied", renamed
    assert box.rows("select session_id from observations where sync_id = 'obs-6'") == [("found-again",)]

    assert repair("orphaned_pending_relations", "--apply")["actions"][0]["relations"] == 1
    assert box.rows("select sync_id, judgment_status from memory_relations order by id") == [("rel-dead", "orphaned"), ("rel-half", "pending")]
    box.fails("doctor", "repair", "--check", "sqlite_lock_contention", "--project", "p", "--plan")
    box.fails("doctor", "repair", "--check", "orphaned_pending_relations")
    box.fails("doctor", "repair", "--check", "orphaned_pending_relations", "--plan", "--apply")


# ─── Conflicts ──────────────────────────────────────────────────────────────

def fill(box: Box, rows: list[tuple]) -> None:
    """Observations of project p, (title, content, scope, created_at), straight into the store."""
    box.run("save", "Seed", "nothing alike", "--project", "p")
    with box.db() as conn:
        conn.executemany("insert into observations(sync_id, session_id, type, title, content, project, scope, created_at) values (?, 'manual-save-p', 'decision', ?, ?, 'p', ?, ?)",
                         [(f"obs-{i:04}", *row) for i, row in enumerate(rows, 2)])


@test
def conflict_scan(box: Box):
    now = "2026-05-05 00:00:00"
    fill(box, [(f"alpha{i // 2:03} storage", "x", "project", "2020-01-01 00:00:00" if i < 100 else now) for i in range(130)]
         + [("omega engine rewrite", "a", "project", now), ("omega engine", "b", "personal", now)])
    # Pages: each looks at up to 100 and says where the next one starts.
    first = box.json("conflicts", "scan", "--project", "p", "--json")
    assert first["inspected"] == 100 and first["next_cursor"] == 100 and first["dry_run"] and first["inserted"] == 0, {k: v for k, v in first.items() if k != "results"}
    second = box.json("conflicts", "scan", "--project", "p", "--cursor", "100", "--json")
    assert second["inspected"] == 33 and "next_cursor" not in second, second
    assert box.rows("select count(*) from memory_relations") == [(0,)]
    recent = box.json("conflicts", "scan", "--project", "p", "--since", "2026-01-01", "--json")
    assert recent["inspected"] == 33, recent
    # The pair that shares both words comes first, whatever shares only one.
    box.run("conflicts", "scan", "--project", "p", "--limit", "3", "--max-insert", "1", "--apply")
    source, target = box.rows("select source_id, target_id from memory_relations")[0]
    assert (source, target) == ("obs-0002", "obs-0003"), (source, target)
    capped = box.json("conflicts", "scan", "--project", "p", "--limit", "3", "--max-insert", "2", "--apply", "--json")
    assert capped["capped"] and capped["inserted"] == 2 and capped["already_related"] == 1 and "next_cursor" not in capped, capped
    assert "WARNING: --max-insert 2 was reached" in box.run("conflicts", "scan", "--project", "p", "--max-insert", "2", "--apply")
    # Another scope is another subject, and a judged pair is done with.
    omega = box.json("conflicts", "scan", "--project", "p", "--cursor", "131", "--json")
    assert omega["inspected"] == 2 and omega["candidates_found"] == 0, omega
    assert "--limit must be between" in box.fails("conflicts", "scan", "--project", "p", "--limit", "101")
    box.fails("conflicts", "scan", "--project", "p", "--dry-run", "--apply")
    box.run("save", "alpha000 storage", "in q", "--project", "q")
    everywhere = box.json("conflicts", "scan", "--all", "--cursor", "133", "--json")
    assert everywhere["inspected"] == 1 and everywhere["candidates_found"] == 0, everywhere


@test
def conflict_reports(box: Box):
    fill(box, [("One", "x", "project", "2020-01-01 00:00:00"), ("Two", "x", "project", "2020-01-01 00:00:00"), ("Three", "x", "project", "2020-01-01 00:00:00")])
    box.run("save", "Foreign", "y", "--project", "q")
    foreign, = box.rows("select sync_id from observations where title = 'Foreign'")[0]
    with box.db() as conn:
        conn.executemany("insert into memory_relations(sync_id, source_id, target_id, created_at) values (?, ?, ?, ?)", [
            ("rel-a", "obs-0002", "obs-0003", "2026-01-01 00:00:00"), ("rel-b", "obs-0002", "obs-0004", "2026-02-01T00:00:00Z"), ("rel-c", "obs-0002", foreign, "2026-03-01 00:00:00")])
    # A pending pair of two projects can never be judged: listed no more than one judged not to be a conflict.
    assert [r["sync_id"] for r in box.json("conflicts", "list", "--project", "p", "--json")] == ["rel-b", "rel-a"]
    assert [r["sync_id"] for r in box.json("conflicts", "list", "--all", "--since", "2026-01-15T00:00:00Z", "--json")] == ["rel-b"]
    box.run("conflicts", "judge", "1", "not_conflict", "--confidence", "0")
    assert [r["sync_id"] for r in box.json("conflicts", "list", "--project", "p", "--json")] == ["rel-b"]
    out = box.run("conflicts", "list", "--project", "p", "--limit", "1")
    assert "Conflicts (project: p): 1, showing 1" in out and "obs-0002 — One" in out, out
    out = box.run("conflicts", "show", "1")
    assert "not_conflict [judged]" in out and "source: #2 One" in out and "confidence: 0" in out, out
    assert box.json("conflicts", "show", "rel-b", "--json")["id"] == 2
    assert "relation not found" in box.fails("conflicts", "show", "99")
    out = box.run("conflicts", "stats", "--all")
    assert "pending              2" in out and "not_conflict         1" in out, out
    # A backup knows a relation by its sync id, and tells a confidence of 0 from none.
    box.run("export", "b.json", "--all")
    relations = {r["sync_id"]: r for r in json.loads((box.cwd / "b.json").read_text(encoding="utf-8"))["relations"]}
    assert relations["rel-a"]["confidence"] == 0 and "confidence" not in relations["rel-b"] and "id" not in relations["rel-a"], relations
    with box.db() as conn:
        conn.execute("update memory_relations set superseded_by_relation_id = 1 where sync_id = 'rel-b'")
    box.run("export", "b.json", "--all")
    fresh = Box.__new__(Box)
    fresh.base, fresh.cwd, fresh.data = box.base, box.cwd, box.base / "fresh"
    fresh.data.mkdir()
    fresh.run("import", "b.json")
    assert fresh.rows("""select r.sync_id, r.confidence, s.sync_id from memory_relations r left join memory_relations s
        on s.id = r.superseded_by_relation_id order by r.sync_id""") == [("rel-a", 0.0, None), ("rel-b", None, "rel-a"), ("rel-c", None, None)]


@test
def import_newer(box: Box):
    # Newer is about the instant, not about how it is written.
    box.run("save", "T", "stored", "--project", "p")
    with box.db() as conn:
        conn.execute("update observations set updated_at = '2026-01-01 10:00:00.500000000'")
    box.run("export", "b.json", "--all")
    data = json.loads((box.cwd / "b.json").read_text(encoding="utf-8"))
    for when, updated in (("2026-01-01T10:00:00.4Z", 0), ("2026-01-01T11:00:00+02:00", 0), ("2026-01-01T10:00:00.6Z", 1), ("2026-01-01T09:00:00-02:00", 1)):
        data["observations"][0] |= {"updated_at": when, "content": when}
        (box.cwd / "c.json").write_text(json.dumps(data), encoding="utf-8")
        result = box.json("import", "c.json", "--json")
        assert result["observations_updated"] == updated, (when, result)
    assert box.rows("select content from observations") == [("2026-01-01T09:00:00-02:00",)]


FAKE_AGENT = """
import json, sys, time
prompt = sys.stdin.buffer.read().decode("utf-8")
if "SLOW" in prompt:
    time.sleep(30)
if "BROKEN" in prompt:
    sys.stderr.write("quota exceeded"); sys.exit(3)
time.sleep(0.5)
relation = "not_conflict" if "UNRELATED" in prompt else "conflicts_with"
print(json.dumps({"type": "result", "result": json.dumps({"Relation": relation, "Confidence": 0.8, "Reasoning": f"{len(prompt)} characters"}),
                  "duration_ms": 5, "modelUsage": {"fake-model": {}}}))
"""


def fake_agent(box: Box) -> dict:
    folder = box.base / "bin"
    folder.mkdir()
    (folder / "agent.py").write_text(FAKE_AGENT)
    if os.name == "nt":
        (folder / "claude.cmd").write_text(f'@"{sys.executable}" "{folder / "agent.py"}"\n')
    else:
        (folder / "claude").write_text(f'#!/bin/sh\nexec "{sys.executable}" "{folder / "agent.py"}"\n')
        (folder / "claude").chmod(0o755)
    return {"PATH": str(folder) + os.pathsep + os.environ["PATH"], "ENGRAM_AGENT_CLI": "claude"}


@test
def semantic_scan(box: Box):
    env = fake_agent(box)
    now = "2026-01-01 00:00:00"
    big = "ñ" * 24000  # two of these are more than a pipe holds
    fill(box, [(f"pair{i} topic{i}", big if i == 0 else text, "project", now) for i, text in enumerate(["", "plain", "UNRELATED", "BROKEN", "SLOW"]) for _ in range(2)])
    scan = ("conflicts", "scan", "--project", "p", "--semantic", "--json", "--timeout-per-call", "4", "--concurrency", "5")
    # Without a yes no call is made.
    assert "Aborted" in box.fails(*scan, env=env, stdin="n\n") and "ENGRAM_AGENT_CLI is not set" in box.fails(*scan, "--yes")
    start = time.perf_counter()
    dry = box.json(*scan, "--yes", env=env)
    took = time.perf_counter() - start
    assert (dry["judged"], dry["skipped"], dry["errors"]) == (2, 1, 2), dry
    assert took < 15, f"{took:.1f} s: the calls run side by side and the slow one is cut"
    errors = sorted(v["error"] for v in dry["results"] if v.get("error"))
    assert errors[0].startswith("agent CLI gave no answer in 4s") and errors[1] == "quota exceeded", errors
    assert max(int(v["reasoning"].split()[0]) for v in dry["results"] if v["reasoning"]) > 48000, "the whole prompt arrives"
    assert box.rows("select count(*) from memory_relations") == [(0,)], "a dry run writes nothing"
    applied = box.json(*scan, "--yes", "--apply", "--max-semantic", "3", env=env)
    assert applied["capped"] and applied["judged"] == 3 and all(v["applied"] for v in applied["results"]), applied
    assert box.rows("select relation, judgment_status, marked_by_model from memory_relations order by relation") == [
        ("conflicts_with", "judged", "fake-model")] * 2 + [("not_conflict", "judged", "fake-model")]


# ─── Git sync ───────────────────────────────────────────────────────────────

def another(box: Box, name: str) -> Box:
    """Another person's store and copy of the repository."""
    other = Box.__new__(Box)
    other.base, other.data, other.cwd = box.base, box.base / f"{name}-data", box.base / f"{name}-work"
    other.data.mkdir()
    other.cwd.mkdir()
    return other


def pull(source: Box, target: Box) -> None:
    shutil.copytree(source.cwd / ".engram", target.cwd / ".engram", dirs_exist_ok=True)


def chunk(box: Box, index: int = -1) -> dict:
    import gzip
    manifest = json.loads((box.cwd / ".engram" / "manifest.json").read_text())
    return json.loads(gzip.decompress((box.cwd / ".engram" / "chunks" / f"{manifest['chunks'][index]['id']}.jsonl.gz").read_bytes()))


@test
def sync_incremental(box: Box):
    a, b = box, another(box, "b")
    a.run("save", "First", "one " * 2000, "--project", "p", "--type", "decision")
    a.run("save", "Second", "two", "--project", "p")
    a.run("save", "Mine", "a personal thing", "--project", "p", "--scope", "personal")
    a.run("save", "Elsewhere", "of q", "--project", "q")
    a.mcp(("mem_save_prompt", {"content": "what I typed", "project": "p"}))
    done = a.json("sync", "--project", "p", "--json")
    assert (done["observations"], done["prompts"], done["sessions"]) == (2, 0, 1), done
    out = chunk(a)
    assert [o["title"] for o in out["observations"]] == ["First", "Second"], "neither personal memories nor another project's"
    files = list((a.cwd / ".engram" / "chunks").iterdir())
    assert len(files) == 1 and files[0].stat().st_size < 1500, "the chunk is compressed"
    assert files[0].name.split(".")[0] == hashlib.sha256(__import__("gzip").decompress(files[0].read_bytes())).hexdigest()[:8]
    # Nothing new, nothing written; then only what is new.
    assert a.json("sync", "--project", "p", "--json")["empty"] and "Nothing new to sync" in a.run("sync", "--project", "p")
    a.run("save", "Third", "three", "--project", "p")
    assert a.json("sync", "--project", "p", "--json")["observations"] == 1
    assert [o["title"] for o in chunk(a)["observations"]] == ["Third"] and chunk(a)["sessions"] == [], chunk(a)
    assert a.json("sync", "--project", "p", "--include-prompts", "--json")["prompts"] == 1

    pull(a, b)
    assert b.json("sync", "--status", "--json")["pending_import"] == 3
    got = b.json("sync", "--import", "--json")
    assert (got["chunks_imported"], got["observations"], got["prompts"], got["sessions"]) == (3, 3, 1, 1), got
    assert "No new chunks" in b.run("sync", "--import")
    # What came from a chunk is not news for the next one.
    assert b.json("sync", "--project", "p", "--json")["empty"]

    # The newer version of a memory wins, whoever imports it; a pin is each one's own.
    b.text("mem_pin", {"id": 2})
    b.text("mem_update", {"id": 1, "expected_project": "p", "content": "one, corrected by b"})
    b.run("sync", "--project", "p")
    a.text("mem_update", {"id": 2, "expected_project": "p", "content": "two, corrected by a"})
    a.run("sync", "--project", "p")
    merge_manifests(a, b)
    a.run("sync", "--import")
    b.run("sync", "--import")
    for who in (a, b):
        assert who.rows("select content from observations where title in ('First', 'Second') order by title") == [("one, corrected by b",), ("two, corrected by a",)]
    assert b.rows("select pinned from observations where title = 'Second'") == [(1,)] and a.rows("select max(pinned) from observations") == [(0,)]


def merge_manifests(a: Box, b: Box) -> None:
    """What git does when two people have each added a chunk."""
    entries: dict[str, dict] = {}
    for who in (a, b):
        for entry in json.loads((who.cwd / ".engram" / "manifest.json").read_text())["chunks"]:
            entries.setdefault(entry["id"], entry)
    for source, target in ((a, b), (b, a)):
        for file in (source.cwd / ".engram" / "chunks").iterdir():
            shutil.copy(file, target.cwd / ".engram" / "chunks" / file.name)
    merged = json.dumps({"version": 2, "chunks": sorted(entries.values(), key=lambda e: e["created_at"])})
    for who in (a, b):
        (who.cwd / ".engram" / "manifest.json").write_text(merged)


@test
def sync_mutations(box: Box):
    a, b = box, another(box, "b")
    for title in ("Keep", "Soft", "Hard", "Edited"):
        a.run("save", title, f"text of {title}", "--project", "p", "--type", "decision")
    a.run("session", "start", "s1", "--project", "p")
    a.run("conflicts", "compare", "1", "4", "supersedes", "0")
    a.mcp(("mem_save_prompt", {"content": "to delete", "project": "p"}))
    first = a.json("sync", "--project", "p", "--include-prompts", "--json")
    assert (first["relations"], first["deletions"]) == (1, 0), first
    pull(a, b)
    assert b.json("sync", "--import", "--json")["relations"] == 1
    assert b.rows("select relation, confidence from memory_relations") == [("supersedes", 0.0)]

    # Deletions, a verdict changed, a session ended and a review date taken away reach the other store.
    a.run("delete", "2")
    a.run("delete", "3", "--hard")
    a.run("delete", "4", "--hard")
    a.run("delete", "prompt", "1")
    a.run("session", "end", "s1", "all done")
    a.run("save", "Never shared", "x", "--project", "p")
    a.run("delete", "5", "--hard")
    with a.db() as conn:
        conn.execute("update observations set type = 'manual' where id = 1")
    a.text("mem_review", {"action": "mark_reviewed", "observation_id": 1})
    b.text("mem_update", {"id": 4, "expected_project": "p", "content": "still useful to b"})
    with b.db() as conn:
        conn.execute("update observations set updated_at = '2099-01-01 00:00:00' where id = 4")
    second = a.json("sync", "--project", "p", "--json")
    assert second["deletions"] == 3 and second["sessions"] == 1, second
    mutations = {(m["entity"], m["op"]) for m in chunk(a)["mutations"]}
    assert mutations == {("observation", "delete"), ("prompt", "delete"), ("observation", "upsert")}, mutations
    assert len(chunk(a)["review_clears"]) == 1 and "Never shared" not in json.dumps(chunk(a)), chunk(a)
    pull(a, b)
    got = b.json("sync", "--import", "--json")
    assert got["deletions"] == 3, got
    assert b.rows("select title, deleted_at is not null, review_after is null from observations order by id") == [("Keep", 0, 1), ("Soft", 1, 0), ("Edited", 0, 0)]
    assert b.rows("select count(*) from user_prompts") == [(0,)] and b.rows("select ended_at is not null, summary from sessions where id = 's1'") == [(1, "all done")]
    # Nothing of it comes back as news, except the one b kept, which returns to a.
    assert a.json("sync", "--project", "p", "--json")["empty"]
    assert b.json("sync", "--project", "p", "--json")["observations"] == 1
    pull(b, a)
    a.run("sync", "--import")
    assert a.rows("select content from observations where title = 'Edited'") == [("still useful to b",)]


@test
def sync_engram_chunk(box: Box):
    # A chunk as engram's Go writes it: null arrays, payloads as strings, some encoded twice, no ownership (v1).
    import gzip
    row = {"id": 9, "sync_id": "obs-e1", "session_id": "gone-session", "type": "decision", "title": "From engram", "content": "ñandú", "project": "p",
           "scope": "project", "revision_count": 2, "duplicate_count": 1, "created_at": "2026-01-02 03:04:05", "updated_at": "2026-01-02 03:04:05.000000001"}
    relation = {"sync_id": "rel-1", "source_id": "obs-e1", "target_id": "obs-e2", "relation": "related", "judgment_status": "judged", "project": "p",
                "created_at": "2026-01-02 03:04:05", "updated_at": "2026-01-02 03:04:05"}
    def mutation(entity, key, op, payload, twice=False):
        text = json.dumps(payload)
        return {"seq": 0, "target_key": "", "entity": entity, "entity_key": key, "op": op, "payload": json.dumps(text) if twice else text, "source": "", "project": "p",
                "occurred_at": "2026-01-02 03:04:05", "disposition": ""}
    chunks = [
        {"sessions": None, "observations": [row], "prompts": None, "mutations": [mutation("relation", "rel-1", "upsert", relation), mutation("relation", "rel-2", "upsert", relation | {"sync_id": "rel-2", "target_id": "obs-nowhere"})]},
        {"sessions": [{"id": "s2", "project": "p", "directory": "/x", "started_at": "2026-01-02 03:04:05"}], "observations": None, "prompts": None,
         "mutations": [mutation("observation", "obs-e2", "upsert", row | {"sync_id": "obs-e2", "title": "By mutation", "session_id": "s2"}, twice=True), mutation("somewhere-else", "x", "upsert", {})]},
    ]
    folder = box.cwd / ".engram" / "chunks"
    folder.mkdir(parents=True)
    entries = []
    for i, body in enumerate(chunks):
        raw = json.dumps(body).encode()
        name = hashlib.sha256(raw).hexdigest()[:8]
        (folder / f"{name}.jsonl.gz").write_bytes(gzip.compress(raw))
        entries.append({"id": name, "created_by": "go", "created_at": f"2026-01-0{i + 1}T00:00:00Z", "sessions": 0, "memories": 1, "prompts": 0})
    lost = {**entries[0], "id": "deadbeef"}
    manifest = box.cwd / ".engram" / "manifest.json"
    manifest.write_text(json.dumps({"version": 1, "chunks": entries + [lost]}))
    got = box.json("sync", "--import", "--json")
    assert got == {"chunks_imported": 2, "chunks_missing": 1, "sessions": 1, "observations": 2, "prompts": 0, "relations": 1, "deletions": 0, "relations_skipped": 1}, got
    assert box.rows("select title, content, review_after from observations order by id") == [
        ("From engram", "ñandú", "2026-07-02 03:04:05"), ("By mutation", "ñandú", "2026-07-02 03:04:05")]
    assert box.rows("select id, project, ownership_mode, directory from sessions order by id") == [("gone-session", "p", "shared", "(recovered-missing-session)"), ("s2", "p", "shared", "/x")]
    assert box.rows("pragma foreign_key_check") == []
    assert box.json("sync", "--status", "--json")["pending_import"] == 1
    # Exporting on top of it raises the manifest to the version that has ownership.
    box.run("save", "Local", "new", "--project", "p")
    assert box.json("sync", "--project", "p", "--json")["observations"] == 1 and json.loads(manifest.read_text())["version"] == 2
    # A chunk that cannot be read stops the import before anything of it is written, and an id is not a path.
    (folder / "deadbeef.jsonl.gz").write_bytes(b"not gzip")
    assert "chunk deadbeef" in box.fails("sync", "--import")
    manifest.write_text(json.dumps({"version": 2, "chunks": [{**lost, "id": "../../secret"}]}))
    assert "invalid chunk id" in box.fails("sync", "--import")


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
