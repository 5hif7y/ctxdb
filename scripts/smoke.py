#!/usr/bin/env python3
"""Auxiliary smoke test for the Odin ctxdb port.

This script is deliberately outside the Odin binary: it drives the CLI and the
stdio MCP surface as a black box, then inspects the resulting SQLite database
with Python's stdlib. No scripting is embedded in ctxdb.

Usage:
    python3 scripts/smoke.py [--binary ./ctxdb] [--keep]
"""

from __future__ import annotations

import argparse
import json
import os
import shutil
import signal
import sqlite3
import socket
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def run(binary: Path, data_dir: Path, *args: str, check: bool = True, extra_env: dict | None = None) -> str:
    env = dict(os.environ)
    env["ENGRAM_DATA_DIR"] = str(data_dir)
    if extra_env:
        env.update(extra_env)
    proc = subprocess.run(
        [str(binary), *args],
        cwd=ROOT,
        env=env,
        text=True, encoding="utf-8",
        capture_output=True,
        timeout=30,
    )
    if check and proc.returncode != 0:
        raise AssertionError(
            f"command failed ({proc.returncode}): {args}\n"
            f"stdout:\n{proc.stdout}\nstderr:\n{proc.stderr}"
        )
    return proc.stdout


def mcp(binary: Path, data_dir: Path, requests: list[dict]) -> list[dict]:
    env = dict(os.environ)
    env["ENGRAM_DATA_DIR"] = str(data_dir)
    payload = "".join(json.dumps(r) + "\n" for r in requests)
    proc = subprocess.run(
        [str(binary), "mcp"],
        cwd=ROOT,
        env=env,
        input=payload,
        text=True, encoding="utf-8",
        capture_output=True,
        timeout=30,
    )
    if proc.returncode != 0:
        raise AssertionError(f"mcp failed: {proc.stderr}")
    responses = [json.loads(line) for line in proc.stdout.splitlines() if line.strip()]
    assert len(responses) == len(requests), (len(responses), len(requests), proc.stdout)
    return responses


def tool_text(response: dict) -> str:
    return response["result"]["content"][0]["text"]


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--binary", default=str(ROOT / "ctxdb"))
    parser.add_argument("--keep", action="store_true")
    args = parser.parse_args()
    binary = Path(args.binary).resolve()
    if not binary.exists():
        raise SystemExit(f"binary not found: {binary} (run `make build`)")

    data_dir = Path(tempfile.mkdtemp(prefix="ctxdb-smoke-"))
    try:
        print(f"data dir: {data_dir}")

        # CLI save + topic upsert.
        out = run(binary, data_dir, "save", "Auth middleware", "**What**: JWT auth", "--type", "architecture", "--topic", "architecture/auth")
        assert "Memory saved: #1" in out, out
        out = run(binary, data_dir, "save", "Auth middleware", "**What**: JWT auth v2", "--type", "architecture", "--topic", "architecture/auth")
        assert "Memory saved: #1" in out, out

        # Exact dedupe without topic_key.
        run(binary, data_dir, "save", "Dedupe test", "same body", "--type", "discovery")
        run(binary, data_dir, "save", "Dedupe test", "same body", "--type", "discovery")

        out = run(binary, data_dir, "search", "auth")
        assert "Auth middleware" in out and "Found" in out, out

        out = run(binary, data_dir, "context")
        assert "## Memory from Previous Sessions" in out, out
        assert "Recent Observations" in out, out

        out = run(binary, data_dir, "stats")
        assert "Observations:" in out and "ctxdb" in out, out

        # Topic upsert revision and dedupe metadata.
        with sqlite3.connect(data_dir / "engram.db") as db:
            row = db.execute(
                "select revision_count from observations where topic_key='architecture/auth' and deleted_at is null"
            ).fetchone()
            assert row and row[0] == 2, row
            row = db.execute(
                "select duplicate_count from observations where title='Dedupe test' and deleted_at is null"
            ).fetchone()
            assert row and row[0] == 2, row

            tables = {
                r[0]
                for r in db.execute("select name from sqlite_master where type in ('table','view')")
            }
            for required in ("sessions", "observations", "observations_fts", "user_prompts", "prompts_fts"):
                assert required in tables, (required, sorted(tables))
            columns = {r[1] for r in db.execute("pragma table_info(observations)")}
            for required in ("review_after", "topic_key", "normalized_hash", "pinned", "deleted_at"):
                assert required in columns, (required, sorted(columns))

        # MCP surface.
        responses = mcp(
            binary,
            data_dir,
            [
                {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}},
                {"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}},
                {
                    "jsonrpc": "2.0",
                    "id": 3,
                    "method": "tools/call",
                    "params": {"name": "mem_search", "arguments": {"query": "auth"}},
                },
                {
                    "jsonrpc": "2.0",
                    "id": 4,
                    "method": "tools/call",
                    "params": {"name": "mem_get_observation", "arguments": {"id": 1}},
                },
            ],
        )
        assert responses[0]["result"]["serverInfo"]["name"] == "ctxdb"
        tool_names = {t["name"] for t in responses[1]["result"]["tools"]}
        assert {"mem_save", "mem_search", "mem_context", "mem_session_start"} <= tool_names
        assert "Auth middleware" in tool_text(responses[2])
        assert "JWT auth" in tool_text(responses[3])

        # mem_save captures the prompt mem_save_prompt last recorded for its session and project, once; a
        # capture_prompt that is not a boolean is refused before any write (engram CapturePromptForSave).
        def call(n, name, arguments):
            return {"jsonrpc": "2.0", "id": n, "method": "tools/call", "params": {"name": name, "arguments": arguments}}
        captured = mcp(binary, data_dir, [
            call(1, "mem_session_start", {"id": "capture-session", "project": "ctxdb"}),
            call(2, "mem_save_prompt", {"session_id": "capture-session", "content": "why does the cache miss?", "project": "ctxdb"}),
            call(3, "mem_save", {"session_id": "capture-session", "title": "Cache miss", "content": "keys differ by case", "project": "ctxdb"}),
            call(4, "mem_save", {"session_id": "capture-session", "title": "Cache miss 2", "content": "and by locale", "project": "ctxdb"}),
            call(5, "mem_save", {"session_id": "capture-session", "title": "Bad", "content": "x", "capture_prompt": "yes", "project": "ctxdb"}),
        ])
        assert "capture_prompt must be a boolean" in tool_text(captured[4]), captured[4]
        with sqlite3.connect(data_dir / "engram.db") as db:
            kept = db.execute("select count(*) from user_prompts where session_id = 'capture-session' and content = 'why does the cache miss?'").fetchone()[0]
            bad = db.execute("select count(*) from observations where title = 'Bad'").fetchone()[0]
        assert kept == 1, kept
        assert bad == 0, bad

        # engram's contracts: mem_session_summary takes content and leaves the session open; mem_save_prompt
        # needs no session_id and takes an absolute directory; mem_timeline takes observation_id and checks the
        # focus against the resolved project, and answers in engram's text form.
        with sqlite3.connect(data_dir / "engram.db") as db:
            focus_id = db.execute("select id from observations where title = 'Cache miss 2'").fetchone()[0]
        contracts = mcp(binary, data_dir, [
            call(1, "mem_session_summary", {"session_id": "capture-session", "content": "## Goal\nfind the cache miss", "project": "ctxdb"}),
            call(2, "mem_session_summary", {"session_id": "capture-session", "content": "   ", "project": "ctxdb"}),
            call(3, "mem_save_prompt", {"content": "and the locale?", "project": "ctxdb"}),
            call(4, "mem_save_prompt", {"content": "x", "directory": "relative/dir", "project": "ctxdb"}),
            call(5, "mem_timeline", {"observation_id": focus_id, "project": "ctxdb"}),
            call(6, "mem_timeline", {"observation_id": focus_id, "project": "other"}),
            call(7, "mem_timeline", {"id": focus_id}),
        ])
        assert 'Session summary saved for project "ctxdb"' in tool_text(contracts[0]), contracts[0]
        assert "content is required for mem_session_summary" in tool_text(contracts[1]), contracts[1]
        assert tool_text(contracts[2]).startswith('Prompt saved: "and the locale?"'), contracts[2]
        assert "must be an absolute directory" in tool_text(contracts[3]), contracts[3]
        timeline = tool_text(contracts[4])
        assert f">>> #{focus_id} [manual] Cache miss 2 <<<" in timeline and "Session: ctxdb" in timeline, timeline
        assert "not found in resolved project" in tool_text(contracts[5]), contracts[5]
        assert "observation_id is required" in tool_text(contracts[6]), contracts[6]
        with sqlite3.connect(data_dir / "engram.db") as db:
            open_session = db.execute("select ended_at from sessions where id = 'capture-session'").fetchone()[0]
            summary_title = db.execute("select title from observations where type = 'session_summary' and session_id = 'capture-session'").fetchone()[0]
            prompt_session = db.execute("select session_id from user_prompts where content = 'and the locale?'").fetchone()[0]
        assert open_session is None, open_session
        assert summary_title == "Session summary: ctxdb", summary_title
        assert prompt_session, prompt_session

        # mem_update and mem_delete require the caller to assert the owner, checked with the write (engram).
        with sqlite3.connect(data_dir / "engram.db") as db:
            cache_id = db.execute("select id from observations where title = 'Cache miss'").fetchone()[0]
        owned = mcp(binary, data_dir, [
            call(1, "mem_update", {"id": cache_id, "title": "Cache miss (case)"}),
            call(2, "mem_update", {"id": cache_id, "expected_project": "other", "title": "Cache miss (case)"}),
            call(3, "mem_update", {"id": cache_id, "expected_project": "ctxdb"}),
            call(4, "mem_update", {"id": cache_id, "expected_project": "ctxdb", "title": "Cache miss (case)"}),
            call(5, "mem_delete", {"id": cache_id, "expected_project": "other"}),
            call(6, "mem_delete", {"id": cache_id, "expected_project": "ctxdb"}),
        ])
        assert "expected_project must be a valid non-empty project name" in tool_text(owned[0]), owned[0]
        assert "Failed to update memory: expected_project does not match observation owner" in tool_text(owned[1]), owned[1]
        assert "provide at least one field to update" in tool_text(owned[2]), owned[2]
        assert "Cache miss (case)" in tool_text(owned[3]), owned[3]
        assert "Failed to delete memory: expected_project does not match observation owner" in tool_text(owned[4]), owned[4]
        assert tool_text(owned[5]) == "Memory #%d soft-deleted" % cache_id, owned[5]

        # The CLI shows stored UTC timestamps in ENGRAM_TIMEZONE, as engram's timeutil.FormatLocal does.
        with sqlite3.connect(data_dir / "engram.db") as db:
            first_id, stored = db.execute("select id, created_at from observations where deleted_at is null order by id limit 1").fetchone()
        import datetime as _dt
        tokyo = (_dt.datetime.strptime(stored, "%Y-%m-%d %H:%M:%S") + _dt.timedelta(hours=9)).strftime("%Y-%m-%d %H:%M:%S")
        shown = run(binary, data_dir, "get", str(first_id), extra_env={"ENGRAM_TIMEZONE": "Asia/Tokyo"})
        assert "created: " + tokyo in shown, (tokyo, shown)

        # engram's later local fixes: explicit merges admit only separator variants and existing sources; FTS
        # queries are bounded; match_mode is the argument's name; the WAL is capped; judgments drop private blocks.
        with sqlite3.connect(data_dir / "engram.db") as db:
            db.execute("insert into observations (sync_id, session_id, type, title, content, project, scope, normalized_hash) values ('obs-merge-1', 'capture-session', 'manual', 'Variant', 'x', 'my app', 'project', 'h1')")
            db.commit()
        merged = mcp(binary, data_dir, [
            call(1, "mem_merge_projects", {"from": "my app", "to": "my-app"}),
            call(2, "mem_merge_projects", {"from": "ctxdb", "to": "other-app"}),
            call(3, "mem_merge_projects", {"from": "no-such", "to": "nosuch"}),
            call(4, "mem_merge_projects", {"from": "my-app", "to": "inbox"}),
            call(5, "mem_search", {"query": "x" * 65537, "project": "ctxdb"}),
            call(6, "mem_search", {"query": " ".join(["ab"] * 769), "project": "ctxdb"}),
            call(7, "mem_search", {"query": "Cache miss", "project": "ctxdb", "match_mode": "bogus"}),
        ])
        assert json.loads(tool_text(merged[0]))["observations_updated"] == 1, merged[0]
        assert "must normalize to canonical project \"other-app\" or differ only by ASCII spaces, '-' and '_' separators" in tool_text(merged[1]), merged[1]
        assert 'source project "no-such" does not exist' in tool_text(merged[2]), merged[2]
        assert "reserved inbox project cannot be a merge destination" in tool_text(merged[3]), merged[3]
        assert "fts query too large: got 65537 bytes; maximum is 65536 bytes" in tool_text(merged[4]), merged[4]
        assert "fts query too large: got 769 terms; maximum is 768 terms for short-term search" in tool_text(merged[5]), merged[5]
        assert "invalid match_mode" in tool_text(merged[6]), merged[6]
        with sqlite3.connect(data_dir / "engram.db") as db:
            assert db.execute("select count(*) from observations where project = 'my-app'").fetchone()[0] == 1

        # Soft delete hides from search, hard delete removes the row.
        run(binary, data_dir, "delete", "2")
        out = run(binary, data_dir, "search", "Dedupe test")
        assert "No memories found" in out, out
        run(binary, data_dir, "delete", "2", "--hard")
        with sqlite3.connect(data_dir / "engram.db") as db:
            assert db.execute("select count(*) from observations where id=2").fetchone()[0] == 0

        # ── Sessions, passive capture, finalization ─────────────────────────
        run(binary, data_dir, "session", "start", "passive-sess", "--project", "ctxdb")
        responses = mcp(
            binary,
            data_dir,
            [
                {
                    "jsonrpc": "2.0",
                    "id": 1,
                    "method": "tools/call",
                    "params": {
                        "name": "mem_capture_passive",
                        "arguments": {
                            "session_id": "passive-sess",
                            "content": "## Key Learnings\n1. WAL mode improves concurrent database access for readers and writers.\n",
                        },
                    },
                },
                {
                    "jsonrpc": "2.0",
                    "id": 2,
                    "method": "tools/call",
                    "params": {
                        "name": "mem_session_finalize",
                        "arguments": {
                            "session_id": "passive-sess",
                            "project": "ctxdb",
                            "summary": "Goal: passive test\n## Key Learnings\n1. Finalization is atomic with its summary observation.\n",
                        },
                    },
                },
            ],
        )
        assert '"saved":1' in tool_text(responses[0]).replace(" ", ""), tool_text(responses[0])
        assert "summary_id" in tool_text(responses[1]), tool_text(responses[1])
        with sqlite3.connect(data_dir / "engram.db") as db:
            assert db.execute(
                "select count(*) from observations where session_id='passive-sess' and type='passive'"
            ).fetchone()[0] == 1
            assert db.execute(
                "select ended_at is not null from sessions where id='passive-sess'"
            ).fetchone()[0] == 1
            assert db.execute(
                "select count(*) from session_finalizations where session_id='passive-sess'"
            ).fetchone()[0] == 1

        # ── Consolidation ──────────────────────────────────────────────────
        run(binary, data_dir, "save", "Merge A", "alpha content", "--type", "discovery")
        run(binary, data_dir, "save", "Merge B", "beta content", "--type", "discovery")
        with sqlite3.connect(data_dir / "engram.db") as db:
            merge_ids = [r[0] for r in db.execute(
                "select id from observations where title in ('Merge A','Merge B') and deleted_at is null order by id"
            )]
        assert len(merge_ids) == 2
        merge_args = {"ids_to_delete": merge_ids, "new_title": "Merged", "new_content": "alpha and beta",
                      "expected_project": "ctxdb"}
        def consolidate(n, arguments):
            return {"jsonrpc": "2.0", "id": n, "method": "tools/call",
                    "params": {"name": "mem_consolidate", "arguments": arguments}}
        refused = mcp(binary, data_dir, [
            consolidate(1, {"ids": merge_ids}),
            consolidate(2, {**merge_args, "expected_project": "other"}),
            consolidate(3, {**merge_args, "confirm": True}),
            consolidate(4, {**merge_args, "confirm": True, "fingerprint": "stale"}),
            consolidate(5, {**merge_args, "ids_to_delete": [merge_ids[0], 1.5]}),
        ])
        codes = [json.loads(tool_text(r))["error"]["code"] for r in refused]
        assert codes == ["invalid_arguments", "project_mismatch", "invalid_arguments", "fingerprint_mismatch",
                         "invalid_arguments"], codes
        assert json.loads(tool_text(refused[3]))["plan"]["fingerprint"]
        preview = mcp(binary, data_dir, [consolidate(1, merge_args)])
        plan = json.loads(tool_text(preview[0]))
        assert plan["status"] == "preview" and plan["plan"]["source_ids"] and plan["plan"]["fingerprint"], plan
        assert plan["plan"]["survivor"]["title"] == "Merged", plan
        applied = mcp(binary, data_dir, [consolidate(2, {**merge_args, "confirm": True,
                                                       "fingerprint": plan["plan"]["fingerprint"]})])
        done = json.loads(tool_text(applied[0]))
        assert done["status"] == "consolidated" and sorted(done["soft_deleted_ids"]) == sorted(merge_ids), done
        assert done["survivor"]["title"] == "Merged", done
        with sqlite3.connect(data_dir / "engram.db") as db:
            assert db.execute(
                "select count(*) from observations where id in (?,?) and deleted_at is null",
                merge_ids,
            ).fetchone()[0] == 0

        # engram migrateFTS: a trigger of an older shape, or an FTS table with another tokenizer, is rebuilt with
        # its triggers when the store opens, and search keeps finding what it found.
        with sqlite3.connect(data_dir / "engram.db") as db:
            db.executescript("""
                DROP TRIGGER obs_fts_update;
                CREATE TRIGGER obs_fts_update BEFORE UPDATE ON observations BEGIN SELECT 1; END;
                DROP TABLE prompts_fts;
                CREATE VIRTUAL TABLE prompts_fts USING fts5(content, project, content='user_prompts', content_rowid='id');
            """)
        assert "Merged" in run(binary, data_dir, "search", "alpha and beta")
        with sqlite3.connect(data_dir / "engram.db") as db:
            trigger = db.execute("select sql from sqlite_master where name = 'obs_fts_update'").fetchone()[0]
            prompts_ddl = db.execute("select sql from sqlite_master where name = 'prompts_fts'").fetchone()[0]
        assert "DELETE FROM observations_fts" in trigger, trigger
        assert "trigram" in prompts_ddl, prompts_ddl

        # ── Relations / conflicts ──────────────────────────────────────────
        run(binary, data_dir, "conflicts", "scan", "--project", "ctxdb", "--apply", "--limit", "20")
        with sqlite3.connect(data_dir / "engram.db") as db:
            live = [r[0] for r in db.execute(
                "select id from observations where deleted_at is null order by id limit 2"
            )]
        assert len(live) == 2
        compare = run(binary, data_dir, "conflicts", "compare", str(live[0]), str(live[1]),
                      "related", "0.8", "--reason", "smoke comparison")
        rel_id = json.loads(compare)["sync_id"]
        assert rel_id
        shown = json.loads(run(binary, data_dir, "conflicts", "show", rel_id, "--json"))
        assert shown["judgment_status"] == "judged", shown
        assert json.loads(run(binary, data_dir, "conflicts", "stats", "--project", "ctxdb", "--json"))["by_relation"]

        # ── Semantic conflict scan via an external agent CLI ───────────────
        run(binary, data_dir, "save", "Semantic A", "JWT tokens are stateless", "--type", "decision")
        run(binary, data_dir, "save", "Semantic B", "JWT tokens need rotation", "--type", "decision")
        fakebin = Path(tempfile.mkdtemp(prefix="ctxdb-fakebin-"))
        try:
            fake_claude = fakebin / "claude"
            fake_claude.write_text(
                "#!/bin/sh\n"
                "cat >/dev/null\n"
                "printf '%s\\n' '{\"type\":\"result\",\"result\":\"{\\\"Relation\\\":\\\"related\\\",\\\"Confidence\\\":0.9,\\\"Reasoning\\\":\\\"smoke semantic\\\"}\",\"duration_ms\":5,\"modelUsage\":{\"fake-model\":{}}}'\n"
            )
            fake_claude.chmod(0o755)
            if os.name == "nt":
                # Windows runs no sh script: the same answer from a batch file, found by PATHEXT.
                answer = fake_claude.read_text().splitlines()[2].split(" ", 2)[2].strip("'")
                (fakebin / "claude.cmd").write_text("@echo off" + chr(10) + "more >nul" + chr(10) + "echo " + answer + chr(10))
            semantic = run(
                binary, data_dir, "conflicts", "scan", "--semantic", "--project", "ctxdb",
                "--apply", "--limit", "20", "--max-semantic", "5", "--yes", "--json",
                extra_env={
                    "ENGRAM_AGENT_CLI": "claude",
                    "PATH": str(fakebin) + os.pathsep + os.environ.get("PATH", ""),
                },
            )
            parsed = json.loads(semantic)
            assert parsed["judged"] >= 1, parsed
            assert any(item["relation"] == "related" for item in parsed["results"]), parsed
        finally:
            shutil.rmtree(fakebin, ignore_errors=True)

        # ── Export / import ────────────────────────────────────────────────
        export_path = data_dir / "export.json"
        run(binary, data_dir, "export", str(export_path), "--all")
        assert export_path.exists()
        imported_dir = Path(tempfile.mkdtemp(prefix="ctxdb-import-"))
        try:
            run(binary, imported_dir, "import", str(export_path))
            out = run(binary, imported_dir, "stats")
            assert "Observations:" in out
            with sqlite3.connect(imported_dir / "engram.db") as db:
                assert db.execute("select count(*) from observations").fetchone()[0] > 0
                assert db.execute("select count(*) from memory_relations").fetchone()[0] > 0
        finally:
            shutil.rmtree(imported_dir, ignore_errors=True)

        # ── Local git-style sync chunks ───────────────────────────────────
        sync_dir = Path(tempfile.mkdtemp(prefix="ctxdb-sync-"))
        sync_target = Path(tempfile.mkdtemp(prefix="ctxdb-sync-target-"))
        try:
            out = run(binary, data_dir, "sync", "--dir", str(sync_dir), "--all", "--json")
            exported = json.loads(out)
            assert exported["chunk_id"], exported
            assert list(sync_dir.rglob("*.jsonl.gz"))
            status = json.loads(run(binary, data_dir, "sync", "--status", "--json", "--dir", str(sync_dir)))
            assert status["manifest_chunks"] >= 1
            run(binary, sync_target, "sync", "--import", "--dir", str(sync_dir))
            with sqlite3.connect(sync_target / "engram.db") as db:
                assert db.execute("select count(*) from observations").fetchone()[0] > 0
        finally:
            shutil.rmtree(sync_dir, ignore_errors=True)
            shutil.rmtree(sync_target, ignore_errors=True)

        # ── Obsidian export ────────────────────────────────────────────────
        vault = Path(tempfile.mkdtemp(prefix="ctxdb-vault-"))
        try:
            run(binary, data_dir, "obsidian-export", "--vault", str(vault), "--all")
            assert len(list(vault.rglob("*.md"))) > 0
        finally:
            shutil.rmtree(vault, ignore_errors=True)

        # ── org (engram 820c7ba): a grouping axis orthogonal to scope ───────
        org_dir = Path(tempfile.mkdtemp(prefix="ctxdb-org-"))
        try:
            def ctx(*args, cwd=ROOT):
                env = dict(os.environ)
                env["ENGRAM_DATA_DIR"] = str(org_dir)
                return subprocess.run([str(binary), *args], cwd=cwd, env=env, text=True, encoding="utf-8", capture_output=True, timeout=30)
            assert ctx("save", "Org note", "same body", "--project", "orgtest", "--org", " acme ").returncode == 0
            assert ctx("save", "Org note", "same body", "--project", "orgtest", "--org", "beta").returncode == 0
            assert ctx("save", "Org note", "same body", "--project", "orgtest", "--org", "acme").returncode == 0
            with sqlite3.connect(org_dir / "engram.db") as db:
                rows = db.execute("select org, duplicate_count from observations where title = 'Org note' order by org").fetchall()
            assert rows == [("acme", 2), ("beta", 1)], rows  # dedupe is per org; the org is trimmed
            missing = ctx("save", "x", "y", "--project", "orgtest", "--org")
            assert missing.returncode != 0 and "error: --org requires a value" in missing.stderr, missing.stderr
            found = ctx("search", "same body", "--project", "orgtest", "--org", "acme")
            assert "Found 1 memories" in found.stdout and " | org: acme" in found.stdout, found.stdout
            listed = ctx("projects", "list", "--org", "acme")
            assert "Projects (1) — org: acme" in listed.stdout, listed.stdout
            assert "No projects found." in ctx("projects", "list", "--org", "nobody").stdout
            # The config's org, when --org is not given, however the project resolves.
            repo = Path(tempfile.mkdtemp(prefix="ctxdb-orgrepo-"))
            try:
                (repo / ".git").mkdir()
                (repo / ".engram").mkdir()
                (repo / ".engram" / "config.json").write_text('{"project_name": "cfgproj", "org": "  cfgorg "}')
                assert ctx("save", "Config org", "from the config", cwd=repo).returncode == 0
                assert ctx("save", "Override org", "flag wins", "--org", "flagorg", cwd=repo).returncode == 0
            finally:
                shutil.rmtree(repo, ignore_errors=True)
            with sqlite3.connect(org_dir / "engram.db") as db:
                assert db.execute("select org from observations where title = 'Config org'").fetchone()[0] == "cfgorg"
                assert db.execute("select org from observations where title = 'Override org'").fetchone()[0] == "flagorg"
            # MCP: search and project list filter by org; search entries carry it.
            env_backup = data_dir
            org_mcp = mcp(binary, org_dir, [
                call(1, "mem_search", {"query": "same body", "project": "orgtest", "org": "beta"}),
                call(2, "mem_list_projects", {"org": "cfgorg"}),
            ])
            hits = json.loads(tool_text(org_mcp[0]))
            assert len(hits) == 1 and hits[0]["org"] == "beta", hits
            names = [p["name"] for p in json.loads(tool_text(org_mcp[1]))]
            assert names == ["cfgproj"], names
            # A backup carries org; one that omits it keeps the stored org, one that carries it wins.
            backup = org_dir / "backup.json"
            ctx("export", str(backup), "--all")
            data = json.loads(backup.read_text())
            acme = next(o for o in data["observations"] if o.get("org") == "acme")
            acme.pop("org")
            acme["updated_at"] = "2999-01-01 00:00:00"
            beta = next(o for o in data["observations"] if o.get("org") == "beta")
            beta["org"] = "gamma"
            beta["updated_at"] = "2999-01-01 00:00:00"
            backup.write_text(json.dumps(data))
            assert ctx("import", str(backup)).returncode == 0
            with sqlite3.connect(org_dir / "engram.db") as db:
                orgs = sorted(r[0] for r in db.execute("select org from observations where title = 'Org note'"))
            assert orgs == ["acme", "gamma"], orgs

            # Obsidian: --org exports only its notes; a later run with another org retires the first's.
            org_vault = Path(tempfile.mkdtemp(prefix="ctxdb-orgvault-"))
            try:
                assert ctx("obsidian-export", "--vault", str(org_vault), "--project", "orgtest", "--org", "acme").returncode == 0
                notes = sorted(n.name for n in org_vault.rglob("*.md") if "_sessions" not in str(n) and "_topics" not in str(n))
                assert len(notes) == 1, notes
                first = notes[0]
                assert ctx("obsidian-export", "--vault", str(org_vault), "--project", "orgtest", "--org", "gamma").returncode == 0
                notes = sorted(n.name for n in org_vault.rglob("*.md") if "_sessions" not in str(n) and "_topics" not in str(n))
                assert len(notes) == 1 and notes[0] != first, (first, notes)
            finally:
                shutil.rmtree(org_vault, ignore_errors=True)
        finally:
            shutil.rmtree(org_dir, ignore_errors=True)

        # ── Obsidian pending retirements (engram exporter): a renamed note's old path is retired; one that cannot
        # be removed yet stays pending in the state file, and goes once it can.
        retire_vault = Path(tempfile.mkdtemp(prefix="ctxdb-retire-"))
        try:
            run(binary, data_dir, "obsidian-export", "--vault", str(retire_vault), "--all")
            state_path = retire_vault / "engram" / ".engram-sync-state.json"
            state = json.loads(state_path.read_text())
            obs_key, old_rel = next(iter(state["files"].items()))
            assert "pending_retirements" not in state, state.keys()
            with sqlite3.connect(data_dir / "engram.db") as db:
                db.execute("update observations set title = 'Renamed for retirement', updated_at = '2999-01-01 00:00:00' where id = ?", (int(obs_key),))
                db.commit()
            old_file = retire_vault / "engram" / old_rel
            old_file.unlink()
            old_file.mkdir()
            (old_file / "blocker.txt").write_text("not a note")
            # A note that could not be removed is reported, and the exit code says so, as engram's does.
            run(binary, data_dir, "obsidian-export", "--vault", str(retire_vault), "--all", check=False)
            state = json.loads(state_path.read_text())
            assert state["pending_retirements"][obs_key] == [old_rel], state.get("pending_retirements")
            assert state["files"][obs_key] != old_rel
            shutil.rmtree(old_file)
            run(binary, data_dir, "obsidian-export", "--vault", str(retire_vault), "--all")
            state = json.loads(state_path.read_text())
            assert not state.get("pending_retirements"), state.get("pending_retirements")
        finally:
            shutil.rmtree(retire_vault, ignore_errors=True)

        # ── Agent setup: print-only snippets + portable skill ───────────────
        out = run(binary, data_dir, "setup")
        assert "generic" in out and "claude-code" in out and "print-only" in out, out
        out = run(binary, data_dir, "setup", "generic")
        assert '"mcpServers"' in out and "mem_*" in out and "ctxdb setup --install-skill" in out, out
        out = run(binary, data_dir, "setup", "claude-code")
        assert "claude mcp add" in out and "--scope user ctxdb" in out, out
        out = run(binary, data_dir, "setup", "opencode")
        assert '"mcp"' in out and '"type": "local"' in out, out
        out = run(binary, data_dir, "setup", "codex")
        assert "[mcp_servers.ctxdb]" in out, out
        out = run(binary, data_dir, "setup", "vscode-copilot")
        assert '"servers"' in out and '"type": "stdio"' in out, out

        skill_parent = Path(tempfile.mkdtemp(prefix="ctxdb-skill-"))
        try:
            out = run(binary, data_dir, "setup", "--install-skill", "--skill-dir", str(skill_parent))
            skill = skill_parent / "ctxdb" / "SKILL.md"
            assert skill.exists(), out
            skill_text = skill.read_text()
            assert "name: ctxdb" in skill_text and "mem_save" in skill_text, skill_text[:200]
            out = run(binary, data_dir, "setup", "--install-skill", "--skill-dir", str(skill_parent))
            assert "already installed" in out, out
            skill.write_text("stale skill\n")
            out = run(binary, data_dir, "setup", "--install-skill", "--skill-dir", str(skill_parent), "--force")
            assert "Skill installed" in out, out
            assert "name: ctxdb" in skill.read_text()
        finally:
            shutil.rmtree(skill_parent, ignore_errors=True)

        home = Path(tempfile.mkdtemp(prefix="ctxdb-home-"))
        try:
            run(binary, data_dir, "setup", "generic", extra_env={"HOME": str(home)})
            assert not (home / ".agents").exists(), "setup --print must not install the skill"
        finally:
            shutil.rmtree(home, ignore_errors=True)

        # Pi setup writes user skill + mcp.json, preserving unrelated config.
        pi_dir = Path(tempfile.mkdtemp(prefix="ctxdb-pi-"))
        try:
            pi_mcp = pi_dir / "mcp.json"
            pi_mcp.write_text(json.dumps({
                "autoEnableCodemode": False,
                "mcpServers": {"other": {"command": "other", "args": []}},
            }))
            out = run(binary, data_dir, "setup", "pi", extra_env={"PI_CODING_AGENT_DIR": str(pi_dir)})
            assert "exposure=direct" in out, out
            config = json.loads(pi_mcp.read_text())
            assert config["autoEnableCodemode"] is False
            assert config["mcpServers"]["other"]["command"] == "other"
            ctxdb_entry = config["mcpServers"]["ctxdb"]
            assert Path(ctxdb_entry["command"]).resolve() == binary, ctxdb_entry
            assert ctxdb_entry["args"] == ["mcp"]
            assert ctxdb_entry["exposure"] == "direct"
            skill = pi_dir / "skills" / "ctxdb" / "SKILL.md"
            assert skill.exists() and "name: ctxdb" in skill.read_text()
            out = run(binary, data_dir, "setup", "pi", extra_env={"PI_CODING_AGENT_DIR": str(pi_dir)})
            assert "already installed" in out, out
        finally:
            shutil.rmtree(pi_dir, ignore_errors=True)

        pi_print_dir = Path(tempfile.mkdtemp(prefix="ctxdb-pi-print-"))
        try:
            out = run(
                binary, data_dir, "setup", "pi", "--print",
                extra_env={"PI_CODING_AGENT_DIR": str(pi_print_dir)},
            )
            assert "dry run" in out and "exposure" in out, out
            assert not (pi_print_dir / "mcp.json").exists()
            assert not (pi_print_dir / "skills").exists()
        finally:
            shutil.rmtree(pi_print_dir, ignore_errors=True)

        # ── Obsidian watch: immediate cycle + graceful SIGINT ───────────────
        watch_vault = Path(tempfile.mkdtemp(prefix="ctxdb-watch-"))
        env = dict(os.environ)
        env["ENGRAM_DATA_DIR"] = str(data_dir)
        watcher = subprocess.Popen(
            [str(binary), "obsidian-export", "--vault", str(watch_vault), "--all", "--watch"],
            cwd=ROOT, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, encoding="utf-8",
            # Windows: a group of its own, so Ctrl+Break reaches the watcher alone.
            creationflags=subprocess.CREATE_NEW_PROCESS_GROUP if os.name == "nt" else 0,
        )
        try:
            state = watch_vault / "engram" / ".engram-sync-state.json"
            deadline = time.time() + 10
            while time.time() < deadline and not state.exists() and watcher.poll() is None:
                time.sleep(0.05)
            assert state.exists(), "watch did not complete its first export"
            watcher.send_signal(signal.CTRL_BREAK_EVENT if os.name == "nt" else signal.SIGINT)
            out, err = watcher.communicate(timeout=10)
            assert watcher.returncode == 0, (watcher.returncode, out, err)
            assert "stopped after" in err, err
            assert len(list(watch_vault.rglob("*.md"))) > 0
            assert not (watch_vault / "engram" / ".engram-sync-state.json.tmp").exists()
        finally:
            if watcher.poll() is None:
                watcher.kill()
                watcher.wait()
            shutil.rmtree(watch_vault, ignore_errors=True)

        # ── Delete subcommands ─────────────────────────────────────────────
        run(binary, data_dir, "session", "start", "empty-sess", "--project", "ctxdb")
        run(binary, data_dir, "delete", "session", "empty-sess")
        run(binary, data_dir, "prompt", "save", "manual-save-ctxdb", "temporary prompt")
        run(binary, data_dir, "delete", "prompt", "1")
        run(binary, data_dir, "save", "Other project item", "body", "--project", "otherproj")
        run(binary, data_dir, "delete", "project", "otherproj", "--hard")

        # ── HTTP API ───────────────────────────────────────────────────────
        sock = socket.socket()
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
        sock.close()
        env = dict(os.environ)
        env["ENGRAM_DATA_DIR"] = str(data_dir)
        server = subprocess.Popen(
            [str(binary), "serve", str(port)],
            cwd=ROOT,
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True, encoding="utf-8",
        )
        try:
            base = f"http://127.0.0.1:{port}"
            deadline = time.time() + 8
            while time.time() < deadline:
                try:
                    with urllib.request.urlopen(base + "/health", timeout=1) as response:
                        health = json.loads(response.read())
                    break
                except (urllib.error.URLError, ConnectionError):
                    time.sleep(0.1)
            else:
                raise AssertionError("HTTP server did not become ready")
            assert health["status"] == "ok"
            with urllib.request.urlopen(base + "/stats", timeout=2) as response:
                assert "total_observations" in json.loads(response.read())
            request = urllib.request.Request(
                base + "/observations",
                data=json.dumps({
                    "session_id": "manual-save-ctxdb",
                    "type": "discovery",
                    "title": "HTTP save",
                    "content": "saved through the HTTP API",
                }).encode(),
                headers={"Content-Type": "application/json"},
                method="POST",
            )
            with urllib.request.urlopen(request, timeout=2) as response:
                assert json.loads(response.read())["status"] == "saved"
            with urllib.request.urlopen(base + "/search?q=HTTP&all_projects=true", timeout=2) as response:
                assert len(json.loads(response.read())) >= 1
            # org over HTTP (engram 820c7ba, 0efd6ad, a4e8592): /projects?org= and /search?org= filter, trimmed.
            with sqlite3.connect(data_dir / "engram.db") as db:
                db.execute("insert into observations (sync_id, session_id, type, title, content, project, scope, org, normalized_hash) values ('obs-http-org', 'capture-session', 'manual', 'Httporg note', 'zeta body', 'httpproj', 'project', 'httporg', 'h2')")
                db.commit()
            with urllib.request.urlopen(base + "/projects?org=%20httporg%20", timeout=2) as response:
                assert [p["name"] for p in json.loads(response.read())] == ["httpproj"]
            with urllib.request.urlopen(base + "/search?q=Httporg&all_projects=true&org=httporg", timeout=2) as response:
                hits = json.loads(response.read())
                assert len(hits) == 1 and hits[0]["org"] == "httporg", hits
            with urllib.request.urlopen(base + "/search?q=Httporg&all_projects=true&org=other", timeout=2) as response:
                assert json.loads(response.read()) == []
            with urllib.request.urlopen(base + "/project/current", timeout=2) as response:
                assert "org" not in json.loads(response.read())
            with urllib.request.urlopen(base + "/conflicts?project=ctxdb", timeout=2) as response:
                assert isinstance(json.loads(response.read()), list)
        finally:
            server.terminate()
            try:
                server.wait(timeout=3)
            except subprocess.TimeoutExpired:
                server.kill()

        print("smoke: OK")
        return 0
    finally:
        if args.keep:
            print(f"kept: {data_dir}")
        else:
            shutil.rmtree(data_dir, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
