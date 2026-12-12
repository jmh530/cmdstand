/// Rank-normalized split R-hat for one scalar parameter across chains.
module cmdstan.convergence;

import std.algorithm : max, sort;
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

/// Reusable scratch for sequential calls to rhat. Each concurrent call needs its own workspace.
struct RhatWorkspace
{
    private Ranked[] pairs;
    private double[] scores;
    @disable this(this);
}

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
double rhat(Chains)(Chains chains, ref RhatWorkspace workspace)
    if (isTraceRange!Chains)
{
    if (!chains.length) return double.nan;
    const n = chains.front.length;
    enforce(n <= size_t.max / Ranked.sizeof / chains.length, "R-hat workspace too large");
    auto count = n * chains.length;
    if (n >= 4) workspace.pairs.length = count;
    size_t written;
    bool finite = true;
    foreach (trace; chains)
    {
        enforce(trace.length == n, "R-hat requires equal chain lengths");
        if (n < 4 || !finite) continue;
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
    if (n < 4 || !finite) return double.nan;

    auto pairs = workspace.pairs;
    pairs.sort!"a.value < b.value";
    const lo = pairs[(count - 1) / 2].value;
    const hi = pairs[count / 2].value;
    const half = n / 2;
    if (n % 2)
    {
        size_t kept;
        foreach (pair; pairs)
        {
            const draw = pair.index % n;
            if (draw == half) continue;
            // Compact both the sorted entries and their original chain-major indices.
            pair.index -= pair.index / n + (draw > half);
            pairs[kept++] = pair;
        }
        pairs = pairs[0 .. kept];
    }
    workspace.scores.length = pairs.length;
    rankScores(pairs, workspace.scores);
    const bulk = splitRhat(workspace.scores, half);
    if (isNaN(bulk)) return double.nan;
    foldedScores(pairs, workspace.scores, lo, hi);
    const folded = splitRhat(workspace.scores, half);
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

private double splitRhat(const(double)[] scores, size_t half) @safe
{
    double within = 0, between = 0, pooled = 0;
    const parts = scores.length / half;
    foreach (i; 0 .. parts)
    {
        auto trace = scores[i * half .. (i + 1) * half];
        double mean = 0;
        // Center before summing so a constant split has exactly zero variance.
        foreach (z; trace) mean += z - trace[0];
        mean = trace[0] + mean / half;
        foreach (z; trace) within += (z - mean) * (z - mean);
        auto delta = mean - pooled;
        pooled += delta / (i + 1);
        between += delta * (mean - pooled);
    }
    within /= parts * (half - 1);
    return sqrt((half - 1.0) / half + between / ((parts - 1) * within));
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
