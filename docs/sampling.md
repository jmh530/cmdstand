# Sampling with CmdStanD

The default sampler uses CmdStan's NUTS algorithm. Set the fields you want to change. Unset HMC and adaptation settings are omitted from the command. CmdStanD saves 17 significant digits by default so doubles can round-trip through CSV.

```d
SampleOptions options;
options.chains = 4;
options.parallelChains = 2;
options.seed = 12345;
options.hmc.adapt.delta = 0.95;
options.hmc.maxDepth = 12;
auto fit = model.sample(data, options);
```

`chainIds` accepts distinct IDs in launch order. The default IDs are 1 through `chains`. Per-chain initializations, inverse metric files and step sizes follow the same launch order, including when you choose nonconsecutive IDs. Use `initRadius` for random initialization in a symmetric interval on the unconstrained scale. For named initial values on the constrained scale, pass the initialization object or files as the third argument to `sample`. [Shared and per-chain initialization examples](#choose-initial-parameter-values)

## Choose initial parameter values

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

## Adaptation and metrics

Adaptive NUTS estimates a step size and, for diagonal or dense metrics, an inverse mass matrix during warmup. To retain the adapted settings, choose an output parent and request `saveMetric`. Each chain then has an independent JSON file containing `inv_metric` and `stepsize`.

```d
options.outputDir = "runs";
options.hmc.metric = Metric.dense;
options.hmc.adapt.saveMetric = true;
auto adapted = model.sample(data, options);
auto firstMetric = JsonFile(adapted.artifacts.chains[0].metricFile);
```

To supply a previously estimated inverse mass matrix, set `hmc.metricFiles` to one shared JSON file or one per chain. The diagonal form of `inv_metric` is a vector and the dense form is a square matrix, both in the model's unconstrained parameter order. A unit metric needs no file. CmdStanD accepts a numeric metric input or an adapted metric output. For the latter it stages the numeric `inv_metric` field because Stan's input reader rejects the output file's string-valued `metric_type`. Set `hmc.stepSize` or `hmc.chainStepSizes` separately when reusing the saved step size. CmdStan validates the dimensions against the actual model. The caller owns the original files.

Use `Sampler.staticHmc` with `hmc.integrationTime` to select a fixed integration time. Both HMC engines support step size, jitter and adaptation settings. When running HMC with zero warmup, explicitly set `hmc.adapt.engaged = false`. On CmdStan 2.39.0 and 2.40.0 only adaptive NUTS writes the adapted metric payload.

## Fixed parameters

```d
SampleOptions predictive;
predictive.sampler = Sampler.fixedParam;
predictive.samples = 100;
predictive.seed = 123;
auto simulated = model.sample(data, predictive);
```

Fixed-parameter sampling initializes the parameters once and evaluates generated quantities repeatedly. A generated-quantities block using an RNG can produce different output on each iteration. CmdStan skips warmup and adaptation for this sampler. The warmup view is empty, including when importing an upstream CSV that records a positive configured warmup count.

## Use threads within a chain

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

## Follow a running model

Set a refresh interval and a callback to follow CmdStan's progress while `sample` or `runSample` is running. The callback receives the chain ID, observed process elapsed time and either a state change or fresh bytes from stdout or stderr. Use a console callback to display output, or update a progress display in your application.

```d
import core.time : minutes;
import std.stdio : stderr, stdout;

options.refresh = 50;
options.timeout = 20.minutes;
options.onProgress = (event) {
    if (event.source == SampleMessage.stdout)
        stdout.write(event.text);
    else if (event.source == SampleMessage.stderr)
        stderr.write(event.text);
};
auto fit = model.sample(data, options);
```

Each process writes directly to its own log files. The supervisor reads new bytes from those files and invokes the callback serially. Each stream supplies raw bytes in order. A chunk may split a line or a multibyte character. A callback must return promptly so the supervisor can continue polling. A callback exception, cancellation, timeout or child failure stops and reaps other running chains. On failure, read the terminal states from `SamplingException.chains`, including children stopped during cleanup and chains still queued. The exception also gives the run directory and the command, exit code and log paths of each launched process. A timeout covers the complete run, including queued chains. Retain `outputDir` to inspect every chain's log after a successful high-level run.

The supported command forms and metric files follow the tagged [CmdStan argument definitions](https://github.com/stan-dev/cmdstan/tree/v2.40.0/src/cmdstan/arguments) and [metric integration tests](https://github.com/stan-dev/cmdstan/blob/v2.39.0/src/test/interface/save_metric_json_test.cpp). Per-chain settings and option validation were compared with [CmdStanPy 1.3.2](https://github.com/stan-dev/cmdstanpy/blob/v1.3.2/test/test_cmdstan_args.py) and [CmdStanR 0.9.0](https://github.com/stan-dev/cmdstanr/blob/v0.9.0/R/args.R).

## Summarize saved chains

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

## Check sampler diagnostics

The [hierarchical logistic example](../examples/hierarchical-logistic/app.d) models successes out of a known number of trials in four groups. Each group has its own log odds of success. A shared population mean and scale let the groups inform one another. The example sets the target acceptance probability to 0.9, samples four chains two at a time, and reports divergences and maximum tree depth hits for each chain.

Run it from the repository root with an existing CmdStan installation:

```sh
dub run --root=examples/hierarchical-logistic -- examples/hierarchical-logistic/survey.stan
```

`fit.variable("probability").element(0).byChain` returns one trace per chain for the first group. The example prints the mean of each trace, then checks every group's probability against the population parameters and group offset from that same chain and draw.

Pass the saved chains from one HMC fit to `diagnose` to check for divergences, maximum tree depth, and other sampling problems. A completed check returns CmdStan's report, including any findings. A failed invocation raises `DiagnoseException` with the tool's error output.

```d
import cmdstan;
import std.stdio : write;

// Use the retained fit from the summary example above.
write(stan.diagnose(fit.csvPaths));
```
