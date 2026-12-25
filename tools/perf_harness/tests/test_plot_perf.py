import copy
import json
import re
import tomllib
from pathlib import Path

import pytest

from tools import heatmap_png
from tools.perf_harness import plot_perf


def test_plot_perf_has_no_inline_script_dependencies() -> None:
    # plot_perf.py must not carry a PEP 723 header: `uv run plot_perf.py`
    # would resolve matplotlib==3.11.2 with floating transitives and no
    # hash verification, bypassing the pyproject.toml pin / uv.lock hashes
    # (all other invocations use `uv run --locked`). The header's removal
    # leaves the locked project environment as the only resolution path.
    repo = Path(__file__).resolve().parents[3]
    header = (repo / "tools/perf_harness/plot_perf.py").read_text()
    assert "/// script" not in header
    assert not re.search(r'# dependencies = \["matplotlib==', header)
    locked = tomllib.loads((repo / "pyproject.toml").read_text())
    pins = {
        dep.split("==")[0]: dep.split("==")[1]
        for dep in locked["dependency-groups"]["dev"]
    }
    assert "matplotlib" in pins


def measured_trial(backend: str) -> dict[str, object]:
    return {
        "backend": backend,
        "workload": "info-5000",
        "repetition": 1,
        "requested_rate": 5000,
        "duration_seconds": 10,
        "vegeta": {
            "throughput": 4999,
            "success": 1,
            "latencies": {"50th": 50000, "99th": 100000},
        },
        "process": {"cpu_percent_one_core": 20, "rss_kib_max": 4096},
    }


def write_trials(tmp_path: Path, values: object) -> Path:
    path = tmp_path / "summary.json"
    path.write_text(json.dumps(values))
    return path


def test_plot_reads_observed_values_and_converts_units(tmp_path: Path) -> None:
    path = write_trials(
        tmp_path, [measured_trial("phobos"), measured_trial("moonraker")]
    )
    rows = plot_perf.load_trials(path)
    assert rows[0].throughput == 4999
    assert rows[0].p99_ms == 0.1
    assert rows[0].rss_mib == 4


def test_plot_rejects_missing_measurements(tmp_path: Path) -> None:
    values = [measured_trial("phobos"), measured_trial("moonraker")]
    values[0]["vegeta"] = {}
    with pytest.raises(ValueError, match="missing measurement"):
        plot_perf.load_trials(write_trials(tmp_path, values))


@pytest.mark.parametrize(
    ("key", "value"),
    [("duration_seconds", 11), ("requested_rate", 1000), ("repetition", 2)],
)
def test_plot_rejects_unmatched_trials(tmp_path: Path, key: str, value: int) -> None:
    values = [measured_trial("phobos"), measured_trial("moonraker")]
    values[1][key] = value
    with pytest.raises(ValueError, match="unmatched"):
        plot_perf.load_trials(write_trials(tmp_path, values))


def test_plot_rejects_duplicate_or_absent_comparators(tmp_path: Path) -> None:
    first = measured_trial("phobos")
    for values in ([first], [first, copy.deepcopy(first), measured_trial("moonraker")]):
        with pytest.raises(ValueError, match=r"both phobos|duplicate measured"):
            plot_perf.load_trials(write_trials(tmp_path, values))


@pytest.mark.parametrize("value", [True, -1, float("nan"), float("inf"), "100"])
def test_plot_rejects_invalid_numeric_measurements(value: object) -> None:
    with pytest.raises((TypeError, ValueError)):
        plot_perf.number({"metric": value}, "metric")


def test_plot_renders_only_explicit_capture_outputs(tmp_path: Path) -> None:
    pytest.importorskip("matplotlib")
    path = write_trials(
        tmp_path, [measured_trial("phobos"), measured_trial("moonraker")]
    )
    for backend in plot_perf.BACKENDS:
        directory = tmp_path / backend
        directory.mkdir()
        (directory / "idle.json").write_text(
            json.dumps({"rss_kib_median": 2048, "cpu_percent_one_core": 0})
        )
    output = tmp_path / "plots"
    plot_perf.render(path, output, "fixture")
    assert {item.name for item in output.iterdir()} == {
        "throughput.png",
        "latency.png",
        "memory.png",
        "cpu.png",
        "plot-inputs.json",
    }
    assert all(
        (output / f"{name}.png").read_bytes().startswith(b"\x89PNG\r\n\x1a\n")
        for name in ("throughput", "latency", "memory", "cpu")
    )
    assert set(json.loads((output / "plot-inputs.json").read_text())) == {
        "summary.json",
        "phobos/idle.json",
        "moonraker/idle.json",
    }


def test_plot_needs_the_idle_baselines(tmp_path: Path) -> None:
    path = write_trials(
        tmp_path, [measured_trial("phobos"), measured_trial("moonraker")]
    )
    with pytest.raises(FileNotFoundError):
        plot_perf.render(path, tmp_path / "plots", "fixture")
    assert not (tmp_path / "plots").exists()


@pytest.mark.parametrize(
    ("workload", "rate", "name"),
    [
        ("info50", 50, "Server info"),
        ("info-5000", 5000, "Server info"),
        ("database64k10", 10, "64 KiB database item"),
        ("klippy-config-50", 50, "Large Klipper config"),
        ("info-5000", 50, "info-5000"),
        ("camera-list-20", 20, "camera-list-20"),
        ("info-unlimited-8", 0, "info-unlimited-8"),
    ],
)
def test_plot_names_known_workloads_only(workload: str, rate: float, name: str) -> None:
    assert plot_perf.workload_name(workload, rate) == name


@pytest.mark.parametrize(
    ("value", "label"),
    [
        (0, "0"),
        (0.13, "0.130"),
        (4.40625, "4.41"),
        (36.656, "36.7"),
        (99.97, "100"),
        (4999.9, "5,000"),
    ],
)
def test_plot_labels_keep_three_digits(value: float, label: str) -> None:
    assert plot_perf.value_label(value) == label


def study(workloads: dict[str, tuple[float, float]]) -> list[plot_perf.Trial]:
    """Three trials per server; the third is ten times the median."""
    return [
        plot_perf.Trial(
            backend=backend,
            workload=workload,
            repetition=repetition,
            requested_rate=20,
            duration_seconds=10,
            throughput=20,
            success=1,
            p99_ms=median * factor,
            cpu_percent=0,
            rss_mib=1,
        )
        for workload, medians in workloads.items()
        for backend, median in zip(plot_perf.BACKENDS, medians, strict=True)
        for repetition, factor in enumerate((1, 0.5, 10), 1)
    ]


def test_plot_rows_hold_median_and_range_known_workloads_first() -> None:
    rows = plot_perf.measured_rows(
        study({"camera-20": (1, 2), "info20": (3, 4)}), "p99_ms"
    )
    assert [row.lines for row in rows] == [
        ("Server info", "20 requests/s"),
        ("camera-20", "20 requests/s"),
    ]
    assert rows[0].bars == (plot_perf.Bar(3, 1.5, 30), plot_perf.Bar(4, 2, 40))


@pytest.mark.parametrize(
    "workloads",
    [
        {"info20": (1, 8), "history20": (3, 2)},
        {"info20": (0, 0)},
        {"an-unknown-workload-with-a-long-identifier-20": (0.001, 40)},
        {"info20": (5000, 1)},
    ],
)
def test_plot_bars_are_to_scale_and_text_stays_on_the_page(
    workloads: dict[str, tuple[float, float]],
) -> None:
    rectangle = pytest.importorskip("matplotlib.patches").Rectangle
    rows = plot_perf.measured_rows(study(workloads), "p99_ms")
    _fig, ax = plot_perf.page("Reply time", "p99", 400, "fixture", ["note"])
    before = len(ax.patches)
    plot_perf.draw_rows(ax, rows, 80)
    drawn = [
        patch.get_width()
        for patch in ax.patches[before:]
        if isinstance(patch, rectangle) and patch.get_height() == plot_perf.BAR
    ]
    medians = [bar.median for row in rows for bar in row.bars]
    peak = max(medians) or 1
    assert drawn == pytest.approx([max(drawn) * median / peak for median in medians])
    words = [text.get_text() for text in ax.texts]
    assert [words.count(name) for name in plot_perf.NAMES] == [1, 1]
    for text in ax.texts:
        extent = text.get_window_extent()
        assert extent.x0 >= plot_perf.EDGE - 2
        assert extent.x1 <= plot_perf.WIDTH - plot_perf.EDGE + 2


API_TABLE = """
- Moonraker baseline: `0.1` (commit `abc`).

| Path | Verbs | Component | Status | Notes |
|---|---|---|---|---|
| `/a/(?P<x>a\\|b)` | GET | machine | ⚠️ Partial | Differs. |
| `/b` | GET | machine | ✅ Full | Same. |

| Notification | Component | Status | Notes |
|---|---|---|---|
| `notify_c` | machine | ❌ Missing | Never sent. |
| `notify_d` | history | ✅ Full | Same. |

| JSON-RPC method | Classification |
|---|---|
| `extra` | Extension |
"""


def test_api_picture_counts_recorded_differences(tmp_path: Path) -> None:
    assert heatmap_png.parse(API_TABLE) == {
        "machine": {"differs": 1, "same": 1, "idle": 1},
        "history": {"same": 1},
    }
    with pytest.raises(ValueError, match="unknown status"):
        heatmap_png.parse(API_TABLE.replace("❌ Missing", "Someday"))
    pytest.importorskip("matplotlib")
    table, picture = tmp_path / "table.md", tmp_path / "picture.png"
    table.write_text(API_TABLE, encoding="utf-8")
    assert heatmap_png.main([str(table), str(picture)]) == 0
    assert picture.read_bytes().startswith(b"\x89PNG\r\n\x1a\n")
