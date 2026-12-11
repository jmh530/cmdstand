/// Structured diagnostics from retained post-warmup HMC draws.
module cmdstan.diagnostics;

import cmdstan.csv : ChainDraws;
import cmdstan.sampling : SampleFit;
import std.algorithm : canFind;
import std.math : abs, frexp, isFinite, ldexp;
import std.typecons : Nullable, nullable;

/// Diagnostics for a single chain. Unavailable statistics are null.
struct ChainDiagnostics
{
    /// CmdStan chain ID reported by the fit.
    uint chainId;
    /// Number of retained sampling draws after thinning.
    size_t savedDraws;
    /// True when the recorded sampling algorithm is HMC.
    bool isHmc;
    /// Retained divergent transitions and transitions reaching this chain's NUTS maximum depth.
    Nullable!size_t divergences, maxDepthHits;
    /// Arithmetic means over the saved draws for the named sampler statistics.
    Nullable!double meanAcceptance, meanStepSize, meanLeapfrogSteps, meanEnergy;
    /// Mean squared first differences divided by the sample variance of the chain's energies.
    Nullable!double eBfmi;
}

/// Diagnostics in fit order. Totals require the corresponding count in every chain.
struct SamplerDiagnostics
{
    /// One report per input chain, in fit order.
    ChainDiagnostics[] chains;
    /// Sums across chains. A total is null if any chain lacks the corresponding count.
    Nullable!size_t totalDivergences, totalMaxDepthHits;
    /// Lowest E-BFMI across the fit. Null when any chain's E-BFMI is unavailable.
    Nullable!double minimumEbfmi;
}

/++ Params:
        fit = Live or imported sampling fit. Each chain uses its own recorded
            algorithm and maximum depth. Sampler columns must be present to
            compute their corresponding statistics.
    Returns: Per-chain statistics and overall counts from retained sampling
        iterations. With thinning, adjacent energies may be several transitions
        apart. Fixed-parameter and unknown algorithms have unavailable HMC
        diagnostics. Static HMC has no maximum tree depth statistic. Missing
        or nonfinite data yield null for the affected statistic. E-BFMI also
        requires two or more energies with positive variance. The result owns
        its summaries and can outlive the fit.
+/
SamplerDiagnostics samplerDiagnostics(const SampleFit fit)
{
    SamplerDiagnostics result;
    result.chains = new ChainDiagnostics[fit.chainCount];
    foreach (i, ref d; result.chains)
    {
        auto chain = fit.chain(i);
        d.chainId = chain.chainId;
        d.savedDraws = chain.sampleCount;
        d.isHmc = chain.metadata.algorithm == "hmc";
        if (d.isHmc && d.savedDraws)
        {
            auto values(string name)
            {
                return chain.columnNames.canFind(name) ? chain.column(name) : null;
            }
            auto energy = values("energy__");
            d.meanEnergy = mean(energy);
            d.eBfmi = bfmi(energy);
            d.meanAcceptance = mean(values("accept_stat__"));
            d.meanStepSize = mean(values("stepsize__"));
            d.meanLeapfrogSteps = mean(values("n_leapfrog__"));
            d.divergences = countEvents(values("divergent__"), 1, true);
            auto metadata = chain.metadata;
            if (metadata.engine == "nuts" && !metadata.maxDepth.isNull)
                d.maxDepthHits = countEvents(values("treedepth__"), metadata.maxDepth.get, false);
        }
        if (!i)
        {
            result.totalDivergences = d.divergences;
            result.totalMaxDepthHits = d.maxDepthHits;
            result.minimumEbfmi = d.eBfmi;
        }
        else
        {
            add(result.totalDivergences, d.divergences);
            add(result.totalMaxDepthHits, d.maxDepthHits);
            if (d.eBfmi.isNull) result.minimumEbfmi.nullify();
            else if (!result.minimumEbfmi.isNull && d.eBfmi.get < result.minimumEbfmi.get)
                result.minimumEbfmi = d.eBfmi;
        }
    }
    return result;
}

///
unittest
{
    import cmdstan.sampling : readSampleFit;
    auto fit = readSampleFit("tests/fixtures/bernoulli-2.39.0.csv");
    auto diagnostics = fit.samplerDiagnostics();
    assert(diagnostics.chains[0].savedDraws == 16);
    assert(diagnostics.totalDivergences.get == 0 && diagnostics.totalMaxDepthHits.get == 0);
    assert(diagnostics.minimumEbfmi.get > 0);
}

unittest
{
    import cmdstan.internal.workspace : newDirectory, removeArtifactDirectory;
    import cmdstan.sampling : readSampleFit;
    import std.file : write;
    import std.path : buildPath;
    import std.string : replace;

    auto root = newDirectory(null, "cmdstand-diagnostics-");
    scope (exit) removeArtifactDirectory(root);
    auto a = buildPath(root, "a.csv");
    auto b = buildPath(root, "b.csv");
    enum config = "# model = simple\n# method = sample\n# num_warmup = 1\n" ~
        "# save_warmup = 1\n# num_samples = 3\n# thin = 1\n# algorithm = hmc\n# engine = nuts\n";
    enum cols = "divergent__,treedepth__,energy__,accept_stat__,stepsize__,n_leapfrog__\n";
    enum rows = "1,31,300,0,0.1,1\n0,2,1,0.5,1,3\n1,4,3,0.75,1.25,7\n0,5,5,1,1.5,15\n";
    write(a, config ~ "# id = 1\n# max_depth = 4\n" ~ cols ~ rows);
    write(b, config ~ "# id = 2\n# max_depth = 5\n" ~ cols ~ rows.replace("4,3,", "4,7,"));
    auto fit = readSampleFit(a, b);
    auto summary = fit.samplerDiagnostics;
    assert(summary.totalDivergences.get == 2 && summary.totalMaxDepthHits.get == 3);
    auto selected = readSampleFit([a, b], [], ["divergent__", "energy*"]);
    assert(selected.chain(0).columnNames == ["divergent__", "energy__"]);
    auto partial = selected.samplerDiagnostics;
    assert(partial.totalDivergences == summary.totalDivergences);
    assert(partial.minimumEbfmi == summary.minimumEbfmi);
    assert(partial.totalMaxDepthHits.isNull && partial.chains[0].meanAcceptance.isNull);
    auto first = summary.chains[0];
    assert(first.savedDraws == 3 && first.isHmc && first.chainId == 1);
    assert(first.divergences.get == 1 && first.maxDepthHits.get == 2);
    assert(first.meanAcceptance.get == 0.75 && first.meanStepSize.get == 1.25);
    assert(abs(first.meanLeapfrogSteps.get - 25.0 / 3) < 1e-13 && first.meanEnergy.get == 3);
    assert(abs(first.eBfmi.get - 1.0) < 1e-13);
    assert(abs(summary.chains[1].eBfmi.get - 15.0 / 7) < 1e-13);
    assert(abs(summary.minimumEbfmi.get - 1.0) < 1e-13);

    write(b, config ~ "energy__\n500\n1e16\n1\n-1e16\n");
    auto cancellation = readSampleFit(b).samplerDiagnostics;
    assert(abs(cancellation.chains[0].meanEnergy.get - 1.0 / 3) < 1e-15);

    auto fixed = config.replace("algorithm = hmc", "algorithm = fixed_param");
    write(b, fixed ~ cols ~ "0,4,1,0,1,0\n0,4,3,0,1,0\n0,4,5,0,1,0\n");
    auto skipped = readSampleFit(b).samplerDiagnostics;
    assert(!skipped.chains[0].isHmc && skipped.totalDivergences.isNull &&
           skipped.totalMaxDepthHits.isNull && skipped.minimumEbfmi.isNull);
    write(b, config.replace("engine = nuts", "engine = static") ~
          "energy__,stepsize__\n20,1\n1,1\n1,1\n1,1\n");
    auto staticHmc = readSampleFit(b).samplerDiagnostics;
    assert(staticHmc.chains[0].isHmc && staticHmc.chains[0].meanStepSize.get == 1);
    assert(staticHmc.minimumEbfmi.isNull && staticHmc.totalDivergences.isNull &&
           staticHmc.totalMaxDepthHits.isNull);
}

private void add(ref Nullable!size_t total, Nullable!size_t next)
{
    if (next.isNull) total.nullify();
    else if (!total.isNull) total = total.get + next.get;
}

private Nullable!size_t countEvents(const(double)[] draws, uint threshold, bool binary)
{
    import std.math : trunc;
    if (!draws.length) return typeof(return).init;
    size_t count;
    foreach (x; draws)
    {
        if (!isFinite(x) || x < 0 || x != trunc(x) || (binary && x > 1))
            return typeof(return).init;
        if (x >= threshold) ++count;
    }
    return nullable(count);
}

private Nullable!double mean(const(double)[] draws)
{
    if (!draws.length) return typeof(return).init;
    double largest = 0;
    foreach (x; draws)
    {
        if (!isFinite(x)) return typeof(return).init;
        if (abs(x) > largest) largest = abs(x);
    }
    // Scale by a power of two only when a sum could exceed double.max.
    int valueExponent, countExponent;
    frexp(largest, valueExponent);
    frexp(cast(double) draws.length, countExponent);
    import std.algorithm : max, min;
    const shift = max(0, valueExponent + countExponent - double.max_exp);
    double sum = 0, correction = 0;
    foreach (x; draws)
    {
        auto y = shift ? ldexp(x, -shift) : x;
        auto next = sum + y;
        // Neumaier compensation preserves small terms across cancellation.
        correction += abs(sum) >= abs(y) ? (sum - next) + y : (y - next) + sum;
        sum = next;
    }
    auto avg = (sum + correction) / draws.length;
    auto bound = ldexp(largest, -shift);
    return nullable(ldexp(max(-bound, min(avg, bound)), shift));
}

unittest
{
    assert(mean([double.max, double.max, double.max]).get == double.max);
    assert(mean([-double.max, -double.max]).get == -double.max);
    assert(mean([double.max, 1e-200, -double.max]).get == 1e-200 / 3);
}

private Nullable!double bfmi(const(double)[] energy)
{
    if (energy.length < 2) return typeof(return).init;
    double scale = 0;
    foreach (e; energy)
    {
        if (!isFinite(e)) return typeof(return).init;
        if (abs(e) > scale) scale = abs(e);
    }
    if (!scale) return typeof(return).init;
    // Both the first-difference mean and the sample variance divide by N-1.
    // Center first to retain precision when the chain has a large energy offset.
    int exponent;
    frexp(scale, exponent);
    auto first = ldexp(energy[0], -exponent);
    double avg = 0, varianceSum = 0, deltaSum = 0, previous = 0;
    foreach (i, e; energy)
    {
        auto x = ldexp(e, -exponent) - first;
        auto residual = x - avg;
        avg += residual / (i + 1);
        varianceSum += residual * (x - avg);
        if (i) deltaSum += (x - previous) * (x - previous);
        previous = x;
    }
    if (!varianceSum) return typeof(return).init;
    return nullable(deltaSum / varianceSum);
}

unittest
{
    assert(bfmi([1.0]).isNull && bfmi([1.0, 1.0]).isNull);
    assert(bfmi([double.nan, 2.0]).isNull && bfmi([1.0, double.infinity]).isNull);
    assert(abs(bfmi([-double.max, 0.0, double.max]).get - 1) < 1e-14);
    assert(abs(bfmi([1.0, 1.0 + double.epsilon, 1.0 + 2 * double.epsilon]).get - 1) < 1e-14);
    assert(countEvents([0.0, 1.5], 1, true).isNull && countEvents([0.0, 2.0], 1, true).isNull);
    assert(mean([1.0, double.infinity]).isNull);
}
