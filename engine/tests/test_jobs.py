from pathlib import Path

import pytest

lua54 = pytest.importorskip("lupa.lua54")
JOBS = Path(__file__).resolve().parents[2] / "DiscoFetch" / "Scripts" / "jobs.lua"


@pytest.fixture
def lanes():
    lua = lua54.LuaRuntime()
    clock = [100]
    jobs = lua.execute(f"return dofile([[{JOBS}]])").new(lua.table(download=2, engine=1, game=1), lambda: clock[0])
    return lua, jobs, clock


def test_lanes_run_side_by_side_in_order(lanes):
    lua, jobs, _ = lanes
    started = []
    all_jobs = [lua.table(n=i) for i in range(3)]
    for j in all_jobs:
        jobs.run("download", j, lambda j: started.append(("download", j.n)))
    assert started == []
    jobs.pump()
    assert started == [("download", 0), ("download", 1)]
    jobs.run("engine", all_jobs[1], lambda j: started.append(("engine", j.n)))      # moving on frees the download place
    jobs.pump()
    assert set(started[2:]) == {("engine", 1), ("download", 2)}
    jobs.run("engine", all_jobs[0], lambda j: started.append(("engine", j.n)))
    jobs.pump()
    assert len(started) == 4 and jobs.count("engine") == (1, 1)
    jobs.release(all_jobs[1])
    jobs.release(all_jobs[1])       # releasing twice must not free two places
    jobs.pump()
    assert started[4:] == [("engine", 0)] and jobs.count("engine") == (1, 0)


def test_banner_shows_every_job(lanes):
    lua, jobs, clock = lanes
    a, b, c = lua.table(), lua.table(), lua.table()
    assert jobs.text(2) is None
    jobs.stage(a, "A 1%")
    jobs.stage(b, "B")
    jobs.stage(a, "A 2%")
    assert jobs.text(2) == "A 2%\nB"
    jobs.stage(c, "C")
    assert jobs.text(2) == "A 2%\nB\n...and 1 more"
    jobs.stage(a, "A done", 12)
    clock[0] += 12
    assert jobs.text(3) == "B\nC"
    jobs.stage(b, None)
    jobs.stage(b, None)
    assert jobs.text(3) == "C"


def test_a_job_that_cannot_start_does_not_block_its_lane():
    lua = lua54.LuaRuntime()
    errors, started = [], []
    jobs = lua.execute(f"return dofile([[{JOBS}]])").new(lua.table(game=1), lambda: 0, lambda job, err: errors.append((job.n, str(err))))
    jobs.run("game", lua.table(n=1), lua.eval("function() error('broken', 0) end"))
    jobs.run("game", lua.table(n=2), lambda j: started.append(j.n))
    jobs.pump()
    assert errors == [(1, "broken")] and started == [2] and jobs.count("game") == (1, 0)
