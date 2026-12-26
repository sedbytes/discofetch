"""Model loading and inference. torch is imported lazily so --device cpu can hide the GPU first."""

from __future__ import annotations

import logging
from concurrent.futures import Executor, Future
from pathlib import Path
from typing import Callable

import numpy as np

MODELS = {"bs-roformer-sw": "BS-Roformer-SW.ckpt", "htdemucs_ft": "htdemucs_ft.yaml"}
STEM_ORDER = ["drums", "bass", "vocals", "guitar", "piano", "other"]
BEAT_MODEL = "final0"

Progress = Callable[[str, int], None]


def model_dirs(engine_dir: Path) -> tuple[Path, Path]:
    sep, beat = engine_dir / "models" / "separation", engine_dir / "models" / "beat"
    sep.mkdir(parents=True, exist_ok=True)
    beat.mkdir(parents=True, exist_ok=True)
    return sep, beat


def load_audio(path: Path) -> tuple[np.ndarray, int]:
    import soundfile

    audio, rate = soundfile.read(str(path), dtype="float32", always_2d=True)
    if len(audio) == 0:
        raise ValueError("the audio file is empty")
    if audio.shape[1] > 2:
        audio = audio[:, :2]
    return audio, rate


def is_out_of_memory(error: BaseException) -> bool:
    return "out of memory" in str(error).lower()


def _report_batches(progress: Progress, first: int, last: int) -> None:
    """audio-separator only shows progress as a console bar; turn that bar into our progress file."""
    from audio_separator.separator.architectures import mdxc_separator

    if not hasattr(mdxc_separator, "tqdm"):
        return

    def bar(items, *_, **__):
        items = list(items)
        for i, item in enumerate(items):
            progress("Separating stems", first + (last - first) * i // max(1, len(items)))
            yield item

    mdxc_separator.tqdm = bar


def load_separator(engine_dir: Path, model: str):
    import torch
    from audio_separator.separator import Separator

    # Half precision is about 40% faster on a GPU. The stems differ by -46 dB or less, far below
    # anything the beat detection could notice.
    half = model == "bs-roformer-sw" and torch.cuda.is_available()
    sep = Separator(log_level=logging.ERROR, model_file_dir=str(model_dirs(engine_dir)[0]),
                    output_dir=str(engine_dir), output_format="FLAC", use_native_fp16=half)
    sep.load_model(model_filename=MODELS[model])
    return sep


def separate(sep, audio: np.ndarray, rate: int, out_dir: Path, pool: Executor, progress: Progress) -> tuple[dict[str, np.ndarray], int, list[Future]]:
    """Return the stems, their sample rate, and the pending writes of one FLAC per stem into out_dir."""
    import gc

    import soundfile
    import torch

    _report_batches(progress, 5, 80)
    progress("Separating stems", 5)
    stems = {name.lower(): data for name, data in sep.separate_numpy(audio, rate).items()}
    out_dir.mkdir(parents=True, exist_ok=True)
    names = [n for n in STEM_ORDER if n in stems] + sorted(set(stems) - set(STEM_ORDER))
    stems = {name: np.clip(stems[name], -1, 1) for name in names}
    writes = [pool.submit(soundfile.write, str(out_dir / f"{n}.flac"), a, sep.sample_rate, subtype="PCM_16") for n, a in stems.items()]
    gc.collect()
    if torch.cuda.is_available():
        torch.cuda.empty_cache()
    return stems, sep.sample_rate, writes


class BeatTracker:
    def __init__(self, engine_dir: Path):
        import torch
        from beat_this.inference import Audio2Beats

        # torch.hub keeps downloads in its own folder; point it at ours so uninstalling is one delete.
        torch.hub.set_dir(str(model_dirs(engine_dir)[1]))
        self.track = Audio2Beats(checkpoint_path=BEAT_MODEL, device="cuda" if torch.cuda.is_available() else "cpu", dbn=False)

    def __call__(self, audio: np.ndarray, rate: int) -> tuple[np.ndarray, np.ndarray]:
        if float(np.abs(audio).max()) < 1e-3:
            return np.array([]), np.array([])       # silent stem, e.g. piano in a song without one
        return self.track(audio, rate)
