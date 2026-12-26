import numpy as np
import pytest

from discostems.grid import build_grid
from discostems.results import best_key, read_blocks, row_lines, write


def detected(times, rng=None, drop=0.0, jitter=0.0, extra=0):
    """Beats as the detector reports them: on 20 ms frames, some missing, some invented."""
    rng = rng or np.random.default_rng(0)
    t = np.asarray(times)
    t = t[rng.random(len(t)) >= drop] + 0
    t = t + rng.normal(0, jitter, len(t))
    t = np.concatenate([t, rng.uniform(0, times[-1], extra)])
    return np.unique(np.round(np.sort(t) * 50) / 50)


def circular_ms(a, b, period_ms):
    return abs((a - b + period_ms / 2) % period_ms - period_ms / 2)


@pytest.mark.parametrize("bpm,offset", [(200, 0.1), (87.3, 0.012), (100, 0.2), (123.47668, 0.477), (174.02, 0.33), (128, 0.0)])
@pytest.mark.parametrize("drop,jitter,extra", [(0, 0, 0), (0.3, 0.008, 15)])
def test_constant_tempo(bpm, offset, drop, jitter, extra):
    period = 60 / bpm
    beats = np.arange(offset, 230, period)
    g = build_grid(detected(beats, drop=drop, jitter=jitter, extra=extra), beats[::4], 230)
    assert g.bpm == pytest.approx(bpm, abs=0.03)
    assert circular_ms(g.offset_ms, offset * 1000, period * 1000) <= 6
    assert 0 <= g.offset_ms < period * 1000
    # The last beat of the song is still on the grid, which is what the player notices.
    k = round((beats[-1] - g.offset_ms / 1000) * g.bpm / 60)
    assert abs(g.offset_ms / 1000 + k * 60 / g.bpm - beats[-1]) < 0.02


def test_long_silence_does_not_lose_the_grid():
    beats = np.arange(0.31, 240, 0.5)
    beats = beats[(beats < 60) | (beats > 111)]
    g = build_grid(detected(beats), beats[::4], 240)
    assert g.bpm == pytest.approx(120, abs=0.02)
    assert g.fit > 0.95 and 0.7 < g.coverage < 0.85


@pytest.mark.parametrize("first_downbeat", [0, 1])
def test_half_shift_follows_downbeats(first_downbeat):
    beats = np.arange(0.25, 120, 0.5)
    g = build_grid(detected(beats), beats[first_downbeat::4], 120)
    assert g.half_shift == first_downbeat
    assert g.sectioned is None


def curve(segments, start, end):
    """segments: (bpm, number of beats)"""
    t, out = start, []
    for bpm, n in segments:
        for _ in range(n):
            if t >= end:
                return np.array(out)
            out.append(t)
            t += 60 / bpm
    return np.array(out)


def grid_times(s, end):
    """What the game plays for a sectioned grid."""
    marks = [(s.offset_ms / 1000, s.bpm)] + [(x.start, x.bpm) for x in s.sections] + [(end, 1)]
    out = []
    for (a, bpm), (b, _) in zip(marks, marks[1:]):
        n = round((b - a) * bpm / 60)
        out += [a + i * 60 / bpm for i in range(max(n, 0))]
    return np.array(out)


@pytest.mark.parametrize("segments", [
    [(120, 160), (126, 400)],
    [(98, 128), (104, 128), (99, 300)],
    [(120 + 0.03 * i, 8) for i in range(60)],       # a drummer slowly speeding up
])
def test_tempo_sections(segments):
    beats = curve(segments, 0.4, 235)
    g = build_grid(detected(beats, jitter=0.006, drop=0.1), beats[::4], 240)
    s = g.sectioned
    assert s is not None
    played = grid_times(s, beats[-1])
    err = np.array([np.abs(beats - p).min() for p in played])
    assert np.percentile(err, 95) < 0.03
    # Every section starts on a beat of the one before it, an even number of beats from a downbeat.
    marks = [(s.offset_ms / 1000 + s.half_shift * 60 / s.bpm, s.bpm)] + [(x.start, x.bpm) for x in s.sections]
    for (a, bpm), (b, _) in zip(marks, marks[1:]):
        n = (b - a) * bpm / 60
        assert n == pytest.approx(round(n), abs=0.01)
        assert round(n) % 2 == 0


def test_steady_song_gets_no_sections():
    beats = np.arange(0.2, 200, 60 / 128)
    assert build_grid(detected(beats, jitter=0.008, drop=0.1), beats[::4], 200).sectioned is None


@pytest.mark.parametrize("offset", [0.05, 0.6])
def test_slow_songs_are_doubled_like_the_game_does(offset):
    beats = np.arange(offset, 200, 60 / 72)
    g = build_grid(detected(beats), beats[::4], 200)
    assert g.bpm == pytest.approx(144, abs=0.03)
    beat = 60 / g.bpm
    assert 0 <= g.offset_ms / 1000 < beat
    # Halving again, with the reported shift, lands on the original beats.
    assert circular_ms(g.offset_ms + g.half_shift * beat * 1000, offset * 1000, 2 * beat * 1000) <= 6


def test_too_few_beats():
    assert build_grid([1, 2, 3], [], 100) is None
    assert build_grid([], [], 100) is None


def test_random_beats_score_low():
    rng = np.random.default_rng(3)
    g = build_grid(np.sort(rng.uniform(0, 200, 300)), [], 200)
    assert g is None or g.score < 0.6


def test_results_round_trip(tmp_path):
    beats = np.arange(0.2, 200, 0.5)
    f = tmp_path / "results.tsv"
    blocks = {"mix": row_lines("mix", build_grid(beats, beats[::4], 200)), "vocals": row_lines("vocals", None)}
    write(f, 200, "m", blocks)
    assert read_blocks(f) == blocks
    assert best_key(blocks) == "mix"
    assert "\r" not in f.read_bytes().decode()
    f.write_text("v\t99\nrow\tmix\n")
    assert read_blocks(f) == {}
