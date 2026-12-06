import cmdstan;
import cmdstan.mir : asSlice, asStanArray;
import mir.ndslice.dynamic : transposed;
import mir.ndslice.slice : sliced;
import std.algorithm : sum;
import std.exception : enforce;
import std.math : isClose;
import std.stdio : writeln;

void main(string[] args)
{
    // The two input rows contain the intercept and predictor. Stan wants
    // observations in rows, so pass the transposed view of the same buffer.
    auto predictors = [1., 1., 1., 1., -1., 0., 1., 2.].sliced(2, 4);
    auto x = predictors.transposed.asStanArray;
    auto observed = [0., 1., 2., 4.].sliced.asStanArray;
    struct Data { int N, K; typeof(x) X; typeof(observed) y; }
    auto model = CmdStan.discover().compile(args.length > 1 ? args[1] : "regression.stan");
    scope (exit) model.close();
    SampleOptions options;
    options.warmup = options.samples = 200;
    options.seed = 12345;
    auto fit = model.sample(Data(4, 2, x, observed), options);
    foreach (c; 0 .. fit.chainCount)
    {
        auto chain = fit.chain(c);
        auto beta = chain.variable("beta").asSlice[0 .. $, 0 .. $];
        auto means = chain.variable("mu").asSlice[0 .. $, 0 .. $];
        foreach (draw; 0 .. means.length)
            foreach (row; 0 .. predictors.length!1)
                enforce(isClose(means[draw, row], beta[draw, 0] + predictors[1, row] * beta[draw, 1],
                                1e-10, 1e-10), "Generated mean disagrees with the input design");
        auto slope = beta[0 .. $, 1];
        writeln("Chain ", chain.chainId, " posterior mean slope: ", slope.sum / slope.length);
    }
}
