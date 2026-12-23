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


@pytest.mark.parametrize("label,height,dy", [("scroll down", 600, 600), ("scroll up", 1900, -1280)])
def test_scroll_preflight_then_resolved_local_risk_check(monkeypatch, label, height, dy):
    calls = []
    assess = worker.SafetyGate.assess

    async def observe(gate, cmd, **kwargs):
        verdict = await assess(gate, cmd, **kwargs)
        calls.append((cmd, kwargs, verdict))
        return verdict

    monkeypatch.setattr(worker.SafetyGate, "assess", observe)
    step = {"kind": "scroll", "text": label}
    assert preflight([step, {"kind": "click", "text": "link: mountain trails"}]) == {"ready": True}
    assert not calls
    assert check(**step, label=label, height=height) == {"ok": True}
    [(cmd, kwargs, verdict)] = calls
    assert cmd.verb == "scroll" and cmd.args == {"x": 120, "y": 40, "dx": 0, "dy": dy}
    assert kwargs == {"context": label, "targets": [{"title": label}], "allow_fast": False}
    assert verdict.backend == "local" and verdict.risk == 0


@pytest.mark.parametrize("label", ["scroll left", "down", "scroll Down", "scroll down ", "scroll up 3", "link: lake"])
def test_scroll_accepts_only_canonical_directions(label):
    step = {"kind": "scroll", "text": label}
    assert preflight([step]) == {"ok": False, "error": "invalid"}
    assert check(**step, label=label) == {"ok": False, "error": "invalid"}


def test_bad_scroll_geometry_extra_fields_and_disagreeing_direction():
    step = {"kind": "scroll", "text": "scroll down"}
    assert preflight([dict(step, dy=100)]) == {"ok": False, "error": "invalid"}
    for changes in ({"label": "scroll up"}, {"x": -1}, {"y": True}, {"distance": 100}, {"id": 1}):
        assert check(**dict(step, label="scroll down") | changes) == {"ok": False, "error": "invalid"}


@pytest.mark.parametrize("verdict", [Verdict("allow"), Verdict("allow", risk=0.5, backend="local"), Verdict("deny")])
def test_scroll_fails_closed_without_explicit_local_zero(monkeypatch, verdict):
    async def assess(*args, **kwargs):
        return verdict

    monkeypatch.setattr(worker.SafetyGate, "assess", assess)
    assert check(kind="scroll", text="scroll up", label="scroll up") == {"ok": False, "error": "unsafe"}


def test_link_click_uses_normal_preflight_and_risk_veto():
    label = "link: mountain trails"
    assert check(text=label, label=label) == {"ok": True}
    for label in ("link: buy now", "link: delete account", "link: password"):
        assert preflight([{"kind": "click", "text": label}]) == {"ready": False}
        assert not check(text=label, label=label)["ok"]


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
