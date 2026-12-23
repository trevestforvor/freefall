"""Local gate tests with synthetic AX names. Never request actual desktop input."""

import asyncio
import io
import json
from types import SimpleNamespace

import pytest

import brain_host
from freefall import handsfree_action_gate as worker
from freefall.safety.gate import Verdict


@pytest.fixture(autouse=True)
def mac(monkeypatch):
    brain_host.as_brain_host(monkeypatch, "macos")


def request(**changes):
    data = dict(kind="click", text="Search", label="Search field", x=120, y=40, width=800, height=600)
    return json.dumps({**data, **changes}).encode()


def check(**changes):
    return asyncio.run(worker.run(request(**changes)))


@pytest.mark.parametrize("label", ["Search", "Search field", "More", "More options…", "Find", "Help"])
def test_permit_navigation_for_physical_approval(label):
    assert check(text=label, label=label) == {"ok": True}


@pytest.mark.parametrize("value", ["hello world", "invoice", "blue sky", "What's new?", "café", 'A "quoted" phrase'])
def test_plain_typing_preserves_literal_payload(monkeypatch, value):
    calls = []
    assess = worker.SafetyGate.assess

    async def observe(gate, cmd, **kwargs):
        calls.append((gate, cmd, kwargs))
        return await assess(gate, cmd, **kwargs)

    monkeypatch.setattr(worker.SafetyGate, "assess", observe)
    monkeypatch.setenv("FREEFALL_DECIDER", "openai:ignored")
    assert check(kind="type", text=value) == {"ok": True}
    assert len(calls) == 1
    gate, cmd, kwargs = calls[0]
    assert gate.platform == "macos" and gate.decider is None and gate.fallback.name == "local"
    assert gate.confirmations and not gate.live and not gate.fast_path
    assert cmd.verb == "type" and cmd.args == {"text": value}
    assert kwargs == {"context": value, "targets": [{"title": "Search field"}], "allow_fast": False}


@pytest.mark.parametrize(
    "value",
    [
        "Send now",
        "publishPost",
        "Delete",
        "Buy Now",
        "Grant microphone access",
        "Allow",
        "Share file",
        "Continue",
        "Enable",
        "OK",
        "Terminal",
        "iTerm2",
        "Run Script",
        "Archive",
        "Submit",
        "remove_account",
        "Ｓｅｎｄ",
        "Ѕеnd",
        "Enviar",
        "删除",
        "Apple Pay",
        "Sign document",
    ],
)
def test_sensitive_action_on_either_side_fails(value):
    for proposal in ({"text": value}, {"label": value}, {"kind": "type", "text": value}):
        assert check(**proposal) == {"ok": False, "error": "unsafe"}


@pytest.mark.parametrize(
    "secret",
    [
        "Password",
        "AXSecureTextField",
        "Enter your passcode",
        "security code",
        "OTP",
        "123456",
        "4111 1111 1111 1111",
        "API key",
        "sk-synthetic-token-only",
        "Authorization: Bearer fake",
        "Recovery phrase",
        "PIN",
    ],
)
def test_secrets_withheld_in_both_payload_and_label(secret):
    for proposal in ({"kind": "type", "text": secret}, {"label": secret}):
        assert check(**proposal) == {"ok": False, "error": "private"}


def test_configured_secret_is_never_returned(monkeypatch, capsys):
    monkeypatch.setenv("OPENAI_COMPATIBLE_API_KEY", "fixture-key-not-real")
    raw = request(kind="type", text="fixture-key-not-real")
    monkeypatch.setattr(worker.sys, "stdin", SimpleNamespace(buffer=io.BytesIO(raw)))
    worker.main()
    captured = capsys.readouterr()
    assert captured.out == '{"ok":false,"error":"private"}\n'
    assert captured.err == ""


def test_block_shell_text_using_stock_rules():
    assert check(kind="type", text="sudo reboot") == {"ok": False, "error": "unsafe"}
    assert check(kind="type", text="rm -rf ~/Downloads") == {"ok": False, "error": "unsafe"}


@pytest.mark.parametrize(
    "proposal",
    [
        {"kind": "press"},
        {"kind": "double"},
        {"kind": "open"},
        {"text": ""},
        {"label": "   "},
        {"label": "Search\nDelete"},
        {"text": "line\rline"},
        {"text": "text\tother"},
        {"text": "a" * 501},
        {"label": "Se\u200bnd"},
        {"x": -1},
        {"x": 800},
        {"y": 600},
        {"width": 0},
        {"width": 4097},
        {"height": False},
        {"x": True},
        {"y": 10.5},
        {"text": 1},
        {"label": None},
        {"confirmed": True},
        {"provider": "fake"},
    ],
)
def test_refuse_invalid_geometry_or_parameters(proposal):
    assert check(**proposal) == {"ok": False, "error": "invalid"}


def test_invalid_stdin():
    duplicate = b'{"label":"Send",' + request()[1:]
    for raw in (b"", b"[]", b"\xff", b"{}", duplicate, b" " * (worker.MAX_INPUT + 1)):
        assert asyncio.run(worker.run(raw)) == {"ok": False, "error": "invalid"}


@pytest.mark.parametrize("outcome", ["confirm", "deny", "unknown", "error"])
def test_recheck_every_request_and_fail_closed(monkeypatch, outcome):
    assert check() == {"ok": True}

    async def veto(gate, cmd, **kwargs):
        if outcome == "error":
            raise OSError("private diagnostic")
        return Verdict(outcome, "private diagnostic")

    monkeypatch.setattr(worker.SafetyGate, "assess", veto)
    assert check() == {"ok": False, "error": "unsafe"}


def preflight(steps):
    return asyncio.run(worker.run(json.dumps({"steps": steps}).encode()))


def test_sequence_preflight_cannot_grant_execution():
    steps = [
        {"kind": "click", "text": "search field"},
        {"kind": "type", "text": "blue sky"},
        {"kind": "click", "text": "search button"},
    ]
    assert preflight(steps) == {"ready": True}
    for value in ("password", "send", "enable access", "delete", "credit card"):
        assert preflight(steps + [{"kind": "type", "text": value}]) == {"ready": False}


@pytest.mark.parametrize(
    "steps",
    [
        [],
        None,
        "click",
        [None],
        [{"kind": "click", "text": "next"}] * 6,
        [{"kind": "type", "text": "a" * 121}],
        [{"kind": "type", "text": "blue\nsky"}],
        [{"kind": "click", "text": "search", "approved": True}],
        [{"kind": "type", "text": 1}],
        [{"kind": "press", "text": "return"}],
    ],
)
def test_invalid_sequences_fail_closed(steps):
    assert preflight(steps) == {"ok": False, "error": "invalid"}
