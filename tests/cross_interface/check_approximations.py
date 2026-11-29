"""Compare optimizer and approximate posterior tables with CmdStanPy's CSV decoding."""
import csv
from pathlib import Path

import cmdstanpy
import numpy as np
from cmdstanpy.utils import stancsv


def check_approximations(parent: Path) -> None:
    for name in ("optimize", "pathfinder", "laplace"):
        raw = parent / f"{name}-raw.csv"
        _, header, lines = stancsv.parse_comments_header_and_draws(raw)
        # CmdStanLaplace uses these readers internally. Its high-level importer
        # also requires a separate optimization fit, even for JSON modes.
        expected = stancsv.csv_bytes_list_to_numpy(lines)
        if name == "optimize":
            fit = cmdstanpy.from_csv(str(raw), method=name)
            np.testing.assert_array_equal(fit.optimized_params_np, expected[-1])
        if name == "pathfinder":
            fit = cmdstanpy.from_csv(str(raw), method=name)
            np.testing.assert_array_equal(fit.draws(), expected)
        with (parent / f"{name}-parsed.csv").open(newline="") as stream:
            rows = csv.reader(stream)
            assert next(rows) == header.split(",")
            parsed = np.array([[float(x) for x in row] for row in rows])
        np.testing.assert_array_equal(parsed, expected)
        print(f"Matched {name} table {expected.shape} with CmdStanPy")
