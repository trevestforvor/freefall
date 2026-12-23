"""Local veto for a spoken sequence or one Mac-resolved action. No capture, network or executor.

A sequence preflight screens literals only. Each resolved control must then
pass SafetyGate. The Mac owns session consent, identity and focus checks.
"""

from __future__ import annotations

import asyncio
import json
import re
import sys
from collections.abc import Iterable

from .commands import Command, quote
from .decide.local import readings, risk_level
from .draw import asks_for_secret
from .redact import redact_provider_text
from .safety.gate import SafetyGate, always_ask_category, split_name

MAX_INPUT = 16 * 1024
_FIELDS = {"kind", "text", "label", "x", "y", "width", "height"}
_SCROLLS = {"scroll down", "scroll up"}
_KINDS = ("click", "type", "scroll")
_PRIVATE = re.compile(
    r"\b(?:passwords?|passcodes?|passkeys?|pin|otp|cvv|cvc|ssn|secret[s]?|tokens?|bearer|authorization|"
    r"secure\s*(?:text\s*)?field|api\s*key|recovery\s+code|card\s+number|credit\s+card|security\s+code)\b"
    r"|(?<!\d)(?:\d[ -]?){12,19}(?!\d)|\b\d{3}-\d{2}-\d{4}\b|^(?:\d[ -]?){4,8}$"
)
# The stock gate can present confirmations for risky or uncertain targets.
# The hands-free pilot declines them entirely, including OS consent buttons
# and ambiguous confirmations that cannot be interpreted without dialog text.
_CONSEQUENTIAL = re.compile(
    r"\b(?:allow|approve|accept|agree|grant|authori[sz]e|permit|permissions?|trust|access|enable|disable|"
    r"consent|confirm|continue|proceed|ok|okay|yes|done|apply|unlock|authenticate|"
    r"discard|destroy|wipe|clear|reset|replace|overwrite|archive|upload|export|sync|invite|share|"
    r"send|delete|publish|post|submit|order|purchase|checkout|pay|buy|subscribe|"
    r"terminal|iterm2?|ghostty|warp|console|shell|bash|zsh|powershell|sudo|administrator|"
    r"run|execute|script|install|launch|restart|shutdown|shut down|log out|sign out|system settings)\b"
    r"|(?:javascript|data|file|ssh|x-apple\.systempreferences):"
)


def _unique(pairs: list[tuple[str, object]]) -> dict:
    data = dict(pairs)
    if len(data) != len(pairs):
        raise ValueError("duplicate field")
    return data


def _decode(raw: bytes) -> dict:
    if not 0 < len(raw) <= MAX_INPUT:
        raise ValueError("request size")
    data = json.loads(raw.decode("utf-8"), object_pairs_hook=_unique)
    if isinstance(data, dict) and data.keys() == {"steps"}:
        steps = data["steps"]
        if not isinstance(steps, list) or not 1 <= len(steps) <= 5:
            raise ValueError("sequence size")
        for step in steps:
            if not isinstance(step, dict) or step.keys() != {"kind", "text"} or step["kind"] not in _KINDS:
                raise ValueError("invalid step")
            text = step["text"]
            limit = 80 if step["kind"] == "click" else 120
            if not isinstance(text, str) or not text.strip() or not text.isprintable() or len(text) > limit:
                raise ValueError("invalid step text")
            if step["kind"] == "scroll" and text not in _SCROLLS:
                raise ValueError("invalid scroll")
        return data
    if not isinstance(data, dict) or data.keys() != _FIELDS or data["kind"] not in _KINDS:
        raise ValueError("request schema")
    for point, size in (("x", "width"), ("y", "height")):
        p, n = data[point], data[size]
        if type(p) is not int or type(n) is not int or not 0 <= p < n <= 4096:
            raise ValueError("invalid point")
    for value in (data["text"], data["label"]):
        if not isinstance(value, str) or not 1 <= len(value) <= 500 or not value.strip() or not value.isprintable():
            raise ValueError("invalid single-line text")
    if data["kind"] == "scroll" and (data["text"] not in _SCROLLS or data["text"] != data["label"]):
        raise ValueError("invalid scroll")
    return data


def _veto(text: str) -> str | None:
    # Test both the original spelling and accessibility identifiers written in
    # camelCase or snake_case. Never rewrite the proposed literal insertion.
    category = always_ask_category(text)
    forms = set(readings(text.strip()) + readings(split_name(text.strip())))
    if (
        category == "credentials"
        or redact_provider_text(text) != text
        or any(asks_for_secret(s) or _PRIVATE.search(s) for s in forms)
    ):
        return "private"
    if category or any(risk_level(s) > 0 or _CONSEQUENTIAL.search(s) for s in forms):
        return "unsafe"
    return None


class _HandsFreeGate(SafetyGate):
    def needs_risk_check(self, cmd: Command, held: Iterable[str] = ()) -> bool:
        # Stock SafetyGate skips scroll scoring. Require an explicit local
        # zero score here, just as for clicks and typing.
        return cmd.verb == "scroll" or super().needs_risk_check(cmd, held)


async def run(raw: bytes) -> dict:
    try:
        req = _decode(raw)
    except (ValueError, RecursionError):
        return {"ok": False, "error": "invalid"}
    try:
        if "steps" in req:
            # No coordinates or fabricated AX targets at preflight. Never
            # return an action verdict for this separate request schema.
            return {"ready": all(_veto(step["text"]) is None for step in req["steps"])}
        text, label = req["text"], req["label"]
        # The local risk heuristic uses the target in preference to the task.
        # Check both separately so a benign AX name cannot mask a risky request.
        for value in (text, label):
            if reason := _veto(value):
                return {"ok": False, "error": reason}
        if req["kind"] == "click":
            x, y = req["x"], req["y"]
            cmd = Command("click", {"x": x, "y": y, "button": "left", "count": 1}, f"click {x} {y}")
        elif req["kind"] == "scroll":
            # Assess one bounded page. The Mac resolves the actual movement
            # locally, never accepting a distance or coordinates from Glimmer.
            x, y = req["x"], req["y"]
            dy = min(req["height"], 1280) * (1 if text == "scroll down" else -1)
            cmd = Command("scroll", {"x": x, "y": y, "dx": 0, "dy": dy}, f"scroll {x} {y} 0 {dy}")
        else:
            cmd = Command("type", {"text": text}, "type " + quote(text))

        # No remote decider, fast-path exemption, prompt or persisted state.
        # This contract includes only the AX display name. Never fabricate a
        # role, an app identity, a screenshot or a dialog for the assessment.
        gate = _HandsFreeGate(platform="macos", decider=None, mode="mutating", confirmations=True, fast_path=False)
        verdict = await gate.assess(cmd, context=text, targets=[{"title": label}], allow_fast=False)
        verdict = gate.ordered_verdict(cmd, verdict)
        if verdict.action == "allow" and verdict.backend == "local" and verdict.risk == 0:
            return {"ok": True}
    except Exception:
        # Never write a rule diagnostic or payload to either output stream.
        return {"ok": False, "error": "unsafe"}
    return {"ok": False, "error": "unsafe"}


def main() -> None:
    try:
        reply = asyncio.run(run(sys.stdin.buffer.read(MAX_INPUT + 1)))
    except Exception:
        reply = {"ok": False, "error": "invalid"}
    print(json.dumps(reply, separators=(",", ":")), flush=True)


if __name__ == "__main__":
    main()
