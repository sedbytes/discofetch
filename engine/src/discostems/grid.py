"""Turn detected beat times into the beat grid the game uses: a BPM, a beat offset, and tempo sections.

The detector reports beats on a 20 ms frame grid and misses or invents some, so nothing here
averages gaps between neighbouring beats. Every number comes from a fit over the whole song.
"""

from __future__ import annotations

from dataclasses import dataclass

import numpy as np

ON_GRID_SEC = 0.045        # a beat this close to a grid line counts as on the grid
MIN_BEATS = 8
GAME_MIN_BPM = 85.0             # the game's own analysis doubles anything slower (84 -> 168, 86 -> 86)
MIN_SECTION_BEATS = 16
SECTION_COST = 0.004            # squared seconds: a new section must remove at least this much error
STRAY_COST = 0.06 ** 2          # the most one beat can count, so stray beats do not bend the grid


@dataclass
class Section:
    start: float    # seconds; always exactly on a beat of the section before it
    bpm: float


@dataclass
class Sectioned:
    """A grid whose tempo changes. bpm and offset_ms apply until the first section starts."""

    bpm: float
    offset_ms: int
    half_shift: int
    fit: float      # share of detected beats on this grid, comparable with Grid.fit
    sections: list[Section]


@dataclass
class Grid:
    bpm: float
    offset_ms: int              # first grid beat, 0 <= offset < one beat
    fit: float                  # share of detected beats that are on the grid
    coverage: float             # share of the song's grid beats where a beat was detected
    drift_ms: float             # worst smoothed distance between the beats and the single-BPM grid
    half_shift: int             # 0 or 1: which of the two half-tempo grids has the downbeats
    beats: int
    sectioned: Sectioned | None = None      # set when one BPM does not fit

    @property
    def score(self) -> float:
        """How much to trust this grid; used only to pre-select a row."""
        return self.fit * min(1.0, self.coverage / 0.6)


def _clean(times) -> np.ndarray:
    t = np.unique(np.asarray(times, dtype=float))
    return t[np.isfinite(t) & (t >= 0)]


def _typical_period(beats: np.ndarray) -> float:
    """Most common gap between beats; the median alone is thrown off when beats are often skipped."""
    gaps = np.diff(beats)
    gaps = gaps[(gaps > 0.2) & (gaps < 2.0)]
    if len(gaps) == 0:
        return 0.0
    width = 0.03
    counts = [(np.abs(gaps - g) <= width).sum() for g in gaps]
    centre = gaps[int(np.argmax(counts))]
    return float(gaps[np.abs(gaps - centre) <= width].mean())


def _phase_error(beats: np.ndarray, period, t0: float) -> np.ndarray:
    return (beats - t0 + period / 2) % period - period / 2


def _fit_constant(beats: np.ndarray, period: float) -> tuple[float, float]:
    """Best (period, t0) for one tempo: line the beats up on a circle, then refine with a line fit."""
    span = beats[-1] - beats[0]
    step = 0.1 * period * period / max(span, period)
    trial = np.arange(period * 0.96, period * 1.04, step)
    best, best_p = -1.0, period
    for chunk in np.array_split(trial, max(1, len(trial) // 512)):
        strength = np.abs(np.exp(2j * np.pi * beats[None, :] / chunk[:, None]).mean(axis=1))
        i = int(np.argmax(strength))
        if strength[i] > best:
            best, best_p = float(strength[i]), float(chunk[i])
    p = best_p
    t0 = float(np.angle(np.exp(2j * np.pi * beats / p).mean()) * p / (2 * np.pi))
    for limit in (0.15, 0.10, 0.08, 0.08):
        err = _phase_error(beats, p, t0)
        keep = np.abs(err) < limit * p
        if keep.sum() < MIN_BEATS:
            break
        k = np.round((beats[keep] - t0) / p)
        if np.ptp(k) < MIN_BEATS:
            break
        p, t0 = (float(v) for v in np.polyfit(k, beats[keep], 1))
    return p, t0


def _smooth(x: np.ndarray, n: int = 9) -> np.ndarray:
    if len(x) < n:
        return np.full_like(x, np.median(x)) if len(x) else x
    pad = n // 2
    windows = np.lib.stride_tricks.sliding_window_view(np.pad(x, pad, mode="edge"), n)
    return np.median(windows, axis=1)


def _index_beats(beats: np.ndarray, period: float) -> tuple[np.ndarray, np.ndarray]:
    """Number the beats while following the local tempo. Returns (index, time) without stray beats."""
    idx, kept = [0], [beats[0]]
    local, misses = period, 0
    for t in beats[1:]:
        steps = (t - kept[-1]) / local
        n = round(steps)
        # Allow more slack after a gap: the tempo may have moved while there were no beats.
        if n < 1 or abs(steps - n) > min(0.3, 0.2 + 0.01 * n):
            misses += 1
            if misses < 4:
                continue
            n = max(1, n)       # the beat really moved; follow it
        idx.append(idx[-1] + n)
        kept.append(t)
        misses = 0
        if n <= 4:
            local += 0.1 * ((kept[-1] - kept[-2]) / n - local)
            local = min(max(local, period * 0.8), period * 1.25)
    return np.array(idx, dtype=float), np.array(kept)


def _spline_fit(k: np.ndarray, t: np.ndarray, knots: np.ndarray, robust: bool) -> np.ndarray:
    """Least-squares times at the knots of a continuous piecewise-linear beat -> time curve."""
    design = np.zeros((len(k), len(knots)))
    seg = np.clip(np.searchsorted(knots, k, side="right") - 1, 0, len(knots) - 2)
    frac = (k - knots[seg]) / (knots[seg + 1] - knots[seg])
    rows = np.arange(len(k))
    design[rows, seg], design[rows, seg + 1] = 1 - frac, frac
    weight = np.ones(len(k))
    values = np.zeros(len(knots))
    for _ in range(4 if robust else 1):
        # The faint pull towards a straight line keeps a section with few beats well defined.
        bend = np.zeros((max(len(knots) - 2, 0), len(knots)))
        for i in range(len(knots) - 2):
            a, b = knots[i + 1] - knots[i], knots[i + 2] - knots[i + 1]
            bend[i, i:i + 3] = 1 / a, -1 / a - 1 / b, 1 / b
        lhs = np.vstack([design * weight[:, None], bend * 0.1])
        rhs = np.concatenate([t * weight, np.zeros(len(bend))])
        values = np.linalg.lstsq(lhs, rhs, rcond=None)[0]
        err = np.abs(design @ values - t)
        weight = np.sqrt(np.minimum(1.0, 0.02 / np.maximum(err, 1e-9)))
    return values


def _find_sections(beats: np.ndarray, downbeats: np.ndarray, period: float) -> Sectioned | None:
    """Follow a changing tempo. None if it does not change."""
    k, t = _index_beats(beats, period)
    first, last = k[0], k[-1]
    parity = _downbeat_parity(np.interp(downbeats, t, k), 0.0) if len(downbeats) else 0

    def fit(points, robust=False):
        kn = np.array(points)
        values = _spline_fit(k, t, kn, robust)
        raw = t - np.interp(k, kn, values)
        return values, float(np.minimum(np.square(raw), STRAY_COST).sum())

    knots = _best_boundaries(k, t, parity)
    cost = fit(knots)[1]
    for step in (8, 4, 2):      # the search used approximate times at the boundaries; settle them exactly
        for i in range(1, len(knots) - 1):
            for move in (-step, step):
                trial = knots[:i] + [knots[i] + move] + knots[i + 1:]
                if min(np.diff(trial)) < MIN_SECTION_BEATS:
                    continue
                c = fit(trial)[1]
                if c < cost:
                    knots, cost = trial, c
    for x in knots[1:-1]:       # drop boundaries that no longer earn their place
        fewer = [y for y in knots if y != x]
        c = fit(fewer)[1]
        if c < cost + SECTION_COST:
            knots, cost = fewer, c
    values = fit(knots, robust=True)[0]
    kn = np.array(knots)
    tempo = 60 * np.diff(kn) / np.diff(values)
    # Extend the first section back to the start of the song to get the beat offset.
    p0 = 60 / tempo[0]
    back = int(np.floor(values[0] / p0 + 1e-9))
    offset_ms = int(round((values[0] - back * p0) * 1000))
    sections = [Section(float(v), float(b)) for v, b in zip(values[1:-1], tempo[1:])]
    if not sections:
        return None
    # Distance of every detected beat, strays included, from the nearest beat of this grid.
    slot = np.clip(np.searchsorted(values, beats, side="right") - 1, 0, len(tempo) - 1)
    err = np.abs(_phase_error(beats - values[slot], 60 / tempo[slot], 0.0))
    return Sectioned(float(tempo[0]), offset_ms, int((parity + back) % 2), float((err <= ON_GRID_SEC).mean()), sections)


def _best_boundaries(k: np.ndarray, t: np.ndarray, parity: int) -> list[float]:
    """Section boundaries (as beat numbers) with the least total error plus a price per section.

    Dynamic programming over every even beat, so one boundary is never fixed at the expense of the rest.
    Boundaries share the downbeat's parity, so a half-tempo grid also has a beat on each of them.
    """
    first, last = k[0], k[-1]
    inner = np.arange(np.ceil((first - parity) / 2) * 2 + parity, last, 2)
    points = np.unique(np.concatenate([[first], inner, [last]]))
    period = (t[-1] - t[0]) / (last - first)
    # Time at each candidate: median of the few beats around it, moved to it with the average tempo.
    at = np.empty(len(points))
    for i, p in enumerate(points):
        near = np.argsort(np.abs(k - p))[:7]
        slope = np.polyfit(k[near], t[near], 1)[0] if np.ptp(k[near]) >= 4 else period
        at[i] = np.median(t[near] - (k[near] - p) * slope)
    best = np.full(len(points), np.inf)
    came = np.zeros(len(points), dtype=int)
    best[0] = 0.0
    for j in range(1, len(points)):
        for i in range(j):
            if points[j] - points[i] < MIN_SECTION_BEATS and not (i == 0 and j == len(points) - 1):
                break
            if best[i] >= best[j]:
                continue
            lo, hi = np.searchsorted(k, [points[i], points[j]])
            line = at[i] + (k[lo:hi] - points[i]) * (at[j] - at[i]) / (points[j] - points[i])
            cost = best[i] + SECTION_COST + np.minimum(np.square(t[lo:hi] - line), STRAY_COST).sum()
            if cost < best[j]:
                best[j], came[j] = cost, i
    path = [len(points) - 1]
    while path[-1] != 0:
        path.append(int(came[path[-1]]))
    return [float(points[i]) for i in reversed(path)]


def _downbeat_parity(index: np.ndarray, origin: float) -> int:
    """0 if most downbeats fall on even beats counted from origin, 1 if on odd beats."""
    if len(index) == 0:
        return 0
    odd = np.round(index - origin).astype(int) % 2
    return int(odd.mean() > 0.5)


def build_grid(beats, downbeats, duration: float) -> Grid | None:
    """None when there are too few beats to say anything."""
    beats, downbeats = _clean(beats), _clean(downbeats)
    if len(beats) < MIN_BEATS:
        return None
    rough = _typical_period(beats)
    if rough <= 0:
        return None
    period, t0 = _fit_constant(beats, rough)
    offset = t0 % period
    offset_ms = int(round(offset * 1000))
    if offset_ms >= period * 1000 - 0.5:    # rounding must not push it to a whole beat
        offset_ms = 0
        offset -= period
    err = _phase_error(beats, period, offset)
    on_grid = np.abs(err) <= ON_GRID_SEC
    slots = np.unique(np.round((beats[on_grid] - offset) / period))
    coverage = len(slots) / max(1.0, duration / period)
    drift = float(np.abs(_smooth(err)).max())
    grid = Grid(
        bpm=60 / period, offset_ms=offset_ms, fit=float(on_grid.mean()), coverage=float(min(1.0, coverage)),
        drift_ms=drift * 1000, beats=len(beats),
        half_shift=_downbeat_parity((downbeats - offset) / period, 0.0),
    )
    if grid.fit < 0.9 or drift > 0.030:
        sectioned = _find_sections(beats, downbeats, rough)
        if sectioned and sectioned.fit > grid.fit + 0.08:
            grid.sectioned = sectioned
    return _double_if_slow(grid)


def _double_if_slow(grid: Grid) -> Grid:
    """Use the octave the game would. Old beats stay on the grid; new ones go halfway between them."""
    if grid.bpm >= GAME_MIN_BPM:
        return grid
    for g in (grid, grid.sectioned):
        if g is None:
            continue
        g.bpm *= 2
        beat_ms = 60000 / g.bpm
        # Halving the doubled grid must give the original one back, so remember where its beats went.
        g.half_shift = int(g.offset_ms >= beat_ms - 0.5)
        if g.half_shift:
            g.offset_ms = max(0, int(round(g.offset_ms - beat_ms)))
    if grid.sectioned:
        for x in grid.sectioned.sections:
            x.bpm *= 2
    return grid
