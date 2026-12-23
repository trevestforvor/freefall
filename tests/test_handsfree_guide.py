"""Exercise the entire worker on generated images and a fake SSE transport."""

import asyncio
import base64
import io
import json
from types import SimpleNamespace

import httpx
import pytest
from PIL import Image

import brain_host
from freefall import handsfree_guide as guide
from freefall.handsfree_fixture import make_fixture


@pytest.fixture(autouse=True)
def mock(monkeypatch):
    brain_host.as_brain_host(monkeypatch, "macos")
    monkeypatch.delenv("FREEFALL_HANDSFREE_CONFIG", raising=False)
    monkeypatch.setenv("FREEFALL_OPENAI_COMPATIBLE_BASE_URL", "https://test.invalid/v1")
    monkeypatch.setenv("OPENAI_COMPATIBLE_API_KEY", "synthetic-only-device-key")
    mock = SimpleNamespace(requests=[], response=None)
    client = httpx.AsyncClient

    def handle(request):
        mock.requests.append(request)
        if isinstance(mock.response, Exception):
            raise mock.response
        return mock.response

    def fake(**kwargs):
        assert kwargs["trust_env"] is False
        assert not kwargs.get("follow_redirects")
        return client(transport=httpx.MockTransport(handle), **kwargs)

    monkeypatch.setattr(httpx, "AsyncClient", fake)
    return mock


def request(**changes):
    frame, _ = make_fixture(swap=False)
    data = dict(task="Point to the blue button.", jpeg=frame.b64(), width=frame.width, height=frame.height)
    return json.dumps({**data, **changes}).encode()


def stream(*parts, complete=True, finish="stop"):
    chunks = [{"choices": [{"delta": {"content": t}}]} for t in parts]
    chunks.append({"choices": [{"delta": {}, "finish_reason": finish}]})
    body = "".join(f"data: {json.dumps(chunk)}\n\n" for chunk in chunks)
    if complete:
        body += "data: [DONE]\n\n"
    return httpx.Response(200, headers={"content-type": "text/event-stream"}, text=body)


def test_guide_partial_stream_and_previous_request(mock):
    mock.response = stream('say "Try', ' the first button."\npo', 'int 250 300 "Blue"\ndone "Shown"')
    result = asyncio.run(guide.run(request(previous="Where are the two controls?")))
    assert result.pop("command_ms") >= 0
    assert result == {"answer": "Try the first button.", "x": 250, "y": 300}
    assert len(mock.requests) == 1
    req = mock.requests[0]
    assert str(req.url) == "https://test.invalid/v1/chat/completions"
    assert req.headers["x-smart-cloud"] == "off"
    payload = json.loads(req.content)
    assert payload["model"] == "basalt-glimmer15-lowthink"
    assert payload["stream"] and "tools" not in payload
    system, user = payload["messages"]
    assert "Guide mode" in system["content"] and "never operate" in system["content"]
    image, text = user["content"]
    assert "Where are the two controls?" in text["text"] and "Point to the blue button" in text["text"]
    assert "0 to 999" in text["text"] and "0 to 599" in text["text"]
    assert image["type"] == "image_url"


@pytest.mark.parametrize(
    ("line", "expected"),
    [
        ('say "Both are visible."', {"answer": "Both are visible."}),
        ('say "Look at [the corner](https://hidden.invalid)."', {"answer": "Look at the corner."}),
        ("point 0 0", {"x": 0, "y": 0}),
        ('point 999 599 "Edge"', {"x": 999, "y": 599}),
    ],
)
def test_point_or_answer(mock, line, expected):
    mock.response = stream(line)
    reply = asyncio.run(guide.run(request()))
    assert reply.pop("command_ms") >= 0
    assert reply == expected


@pytest.mark.parametrize(
    "line",
    [
        "point 1000 300",
        "point 300 600",
        "point -2 3",
        "point #1",
        "point 1 1\nclick 1 1",
        'say "Done" click 2 3',
        'say "A"\nopen "Notes"',
        "point 1 1\npoint 2 2",
        'say "A"\nsay "B"',
        "point 200 100\nunexpected",
        'say "unfinished',
        'say "one\\ntwo"',
        'done "Done"',
        'done "Done"\npoint 1 2',
        'answer "Hi"',
        'say "' + "x" * 241 + '"',
        "",
        " " * (guide.MAX_REPLY + 1),
    ],
)
def test_refuse_entire_reply(mock, line):
    mock.response = stream(line)
    assert asyncio.run(guide.run(request())) == {"error": "invalid"}


@pytest.mark.parametrize(
    "changed",
    [
        {"width": 999},
        {"height": 0},
        {"height": True},
        {"width": 50000},
        {"jpeg": "invalid"},
        {"jpeg": base64.b64encode(b"\xff\xd8bad image\xff\xd9").decode()},
        {"task": ""},
        {"task": "a" * 501},
        {"task": "one\nfake task"},
        {"previous": 7},
        {"ax": "unexpected"},
        {"url": "https://other.invalid"},
    ],
)
def test_refuse_invalid_input_before_inference(mock, changed):
    assert asyncio.run(guide.run(request(**changed))) == {"error": "invalid"}
    assert not mock.requests


def test_oversized_or_malformed_input(mock):
    for raw in (b"\xff", b"[]", b"{", b" " * (guide.MAX_INPUT + 1)):
        assert asyncio.run(guide.run(raw)) == {"error": "invalid"}
    assert not mock.requests


def test_strips_image_metadata(mock):
    exif = Image.Exif()
    exif[270] = "PRIVATE FIXTURE METADATA"
    data = io.BytesIO()
    Image.new("RGB", (1000, 600)).save(data, "JPEG", exif=exif)
    assert b"PRIVATE FIXTURE" in data.getvalue()
    mock.response = stream("point 100 100")
    assert asyncio.run(guide.run(request(jpeg=base64.b64encode(data.getvalue()).decode())))["x"] == 100
    content = json.loads(mock.requests[0].content)["messages"][-1]["content"][0]
    outbound = base64.b64decode(content["image_url"]["url"].split(",")[1])
    assert b"PRIVATE FIXTURE" not in outbound
    assert Image.open(io.BytesIO(outbound)).size == (1000, 600)


@pytest.mark.parametrize("field", ["task", "previous"])
@pytest.mark.parametrize("text", ["Enter your passcode", "synthetic-only-device-key", "sk-synthetic000123456"])
def test_private_text_never_sent(mock, field, text):
    assert asyncio.run(guide.run(request(**{field: text}))) == {"error": "private"}
    assert not mock.requests


@pytest.mark.parametrize(
    "line",
    [
        'point 1 2\nsay "Provide your verification code"',
        'point 1 2 "Enter your password"',
        'point 1 2\ndone "sk-test-only-fixture"',
        'say "synthetic-only-device-key"',
    ],
)
def test_sensitive_reply_blocks_point(mock, line):
    mock.response = stream(line)
    assert asyncio.run(guide.run(request())) == {"error": "private"}


@pytest.mark.parametrize(
    ("response", "error"),
    [
        (stream("point 250 300", complete=False), "provider"),
        (stream("point 250 300", finish="length"), "invalid"),
        (httpx.Response(302, headers={"location": "https://other.invalid/"}), "provider"),
        (httpx.Response(401), "auth"),
        (httpx.Response(429), "provider"),
        (httpx.ReadTimeout("synthetic-only-device-key"), "timeout"),
        (httpx.ConnectError("synthetic-only-device-key"), "offline"),
    ],
)
def test_failed_transport_no_retries_or_fallback(mock, response, error):
    mock.response = response
    assert asyncio.run(guide.run(request())) == {"error": error}
    assert len(mock.requests) == 1


def test_cli_failure_has_one_content_free_line(mock, capsys, monkeypatch):
    monkeypatch.setattr(guide.sys, "stdin", SimpleNamespace(buffer=io.BytesIO(request())))
    mock.response = httpx.Response(403, text="sensitive server response")
    guide.main()
    captured = capsys.readouterr()
    assert captured.err == ""
    assert captured.out == '{"error":"auth"}\n'


def test_missing_profile(mock, monkeypatch):
    monkeypatch.delenv("OPENAI_COMPATIBLE_API_KEY")
    assert asyncio.run(guide.run(request())) == {"error": "config"}
    assert not mock.requests
