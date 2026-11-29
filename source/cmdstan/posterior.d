/// Posterior variables across chains in a sampling fit.
module cmdstan.posterior;

import cmdstan.csv : CsvException, DrawView;
import cmdstan.sampling : SampleFit;
import std.algorithm : endsWith;
import std.exception : enforce;

/// Select retained sampling draws (the default) or saved warmup draws.
enum DrawPhase { sampling, warmup }

/// One variable in one phase. Each chain owns a separate numeric buffer.
struct FitVariable
{
    private DrawView[] parts;
    private size_t[] extents;

    /// Returns: Number of chains, saved iterations per chain, then the Stan variable extents.
    @property const(size_t)[] shape() const @safe pure nothrow { return extents; }

    /// Returns: Per-chain views sharing the original draws, in the fit's chain order.
    @property const(DrawView)[] byChain() const @safe pure nothrow { return parts; }

    /++ Params:
            coordinates = Zero-based Stan variable indices. Omit for a scalar.
        Returns: One contiguous read-only trace per chain. The outer array is
            newly allocated. Its slices keep the original draw storage alive
            and are empty when the selected phase has no saved iterations.
        Throws: CsvException for missing or out-of-bounds coordinates.
    +/
    const(double)[][] series(const(size_t)[] coordinates...) const @safe
    {
        auto traces = new const(double)[][parts.length];
        foreach (i, ref part; parts) traces[i] = part.series(coordinates);
        return traces;
    }

    /++ Params:
            coordinates = Zero-based Stan variable indices. Omit for a scalar.
        Returns: A newly allocated, mutable array containing the selected
            trace from each chain in sequence. Within a chain, iteration
            order is preserved. A phase with no draws produces an empty array.
        Throws: CsvException for invalid coordinates or too many combined draws.
    +/
    double[] combinedSeries(const(size_t)[] coordinates...) const @safe
    {
        if (!parts.length) return null;
        auto first = parts[0].series(coordinates);
        size_t count = first.length;
        enforce!CsvException(!count || parts.length <= size_t.max / double.sizeof / count,
                             "Too many draws to combine");
        auto result = new double[parts.length * count];
        result[0 .. count] = first[];
        foreach (i, ref part; parts[1 .. $])
            result[(i + 1) * count .. (i + 2) * count] = part.series(coordinates)[];
        return result;
    }
}

/++ Params:
        fit = Sampling fit with at least one chain.
        name = Base variable name, or exact scalar sampler diagnostic name.
        phase = Sampling by default. Warmup selects only the saved warmup.
    Returns: Read-only variable views with axes [chain, saved iteration,
        Stan indices...]. Chain order matches fit.chain. Allocates descriptors
        and shapes, sharing the fit's numeric storage even after the fit
        goes out of scope. Equal-length chains need not be contiguous.
    Throws: CsvException for an empty fit, unknown name, unsupported layout
        or inconsistent chain shapes. CSV cannot identify variables with no
        columns; complex and tuple outputs require exact raw column access.
+/
FitVariable variable(const SampleFit fit, string name, DrawPhase phase = DrawPhase.sampling) @safe
{
    enforce!CsvException(fit.chainCount, "Cannot select a variable from an empty fit");
    FitVariable result;
    result.parts = new DrawView[fit.chainCount];
    foreach (i, ref part; result.parts)
    {
        auto chain = fit.chain(i);
        final switch (phase)
        {
            case DrawPhase.sampling: part = chain.variable(name); break;
            case DrawPhase.warmup: part = chain.warmupVariable(name); break;
        }
        if (i == 0) result.extents = [fit.chainCount] ~ part.shape.dup;
        else enforce!CsvException(part.shape == result.extents[1 .. $],
                                  "Inconsistent chain shape for " ~ name);
    }
    return result;
}

///
unittest
{
    import cmdstan.sampling : readSampleFit;
    auto fit = readSampleFit("tests/fixtures/matrix.csv");
    auto m = fit.variable("m");
    assert(m.shape == [1, 2, 2, 3]);
    assert(m.series(0, 1)[0] is fit.chain(0).column("m.1.2"));
    assert(m.combinedSeries(0, 1) == [12, 112]);
}

unittest
{
    import cmdstan.sampling : readSampleFit;
    import std.exception : assertThrown;
    auto m = readSampleFit("tests/fixtures/matrix.csv").variable("m");
    assertThrown!CsvException(m.combinedSeries(0));
    assertThrown!CsvException(m.combinedSeries(0, 3));
}

/++ Params:
        fit = Sampling fit to inspect.
    Returns: Model variable names in header order, excluding sampler columns.
        Indexed, complex and tuple columns are grouped by their base name.
        A variable with no emitted columns is absent. An empty fit returns
        an empty array. The returned array owns its list of names.
+/
string[] variableNames(const SampleFit fit) @safe
{
    import std.string : indexOfAny;
    string[] result;
    bool[string] seen;
    if (fit.chainCount)
        foreach (label; fit.chain(0).columnNames)
        {
            auto split = label.indexOfAny(".:");
            auto name = split < 0 ? label : label[0 .. split];
            if (!name.endsWith("__") && name !in seen)
            {
                result ~= name;
                seen[name] = true;
            }
        }
    return result;
}

/++ Params:
        fit = Sampling fit to inspect.
    Returns: Exact column labels ending in __, such as lp__ and energy__,
        in header order. Returns an empty array for an empty fit.
+/
string[] samplerColumnNames(const SampleFit fit) @safe
{
    string[] result;
    if (fit.chainCount)
        foreach (label; fit.chain(0).columnNames)
            if (label.endsWith("__")) result ~= label;
    return result;
}

unittest
{
    import cmdstan.internal.workspace : newDirectory, removeArtifactDirectory;
    import cmdstan.sampling : readSampleFit;
    import std.exception : assertThrown;
    import std.file : remove, write;
    import std.path : buildPath;

    auto root = newDirectory(null, "cmdstand-fit-view-");
    scope (exit) removeArtifactDirectory(root);
    auto a = buildPath(root, "a.csv");
    auto b = buildPath(root, "b.csv");
    enum config = "# model = fixture\n# method = sample\n# algorithm = hmc\n" ~
        "# engine = nuts\n# max_depth = 5\n# thin = 2\n# num_samples = 3\n" ~
        "# num_warmup = 5\n# save_warmup = 0\n";
    enum names = "lp__,x,z.real,z.imag,t:1,t:2\n";
    write(a, config ~ "# id = 3\n" ~ names ~ "0,1,2,3,4,5\n0,6,7,8,9,10\n" ~
        "# Producer estimate: several seconds (Sampling)\n# 3 seconds (Total)\n" ~
        "# Elapsed Time: unknown seconds (Warm-up)\n");
    write(b, config ~ "# id = 2\n" ~ names ~ "0,11,2,3,4,5\n0,12,7,8,9,10\n" ~
        "# Elapsed Time: 0.125 seconds (Warm-up)\n# 0.25 seconds (Sampling)\n# 0.375 seconds (Total)\n");
    auto fit = readSampleFit(b, a);
    remove(a);
    remove(b);
    auto x = fit.variable("x");
    assert(x.shape == [2, 2]);
    assert(x.series()[1] is fit.chain(1).column("x"));
    auto combined = x.combinedSeries();
    assert(combined == [11, 12, 1, 6]);
    combined[2] = -100;
    assert(x.byChain[1].series()[0] == 1);
    auto warm = fit.variable("x", DrawPhase.warmup);
    assert(warm.shape == [2, 0] && warm.series() == [[], []]);
    assert(warm.combinedSeries().length == 0);
    assertThrown!CsvException(warm.combinedSeries(0));
    assert(fit.variableNames == ["x", "z", "t"]);
    assert(fit.samplerColumnNames == ["lp__"]);
    assertThrown!CsvException(fit.variable("absent"));
    assertThrown!CsvException(fit.variable("z"));
    assertThrown!CsvException(fit.variable("t"));
    assert(fit.chain(1).column("t:2") == [5, 10]);
    const chain = fit.chain(0);
    assert(chain.metadata.model == "fixture" && chain.metadata.algorithm == "hmc");
    assert(chain.metadata.samples == 3 && chain.metadata.warmup == 5 && chain.metadata.thin == 2);
    assert(chain.metadata.maxDepth.get == 5 && chain.timing.warmupSeconds.get == 0.125);
    assert(chain.timing.samplingSeconds.get == 0.25 && chain.timing.totalSeconds.get == 0.375);
    assert(fit.chain(1).timing.totalSeconds.isNull && fit.chain(1).timing.samplingSeconds.isNull &&
           fit.chain(1).timing.warmupSeconds.isNull);
}
