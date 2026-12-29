#!/usr/bin/env python3
"""Stands in for `codex` in tests: answers the probes and replays one recorded session."""

import json
import os
import sys

ARGUMENTS = sys.argv[1:]


def send(message):
    sys.stdout.write(json.dumps(message) + "\n")
    sys.stdout.flush()


def skills(identifier):
    """Answers `skills/list` from a file, outside the recording."""
    path = os.environ.get("REPLAY_SKILLS")
    result = {"data": []}
    if path:
        with open(path, encoding="utf-8") as file:
            result = json.load(file)
    send({"id": identifier, "result": result})


def receive():
    line = sys.stdin.readline()
    if not line:
        sys.exit(0)
    message = json.loads(line)
    if message.get("method") == "skills/list":
        skills(message["id"])
        asked = os.environ.get("REPLAY_SKILLS_LOG")
        if asked:
            with open(asked, "a", encoding="utf-8") as file:
                file.write(line)
        return receive()
    log = os.environ.get("REPLAY_LOG")
    if log:
        with open(log, "a", encoding="utf-8") as file:
            file.write(line)
    return message


if ARGUMENTS == ["--version"]:
    print("codex-cli 9.9.9")
    sys.exit(0)
if ARGUMENTS == ["login", "status"]:
    sys.exit(1 if os.environ.get("REPLAY_SIGNED_OUT") else 0)

fixture = os.environ.get("REPLAY_FIXTURE")
if not fixture:
    # Without a recording only the handshake and the model list are answered.
    while True:
        message = receive()
        if message.get("method") == "initialize":
            send({"id": message["id"], "result": {}})
        elif message.get("method") == "model/list" and os.environ.get("REPLAY_FAIL_LIST"):
            send({"id": message["id"], "error": {"code": -1, "message": "no list"}})
        elif message.get("method") == "model/list":
            first = not message["params"].get("cursor")
            model = "model-a" if first else "model-b"
            efforts = ["low", "high"] if first else ["high", "max"]
            send({"id": message["id"], "result": {
                "data": [
                    {"id": model, "model": model, "displayName": model.title(), "hidden": False,
                     "supportedReasoningEfforts": [{"reasoningEffort": e} for e in efforts]},
                    {"id": "secret", "model": "secret", "displayName": "Secret", "hidden": True},
                ],
                "nextCursor": "more" if first else None,
            }})

ids = {}
with open(fixture, encoding="utf-8") as file:
    for line in file:
        entry = json.loads(line)
        message = entry["msg"]
        if entry["dir"] == "in":
            if "method" not in message:
                message["id"] = ids[message["id"]]
            send(message)
            continue
        actual = receive()
        if actual.get("method") != message.get("method"):
            sys.exit(f"expected {message.get('method')}, got {actual}")
        if "method" in message and "id" in message:
            ids[message["id"]] = actual["id"]

if os.environ.get("REPLAY_DIE"):
    sys.exit(3)
refuse = bool(os.environ.get("REPLAY_REFUSE_ONCE"))
while True:
    message = receive()
    if "method" in message and "id" in message:
        if refuse:
            send({"id": message["id"], "error": {"code": -1, "message": "not now"}})
            refuse = False
        else:
            send({"id": message["id"], "result": {}})
