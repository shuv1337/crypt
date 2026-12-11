"""Exercise WriteDraft using the specified account's usual style context. No save or send."""
import json
import sys
from pathlib import Path
from urllib.request import Request, build_opener, ProxyHandler

registration = json.loads((Path.home() / ".local/share/ly.anoma.inbox/profile/service.json").read_text())
assert registration["url"] == "http://127.0.0.1:49731"
request = Request(registration["url"] + "/api/command", headers={
    "Authorization": "Bearer " + registration["secret"],
    "Content-Type": "application/json",
}, data=json.dumps({"command": {"WriteDraft": {
    "account": sys.argv[1], "conversation": None, "message": None,
    "to": ["test@example.invalid"], "draft": "", "signature": "",
    "instruction": "Write just one sentence confirming the meeting on Friday at noon.",
}}}).encode())
with build_opener(ProxyHandler({})).open(request, timeout=105) as response:
    result = json.load(response)
written = result.get("answer", {}).get("Written", {})
print(registration["version"], "fault:", result.get("fault"), "problem:", written.get("problem"),
      "draft length:", len(written.get("text", "")))
assert "friday" in written.get("text", "").lower()
