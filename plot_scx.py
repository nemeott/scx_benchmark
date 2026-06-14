"""plot_scx.py  —  Parse SCX benchmark logs and generate a comparison heatmap.

Usage:
    python plot_scx.py <results_dir> [output_image]

    results_dir   Directory produced by the benchmark script (contains *.log files).
    output_image  Optional path for the heatmap PNG.
                  Defaults to <results_dir>/scheduler_comparison_avg.png
"""

import re
import sys
from pathlib import Path

import matplotlib.pyplot as plt
import numpy as np
import seaborn as sns

# ---------------------------------------------------------------------------
# Metric labels
# ---------------------------------------------------------------------------

_METRIC_BASES = ["cpu", "mem", "thr"]  # order preserved in output

IDLE_POWER_LABEL = "Idle W"
POWER_LABEL = "Avg W"
POWER_BASE_LABEL = "Avg"

PPW_LABEL = "Score/W"


def _display_label(log_label: str) -> str:
    """Convert a log section label like 'cpu 1t' → 'CPU 1T'."""
    return log_label.upper()


# ---------------------------------------------------------------------------
# Per-section parsers
# ---------------------------------------------------------------------------

_CPU_RE = re.compile(r"events per second:\s+([\d.]+)")
_MEM_RE = re.compile(r"\(([\d.]+)\s+MiB/sec\)")
# Threads: no "events per second" line — derive from total_events / total_time
_THR_EVENTS_RE = re.compile(r"total number of events:\s+(\d+)")
_THR_TIME_RE = re.compile(r"total time:\s+([\d.]+)s")

_IDLE_POWER_RE = re.compile(
    r"=== idle power ===.*?idle_watts:\s*([\d.]+|N/A)",
    re.DOTALL,
)
_AVG_POWER_RE = re.compile(
    r"=== avg power ===.*?avg_watts:\s*([\d.]+|N/A)",
    re.DOTALL,
)


def _parse_section(label: str, content: str) -> float | None:
    """Extract the primary numeric metric from one sysbench section."""
    if label.startswith("cpu"):
        m = _CPU_RE.search(content)
        return float(m.group(1)) if m else None

    if label.startswith("mem"):
        m = _MEM_RE.search(content)
        return float(m.group(1)) if m else None

    if label.startswith("thr"):
        me = _THR_EVENTS_RE.search(content)
        mt = _THR_TIME_RE.search(content)
        if me and mt:
            events = float(me.group(1))
            t = float(mt.group(1))
            return round(events / t, 2) if t > 0 else None
        return None

    return None


def _parse_idle_power(text: str) -> float | None:
    m = _IDLE_POWER_RE.search(text)
    if not m:
        return None
    raw = m.group(1)
    return float(raw) if raw != "N/A" else None


def _parse_power(text: str) -> float | None:
    """Extract avg_watts from the avg power block, or None if unavailable."""
    m = _AVG_POWER_RE.search(text)
    if not m:
        return None
    raw = m.group(1)
    return float(raw) if raw != "N/A" else None


# ---------------------------------------------------------------------------
# Log file parser
# ---------------------------------------------------------------------------

# Matches section headers written by the benchmark script:
#   === cpu 1t (Run 2) ===
_SECTION_RE = re.compile(r"=== (.+?) \(Run \d+\) ===")


def parse_log(log_path: Path) -> tuple[dict[str, list[float]], float | None, float | None] | None:
    """Parse one scheduler log file.

    Returns (bench_results, idle_watts, avg_watts) where:
      bench_results  { display_label: [val_run1, val_run2, ...] }
      idle_watts     float or None if RAPL was unavailable
      avg_watts      float or None if RAPL was unavailable
    Returns None if the file cannot be read or has no recognisable sections.
    """
    try:
        text = log_path.read_text()
    except OSError as exc:
        print(f"  WARN  cannot read {log_path}: {exc}")
        return None

    parts = _SECTION_RE.split(text)
    # parts = [preamble, label1, body1, label2, body2, ...]

    results: dict[str, list[float]] = {}

    for i in range(1, len(parts) - 1, 2):
        raw_label = parts[i].strip().lower()  # e.g. "cpu 1t"
        body = parts[i + 1]

        val = _parse_section(raw_label, body)
        if val is None:
            continue

        display = _display_label(raw_label)  # e.g. "CPU 1T"
        results.setdefault(display, []).append(val)

    if not results:
        return None

    # --- power ---------------------------------------------------------------
    idle_watts = _parse_idle_power(text)
    avg_watts = _parse_power(text)

    print(f"  DEBUG {log_path.stem}: idle_watts={idle_watts!r}, avg_watts={avg_watts!r}")

    return results, idle_watts, avg_watts


# ---------------------------------------------------------------------------
# CLI entry point
# ---------------------------------------------------------------------------


def main(argv: list[str]) -> None:
    if len(argv) < 2:
        print(__doc__)
        sys.exit(1)

    results_dir = Path(argv[1])
    output_image = Path(argv[2]) if len(argv) >= 3 else results_dir / "scheduler_comparison_avg.png"

    if not results_dir.is_dir():
        print(f"Error: '{results_dir}' is not a directory.")
        sys.exit(1)

    log_files = sorted(p for p in results_dir.iterdir() if p.suffix == ".log" and p.name != "full.log")

    if not log_files:
        print(f"Error: no scheduler *.log files found in '{results_dir}'.")
        sys.exit(1)

    print(f"Found {len(log_files)} scheduler log(s) in '{results_dir}'.")

    # ------------------------------------------------------------------
    # Parse all logs
    # ------------------------------------------------------------------
    all_data: dict[str, dict[str, list[float]]] = {}
    all_idle_power: dict[str, float | None] = {}
    all_power: dict[str, float | None] = {}

    for lf in log_files:
        sched = lf.stem
        parsed = parse_log(lf)
        if parsed:
            bench, idle_watts, watts = parsed
            all_data[sched] = bench
            all_idle_power[sched] = idle_watts
            all_power[sched] = watts
        else:
            print(f"  SKIP  {sched}: no usable data")

    if not all_data:
        print("Error: no valid data found in any log file.")
        sys.exit(1)

    # Determine the full ordered metric list from what was actually logged.
    # Sort so single-thread comes before multi-thread, cpu → mem → thr.
    def metric_sort_key(label: str) -> tuple[int, int]:
        base, _, suffix = label.lower().partition(" ")
        base_order = _METRIC_BASES.index(base) if base in _METRIC_BASES else 99
        thread_order = 0 if suffix == "1t" else 1
        return (base_order, thread_order)

    all_metric_labels: set[str] = set()
    for d in all_data.values():
        all_metric_labels.update(d.keys())
    metrics = sorted(all_metric_labels, key=metric_sort_key)

    power_metrics: list[str] = []
    if any(all_idle_power[s] is not None for s in all_idle_power):
        power_metrics.append(IDLE_POWER_LABEL)
    if any(all_power[s] is not None for s in all_power):
        power_metrics.append(POWER_LABEL)

    # ------------------------------------------------------------------
    # Compute per-scheduler statistics; drop incomplete schedulers
    # ------------------------------------------------------------------
    CV_THRESHOLD = 0.10  # 10 % coefficient-of-variation → flag with *

    all_stats: dict[str, dict[str, dict]] = {}
    incomplete: list[str] = []

    for sched, raw in all_data.items():
        missing = [m for m in metrics if m not in raw or not raw[m]]
        if missing:
            print(f"  SKIP  {sched}: missing metrics {missing}")
            incomplete.append(sched)
            continue

        stats = {}
        for m in metrics:
            vals = np.array(raw[m])
            mean = float(np.mean(vals))
            std = float(np.std(vals))
            cv = std / mean if mean != 0 else 0.0
            stats[m] = {"mean": mean, "std": std, "cv": cv}

        # Power is a single value (not iterated), so std/cv are not meaningful
        idle_w = all_idle_power.get(sched)
        stats[IDLE_POWER_LABEL] = {"mean": idle_w, "std": 0.0, "cv": 0.0}

        w = all_power.get(sched)
        stats[POWER_LABEL] = {"mean": w, "std": 0.0, "cv": 0.0}

        all_stats[sched] = stats

    if not all_stats:
        print("Error: no schedulers with complete data.")
        sys.exit(1)

    schedulers = sorted(all_stats)
    has_idle_power = any(all_stats[s][IDLE_POWER_LABEL]["mean"] is not None for s in schedulers)
    has_power = any(all_stats[s][POWER_LABEL]["mean"] is not None for s in schedulers)
    power_metrics = [
        m for m in power_metrics if (m == POWER_LABEL and has_power) or (m == IDLE_POWER_LABEL and has_idle_power)
    ]

    # ------------------------------------------------------------------
    # Markdown table
    # ------------------------------------------------------------------
    first_sched = next(iter(all_data.values()))
    n_iter = len(first_sched[metrics[0]])
    # table_metrics starts without Score/W; it is appended in the heatmap
    # section below once normalisation has been computed.
    table_metrics = metrics + power_metrics

    print(f"\n## Benchmark Results (Mean ± StdDev, n={n_iter})")
    print("Values flagged with `*` have high variance (CV > 10%).\n")
    # Header and rows are printed after Score/W is appended to table_metrics
    # in the heatmap section below.

    # ------------------------------------------------------------------
    # Heatmap
    # ------------------------------------------------------------------
    # Column types:
    #   throughput metrics  — higher = better → no inversion
    #   power columns       — lower  = better → invert
    #   Score/W             — derived after normalisation; higher = better
    heatmap_metrics = metrics + power_metrics

    # Columns to invert (lower raw value = better performance)
    invert_cols = {m for m in power_metrics if m in (IDLE_POWER_LABEL, POWER_LABEL)}

    mean_matrix = np.array(
        [
            [
                (all_stats[s][m]["mean"] if all_stats[s][m]["mean"] is not None else float("nan"))
                for m in heatmap_metrics
            ]
            for s in schedulers
        ],
    )

    col_min = np.where(np.all(np.isnan(mean_matrix), axis=0), 0.0, np.nanmin(mean_matrix, axis=0))
    col_max = np.where(np.all(np.isnan(mean_matrix), axis=0), 1.0, np.nanmax(mean_matrix, axis=0))
    col_range = np.where((col_max - col_min) == 0, 1.0, col_max - col_min)
    norm = (mean_matrix - col_min) / col_range

    for j, m in enumerate(heatmap_metrics):
        if m in invert_cols:
            norm[:, j] = 1.0 - norm[:, j]

    # Score/W: mean of normalised throughput columns (not power) divided by
    # avg_watts.  Normalised scores are already on the same 0-1 scale so
    # summing them is meaningful; dividing by watts gives efficiency.
    # Computed here, after normalisation, because the normalised values are
    # what make the sum unit-agnostic.
    throughput_col_indices = [j for j, m in enumerate(heatmap_metrics) if m in metrics]
    score_per_watt: list[float | None] = []
    for i, sched in enumerate(schedulers):
        w = all_stats[sched][POWER_LABEL]["mean"]
        if w is not None and w > 0:
            norm_scores = norm[i, throughput_col_indices]
            spw = float(np.nanmean(norm_scores)) / w
            score_per_watt.append(round(spw, 6))
        else:
            score_per_watt.append(None)

    has_ppw = any(v is not None for v in score_per_watt)

    # Normalise Score/W column for heatmap colouring and append to matrices
    if has_ppw:
        spw_col = np.array([v if v is not None else float("nan") for v in score_per_watt])
        spw_min = np.nanmin(spw_col) if not np.all(np.isnan(spw_col)) else 0.0
        spw_max = np.nanmax(spw_col) if not np.all(np.isnan(spw_col)) else 1.0
        spw_range = spw_max - spw_min if spw_max != spw_min else 1.0
        spw_norm = (spw_col - spw_min) / spw_range

        heatmap_metrics = heatmap_metrics + [PPW_LABEL]
        mean_matrix = np.column_stack([mean_matrix, spw_col])
        norm = np.column_stack([norm, spw_norm])

        # Also add Score/W to the markdown table
        table_metrics = table_metrics + [PPW_LABEL]
        for i, sched in enumerate(schedulers):
            all_stats[sched][PPW_LABEL] = {"mean": score_per_watt[i], "std": 0.0, "cv": 0.0}

    annot_matrix = np.empty(mean_matrix.shape, dtype=object)
    for j, m in enumerate(heatmap_metrics):
        for i in range(len(schedulers)):
            v = mean_matrix[i, j]
            if np.isnan(v):
                annot_matrix[i, j] = "N/A"
            elif m in (IDLE_POWER_LABEL, POWER_LABEL):
                annot_matrix[i, j] = f"{v:.2f}W"
            elif m == PPW_LABEL:
                annot_matrix[i, j] = f"{v:.4f}"
            else:
                annot_matrix[i, j] = f"{v:.2f}"

    # Print markdown table now that table_metrics is finalised
    col_w = max(len(m) for m in table_metrics) + 12
    sched_w = max(len(s) for s in schedulers) + 2

    header = f"| {'Scheduler':<{sched_w}} | " + " | ".join(f"{m:^{col_w}}" for m in table_metrics) + " |"
    separator = f"| {':---':<{sched_w}} | " + " | ".join([f"{'':->{col_w}}"] * len(table_metrics)) + " |"
    print(header)
    print(separator)

    for sched in schedulers:
        cells = []
        for m in table_metrics:
            s = all_stats[sched][m]
            v = s["mean"]
            if m in (IDLE_POWER_LABEL, POWER_LABEL):
                cell = f"{v:.2f} W" if v is not None else "N/A"
            elif m == PPW_LABEL:
                cell = f"{v:.4f}" if v is not None else "N/A"
            else:
                flag = "*" if s["cv"] > CV_THRESHOLD else " "
                cell = f"{v:>8.2f} ± {s['std']:>6.2f}{flag}"
            cells.append(cell)
        print(f"| **{sched}**{'':<{sched_w - len(sched) - 2}} | " + " | ".join(f"{c:^{col_w}}" for c in cells) + " |")

    fig, ax = plt.subplots(figsize=(max(14, len(heatmap_metrics) * 2), max(8, len(schedulers) * 0.55)))
    sns.heatmap(
        norm,
        annot=annot_matrix,
        fmt="",
        xticklabels=heatmap_metrics,
        yticklabels=schedulers,
        cmap="plasma",
        linewidths=0.5,
        ax=ax,
        cbar_kws={"label": "Relative performance (0 = worst, 1 = best)"},
    )
    ax.set_yticklabels(ax.get_yticklabels(), rotation=0, va="center")

    ax.set_title(
        "SCX Scheduler Performance — averages across iterations\nCell values are raw means; colour shows per-metric rank",
    )
    ax.set_xlabel("Metric")
    ax.set_ylabel("Scheduler")
    fig.tight_layout()

    output_image.parent.mkdir(parents=True, exist_ok=True)
    fig.savefig(output_image, dpi=150)
    print(f"\nHeatmap saved → {output_image}")


if __name__ == "__main__":
    main(sys.argv)
