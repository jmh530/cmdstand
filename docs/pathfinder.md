# Pathfinder

Pathfinder uses L-BFGS paths to construct approximate posterior draws. The `draws` table owns its numeric columns. Its variable views use the same iteration-first axes as sampling outputs. Pathfinder rows have no warmup or MCMC chain semantics.

```d
PathfinderOptions options;
options.numPaths = 4;
options.numDraws = 200;
options.numPsisDraws = 250;
options.run.seed = 431;
auto fit = model.pathfinder(data, options);
auto theta = fit.draws.variable("theta").series();
auto pathIds = fit.draws.column("path__");
```

For one path, CmdStan returns `numDraws` draws. For multiple paths, the default importance-resampling step returns `numPsisDraws` rows, including possible repetitions. Turning off `calculateLp` or `psisResample` returns draws from the successful paths. Some `lp__` entries can be NaN with log-density evaluation disabled. `path__` gives the originating CmdStan path ID. A successful path may contribute no rows after resampling.

Set `options.run.threads` on a threaded model to let CmdStan evaluate multiple paths concurrently. Set `options.run.initial` to one shared JSON file or assign one file per path to `options.initialPerPath`. CmdStanD copies the named files into the run directory so adjacent numbered files and commas in caller paths cannot change which initial values are used. To retain individual path draws and L-BFGS JSON diagnostics, set both `options.saveSinglePaths = true` and `options.run.outputDir`.

```d
auto files = fit.savedPath(0); // With saveSinglePaths and outputDir set.
auto rawDraws = readPathfinderPath(files.csv);
```

Inspect the run's stdout and stderr for path-specific warnings. CmdStan can finish a multi-path run when an individual path fails. Its per-path CSV can then contain only comments. `readPathfinderPath` requires a complete path. On 2.39.0 and 2.40.0, a failed path can also yield an incomplete combined PSIS CSV when saving individual paths. CmdStanD checks the row count and keeps the run directory on decoding failure.

`runPathfinder` accepts an executable, existing data JSON and an output parent for a file-oriented run. `readPathfinder` imports the primary CSV without requiring a CmdStan installation. The [CmdStan Pathfinder interface tests](https://github.com/stan-dev/cmdstan/blob/v2.40.0/src/test/interface/pathfinder_test.cpp) cover file naming and draw counts. [CmdStanPy's Pathfinder result](https://github.com/stan-dev/cmdstanpy/blob/v1.3.2/cmdstanpy/stanfit/pathfinder.py) identifies resampling from the recorded options.
