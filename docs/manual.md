# CmdStanD user manual

[Run the Bernoulli example](getting-started.md) to set up CmdStan and DUB. The snippets below show individual operations inside a D program. Shell commands run from the repository root unless a section specifies another directory.

- [Compile and sample](#compile-and-run-the-bernoulli-model), [reuse a build](#reuse-a-build-by-source), or [save an executable](#save-a-model-for-later-sessions).
- [Configure sampling](sampling.md), [summarize saved chains](sampling.md#summarize-saved-chains), or [analyze draws in D or Mir](draws.md).
- [Optimize](#optimize-a-model), [predict from retained results](#posterior-predictions), or fit an approximation with [ADVI](#variational-inference), [Pathfinder](#pathfinder), or [Laplace](#standalone-laplace-approximation).
- [Generate the API reference](#api-reference) for signatures, option types, and result lifetimes.

## Compile and run the Bernoulli model

```d
import cmdstan;

struct Survey { int N; int[] y; }
auto data = Survey(10, [0, 1, 0, 0, 0, 0, 0, 0, 0, 1]);
auto stan = CmdStan.discover();
auto model = stan.compile("examples/bernoulli/bernoulli.stan");
scope (exit) model.close();

SampleOptions options;
options.chains = options.parallelChains = 2;
options.seed = 12345;

auto fit = model.sample(data, options);
auto theta = fit.chain(0).column("theta");
```

Run the [complete example](getting-started.md#compile-and-run-the-bernoulli-model) from the repository root. The model compiles once per handle. Call `sample` again to reuse it. `SampleOptions` defaults to one chain, 1,000 warmup and 1,000 sampling iterations, thinning by one, and discarded warmup. Set `zeroInit` for zero initialization on the unconstrained scale. A positive seed applies to every chain. The default chain IDs start at one, and `chainIds` sets them in launch order. The fit exposes the seed used.

For direct control, use `writeStanJson(path, data)` and `runSample(executable, JsonFile(path), outputParent, options)`. The latter retains per-chain CSV, configuration, stdout and stderr below a unique run directory. The convenience API accepts the same `JsonFile`, a struct, string-keyed associative array, or named `JSONValue` object. Set `options.outputDir` to retain its artifacts. Otherwise it removes successful run files after parsing. Exceptions identify failed build or run directories for inspection and removal. Cooperative cancellation uses a `Cancellation` object in the options.

## Write complex data

For a Stan declaration such as `complex z;`, pass a named field of type `std.complex.Complex`. Arrays and matrices use the same logical index order as real data. Each element contributes a final pair of numbers, real part first.

```d
import cmdstan : writeStanJson;
import std.complex : Complex, complex;

struct Data
{
    Complex!double z;
    Complex!double[] amplitudes;
}

auto data = Data(complex(1.5, -2.0), [complex(3.0, 4.0), complex(5.0, -6.0)]);
writeStanJson("data.json", data);
// {"z":[1.5,-2],"amplitudes":[[3,4],[5,-6]]}
```

Use the same struct with `model.sample(data, options)`. For a strided complex matrix, wrap a numerical view with `asStanArray` to serialize it without packing a copy. A bare complex number cannot name a Stan variable. Use a struct field or a string-keyed associative array such as `["z": data.z]`.

For a complex parameter named `z`, use [`fit.complexColumn("z")`](draws.md#read-complex-draws) to read complex draws or `fit.column("z.real")` and `fit.column("z.imag")` to read the components separately.

## Write tuple data

For `array[2] tuple(real, vector[3]) records;` in Stan, pass an array of Phobos tuples under the variable name `records`.

```d
import cmdstan : writeStanJson;
import std.typecons : tuple;

auto records = [tuple(1.5, [11.0, 12.0, 13.0]), tuple(2.5, [21.0, 22.0, 23.0])];
writeStanJson("data.json", ["records": records]);
// {"records":[{"1":1.5,"2":[11,12,13]},{"1":2.5,"2":[21,22,23]}]}
```

For a single element, Stan requires a trailing comma in the type declaration. Declare `tuple(real,) x;` in Stan and pass `["x": tuple(7.25)]` in D. The writer emits `{"x":{"1":7.25}}`. Empty tuples are rejected at compile time.

Stan numbers tuple elements from one, even if you name them in D. You can nest tuples and use different vector lengths in different positions. Within an array of tuples, each position must keep the same shape across all records. For example, `Ragged array at $.records.2` means the second element varies in shape.

CmdStan 2.39.0 and 2.40.0 can silently misread complex values inside arrays of tuples ([Stan issue 3437](https://github.com/stan-dev/stan/issues/3437)). The writer raises `StanDataException` when it encounters a Phobos `Complex` there. It cannot infer the model type from a numeric pair or an existing JSON file. To pass a complex number in the second position, declare that position as `vector[2]` in Stan, supply `[realPart, imaginaryPart]` in D and use `to_complex(records[i].2[1], records[i].2[2])` in transformed data.

## Reuse a build by source

Set `CompileOptions.cacheDir` to a writable directory you control. On stock CmdStan 2.39.0 and 2.40.0, repeated calls with matching inputs can skip Make and the C++ compiler. Each returned model owns a private executable and a copy of the original build log. You can close one handle while using another.

```d
auto stan = CmdStan.discover();
CompileOptions build;
build.cacheDir = ".cmdstan-cache";
auto first = stan.compile("examples/bernoulli/bernoulli.stan", build);
scope (exit) first.close();
auto second = stan.compile("examples/bernoulli/bernoulli.stan", build);
scope (exit) second.close();
first.close();
auto fit = second.sample(data);
```

The cache keeps the latest eligible build for each installation and source path. A changed nested include, changed settings, or a missing or damaged artifact triggers compilation. Set `build.forceRebuild = true` to request a fresh build and replace the entry on success. A failed rebuild leaves the previous entry available. With an empty `cacheDir`, every call compiles fresh.

Reuse is best effort. After changing native headers or libraries, rebuild CmdStan as needed and force a new model build. Use a trusted local filesystem because the cache contains executables. To reclaim space, remove the cache directory when no compile calls are active.

## Save a model for later sessions

`save` creates a directory and returns the absolute path to the executable inside it. Choose a new directory outside the temporary build. Keep the returned path for the next session.

```d
auto model = CmdStan.discover().compile("examples/bernoulli/bernoulli.stan");
scope (exit) model.close();
auto savedPath = model.save("saved bernoulli");
model.close();

// In a later session, supply the saved path.
auto savedModel = CompiledModel.open(savedPath);
scope (exit) savedModel.close();
auto fit = savedModel.sample(data);
```

You can also open an executable built directly by CmdStan. Opening borrows the file without running Make or looking up an installation. You own the saved files and decide when to rebuild after source changes. Keep the executable on a compatible system with its runtime libraries available. On Windows, saving also copies an adjacent `tbb.dll` when present.

## Inspect compiler warnings

Set `warnPedantic` to request extra checks from stanc, such as warnings about distribution arguments on unusually large scales. If your CmdStan installation already enables pedantic warnings, both settings preserve them. Read `buildLogPath` while the model is open. Every successful build has a log, and `close()` removes it along with the executable.

```d
import std.file : readText;

CompileOptions build;
build.warnPedantic = true;
auto model = stan.compile("models/survey.stan", build);
scope (exit) model.close();
auto diagnostics = readText(model.buildLogPath);
```

## Models with Stan includes

Use `stan.modelInfo("model.stan")` to check syntax and types before compiling C++. The returned stanc JSON describes inputs, parameters, transformed parameters, generated quantities and included files. For example, `info["parameters"]["theta"]["dimensions"].integer` is zero for a scalar. Pass an array of include directories as the second argument to use the same search order as compilation.

If `models/survey.stan` contains `#include helpers/centered.stan`, put the helper at `models/helpers/centered.stan` and call `stan.compile("models/survey.stan")` as usual. For shared libraries, add directories in the order you want them searched:

```d
CompileOptions build;
build.includePaths = ["shared Stan functions", "vendor/stan"];
auto model = stan.compile("models/survey.stan", build);
scope (exit) model.close();
```

The model's directory is searched first for every include, including nested ones. Relative entries in `includePaths` resolve from the calling program's working directory. Spaces are supported. An additional directory's absolute path must fit in stanc's comma-separated list, so it cannot contain a comma. For a model with includes, runtime line numbers refer to the expanded `.stan` file alongside `model.executable`.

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
SampleOptions sampling;
sampling.outputDir = "results";
auto retainedFit = model.sample(data, sampling);

struct Prediction { int trials; }
auto predict = stan.compile("examples/predict/predict.stan");
scope (exit) predict.close();
GeneratedQuantitiesOptions options;
options.run.seed = 1234;
auto predictions = predict.generateQuantities(Prediction(20), retainedFit, options);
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

Use `model.pathfinder(data, options)` for a single L-BFGS path or a multi-path approximation. Read a parameter with `fit.draws.column("theta")` and its originating path with `fit.draws.column("path__")`. The inference example above runs multi-path Pathfinder as well as ADVI. The [Pathfinder guide](pathfinder.md) explains how resampling affects these rows and how to retain and reopen individual path outputs.

## Standalone Laplace approximation

Set `OptimizeOptions.jacobian = true` before optimizing to find a posterior mode in unconstrained coordinates. Pass the resulting fit to `model.laplace(data, mode, options)`. CmdStanD uses the final estimate, inherits the optimizer's Jacobian setting, and returns draws on the model's constrained scale. The [Laplace guide](laplace.md) covers saved optimizer CSVs, JSON modes and the two log-density columns.

## API reference

Generate the core reference from the repository root with DUB, then open `docs/cmdstan.html` in a browser. The index links to model compilation, inference methods, posterior draws, diagnostics and run files.

```sh
dub build --build=docs
```

To include the optional Mir adapter, run `dub build :mir --build=docs` from the same directory and open `docs/cmdstan.mir.html` for slice selection and input serialization guidance.
