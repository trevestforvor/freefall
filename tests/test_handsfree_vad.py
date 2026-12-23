"""The VAD child handles synthesized samples only. No microphone or IPC server."""

from __future__ import annotations

import io
import subprocess
import sys
from importlib.metadata import PackageNotFoundError
from pathlib import Path

import pytest

from freefall import handsfree_vad as vad


def _require_runtime() -> None:
    pytest.importorskip("numpy")
    pytest.importorskip("onnxruntime")
    try:
        vad.distribution("silero-vad")
    except PackageNotFoundError:
        pytest.skip("The local speech detector is an optional Mac extra")


def test_process_protocol_and_cold_start(monkeypatch):
    frames = []

    class Detector:
        def check(self):
            frames.append("ready")

        def classify(self, block):
            frames.append(block)
            return bool(block[0])

    monkeypatch.setattr(vad, "Silero", Detector)
    quiet = bytes(vad.FRAME_BYTES)
    speech = b"\x01" * vad.FRAME_BYTES
    reply = io.BytesIO()
    vad.serve(io.BytesIO(quiet + speech + quiet), reply)
    assert frames == ["ready", quiet, speech, quiet]
    assert reply.getvalue() == b"R010"


def test_rejects_substituted_graph_or_wheel(tmp_path, monkeypatch):
    class FakeDistribution:
        version = "6.2.1"

        @staticmethod
        def locate_file(name):
            return tmp_path / Path(name).name

    monkeypatch.setattr(vad, "distribution", lambda _name: FakeDistribution())
    (tmp_path / "silero_vad.onnx").write_bytes(b"invalid")
    with pytest.raises(RuntimeError, match="graph"):
        vad.model_bytes()
    FakeDistribution.version = "0.0.1"
    with pytest.raises(RuntimeError, match="package"):
        vad.model_bytes()


def test_real_silero_keeps_context_across_frames_and_discards_truncation():
    _require_runtime()
    import numpy as np

    detector = vad.Silero()
    detector.check()
    assert not detector.classify(bytes(vad.FRAME_BYTES))
    block = np.full(vad.FRAME_BYTES // 2, 16_384, dtype="<i2").tobytes()
    detector.classify(block)
    assert np.allclose(detector.context[0, :64], 0.5, atol=0.002)
    detector.classify(block)
    # The resampler must not insert silence or restart at 32 ms boundaries.
    assert np.allclose(detector.context, 0.5, atol=0.002)
    with pytest.raises(ValueError, match="Truncated"):
        detector.classify(block[:-1])


@pytest.mark.parametrize("tail,code", [(b"", 0), (b"\x01", 1)])
def test_real_child_has_a_bounded_protocol_and_exits_at_eof(tail, code):
    _require_runtime()
    result = subprocess.run(
        [sys.executable, "-I", vad.__file__],
        input=bytes(vad.FRAME_BYTES * 4) + tail,
        capture_output=True,
        timeout=15,
    )
    assert result.stdout == b"R0000"
    assert result.returncode == code
