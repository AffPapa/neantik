#!/usr/bin/env python3
"""Exercise a disposable profile library across two real Mac Lite executables."""
import hashlib
import json
from pathlib import Path
import platform
import subprocess
import sys
import tempfile
import threading


def call(executable, root, name, arguments):
    messages = [
        dict(id=1, method="initialize", params=dict(protocolVersion="2025-11-25", capabilities={},
                                                    clientInfo=dict(name="note-upgrade-qa", version="1"))),
        dict(method="notifications/initialized"),
        dict(id=2, method="tools/call", params=dict(name=name, arguments=arguments)),
    ]
    wire = "".join(json.dumps(dict(jsonrpc="2.0", **message)) + "\n" for message in messages)
    with subprocess.Popen([executable, "--neantik-mcp-stdio", "--data-root", root, "--allow-profile-management"],
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True) as proc:
        timer = threading.Timer(20, proc.kill)
        timer.start()
        try:
            proc.stdin.write(wire)
            proc.stdin.flush()
            for line in proc.stdout:
                response = json.loads(line)
                if response.get("id") == 2:
                    value = response["result"]
                    if value.get("isError"):
                        raise RuntimeError(f"{name} refused: {value.get('_meta')}")
                    return value["structuredContent"]
        finally:
            proc.stdin.close()
            status = proc.wait()
            timer.cancel()
            if status:
                raise RuntimeError(f"{name} subprocess exited with status {status}")
    raise RuntimeError(f"{name} received no reply")


def check_library(root, profile_id, note, name):
    payload = json.loads((root / "profiles.json").read_bytes())
    rows = payload["profiles"] if isinstance(payload, dict) else payload
    if len(rows) != 1 or rows[0]["id"].lower() != profile_id.lower() or rows[0]["note"] != note or rows[0]["name"] != name:
        raise ValueError("persisted profile identity, name or note mismatch")


def verify(old, candidate):
    note = "Проверка обновления 📝\nSecond line — café"
    with tempfile.TemporaryDirectory(prefix="neantik-note-upgrade-") as temp:
        root = Path(temp)
        initial = call(old, root, "profile_create", dict(name="Before", engine="webkit", changes=dict(note=note)))
        profile_id = initial["id"]
        check_library(root, profile_id, note, "Before")
        reopened = call(candidate, root, "profile_get", dict(profileID=profile_id))
        call(candidate, root, "profile_update", dict(profileID=profile_id, expectedRevision=reopened["revision"],
                                                     changes=dict(name="After")))
        reopened = call(candidate, root, "profile_get", dict(profileID=profile_id))
        check_library(root, profile_id, note, "After")
        if reopened["name"] != "After":
            raise ValueError("updated name did not survive restart")
    print(json.dumps(dict(macOS=platform.mac_ver()[0], managerSHA256=[
        hashlib.sha256(Path(exe).read_bytes()).hexdigest() for exe in (old, candidate)], notePreserved=True)))


if __name__ == "__main__":
    verify(*sys.argv[1:])
