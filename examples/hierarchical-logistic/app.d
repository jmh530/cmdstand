import cmdstan;
import std.algorithm : sum;
import std.exception : enforce;
import std.math : exp, isClose;
import std.stdio : writeln;

void main(string[] args)
{
    struct Survey { int J; int[] trials, successes; }
    auto survey = Survey(4, [20, 25, 16, 30], [3, 12, 7, 20]);
    auto model = CmdStan.discover().compile(args.length > 1 ? args[1] : "survey.stan");
    scope (exit) model.close();

    SampleOptions options;
    options.chains = 4;
    options.parallelChains = 2;
    options.seed = 472u;
    options.warmup = options.samples = 500;
    options.hmc.adapt.delta = 0.9;
    auto fit = model.sample(survey, options);
    auto report = fit.samplerDiagnostics();
    foreach (chain; report.chains)
        writeln("Chain ", chain.chainId, " divergences = ", chain.divergences.get,
                ", depth hits = ", chain.maxDepthHits.get);

    // One contiguous trace per chain for the first group's probability.
    auto probability = fit.variable("probability");
    import std.range : enumerate;
    foreach (i, trace; probability.element(0).byChain.enumerate)
        writeln("Chain ", fit.chain(i).chainId, " mean probability = ", trace.sum / trace.length);

    // Reconstruct each probability from the parameters of the same draw.
    auto mu = fit.variable!0("mu").draws;
    auto sigma = fit.variable!0("sigma").draws;
    auto z = fit.variable!1("z");
    foreach (group; 0 .. survey.J)
    {
        auto offsets = z.element(group).draws;
        auto probabilities = probability.element(group).draws;
        foreach (draw, p; probabilities)
        {
            double logOdds = mu[draw] + sigma[draw] * offsets[draw];
            double expected = 1.0 / (1.0 + exp(-logOdds));
            enforce(isClose(p, expected, 1e-12, 1e-14),
                    "Group probability disagrees with the parameters of its draw");
        }
    }
}
