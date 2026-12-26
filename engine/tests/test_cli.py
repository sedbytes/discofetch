from discostems import cli


def run(monkeypatch, tmp_path, error, *extra):
    calls = []
    monkeypatch.setattr(cli, "analyze", lambda args: (_ for _ in ()).throw(error))
    monkeypatch.setattr(cli, "_low_priority", lambda: None)
    monkeypatch.setattr(cli.subprocess, "call", lambda command: calls.append(command) or 0)
    code = cli.main(["analyze", "song.mp3", "--work", str(tmp_path / "w"), *extra])
    return code, calls, tmp_path / "w" / "error.txt"


def test_out_of_gpu_memory_restarts_on_the_cpu(monkeypatch, tmp_path):
    code, calls, error = run(monkeypatch, tmp_path, RuntimeError("CUDA out of memory. Tried to allocate"))
    assert code == 0 and not error.exists()
    assert calls[0][-2:] == ["--device", "cpu"] and "song.mp3" in calls[0]


def test_out_of_memory_on_the_cpu_is_a_failure(monkeypatch, tmp_path):
    monkeypatch.setenv("CUDA_VISIBLE_DEVICES", "")
    code, calls, error = run(monkeypatch, tmp_path, RuntimeError("out of memory"), "--device", "cpu")
    assert code == 1 and calls == [] and "out of memory" in error.read_text()


def test_errors_are_one_short_line(monkeypatch, tmp_path):
    code, _, error = run(monkeypatch, tmp_path, ValueError("bad\nfile " + "x" * 500))
    text = error.read_text()
    assert code == 1 and text.startswith("ValueError: bad file") and "\n" not in text and len(text) <= 300
