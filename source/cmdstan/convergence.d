/// Convergence diagnostics for one scalar parameter across chains.
module cmdstan.convergence;

import std.algorithm : max, sort;
import std.complex : Complex;
import std.exception : enforce;
import std.math : abs, isFinite, isNaN, sqrt;
import std.mathspecial : normalDistributionInverse;
import std.range.primitives : ElementType, front, hasLength, isInputRange;
import std.traits : Unqual;

private struct Ranked
{
    double value;
    size_t index;
}

/// Scratch shared by sequential calls to rhat, essBulk and essTail. Use one per concurrent call.
struct ConvergenceWorkspace
{
    private Ranked[] pairs;
    private double[] scores;
    private Spectrum spectrum;
    @disable this(this);
}

/// Workspace for R-hat, also usable for bulk and tail ESS.
alias RhatWorkspace = ConvergenceWorkspace;

private enum isTraceRange(R) = isInputRange!R && hasLength!R &&
    isInputRange!(ElementType!R) && hasLength!(ElementType!R) &&
    (is(Unqual!(ElementType!(ElementType!R)) == float) ||
     is(Unqual!(ElementType!(ElementType!R)) == double));

/++ Params:
        Chains = Sized input range of sized chain traces with float or double elements.
        chains = Equal-length traces of one scalar in iteration order. Use the
            sampling phase for a posterior convergence diagnostic.
    Returns: The larger of rank-normalized split R-hat and folded rank-normalized
        split R-hat. Returns NaN for empty input, fewer than four draws per chain,
        any nonfinite value, or constant ranked or folded split draws. A single
        chain can be split. Zero within-split variance with positive between-split
        variance gives infinity if both components are defined.
    Throws: Exception if chain lengths differ or the required array size overflows.
+/
double rhat(Chains)(Chains chains)
    if (isTraceRange!Chains)
{
    RhatWorkspace workspace;
    return rhat(chains, workspace);
}

///
@safe unittest
{
    import std.math : isClose;
    auto chains = [[-1.0, 0, 2, -1, 0, 2], [2.0, 0, -1, 2, 0, -1]];
    assert(isClose(rhat(chains), sqrt(2.0 / 3)));
}

/++ Params:
        Chains = Sized input range of sized float or double traces.
        chains = Equal-length chain traces for one scalar parameter in iteration order.
        workspace = Scratch reused across parameters. It holds a value/index pair
            per input draw and a normal score per retained split draw.
    Returns: The same scalar R-hat and boundary results as the single-argument overload.
        For odd lengths, the folding median includes the middle iteration of every
        chain. The two split chains omit that iteration.
    Throws: Exception if chain lengths differ or the required array size overflows.
+/
double rhat(Chains)(Chains chains, ref ConvergenceWorkspace workspace)
    if (isTraceRange!Chains)
{
    auto split = prepare(chains, workspace, 4);
    if (!split.pairs.length) return double.nan;
    const bulk = splitRhat(workspace.scores, split.half);
    if (isNaN(bulk)) return double.nan;
    foldedScores(split.pairs, workspace.scores, split.lo, split.hi);
    const folded = splitRhat(workspace.scores, split.half);
    return isNaN(folded) ? double.nan : max(bulk, folded);
}

///
@safe unittest
{
    import std.math : isClose;
    import std.range : stride;
    import std.algorithm : map;
    auto rows = [[-1.0, 99, 0, 99, 2, 99, -1, 99, 0, 99, 2, 99],
                 [2.0, 99, 0, 99, -1, 99, 2, 99, 0, 99, -1, 99]];
    RhatWorkspace workspace;
    assert(isClose(rhat(rows.map!(row => row.stride(2)), workspace), sqrt(2.0 / 3)));
}

/++ Params:
        Chains = Sized input range of sized float or double chain traces.
        chains = Equal-length sampling traces for one scalar parameter in iteration order.
    Returns: Bulk effective sample size from rank-normalized split chains. Returns NaN
        for empty input, fewer than six draws per chain, nonfinite input or constant
        retained draws. Negative autocorrelation can give ESS above the retained count.
    Throws: Exception if chain lengths differ or the required array size overflows.
+/
double essBulk(Chains)(Chains chains)
    if (isTraceRange!Chains)
{
    ConvergenceWorkspace workspace;
    return essBulk(chains, workspace);
}

///
@safe unittest
{
    auto draws = [[0.0, 1, 2, 0, 1, 2]];
    assert(essBulk(draws) == 3);
}

/++ Params:
        Chains = Sized input range of sized float or double chain traces.
        chains = Equal-length traces of one scalar. The middle iteration of an
            odd-length chain is excluded from ranking and autocovariance.
        workspace = Scratch reused across parameters or diagnostic calls, including
            FFT buffers retained after analyzing strongly correlated long traces.
    Returns: The same estimate and undefined results as the single-argument overload.
        Geyer's positive and monotone paired-lag sequences determine truncation.
        The upper bound is S * log10(S), with S the retained split draw count.
    Throws: Exception if chain lengths differ or the required array size overflows.
+/
double essBulk(Chains)(Chains chains, ref ConvergenceWorkspace workspace)
    if (isTraceRange!Chains)
{
    auto split = prepare(chains, workspace, 6);
    if (!split.pairs.length || split.pairs[0].value == split.pairs[$ - 1].value)
        return double.nan;
    return effectiveSize(workspace.scores, split.half, workspace.spectrum);
}

///
@safe unittest
{
    import std.range : stride;
    import std.algorithm : map;
    ConvergenceWorkspace work;
    auto rows = [[0.0, 99, 1, 99, 2, 99, 0, 99, 1, 99, 2, 99]];
    assert(essBulk(rows.map!(row => row.stride(2)), work) == 3);
}

@safe unittest
{
    import std.exception : assertThrown;
    import std.math : isClose;
    ConvergenceWorkspace work;
    double[][] empty;
    assert(essBulk(empty, work).isNaN);
    assert(essBulk([[1.0, 2, 3, 4, 5]], work).isNaN);
    assert(essBulk([[0.0, 0, 0, 99, 0, 0, 0]], work).isNaN);
    foreach (bad; [double.nan, double.infinity, -double.infinity])
        assert(essBulk([[0.0, 1, 2, bad, 3, 4, 5]], work).isNaN);
    assertThrown(essBulk([[0.0], [1.0, 2]], work));

    // Alternating draws with a periodic offset. posterior 1.5.0 returns an
    // estimate above 512 for both cases and reaches its upper bound at k=3.
    foreach (k; [1, 3])
    {
        double[][] traces;
        foreach (c; 1 .. 5)
        {
            auto trace = new double[128];
            foreach (d, ref z; trace)
                z = (d % 2 ? -5.0 : 5.0) + (k*d + c) % 13;
            traces ~= trace;
        }
        assert(isClose(essBulk(traces, work), k == 1 ? 735.79039911892141 : 1387.1462200196254, 1e-12));
    }

    // From the posterior 1.5.0 drift fixture: short direct path, long FFT path.
    foreach (n; [128, 2048])
    {
        double[][] chains;
        foreach (c; 1 .. 5)
        {
            auto trace = new double[n];
            foreach (d, ref z; trace) z = cast(double)(d + 1 + c);
            chains ~= trace;
        }
        const estimate = essBulk(chains, work);
        assert(isClose(estimate, n == 128 ? 6.4105668266330129 : 6.0920002803940196, 1e-11));
        foreach (ref trace; chains)
            trace = trace[0 .. n/2] ~ 99999.0 ~ trace[n/2 .. $];
        assert(isClose(essBulk(chains, work), estimate, 1e-12));
    }
}

@safe unittest
{
    import std.math : isClose, log10;
    // posterior 1.5.0: the first pair is just negative for perfect
    // alternation. Changing one draw makes the estimate reach its cap.
    auto trace = new double[2_000_000];
    foreach (i, ref z; trace) z = i % 2;
    ConvergenceWorkspace work;
    assert(essBulk([trace], work) == trace.length / 2);
    trace[1] = 0;
    assert(isClose(essBulk([trace], work), trace.length * log10(cast(double)trace.length)));
}

/++ Params:
        Chains = Sized input range of sized float or double chain traces.
        chains = Equal-length sampling traces of one scalar in iteration order.
    Returns: The smaller effective sample size of the indicators for draws at or
        below the pooled 5th and 95th percentiles. Returns NaN for empty input,
        fewer than six draws per chain, any nonfinite draw or either indicator
        being constant across the retained draws.
    Throws: Exception if chain lengths differ or the required array size overflows.
+/
double essTail(Chains)(Chains chains)
    if (isTraceRange!Chains)
{
    ConvergenceWorkspace workspace;
    return essTail(chains, workspace);
}

///
@safe unittest
{
    auto draws = [[0.0, 1, 2, 3, 4, 5]];
    assert(essTail(draws) == 3);
}

/++ Params:
        Chains = Sized input range of sized float or double chain traces.
        chains = Equal-length sampling traces of one scalar. Both percentiles
            use all draws with linear interpolation (type 7). Split chains
            omit the middle iteration of each odd-length chain.
        workspace = Scratch reused across parameters and diagnostics, including
            FFT buffers for long, persistent traces. The input remains unchanged.
    Returns: The same scalar tail ESS and undefined results as the single-argument
        overload. If one indicator is constant, the other cannot supply a fallback.
    Throws: Exception if chain lengths differ or the required array size overflows.
+/
double essTail(Chains)(Chains chains, ref ConvergenceWorkspace workspace)
    if (isTraceRange!Chains)
{
    import std.algorithm : min;
    const n = gather(chains, workspace, 6);
    if (!n) return double.nan;
    auto pairs = workspace.pairs;
    const double[2] cutoffs = [percentile(pairs, 0.05), percentile(pairs, 0.95)];
    pairs = retainSplits(pairs, n);
    workspace.scores.length = pairs.length;

    double estimate = double.infinity;
    foreach (cutoff; cutoffs)
    {
        size_t ones;
        foreach (pair; pairs)
        {
            const below = pair.value <= cutoff;
            workspace.scores[pair.index] = below;
            ones += below;
        }
        if (!ones || ones == pairs.length) return double.nan;
        const ess = effectiveSize(workspace.scores, n / 2, workspace.spectrum);
        if (isNaN(ess)) return double.nan;
        estimate = min(estimate, ess);
    }
    return estimate;
}

///
@safe unittest
{
    import std.algorithm : map;
    import std.range : stride;
    auto rows = [[0.0, 99, 1, 99, 2, 99, 3, 99, 4, 99, 5, 99]];
    ConvergenceWorkspace work;
    assert(essTail(rows.map!(row => row.stride(2)), work) == 3);
}

@safe unittest
{
    import std.exception : assertThrown;
    import std.math : isClose;
    ConvergenceWorkspace work;
    double[][] empty;
    assert(essTail(empty, work).isNaN);
    assert(essTail([[0.0, 1, 2, 3, 4]], work).isNaN);
    assert(essTail([[1.0, 1, 1, 1, 1, 1]], work).isNaN);
    // Only the upper indicator is constant.
    assert(essTail([[0.0, 1, 0, 1, 0, 1]], work).isNaN);
    foreach (bad; [double.nan, double.infinity, -double.infinity])
        assert(essTail([[0.0, 1, 2, bad, 3, 4, 5]], work).isNaN);
    assertThrown(essTail([[0.0], [1.0, 2]], work));

    // The only draw below the lower cutoff can be the omitted middle draw.
    assert(essTail([[1.0, 2, 3, 0, 4, 5, 6]], work).isNaN);
    assert(essTail([[1.0f, 2, 3, 4, 5, 6]], work) == 3);

    // posterior 1.5.0 drift fixture, with both direct and FFT autocovariance.
    foreach (n; [128, 2048])
    {
        double[][] chains;
        foreach (c; 1 .. 5)
        {
            auto trace = new double[n];
            foreach (d, ref z; trace) z = cast(double)(d + 1 + c);
            chains ~= trace;
        }
        const tail = essTail(chains, work);
        assert(isClose(tail, n == 128 ? 66.617396773803165 : 62.871009468301303, 1e-11));
        // Refill the same scratch with ranks, then with indicators again.
        assert(isClose(essBulk(chains, work), n == 128 ? 6.4105668266330129 : 6.0920002803940196, 1e-11));
        assert(essTail(chains, work) == tail);
    }
}

// Select the adjacent order statistics for a type-7 sample quantile.
// The caller supplies at least six values and an interior probability.
private double percentile(Ranked[] pairs, double p) @safe
{
    import std.algorithm : min, topN;
    const pos = 1.0 + (pairs.length - 1) * p;
    const k = cast(size_t)pos - 1;
    const fraction = pos - (k + 1);
    topN!"a.value < b.value"(pairs, k);
    const a = pairs[k].value;
    if (fraction == 0) return a;
    auto b = pairs[k + 1].value;
    foreach (pair; pairs[k + 2 .. $]) b = min(b, pair.value);
    return a == b ? a : (1 - fraction) * a + fraction * b;
}

@safe unittest
{
    // Six hand-authored draws put the cutoffs a quarter of the way in
    // from each end. Interpolate equal endpoints without rounding a tie.
    Ranked[] pairs;
    foreach (i, value; [8.0, 20, 4, 12, 16, 0]) pairs ~= Ranked(value, i);
    assert(percentile(pairs, 0.05) == 1);
    assert(percentile(pairs, 0.95) == 19);
    foreach (ref pair; pairs) pair.value = double.max;
    assert(percentile(pairs, 0.95) == double.max);
}

private struct RankedSplits
{
    Ranked[] pairs;
    size_t half;
    double lo, hi;
}

private size_t gather(Chains)(Chains chains, ref ConvergenceWorkspace workspace, size_t minimum)
{
    if (!chains.length) return 0;
    const n = chains.front.length;
    enforce(n <= size_t.max / Ranked.sizeof / chains.length, "Diagnostic workspace too large");
    auto count = n * chains.length;
    if (n >= minimum) workspace.pairs.length = count;
    size_t written;
    bool finite = true;
    foreach (trace; chains)
    {
        enforce(trace.length == n, "Diagnostic requires equal chain lengths");
        if (n < minimum || !finite) continue;
        foreach (value; trace)
        {
            if (!isFinite(value))
            {
                finite = false;
                break;
            }
            workspace.pairs[written] = Ranked(value, written);
            ++written;
        }
    }
    return n < minimum || !finite ? 0 : n;
}

private RankedSplits prepare(Chains)(Chains chains, ref ConvergenceWorkspace workspace, size_t minimum)
{
    const n = gather(chains, workspace, minimum);
    if (!n) return RankedSplits.init;
    auto pairs = workspace.pairs;
    const count = pairs.length;
    pairs.sort!"a.value < b.value";
    const lo = pairs[(count - 1) / 2].value;
    const hi = pairs[count / 2].value;
    pairs = retainSplits(pairs, n);
    workspace.scores.length = pairs.length;
    rankScores(pairs, workspace.scores);
    return RankedSplits(pairs, n / 2, lo, hi);
}

private Ranked[] retainSplits(Ranked[] pairs, size_t n) @safe
{
    const half = n / 2;
    if (n % 2)
    {
        size_t kept;
        foreach (pair; pairs)
        {
            const draw = pair.index % n;
            if (draw == half) continue;
            // Compact both the entries and their original chain-major indices.
            pair.index -= pair.index / n + (draw > half);
            pairs[kept++] = pair;
        }
        pairs = pairs[0 .. kept];
    }
    return pairs;
}

// Center each split trace in place. Pooled within-chain autocovariance at
// lag k has denominator splits * half, including at the last usable lag.
private double effectiveSize(double[] scores, size_t half, ref Spectrum spectrum) @safe
{
    import std.algorithm : min;
    import std.math : log10;
    const splits = scores.length / half;
    const variance = splitVariance!true(scores, half);
    const within = variance.within;
    const varPlus = within * ((half - 1.0) / half) + variance.between;
    const(Complex!double)[] covariances;
    double rho(size_t lag) @safe
    {
        if (covariances.length)
            return 1 - (within - covariances[lag].re / covariances.length / scores.length) / varPlus;
        double sum = 0;
        foreach (c; 0 .. splits)
        {
            auto trace = scores[c * half .. (c + 1) * half];
            foreach (d; lag .. half) sum += trace[d] * trace[d - lag];
        }
        return 1 - (within - sum / scores.length) / varPlus;
    }

    // A sign error here changes the truncation lag. Resolve near-zero sums
    // directly, including when the preliminary estimate came from the FFT.
    double checkedPair(size_t lag, double estimate) @safe
    {
        const tolerance = 16 * double.epsilon * scores.length;
        if (abs(estimate) > tolerance) return estimate;
        return directPair(scores, half, lag, variance, varPlus);
    }

    size_t lag;
    double even = 1;
    double pair = checkedPair(0, even + rho(1));
    double previous = double.infinity, sumPairs = 0;
    while (lag + 5 < half && pair > 0)
    {
        previous = min(previous, pair);
        sumPairs += previous;
        lag += 2;
        version (CmdStanDBenchmarkDirectEss) enum useFft = false;
        else enum useFft = true;
        if (useFft && lag == 64 && half >= 512)
            covariances = spectrum.compute(scores, half);
        even = rho(lag);
        pair = checkedPair(lag, even + rho(lag + 1));
    }
    // Match posterior 1.5.0's rho[1:0] boundary: with no advance its
    // summation includes rho[1] (= 1), and its terminal term is also 1.
    const terminal = pair >= 0 ? even : max(0.0, even);
    const tau = lag == 0 ? 2.0 : -1 + 2 * sumPairs + terminal;
    return scores.length / max(tau, 1.0 / log10(cast(double)scores.length));
}

// Evaluate a pair without subtracting two nearly equal unit correlations.
// Q is the centered sum of squares, C(k) the unnormalized lag-k product sum.
private double directPair(const(double)[] scores, size_t half, size_t lag,
                          Variance variance, double varPlus) @safe
{
    import std.algorithm : map, sum;
    import std.range : iota;
    double contribution(size_t chain) @safe
    {
        auto x = scores[chain * half .. (chain + 1) * half];
        if (lag == 0)
        {
            // 2*(Q+C(1)) is the sum of squared adjacent sums plus the two
            // squared endpoints. This stays accurate for alternating draws.
            auto adjacent = iota(half - 1).map!((i) {
                const v = x[i] + x[i+1];
                return v * v;
            });
            return 0.5 * (x[0]*x[0] + x[$-1]*x[$-1] + adjacent.sum);
        }
        // C(k)+C(k+1), pairing the overlapping terms before summation.
        const last = half - lag - 1;
        return x[last] * x[$-1] + iota(last).map!(
            i => x[i] * (x[i+lag] + x[i+lag+1])).sum;
    }
    const covariance = iota(scores.length / half).map!contribution.sum / scores.length;
    const correction = (lag == 0 ? 1 : 2) * (variance.within / half);
    return (2 * variance.between + covariance - correction) / varPlus;
}

@safe unittest
{
    import std.math : isClose;
    auto centered = [-1.0, 1, -1, 1, -1, 1, -1, 1, -1, 1, -1, 1];
    auto variance = Variance(6.0 / 5, 0);
    assert(isClose(directPair(centered, 6, 0, variance, 1), -1.0 / 30));
    assert(isClose(directPair(centered, 6, 2, variance, 1), -7.0 / 30));
}

// Pool the split power spectra before the inverse transform. Use double
// roots throughout: Phobos Fft's float lookup table can bias the sum of
// many small lag correlations, especially for binary indicators.
private struct Spectrum
{
    Complex!double[] roots, buffer;
    double[] power;

    const(Complex!double)[] compute(const(double)[] scores, size_t half) @safe
    {
        import std.math : cos, PI, sin;
        size_t padded = 1;
        while (padded < 2 * half) padded *= 2;
        enforce(padded <= size_t.max / (Complex!double).sizeof, "FFT workspace too large");
        if (roots.length != padded / 2)
        {
            roots.length = padded / 2;
            foreach (i, ref root; roots)
            {
                const angle = -2.0 * cast(double)PI * i / padded;
                root = Complex!double(cos(angle), sin(angle));
            }
        }
        buffer.length = power.length = padded;
        power[] = 0;
        // Pack the two halves of each chain as z = x + i*y. The real part
        // of z[t] * conj(z[t+k]) is x[t]*x[t+k] + y[t]*y[t+k]. Cross terms
        // stay in the imaginary part, which rho ignores after inversion.
        assert(scores.length % (2 * half) == 0);
        for (size_t start = 0; start < scores.length; start += 2 * half)
        {
            foreach (i, x; scores[start .. start + half])
                buffer[i] = Complex!double(x, scores[start + half + i]);
            buffer[half .. $] = Complex!double(0, 0);
            transform!false();
            foreach (i, z; buffer) power[i] += z.re * z.re + z.im * z.im;
        }
        foreach (i, x; power) buffer[i] = Complex!double(x, 0);
        transform!true();
        return buffer;
    }

    // Radix-2 decimation in frequency leaves the spectrum in bit-reversed
    // order. The inverse consumes that order directly. The caller divides
    // the resulting lag sums by the padded length.
    private void transform(bool inverse)() @safe
    {
        import std.complex : conj;
        const n = buffer.length;
        for (size_t step = 1; step < n; step *= 2)
        {
            const half = inverse ? step : n / (2 * step);
            const stride = n / (2 * half);
            for (size_t base = 0; base < n; base += 2 * half)
                foreach (j; 0 .. half)
                {
                    const a = buffer[base + j];
                    const b = buffer[base + j + half];
                    const root = roots[j * stride];
                    static if (inverse)
                    {
                        const t = b * conj(root);
                        buffer[base + j] = a + t;
                        buffer[base + j + half] = a - t;
                    }
                    else
                    {
                        buffer[base + j] = a + b;
                        buffer[base + j + half] = (a - b) * root;
                    }
                }
        }
    }
}

@safe unittest
{
    import std.math : isClose;
    // Check every lag against linear products, including padding, pooling
    // across splits, and changes in the transform length on reuse.
    Spectrum spectrum;
    foreach (half; [7, 8, 513, 512, 7])
    {
        const chains = half % 2 ? 1 : 3;
        auto scores = new double[2 * chains * half];
        foreach (i, ref x; scores) x = (i * 37 % 101) / 100.0 - 0.4;
        auto sums = spectrum.compute(scores, half);
        foreach (lag; 0 .. half)
        {
            double expected = 0;
            foreach (c; 0 .. 2 * chains)
                foreach (i; lag .. half)
                    expected += scores[c * half + i] * scores[c * half + i - lag];
            assert(isClose(sums[lag].re / sums.length, expected, 1e-11, 1e-11));
        }
    }
}

// Error term of the rounded sum, using the larger-magnitude addend first.
private double residual(double a, double b, double sum) @safe
{
    return abs(a) >= abs(b) ? b - (sum - a) : a - (sum - b);
}

// The two outer distances share the half-gap between the central values.
// Compare the excesses beyond lo and hi, retaining exact ties even when
// their rounded differences agree. Only one excess can overflow.
private int compareEnds(double left, double right, double lo, double hi) @safe
{
    const a = lo - left;
    const b = right - hi;
    if (a != b) return a > b ? 1 : -1;
    const ea = residual(lo, -left, a);
    const eb = residual(right, -hi, b);
    return (ea > eb) - (ea < eb);
}

private double normalScore(size_t first, size_t end, size_t count) @safe
{
    const rank = (cast(double)first + end + 1) / 2;
    return cast(double)normalDistributionInverse((rank - 0.375) / (count + 0.25));
}

// Peel the farthest tied group from either or both ends of the sorted draws.
// Its offset in ascending folded order is the number of draws still inside.
private void foldedScores(const(Ranked)[] pairs, double[] scores, double lo, double hi) @safe
{
    size_t first;
    size_t end = pairs.length;
    while (first < end)
    {
        const left = pairs[first].value;
        const right = pairs[end - 1].value;
        const order = compareEnds(left, right, lo, hi);
        auto innerFirst = first;
        auto innerEnd = end;
        if (order >= 0)
            while (innerFirst < end && pairs[innerFirst].value == left) ++innerFirst;
        if (order <= 0)
            while (innerEnd > innerFirst && pairs[innerEnd - 1].value == right) --innerEnd;
        const z = normalScore(innerEnd - innerFirst, end - first, pairs.length);
        foreach (pair; pairs[first .. innerFirst]) scores[pair.index] = z;
        foreach (pair; pairs[innerEnd .. end]) scores[pair.index] = z;
        first = innerFirst;
        end = innerEnd;
    }
}

private void rankScores(const(Ranked)[] pairs, double[] scores) @safe
{
    size_t first;
    while (first < pairs.length)
    {
        auto end = first + 1;
        while (end < pairs.length && pairs[end].value == pairs[first].value) ++end;
        const z = normalScore(first, end, pairs.length);
        foreach (pair; pairs[first .. end]) scores[pair.index] = z;
        first = end;
    }
}

private struct Variance
{
    double within, between;
}

// ESS uses the centered scores for autocovariances; R-hat leaves them intact.
private Variance splitVariance(bool center)(double[] scores, size_t half) @safe
{
    double within = 0, between = 0, pooled = 0;
    const parts = scores.length / half;
    foreach (i; 0 .. parts)
    {
        auto trace = scores[i * half .. (i + 1) * half];
        import std.algorithm : map, sum;
        // Center before summing so a constant split has exactly zero variance.
        const origin = trace[0];
        const mean = origin + trace.map!(z => z - origin).sum / half;
        within += trace.map!((z) {
            const deviation = z - mean;
            return deviation * deviation;
        }).sum;
        static if (center) trace[] -= mean;
        auto delta = mean - pooled;
        pooled += delta / (i + 1);
        between += delta * (mean - pooled);
    }
    return Variance(within / (parts * (half - 1)), between / (parts - 1));
}

private double splitRhat(double[] scores, size_t half) @safe
{
    const variance = splitVariance!false(scores, half);
    return sqrt((half - 1.0) / half + variance.between / variance.within);
}

unittest
{
    import std.exception : assertThrown;
    import std.math : isClose;
    RhatWorkspace work;
    double[][] empty;
    assert(rhat(empty, work).isNaN);
    assert(rhat([[1.0, 2, 3]], work).isNaN);
    assert(rhat([[2.0, 2, 2, 2]], work).isNaN);
    assert(rhat([[1.0, -1, 1, -1]], work).isNaN);
    foreach (bad; [double.nan, double.infinity, -double.infinity])
        assert(rhat([[1.0, 2, bad, 3]], work).isNaN);
    assertThrown(rhat([[1.0], [1.0, 2]], work));
    assertThrown(rhat([[double.nan, 1, 2, 3], [2.0]], work));
    assert(rhat([[1.0, 1, 2, 2], [3.0, 3, 4, 4]], work) == double.infinity);

    // posterior 1.5.0, rhat_reference.R, nine-draw scale fixture.
    double[][] scale;
    foreach (c; 1 .. 5)
    {
        auto trace = new double[9];
        foreach (d, ref x; trace) x = (d % 4 - 1.5) * c * c;
        trace[4] = 1000;
        scale ~= trace;
    }
    assert(isClose(rhat(scale, work), 1.6770152133491094, 1e-12));

    // The exact median lies halfway between adjacent representable doubles.
    foreach (base; [0.0, 0x1p52])
        assert(rhat([[base, base+1, base, base+1],
                     [base+1, base, base+1, base]], work).isNaN);

    // The outer excesses both round to one; their exact order is different.
    assert(compareEnds(-1, 1, 0, 0x1p-100) > 0);
    assert(compareEnds(-1, 1, -0x1p-100, 0) < 0);

    // Scaling by a power of two preserves ranks, including folded distances
    // that exceed double.max at the original scale.
    auto small = [[-1.75, -1.5, 1, 1.25, 1.5, 1.75, 1, 1.5]];
    auto large = small[0].dup;
    foreach (ref x; large) x *= 0x1p1023;
    assert(isClose(rhat([large], work), rhat(small, work), 1e-12));
}
