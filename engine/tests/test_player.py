import numpy as np
import pytest
import soundfile

from discostems import player
from discostems.player import RATE, Mixer


def track(value, seconds=8):
    return np.full((seconds * RATE, 2), value, np.int16)


def test_switching_keeps_the_position_and_fades():
    m = Mixer(1.0)
    assert not m.block(100).any()
    m.add("drums", track(8192))
    m.add("bass", track(-4096))
    assert m.position == 2 * RATE           # a quarter in, because the song is short
    m.wanted = frozenset(["drums"])
    first = m.block(1000)
    assert first[0, 0] == 0 and first[-1, 0] == pytest.approx(0.25, abs=1e-3)
    assert m.block(1000)[:, 0] == pytest.approx(0.25, abs=1e-3)
    m.wanted = frozenset(["bass"])
    change = m.block(1000)
    assert np.abs(np.diff(change[:, 0])).max() < 0.001      # no jump, so no click
    assert m.block(10)[0, 0] == pytest.approx(-0.125, abs=1e-3) and m.position == 2 * RATE + 3010
    m.wanted = frozenset(["drums", "bass"])
    m.block(1000)
    assert m.block(10)[0, 0] == pytest.approx(0.125, abs=1e-3)


def test_seek_and_end_of_song():
    m = Mixer(0.5)
    m.add("mix", track(16384))
    m.add("piano", track(16384, seconds=3))     # shorter than the song
    m.wanted = frozenset(["piano"])
    m.block(10)
    m.seek(-100)
    assert m.position == 0 and m.block(10)[0, 0] == pytest.approx(0.25, abs=1e-3)
    m.seek(5)
    assert not m.block(10).any()
    m.wanted = frozenset()
    m.block(10)
    stopped = m.position
    assert not m.block(10).any() and m.position == stopped      # nothing ticked: paused
    m.wanted = frozenset(["piano"])
    m.block(10)
    m.seek(3)                                   # past the end: starts again
    assert m.block(10)[0, 0] == pytest.approx(0.25, abs=1e-3)


def test_loads_any_rate_and_mono(tmp_path):
    t = np.arange(48000) / 48000
    soundfile.write(tmp_path / "a.wav", 0.5 * np.sin(2 * np.pi * 440 * t), 48000)
    a = player.load_track(tmp_path / "a.wav")
    assert a.dtype == np.int16 and a.shape == (RATE, 2) and np.abs(a).max() == pytest.approx(16384, rel=0.02)


def test_follows_the_file_until_the_mod_is_gone(tmp_path, capsys):
    for name in ("drums", "bass", "song"):
        soundfile.write(tmp_path / f"{name}.flac", np.full((RATE, 2), 0.25), RATE)
    (tmp_path / "stems").mkdir()
    for name in ("drums", "bass"):
        (tmp_path / f"{name}.flac").rename(tmp_path / "stems" / f"{name}.flac")
    file, m, now, seen = tmp_path / "listen.txt", Mixer(1), [0.0], []

    def write(own="7", beat=1, keys="drums", jump=0, end="end"):
        file.write_text("\t".join([own, str(beat), keys, str(jump), str(tmp_path / "song.flac"), str(tmp_path / "stems"), end]), encoding="utf-8")

    def sleep(_):
        import time
        time.sleep(0.01)
        now[0] += 0.25
        seen.append((now[0], m.wanted, set(m.tracks)))
        if now[0] == 2:
            write(beat=2, keys="", end="")          # half written: ignored
        if now[0] == 3:
            write(beat=3, keys="drums+bass", jump=15)

    write()
    player.follow(file, "7", m, clock=lambda: now[0], sleep=sleep)
    assert "stopped responding" in capsys.readouterr().out
    assert 8 <= now[0] <= 9                          # five seconds after the last change
    assert seen[8][1] == {"drums"} and seen[-1][1] == {"drums", "bass"}
    assert seen[-1][2] == {"drums", "bass", "mix"}
    for other in (lambda: write(own="8"), lambda: file.write_text("off")):
        now[0] = 0
        other()
        player.follow(file, "7", m, clock=lambda: now[0], sleep=sleep)
        assert capsys.readouterr().out == ""
        assert now[0] == 0                              # another player has taken over
