"""Command line used by the DiscoFetch mod.

    discostems setup   --engine-dir DIR
    discostems analyze SONG --work DIR --engine-dir DIR [--combo drums+bass] [--device auto|cpu]
    discostems play    FILE --id ID [--volume 0.6]

analyze writes DIR/results.tsv. Progress goes to DIR/progress.txt as "<percent>\\t<text>", and a
failure to DIR/error.txt as one line. With --combo it only adds that row, reusing the stems in
DIR if they are still there and separating again if not.
"""

from __future__ import annotations

import argparse
import os
import subprocess
import sys
import traceback
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path


def _progress_writer(work: Path):
    def progress(text: str, percent: int) -> None:
        try:
            (work / "progress.txt").write_text(f"{percent}\t{text}", encoding="utf-8")
        except OSError:
            pass    # the mod may be reading it right now; the next update will do
    return progress


def _low_priority() -> None:
    if os.name == "nt":
        import ctypes

        kernel = ctypes.windll.kernel32
        kernel.GetCurrentProcess.restype = ctypes.c_void_p
        kernel.SetPriorityClass(ctypes.c_void_p(kernel.GetCurrentProcess()), 0x4000)    # BELOW_NORMAL


def analyze(args) -> None:
    from . import engine, results

    work: Path = args.work
    progress = _progress_writer(work)
    results_file = work / "results.tsv"
    progress("Loading the models", 1)
    blocks = results.read_blocks(results_file)
    wanted = args.combo.split("+") if args.combo else None
    have = [n for n in engine.STEM_ORDER if (work / f"{n}.flac").exists()]
    with ThreadPoolExecutor(max_workers=min(8, os.cpu_count() or 1)) as pool:
        # Reading the song and loading both models do not depend on each other. Neither does writing the
        # stems to disk, so the beat search starts on the ones in memory meanwhile.
        audio = pool.submit(engine.load_audio, args.song)
        import beat_this.inference      # noqa: F401  (loads torch; not safe to do from two threads at once)
        beat_model = pool.submit(engine.BeatTracker, args.engine_dir)
        stems, writes = {}, []
        if wanted is None or any(n not in have for n in wanted if n != "mix"):
            separator = pool.submit(engine.load_separator, args.engine_dir, args.model)
            mix, rate = audio.result()
            arrays, stem_rate, writes = engine.separate(separator.result(), mix, rate, work, pool, progress)
            del separator
            stems = {name: (data, stem_rate) for name, data in arrays.items()}
            have = list(stems)
        mix, rate = audio.result()
        _find_beats(args, progress, (mix, rate), stems, have, wanted, beat_model.result(), blocks, results_file)
        for w in writes:
            w.result()      # the stems must be on disk before the mod hears that we are done; raises if one failed


def _find_beats(args, progress, song, stems, have, wanted, tracker, blocks, results_file) -> None:
    from . import engine, results
    from .grid import build_grid

    mix, rate = song
    duration = len(mix) / rate
    if wanted:
        missing = [n for n in wanted if n not in have and n != "mix"]
        if missing:
            raise ValueError(f"no such stem: {', '.join(missing)}")
    progress("Finding the beat", 82)

    def load(name):
        return stems.get(name) or engine.load_audio(args.work / f"{name}.flac")

    def track(audio, sample_rate):
        beats, downbeats = tracker(audio, sample_rate)
        return build_grid(beats, downbeats, duration)

    if wanted:
        parts = [load(n) for n in wanted]
        length = min(len(a) for a, _ in parts)
        blocks[args.combo] = results.row_lines(args.combo, track(sum(a[:length] for a, _ in parts), parts[0][1]))
    else:
        blocks = {"mix": results.row_lines("mix", track(mix, rate))}
        for i, name in enumerate(have):
            progress(f"Finding the beat: {name}", 85 + 14 * i // len(have))
            blocks[name] = results.row_lines(name, track(*load(name)))
    results.write(results_file, duration, args.model, blocks)
    progress("Done", 100)


def setup(args) -> None:
    from . import engine
    import torch

    print(f"Downloading the stem model ({args.model})...")
    engine.load_separator(args.engine_dir, args.model)
    print("Downloading the beat model...")
    engine.BeatTracker(args.engine_dir)
    print("Ready. Running on: " + (torch.cuda.get_device_name(0) if torch.cuda.is_available() else "CPU (slow)"))


def main(argv: list[str] | None = None) -> int:
    argv = sys.argv[1:] if argv is None else argv
    parser = argparse.ArgumentParser(prog="discostems", description="Stem separation and per-stem beat grids for DiscoFetch")
    sub = parser.add_subparsers(dest="command", required=True)
    common = argparse.ArgumentParser(add_help=False)
    common.add_argument("--engine-dir", type=Path, default=Path.home() / ".discofetch")
    common.add_argument("--model", choices=["bs-roformer-sw", "htdemucs_ft"], default="bs-roformer-sw")
    common.add_argument("--device", choices=["auto", "cpu"], default="auto")
    sub.add_parser("setup", parents=[common])
    p = sub.add_parser("analyze", parents=[common])
    p.add_argument("song", type=Path)
    p.add_argument("--work", type=Path, required=True)
    p.add_argument("--combo", help="stems joined with +, e.g. drums+bass")
    listen = sub.add_parser("play", help="play what the panel asks for (see player.py)")
    listen.add_argument("file", type=Path)
    listen.add_argument("--id", required=True)
    listen.add_argument("--volume", type=float, default=0.6)
    args = parser.parse_args(argv)

    if args.command == "play":
        from .player import play

        play(args.file, args.id, args.volume)
        return 0
    if args.device == "cpu":
        os.environ["CUDA_VISIBLE_DEVICES"] = "-1"   # must be set before torch is imported
    if args.command == "setup":
        setup(args)
        return 0

    args.work.mkdir(parents=True, exist_ok=True)
    error_file = args.work / "error.txt"
    error_file.unlink(missing_ok=True)
    _low_priority()
    try:
        analyze(args)
        return 0
    except Exception as e:
        from .engine import is_out_of_memory

        if args.device == "auto" and is_out_of_memory(e):
            print("Not enough GPU memory; starting again on the CPU.", file=sys.stderr)
            _progress_writer(args.work)("GPU memory is full, using the CPU (slow)", 1)
            # A new process, because torch cannot let go of the GPU in this one.
            return subprocess.call([sys.executable, "-m", "discostems.cli", *argv, "--device", "cpu"])
        traceback.print_exc()
        error_file.write_text(" ".join(f"{type(e).__name__}: {e}".split())[:300], encoding="utf-8")
        return 1


if __name__ == "__main__":
    sys.exit(main())
