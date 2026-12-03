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
    OptimizeOptions optimizer;
    optimizer.jacobian = true;
    optimizer.run.seed = 431u;
    auto mode = model.optimize(data, optimizer);
    LaplaceOptions laplaceOptions;
    laplaceOptions.draws = 500;
    laplaceOptions.run.seed = 431u;
    auto gaussian = model.laplace(data, mode, laplaceOptions);
    auto laplaceTheta = gaussian.draws.column("theta");
    writefln("Laplace, theta at mode = %.4f, mean of %s draws = %.4f",
             mode.estimate("theta"), laplaceTheta.length, laplaceTheta.sum / laplaceTheta.length);

    foreach (algorithm; [VariationalAlgorithm.meanfield, VariationalAlgorithm.fullrank])
    {
        VariationalOptions options;
        options.algorithm = algorithm;
        options.run.seed = 431u;
        options.outputSamples = 500;
        auto fit = model.variational(data, options);
        auto theta = fit.draws.column("theta");
        writefln("%s (%s), theta at fitted location = %.4f, mean of %s draws = %.4f",
                 algorithm, fit.termination, fit.estimate.column("theta")[0],
                 theta.length, theta.sum / theta.length);
    }

    PathfinderOptions paths;
    paths.numPaths = 4;
    paths.numDraws = 200;
    paths.numPsisDraws = 250;
    paths.run.seed = 431u;
    auto mixture = model.pathfinder(data, paths);
    auto theta = mixture.draws.column("theta");
    writefln("Pathfinder, %s paths, mean of %s resampled draws = %.4f",
             mixture.numPaths, theta.length, theta.sum / theta.length);
}
