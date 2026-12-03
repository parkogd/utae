"""pytest 公共夹具与测试音频生成工具。"""

from __future__ import annotations

import math
import struct
import wave
from pathlib import Path

import pytest


def write_sine_wav(path: Path, *, duration_sec: float = 2.0, sample_rate: int = 44100, freq: float = 440.0) -> Path:
    """用标准库 wave 生成可重复的双声道测试 WAV 文件（不依赖外部资源）。"""
    path.parent.mkdir(parents=True, exist_ok=True)
    num_frames = int(duration_sec * sample_rate)
    with wave.open(str(path), "wb") as wf:
        wf.setnchannels(2)
        wf.setsampwidth(2)
        wf.setframerate(sample_rate)
        frames = bytearray()
        for i in range(num_frames):
            t = i / sample_rate
            left = int(12000 * math.sin(2.0 * math.pi * freq * t))
            right = int(12000 * math.sin(2.0 * math.pi * (freq * 1.25) * t))
            frames.extend(struct.pack("<hh", left, right))
        wf.writeframes(bytes(frames))
    return path


@pytest.fixture
def sample_wav(tmp_path: Path) -> Path:
    return write_sine_wav(tmp_path / "sample.wav", duration_sec=2.0)
