#!/usr/bin/env python3
"""Drive the ctxdb TUI through a terminal of its own: a pty on POSIX, a pseudoconsole on Windows.

Usage:
    python3 scripts/tui_smoke.py [--binary ./ctxdb]
"""
from __future__ import annotations

import argparse
import os
import re
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WIDTH, HEIGHT = 110, 40


class PosixTerminal:
    def __init__(self, command: list[str], env: dict, cwd: Path):
        import fcntl
        import pty
        import struct
        import termios
        self.master, slave = pty.openpty()
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", HEIGHT, WIDTH, 0, 0))
        self.process = subprocess.Popen(command, cwd=cwd, env=env, stdin=slave, stdout=slave, stderr=slave, close_fds=True)
        os.close(slave)

    def read(self) -> bytes:
        try:
            return os.read(self.master, 65536)
        except OSError:
            return b""

    def write(self, data: bytes) -> None:
        os.write(self.master, data)

    def wait(self, timeout: float) -> int | None:
        try:
            return self.process.wait(timeout)
        except subprocess.TimeoutExpired:
            return None

    def close(self) -> None:
        if self.process.poll() is None:
            self.process.kill()
        os.close(self.master)


class WindowsTerminal:
    """CreatePseudoConsole through ctypes: what a terminal emulator gives the program."""

    def __init__(self, command: list[str], env: dict, cwd: Path):
        import ctypes
        from ctypes import wintypes as w
        self.ctypes, self.w = ctypes, w
        k = self.kernel = ctypes.WinDLL("kernel32", use_last_error=True)

        class StartupInfo(ctypes.Structure):
            _fields_ = [("cb", w.DWORD), ("r1", w.LPWSTR), ("desktop", w.LPWSTR), ("title", w.LPWSTR), ("x", w.DWORD), ("y", w.DWORD), ("xs", w.DWORD),
                        ("ys", w.DWORD), ("xc", w.DWORD), ("yc", w.DWORD), ("fill", w.DWORD), ("flags", w.DWORD), ("show", w.WORD), ("cb2", w.WORD),
                        ("r2", ctypes.c_void_p), ("stdin", w.HANDLE), ("stdout", w.HANDLE), ("stderr", w.HANDLE), ("attributes", ctypes.c_void_p)]

        class ProcessInfo(ctypes.Structure):
            _fields_ = [("process", w.HANDLE), ("thread", w.HANDLE), ("pid", w.DWORD), ("tid", w.DWORD)]

        def check(ok):
            if not ok:
                raise ctypes.WinError(ctypes.get_last_error())

        def pipe():
            r, wr = w.HANDLE(), w.HANDLE()
            check(k.CreatePipe(ctypes.byref(r), ctypes.byref(wr), None, 0))
            return r, wr

        k.CreatePseudoConsole.argtypes = [w.DWORD, w.HANDLE, w.HANDLE, w.DWORD, ctypes.POINTER(ctypes.c_void_p)]
        k.CreatePseudoConsole.restype = ctypes.c_long
        k.ClosePseudoConsole.argtypes = [ctypes.c_void_p]
        k.InitializeProcThreadAttributeList.argtypes = [ctypes.c_void_p, w.DWORD, w.DWORD, ctypes.POINTER(ctypes.c_size_t)]
        k.UpdateProcThreadAttribute.argtypes = [ctypes.c_void_p, w.DWORD, ctypes.c_size_t, ctypes.c_void_p, ctypes.c_size_t, ctypes.c_void_p, ctypes.c_void_p]
        child_in, self.input = pipe()
        self.output, child_out = pipe()
        self.console = ctypes.c_void_p()
        if k.CreatePseudoConsole(WIDTH | HEIGHT << 16, child_in, child_out, 0, ctypes.byref(self.console)) != 0:
            raise OSError("CreatePseudoConsole failed")
        k.CloseHandle(child_in)
        k.CloseHandle(child_out)
        size = ctypes.c_size_t()
        k.InitializeProcThreadAttributeList(None, 1, 0, ctypes.byref(size))
        self.attributes = ctypes.create_string_buffer(size.value)
        check(k.InitializeProcThreadAttributeList(self.attributes, 1, 0, ctypes.byref(size)))
        check(k.UpdateProcThreadAttribute(self.attributes, 0, 0x00020016, self.console, ctypes.sizeof(ctypes.c_void_p), None, None))
        # Without handles of its own the child takes the pseudoconsole's, not those this test was started with.
        startup = StartupInfo(cb=ctypes.sizeof(StartupInfo), flags=0x100, attributes=ctypes.addressof(self.attributes))
        self.info = ProcessInfo()
        block = ctypes.create_unicode_buffer("".join(f"{k}={v}\0" for k, v in sorted(env.items(), key=lambda kv: kv[0].upper())) + "\0")
        check(k.CreateProcessW(None, ctypes.create_unicode_buffer(subprocess.list2cmdline(command)), None, None, False,
                               0x00080000 | 0x00000400, block, str(cwd), ctypes.byref(startup), ctypes.byref(self.info)))

    def read(self) -> bytes:
        buffer, count = self.ctypes.create_string_buffer(65536), self.w.DWORD()
        if not self.kernel.ReadFile(self.output, buffer, len(buffer), self.ctypes.byref(count), None):
            return b""
        return buffer.raw[:count.value]

    def write(self, data: bytes) -> None:
        self.kernel.WriteFile(self.input, data, len(data), self.ctypes.byref(self.w.DWORD()), None)

    def wait(self, timeout: float) -> int | None:
        if self.kernel.WaitForSingleObject(self.info.process, int(timeout * 1000)) != 0:
            return None
        code = self.w.DWORD()
        self.kernel.GetExitCodeProcess(self.info.process, self.ctypes.byref(code))
        return code.value

    def close(self) -> None:
        if self.wait(0) is None:
            self.kernel.TerminateProcess(self.info.process, 1)
        self.kernel.ClosePseudoConsole(self.console)


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--binary", default=str(ROOT / ("ctxdb.exe" if os.name == "nt" else "ctxdb")))
    binary = Path(parser.parse_args().binary).resolve()
    data_dir = Path(tempfile.mkdtemp(prefix="ctxdb-tui-"))
    env = {k: v for k, v in os.environ.items() if not k.startswith(("ENGRAM_", "COLUMNS", "LINES"))} | {"ENGRAM_DATA_DIR": str(data_dir), "ENGRAM_PROJECT": "tui"}

    def cli(*args: str) -> None:
        subprocess.run([str(binary), *args], cwd=ROOT, env=env, check=True, capture_output=True)

    cli("save", "TUI observation", "TUI body", "--type", "discovery")
    cli("save", "Ñandú en la pampa", "corre", "--type", "discovery")
    cli("session", "start", "empty-session")

    terminal = (WindowsTerminal if os.name == "nt" else PosixTerminal)([str(binary), "tui"], env, ROOT)
    output = bytearray()

    def pump() -> None:
        while data := terminal.read():
            output.extend(data)

    threading.Thread(target=pump, daemon=True).start()

    def shows(text: str, since: int, timeout: float = 5) -> None:
        """Waits for text on the screen drawn after the given point."""
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            seen = re.sub(rb"\x1b\[[0-9;?]*[A-Za-z]|\x1b\][^\a]*\a", b"", bytes(output[since:])).decode("utf-8", "replace")
            if text in seen:
                return
            time.sleep(0.02)
        raise AssertionError(f"the screen never showed {text!r}; it has:\n{seen[-2500:]}")

    def press(keys: str, expect: str) -> None:
        since = len(output)
        terminal.write(keys.encode())
        shows(expect, since)

    down, escape, enter = "\x1b[B", "\x1b", "\r"
    failure = None
    try:
        shows("Memory dashboard", 0)
        press(enter, "Query:")
        for typed in ("ñan", "dú", "x"):  # beyond ASCII, and a backspace over it
            press(typed, typed[-1])
        press("\x7f\x7fú", "Query: ñandú")
        press(enter, "Ñandú en la pampa")
        press(enter, "corre")
        if os.name != "nt":  # on Windows it would take the clipboard of whoever runs the test
            since = len(output)
            press("c", "Copied #2")
            assert b"\x1b]52;c;Y29ycmU=\a" in output[since:], "OSC 52 with the text"
        press("t", ">>> #2")
        press(escape, "Memory dashboard")  # one press of escape is enough
        press(down, "› Recent observations")
        press(enter, "TUI observation")
        press(escape, "Memory dashboard")
        press("jj", "› Sessions")
        press(enter, "empty-session")
        # The newest activity comes first: find the empty session, refuse once, then delete it.
        rows = re.sub(rb"\x1b\[[0-9;?]*[A-Za-z]", b"", bytes(output)).decode("utf-8", "replace").rsplit("Sessions", 1)[1]
        if rows.index("empty-session") > rows.index("manual-save-tui"):
            press("j", "› empty-session")
        press("d", "Delete session empty-session")
        press("n", "› empty-session")
        press("d", "Delete session empty-session")
        press("y", "Session empty-session deleted")
        press("d", "Delete session manual-save-tui")
        press("y", "session has observations")
        terminal.write(b"q")
        code = terminal.wait(5)
        assert code == 0, f"exit code {code}"
        with sqlite3.connect(data_dir / "engram.db") as db:
            assert db.execute("select id from sessions").fetchall() == [("manual-save-tui",)]
        db.close()
    except AssertionError as error:
        failure = error
    finally:
        terminal.close()
        shutil.rmtree(data_dir, ignore_errors=True)
    if failure:
        print(f"tui smoke: FAILED: {failure}", file=sys.stderr)
        return 1
    print("tui smoke: OK")
    return 0


if __name__ == "__main__":
    sys.stderr.reconfigure(encoding="utf-8")
    sys.exit(main())
