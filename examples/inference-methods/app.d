import cmdstan;
import std.algorithm : sum;
import std.exception : enforce;
import std.stdio : writefln;

void main(string[] args)
{
    enforce(args.length == 2, "Supply the path to examples/bernoulli/bernoulli.stan");
    auto model = CmdStan.discover().compile(args[1]);
    scope (exit) model.close();

    struct Survey { int N; int[] y; }
    auto data = Survey(10, [0, 1, 0, 0, 0, 0, 0, 0, 0, 1]);
    enum seed = 431u;

    OptimizeOptions optimizer;
    optimizer.run.seed = seed;
    optimizer.jacobian = true;
    auto mode = model.optimize(data, optimizer);
    writefln("Optimized theta at the unconstrained mode: %.4f", mode.estimate("theta"));

    LaplaceOptions laplaceOptions;
    laplaceOptions.run.seed = seed;
    laplaceOptions.draws = 500;
    auto gaussian = model.laplace(data, mode, laplaceOptions);

    VariationalOptions advi;
    advi.run.seed = seed;
    advi.outputSamples = 500;
    auto variationalFit = model.variational(data, advi);
    writefln("ADVI termination: %s", variationalFit.termination);

    PathfinderOptions paths;
    paths.run.seed = seed;
    paths.numPaths = 4;
    paths.numDraws = 250;
    paths.numPsisDraws = 500;
    auto pathFit = model.pathfinder(data, paths);

    void showMean(string method, ref const MethodTable draws)
    {
        auto theta = draws.column("theta");
        writefln("%s: %s draws, mean theta = %.4f", method, theta.length, theta.sum / theta.length);
    }
    showMean("Laplace", gaussian.draws);
    showMean("Mean-field ADVI", variationalFit.draws);
    showMean("Multi-path Pathfinder", pathFit.draws);
}
