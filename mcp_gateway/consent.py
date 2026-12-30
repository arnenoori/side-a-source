"""One Mac owner, one in-memory consent flow per OAuth browser visit. No cookies or scripts."""
import hashlib
import secrets
import time
from collections.abc import Awaitable, Callable
from dataclasses import dataclass
from html import escape
from typing import Protocol


class Pending(Protocol):
    label: str
    control: bool


@dataclass
class _Visit:
    pending: Pending
    expires: float
    attempts: int = 5
    # None before authentication. Never take a computer ID or permission ceiling from the browser.
    computers: tuple[tuple[str, bool], ...] | None = None


_STYLE = """
:root {color-scheme:light dark; font:100%/1.45 system-ui,sans-serif; --blue:#075fca; --edge:#8887}
body {margin:0; background:light-dark(#f5f5f7,#171719); color:light-dark(#18181d,#f5f5f7)}
main {max-width:26rem; margin:clamp(1rem,9vh,6rem) auto; padding:1.5rem; border-radius:1.5rem;
      background:light-dark(white,#252527); box-shadow:0 4px 22px #0001}
header {font-weight:650; color:var(--blue)}
h1 {font-size:1.65rem; letter-spacing:-.03em; line-height:1.2; margin:.6rem 0}
label {display:block; font-weight:600; margin:1rem 0}
input,select,button {display:block; font:inherit; font-weight:450; color:inherit; width:100%; box-sizing:border-box;
                      padding:.7rem; margin-top:.35rem; border:1px solid var(--edge); border-radius:.75rem}
code {font:1rem ui-monospace,monospace; display:block; padding:.8rem; border-radius:.6rem; background:#8882}
button {cursor:pointer; border:none; font-weight:600; background:transparent; margin-top:.6rem}
button.primary {background:var(--blue); color:white; margin-top:1.5rem}
:focus-visible {outline:3px solid var(--blue); outline-offset:3px}
bdi,code {overflow-wrap:anywhere}
@media(prefers-color-scheme:dark){:root {--blue:#8bc4ff} button.primary {color:#101a22}}
@media(max-width:30rem){main {margin:1rem .6rem; padding:1.2rem}}
"""


def _page(nonce: str, title: str, content: str, action: str) -> str:
    return f'''<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>{title} · Side A</title><style>{_STYLE}</style></head>
<body><main><header>Side A</header><h1>{title}</h1>
<form method="post" action="/consent" autocomplete="off">
<input type="hidden" name="nonce" value="{nonce}">
{content}
<button class="primary" type="submit" name="decision" value="allow">{action}</button>
<button type="submit" name="decision" value="deny" formnovalidate>Cancel</button>
</form></main></body></html>'''


class Consent:
    """All mutations run on the gateway event loop. Consume credentials before awaiting app I/O."""

    def __init__(self):
        self._code = None
        self._visits: dict[str, _Visit] = {}

    def pair_code(self) -> str:
        """Only the local Mac command receives this code. Generating a new one replaces the old one."""
        code = "-".join(secrets.token_hex(2).upper() for _ in range(8))
        self._code = (hashlib.sha256(code.encode()).digest(), time.monotonic() + 300)
        return code

    def _issue(self, visit: _Visit) -> str:
        now = time.monotonic()
        if visit.expires <= now:
            raise ValueError("Authorization expired.")
        self._visits = {k: v for k, v in self._visits.items() if v.expires > now}
        if len(self._visits) >= 128:
            # An anonymous visit must never evict a verified browser's consent screen.
            oldest = next((k for k, v in self._visits.items() if v.computers is None), None)
            if oldest is None:
                raise ValueError("Try again in a few minutes.")
            del self._visits[oldest]
        nonce = secrets.token_urlsafe(32)
        self._visits[nonce] = visit
        return nonce

    def begin(self, pending: Pending) -> str:
        nonce = self._issue(_Visit(pending, time.monotonic() + 300))
        content = '''<p>Continue only if you started this connection in your own account.</p>
<p>Run this on your Mac from the Side A folder.</p>
<code>scripts/sidea-cloud pair</code>
<label>One-time code from your Mac
<input name="code" type="password" required maxlength="64" autocomplete="one-time-code"
 autocorrect="off" spellcheck="false" aria-describedby="hint"></label>
<p id="hint">The code expires in five minutes. Never share it in chat.</p>'''
        return _page(nonce, f"Connect {escape(pending.label)}", content, "Choose computers")

    def _authenticate(self, visit: _Visit, code: str):
        visit.attempts -= 1
        digest = hashlib.sha256(code.strip().upper().encode()).digest()
        if self._code is None or time.monotonic() >= self._code[1] or not secrets.compare_digest(self._code[0], digest):
            raise ValueError("Invalid or expired code.")
        self._code = None

    def _choices(self, visit: _Visit, rows: list[dict]) -> str:
        choices = {}
        controls = []
        for row in rows:
            computer, name, access = row.get("computer"), row.get("name"), row.get("access")
            if access not in ("read", "control"):
                continue
            if not isinstance(computer, str) or not computer or computer in choices or not isinstance(name, str):
                raise ValueError("Invalid computer list.")
            can_write = visit.pending.control and access == "control"
            extra = '<option value="control">Start and Message</option>' if can_write else ""
            controls.append(f'''<label><bdi>{escape(name)}</bdi>
<select name="access{len(choices)}"><option value="off" selected>Off</option>
<option value="read">Read Only</option>{extra}</select></label>''')
            choices[computer] = can_write
        if not choices:
            raise ValueError("Enable MCP access in Side A Settings on the Mac.")
        visit.computers = tuple(choices.items())
        content = "<p>Read Only shares project paths, hosted sessions, progress and checkpoints.</p>"
        if any(choices.values()):
            content += ("<p>Start and Message also lets agents work on your behalf. "
                        "They can use your quota and change files with that computer's permissions.</p>")
        content += "<p>Choose access for at least one computer.</p>" + "".join(controls)
        return _page(self._issue(visit), f"Share with {escape(visit.pending.label)}?", content, "Allow selected access")

    async def submit(self, form: dict[str, str], list_computers: Callable[[], Awaitable[list[dict]]]) -> str | tuple[Pending, dict[str, bool] | None]:
        nonce = form.get("nonce", "")
        visit = self._visits.get(nonce)
        if visit is None or visit.expires <= time.monotonic() or visit.attempts <= 0:
            raise ValueError("Invalid or expired request.")
        if form.get("decision") == "deny":
            del self._visits[nonce]
            return visit.pending, None
        if visit.computers is None:
            if form.get("decision", "allow") != "allow" or set(form) - {"decision", "nonce", "code"}:
                raise ValueError("Invalid verification form.")
            self._authenticate(visit, form.get("code", ""))
            del self._visits[nonce]
            return self._choices(visit, await list_computers())
        fields = {f"access{i}": pair for i, pair in enumerate(visit.computers)}
        if form.get("decision") != "allow" or set(form) - {"decision", "nonce"} - fields.keys():
            raise ValueError("Invalid consent form.")
        selected = {}
        for field, (computer, can_write) in fields.items():
            value = form.get(field, "off")
            if value == "off":
                continue
            if value != "read" and not (can_write and value == "control"):
                raise ValueError("Invalid permission.")
            selected[computer] = value == "control"
        if not selected:
            raise ValueError("Choose at least one computer.")
        del self._visits[nonce]
        return visit.pending, selected
