# CmdStanD

CmdStanD is an independent D interface to CmdStan. It compiles Stan models and runs them as external processes, passing native D data and returning in-memory results. The DUB package is `cmdstand` and the import is `cmdstan`. The standalone core uses Phobos. Reading a saved chain or writing data works without CmdStan.

## First run

Use DUB and a D compiler. The tested versions are LDC 1.43.0 on Linux, macOS and Windows, and DMD 2.114.0 on Linux and Windows. Earlier compiler versions are unverified. To compile and run a model, configure a C++ toolchain and GNU Make for CmdStan 2.39.0 or 2.40.0. Set `CMDSTAN` to an existing installation or use the [opt-in installer](#install-cmdstan-from-a-checkout).

From the CmdStanD checkout, run the included Bernoulli example. It fits the success probability for ten observations, then prints the draw count and first value of `theta` for each of two chains.

```sh
dub run --root=examples/bernoulli -- examples/bernoulli/bernoulli.stan
```

To use a checkout in your own DUB project, add `"cmdstand": {"path": "../cmdstand"}` under `dependencies` in `dub.json`, adjusting the path to the checkout. Once v0.1.0 is published in the DUB registry, use `dub add cmdstand@0.1.0` from your project. For Mir slices, use `dub add cmdstand:mir@0.1.0`. [Mir input and output](#select-a-matrix-with-mir)

For a separate worked example, use the bundled CSV to [plot a scalar trace and compute a matrix determinant at each draw](#analyze-and-plot-a-chain).

To fit a model from your own DUB application, inspect its chains, and use the saved draws to predict in a later session, follow the [inference walkthrough](docs/inference-workflow.md).

## Start with files

```d
import cmdstan.csv : readSampleCsv;

auto chain = readSampleCsv("draws.csv");
const(double)[] theta = chain.column("theta");
auto warmup = chain.warmupColumn("theta");
```

Columns use the exact labels in the CSV, including one-based Stan indices such as `beta.1`. Both accessors return views into owned D storage. The input file can be closed or removed after reading.

For a dense variable, use the base variable name. The first axis is saved iteration, followed by one axis per numeric index in the CSV label. Variable coordinates use zero-based D indices.

```d
auto m = chain.variable("m");          // For a 2-by-3 matrix with n draws:
auto shape = m.shape;                  // [n, 2, 3]
auto strides = m.strides;              // [1, n, 2*n], in doubles
assert(m.series(1, 2) is chain.column("m.2.3"));
auto warmup = chain.warmupVariable("m");
```

`data` exposes the flat read-only slice for just this variable and phase. The view keeps that storage alive. Look up a view once before looping over its elements.

### Reopen saved sampling chains

Pass the chain CSVs from a run to `readSampleFit` in the order you want to analyze them. It returns the same `SampleFit` as `model.sample` and works without a CmdStan installation.

```d
import cmdstan.sampling : readSampleFit;

auto fit = readSampleFit("chain-1/draws.csv", "chain-2/draws.csv");
auto theta = fit.chain(1).column("theta");  // Second file supplied
auto warmup = fit.chain(1).warmupColumn("theta");
```

You can also pass an array of paths. For multiple files the reader checks distinct recorded chain IDs (including zero), the model name, column names and order, sampler algorithm and engine, iteration counts, thinning, and warmup retention. For native multi-chain runs, CmdStan records the starting ID in every header. Keep the original output filenames so the importer can identify each chain, even when you pass a subset or change the order. Choose files from the same analysis: two runs on different data can have identical headers. The fit owns its draws and leaves the CSVs in place. Its `seed` is the common recorded seed, or zero when seeds differ or are missing.

### Analyze and plot a chain

The [draw traces example](examples/draws/app.d) follows a scalar parameter through a chain and computes a second trace by taking the determinant of a 2×2 matrix at each saved draw. From the repository root, run:

```sh
dub run --quiet --root=examples/draws -- examples/draws/square.csv > traces.csv
```

For the hand-authored example, the scalar trace is `[1, 4, 7]` (mean 4) and the determinant trace is `[5, -2, 6]` (mean 3). The CSV on standard output has one row per saved draw. For example, to plot both traces in gnuplot:

```gnuplot
set datafile separator ","
set xlabel "Saved draw"
plot "traces.csv" using 1:2 with linespoints title "theta", \
     "traces.csv" using 1:3 with linespoints title "det(A)"
```

### How draws are stored

Use `fit.variable("A")` to select a model variable across chains. Its shape starts with chain and saved iteration, followed by the Stan indices. For a matrix, `fit.variable("A").series(0, 1)` returns a read-only trace per chain for Stan's `A[1, 2]`. Use `combinedSeries(0, 1)` when a plot or calculation needs one contiguous array. It copies draws in chain order. The default phase contains sampling draws; pass `DrawPhase.warmup` to select saved warmup. Each entry of `byChain` is a `DrawView` that also works with the optional Mir adapter.

Inspect `fit.variableNames` and `fit.samplerColumnNames` to discover available outputs. Complex and tuple outputs can be read by exact CSV column label on a chain. Variables with zero-length dimensions emit no columns, so a CSV cannot establish their presence or shape. `fit.chain(i).metadata` reports sampler settings; `fit.chain(i).timing` reports the recorded phase durations in seconds when available.

Use `fit.samplerDiagnostics()` to inspect divergent transitions, maximum-depth hits, acceptance, step sizes, leapfrog steps and energies in the retained HMC draws. Each entry in `diagnostics.chains` identifies its chain. For example, `diagnostics.totalDivergences` counts divergences across chains and `diagnostics.minimumEbfmi` gives the lowest chain E-BFMI. Inspect `.isNull` before reading `.get` when a statistic may be unavailable, such as E-BFMI for constant energy or a tree-depth count for static HMC.

CmdStan writes one saved draw per CSV row. Within that row it walks down each matrix column before moving to the next column. Here are the matrix columns from the example:

| Saved draw | A.1.1 | A.2.1 | A.1.2 | A.2.2 |
|---|---:|---:|---:|---:|
| 1 | 2 | 1 | 3 | 4 |
| 2 | 1 | 3 | 2 | 4 |
| 3 | 3 | 0 | 1 | 2 |

**To follow a coefficient, read down the table.** CmdStanD stores each of these columns contiguously, so `a.series(0, 1)` gives a view of `[3, 2, 1]`, the trace for Stan's `A[1, 2]`. Stan indices start at one and D indices start at zero.

**To work with a whole draw, read across the table.** For draw 1, the matrix rows are `[2, 3]` and `[1, 4]`, giving determinant `2*4 - 3*1 = 5`. In CmdStanD's buffer, the first value of each coefficient trace belongs to that draw. For a numerical routine that accepts strides, the distances between adjacent rows and adjacent columns are `N` and `N*R` doubles, respectively, for `N` saved draws and `R` matrix rows. A routine that requires a packed row-major matrix needs the entries copied in row order. The example computes directly from the traces.

**What about an array of matrices?** Suppose the model declares `array[2] matrix[3, 4] A`, one matrix per group. The axes of the view are saved draw, group, row, and column. To follow the bottom-right entry of the second group's matrix through the chain:

```d
auto a = chain.variable("A");
auto n = chain.sampleCount;
assert(a.shape == [n, 2, 3, 4]);
assert(a.strides == [1, n, 2*n, 6*n]);
assert(a.series(1, 2, 3) is chain.column("A.2.3.4"));
```

**What can a CSV tell you about the Stan type?** The labels give the indexed extents. The model declaration tells you what each axis means. For example, a `vector[3]`, a `row_vector[3]`, and an `array[3] real` all produce the labels `x.1, x.2, x.3`. Use the declaration to choose row or column orientation for linear algebra. See the [CmdStan CSV format](https://mc-stan.org/docs/cmdstan-guide/stan_csv_apdx.html).

### Select a matrix with Mir

Add the optional DUB dependency `cmdstand:mir` and import `cmdstan.mir : asSlice`. Use one selector for each axis, starting with the saved draw. An integer fixes one coordinate. A range keeps that axis, and `0 .. $` keeps its full length. For the array of matrices above:

```d
import cmdstan.mir : asSlice;

auto draws = a.asSlice;                         // [draw, group, row, column]
auto trace = draws[0 .. $, 1, 2, 3];            // One entry across all draws
auto matrices = draws[0 .. $, 1, 0 .. $, 0 .. $]; // All matrices for group 1 (zero-based)
foreach (matrix; matrices) { /* use matrix[row, col] */ }
assert(matrices[0][2, 3] == trace[0]);         // Random access to the first matrix
```

The first bracket expression returns a native Mir slice with one axis per range, or a single value if every selector is an integer. A slice shares the draw buffer, keeps it alive, and exposes its elements as read-only. The selected matrix retains its row and column strides. To call an in-place factorization, copy the selected matrix into a writable workspace of the layout that routine expects. You can reuse the workspace for successive draws.

The [Mir example](examples/mir-draws/app.d) follows a scalar trace and computes a determinant directly from each strided 2×2 matrix. Run it from the repository root to produce the same three plotting columns as the core example:

```sh
dub run --quiet --root=examples/mir-draws -- examples/draws/square.csv > traces.csv
```

### Supply a Mir slice

Use `asStanArray` for an ndslice field in the same struct or string-keyed associative array you would pass to `model.sample` or `writeStanJson`. The writer reads logical coordinates directly from the view. A transpose or stride changes which elements appear in JSON without packing a temporary matrix. The view borrows its input until serialization finishes.

```d
import cmdstan.json : writeStanJson;
import cmdstan.mir : asStanArray;
import mir.ndslice.dynamic : transposed;
import mir.ndslice.slice : sliced;

auto columns = [1, 2, 3, 10, 20, 30].sliced(2, 3);
writeStanJson("data.json", ["X": columns.transposed.asStanArray]);
// X is [[1,10],[2,20],[3,30]], suitable for Stan matrix[3, 2] X.
```

The [Mir linear regression example](examples/mir-regression/app.d) samples with a transposed design matrix, exposes the coefficients as read-only Mir slices, and checks all fitted means against the input rows. With CmdStan configured, run `dub run --root=examples/mir-regression -- examples/mir-regression/regression.stan` from the repository root.

## Set up CmdStan and sample

If you already use CmdStan, pass its root to `CmdStan.at(path)` or set `CMDSTAN`. With `CMDSTAN` unset, `CmdStan.discover()` looks for versioned installations under `~/.cmdstan`. CmdStanD tests releases 2.39.0 and 2.40.0.

### Install CmdStan from a checkout

The optional `cmdstand:install` executable installs an official CmdStan release. First install a C++17 toolchain and GNU Make. On macOS use the Xcode Command Line Tools. On Windows use MSYS2 UCRT64 GCC and `mingw32-make`, with the UCRT64 `bin` and MSYS2 `usr/bin` directories on PATH. Extraction requires `tar`, and downloading requires `curl`. On Linux, the installer selects the x86-64 or AArch64 archive. Upstream also documents manual and conda installation, including options for other architectures. [CmdStan installation guide](https://mc-stan.org/docs/cmdstan-guide/installation.html)

Run the installer from the CmdStanD repository root.

```sh
dub run :install -- --release=2.40.0 --jobs=2
```

The command verifies the archive against its pinned SHA-256 digest and builds under `~/.cmdstan/cmdstan-2.40.0` by default. Choose a different parent with `--dir=PATH` and point `CMDSTAN` at the versioned directory printed on success. Use a Make-compatible path without spaces, such as `C:\stan` on Windows. If your temporary directory contains spaces, set `CompileOptions.stagingRoot` to a compatible path for model compilation.

Pass `--archive=PATH` to install from a matching official tarball offline. Use `--cache` to reuse verified archives under `DIR/cmdstan-archives`. If a cached archive is corrupt, the installer fetches and verifies a fresh copy. An invalid explicitly supplied archive stops the installation. Installation requires a new destination. If extraction or compilation fails, inspect the marked incomplete directory, resolve the build error, then remove that incomplete directory before retrying.

### Compile and run the Bernoulli model

```d
import cmdstan;

struct Survey { int N; int[] y; }
auto stan = CmdStan.discover();
auto model = stan.compile("bernoulli.stan");
scope (exit) model.close();

SampleOptions options;
options.chains = options.parallelChains = 2;
options.seed = 12345;

auto fit = model.sample(Survey(10, [0, 1, 0, 0, 0, 0, 0, 0, 0, 1]), options);
auto theta = fit.chain(0).column("theta");
```

Run the example from `examples/bernoulli` with `dub run`. The model compiles once per handle. Call `sample` again to reuse it. `SampleOptions` defaults to one chain, 1,000 warmup and 1,000 sampling iterations, thinning by one, and discarded warmup. Set `zeroInit` for zero initialization on the unconstrained scale. A positive seed applies to every chain. The default chain IDs start at one, and `chainIds` sets them in launch order. The fit exposes the seed used.

For direct control, use `writeStanJson(path, data)` and `runSample(executable, JsonFile(path), outputParent, options)`. The latter retains per-chain CSV, configuration, stdout and stderr below a unique run directory. The convenience API accepts the same `JsonFile`, a struct, string-keyed associative array, or named `JSONValue` object. Set `options.outputDir` to retain its artifacts. Otherwise it removes successful run files after parsing. Exceptions identify failed build or run directories for inspection and removal. Cooperative cancellation uses a `Cancellation` object in the options.

### Reuse a build by source

Set `CompileOptions.cacheDir` to a writable directory you control. On stock CmdStan 2.39.0 and 2.40.0, repeated calls with matching inputs can skip Make and the C++ compiler. Each returned model owns a private executable and a copy of the original build log. You can close one handle while using another.

```d
auto stan = CmdStan.discover();
CompileOptions build;
build.cacheDir = ".cmdstan-cache";
auto first = stan.compile("bernoulli.stan", build);
scope (exit) first.close();
auto second = stan.compile("bernoulli.stan", build);
scope (exit) second.close();
first.close();
auto fit = second.sample(data);
```

The cache keeps the latest eligible build for each installation and source path. A changed nested include, changed settings, or a missing or damaged artifact triggers compilation. Set `build.forceRebuild = true` to request a fresh build and replace the entry on success. A failed rebuild leaves the previous entry available. With an empty `cacheDir`, every call compiles fresh.

Reuse is best effort. After changing native headers or libraries, rebuild CmdStan as needed and force a new model build. Use a trusted local filesystem because the cache contains executables. To reclaim space, remove the cache directory when no compile calls are active.

### Save a model for later sessions

`save` creates a directory and returns the absolute path to the executable inside it. Choose a new directory outside the temporary build. Keep the returned path for the next session.

```d
auto model = CmdStan.discover().compile("bernoulli.stan");
scope (exit) model.close();
auto savedPath = model.save("saved bernoulli");
model.close();

// In a later session, supply the saved path.
auto savedModel = CompiledModel.open(savedPath);
scope (exit) savedModel.close();
auto fit = savedModel.sample(data);
```

You can also open an executable built directly by CmdStan. Opening borrows the file without running Make or looking up an installation. You own the saved files and decide when to rebuild after source changes. Keep the executable on a compatible system with its runtime libraries available. On Windows, saving also copies an adjacent `tbb.dll` when present.

### Choose initial parameter values

For NUTS tuning, custom chain IDs, inverse metrics, static HMC and fixed-parameter simulation, see the [sampling guide](docs/sampling.md).

Pass a named object as the third argument to `sample` to share one starting point across chains. Pass an array with one object for each chain to choose distinct starting points. Use the parameter names and constrained values from the Stan model. For example, a Bernoulli probability `theta` can start at 0.25:

```d
struct Init { double theta; }
SampleOptions options;
options.chains = 2;
auto sharedFit = model.sample(data, options, Init(0.25));
auto separateFit = model.sample(data, options, [Init(0.25), Init(0.75)]);
```

Entry zero initializes the first chain in launch order. With the default IDs this is chain 1. With `chainIds = [7, 3]`, it is chain 7, even when chains run one at a time. Structs, string-keyed associative arrays, and JSON objects use the same serializer as model data. CmdStanD writes these initial values inside the run directory, which follows the usual `outputDir` retention rules.

For existing files, pass a `JsonFile` or an array of them to either `model.sample(data, options, initial)` or `runSample(executable, dataFile, outputParent, options, initial)`. Initialization filenames must end in lowercase `.json`. Relative file paths start at the caller's working directory, and the caller retains ownership. Omit the argument for CmdStan's default initialization, or set `zeroInit` for zero on the unconstrained scale. When supplying explicit initial values, leave `zeroInit` false and `initRadius` unset. Combining either setting with explicit values raises `SamplingException`.

### Inspect compiler warnings

Set `warnPedantic` to request extra checks from stanc, such as warnings about distribution arguments on unusually large scales. If your CmdStan installation already enables pedantic warnings, both settings preserve them. Read `buildLogPath` while the model is open. Every successful build has a log, and `close()` removes it along with the executable.

```d
import std.file : readText;

CompileOptions build;
build.warnPedantic = true;
auto model = stan.compile("models/survey.stan", build);
scope (exit) model.close();
auto diagnostics = readText(model.buildLogPath);
```

### Use threads within a chain

For a model that distributes work with `reduce_sum`, request thread support when compiling and choose the number of threads when sampling:

```d
import cmdstan;

CompileOptions build;
build.enableThreads = true;
auto model = CmdStan.discover().compile("models/threaded_likelihood.stan", build);
scope (exit) model.close();

SampleOptions options;
options.chains = 4;
options.parallelChains = 2;
options.threadsPerChain = 3;
auto fit = model.sample(JsonFile("data.json"), options);
```

This runs four chains, two at a time, with up to three Stan threads per active chain. The default is one thread per chain. For an existing thread-enabled executable, pass the same sampling options to `runSample`. An executable built without thread support rejects requests above one and the sampler reports the child error.

### Models with Stan includes

Use `stan.modelInfo("model.stan")` to check syntax and types before compiling C++. The returned stanc JSON describes inputs, parameters, transformed parameters, generated quantities and included files. For example, `info["parameters"]["theta"]["dimensions"].integer` is zero for a scalar. Pass an array of include directories as the second argument to use the same search order as compilation.

If `models/survey.stan` contains `#include helpers/centered.stan`, put the helper at `models/helpers/centered.stan` and call `stan.compile("models/survey.stan")` as usual. For shared libraries, add directories in the order you want them searched:

```d
CompileOptions build;
build.includePaths = ["shared Stan functions", "vendor/stan"];
auto model = stan.compile("models/survey.stan", build);
scope (exit) model.close();
```

The model's directory is searched first for every include, including nested ones. Relative entries in `includePaths` resolve from the calling program's working directory. Spaces are supported. An additional directory's absolute path must fit in stanc's comma-separated list, so it cannot contain a comma. For a model with includes, runtime line numbers refer to the expanded `.stan` file alongside `model.executable`.

### Summarize saved chains

Set `options.outputDir` before sampling to keep the chain files. Pass the returned paths to the selected installation for a table of statistics by parameter element.

```d
import cmdstan;

SampleOptions options;
options.chains = 2;
options.outputDir = "runs";
auto fit = model.sample(data, options);
auto stats = stan.summary(fit.csvPaths);
double mean = stats["theta", "Mean"];
double rHat = stats["theta", "R_hat"];
```

Inspect `stats.rowNames` and `stats.columnNames` to discover available entries. For a matrix element, use the upstream label, for example `stats["A[1,2]", "Mean"]`. If you already have a summary CSV from `stansummary`, open it with `readSummaryCsv(path)` without a CmdStan installation.

### Check sampler diagnostics

The [hierarchical logistic example](examples/hierarchical-logistic/app.d) models successes out of a known number of trials in four groups. Each group has its own log odds of success. A shared population mean and scale let the groups inform one another. The example sets the target acceptance probability to 0.9, samples four chains two at a time, and reports divergences and maximum tree depth hits for each chain.

Run it from the repository root with an existing CmdStan installation:

```sh
dub run --root=examples/hierarchical-logistic -- examples/hierarchical-logistic/survey.stan
```

`fit.variable("probability").series(0)` returns one trace per chain for the first group. The example prints the mean of each trace, then checks every group's probability against the population parameters and group offset from that same chain and draw.

Pass the saved chains from one HMC fit to `diagnose` to check for divergences, maximum tree depth, and other sampling problems. A completed check returns CmdStan's report, including any findings. A failed invocation raises `DiagnoseException` with the tool's error output.

```d
import cmdstan;
import std.stdio : write;

// Use the retained fit from the summary example above.
write(stan.diagnose(fit.csvPaths));
```

## Optimize a model

Use `model.optimize` to find a mode. The default L-BFGS objective uses the constrained density; setting `jacobian` to true includes the change of variables to the unconstrained scale. Each row represents an optimizer estimate. With `saveIterations` enabled, `estimate` always reads the final row.

```d
OptimizeOptions opt;
opt.algorithm = Optimizer.lbfgs;
opt.saveIterations = true;
opt.run.initRadius = 0.0;
auto mode = model.optimize(data, opt);
double theta = mode.estimate("theta");
auto history = mode.iterations.column("theta");
```

Check `mode.converged` before using the estimate. CmdStan returns a final row even when the optimizer reaches its iteration limit (termination code 40). Set `opt.run.outputDir` to keep the CSV and logs. Alternatively, `runOptimize` operates on a compiled executable and JSON file, and `readOptimization` imports an existing optimize-method CSV.

## Posterior predictions

A saved sampling fit can supply parameter draws to a new generated quantities block. Set `SampleOptions.outputDir` before sampling to keep the fitted CSVs. To use files from a previous session, pass an ordered list of CSV paths or call `readSampleFit` on them. A transient fit keeps the numerical draws in memory and releases its files.

```d
struct Prediction { int trials; }
auto predict = stan.compile("examples/predict/predict.stan");
scope (exit) predict.close();
GeneratedQuantitiesOptions options;
options.run.seed = 1234;
auto predictions = predict.generateQuantities(Prediction(20), fit, options);
auto successes = predictions.groups[0].column("successes");
```

The prediction model must accept the original parameters in the same declaration order. Its data and generated quantities may change. Each output group corresponds to one supplied file, in order. A sampling CSV contributes its draws after warmup. An optimization CSV contributes only its final estimate, including when it contains iteration history. Check `mode.converged` before using that estimate. A variational CSV contributes its approximate posterior draws after the location row.

`generateQuantities` checks each output before starting the next fitted file. If an output is missing or invalid, the exception names the fitted input and the retained prediction directory. Its `run` field gives the command, CSV and log paths for the affected input. Earlier inputs' outputs remain in the prediction directory for inspection.

Set `options.run.outputDir` to retain prediction files for use with `readGeneratedQuantities`. Otherwise the returned tables own the decoded values and the successful run's temporary files are removed. To try the example with an existing CmdStan installation, run this command from the repository root with the included Bernoulli fixture.

```sh
dub run --root=examples/predict -- examples/predict/predict.stan tests/fixtures/bernoulli-2.39.0.csv
```

## Variational inference

Use `model.variational(data, options)` with `VariationalOptions` to fit a mean-field or full-rank approximation. The `estimate` table has one row evaluated at the fitted location on the unconstrained scale and transformed by the model. The `draws` table contains only generated approximate posterior draws. Set `options.run.outputDir` before fitting to retain the progress log. If `fit.termination` is `VariationalTermination.iterationLimit`, inspect that log before using the approximation.

```d
VariationalOptions opt;
opt.algorithm = VariationalAlgorithm.fullrank;
opt.outputSamples = 500;
opt.run.outputDir = "results";
opt.run.seed = 12345u;
auto approximation = model.variational(data, opt);
auto theta = approximation.draws.column("theta");
```

Open the saved fit with `readVariational(approximation.artifacts.csv, approximation.artifacts.stdoutLog)`. Without the optional log, the termination reason is unknown. To generate predictions with the model and data above, pass `[approximation.artifacts.csv]` as the fitted input to `predict.generateQuantities(Prediction(20), [approximation.artifacts.csv])`. For an end-to-end example with both algorithms, run the following command from the repository root.

```sh
dub run --root=examples/inference-methods -- examples/bernoulli/bernoulli.stan
```

## Pathfinder

Use `model.pathfinder(data, options)` for a single L-BFGS path or a multi-path approximation. Read a parameter with `fit.draws.column("theta")` and its originating path with `fit.draws.column("path__")`. The inference example above runs multi-path Pathfinder as well as ADVI. The [Pathfinder guide](docs/pathfinder.md) explains how resampling affects these rows and how to retain and reopen individual path outputs.

## Standalone Laplace approximation

Set `OptimizeOptions.jacobian = true` before optimizing to find a posterior mode in unconstrained coordinates. Pass the resulting fit to `model.laplace(data, mode, options)`. CmdStanD uses the final estimate, inherits the optimizer's Jacobian setting, and returns draws on the model's constrained scale. The [Laplace guide](docs/laplace.md) covers saved optimizer CSVs, JSON modes and the two log-density columns.

## API reference

Generate the core reference from the repository root with DUB, then open `docs/cmdstan.html` in a browser. The index links to model compilation, inference methods, posterior draws, diagnostics and run files.

```sh
dub build --build=docs
```

To include the optional Mir adapter, run `dub build :mir --build=docs` from the same directory and open `docs/cmdstan.mir.html` for slice selection and input serialization guidance.

## Development

- `dub test` runs fixture, discovery, and data tests.
- `dub test :mir` runs the optional ndslice adapter tests from the repository root.
- `dub run --root=tests/process` exercises subprocess scheduling and cleanup without CmdStan.
- With `CMDSTAN` set, run `dub run --root=tests/integration -- examples/bernoulli/bernoulli.stan` from the repository root.
- An additional empty output parent argument makes the integration suite export D-decoded columns. Run `python tests/cross_interface/check.py OUTPUT_PARENT` with CmdStanPy 1.3.2 installed to compare them independently.
- `dub run --root=benchmarks --build=release -- CHAIN.csv COLUMN` reports parser throughput and column traversal time. Use `--json ROWS` as the benchmark arguments to time typed matrix serialization. Measure peak RSS externally and record input dimensions and compiler alongside results.

CmdStanD follows semantic versioning. During 0.x development, minor releases may change public APIs. Patch releases are intended for compatible fixes. See the [changelog](CHANGELOG.md), [release checklist](docs/release.md), [design](docs/design.md) and [roadmap](ROADMAP.md).

CmdStanD is licensed under [BSD-3-Clause](LICENSE). Stan is a registered trademark of NumFOCUS. [Third-party notices](docs/third-party.md)
