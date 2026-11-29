"""Compare D-decoded columns to CmdStanPy's independent reader for the same run."""
import csv
import sys
from pathlib import Path

import cmdstanpy
import numpy as np
import stanio

parent = Path(sys.argv[1])
run, = parent.glob("run-*")
paths = sorted(run.glob("chain-*/draws.csv"))
fit = cmdstanpy.from_csv([str(path) for path in paths])
draws = fit.draws(inc_warmup=False)
for chain, path in enumerate(paths):
    with (parent / f"parsed-{chain + 1}.csv").open(newline="") as stream:
        rows = csv.reader(stream)
        assert list(fit.column_names) == next(rows)
        parsed = np.array([[float(x) for x in row] for row in rows])
    np.testing.assert_array_equal(parsed, draws[:, chain, :])
print(f"Matched {draws.shape} draws/chain/column array with CmdStanPy {cmdstanpy.__version__}")

# The D integration checked every coordinate of this array of non-square
# matrices against its Stan expression on both retained draws.
# Use CmdStanPy's own variable reshaper directly on the fixed-parameter CSV.
# Its header records requested warmup but its sampler emits no warmup rows.
header, values = stanio.read_csv(str(parent / "fixed-draws.csv"))
matrices = stanio.parse_header(header)["A"].extract_reshape(values[0])
assert matrices.shape == (2, 2, 3, 4)
for group, row, column in np.ndindex(2, 3, 4):
    expected = 100 * (group + 1) + 10 * (row + 1) + column + 1
    np.testing.assert_array_equal(matrices[:, group, row, column], [expected, expected])
