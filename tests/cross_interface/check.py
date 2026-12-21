"""Compare D-decoded columns to CmdStanPy's independent reader for the same run."""
import csv
import sys
from pathlib import Path

import cmdstanpy
import numpy as np
import stanio
from cmdstanpy.utils import stancsv

parent = Path(sys.argv[1])
for algorithm in ("lbfgs", "bfgs", "newton"):
    mode = cmdstanpy.from_csv(str(parent / f"optimize-{algorithm}-raw.csv"), method="optimize")
    with (parent / f"optimize-{algorithm}-parsed.csv").open(newline="") as stream:
        rows = csv.reader(stream)
        assert list(mode.column_names) == next(rows)
        history = np.array([[float(x) for x in row] for row in rows])
    assert history.shape[0] > 1
    np.testing.assert_array_equal(history, mode.optimized_iterations_np)
    np.testing.assert_array_equal(history[-1], mode.optimized_params_np)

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

with (parent / "sampler-diagnostics.csv").open(newline="") as stream:
    reported = list(csv.DictReader(stream))
assert len(reported) == draws.shape[1]
for chain, stats in enumerate(reported):
    def trace(name):
        return draws[:, chain, fit.column_names.index(name)]

    assert int(stats["chain"]) == fit.chain_ids[chain]
    assert int(stats["divergences"]) == np.count_nonzero(trace("divergent__"))
    max_depth = fit.metadata.cmdstan_config["max_depth"]
    assert int(stats["max_depth_hits"]) == np.count_nonzero(trace("treedepth__") >= max_depth)
    for label, column in [("mean_acceptance", "accept_stat__"), ("mean_stepsize", "stepsize__"),
                          ("mean_leapfrog", "n_leapfrog__"), ("mean_energy", "energy__")]:
        np.testing.assert_allclose(float(stats[label]), np.mean(trace(column)), rtol=1e-13)
    # ArviZ 0.22.0 _bfmi, using the N-1 sample variance for each individual chain.
    energy = trace("energy__")
    expected = np.mean(np.diff(energy) ** 2) / np.var(energy, ddof=1)
    np.testing.assert_allclose(float(stats["ebfmi"]), expected, rtol=1e-13)

# The D integration checked every coordinate of this array of non-square
# matrices against its Stan expression on both retained draws.
# Use CmdStanPy's own variable reshaper directly on the fixed-parameter CSV.
# Its header records requested warmup but its sampler emits no warmup rows.
header, values = stanio.read_csv(str(parent / "fixed-draws.csv"))
variables = stanio.parse_header(header)
matrices = variables["A"].extract_reshape(values[0])
assert matrices.shape == (2, 2, 3, 4)
for group, row, column in np.ndindex(2, 3, 4):
    expected = 100 * (group + 1) + 10 * (row + 1) + column + 1
    np.testing.assert_array_equal(matrices[:, group, row, column], [expected, expected])

# StanIO reconstructs whole tuples. Check the same members accessed by CSV path in D.
nested = variables["t_out"].extract_reshape(values[0])
records = variables["records_out"].extract_reshape(values[0])
assert nested.shape == (2,) and records.shape == (2, 2)
for draw in range(2):
    matrix, z = nested[draw][1]
    np.testing.assert_array_equal(matrix, [[11, 12, 13], [21, 22, 23]])
    assert z == 7.5 - 8.25j
    np.testing.assert_array_equal(records[draw, 1][1], [21.25, 22.25, 23.25])

# The prediction run supplied the fitted chains in reverse order, with saved warmup.
for i, source in enumerate(reversed(paths)):
    posterior = cmdstanpy.from_csv(str(source)).stan_variable("theta")
    with (parent / f"prediction-{i}.csv").open(newline="") as stream:
        generated = list(csv.DictReader(line for line in stream if line.strip() and not line.startswith("#")))
    np.testing.assert_allclose([float(row["expected_successes"]) for row in generated],
                               20 * posterior, rtol=1e-14, atol=1e-14)
    assert all(0 <= int(row["successes"]) <= 20 for row in generated)

mode = cmdstanpy.from_csv(str(parent / "optimize-lbfgs-raw.csv"), method="optimize")
with (parent / "mode-prediction.csv").open(newline="") as stream:
    row, = csv.DictReader(line for line in stream if line.strip() and not line.startswith("#"))
np.testing.assert_allclose(float(row["expected_successes"]), 20 * mode.optimized_params_dict["theta"],
                           rtol=1e-14, atol=1e-14)

for algorithm in ("meanfield", "fullrank"):
    directory = parent / algorithm
    path, = directory.glob("run-*/output.csv")
    advi = cmdstanpy.from_csv(str(path), method="variational")
    with (directory / "parsed.csv").open(newline="") as stream:
        rows = csv.reader(stream)
        assert list(advi.column_names) == next(rows)
        parsed = np.array([[float(x) for x in row] for row in rows])
    np.testing.assert_array_equal(parsed[0], advi.variational_params_np)
    np.testing.assert_array_equal(parsed[1:], advi.variational_sample)

    with (directory / "prediction.csv").open(newline="") as stream:
        generated = list(csv.DictReader(line for line in stream if line.strip() and not line.startswith("#")))
    theta = advi.variational_sample[:, advi.column_names.index("theta")]
    np.testing.assert_allclose([float(row["expected_successes"]) for row in generated],
                               20 * theta, rtol=1e-14, atol=1e-14)


def check_pathfinder(directory, name, count):
    result = cmdstanpy.from_csv(str(directory / f"{name}-raw.csv"), method="pathfinder")
    with (directory / f"{name}-parsed.csv").open(newline="") as stream:
        rows = csv.reader(stream)
        assert next(rows) == list(result.column_names)
        parsed = np.array([[float(x) for x in row] for row in rows])
    assert len(parsed) == count
    np.testing.assert_array_equal(parsed, result.draws())
    return result


for paths in (1, 2):
    for request_psis in (False, True):
        directory = parent / f"pathfinder-{paths}-{'psis' if request_psis else 'raw'}"
        resampled = paths > 1 and request_psis
        combined = check_pathfinder(directory, "combined", 7 if resampled else 30 * paths)
        assert combined.is_resampled == resampled
        if request_psis:
            for path_id in range(1, paths + 1):
                saved = check_pathfinder(directory, f"path-{path_id}", 30)
                np.testing.assert_array_equal(saved.method_variables()["path__"], path_id)

partial_dir = parent / "pathfinder-partial"
partial = check_pathfinder(partial_dir, "combined", 30)
assert not partial.is_resampled
np.testing.assert_array_equal(partial.method_variables()["path__"], 2)
check_pathfinder(partial_dir, "path-2", 30)

# CmdStanPy's Laplace result uses these readers to assemble its numerical table.
# Its high-level from_csv additionally tries to reopen the mode as an optimizer
# fit, including for the JSON mode used by the calculate_lp=false case.
for name, calculate_lp in (("laplace", True), ("laplace-no-lp", False)):
    comments, header, lines = stancsv.parse_comments_header_and_draws(parent / f"{name}-raw.csv")
    config = stancsv.parse_config(comments)
    assert config["method"] == "laplace" and config["jacobian"] == 0
    assert config["calculate_lp"] == calculate_lp and config["draws"] == 20
    with (parent / f"{name}-parsed.csv").open(newline="") as stream:
        rows = csv.reader(stream)
        names = next(rows)
        assert names == header.split(",")
        parsed = np.array([[float(x) for x in row] for row in rows])
    np.testing.assert_array_equal(parsed, stancsv.csv_bytes_list_to_numpy(lines))
    theta = parsed[:, names.index("theta")]
    mode_theta = mode.optimized_params_dict["theta"]
    # In logit coordinates, minus the second derivative of the Bernoulli
    # log likelihood is N * theta * (1 - theta). CmdStan estimates it numerically.
    displacement = np.log(theta / (1 - theta)) - np.log(mode_theta / (1 - mode_theta))
    expected_log_q = -0.5 * 10 * mode_theta * (1 - mode_theta) * displacement**2
    np.testing.assert_allclose(parsed[:, names.index("log_q__")], expected_log_q, rtol=1e-7, atol=1e-12)
    log_p = parsed[:, names.index("log_p__")]
    if calculate_lp:
        np.testing.assert_allclose(log_p, 2 * np.log(theta) + 8 * np.log1p(-theta), rtol=1e-13)
    else:
        assert np.isnan(log_p).all()
