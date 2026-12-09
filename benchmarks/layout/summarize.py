"""Aggregate a run.py result stream without rounding individual trials."""
import csv
from collections import defaultdict
from statistics import median
import sys


def main():
    groups = defaultdict(list)
    with open(sys.argv[1], newline="") as source:
        for row in csv.DictReader(source):
            key = tuple(row[k] for k in ("chains", "draws", "columns", "order", "operation"))
            groups[key].append(row)
    writer = csv.writer(sys.stdout, lineterminator="\n")
    writer.writerow(["chains", "draws", "columns", "order", "operation", "trials",
                     "min_ns", "median_ns", "max_ns", "median_process_peak_KiB"])
    for key, rows in groups.items():
        ns = [int(r["ns"]) for r in rows]
        rss = [int(r["peak_KiB"]) for r in rows if r["peak_KiB"]]
        writer.writerow([*key, len(ns), min(ns), median(ns), max(ns), median(rss) if rss else ""])


if __name__ == "__main__":
    main()
