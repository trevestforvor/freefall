"""Profile and subprocess boundary checks. These tests make no network calls."""

import asyncio
import json

import pytest

from freefall import handsfree_turn as turn
from freefall.handsfree_profile import MODEL, olares_provider
from freefall.providers import ProviderError


@pytest.fixture
def profile(tmp_path, monkeypatch):
    key = tmp_path / "key"
    key.write_text("fixture-token\n")
    key.chmod(0o600)
    config = tmp_path / "profile"
    config.write_text(json.dumps({"base_url": "https://switchboard.invalid/", "key_file": str(key)}))
    config.chmod(0o600)
    monkeypatch.setenv("FREEFALL_HANDSFREE_CONFIG", str(config))
    monkeypatch.setenv("FREEFALL_OPENAI_COMPATIBLE_BASE_URL", "https://ignored.invalid/v1")
    monkeypatch.setenv("OPENAI_COMPATIBLE_API_KEY", "unrelated")
    return config, key


def test_explicit_profile_never_merges_credentials(profile):
    provider = olares_provider()
    assert provider.base_url == "https://switchboard.invalid/v1" and provider.model == MODEL
    assert provider.headers()["authorization"] == "Bearer fixture-token"
    assert provider.strict_sse and provider.headers()["x-smart-cloud"] == "off"
    profile[1].unlink()
    with pytest.raises(ValueError):
        olares_provider()


@pytest.mark.parametrize("index", [0, 1])
def test_private_regular_files_only(profile, index):
    path = profile[index]
    path.chmod(0o644)
    with pytest.raises(ValueError):
        olares_provider()
    path.chmod(0o600)
    moved = path.rename(path.with_suffix(".real"))
    path.symlink_to(moved)
    with pytest.raises(ValueError):
        olares_provider()


@pytest.mark.parametrize(
    "url",
    ["http://host", "https://user@host", "https://host:0", "https://host/v1?q", "https://host/#x", "https://host/v2"],
)
def test_bad_destination_blocks_worker(profile, url):
    config, key = profile
    config.write_text(json.dumps({"base_url": url, "key_file": str(key)}))
    assert asyncio.run(turn.run("blue", False)) == {"error": "config"}


@pytest.mark.parametrize("swap", [True, False])
def test_worker_requires_matching_guide_element(profile, monkeypatch, swap):
    async def fake(provider, frame, task, *, elements):
        assert task in ("Point to the blue button.", "Point to the green button.")
        assert elements["blue"][0] == (590 if swap else 90)
        return (750 if swap else 250), 300, 21, 22

    monkeypatch.setattr(turn, "infer", fake)
    assert asyncio.run(turn.run("blue", swap))["color"] == "blue"
    assert asyncio.run(turn.run("green", swap)) == {"error": "miss"}
    assert asyncio.run(turn.run("blue and green", swap)) == {"error": "target"}


@pytest.mark.parametrize(
    ("error", "kind"),
    [
        (ProviderError("sensitive", status=401), "auth"),
        (ProviderError("sensitive", status=500), "provider"),
        (TimeoutError("sensitive"), "timeout"),
        (ValueError("sensitive"), "invalid"),
        (OSError("sensitive"), "offline"),
    ],
)
def test_worker_never_echoes_provider_content(profile, monkeypatch, error, kind):
    async def fail(*args, **kwargs):
        raise error

    monkeypatch.setattr(turn, "infer", fail)
    assert asyncio.run(turn.run("blue", False)) == {"error": kind}
