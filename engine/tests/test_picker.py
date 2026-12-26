from pathlib import Path

import pytest

lua54 = pytest.importorskip("lupa.lua54")
SCRIPTS = Path(__file__).resolve().parents[2] / "DiscoFetch" / "Scripts"


class Panel:
    def __init__(self):
        self.lua = lua = lua54.LuaRuntime()
        S = lua.execute(f"return dofile([[{SCRIPTS / 'stems.lua'}]])")
        P = lua.execute(f"return dofile([[{SCRIPTS / 'picker.lua'}]])")
        self.cfg = lua.table(downloadFormat="flac", stemSync=True, keepStems=False)
        self.calls = []
        self.engine = True
        self.songs = lua.table()
        self.p = P.new(S, self.cfg, lua.table(**{
            "import": lambda job, sync=None: self.calls.append(("import", job.title, sync)),
            "analyse": lambda job, combo: self.calls.append(("analyse", job.title, combo)),
            "pickSong": lambda song: self.calls.append(("pickSong", song.title)),
            "changed": lambda: None,
            "engineReady": lambda: self.engine,
            "librarySongs": lambda: self.songs,
        }))

    def job(self, title="Song", best="drums", **extra):
        row = "{ key='%s', tempo=%s, offset=%d, fit=1, coverage=.9, halfShift=0, beats=400, var=%s }"
        var = "{ tempo=119, offset=50, halfShift=0, fit=1, sections={ { start=30.3, tempo=124 } } }"
        return self.lua.execute("return { title='%s', results={ best=%s, keys={'mix','drums','bass','piano'}, rows={ mix=%s, drums=%s, bass=%s, piano={key='piano',none=true} } } %s }" % (
            title, f"'{best}'" if best else "nil", row % ("mix", 120, 100, "nil"), row % ("drums", 121, 110, var), row % ("bass", 90, 20, "nil"),
            "".join(f", {k}={v}" for k, v in extra.items())))

    def view(self):
        v = self.p.view()
        return {k: {c.id: c for c in v[k].values()} for k in ("options", "slots", "tweaks", "actions")} | {"title": v.title, "summary": v.summary}

    def on(self):
        return [k for k, c in self.view()["slots"].items() if c.on]


@pytest.fixture
def panel():
    return Panel()


def test_empty_panel_only_has_options(panel):
    v = panel.view()
    assert not v["slots"] and not v["actions"] and v["title"] is None
    assert v["options"]["format:flac"].on and not v["options"]["format:mp3"].on
    panel.p.click("format:wav")
    assert panel.cfg.downloadFormat == "wav"
    panel.p.go()
    assert panel.calls == []


def test_best_row_is_preselected_and_imports(panel):
    panel.p.add(panel.job())
    assert panel.on() == ["row:drums"]
    assert panel.view()["slots"]["row:piano"].off
    panel.p.click("go")
    (_, title, sync), = panel.calls
    assert title == "Song" and sync.tempo == 121 and sync.offset == 110 and len(sync.sections) == 0
    assert len(panel.p.ready) == 0


def test_two_stems_are_analysed_together_before_importing(panel):
    job = panel.job()
    panel.p.add(job)
    panel.p.click("row:bass")
    v = panel.view()
    assert panel.on() == ["row:drums", "row:bass"] and v["actions"]["go"].text == "Analyse together" and not v["tweaks"]
    panel.p.go()
    assert panel.calls == [("analyse", "Song", "drums+bass")] and len(panel.p.ready) == 1
    panel.lua.eval("function(j) j.results.keys[#j.results.keys+1]='drums+bass'; j.results.rows['drums+bass']={key='drums+bass',tempo=122,offset=5,fit=1,coverage=1,halfShift=0} end")(job)
    panel.p.combined(job, "drums+bass")
    assert panel.on() == ["row:drums+bass"]
    panel.p.click("row:bass")           # back to single stems
    assert panel.on() == ["row:bass"]
    panel.p.click("row:drums+bass")
    panel.p.go()
    assert panel.calls[-1][2].tempo == 122


def test_mix_and_game_stand_alone(panel):
    panel.p.add(panel.job())
    panel.p.click("row:mix")
    assert panel.on() == ["row:mix"]
    panel.p.click("row:game")
    assert panel.on() == ["row:game"] and not panel.view()["tweaks"]
    panel.p.go()
    assert panel.calls == [("import", "Song", None)]


def test_unticking_everything_blocks_import(panel):
    panel.p.add(panel.job())
    panel.p.click("row:drums")
    assert panel.on() == [] and panel.view()["actions"]["go"].off
    panel.p.go()
    assert panel.calls == []


def test_half_double_and_sections(panel):
    panel.p.add(panel.job())
    panel.p.click("half")
    assert "60.50 BPM" in panel.view()["summary"]
    panel.p.click("double")
    v = panel.view()
    assert "242.00 BPM" in v["summary"] and not v["tweaks"]["half"].on
    panel.p.click("double")
    panel.p.click("sections")
    assert "119.00 BPM" in panel.view()["summary"] and "1 tempo changes" in panel.view()["summary"]
    panel.p.click("row:mix")            # has no sections, so the option goes away
    assert "sections" not in panel.view()["tweaks"] and "120.00 BPM" in panel.view()["summary"]
    panel.p.click("row:drums")
    assert not panel.view()["tweaks"]["sections"].on


def test_half_tempo_below_the_limit_is_refused(panel):
    panel.p.add(panel.job())
    panel.p.click("row:drums")
    panel.p.click("row:bass")
    panel.p.click("half")
    v = panel.view()
    assert "cannot go below 50" in v["summary"] and v["actions"]["go"].off


def test_next_song_starts_fresh(panel):
    panel.p.add(panel.job("One"))
    panel.p.add(panel.job("Two", best=None))
    assert "1 of 2" in panel.view()["title"]
    panel.p.click("double")
    panel.p.click("discard")
    assert "Two" in panel.view()["title"] and panel.on() == ["row:game"]
    assert panel.calls == []


def test_library(panel):
    panel.songs = panel.lua.eval("{ {title='Sweet Dreams', artist='Eurythmics', tempo=125.4}, {title='Lean On', artist='Major Lazer', tempo=98} }")
    panel.p.click("library")
    assert len(panel.view()["slots"]) == 2
    assert panel.p.setFilter("LAZER") and not panel.p.setFilter("LAZER")
    v = panel.view()
    assert [c.text for c in v["slots"].values()] == ["Lean On   98.00 BPM"]
    panel.p.click("song:1")
    assert panel.calls == [("pickSong", "Lean On")] and not panel.p.library


def test_resync_has_no_game_row(panel):
    panel.p.add(panel.job(songId=5))
    v = panel.view()
    assert "row:game" not in v["slots"] and v["actions"]["go"].text == "Save new sync"


def test_without_the_engine_stem_options_are_off(panel):
    panel.engine = False
    v = panel.view()["options"]
    assert v["stemSync"].off and v["library"].off and not v["format:mp3"].off
