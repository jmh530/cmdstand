# Fit a model and predict in a later session

Suppose a survey recorded two successes in ten trials. Fit the success probability `theta` once, then use the saved fit to predict the number of successes in twenty new trials. The two commands below run in separate processes and share only the chain CSVs.

## Set up a DUB application

Set up a D compiler, DUB and a built CmdStan installation. Set `CMDSTAN` to the installation root if CmdStanD cannot discover it. The project tests CmdStan 2.39.0 and 2.40.0. [CmdStanD setup](getting-started.md)

Create a directory named `survey` next to the `cmdstand` checkout. In `survey`, save this as `dub.json`. The path dependency selects the standalone core from the checkout.

```json
{
    "name": "survey",
    "targetType": "executable",
    "dependencies": {"cmdstand": {"path": "../cmdstand"}}
}
```

Create `source/app.d` with the following program. Run both commands from the `survey` directory so the relative model paths resolve.

```d
import cmdstan;
import std.algorithm : sum;
import std.exception : enforce;
import std.range : enumerate;
import std.stdio : writeln;

void main(string[] args)
{
    enforce(args.length >= 2, "Use fit or predict");
    auto stan = CmdStan.discover();

    if (args[1] == "fit")
    {
        struct Survey { int N; int[] y; }
        auto model = stan.compile("../cmdstand/examples/bernoulli/bernoulli.stan");
        scope (exit) model.close();
        SampleOptions options;
        options.chains = options.parallelChains = 2;
        options.seed = 12345;
        options.outputDir = "fits";
        auto fit = model.sample(Survey(10, [0, 1, 0, 0, 0, 0, 0, 0, 0, 1]), options);

        auto diagnostics = fit.samplerDiagnostics();
        foreach (i, trace; fit.variable!0("theta").byChain.enumerate)
            writeln("Chain ", fit.chain(i).chainId, " mean theta = ", trace.sum / trace.length,
                    ", divergences = ", diagnostics.chains[i].divergences.get);
        foreach (path; fit.csvPaths) writeln(path);
        return;
    }

    enforce(args[1] == "predict" && args.length > 2, "Use predict with the saved chain CSVs");
    auto fit = readSampleFit(args[2 .. $]);
    auto model = stan.compile("../cmdstand/examples/predict/predict.stan");
    scope (exit) model.close();
    struct Prediction { int trials; }
    GeneratedQuantitiesOptions options;
    options.run.seed = 1234;
    auto predictions = model.generateQuantities(Prediction(20), fit, options);
    foreach (i, group; predictions.groups)
    {
        auto successes = group.column("successes");
        writeln("Chain ", fit.chain(i).chainId, ": ", successes.length,
                " predictions, mean successes = ", successes.sum / successes.length);
    }
}
```

## Fit and inspect the chains

```sh
dub run -- fit
```

The fields of `Survey` match the data declarations in the [Bernoulli model](../examples/bernoulli/bernoulli.stan). Each trace returned by `byChain` is a read-only view of one chain's retained draws. The program prints a mean and a divergence count per chain. For a fuller assessment, inspect tree depth, energy, R-hat and effective sample size as well. [CmdStanD summaries and diagnostics](sampling.md#summarize-saved-chains) · [Interpreting CmdStan diagnostics](https://mc-stan.org/docs/cmdstan-guide/diagnose_utility.html)

The last two paths identify this fit's chain CSVs. Keep both files. Setting `outputDir` before sampling makes the run directory yours to keep or remove. With the default transient output, you can still analyze the in-memory draws, but successful sampling cleans up the CSVs that standalone generated quantities needs.

## Predict from the saved fit

Replace the two placeholders with the paths printed by the first command, keeping each path in quotes.

```sh
dub run -- predict "first-chain-path" "second-chain-path"
```

`readSampleFit` reopens the chains in the order supplied. The [prediction model](../examples/predict/predict.stan) declares the same parameter and accepts new data. For each retained draw it simulates one count between 0 and 20. Group `i` in the result corresponds to input chain `i`. If you only need predictions, you can also pass the array of CSV paths directly to `generateQuantities` to skip loading the original fit into D memory. [Stan’s posterior prediction guide](https://mc-stan.org/docs/stan-users-guide/posterior-prediction.html) · [CmdStan’s fitted-model requirements](https://mc-stan.org/docs/cmdstan-guide/generate_quantities_config.html)

As a check, the predictive mean should be around five successes per twenty trials for these data. The model has a uniform prior on `theta`. Two successes and eight failures give a posterior mean of 3/12, so the expected count is 20 × 3/12. The printed means vary with the sampled draws.

For a matrix trace or a calculation at every draw, see the [native draws example](draws.md#analyze-and-plot-a-chain) and the [optional Mir slice example](draws.md#select-a-matrix-with-mir). For optimization and approximate inference, the [inference methods example](../examples/inference-methods/app.d) shows the D result types in use. The [CmdStan User’s Guide](https://mc-stan.org/docs/cmdstan-guide/) describes the algorithms and their options.
