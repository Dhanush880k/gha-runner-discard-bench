import csv
import statistics
import sys
from collections import Counter, defaultdict
from pathlib import Path

Row = dict[str, str]
MACHINE = ("label", "image_version", "kernel", "vendor", "vm_size", "cpu", "cpus", "mem_gib", "disk", "disk_model", "disk_rotational", "discard_max_bytes")


def load(root: Path) -> list[Row]:
    rows: list[Row] = []
    for path in sorted(root.rglob("*.tsv")):
        with path.open(newline="") as handle:
            rows.extend(csv.DictReader(handle, delimiter="\t"))
    return rows


def spread(values: list[float]) -> str:
    if not values:
        return "–"
    return f"{statistics.median(values):.1f} ({min(values):.1f}–{max(values):.1f})"


def median_int(rows: list[Row], column: str) -> str:
    return f"{statistics.median(int(row[column]) for row in rows):.0f}"


def delete_seconds(row: Row) -> float:
    return float(row["rm_s"]) + float(row["sync_s"])


def workload_name(row: Row) -> str:
    return row["workload"].removeprefix("preinstalled:")


def table(header: list[str], body: list[list[str]]) -> None:
    print("| " + " | ".join(header) + " |")
    print("| " + " | ".join("---" for _ in header) + " |")
    for line in body:
        print("| " + " | ".join(line) + " |")
    print()


def headline(rows: list[Row]) -> None:
    groups: dict[tuple[str, str, str], dict[str, list[float]]] = defaultdict(lambda: {"on": [], "off": []})
    for row in rows:
        groups[(row["label"], row["vendor"], workload_name(row))][row["discard"]].append(delete_seconds(row))

    body = []
    for key, modes in sorted(groups.items()):
        on, off = modes["on"], modes["off"]
        ratio = f"{statistics.median(on) / statistics.median(off):.1f}×" if on and off and statistics.median(off) > 0 else "–"
        body.append([*key, spread(on), spread(off), ratio, f"{len(on)} / {len(off)}"])

    print("### `rm -rf` + `sync`, seconds: median (min–max)")
    print()
    table(["runner", "host", "deleted", "discard", "nodiscard", "slowdown", "n"], body)


def breakdown(rows: list[Row]) -> None:
    groups: dict[tuple[str, ...], list[Row]] = defaultdict(list)
    for row in rows:
        groups[(row["label"], row["disk_model"], workload_name(row), row["discard"])].append(row)

    print("<details><summary>Breakdown: rm, sync, time until discard requests stop, discard counters</summary>")
    print()
    table(
        ["runner", "disk model", "deleted", "discard", "rm s", "sync s", "drain s", "discard requests", "discard ms", "freed MiB"],
        [
            [
                *key,
                *(spread([float(row[column]) for row in group]) for column in ("rm_s", "sync_s", "drain_s")),
                *(median_int(group, column) for column in ("discard_ios", "discard_ticks_ms", "freed_mib")),
            ]
            for key, group in sorted(groups.items())
        ],
    )
    print("</details>")
    print()


def machines(rows: list[Row]) -> None:
    jobs = {(row["job_mode"], row["rep"], *(row[column] for column in MACHINE)) for row in rows}
    counts = Counter(job[2:] for job in jobs)
    print("### Machines")
    print()
    table(
        ["runner", "image", "kernel", "host", "VM size", "CPU", "vCPU", "GiB", "root disk", "disk model", "rotational", "discard max bytes", "jobs"],
        [[*machine, str(count)] for machine, count in sorted(counts.items())],
    )


def main() -> None:
    rows = load(Path(sys.argv[1]))
    headline(rows)
    breakdown(rows)
    machines(rows)


if __name__ == "__main__":
    main()
