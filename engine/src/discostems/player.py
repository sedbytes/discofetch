"""Plays the stems of a song for the DiscoFetch panel.

The mod writes what should be heard to a small file about once a second and whenever it changes:

    id  counter  drums+bass  jump  song  stem folder  end       (tab-separated; jump: total seconds skipped)

The player follows that file. It stops when the file says just "off", when the id is no longer its own, or when the counter stops
changing, which means the game or the mod is gone. With nothing to play it waits at the same place.
Anything it prints is a problem: the mod shows it in the panel.
"""

from __future__ import annotations

import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import numpy as np

RATE = 44100
STALE_SECONDS = 5.0


def load_track(path: Path) -> np.ndarray:
    """16-bit stereo at RATE. Seven of these stay in memory at once, so not float."""
    import soundfile

    audio, rate = soundfile.read(str(path), dtype="float32", always_2d=True)
    audio = audio[:, :2] if audio.shape[1] > 1 else np.repeat(audio, 2, axis=1)
    if rate != RATE:
        import soxr

        audio = soxr.resample(audio, rate, RATE)
    return (np.clip(audio, -1, 1) * 32767).astype(np.int16)


class Mixer:
    """Any set of tracks, all at the same position in the song."""

    def __init__(self, volume: float):
        self.volume = volume
        self.tracks: dict[str, np.ndarray] = {}
        self.gains: dict[str, float] = {}
        self.wanted: frozenset[str] = frozenset()
        self.position: int | None = None

    def add(self, key: str, audio: np.ndarray) -> None:
        self.gains[key] = 0.0
        if self.position is None:       # skip the intro, where most stems are silent
            self.position = min(30 * RATE, len(audio) // 4)
        self.tracks[key] = audio

    def seek(self, seconds: float) -> None:
        if self.position is not None:
            self.position = max(0, self.position + int(seconds * RATE))

    def block(self, frames: int) -> np.ndarray:
        out = np.zeros((frames, 2), np.float32)
        tracks = list(self.tracks.items())
        if not tracks or self.position is None:
            return out
        if not any(self.gains[k] or k in self.wanted for k, _ in tracks):
            return out          # nothing ticked, or still loading: stay here
        length = max(len(a) for _, a in tracks)
        start = self.position % length
        for key, audio in tracks:
            old, new = self.gains[key], float(key in self.wanted)
            self.gains[key] = new
            if old == new == 0.0:
                continue
            part = audio[start:start + frames]
            fade = np.linspace(old, new, frames, dtype=np.float32)[:len(part), None]     # no clicks when switching
            out[:len(part)] += part * (fade / 32768)
        self.position = start + frames
        return np.clip(out * self.volume, -1, 1)


def read_state(file: Path) -> dict | None:
    try:
        parts = file.read_text(encoding="utf-8").rstrip("\r\n").split("\t")
    except (OSError, UnicodeDecodeError):
        return None
    if parts == ["off"]:
        return {"id": "off"}
    if len(parts) != 7 or parts[6] != "end":
        return None         # caught in the middle of being written
    return {"id": parts[0], "beat": parts[1], "keys": [k for k in parts[2].split("+") if k], "jump": float(parts[3]),
            "song": Path(parts[4]), "dir": Path(parts[5])}


def follow(file: Path, own_id: str, mixer: Mixer, clock=time.monotonic, sleep=time.sleep) -> None:
    replaced = False
    beat, seen, jump = None, clock(), 0.0
    loading: dict = {}
    with ThreadPoolExecutor(max_workers=3) as pool:
        while clock() - seen < STALE_SECONDS:
            state = read_state(file)
            if state:
                if state["id"] != own_id:
                    replaced = True
                    break
                if state["beat"] != beat:
                    beat, seen = state["beat"], clock()
                mixer.wanted = frozenset(state["keys"])
                mixer.seek(state["jump"] - jump)
                jump = state["jump"]
                # What was asked for first; the others follow, so that switching to them is instant.
                for key in state["keys"] + ["mix", *sorted(p.stem for p in state["dir"].glob("*.flac"))]:
                    if key not in loading:
                        path = state["song"] if key == "mix" else state["dir"] / f"{key}.flac"
                        loading[key] = pool.submit(load_track, path)
            for key, future in loading.items():
                if future is not None and future.done():
                    loading[key] = None
                    if future.exception():
                        print(f"cannot play {key}: {future.exception()}", flush=True)
                    else:
                        mixer.add(key, future.result())
            sleep(0.04)
        for future in loading.values():
            if future is not None:
                future.cancel()
    if not replaced:
        print("The game stopped responding, so the preview was ended.", flush=True)


def play(file: Path, own_id: str, volume: float) -> None:
    import sounddevice

    mixer = Mixer(volume)

    def callback(out, frames, *_):
        out[:] = mixer.block(frames)

    with sounddevice.OutputStream(samplerate=RATE, channels=2, dtype="float32", callback=callback):
        follow(file, own_id, mixer)
