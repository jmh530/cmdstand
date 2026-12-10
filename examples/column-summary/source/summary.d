module summary;

import std.algorithm.sorting : sort;
import std.math : abs, ilogb, isFinite, ldexp, sqrt;

// Linear interpolation between adjacent order statistics (R quantile type 7).
private double quantile(const(double)[] sorted, double probability)
{
    auto position = probability * (sorted.length - 1);
    auto lower = cast(size_t) position;
    auto fraction = position - lower;
    if (fraction == 0) return sorted[lower];
    return (1 - fraction) * sorted[lower] + fraction * sorted[lower + 1];
}

struct Summary
{
    double mean, sd, q05, median, q95;
}

Summary summarize(const(double)[] draws, ref double[] workspace)
{
    import std.algorithm : max, sum;

    if (!draws.length) return Summary.init;
    foreach (value; draws)
        if (!isFinite(value)) return Summary.init;

    workspace.length = draws.length;
    workspace[] = draws[];
    workspace.sort();
    auto low = workspace[0];
    auto high = workspace[$ - 1];
    if (low == high)
        return Summary(low, draws.length > 1 ? 0.0 : double.nan, low, low, low);

    Summary row;
    row.q05 = quantile(workspace, 0.05);
    row.median = quantile(workspace, 0.5);
    row.q95 = quantile(workspace, 0.95);

    // Shift same-sign draws before scaling to preserve small differences.
    // For mixed signs, subtracting an endpoint could overflow.
    double origin = 0;
    if (low > 0) origin = low;
    if (high < 0) origin = high;
    // A power of two keeps scaling exact for normal results.
    auto scale = ldexp(1.0, ilogb(max(abs(low - origin), abs(high - origin))));
    foreach (ref value; workspace)
        value = (value - origin) / scale;

    auto center = workspace.sum / draws.length;
    double sumSquares = 0;
    foreach (value; workspace)
    {
        auto delta = value - center;
        sumSquares += delta * delta;
    }
    row.mean = origin + scale * center;
    row.sd = scale * sqrt(sumSquares / (draws.length - 1));
    return row;
}

unittest
{
    import std.math : isClose, isNaN;
    double[] workspace;
    import cmdstan : column, readSampleFit;
    import std.path : buildNormalizedPath, dirName;
    auto root = buildNormalizedPath(dirName(__FILE_FULL_PATH__), "..");
    auto fit = readSampleFit(root ~ "/chain-5.csv", root ~ "/chain-2.csv");
    auto beta = fit.column("beta.1");
    assert(beta.byChain[0] == [5, 7] && beta.byChain[1] == [1, 3]);
    auto row = summarize(beta.draws, workspace);
    assert(beta.draws == [5, 7, 1, 3]);
    assert(row.mean == 4 && isClose(row.sd, sqrt(20.0 / 3)));
    assert(isClose(row.q05, 1.3) && row.median == 4 && isClose(row.q95, 6.7));
    auto singleton = summarize([3.0], workspace);
    assert(singleton.mean == 3 && singleton.sd.isNaN && singleton.q95 == 3);
    assert(summarize([], workspace).mean.isNaN);
    assert(summarize([double.nan], workspace).median.isNaN);
}

unittest
{
    import std.math : isClose;
    double[] workspace;
    auto up = summarize([1e16, 1e16 + 2], workspace);
    auto down = summarize([1e16 + 2, 1e16], workspace);
    assert(isClose(up.sd, sqrt(2.0)) && down.sd == up.sd);
    foreach (magnitude; [1e-200, 1e200])
    {
        auto row = summarize([-magnitude, magnitude], workspace);
        assert(row.mean == 0 && isClose(row.sd / magnitude, sqrt(2.0)));
    }
}
