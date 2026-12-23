"""Opt-in, content-free health and dry-run checks. No screen or microphone access.

From the repo root, with Freefall installed:
    python scripts/check_handsfree.py --phonon --wav /path/to/synthetic-voice.wav --olares

The WAV is sent only to loopback. Switchboard receives only generated fixtures
and the planner prompt. The two checks run independently, even after a failure.
"""

from __future__ import annotations

import argparse
import asyncio
import json
import random
import time
import wave
from pathlib import Path

import httpx

from freefall.audio.stt import pcm_to_wav
from freefall.commands import COORDINATE_SPACES, coordinate_space
from freefall.handsfree_fixture import infer, make_fixture, target_at
from freefall.handsfree_profile import MODEL, olares_provider
from freefall.providers import ProviderError, _http

PHONON = "http://127.0.0.1:9877"
RATE = 16000


def _audio(path: Path | None) -> bytes:
    if path is None:
        return pcm_to_wav(bytes(2 * RATE), RATE)
    # Send only a bounded PCM payload, never the original filename or WAV metadata.
    if not path.is_file() or path.stat().st_size > 2_000_000:
        raise ValueError("invalid WAV file")
    with wave.open(str(path), "rb") as reader:
        if (reader.getnchannels(), reader.getsampwidth(), reader.getframerate()) != (1, 2, RATE):
            raise ValueError("expected mono PCM16 at 16 kHz")
        frames = reader.getnframes()
        if not 0 < frames <= 30 * RATE:
            raise ValueError("invalid duration")
        pcm = reader.readframes(frames)
        if len(pcm) != frames * 2:
            raise ValueError("truncated audio")
    return pcm_to_wav(pcm, RATE)


async def phonon(result: dict, wav: Path | None, synthetic: bool) -> None:
    result["stage"] = "health"
    async with httpx.AsyncClient(trust_env=False, follow_redirects=False, timeout=10) as client:
        start = time.monotonic()
        health = (await client.get(PHONON + "/health")).raise_for_status().json()
        result["health_ms"] = round((time.monotonic() - start) * 1000)
        if not isinstance(health, dict) or any(
            health.get(k) != v for k, v in {"status": "ok", "model": "phonon-2", "profile": "five-value-25-en"}.items()
        ):
            raise ValueError("unexpected speech service")
        endpoints = health.get("endpoints")
        result["stream_advertised"] = isinstance(endpoints, list) and "/v1/audio/stream" in endpoints
        if wav is None and not synthetic:
            return
        result["stage"] = "wav"
        payload = _audio(wav)
        result["stage"] = "transcription"
        start = time.monotonic()
        response = await client.post(
            PHONON + "/v1/audio/transcriptions",
            data={"model": "phonon-2", "response_format": "json"},
            files={"file": ("fixture.wav", payload, "audio/wav")},
        )
        result["transcription_ms"] = round((time.monotonic() - start) * 1000)
        data = response.raise_for_status().json()
        if not isinstance(data, dict) or not isinstance(data.get("text"), str):
            raise ValueError("missing transcript")
        result["nonempty"] = bool(data["text"].strip())
        if wav is not None and not result["nonempty"]:
            raise ValueError("empty speech transcript")


def trial_cases(trials: int, seed: int):
    """Vary placement independently. Every four cases cover both colors on each side."""
    rng = random.Random(seed)
    layouts = [(color, swap) for color in ("blue", "green") for swap in (False, True)]
    for i in range(trials):
        if i % 4 == 0:
            rng.shuffle(layouts)
        target, swap = layouts[i % 4]
        frame, boxes = make_fixture(swap=swap, rng=rng)
        yield frame, boxes, target


async def olares(result: dict, trials: int, seed: int | None, space: str | None, elements: bool) -> None:
    result["stage"] = "profile"
    provider = olares_provider()
    if not provider.strict_sse or provider.model != MODEL or provider.headers().get("x-smart-cloud") != "off":
        raise ValueError("incorrect provider")
    if seed is None:
        seed = random.SystemRandom().getrandbits(32)
    space = coordinate_space(provider, space)
    results = []
    required = 19 if trials == 20 else trials
    result.update(
        stage="vision", seed=seed, space="elements" if elements else space, trials=results, hits=0, required=required
    )
    try:
        for frame, boxes, target in trial_cases(trials, seed):
            start = time.monotonic()
            async with asyncio.timeout(90):
                if elements:
                    x, y, first, command = await infer(
                        provider, frame, f"Point to the {target} button.", elements=boxes
                    )
                else:
                    x, y, first, command = await infer(provider, frame, f"Click the {target} button.", space=space)
            actual = target_at(boxes, x, y)
            row = {
                "hit": actual == target,
                "first_token_ms": first,
                "command_ms": command,
                "total_ms": round((time.monotonic() - start) * 1000),
            }
            if actual == target:
                result["hits"] += 1
            else:
                row["miss"] = "outside" if actual is None else "wrong_target"
            results.append(row)
    finally:
        await _http.aclose_all()
    if result["hits"] < required:
        result["stage"] = "target"
        raise ValueError("missed target")


async def _check(operation, *args) -> dict:
    # Responses, exceptions, URLs, file paths and text can contain sensitive data.
    # Report only the failing stage and a bounded vocabulary of diagnostics.
    result = {"ok": False}
    try:
        await operation(result, *args)
    except httpx.HTTPStatusError as exc:
        result["http_status"] = exc.response.status_code
    except ProviderError as exc:
        result["error"] = "provider"
        if exc.status is not None:
            result["http_status"] = exc.status
    except (TimeoutError, httpx.TimeoutException):
        result["error"] = "timeout"
    except httpx.RequestError:
        result["error"] = "transport"
    except (ValueError, OSError, EOFError, wave.Error):
        result["error"] = "invalid_data"
    except Exception:
        result["error"] = "unexpected"
    else:
        result.pop("stage")
        result["ok"] = True
    return result


async def run(args: argparse.Namespace) -> dict:
    report = {}
    if args.phonon or args.wav is not None or args.synthetic_wav:
        report["phonon"] = await _check(phonon, args.wav, args.synthetic_wav)
    if args.olares:
        report["olares"] = await _check(olares, args.trials, args.seed, args.space, args.elements)
    return report


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--phonon", action="store_true", help="Check Phonon health on 127.0.0.1:9877.")
    audio = parser.add_mutually_exclusive_group()
    audio.add_argument("--wav", type=Path, help="Test synthetic speech, mono 16 kHz PCM16 WAV, up to 30 seconds.")
    audio.add_argument(
        "--synthetic-wav", action="store_true", help="Test the local WAV API with one second of silence."
    )
    parser.add_argument("--olares", action="store_true", help="Test a synthetic screen with the pinned Olares model.")
    parser.add_argument("--trials", type=int, default=1, help="Require every hit for 1–19 trials or 19/20 for 20.")
    parser.add_argument("--seed", type=int, help="Replay a reported seed for identical fixtures and target order.")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--space", choices=COORDINATE_SPACES, help="Override coordinate convention before testing.")
    mode.add_argument("--elements", action="store_true", help="Use Guide pointing with two unnamed button IDs.")
    args = parser.parse_args(argv)
    if not (args.phonon or args.wav or args.synthetic_wav or args.olares):
        parser.error("Choose --phonon, --wav, --synthetic-wav or --olares.")
    if not 1 <= args.trials <= 20:
        parser.error("Use --trials 1..20.")
    if not args.olares and (args.trials != 1 or args.seed is not None or args.space is not None or args.elements):
        parser.error("Use --trials, --seed, --space and --elements with --olares.")
    report = asyncio.run(run(args))
    print(json.dumps(report, sort_keys=True))
    return 0 if all(check["ok"] for check in report.values()) else 1


if __name__ == "__main__":
    raise SystemExit(main())
