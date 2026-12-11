#!/usr/bin/env python3
"""Probe the running local Shuvcode V2 API using only synthetic input."""

import argparse
import base64
import http.client
import json
import os
from pathlib import Path
import sys
from urllib.parse import urlsplit
from uuid import uuid4


def request(address, password, method, path, body=None):
    origin = urlsplit(address)
    host = {"0.0.0.0": "127.0.0.1", "::": "::1"}.get(origin.hostname, origin.hostname)
    if origin.scheme not in ("http", "https") or host not in ("localhost", "127.0.0.1", "::1"):
        raise RuntimeError("The smoke test requires a loopback service registration.")
    client_type = http.client.HTTPSConnection if origin.scheme == "https" else http.client.HTTPConnection
    auth = base64.b64encode(f"opencode:{password}".encode()).decode()
    conn = client_type(host, origin.port, timeout=90)
    try:
        conn.request(
            method,
            path,
            body=json.dumps(body) if body is not None else None,
            headers={"Authorization": f"Basic {auth}", "Content-Type": "application/json"},
        )
        response = conn.getresponse()
        raw = response.read()
    finally:
        conn.close()
    result = json.loads(raw) if raw else {}
    if not 200 <= response.status < 300:
        details = ", ".join(str(result[k]) for k in ("_tag", "providerID", "reason") if k in result)
        raise RuntimeError(f"{method} {path}: HTTP {response.status} ({details})")
    return result


def registration_file():
    state = Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local" / "state")
    for app in ("shuvcode", "opencode"):
        directory = state / app
        for path in [directory / "service.json", *sorted(directory.glob("service-*.json"))]:
            if path.is_file():
                return path
    raise RuntimeError("No local Shuvcode/OpenCode registration found.")


def smoke(registration, model):
    service = json.loads(registration.read_text())

    def api(method, path, body=None):
        return request(service["url"], service.get("password", ""), method, path, body)

    info = api("GET", "/api/info")
    if info["pid"] != service["pid"]:
        raise RuntimeError("The running server does not match the registration.")
    print(f"Registration: {registration} → Shuvcode {info['version']}", flush=True)

    decision = api("GET", "/api/model?types=decision")["data"]
    if any(row.get("type") != "decision" for row in decision):
        raise RuntimeError("The decision catalog contains non-decision models.")
    print(f"Decision catalog: {len(decision)} models", flush=True)

    selected = {}
    if model:
        provider, model_id = model.split("/", 1)
        selected["model"] = {"providerID": provider, "id": model_id}
        chat = api("GET", "/api/model?types=chat")["data"]
        if not any(row.get("providerID") == provider and row.get("id") == model_id for row in chat):
            raise RuntimeError(f"{model} is not available in the chat catalog.")
    else:
        default = api("GET", "/api/model/default")["data"]
        if not default:
            raise RuntimeError("The service has no default chat model.")
        model = f"{default['providerID']}/{default['id']}"
    prompt = "Synthetic integration check. No tools. Reply with exactly CRYPT_SMOKE_OK."
    draft = api("POST", "/api/experimental/generate/text", {"prompt": prompt, **selected})
    if draft["data"]["text"].strip() != "CRYPT_SMOKE_OK":
        raise RuntimeError("Draft endpoint did not return the synthetic marker.")
    print(f"Draft generation: passed ({model})", flush=True)

    suffix = uuid4().hex[:26]
    session = f"ses_inbox_{suffix}"
    message = f"msg_inbox_{suffix}"
    session_path = f"/api/session/{session}"
    create = {
        "id": session,
        "title": "Crypt synthetic integration smoke",
        "permissions": [{"action": "*", "resource": "*", "effect": "deny"}],
        **selected,
    }
    opened = api("POST", "/api/session", create)["data"]["id"]
    try:
        if opened != session:
            raise RuntimeError("Session ID was not preserved.")
        enqueue = {"id": message, "text": prompt, "delivery": "queue", "resume": True}
        queued = api("POST", f"{session_path}/prompt", enqueue)["data"]
        repeated = api("POST", f"{session_path}/prompt", enqueue)["data"]
        if queued["id"] != message or repeated["id"] != message:
            raise RuntimeError("Prompt ID was not preserved on retry.")
        api("POST", f"/api/experimental/session/{session}/wait")
        rows = api("GET", f"{session_path}/message?order=desc&limit=20")["data"]
        users = [row for row in rows if row["type"] == "user" and row["id"] == message]
        replies = [
            part["text"]
            for row in rows if row["type"] == "assistant"
            for part in row["content"] if part["type"] == "text"
        ]
        if len(users) != 1 or not any(reply.strip() == "CRYPT_SMOKE_OK" for reply in replies):
            raise RuntimeError(f"Expected one delivered prompt and a synthetic reply ({model}).")
        print(f"Session handoff and retry: passed ({model})", flush=True)
    finally:
        api("DELETE", session_path)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--registration", type=Path, help="Use a specific local service.json.")
    parser.add_argument("--model", help="Use an explicit chat model as provider/model for this probe only.")
    args = parser.parse_args()
    try:
        smoke(args.registration or registration_file(), args.model)
    except (KeyError, OSError, ValueError, RuntimeError, http.client.HTTPException) as error:
        print(f"OpenCode smoke failed: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
