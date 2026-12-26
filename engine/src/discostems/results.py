"""The tab-separated file the Lua mod reads. Lua has no JSON parser, so keep it one record per line.

    v     1
    song  <duration sec>  <model>
    best  <row key>
    row   <key> <bpm> <offset ms> <fit> <coverage> <drift ms> <half shift> <beats>
    var   <key> <bpm> <offset ms> <half shift> <fit>    tempo sections exist for this row ...
    sec   <key> <start sec> <bpm>                       ... and these are the later ones, in order
    none  <key>                                         no usable beat in this stem
"""

from __future__ import annotations

import os
from pathlib import Path

from .grid import Grid

VERSION = "1"


def row_lines(key: str, grid: Grid | None) -> list[str]:
    if grid is None:
        return [f"none\t{key}"]
    out = [f"row\t{key}\t{grid.bpm:.5f}\t{grid.offset_ms}\t{grid.fit:.3f}\t{grid.coverage:.3f}"
           f"\t{grid.drift_ms:.0f}\t{grid.half_shift}\t{grid.beats}"]
    if grid.sectioned:
        s = grid.sectioned
        out.append(f"var\t{key}\t{s.bpm:.5f}\t{s.offset_ms}\t{s.half_shift}\t{s.fit:.3f}")
        out += [f"sec\t{key}\t{x.start:.4f}\t{x.bpm:.5f}" for x in s.sections]
    return out


def read_blocks(path: Path) -> dict[str, list[str]]:
    """Existing rows by key, so a new combination can be added without redoing the others."""
    blocks: dict[str, list[str]] = {}
    if not path.exists():
        return blocks
    lines = path.read_text(encoding="utf-8").splitlines()
    if not lines or lines[0] != f"v\t{VERSION}":
        return blocks
    for line in lines:
        kind, _, rest = line.partition("\t")
        if kind in ("row", "var", "sec", "none"):
            blocks.setdefault(rest.split("\t")[0], []).append(line)
    return blocks


def _score(block: list[str]) -> float:
    f = block[0].split("\t")
    return float(f[4]) * min(1.0, float(f[5]) / 0.6) if f[0] == "row" else 0.0


def best_key(blocks: dict[str, list[str]]) -> str:
    """The row to pre-select: drums unless something else is clearly better."""
    if not blocks:
        return "mix"
    return max(blocks, key=lambda k: _score(blocks[k]) + {"drums": 0.05, "mix": 0.02}.get(k, 0.0))


def write(path: Path, duration: float, model: str, blocks: dict[str, list[str]]) -> None:
    lines = [f"v\t{VERSION}", f"song\t{duration:.3f}\t{model}", f"best\t{best_key(blocks)}"]
    for block in blocks.values():
        lines += block
    tmp = path.with_suffix(".tmp")
    tmp.write_text("\n".join(lines) + "\n", encoding="utf-8", newline="\n")
    os.replace(tmp, path)   # the mod polls for this file, so it must never see half of it
