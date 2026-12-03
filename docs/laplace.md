# Standalone Laplace approximation

Standalone Laplace fits a Gaussian approximation using the curvature at a supplied mode in unconstrained parameter space, then samples from that Gaussian. CmdStan writes the model parameters in constrained coordinates. The resulting table has one row per approximate draw.

```d
OptimizeOptions optimizer;
optimizer.jacobian = true;
auto mode = model.optimize(data, optimizer);

LaplaceOptions options;
options.draws = 500;
options.run.seed = 431u;
auto fit = model.laplace(data, mode, options);
auto theta = fit.draws.column("theta"); // Bernoulli model
```

The optimizer and Laplace approximation must use the same data, parameterization and Jacobian setting. With an optimizer result or CSV, CmdStanD inherits the setting and rejects an explicit mismatch. Set the optimizer's Jacobian adjustment to true when approximating the posterior density in unconstrained coordinates. For bounded parameters, that density can have its maximum at a different parameter value from the constrained-space density. CmdStanD checks the final termination code and rejects optimizations that hit the iteration limit.

A saved optimizer CSV from another session or CmdStan interface can be passed as the mode filename. CmdStanD takes the **last** optimizer row, including when the optimizer saved intermediate iterations. It streams the CSV, validates the history and writes its final row unchanged to a single-row mode file in the new run directory because CmdStan 2.39 and 2.40 read the first row. The same staging supports transient optimizer results after their files have been removed. [CmdStan mode reader](https://github.com/stan-dev/cmdstan/blob/v2.40.0/src/cmdstan/command_helper.hpp#L426-L490)

A native named JSON object, a JSON filename or a `JsonFile` can also supply the constrained parameter values. A usable approximation requires a local maximum with a negative-definite Hessian in unconstrained coordinates. JSON inputs carry no Jacobian or convergence metadata. Set `options.jacobian` to match how the mode was found. Its upstream default is true. For a scalar Bernoulli model with a known mode, for example, use `model.laplace(data, ["theta": 0.25], options)`.

`log_q__` is the unnormalized Gaussian log density and `log_p__` is the target log density. Setting `calculateLp = false` skips the target evaluation at each draw and leaves `log_p__` as NaN. CmdStan still evaluates the target at the mode to estimate its curvature. A NaN in the Gaussian log density makes the approximation unusable. The fit reader rejects that output, and the low-level `runLaplace` keeps the raw CSV and logs for inspection. These are approximate draws from a single fitted mode. The fit has no MCMC warmup, chains or convergence statistics.

Set `options.run.outputDir` to retain the output, logs and any staged mode file. `runLaplace` provides a file-oriented API that always retains the run. `readLaplace` reopens its output into owned numerical arrays, even if the mode file has been removed. CmdStanPy 1.3.2's high-level Laplace importer also tries to reopen the recorded mode as a separate optimization fit, so it can fail for JSON modes and staged single-row files.
