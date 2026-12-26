"""Runs the mod's stems.lua outside the game (Lua 5.4, the version UE4SS embeds)."""

import subprocess
import sys
from pathlib import Path

import numpy as np
import pytest

from discostems.grid import build_grid
from discostems.results import row_lines, write

lua54 = pytest.importorskip("lupa.lua54")
SCRIPTS = Path(__file__).resolve().parents[2] / "DiscoFetch" / "Scripts"


@pytest.fixture
def S(tmp_path):
    lua = lua54.LuaRuntime()
    mod = lua.execute(f"return dofile([[{SCRIPTS / 'stems.lua'}]])")
    ran = []
    cfg = lua.table(engineDir=str(tmp_path / "engine"), stemModel="bs-roformer-sw", stemDevice="auto")
    mod.init(cfg, str(tmp_path), lambda bat: ran.append(bat))
    (tmp_path / "stems").mkdir()
    return mod, lua, ran, tmp_path


@pytest.mark.parametrize("name", ["main.lua", "ui.lua", "stems.lua", "picker.lua", "jobs.lua"])
def test_scripts_compile(name):
    fn = lua54.LuaRuntime().eval("function(p) return loadfile(p) end")(str(SCRIPTS / name))
    assert callable(fn[0] if isinstance(fn, tuple) else fn), fn


def results(tmp_path, beats, downbeats, duration=240.0, key="drums"):
    d = tmp_path / "stems" / "song"
    d.mkdir(exist_ok=True)
    grid = build_grid(beats, downbeats, duration)
    write(d / "results.tsv", duration, "m", {key: row_lines(key, grid), "piano": row_lines("piano", None)})
    return str(d), grid


def played(g, end):
    marks = [(g.offset / 1000, g.tempo)] + [(s.start, s.tempo) for s in g.sections.values()] + [(end, 60)]
    out = []
    for (a, bpm), (b, _) in zip(marks, marks[1:]):
        out += [a + i * 60 / bpm for i in range(max(0, round((b - a) * bpm / 60)))]
    return np.array(out)


def distance(points, targets):
    return np.array([np.abs(targets - p).min() for p in points])


@pytest.mark.parametrize("offset", [0.03, 0.41])
@pytest.mark.parametrize("first_downbeat", [0, 1])
def test_half_and_double_stay_in_sync(S, offset, first_downbeat):
    mod, lua, _, tmp = S
    beats = np.arange(offset, 235, 60 / 124.3)
    d, _ = results(tmp, beats, beats[first_downbeat::4])
    row = mod.results(d).rows["drums"]

    normal = mod.grid(row, lua.table(factor=1))
    assert distance(played(normal, beats[-1]), beats).max() < 0.004

    half = mod.grid(row, lua.table(factor=0.5))
    assert half.tempo == pytest.approx(normal.tempo / 2)
    assert 0 <= half.offset < 60000 / half.tempo
    assert distance(played(half, beats[-1]), beats[first_downbeat::2]).max() < 0.004

    other = mod.grid(row, lua.table(factor=0.5, shift=True))
    assert distance(played(other, beats[-1])[1:], beats[1 - first_downbeat::2]).max() < 0.004

    double = mod.grid(row, lua.table(factor=2))
    assert 0 <= double.offset < 60000 / double.tempo
    assert distance(beats[:-1], played(double, beats[-1])).max() < 0.004


@pytest.mark.parametrize("shift", [False, True])
@pytest.mark.parametrize("factor", [0.5, 1, 2])
def test_sections_stay_continuous(S, factor, shift):
    mod, lua, _, tmp = S
    t, beats = 0.4, []
    for bpm, n in [(120, 128), (125, 96), (118, 240)]:
        for _ in range(n):
            beats.append(t)
            t += 60 / bpm
    beats = np.array(beats)
    d, grid = results(tmp, np.round(beats * 50) / 50, beats[::4])
    assert grid.sectioned
    g = mod.grid(mod.results(d).rows["drums"], lua.table(factor=factor, sections=True, shift=shift))
    marks = [(g.offset / 1000, g.tempo)] + [(s.start, s.tempo) for s in g.sections.values()]
    assert 3 <= len(marks) <= 4      # a short extra section near a change is harmless
    for (a, bpm), (b, _) in zip(marks, marks[1:]):
        n = (b - a) * bpm / 60
        assert n == pytest.approx(round(n), abs=0.01)   # each section starts on a beat of the last one
    if not shift:
        p = played(g, beats[-1])
        err = distance(p, beats) if factor < 2 else distance(beats[:-1], p)
        assert np.percentile(err, 95) < 0.025


@pytest.mark.parametrize("shift", [False, True])
@pytest.mark.parametrize("factor,base", [(0.25, 220), (4, 62)])
def test_quarter_and_quadruple_stay_in_sync(S, factor, base, shift):
    """At x1/4 a section can start between two remaining beats; the grid must still only use real beats."""
    mod, lua, _, tmp = S
    # Sections of 2 mod 4 beats are the hard case. Written by hand: the engine would double 62 BPM.
    t, beats, marks = 0.2, [], []
    for bpm, n in [(base, 130), (base * 1.02, 98), (base * 0.99, 162), (base * 1.01, 120)]:
        marks.append((t, bpm))
        beats += [t + i * 60 / bpm for i in range(n)]
        t += n * 60 / bpm
    beats = np.array(beats)
    row = lua.eval("function() return { key='drums', tempo=1, offset=0, halfShift=0, var={ halfShift=0, sections={} } } end")()
    row["var"].tempo, row["var"].offset = marks[0][1], marks[0][0] * 1000
    for i, (start, bpm) in enumerate(marks[1:], 1):
        row["var"].sections[i] = lua.table(start=start, tempo=bpm)
    g = mod.grid(row, lua.table(factor=factor, sections=True, shift=shift))
    p = played(g, beats[-1])
    if factor < 1:
        # The beat interval that spans a tempo change is an average, so beats next to it are slightly off ...
        assert distance(p, beats).max() < 0.025 and np.median(distance(p, beats)) < 0.008
        assert np.diff(p).max() < 1.05 * 60 / (base * 0.99 * factor)        # no beat is skipped
        # ... but that never carries over: every section starts on a real beat.
        assert distance([s.start for s in g.sections.values()], beats).max() < 0.001
    elif not shift:
        assert distance(beats[:-1], p).max() < 0.004
    ends = [(g.offset / 1000, g.tempo)] + [(s.start, s.tempo) for s in g.sections.values()]
    for (a, bpm), (b, _) in zip(ends, ends[1:]):
        n = (b - a) * bpm / 60
        assert n == pytest.approx(round(n), abs=0.01)
    for (_, bpm), (_, true) in zip(ends, marks):
        assert bpm == pytest.approx(true * factor, rel=0.01)


def test_limits_and_empty_stems(S):
    mod, lua, _, tmp = S
    beats = np.arange(0.1, 235, 60 / 90)
    d, _ = results(tmp, beats, beats[::4])
    r = mod.results(d)
    assert mod.grid(r.rows["drums"], lua.table(factor=0.5)) == (None, "the game cannot go below 50 BPM", "low")
    assert mod.grid(r.rows["drums"], lua.table(factor=4))[2] == "high"
    assert mod.grid(r.rows["piano"], lua.table(factor=1))[0] is None
    assert r.best == "drums"
    assert mod.results(str(tmp / "nowhere")) is None
    assert r.model == "m" and mod.cached(d) is None     # made with another model than the configured one


def test_start_and_poll(S):
    mod, _, ran, tmp = S
    assert not mod.available()
    exe = tmp / "engine" / "env" / "Scripts" / "python.exe"
    exe.parent.mkdir(parents=True)
    exe.touch()
    assert mod.available()
    d = tmp / "stems" / "a b"
    d.mkdir()
    (d / "finished.txt").write_text("0")        # left over from an earlier run
    assert mod.start(str(d), "C:\\Music\\100% Söng & co.flac", "drums+bass")
    text = Path(ran[0]).read_bytes().decode("utf-8")
    assert '"C:\\Music\\100%% Söng & co.flac"' in text and "--combo drums+bass" in text
    assert mod.poll(str(d))[0] == "running"
    (d / "progress.txt").write_text("42\tSeparating stems")
    assert mod.poll(str(d)) == ("running", 42, "Separating stems")
    (d / "error.txt").write_text("ValueError: no")
    (d / "finished.txt").write_text("1\r\n")
    assert mod.poll(str(d)) == ("failed", "ValueError: no")
    (d / "error.txt").unlink()
    assert mod.poll(str(d))[0] == "failed"
    (d / "finished.txt").write_text("0\r\n")
    assert mod.poll(str(d))[0] == "failed"      # said yes but wrote nothing
    (d / "results.tsv").write_text("v\t1\n")
    assert mod.poll(str(d)) == "done"


@pytest.mark.skipif(sys.platform != "win32", reason="runs the real batch file")
def test_batch_file_reports_the_exit_code(S):
    """Runs the real engine on a file that is not audio, through the batch file the mod writes."""
    mod, lua, ran, tmp = S
    env = Path(sys.prefix)
    if env.name != "env":
        pytest.skip("not running from the installed engine")
    mod.init(lua.table(engineDir=str(env.parent), stemModel="bs-roformer-sw", stemDevice="cpu"), str(tmp), lambda b: ran.append(b))
    song = tmp / "100% not audio & co.mp3"
    song.write_text("nope")
    d = tmp / "stems" / "bad song"
    assert mod.start(str(d), str(song))
    subprocess.run(["cmd", "/c", ran[0]], check=False, timeout=60)
    assert (d / "finished.txt").read_text().strip() == "1"
    state, reason = mod.poll(str(d))
    assert state == "failed" and "Error" in reason
    # Success must be recognised too: "echo 0> file" would have left the file empty.
    bat = Path(ran[0])
    line = [x for x in bat.read_text(encoding="utf-8").splitlines() if "errorlevel" in x][0]
    bat.write_text("@echo off\nver >nul\n" + line + "\n")
    subprocess.run(["cmd", "/c", str(bat)], check=False, timeout=10)
    assert (d / "finished.txt").read_text().strip() == "0"


def test_sample_rate_and_work_dir(S):
    import soundfile

    mod, _, _, tmp = S
    for rate in (44100, 48000, 96000, 192000):
        for ext in ("wav", "flac"):
            f = tmp / f"x{rate}.{ext}"
            soundfile.write(str(f), np.zeros((100, 2)), rate, subtype="PCM_24")
            assert mod.sampleRate(str(f)) == rate, (rate, ext)
    (tmp / "a.mp3").write_bytes(b"ID3" + bytes(50))
    assert mod.sampleRate(str(tmp / "a.mp3")) is None
    assert mod.workDir(str(tmp / "a.mp3")) == str(tmp / "stems" / "a_53")
    assert mod.workDir(str(tmp / "missing.mp3")) is None


def test_pending_songs_survive_a_restart(S):
    mod, lua, _, tmp = S
    beats = np.arange(0.1, 235, 0.5)
    d, _ = results(tmp, beats, beats[::4])
    song = tmp / "s.mp3"
    song.write_bytes(b"x")
    jobs = lua.table(lua.table(title="A\tB", artist="", file=str(song), dir=d),
                     lua.table(title="library song", artist="", file=str(song), dir=d, songId=3443082400),
                     lua.table(title="gone", artist="z", file=str(tmp / "deleted.mp3"), dir=d))
    f = str(tmp / "pending.tsv")
    mod.savePending(f, jobs)
    back = mod.loadPending(f)
    assert len(back) == 1
    assert back[1].title == "A B" and back[1].results.best == "drums"


META = """{
\t"version": 1,
\t"uniqueId": 4136720354,
\t"songName": "TITLE",
\t"seed": 3282292633,
\t"tempo": 128.99285888671875,
\t"customTempoSections": [],
\t"beatOffset": 204,
\t"startSongOffset": 0,
\t"analyseResult":
\t{
\t\t"tempo": 128.99285888671875,
\t\t"beatOffset": 204
\t},
\t"beatTracks": []
}"""


@pytest.mark.parametrize("title,encoding", [("Plain, 100% [x]", "ascii"), ("Ti\u00ebsto \u65e5\u672c \U0001f3b5", "utf-16-le")])
@pytest.mark.parametrize("eol", ["\n", "\r\n"])
def test_patching_the_songs_file(S, title, encoding, eol):
    import json

    _, _, _, _ = S
    lua = lua54.LuaRuntime(encoding=None)
    mod = lua.execute(f"return dofile([[{SCRIPTS / 'stems.lua'}]])".encode())
    bom = b"\xff\xfe" if encoding != "ascii" else b""

    def encode(text):
        return bom + text.replace("\n", eol).encode(encoding)

    text = META.replace("TITLE", title + ' \\"tempo\\": 5,')
    grid = lua.eval(b"{ tempo=62.7, offset=0, sections={ {start=12.5, tempo=63.1}, {start=30, tempo=64} } }")
    out = mod[b"patchMeta"](encode(text), grid)
    data = json.loads(out[len(bom):].decode(encoding))
    before = json.loads(text)
    assert data["tempo"] == float(np.float32(62.7)) and data["beatOffset"] == 0
    assert data["customTempoSections"] == [{"tempo": float(np.float32(63.1)), "startAbsoluteTime": 12.5}, {"tempo": 64, "startAbsoluteTime": 30}]
    assert {k: v for k, v in data.items() if k not in ("tempo", "beatOffset", "customTempoSections")} == \
           {k: v for k, v in before.items() if k not in ("tempo", "beatOffset", "customTempoSections")}
    # Putting the old values back gives the same bytes the game wrote.
    back = lua.eval(b"{ tempo=128.99285888671875, offset=204, sections={} }")
    assert mod[b"patchMeta"](out, back) == encode(text)


def test_patching_refuses_an_unknown_file(S):
    mod, lua, _, _ = S
    grid = lua.table(tempo=100, offset=5)
    for text in ("", "{}", META.replace("customTempoSections", "other"), META.replace('\n\t"beatOffset": 204,', "")):
        assert mod.patchMeta(text, grid)[0] is None


def test_sections_from_the_games_editor_are_left_alone(S):
    mod, lua, _, _ = S
    song = lua.eval("{ tempo=120, offset=100, sections={ {start=10.33, tempo=90}, {start=20.01, tempo=130} } }")
    row = mod.withSaved(None, song).rows.saved
    g = mod.grid(row, lua.table(factor=2, sections=True))
    assert [(s.start, s.tempo) for s in g.sections.values()] == [(10.33, 180), (20.01, 260)] and g.tempo == 240


def test_the_player_understands_what_the_mod_writes(S, tmp_path):
    from discostems.player import read_state

    (mod, lua, *_), song = S, tmp_path / "Bj\u00f6rk + 100% \u97f3.flac"
    what = lua.table(keys=lua.table(bass=True, drums=True), jump=-20, file=str(song), dir=str(tmp_path / "stems"))
    (tmp_path / "listen.txt").write_text(mod.listenLine("20261226001", 3, what), encoding="utf-8")
    state = read_state(tmp_path / "listen.txt")
    assert state == {"id": "20261226001", "beat": "3", "keys": ["drums", "bass"], "jump": -20.0, "song": song, "dir": tmp_path / "stems"}
    for name in ("mix", "vocals"):
        (tmp_path / "stems" / f"{name}.flac").touch()
    assert dict(mod.audio(what.dir).items()) == {"vocals": True}
