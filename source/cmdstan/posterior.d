/// Posterior variables across chains in a sampling fit.
module cmdstan.posterior;

import cmdstan.csv : CsvException, DrawView, isSamplerColumn;
import cmdstan.sampling : SampleFit;
import std.exception : enforce;

/// Select retained sampling draws (the default) or saved warmup draws.
enum DrawPhase { sampling, warmup }

/// A named scalar coefficient borrowed from one phase of a sampling fit.
struct FitColumn
{
    private string label;
    private const(double)[] trace;
    private size_t chains;

    /// Returns: Exact CmdStan CSV label.
    @property string name() const @safe { return label; }
    /// Returns: Read-only pooled values, with iterations contiguous within each chain.
    @property const(double)[] draws() const @safe { return trace; }

    /// Returns: Read-only traces in fit order, including one empty trace per
    /// chain when the phase has no saved iterations.
    @property auto byChain() const @safe @nogc
    {
        import std.range : evenChunks;
        return trace.evenChunks(chains);
    }
}

/++ Params:
        fit = Nonempty sampling fit.
        name = Exact CSV label, including any one-based indices or sampler suffix.
        phase = Sampling by default, or saved warmup.
    Returns: A named read-only trace sharing the phase storage across all chains.
    Throws: CsvException for an empty fit or an unknown label.
+/
FitColumn column(const SampleFit fit, string name, DrawPhase phase = DrawPhase.sampling) @safe
{
    enforce!CsvException(fit.chainCount, "Cannot select a column from an empty fit");
    auto data = fit.chain(0).pooledColumn(name, phase == DrawPhase.warmup);
    return FitColumn(name, data, fit.chainCount);
}

///
unittest
{
    import cmdstan.sampling : readSampleFit;
    auto fit = readSampleFit("tests/fixtures/matrix.csv");
    assert(fit.column("m.2.3").draws == [23, 123]);
    assert(fit.column("m.2.3", DrawPhase.warmup).draws == [-23]);
}

/// One complex coefficient borrowed from a single phase of a sampling fit.
struct ComplexColumn
{
    private string label;
    private const(double)[] re, im;
    private size_t chains;

    /// Returns: Exact coefficient label without the .real or .imag suffix.
    @property string name() const @safe @nogc { return label; }

    /// Returns: A lazy random-access range of std.complex.Complex!double
    /// values in fit order, with iterations contiguous within each chain.
    @property auto draws() const @safe @nogc
    {
        import std.algorithm : map;
        import std.complex : complex;
        import std.range : zip;
        return zip(re, im).map!(p => complex(p[0], p[1]));
    }

    /// Returns: One lazy range of complex values per chain in fit order,
    /// including an empty range for each chain when the phase has no draws.
    @property auto byChain() const @safe @nogc
    {
        import std.range : evenChunks;
        return draws.evenChunks(chains);
    }
}

/++ Params:
        fit = Nonempty sampling fit containing both component columns.
        name = Exact coefficient label including any one-based indices,
            without the final .real or .imag suffix.
        phase = Sampling by default, or saved warmup.
    Returns: A ComplexColumn borrowing the two component slices. Reading a
        draw constructs a complex value on demand without packing a new array.
    Throws: CsvException for an empty fit or a missing component.
+/
ComplexColumn complexColumn(const SampleFit fit, string name,
                            DrawPhase phase = DrawPhase.sampling) @safe
{
    enforce!CsvException(fit.chainCount, "Cannot select a column from an empty fit");
    // Both suffixes have the same length. Only the component slices escape.
    enum realSuffix = ".real";
    enum imagSuffix = ".imag";
    static assert(realSuffix.length == imagSuffix.length);
    char[128] scratch;
    auto length = name.length + realSuffix.length;
    scope char[] key = length <= scratch.length ? scratch[0 .. length] : new char[length];
    key[0 .. name.length] = name[];
    auto chain = fit.chain(0);
    key[name.length .. $] = realSuffix;
    auto re = chain.pooledColumn(key, phase == DrawPhase.warmup);
    key[name.length .. $] = imagSuffix;
    auto im = chain.pooledColumn(key, phase == DrawPhase.warmup);
    return ComplexColumn(name, re, im, fit.chainCount);
}

///
unittest
{
    import cmdstan.sampling : readSampleFit;
    import std.complex : complex;

    auto fit = readSampleFit("tests/fixtures/complex.csv");
    auto z = fit.complexColumn("z");
    assert(z.name == "z" && z.draws[0] == complex(11.0, -11.0));
    assert(z.byChain[0][1] == complex(12.0, -12.0));
    assert(fit.complexColumn("z", DrawPhase.warmup).draws[0] == complex(10.0, -10.0));
}

unittest
{
    import cmdstan.internal.workspace : newDirectory;
    import cmdstan.sampling : readSampleFit;
    import std.algorithm : equal;
    import std.array : replicate;
    import std.complex : complex;
    import std.exception : assertThrown;
    import std.file : readText, rmdirRecurse, write;
    import std.path : buildPath;
    import std.range : isRandomAccessRange;
    import std.string : replace;

    // Hand-authored CSV with reversed components separated by a scalar.
    auto directory = newDirectory(null, "complex-column-");
    scope (exit) rmdirRecurse(directory);
    auto a = "tests/fixtures/complex.csv";
    auto b = buildPath(directory, "second.csv");
    auto first = readText(a);
    write(b, first.replace("id = 1", "id = 2").replace("-11,4,11", "-21,4,21")
                  .replace("-12,5,12", "-22,5,22").replace("-10,3,10", "-20,3,20"));
    auto paths = [b, a];
    auto fit = readSampleFit(paths);
    auto z = fit.complexColumn("z");
    static assert(isRandomAccessRange!(typeof(z.draws)));
    assert(z.draws.equal([complex(21., -21.), complex(22., -22.),
                          complex(11., -11.), complex(12., -12.)]));
    assert(z.byChain.length == 2 && z.byChain[0].length == 2);
    assert(z.byChain[0][1] == z.draws[1] && z.byChain[1][0] == z.draws[2]);
    auto warm = fit.complexColumn("z", DrawPhase.warmup);
    assert(warm.byChain[0][0] == complex(20., -20.) && warm.byChain[1][0] == complex(10., -10.));
    assert(readSampleFit(paths, ["z"], []).complexColumn("z").draws.equal(z.draws));
    foreach (label; ["z.real", "z.imag"])
    {
        auto partial = readSampleFit(paths, [label], []);
        assertThrown!CsvException(partial.complexColumn("z"));
        assert(partial.column(label).draws == fit.column(label).draws);
    }
    assertThrown!CsvException(fit.complexColumn("other"));
    assertThrown!CsvException(SampleFit.init.complexColumn("z"));

    // Warmup ran, but neither chain retained its warmup draws.
    auto unsaved = first.replace("save_warmup = 1", "save_warmup = 0")
                        .replace("-1,-10,3,10", "# Warmup omitted");
    auto c = buildPath(directory, "unsaved.csv");
    write(c, unsaved);
    write(b, unsaved.replace("id = 1", "id = 2"));
    auto samplingOnly = readSampleFit([c, b]);
    assert(samplingOnly.complexColumn("z").draws.length == 4);
    auto emptyWarmup = samplingOnly.complexColumn("z", DrawPhase.warmup);
    assert(emptyWarmup.draws.empty && emptyWarmup.byChain.length == 2);
    assert(emptyWarmup.byChain[0].empty && emptyWarmup.byChain[1].empty);

    // Exercise both sides of the stack buffer boundary.
    foreach (n; [123, 124])
    {
        auto label = "v".replicate(n);
        write(b, first.replace("z.", label ~ "."));
        assert(readSampleFit(b).complexColumn(label).draws.equal(fit.complexColumn("z").byChain[1]));
    }
}

/++ Params:
        fit = Sampling fit to inspect.
        phase = Sampling by default, or saved warmup.
        includeSampler = Include sampler diagnostics such as energy__ when true.
            The log density lp__ is a model draw.
    Returns: A lazy forward range of named scalar columns in CSV header order.
        An empty fit yields an empty range. The range keeps the fit storage alive.
+/
auto columns(const SampleFit fit, DrawPhase phase = DrawPhase.sampling, bool includeSampler = false) @safe
{
    import std.algorithm.iteration : filter, map;
    const(string)[] labels = fit.chainCount ? fit.chain(0).columnNames : null;
    return labels.filter!(name => includeSampler || !isSamplerColumn(name))
                 .map!(name => fit.column(name, phase));
}

///
unittest
{
    import cmdstan.sampling : readSampleFit;
    auto fit = readSampleFit("tests/fixtures/matrix.csv");
    assert(fit.columns.front.name == "lp__");
    auto paths = ["tests/fixtures/bernoulli-2.39.0.csv"];
    auto full = readSampleFit(paths);
    assert(full.variableNames == ["lp__", "theta"]);
    import std.algorithm : equal, map;
    assert(full.columns.map!(c => c.name).equal(["lp__", "theta"]));
    assert(full.columns(DrawPhase.sampling, true).map!(c => c.name).equal(full.chain(0).columnNames));
    auto model = readSampleFit(paths, ["*"], []);
    assert(model.chain(0).columnNames == ["lp__", "theta"]);
    auto diagnostics = readSampleFit(paths, []);
    assert(diagnostics.chain(0).columnNames == full.samplerColumnNames);
    assert(diagnostics.variableNames.length == 0 && diagnostics.columns.empty);
    auto theta = readSampleFit(paths, ["theta"]);
    assert(theta.variableNames == ["theta"] && theta.samplerColumnNames == full.samplerColumnNames);
}

/// One draw of a dense variable. Rank -1 means the extents are known at runtime.
struct DrawValue(int rank = -1)
{
    private const(size_t)[] extents, steps;
    private const(double)[] span;

    /// Returns: Stan variable extents in CSV index order.
    @property auto shape() const @safe { return extents; }
    /// Returns: Element strides in doubles.
    @property auto strides() const @safe { return steps; }
    /// Returns: Read-only backing span, including gaps between coefficients.
    @property auto storage() const @safe { return span; }

    /++ Params:
            coordinates = One zero-based index per Stan axis, empty for a scalar.
        Returns: The coefficient at those coordinates.
        Throws: CsvException for invalid coordinates.
    +/
    double opIndex(const(size_t)[] coordinates...) const @safe
    {
        enforce!CsvException(coordinates.length == extents.length, "Wrong number of variable indices");
        size_t offset;
        foreach (axis, index; coordinates)
        {
            enforce!CsvException(index < extents[axis], "Variable index out of bounds");
            offset += index * steps[axis];
        }
        enforce!CsvException(offset < span.length, "Empty draw value");
        return span[offset];
    }

    /++ Params:
            destination = Writable workspace with exactly one double per coefficient.
                Use storage disjoint from the fit. The first Stan axis varies fastest
                (column-major for a matrix).
        Throws: CsvException for a size mismatch, overlap with draw storage or an empty draw value.
    +/
    void copyTo(double[] destination) const @safe
    {
        import std.array : overlap;
        size_t width = 1;
        foreach (extent; extents) width *= extent;
        enforce!CsvException(span.length && destination.length == width,
                             "Incorrect workspace size for draw");
        enforce!CsvException(!overlap(destination, span).length, "Workspace overlaps draws");
        // Canonical dense Stan columns are equally spaced for a single draw.
        auto step = steps.length ? steps[0] : 1;
        foreach (i, ref cell; destination) cell = span[i * step];
    }
}

/// Borrowed random-access range of structured values in saved iteration order.
struct DrawRange(int rank = -1)
{
    private DrawView pooled;
    private size_t first, count;

    /// Returns: Number of remaining draws.
    @property size_t length() const @safe { return count; }
    /// Returns: Whether the range contains no draws.
    @property bool empty() const @safe { return count == 0; }
    /// Returns: An independent cursor over the same data.
    @property auto save() @safe { return this; }
    /// Returns: Remaining draw count followed by the variable extents.
    @property const(size_t)[] shape() const @safe
    {
        return pooled.shape.length ? [count] ~ pooled.shape[1 .. $] : null;
    }
    /// Returns: Strides of the draw and variable axes, in doubles.
    @property auto strides() const @safe { return pooled.strides; }
    private const(double)[] spanFor(size_t start, size_t length) const @safe
    {
        if (!length) return null;
        // The last coefficient starts one full trace before the end of storage.
        auto lastTrace = pooled.storage.length - pooled.shape[0];
        return pooled.storage[start .. lastTrace + start + length];
    }

    /// Returns: Span from the first to the last reachable coefficient, including
    /// intervening gaps. An empty range has empty storage.
    @property const(double)[] storage() const @safe
    {
        return spanFor(first, count);
    }

    /++ Params:
            index = Zero-based index in this range.
        Returns: A read-only variable view at one draw.
        Throws: CsvException for an out-of-range index.
    +/
    auto opIndex(size_t index) const @safe
    {
        enforce!CsvException(index < count, "Draw index out of bounds");
        return DrawValue!rank(pooled.shape[1 .. $], pooled.strides[1 .. $],
                              spanFor(first + index, 1));
    }

    /// Returns: The first draw of a nonempty range.
    @property auto front() const @safe { return this[0]; }
    /// Returns: The last draw of a nonempty range.
    @property auto back() const @safe { return this[count - 1]; }
    /// Advance past the first draw. Requires a nonempty range.
    void popFront() @safe { assert(count); ++first; --count; }
    /// Discard the last draw. Requires a nonempty range.
    void popBack() @safe { assert(count); --count; }
}

/// One variable in a packed sampling or warmup phase. Rank counts only Stan axes.
struct FitVariable(int rank = -1)
{
    private DrawView pooled;
    private size_t chains, iterations;

    /// Returns: Chain count, saved iterations per chain and Stan variable extents.
    @property const(size_t)[] shape() const @safe
    {
        return pooled.shape.length ? [chains, iterations] ~ pooled.shape[1 .. $] : null;
    }
    /// Returns: Strides for chain, iteration and Stan axes, in doubles.
    @property const(size_t)[] strides() const @safe { return [iterations] ~ pooled.strides; }
    /// Returns: Read-only phase storage for this variable in packed column order.
    @property auto storage() const @safe { return pooled.storage; }

    private auto sequence(size_t first, size_t count) const @safe
    {
        static if (rank == 0) return pooled.storage[first .. first + count];
        else return DrawRange!rank(pooled, first, count);
    }

    /// Returns: All saved draws in chain order. Rank zero gives a native read-only
    /// slice. Other ranks give a random-access range of borrowed variable views.
    @property auto draws() const @safe { return sequence(0, chains * iterations); }

    /// Returns: A random-access range of per-chain draw sequences in fit order.
    @property auto byChain() const @safe
    {
        import std.algorithm.iteration : map;
        import std.range : iota;
        auto view = this;
        return iota(chains).map!(i => view.sequence(i * view.iterations, view.iterations));
    }

    /++ Params:
            coordinates = Zero-based indices for one scalar coefficient.
        Returns: A scalar variable sharing all chains and iterations of this coefficient.
        Throws: CsvException for invalid coordinates.
    +/
    auto element(const(size_t)[] coordinates...) const @safe
    {
        auto trace = pooled.series(coordinates);
        return FitVariable!0(DrawView(pooled.shape[0 .. 1], pooled.strides[0 .. 1], trace),
                             chains, iterations);
    }

    /++ Params:
            index = Zero-based pooled draw index, advancing iteration before chain.
        Returns: The selected scalar or structured value, sharing fit storage.
        Throws: CsvException for an invalid index.
    +/
    auto at(size_t index) const @safe
    {
        enforce!CsvException(index < chains * iterations, "Draw index out of bounds");
        return draws[index];
    }

    /++ Params:
            chain = Zero-based chain in fit order.
            draw = Zero-based saved iteration within the chain.
        Returns: The scalar or structured value for the specified chain and iteration.
        Throws: CsvException for an invalid chain or iteration.
    +/
    auto at(size_t chain, size_t draw) const @safe
    {
        enforce!CsvException(chain < chains && draw < iterations, "Chain or draw index out of bounds");
        return at(chain * iterations + draw);
    }
}

/++ Params:
        rank = Expected number of Stan variable axes, excluding chain and iteration.
            Omit for runtime-rank access. Use 0 for a scalar, 1 for a vector-shaped
            variable and 2 for a matrix-shaped variable.
        fit = Nonempty sampling fit.
        name = Base name, exact scalar diagnostic name or dense tuple member path.
            Use one-based CSV indices and tuple positions, such as records.2:1.
            Only dimensions after the final tuple position contribute to rank.
        phase = Sampling by default, or saved warmup.
    Returns: A read-only variable sharing the packed phase and keeping it alive.
        The header establishes indexed extents and cannot distinguish declarations
        that emit identical labels, or identify variables with zero emitted columns.
    Throws: CsvException for an empty fit, unknown name, unsupported labels or rank mismatch.
+/
auto variable(int rank = -1)(const SampleFit fit, string name, DrawPhase phase = DrawPhase.sampling) @safe
    if (rank >= -1)
{
    enforce!CsvException(fit.chainCount, "Cannot select a variable from an empty fit");
    auto first = fit.chain(0);
    auto warming = phase == DrawPhase.warmup;
    auto pooled = first.pooledVariable(name, warming);
    static if (rank >= 0)
        enforce!CsvException(pooled.shape.length - 1 == rank, "Unexpected variable rank for " ~ name);
    return FitVariable!rank(pooled, fit.chainCount, warming ? first.warmupCount : first.sampleCount);
}

///
unittest
{
    import cmdstan.sampling : readSampleFit;
    import std.exception : assertThrown;
    import std.range.primitives : isRandomAccessRange;
    auto fit = readSampleFit("tests/fixtures/matrix.csv");
    auto m = fit.variable!2("m");
    assert(m.shape == [1, 2, 2, 3]);
    static assert(isRandomAccessRange!(typeof(m.draws)));
    assert(m.element(1, 2).draws == [23, 123]);
    assert(m.at(1)[1, 2] == m.at(0, 1)[1, 2]);
    assert(m.byChain[0][1][1, 2] == 123);
    double[6] workspace;
    import std.range : enumerate;
    foreach (i, matrix; m.draws.enumerate)
    {
        matrix.copyTo(workspace[]);
        assert(workspace[0] == m.at(i)[0, 0]);
    }
    assert(workspace[] == [111, 121, 112, 122, 113, 123]);
    assert(fit.variable("m").at(1)[1, 2] == 123);
    assertThrown!CsvException(fit.variable!1("m"));
    assertThrown!CsvException(m.element(0, 3));
    assertThrown!CsvException(m.at(1, 0));
}

unittest
{
    import cmdstan.sampling : readSampleFit;

    auto fit = readSampleFit("tests/fixtures/matrix.csv");
    auto m = fit.variable!2("m");
    auto draws = m.draws;
    assert(draws.storage is m.storage);
    assert(draws.front.storage is m.storage[0 .. 11]);
    assert(draws.back.storage is m.storage[1 .. 12]);

    auto tail = draws.save;
    tail.popFront();
    assert(tail.storage is draws.back.storage);
    draws.popBack();
    assert(draws.storage is m.storage[0 .. 11]);
    assert(draws.storage[$ - 1] == draws.front[1, 2]);
    draws.popFront();
    assert(draws.empty && !draws.storage.length);

    auto scalar = fit.variable("lp__");
    assert(scalar.at(0).storage is scalar.storage[0 .. 1]);
}

unittest
{
    import cmdstan.internal.workspace : newDirectory;
    import cmdstan.sampling : readSampleFit;
    import std.exception : assertThrown;
    import std.file : readText, rmdirRecurse, write;
    import std.path : buildPath;
    import std.string : replace;

    // Adapt the hand-authored matrix fixture to two chains of tuple records.
    auto directory = newDirectory(null, "tuple-draws-");
    scope (exit) rmdirRecurse(directory);
    auto a = buildPath(directory, "a.csv");
    auto b = buildPath(directory, "b.csv");
    auto first = "# model = records_model\n" ~ readText("tests/fixtures/matrix.csv")
        .replace("lp__", "r.2:1").replace("m.", "r.2:2.");
    write(a, first);
    write(b, first.replace("id = 7", "id = 2").replace("123", "456").replace("-23", "-56"));
    auto paths = [b, a];
    auto full = readSampleFit(paths);
    auto m = full.variable!2("r.2:2");
    assert(m.shape == [2, 2, 2, 3]);
    assert(m.element(1, 2).draws is full.column("r.2:2.2.3").draws);
    assert(m.byChain[0][1][1, 2] == 456 && m.at(1, 1)[1, 2] == 123);
    assert(full.variable!0("r.2:1").draws is full.column("r.2:1").draws);
    assertThrown!CsvException(full.variable!1("r.2:2"));
    assertThrown!CsvException(full.variable("r.2"));

    auto selected = readSampleFit(paths, ["r.2:2.*"], []);
    assert(selected.variable("r.2:2").storage == m.storage);
    assert(selected.chain(1).variable("r.2:2").series(1, 2) == [23, 123]);
    assert(selected.variable!2("r.2:2", DrawPhase.warmup).element(1, 2).draws == [-56, -23]);
    assert(selected.chain(0).warmupVariable("r.2:2").series(1, 2) == [-56]);

    // Both subsets would form smaller valid matrices after filtering.
    foreach (pattern; ["r.2:2.*.1", "r.2:2.1.*"])
    {
        auto partial = readSampleFit(paths, ["r.2:1", pattern], []);
        assert(partial.variable!0("r.2:1").draws == full.column("r.2:1").draws);
        assert(partial.column("r.2:2.1.1").draws == full.column("r.2:2.1.1").draws);
        assertThrown!CsvException(partial.variable("r.2:2"));
        assertThrown!CsvException(partial.chain(0).warmupVariable("r.2:2"));
    }

    // Filtering out an unrelated column cannot repair an interrupted block.
    write(a, first.replace("r.2:1,r.2:2.1.1", "r.2:2.1.1,other"));
    auto gap = readSampleFit([a], ["r.2:2.*"], []);
    assertThrown!CsvException(gap.variable("r.2:2"));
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
            if (!isSamplerColumn(name) && name !in seen)
            {
                result ~= name;
                seen[name] = true;
            }
        }
    return result;
}

/++ Params:
        fit = Sampling fit to inspect.
    Returns: Sampler diagnostic labels such as energy__, excluding lp__,
        in header order. Returns an empty array for an empty fit.
+/
string[] samplerColumnNames(const SampleFit fit) @safe
{
    string[] result;
    if (fit.chainCount)
        foreach (label; fit.chain(0).columnNames)
            if (isSamplerColumn(label)) result ~= label;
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
    auto selected = readSampleFit([b, a], ["z", "t:2"]);
    assert(selected.chain(1).columnNames == ["z.real", "z.imag", "t:2"]);
    assert(selected.column("t:2").draws == fit.column("t:2").draws);
    remove(a);
    remove(b);
    import std.algorithm : equal, map;
    assert(fit.columns.map!(c => c.name).equal(["lp__", "x", "z.real", "z.imag", "t:1", "t:2"]));
    assert(fit.column("x").draws == [11, 12, 1, 6]);
    foreach (c; fit.columns)
        foreach (i; 0 .. fit.chainCount)
            assert(c.byChain[i] is fit.chain(i).column(c.name));
    auto emptyWarmup = fit.column("z.imag", DrawPhase.warmup);
    assert(emptyWarmup.byChain.length == 2 && emptyWarmup.byChain[1].length == 0);
    assertThrown!CsvException(fit.column("z"));
    assert(SampleFit.init.columns.empty);
    assertThrown!CsvException(SampleFit.init.column("x"));
    auto x = fit.variable!0("x");
    assert(x.shape == [2, 2]);
    assert(x.byChain[1] is fit.chain(1).column("x"));
    assert(x.draws == [11, 12, 1, 6]);
    assert(x.draws[2 .. $] is x.byChain[1]);
    auto warm = fit.variable!0("x", DrawPhase.warmup);
    assert(warm.shape == [2, 0] && warm.byChain.length == 2);
    assert(warm.draws.length == 0 && warm.byChain[1].length == 0);
    assertThrown!CsvException(warm.element(0));

    assert(fit.variableNames == ["lp__", "x", "z", "t"]);
    assert(fit.samplerColumnNames.length == 0);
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
