from pathlib import Path

import pytest

lua54 = pytest.importorskip("lupa.lua54")
SCRIPTS = Path(__file__).resolve().parents[2] / "DiscoFetch" / "Scripts"


class Panel:
    def __init__(self):
        self.lua = lua = lua54.LuaRuntime(unpack_returned_tuples=True)
        S = lua.execute(f"return dofile([[{SCRIPTS / 'stems.lua'}]])")
        self.S = S
        P = lua.execute(f"return dofile([[{SCRIPTS / 'picker.lua'}]])")
        self.cfg = lua.table(downloadFormat="flac", stemSync=True, keepStems=False)
        self.calls = []
        self.engine = True
        self.songs = lua.table()
        self.current = None, "nothing here"
        self.stems = False      # whether library songs have been analysed
        self.lib = lua.eval("""{
            tuneJob = function(S, song, stems)
                local engine = stems and { duration=200, best='drums', keys={'mix','drums'}, rows={
                    mix={key='mix',tempo=120,offset=100,fit=.8,coverage=1,halfShift=0}, drums={key='drums',tempo=121,offset=110,fit=1,coverage=1,halfShift=0} } } or nil
                return { title=song.title, songId=song.songId, song=song, dir='d', results=S.withSaved(engine, song) }
            end,
            after = function(job, g)
                local o = job.song
                return { songId=o.songId, title=o.title, artist=o.artist, tempo=g.tempo, offset=g.offset, sections=g.sections, auto=o.auto }
            end }""")
        self.save_ok = True
        self.audio = ["mix", "drums", "bass"]

        def save(job, grid):
            self.calls.append(("save", job.title, round(grid.tempo, 2), grid.offset, len(grid.sections)))
            return (True, "Saved.", self.lib.after(job, grid)) if self.save_ok else (False, "Not saved: disk full", None)
        self.p = P.new(S, self.cfg, lua.table(**{
            "import": lambda job, sync=None: self.calls.append(("import", job.title, sync)),
            "analyse": lambda job, combo=None: self.calls.append(("analyse", job.title, combo)),
            "tuneJob": lambda song: self.lib.tuneJob(S, song, self.stems),
            "currentSong": lambda: self.current,
            "save": save,
            "changed": lambda: None,
            "stemAudio": lambda job: self.lua.table(**{k: True for k in self.audio}),
            "listen": lambda what: self.calls.append(("listen", "+".join(sorted(what["keys"].keys())), what.jump) if what else ("quiet",)),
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
        return {k: {c.id: c for c in v[k].values()} for k in ("options", "slots", "listen", "seek", "tweaks", "actions")} | {"title": v.title, "summary": v.summary}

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
    panel.p.analysed(job, "drums+bass")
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


def test_multiplier_steps_until_the_limit(panel):
    panel.p.add(panel.job())
    job = panel.p.ready[1]
    job.results.rows.drums.tempo = 60.5
    seen = []
    for _ in range(4):
        v = panel.view()
        seen.append((v["tweaks"]["factor"].text, v["summary"].split(",")[0], bool(v["tweaks"]["faster"].off)))
        panel.p.click("faster")         # does nothing at the limit
    assert seen == [("BPM x1", "Result: 60.50 BPM", False), ("BPM x2", "Result: 121.00 BPM", False),
                    ("BPM x4", "Result: 242.00 BPM", True), ("BPM x4", "Result: 242.00 BPM", True)]
    for _ in range(4):
        panel.p.click("slower")
    v = panel.view()["tweaks"]
    assert v["factor"].text == "BPM x1" and v["slower"].off and not v["faster"].off
    job.results.rows.drums.tempo = 240
    panel.p.click("slower")
    panel.p.click("slower")
    v = panel.view()
    assert v["tweaks"]["factor"].text == "BPM x1/4" and "60.00 BPM" in v["summary"] and v["tweaks"]["slower"].off


def test_multiplier_can_be_undone_after_changing_row(panel):
    panel.p.add(panel.job())
    panel.p.click("slower")
    panel.p.click("row:drums")
    panel.p.click("row:bass")           # 90 BPM at x1/2 is below the limit
    v = panel.view()
    assert "cannot go below 50" in v["summary"] and v["actions"]["go"].off
    assert v["tweaks"]["slower"].off and not v["tweaks"]["faster"].off
    panel.p.click("faster")
    assert "90.00 BPM" in panel.view()["summary"]


def test_sections_option(panel):
    panel.p.add(panel.job())
    panel.p.click("sections")
    assert "119.00 BPM" in panel.view()["summary"] and "1 tempo changes" in panel.view()["summary"]
    panel.p.click("row:mix")            # has no sections, so the option goes away
    assert "sections" not in panel.view()["tweaks"] and "120.00 BPM" in panel.view()["summary"]
    panel.p.click("row:drums")
    assert not panel.view()["tweaks"]["sections"].on


def test_next_song_starts_fresh(panel):
    panel.p.add(panel.job("One"))
    panel.p.add(panel.job("Two", best=None))
    assert "1 of 2" in panel.view()["title"]
    panel.p.click("faster")
    panel.p.click("discard")
    assert "Two" in panel.view()["title"] and panel.on() == ["row:game"]
    assert panel.calls == []


def test_library(panel):
    panel.songs = panel.lua.eval("{ {title='Sweet Dreams', artist='Eurythmics', tempo=125.4, offset=1}, {title='Lean On', artist='Major Lazer', tempo=98, offset=2} }")
    panel.p.click("library")
    assert len(panel.view()["slots"]) == 2
    assert panel.p.setFilter("LAZER") and not panel.p.setFilter("LAZER")
    v = panel.view()
    assert [c.text for c in v["slots"].values()] == ["Lean On   98.00 BPM"]
    panel.p.click("song:1")
    assert not panel.p.library and "Tune 'Lean On'" in panel.view()["title"] and panel.on() == ["row:saved"]


def song(panel, **extra):
    t = panel.lua.table(songId=7, title="Lean On", artist="Major Lazer", tempo=98.0, offset=40, sections=panel.lua.table(),
                        auto=panel.lua.table(tempo=196.0, offset=41))
    for k, v in extra.items():
        t[k] = v
    return t


def test_opens_with_the_current_song_and_saves_at_once(panel):
    panel.current = song(panel), None
    panel.p.opened()
    v = panel.view()
    assert "Lean On" in v["title"] and list(v["slots"]) == ["row:saved", "row:auto"]
    assert v["actions"]["go"].off and v["summary"].startswith("Saved: 98.00 BPM") and v["options"]["current"].on
    panel.p.go()                        # nothing changed, nothing to save
    assert panel.calls == []
    panel.p.click("faster")
    assert not panel.view()["actions"]["go"].off
    panel.p.go()
    assert panel.calls == [("save", "Lean On", 196.0, 40, 0)]
    v = panel.view()
    assert "196.00 BPM" in v["slots"]["row:saved"].text and v["tweaks"]["factor"].text == "BPM x1" and v["summary"] == "Saved."
    panel.p.click("undo")
    assert panel.calls[-1] == ("save", "Lean On", 98.0, 40, 0) and "undo" not in panel.view()["actions"]


def test_failed_save_keeps_the_choice(panel):
    panel.current, panel.save_ok = (song(panel), None), False
    panel.p.opened()
    panel.p.click("faster")
    panel.p.go()
    v = panel.view()
    assert "disk full" in v["summary"] and v["tweaks"]["factor"].text == "BPM x2" and "undo" not in v["actions"]


def test_tuning_finds_stems_on_demand(panel):
    panel.current = song(panel), None
    panel.p.opened()
    panel.p.click("stems")
    assert panel.calls == [("analyse", "Lean On", None)]
    job = panel.p.tuning
    job.working = True
    panel.p.click("stems")
    assert len(panel.calls) == 1 and panel.view()["actions"]["stems"].off
    panel.stems, job.working = True, None
    job.results = panel.lib.tuneJob(panel.S, job.song, True).results
    panel.p.analysed(job, None)
    v = panel.view()
    assert "row:drums" in v["slots"] and "stems" not in v["actions"] and panel.on() == ["row:saved"]
    panel.p.click("row:drums")
    assert panel.on() == ["row:drums"]
    panel.p.click("go")
    assert panel.calls[-1] == ("save", "Lean On", 121.0, 110, 0)


def test_saved_sections_stay_on(panel):
    panel.current = song(panel, sections=panel.lua.eval("{ {start=30.0, tempo=99.0} }")), None
    panel.p.opened()
    v = panel.view()
    assert v["tweaks"]["sections"].on and v["actions"]["go"].off and "1 tempo changes" in v["summary"]
    panel.p.click("faster")
    panel.p.go()
    assert panel.calls == [("save", "Lean On", 196.0, 40, 1)]
    panel.p.click("row:auto")
    assert "sections" not in panel.view()["tweaks"]
    panel.p.click("row:saved")
    assert panel.view()["tweaks"]["sections"].on


def test_waiting_song_comes_first_but_current_is_one_click_away(panel):
    panel.p.add(panel.job("New one"))
    panel.current = song(panel), None
    panel.p.opened()
    assert "Sync 'New one'" in panel.view()["title"]
    panel.p.click("current")
    assert "Tune 'Lean On'" in panel.view()["title"]
    panel.p.click("discard")            # must not touch the waiting song
    panel.p.click("current")
    assert "Sync 'New one'" in panel.view()["title"] and len(panel.p.ready) == 1


def test_no_current_song_says_why(panel):
    panel.p.opened()
    panel.p.click("current")
    v = panel.view()
    assert v["summary"] == "nothing here" and v["title"] is None


def test_follows_the_song_picked_in_the_game(panel):
    assert not panel.p.follow(song(panel))
    panel.current = song(panel), None
    panel.p.opened()
    assert not panel.p.follow(song(panel))
    assert panel.p.follow(song(panel, songId=8, title="Other")) and "Other" in panel.view()["title"]


def test_shortcut_doubles_until_the_limit(panel):
    ok, message = panel.p.nudge(song(panel), 2)
    assert ok and panel.calls == [("save", "Lean On", 196.0, 40, 0)]
    ok, message = panel.p.nudge(song(panel, tempo=196.0), 2)
    assert not ok and "196.00" in message and "320" in message and len(panel.calls) == 1
    ok, _ = panel.p.nudge(song(panel, sections=panel.lua.eval("{ {start=30.0, tempo=99.0} }")), 2)
    assert panel.calls[-1] == ("save", "Lean On", 196.0, 40, 1)


def test_without_the_engine_stem_options_are_off(panel):
    panel.engine = False
    v = panel.view()["options"]
    assert v["stemSync"].off and not v["library"].off and not v["format:mp3"].off


def test_listening_to_stems(panel):
    panel.p.add(panel.job(file="'a.flac'", dir="'d'"))
    v = panel.view()
    assert list(v["listen"]) == ["listen", "hear:mix", "hear:drums", "hear:bass"] and not v["seek"]
    panel.p.click("hear:mix")
    panel.p.click("hear:drums")         # replaces the mix
    panel.p.click("hear:bass")          # joins the drums
    panel.p.click("ahead")
    assert panel.calls == [("listen", "mix", 0), ("listen", "drums", 0), ("listen", "bass+drums", 0), ("listen", "bass+drums", 10)]
    assert panel.view()["listen"]["hear:bass"].on and panel.view()["seek"]
    assert panel.on() == ["row:drums"]                      # what you hear is not what you sync to
    panel.p.click("hear:drums")
    panel.p.click("hear:bass")
    assert panel.calls[-1] == ("listen", "", 10) and not panel.view()["seek"]
    panel.p.click("hear:piano")                             # no audio
    assert len(panel.calls) == 6
    panel.p.closed()
    panel.p.closed()
    assert panel.calls[6:] == [("quiet",)]


def test_another_song_stops_listening(panel):
    panel.p.add(panel.job("One", file="'a.flac'"))
    panel.p.add(panel.job("Two", file="'b.flac'"))
    panel.p.click("hear:drums")
    panel.p.click("discard")
    assert panel.view()["title"].startswith("Sync 'Two'") and panel.calls[-1] == ("quiet",)
    panel.p.click("hear:drums")
    panel.p.click("library")
    assert panel.calls[-1] == ("quiet",)


def test_stem_audio_can_be_made_again(panel):
    panel.stems, panel.audio = True, ["mix"]
    panel.p.tune(panel.lua.table(songId=1, title="S", artist="", tempo=120, offset=10))
    assert panel.view()["actions"]["stems"].text == "Get stem audio"
    panel.audio = ["mix", "drums"]
    assert "stems" not in panel.view()["actions"]
    panel.engine = False
    assert not panel.view()["listen"]
