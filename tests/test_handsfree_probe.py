"""All requests go through in-memory transports, including the real Freefall SSE adapter."""

import asyncio
import base64
import importlib.util
import io
import json
from collections import Counter
from pathlib import Path

import httpx
import pytest
from PIL import Image

from freefall.audio.stt import pcm_to_wav
from freefall.handsfree_fixture import make_fixture, target_at

spec = importlib.util.spec_from_file_location(
    "check_handsfree", Path(__file__).resolve().parents[1] / "scripts" / "check_handsfree.py"
)
probe = importlib.util.module_from_spec(spec)
spec.loader.exec_module(probe)
HEALTH = {
    "status": "ok",
    "model": "phonon-2",
    "profile": "five-value-25-en",
    "endpoints": ["/v1/audio/stream"],
}


@pytest.fixture(autouse=True)
def fake(monkeypatch):
    monkeypatch.delenv("FREEFALL_HANDSFREE_CONFIG", raising=False)
    monkeypatch.setenv("FREEFALL_OPENAI_COMPATIBLE_BASE_URL", "https://switchboard.invalid/v1/")
    monkeypatch.setenv("OPENAI_COMPATIBLE_API_KEY", "fixture-token")
    responses, requests = [], []
    real_client = httpx.AsyncClient

    def handle(request):
        requests.append(request)
        return responses.pop(0)

    def client(**kwargs):
        assert kwargs.get("trust_env") is False
        assert not kwargs.get("follow_redirects")
        return real_client(transport=httpx.MockTransport(handle), **kwargs)

    monkeypatch.setattr(httpx, "AsyncClient", client)
    return responses, requests


def read_report(capsys):
    captured = capsys.readouterr()
    assert not captured.err
    for private in ("fixture-token", "switchboard.invalid", "private", "click "):
        assert private not in captured.out
    return json.loads(captured.out)


def stream(*parts, finish="stop", complete=True):
    chunks = [{"choices": [{"delta": {"content": t}}]} for t in parts]
    chunks.append({"choices": [{"delta": {}, "finish_reason": finish}]})
    body = "".join(f"data: {json.dumps(chunk)}\n\n" for chunk in chunks)
    if complete:
        body += "data: [DONE]\n\n"
    return httpx.Response(200, headers={"content-type": "text/event-stream"}, text=body)


def test_no_network_without_opt_in(fake):
    with pytest.raises(SystemExit):
        probe.main([])
    assert not fake[1]


def test_wav_goes_only_to_verified_loopback(fake, capsys, tmp_path):
    responses, requests = fake
    path = tmp_path / "private.wav"
    path.write_bytes(pcm_to_wav(bytes(32000), 16000))
    responses.extend([httpx.Response(200, json=HEALTH), httpx.Response(200, json={"text": "private"})])
    assert probe.main(["--wav", str(path)]) == 0
    report = read_report(capsys)["phonon"]
    assert report["stream_advertised"] and report["nonempty"]
    assert [str(r.url) for r in requests] == [
        "http://127.0.0.1:9877/health",
        "http://127.0.0.1:9877/v1/audio/transcriptions",
    ]
    assert all("authorization" not in r.headers for r in requests)
    assert b"private" not in requests[1].content
    assert b"phonon-2" in requests[1].content and b"RIFF" in requests[1].content


def test_silence_only_checks_transport(fake, capsys):
    fake[0].extend([httpx.Response(200, json=HEALTH), httpx.Response(200, json={"text": ""})])
    assert probe.main(["--synthetic-wav"]) == 0
    assert not read_report(capsys)["phonon"]["nonempty"]


@pytest.mark.parametrize("rate", [16000, 44100])
def test_invalid_wav_or_empty_transcript_fails(fake, capsys, tmp_path, rate):
    path = tmp_path / "private.wav"
    path.write_bytes(pcm_to_wav(bytes(32000), rate))
    fake[0].extend([httpx.Response(200, json=HEALTH), httpx.Response(200, json={"text": " "})])
    assert probe.main(["--wav", str(path)]) == 1
    assert read_report(capsys)["phonon"]["stage"] == ("wav" if rate == 44100 else "transcription")
    assert len(fake[1]) == (1 if rate == 44100 else 2)


@pytest.mark.parametrize("field", ["status", "model", "profile"])
def test_wrong_health_prevents_upload(fake, capsys, field):
    fake[0].append(httpx.Response(200, json={**HEALTH, field: "private"}))
    assert probe.main(["--synthetic-wav"]) == 1
    assert read_report(capsys)["phonon"]["stage"] == "health"
    assert len(fake[1]) == 1


@pytest.mark.parametrize("flag", ["--synthetic-wav", "--olares"])
def test_no_redirects(fake, capsys, flag):
    fake[0].append(httpx.Response(307, headers={"location": "https://private.invalid/"}))
    assert probe.main([flag]) == 1
    assert len(fake[1]) == 1
    read_report(capsys)


def test_real_sse_payload_and_partial_miss(fake, capsys, monkeypatch):
    monkeypatch.setattr(probe, "trial_cases", lambda n, seed: [(*make_fixture(swap=False), "blue")] * n)
    fake[0].extend([stream("cli", "ck 250", ' 300\ndone "private"'), stream("click 750 300")])
    assert probe.main(["--olares", "--trials", "2"]) == 1
    report = read_report(capsys)["olares"]
    assert report["stage"] == "target"
    assert [r["hit"] for r in report["trials"]] == [True, False]
    assert report["trials"][1]["miss"] == "wrong_target"
    assert all(0 <= r["first_token_ms"] <= r["command_ms"] <= r["total_ms"] for r in report["trials"])
    request = fake[1][0]
    assert str(request.url) == "https://switchboard.invalid/v1/chat/completions"
    assert request.headers["x-smart-cloud"] == "off"
    assert request.headers["authorization"] == "Bearer fixture-token"
    payload = json.loads(request.content)
    assert payload["model"] == "basalt-glimmer15-lowthink" and payload["stream"] is True
    parts = payload["messages"][-1]["content"]
    assert "Click the blue button" in parts[1]["text"]
    assert "Y runs from 0 to 599" in parts[1]["text"]
    assert "250" not in parts[1]["text"]
    jpeg = base64.b64decode(parts[0]["image_url"]["url"].split(",")[1])
    assert Image.open(io.BytesIO(jpeg)).size == (1000, 600)


def test_combined_checks_keep_transcript_out_of_vision(fake, capsys, monkeypatch):
    monkeypatch.setattr(probe, "trial_cases", lambda n, seed: [(*make_fixture(swap=True), "green")])
    fake[0].extend(
        [httpx.Response(200, json=HEALTH), httpx.Response(200, json={"text": "private"}), stream("click 250 300")]
    )
    assert probe.main(["--synthetic-wav", "--olares"]) == 0
    assert all(r["ok"] for r in read_report(capsys).values())
    assert b"private" not in fake[1][-1].content


def test_seed_replays_balanced_positions_and_targets():
    cases = list(probe.trial_cases(20, 42))
    assert cases == list(probe.trial_cases(20, 42))
    assert cases != list(probe.trial_cases(20, 43))
    cells = Counter((target, boxes[target][0] < 500) for _, boxes, target in cases)
    assert len(cells) == 4 and set(cells.values()) == {5}


@pytest.mark.parametrize(("n", "misses", "code"), [(1, 1, 1), (20, 1, 0), (20, 2, 1)])
def test_hit_threshold_and_outside_misses(fake, capsys, n, misses, code):
    for i, (_, boxes, target) in enumerate(probe.trial_cases(n, 7)):
        left, top, right, bottom = boxes[target]
        command = f"click {(left + right) // 2} {(top + bottom) // 2}"
        fake[0].append(stream("click 500 300" if i < misses else command))
    assert probe.main(["--olares", "--seed", "7", "--trials", str(n)]) == code
    result = read_report(capsys)["olares"]
    assert result["trials"][0]["miss"] == "outside"
    assert result["hits"] == n - misses and result["seed"] == 7


def test_coordinate_space_must_be_selected_before_inference(fake, capsys, monkeypatch):
    monkeypatch.setattr(probe, "trial_cases", lambda n, seed: [(*make_fixture(swap=False), "blue")])
    fake[0].extend([stream("click 250 500"), stream("click 250 500")])
    assert probe.main(["--olares", "--space", "pixels"]) == 1
    assert read_report(capsys)["olares"]["trials"][0]["miss"] == "outside"
    assert probe.main(["--olares", "--space", "norm1000"]) == 0
    assert read_report(capsys)["olares"]["hits"] == 1
    assert b"normalized grid" in fake[1][-1].content


@pytest.mark.parametrize("swap", [True, False])
def test_guide_elements_use_only_geometry_and_return_center(fake, capsys, monkeypatch, swap):
    frame, boxes = make_fixture(swap=swap)
    if not swap:
        boxes = dict(reversed(boxes.items()))
    monkeypatch.setattr(probe, "trial_cases", lambda n, seed: [(frame, boxes, "blue")])
    index = 2 if swap else 1
    fake[0].append(stream("poi", f"nt #{index}"))
    assert probe.main(["--olares", "--elements"]) == 0
    assert read_report(capsys)["olares"]["space"] == "elements"
    payload = json.loads(fake[1][0].content)
    assert "Guide mode" in payload["messages"][0]["content"]
    text = payload["messages"][-1]["content"][1]["text"]
    assert "#1 button @250,300\n#2 button @750,300" in text
    assert "green" not in text.lower() and text.lower().count("blue") == 1
    fake[0].append(stream(f"point #{index}"))

    async def check():
        try:
            return await probe.infer(probe.olares_provider(), frame, "Point to the blue button.", elements=boxes)
        finally:
            await probe._http.aclose_all()

    x, y, *_ = asyncio.run(check())
    assert (x, y) == (750 if swap else 250, 300)


@pytest.mark.parametrize(
    "line", ["click #1", "point 250 300", "point #3", 'point #1\ndone "private"', "point #1\npoint #2"]
)
def test_guide_elements_reject_non_point_or_extra_output(fake, capsys, line):
    fake[0].append(stream(line))
    assert probe.main(["--olares", "--elements"]) == 1
    assert read_report(capsys)["olares"]["stage"] == "vision"


@pytest.mark.parametrize(
    "response",
    [
        stream("click 250 300", finish="length"),
        stream("click 250 300", complete=False),
        stream("click 250 300\nclick 750 300"),
        stream('type "private"'),
        stream("click 250 300 right"),
        stream("click 1000 300"),
        stream("private"),
        stream(),
        httpx.Response(403, text="private"),
    ],
)
def test_reject_unsafe_or_incomplete_responses(fake, capsys, response):
    fake[0].append(response)
    assert probe.main(["--olares"]) == 1
    assert read_report(capsys)["olares"]["stage"] == "vision"
    assert len(fake[1]) == 1


def test_randomized_fixture_boxes_match_image():
    for _ in range(8):
        frame, boxes = make_fixture()
        image = Image.open(io.BytesIO(frame.jpeg))
        assert target_at(boxes, 500, 300) is None
        for color, (left, top, right, bottom) in boxes.items():
            assert 0 < left < right < frame.width and 0 < top < bottom < frame.height
            x, y = left + 20, top + 20
            assert target_at(boxes, x, y) == color
            _, g, b = image.getpixel((x, y))
            assert (b > g) == (color == "blue")
