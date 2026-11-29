# Optimization and approximate inference

Run this example from the repository root with a supported CmdStan installation available through `CMDSTAN`.

```sh
dub run --root=examples/inference-methods -- examples/bernoulli/bernoulli.stan
```

The example fits the same ten observations four ways. It optimizes with Jacobian adjustment, passes the resulting mode to Laplace, then runs mean-field ADVI and multi-path Pathfinder on the original data. The printed optimizer estimate is `theta` evaluated at the mode in unconstrained coordinates. Each printed sample mean is computed from draws of a separate approximate posterior.

For these data and the model's uniform prior, the exact posterior is Beta(3, 9) with mean 0.25. The approximation means vary by method and finite draw count. All draws and estimates used here remain available in memory after the temporary run files are cleaned up.
