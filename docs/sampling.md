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

`chainIds` accepts distinct IDs in launch order. The default IDs are 1 through `chains`. Per-chain initializations, inverse metric files and step sizes follow the same launch order, including when you choose nonconsecutive IDs. Use `initRadius` for random initialization in a symmetric interval on the unconstrained scale. For named initial values on the constrained scale, pass the initialization object or files as the third argument to `sample`. [Shared and per-chain initialization examples](../README.md#choose-initial-parameter-values)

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
