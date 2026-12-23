"""Process-local Silero VAD for the Mac client. No capture, files or network.

stdin is 32 ms frames of PCM16LE at 24 kHz. stdout is one ready byte after
a model self-check, then exactly one binary classification per input frame.
The Swift parent alone retains the utterance and decides when it ends.
"""

from __future__ import annotations

import hashlib
import sys
from importlib.metadata import distribution
from typing import BinaryIO

FRAME_BYTES = 768 * 2
MODEL_SHA256 = "1a153a22f4509e292a94e67d6f9b85e8deb25b4988682b7e174c65279d8788e3"


def model_bytes() -> bytes:
    # Importing silero_vad itself would load torch. Only use its bundled graph.
    package = distribution("silero-vad")
    if package.version != "6.2.1":
        raise RuntimeError("Unsupported Silero package")
    graph = package.locate_file("silero_vad/data/silero_vad.onnx").read_bytes()
    if hashlib.sha256(graph).hexdigest() != MODEL_SHA256:
        raise RuntimeError("Unexpected Silero graph")
    return graph


class Silero:
    """One recurrent state and one sample-rate converter per listening session."""

    def __init__(self) -> None:
        import numpy as np
        import onnxruntime as ort

        options = ort.SessionOptions()
        options.inter_op_num_threads = 1
        options.intra_op_num_threads = 1
        self.session = ort.InferenceSession(model_bytes(), options, providers=["CPUExecutionProvider"])
        self.rate = np.array(16_000, dtype=np.int64)
        self.context = np.zeros((1, 576), dtype=np.float32)  # 64 history + 512 new samples
        self.state = np.zeros((2, 1, 128), dtype=np.float32)
        # 24 -> 48 -> 16 kHz. A 7 kHz low-pass filter suppresses images and
        # aliasing. Retain the taps' history and phase across every 32 ms block.
        kernel = np.sinc((np.arange(63) - 31) * (14_000 / 48_000)) * np.hamming(63)
        self.kernel = (kernel * (2.0 / kernel.sum())).astype(np.float32)
        self.pcm = np.zeros(62 + 1536, dtype=np.float32)
        self.speaking = False

    def classify(self, block: bytes) -> bool:
        import numpy as np

        if len(block) != FRAME_BYTES:
            raise ValueError("Truncated PCM frame")
        self.pcm[62::2] = np.frombuffer(block, dtype="<i2") / 32768.0
        self.context[0, 64:] = np.convolve(self.pcm, self.kernel, mode="valid")[::3]
        self.pcm[:62] = self.pcm[-62:]
        probability, self.state = self.session.run(None, {"input": self.context, "state": self.state, "sr": self.rate})
        self.context[0, :64] = self.context[0, -64:]
        value = float(probability.item())
        if not 0 <= value <= 1:
            raise ValueError("Invalid speech probability")
        self.speaking = value >= (0.35 if self.speaking else 0.50)
        return self.speaking

    def check(self) -> None:
        if self.classify(bytes(FRAME_BYTES)):
            raise RuntimeError("Silence self-check failed")
        self.state.fill(0)
        self.context.fill(0)
        self.pcm.fill(0)


def serve(source: BinaryIO, sink: BinaryIO) -> None:
    detector = Silero()
    detector.check()
    sink.write(b"R")
    sink.flush()
    while block := source.read(FRAME_BYTES):
        sink.write(b"1" if detector.classify(block) else b"0")
        sink.flush()


if __name__ == "__main__":
    try:
        serve(sys.stdin.buffer, sys.stdout.buffer)
    except Exception:
        # The parent treats a missing handshake or a short result as a closed
        # gate. Do not send errors, audio or diagnostic strings over this pipe.
        sys.exit(1)
