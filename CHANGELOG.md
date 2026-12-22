# Changelog

## Unreleased

## v0.5.0

- Read a dense tuple member with `fit.variable!2("t:3:1")` or `chain.variable("t:3:1")`. Nested members and individual records in tuple arrays share the existing draw storage. [Tuple draws](docs/draws.md#read-tuple-members)

- Read a complex scalar or indexed coefficient with `fit.complexColumn("z")`. Access pooled draws or individual chains without copying the real and imaginary columns. [Complex draws](docs/draws.md#read-complex-draws)

- Write Phobos `Tuple` fields as Stan JSON data. The writer supports single-element tuples, nested tuples and rectangular arrays of tuples. Tuple elements use one-based positions even when named in D. Passing a bare `Tuple` to `writeStanJson` now fails at compile time. Supply the Stan variable name through a struct field or a string-keyed associative array such as `writeStanJson(sink, ["x": tuple(7.25)])`. [Tuple inputs](docs/manual.md#write-tuple-data)

- Write Phobos `Complex` values, rectangular arrays and `asStanArray` views as Stan JSON data. Named complex values now serialize as `[real, imaginary]` instead of an object with `re` and `im` fields. Passing a bare `Complex` to `writeStanJson` now fails at compile time. Put the value in a named struct field or use a string-keyed associative array such as `writeStanJson(sink, ["z": z])`. [Complex inputs](docs/manual.md#write-complex-data)

- The default branch is now `master`. Change Git references from `main` to `master` and change DUB selections that track `~main` to `~master`. Tagged releases are unaffected.

## v0.4.0

- Estimate the Monte Carlo standard error of a posterior mean with `mcseMean(column.byChain)` and its effective sample size with `essMean(column.byChain)`. Both accept a reusable `ConvergenceWorkspace`. [Mean diagnostics](docs/draws.md#estimate-the-monte-carlo-error-of-a-mean)

- Compute tail effective sample size with `essTail(column.byChain)` and reuse the same `ConvergenceWorkspace` as bulk ESS and R-hat. [Tail ESS example](docs/draws.md#compute-tail-effective-sample-size)

- Improve autocovariance precision for long, persistent chains in bulk ESS. Bulk and tail ESS now process both halves of a chain in one double-precision FFT.

## v0.3.0

- Compute native bulk effective sample size with `essBulk(column.byChain)` and reuse `ConvergenceWorkspace` for R-hat and ESS. [Bulk ESS example](docs/draws.md#compute-bulk-effective-sample-size)

- Compute rank-normalized split R-hat directly from a column’s chain traces. Reuse an optional workspace when checking multiple parameters. [R-hat example](docs/draws.md#compute-r-hat)

- `fit.columns` and `fit.variableNames` include the log density `lp__` with the model draws. `fit.samplerColumnNames` lists the other `__` labels.

- Select model and sampler columns independently by name or wildcard when reopening saved sampling chains with `readSampleFit(paths, variables, samplerColumns)`. [Selective loading](docs/draws.md#load-selected-columns)

- Use `fit.column(label)` to borrow a pooled scalar trace by its exact CSV label. Iterate `fit.columns` to summarize model coefficients in file order. [Column summary example](docs/draws.md#summarize-named-columns)

## v0.2.0

- Sampling fits pack each phase by scalar column, chain and saved iteration. Replace fit-level `series(indices)` with `element(indices).byChain` and `combinedSeries(indices)` with `element(indices).draws`. For a scalar, `variable!0(name).draws` returns the pooled read-only slice. Checked matrix variables support iteration over borrowed matrices in Phobos and Mir. [Draw examples](docs/draws.md#select-a-variable-across-chains)

## v0.1.0

CmdStanD brings CmdStan model compilation, inference and posterior analysis to D. The core uses Phobos and runs unmodified CmdStan executables. Python, R and Julia are unnecessary at runtime.

- Discover an existing CmdStan installation or explicitly install a supported official release with the checksum-verifying DUB installer. Check model syntax, inspect model metadata, compile with includes, save an executable or reuse a cached build.
- Supply observations and initial values using native D types or existing JSON files. Tune HMC or request fixed-parameter sampling. Run chains in parallel with progress callbacks, cancellation and timeouts.
- Inspect warmup and sampling draws separately. Read a scalar trace, index a dense multidimensional variable or traverse its values for each saved draw. Reopen retained chain CSVs across sessions for analysis or standalone generated quantities.
- Inspect per-chain HMC diagnostics, including divergences, tree-depth hits and E-BFMI. Obtain posterior summaries and convergence checks through the installed CmdStan tools.
- Optimize with Newton, BFGS or L-BFGS. Run mean-field or full-rank ADVI, single- or multi-path Pathfinder, or a standalone Laplace approximation from a fitted mode. Each method returns results specific to that calculation.
- Select the optional `cmdstand:mir` subpackage to stream strided or transposed input slices and access posterior variables through read-only ndslice views.

The tested CmdStan versions are 2.39.0 and 2.40.0. Compiler coverage includes LDC 1.43.0 on Linux, macOS and Windows and DMD 2.114.0 on Linux and Windows. Draws are stored in memory. Complex and tuple outputs are accessible by exact CSV column label. Zero-length dimensions produce no CSV columns from which to recover their shape.
