# Pathfinder

Pathfinder uses L-BFGS paths to construct approximate posterior draws. The `draws` table owns its numeric columns. Its variable views use the same iteration-first axes as sampling outputs. Pathfinder rows have no warmup or MCMC chain semantics.

```d
PathfinderOptions options;
options.numPaths = 4;
options.numDraws = 200;
options.numPsisDraws = 250;
options.run.seed = 431u;
auto fit = model.pathfinder(data, options);
auto theta = fit.draws.variable("theta").series();
auto pathIds = fit.draws.column("path__");
```

A complete single-path result contains `numDraws` draws. For multiple paths, the default importance-resampling step returns `numPsisDraws` rows, including possible repetitions. Turning off `calculateLp` or `psisResample` returns draws from the successful paths. Some `lp__` entries can be NaN with log-density evaluation disabled. `path__` gives the originating CmdStan path ID. A successful path may contribute no rows after resampling. For a live fit, `fit.successfulPaths` records how many paths completed. When reopening a resampled CSV that omits some path IDs, this count is unknown unless you pass the complete stdout log from the same run to `readPathfinder(csv, stdoutLog)`.

CmdStan writes `path__` with the same significant-digit precision as the draws. Keep the default `sigFigs` or choose a precision that preserves every requested ID. For example, 11 paths require at least two significant digits. Both CSV readers reject configurations that can round path IDs.

Set `options.run.threads` on a threaded model to let CmdStan evaluate multiple paths concurrently. Set `options.run.initial` to one shared JSON file or assign one file per path to `options.initialPerPath`. CmdStanD copies the named files into the run directory so adjacent numbered files and commas in caller paths cannot change which initial values are used. To retain individual path draws and L-BFGS JSON diagnostics, set both `options.saveSinglePaths = true` and `options.run.outputDir`.

```d
auto files = fit.savedPath(0); // With saveSinglePaths and outputDir set.
auto rawDraws = readPathfinderPath(files.csv);
```

Use `readPathfinder` for the primary CSV and `readPathfinderPath` for an individual path file. Both readers require the original CmdStan configuration and timing footer. A reopened table owns its data independently of the file. To revisit a saved individual path in a later session, pass its CSV path directly to `readPathfinderPath`.

Inspect the run's stdout and stderr for path-specific warnings. CmdStan can finish a multi-path run when an individual path fails. Its per-path CSV can then contain only comments. `readPathfinderPath` requires a complete path. On CmdStan 2.39.0 and 2.40.0, a failed path can also yield an unreliable combined PSIS result when saving individual paths. For an imported run, either `save_single_paths=1` or a nonempty `diagnostic_file` enables individual writers. The high-level reader rejects that combination when the log reports partial success. A CSV alone may lack that evidence, so retain the log alongside the primary CSV. If final sampling falls back to the draws used to estimate the evidence lower bound, an individual path can also contain fewer draws than requested. CmdStanD checks the counts and keeps the run directory on decoding failure. Use the low-level `runPathfinder` to inspect the original files and logs directly.

`runPathfinder` accepts an executable, existing data JSON and an output parent for a file-oriented run. `readPathfinder` imports the primary CSV without requiring a CmdStan installation. The [CmdStan Pathfinder interface tests](https://github.com/stan-dev/cmdstan/blob/v2.40.0/src/test/interface/pathfinder_test.cpp) cover file naming and draw counts. [CmdStanPy's Pathfinder result](https://github.com/stan-dev/cmdstanpy/blob/v1.3.2/cmdstanpy/stanfit/pathfinder.py) identifies resampling from the recorded options.
