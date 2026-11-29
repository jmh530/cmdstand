import cmdstan;
import std.algorithm : sum;
import std.stdio : writeln;

void main(string[] args)
{
    struct Survey { int J; int[] trials, successes; }
    auto survey = Survey(4, [20, 25, 16, 30], [3, 12, 7, 20]);
    auto model = CmdStan.discover().compile(args.length > 1 ? args[1] : "survey.stan");
    scope (exit) model.close();

    SampleOptions options;
    options.chains = options.parallelChains = 4;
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
    foreach (i, trace; probability.series(0))
        writeln("Chain ", fit.chain(i).chainId, " mean probability = ", trace.sum / trace.length);

    // Pair two group probabilities from the same iteration before averaging.
    foreach (i, part; probability.byChain)
    {
        auto first = part.series(0);
        auto last = part.series(survey.J - 1);
        double difference = 0;
        foreach (draw; 0 .. first.length) difference += last[draw] - first[draw];
        const meanDifference = difference / first.length;
        assert(meanDifference >= -1 && meanDifference <= 1);
        writeln("Chain ", fit.chain(i).chainId, " mean probability difference = ", meanDifference);
    }
}
