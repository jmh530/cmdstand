/// Read CmdStan sampling and summary CSV files independently of an installation.
module cmdstan.csv;

import std.algorithm : splitter, startsWith, endsWith;
import std.array : split;
import std.conv : to;
import std.exception : basicExceptionCtors, enforce;
import std.stdio : File;
import std.string : indexOf, strip;
import std.typecons : Nullable;

/// Invalid CSV data, incompatible draw layout or invalid column or coordinate selection.
class CsvException : Exception
{
    /// Inherit the standard exception constructors.
    mixin basicExceptionCtors;
}

/// A read-only view of one dense variable in one chain and sampling phase.
struct DrawView
{
    private const(size_t)[] extents, steps;
    private const(double)[] buffer;

    /// Returns: Saved iteration count followed by the extents in CSV index order.
    @property const(size_t)[] shape() const @safe pure nothrow { return extents; }
    /// Returns: Distance in doubles between consecutive elements on each axis.
    @property const(size_t)[] strides() const @safe pure nothrow { return steps; }
    /// Returns: Read-only backing span, including any gaps between columns.
    @property const(double)[] storage() const @safe pure nothrow { return buffer; }

    /++ Returns: Dense variable data in CSV column order.
        Throws: CsvException if other chains occur between this view's columns.
    +/
    @property const(double)[] data() const @safe
    {
        size_t cells = 1;
        foreach (extent; extents) cells *= extent;
        enforce!CsvException(!extents.length || cells == buffer.length, "Variable is strided");
        return buffer;
    }

    /++ Params:
            coordinates = Zero-based variable indices, excluding the iteration axis.
                Pass no indices for a scalar.
        Returns: All saved iterations at the given coordinate, sharing the chain buffer.
            The slice is empty for a phase with zero saved iterations.
        Throws: CsvException for the wrong number of indices or an out-of-bounds coordinate.
    +/
    const(double)[] series(const(size_t)[] coordinates...) const @safe
    {
        enforce!CsvException(extents.length && coordinates.length == extents.length - 1,
                             "Wrong number of variable indices");
        size_t offset;
        foreach (i, coordinate; coordinates)
        {
            enforce!CsvException(coordinate < extents[i + 1], "Variable index out of bounds");
            offset += coordinate * steps[i + 1];
        }
        return buffer[offset .. offset + extents[0]];
    }
}

// Configuration fields that identify compatible draw layouts across chains.
package(cmdstan) struct SampleLayout
{
    string model, algorithm, engine;
    size_t samples, warmup, thin;
    bool saveWarmup;

    private size_t saved(size_t count) const
    {
        return count / thin + (count % thin != 0);
    }

    private size_t savedWarmup() const
    {
        return saveWarmup && algorithm != "fixed_param" ? saved(warmup) : 0;
    }
}

package(cmdstan) size_t countSetting(const string[string] settings, string key, string path)
{
    auto value = key in settings;
    enforce!CsvException(value !is null, path ~ ": missing " ~ key);
    try { return (*value).to!size_t; }
    catch (Exception) { throw new CsvException(path ~ ": invalid " ~ key); }
}

package(cmdstan) bool flagSetting(const string[string] settings, string key, string path)
{
    auto value = settings.get(key, "");
    enforce!CsvException(value == "0" || value == "1" || value == "false" || value == "true",
                         path ~ ": invalid " ~ key);
    return value == "1" || value == "true";
}

private SampleLayout sampleLayout(const string[string] settings, string path)
{
    auto thin = countSetting(settings, "thin", path);
    enforce!CsvException(thin > 0, path ~ ": thin must be positive");
    return SampleLayout(settings.get("model", ""), settings.get("algorithm", ""),
        settings.get("engine", ""), countSetting(settings, "num_samples", path),
        countSetting(settings, "num_warmup", path), thin, flagSetting(settings, "save_warmup", path));
}

// Markerless CSVs use the declared counts. When CmdStan records the boundary,
// the marker must agree with those counts before the rows can be used.
private void checkAdaptationBoundary(ref bool seen, size_t row, size_t warmup, string path)
{
    enforce!CsvException(!seen, path ~ ": duplicate adaptation termination marker");
    enforce!CsvException(row == warmup, path ~ ": adaptation termination marker disagrees with saved warmup count");
    seen = true;
}

/// CmdStan's elapsed time in seconds for one chain. Missing phases are null.
struct ChainTiming
{
    /// Recorded warmup, sampling and total elapsed seconds, respectively.
    Nullable!double warmupSeconds, samplingSeconds, totalSeconds;
}

/// Recorded model and sampler configuration. Missing text fields are empty.
struct ChainMetadata
{
    /// Model name, sampling algorithm and HMC engine from the CSV header.
    string model, algorithm, engine;
    /// Counts requested before thinning and the interval between saved draws.
    size_t samples, warmup, thin;
    /// Whether the run was configured to save warmup draws.
    bool saveWarmup;
    /// The recorded NUTS maximum tree depth, or null if absent.
    Nullable!uint maxDepth;
}

// CmdStan reports the log density alongside diagnostics, but it is a draw.
package(cmdstan) bool isSamplerColumn(string label) @safe
{
    return label != "lp__" && label.endsWith("__");
}

// Compile selectors once per import. Exact lookups stay constant-time even
// when the caller supplies a long list of individual coefficients.
private struct ColumnFilter
{
    private struct Pattern
    {
        string prefix, suffix;
        bool found;
    }

    private bool[string] exact;
    private Pattern[] patterns;
    private bool all;

    this(const(string)[] selectors)
    {
        foreach (selector; selectors)
        {
            auto star = selector.indexOf('*');
            if (star < 0)
                exact[selector] = false;
            else if (selector == "*")
                all = true;
            else
            {
                auto suffix = selector[star + 1 .. $];
                enforce!CsvException(suffix.indexOf('*') < 0, "Expected at most one * in " ~ selector);
                patterns ~= Pattern(selector[0 .. star], suffix);
            }
        }
    }

    bool matches(string label, string base)
    {
        auto byLabel = label in exact;
        auto byBase = base in exact;
        if (byLabel) *byLabel = true;
        if (byBase) *byBase = true;
        bool keep = all || byLabel || byBase;
        foreach (ref pattern; patterns)
        {
            if (label.length >= pattern.prefix.length + pattern.suffix.length &&
                label.startsWith(pattern.prefix) && label.endsWith(pattern.suffix))
            {
                pattern.found = true;
                keep = true;
            }
        }
        return keep;
    }

    void validate() const
    {
        foreach (name, found; exact)
            enforce!CsvException(found, "Unknown CSV variable or column " ~ name);
        foreach (pattern; patterns)
            enforce!CsvException(pattern.found, "No CSV column matches " ~ pattern.prefix ~ "*" ~ pattern.suffix);
    }
}

/// Draws for one chain. A fit shares packed phase buffers across chain descriptors.
struct ChainDraws
{
    private string[] names;
    private size_t[string] indices;
    private double[] posterior, warmup;
    private size_t chainIndex, chains = 1;
    private bool[string] incomplete;

    // Resolve the selection once before allocating either phase. The map
    // uses size_t.max for omitted input columns and is shared by all files.
    package(cmdstan) size_t[] selectColumns(const(string)[] variables, const(string)[] samplerColumns)
    {
        import std.string : indexOfAny;

        auto model = ColumnFilter(variables);
        auto sampler = ColumnFilter(samplerColumns);
        size_t[string] nextIndex;
        auto source = names;
        names = null;
        indices = null;
        auto destinations = new size_t[source.length];
        foreach (i, label; source)
        {
            auto split = label.indexOfAny(".:");
            auto base = split < 0 ? label : label[0 .. split];
            bool keep = isSamplerColumn(label) ? sampler.matches(label, label) : model.matches(label, base);
            // A skipped coefficient or a gap in the original block rules out
            // dense access, even if the surviving labels look complete.
            if (split >= 0)
            {
                if (auto next = base in nextIndex)
                {
                    if (keep ? *next != i : *next != size_t.max)
                        incomplete[base] = true;
                }
                nextIndex[base] = keep ? i + 1 : size_t.max;
            }
            if (!keep)
            {
                destinations[i] = size_t.max;
                continue;
            }
            destinations[i] = names.length;
            indices[label] = names.length;
            names ~= label;
        }
        if (incomplete.length)
            checkTupleSelection(source, destinations, nextIndex);
        model.validate();
        sampler.validate();
        enforce!CsvException(names.length, "Selection retained no columns");
        return destinations;
    }

    // A partial tuple can still contain complete dense members. Track only
    // retained members of affected variables, reusing the base-name map.
    private void checkTupleSelection(const(string)[] source, const(size_t)[] destinations,
                                     size_t[string] nextIndex)
    {
        import std.string : indexOfAny;
        bool found;
        foreach (label; names)
        {
            auto member = tupleMember(label);
            if (!member.length || label[0 .. label.indexOfAny(".:")] !in incomplete) continue;
            nextIndex[member] = size_t.max;
            found = true;
        }
        if (!found) return;
        // Check the original header. A missing final row or column can
        // otherwise make a matrix appear to have a smaller valid shape.
        foreach (i, label; source)
        {
            auto member = tupleMember(label);
            if (!member.length) continue;
            if (auto next = member in nextIndex)
            {
                if (destinations[i] == size_t.max || (*next != size_t.max && *next != i))
                    incomplete[member] = true;
                *next = i + 1;
            }
        }
    }

    package(cmdstan) void reserve(size_t totalChains)
    {
        enforce!CsvException(totalChains &&
            savedSamples <= size_t.max / double.sizeof / names.length / totalChains &&
            savedWarmup <= size_t.max / double.sizeof / names.length / totalChains,
            "Packed draw buffer too large");
        chains = totalChains;
        posterior.length = savedSamples * names.length * chains;
        warmup.length = savedWarmup * names.length * chains;
    }

    package(cmdstan) void share(ref ChainDraws first, size_t ordinal)
    {
        names = first.names;
        indices = first.indices;
        incomplete = first.incomplete;
        chains = first.chains;
        chainIndex = ordinal;
        posterior = first.posterior;
        warmup = first.warmup;
    }

    package(cmdstan) DrawView pooledVariable(string name, bool warming) const @safe
    {
        enforce!CsvException(name !in incomplete, "Partially selected variable " ~ name);
        return denseView(names, name, warming ? warmup : posterior,
                         chains * (warming ? savedWarmup : savedSamples));
    }
    private string[] annotations;
    private size_t savedSamples, savedWarmup;
    private Nullable!uint maxDepth;
    private ChainTiming elapsed;
    package(cmdstan) uint id;
    package(cmdstan) bool hasRecordedId;
    package(cmdstan) uint nativeChainCount = 1;
    package(cmdstan) string outputFile;
    package(cmdstan) SampleLayout layout;
    package(cmdstan) string recordedSeed;

    /// Returns: Retained scalar column labels in original file order.
    @property const(string)[] columnNames() const @safe pure nothrow { return names; }
    /// Returns: Configuration, adaptation, and timing comments, in file order.
    @property const(string)[] comments() const @safe pure nothrow { return annotations; }
    /// Returns: Recorded ID (zero if absent), or the individual chain ID
    /// resolved by readSampleFit for a native multi-chain run.
    @property uint chainId() const @safe pure nothrow { return id; }
    /// Returns: Number of sampling iterations saved after thinning.
    @property size_t sampleCount() const @safe pure nothrow { return savedSamples; }
    /// Returns: Number of saved warmup iterations after thinning.
    @property size_t warmupCount() const @safe pure nothrow { return savedWarmup; }
    /// Returns: Configuration used for this chain, including pre-thinning iteration counts.
    @property ChainMetadata metadata() const @safe pure nothrow
    {
        return ChainMetadata(layout.model, layout.algorithm, layout.engine,
            layout.samples, layout.warmup, layout.thin, layout.saveWarmup, maxDepth);
    }
    /// Returns: Times recorded at the end of the CSV in seconds; absent timings are null.
    @property ChainTiming timing() const @safe pure nothrow { return elapsed; }

    /++ Params:
            name = Exact CSV label, including any one-based Stan indices.
        Returns: Contiguous read-only view of the sampling draws.
        Throws: CsvException for an unknown label.
    +/
    const(double)[] column(string name) const @safe
    {
        return values(name, posterior, savedSamples);
    }

    /++ Params:
            name = Exact CSV label.
        Returns: Contiguous saved warmup draws, empty when warmup was discarded.
        Throws: CsvException for an unknown label.
    +/
    const(double)[] warmupColumn(string name) const @safe
    {
        return values(name, warmup, savedWarmup);
    }

    /++ Params:
            name = Base CSV variable name or a dense tuple member path such as
                t:2 or records.1:2. Array indices and tuple positions are one-based.
        Returns: A sampling view sharing the chain's numeric storage. Shape and
            element strides include the iteration axis first. The header must
            describe a scalar or a contiguous dense block of one-based numeric indices.
        Throws: CsvException for an unknown variable or unsupported layout.
    +/
    DrawView variable(string name) const @safe
    {
        return view(name, posterior, savedSamples);
    }

    ///
    unittest
    {
        auto chain = readSampleCsv("tests/fixtures/matrix.csv");
        auto m = chain.variable("m");
        assert(m.shape == [2, 2, 3] && m.strides == [1, 2, 4]);
        assert(m.series(1, 2) is chain.column("m.2.3"));
    }

    /++ Params:
            name = Base CSV variable name or a dense tuple member path such as
                t:2 or records.1:2. Array indices and tuple positions are one-based.
        Returns: A shared read-only view with the same variable axes as variable().
            Its first extent is zero when warmup was discarded.
        Throws: CsvException for an unknown variable or unsupported layout.
    +/
    DrawView warmupVariable(string name) const @safe
    {
        return view(name, warmup, savedWarmup);
    }

    unittest
    {
        import std.exception : assertThrown;
        auto chain = readSampleCsv("tests/fixtures/matrix.csv");
        auto m = chain.variable("m");
        auto warm = chain.warmupVariable("m");
        assert(warm.shape == [1, 2, 3] && warm.strides == [1, 1, 2]);
        foreach (col; 0 .. 3)
            foreach (row; 0 .. 2)
            {
                auto label = "m." ~ (row + 1).to!string ~ "." ~ (col + 1).to!string;
                auto value = 10 * (row + 1) + col + 1;
                assert(m.series(row, col) is chain.column(label));
                assert(warm.series(row, col) is chain.warmupColumn(label));
                assert(m.series(row, col) == [value, value + 100]);
                assert(warm.series(row, col) == [-value]);
                assert(m.data[1 + row * m.strides[1] + col * m.strides[2]] == value + 100);
            }
        auto lp = chain.variable("lp__");
        assert(lp.shape == [2] && lp.strides == [1] && lp.series() is chain.column("lp__"));
        assertThrown!CsvException(m.series(0));
        assertThrown!CsvException(m.series(2, 0));
        assertThrown!CsvException(m.series(0, 3));
        assertThrown!CsvException(chain.variable("missing"));
        assertThrown!CsvException(chain.variable("m.1"));
    }

    private DrawView view(string name, const(double)[] buffer, size_t count) const @safe
    {
        enforce!CsvException(name !in incomplete, "Partially selected variable " ~ name);
        auto pooled = denseView(names, name, buffer, count * chains);
        if (chains == 1) return pooled;
        auto shape = pooled.extents.dup;
        shape[0] = count;
        const offset = chainIndex * count;
        return DrawView(shape, pooled.steps, pooled.buffer[offset .. $ - (chains - chainIndex - 1) * count]);
    }

    package(cmdstan) const(double)[] pooledColumn(scope const(char)[] name, bool warming) const @safe
    {
        auto index = columnIndex(name);
        auto count = chains * (warming ? savedWarmup : savedSamples);
        auto buffer = warming ? warmup : posterior;
        return buffer[index * count .. (index + 1) * count];
    }

    private size_t columnIndex(scope const(char)[] name) const @safe
    {
        auto index = name in indices;
        if (!index) throw new CsvException("Unknown CmdStan column " ~ name.idup);
        return *index;
    }

    private const(double)[] values(string name, const(double)[] buffer, size_t count) const @safe
    {
        const offset = (columnIndex(name) * chains + chainIndex) * count;
        return buffer[offset .. offset + count];
    }
}

// Keep array indices before the last tuple slot. Only the indices
// following that slot describe the shape of the selected member.
private string tupleMember(string label) @safe
{
    import std.string : lastIndexOf;
    auto slot = label.lastIndexOf(':');
    if (slot < 0) return null;
    auto dot = label[slot .. $].indexOf('.');
    return dot < 0 ? label : label[0 .. slot + dot];
}

private void checkDenseName(string name) @safe
{
    import std.string : indexOfAny;
    auto split = name.indexOfAny(".:");
    enforce!CsvException(name.length && split != 0, "Expected a variable name: " ~ name);
    if (split < 0) return;

    // A qualified name must end at a tuple slot, never at an array index.
    auto suffix = name[split .. $];
    char separator;
    while (suffix.length)
    {
        separator = suffix[0];
        enforce!CsvException(separator == ':' || separator == '.', "Invalid tuple path: " ~ name);
        readIndex(suffix, separator);
    }
    enforce!CsvException(separator == ':', "Expected a tuple member: " ~ name);
}

private DrawView denseView(const(string)[] names, string name, const(double)[] buffer, size_t count) @safe
{
    checkDenseName(name);
    auto prefix = name ~ ".";
    size_t first = names.length, width;
    foreach (i, label; names)
    {
        if (label != name && !label.startsWith(prefix)) continue;
        if (!width) first = i;
        enforce!CsvException(i == first + width, "Noncontiguous columns for " ~ name);
        ++width;
    }
    enforce!CsvException(width, "Unknown CSV variable " ~ name);

    // In canonical order the last label contains the extents. Check the
    // observed width before using those extents in any stride arithmetic.
    auto suffix = names[first + width - 1][name.length .. $];
    size_t[] shape = [count];
    size_t remaining = width;
    while (suffix.length)
    {
        auto extent = readIndex(suffix);
        enforce!CsvException(remaining % extent == 0, "Incomplete variable layout for " ~ name);
        remaining /= extent;
        shape ~= extent;
    }
    enforce!CsvException(remaining == 1, "Incomplete variable layout for " ~ name);
    foreach (i, label; names[first .. first + width])
    {
        suffix = label[name.length .. $];
        size_t ordinal = i;
        foreach (extent; shape[1 .. $])
        {
            enforce!CsvException(readIndex(suffix) == 1 + ordinal % extent,
                                 "Unexpected CSV column " ~ label);
            ordinal /= extent;
        }
        enforce!CsvException(!suffix.length, "Unexpected CSV column " ~ label);
    }
    auto strides = new size_t[shape.length];
    strides[0] = 1;
    foreach (i; 1 .. shape.length)
        strides[i] = strides[i - 1] * shape[i - 1];
    return DrawView(shape, strides, buffer[first * count .. (first + width) * count]);
}

// Consume one canonical, positive decimal index, including its leading separator.
private size_t readIndex(ref string suffix, char separator = '.') @safe
{
    import std.ascii : isDigit;
    enforce!CsvException(suffix.length >= 2 && suffix[0] == separator &&
                         suffix[1] >= '1' && suffix[1] <= '9', "Expected CSV index: " ~ suffix);
    size_t value, i = 1;
    while (i < suffix.length && isDigit(suffix[i]))
    {
        size_t digit = suffix[i++] - '0';
        enforce!CsvException(value <= (size_t.max - digit) / 10, "CSV index too large");
        value = value * 10 + digit;
    }
    suffix = suffix[i .. $];
    return value;
}

/++ Params:
        path = Path to one CmdStan sample-method CSV with configuration comments.
    Returns: An owned chain, including exact raw columns and saved warmup.
        Indexed columns are checked for a dense shape when selecting a variable view.
    Throws: CsvException for missing configuration, invalid numbers, inconsistent
        row widths or incorrect draw counts. File errors propagate from Phobos.
+/
ChainDraws readSampleCsv(string path)
{
    import std.file : getSize;
    auto input = File(path, "rb");
    return readChain(input, path, getSize(path));
}

unittest
{
    import std.exception : assertThrown;
    auto chain = readSampleCsv("tests/fixtures/matrix.csv");
    assert(chain.column("m.2.3") == [23, 123]);
    assert(chain.column("m.1.2") == [12, 112]);
    assert(chain.warmupColumn("m.2.3") == [-23]);
    assert(chain.chainId == 7);
    assertThrown!CsvException(chain.column("missing"));
    auto realChain = readSampleCsv("tests/fixtures/bernoulli-2.39.0.csv");
    assert(realChain.chainId == 1 && realChain.sampleCount == 16 && realChain.warmupCount == 50);
    assert(realChain.warmupColumn("theta")[0] == 0.5);
    assert(realChain.column("theta")[0] == 0.4112121588636225);
    assert(realChain.column("theta")[$ - 1] == 0.24015018699494711);
}

unittest
{
    import std.exception : assertThrown;
    import std.math : isNaN, signbit;
    import std.string : replace;
    enum config = "# method = sample\r\n# num_samples = 1\r\n# num_warmup = 0\r\n" ~
                  "# thin = 1\r\n# save_warmup = 0\r\n";
    ChainDraws fixture(string content)
    {
        auto file = File.tmpfile();
        file.write(content);
        file.rewind();
        return readChain(file, "fixture", content.length);
    }
    auto c = fixture(config ~ "z,small,hi,lo,n,theta\r\n-0,4.9406564584124654e-324,inf,-inf,nan,1.0000000000000002\r\n");
    assert(signbit(c.column("z")[0]));
    assert(c.column("small")[0] == double.min_normal * double.epsilon);
    assert(c.column("hi")[0] == double.infinity && c.column("lo")[0] == -double.infinity);
    assert(isNaN(c.column("n")[0]));
    assert(c.column("theta")[0] == 1 + double.epsilon && !c.warmupCount);
    // Hand-authored nested tuple with an array index before the final slot.
    auto tuples = fixture(config ~ "t:1.2:2.1,t:1.2:2.2,t:1.2:20,t:3.real,t:3.imag\n5,6,7,8,9");
    assert(tuples.variable("t:1.2:2").series(1) is tuples.column("t:1.2:2.2"));
    assert(tuples.variable("t:1.2:20").series() == [7]);
    foreach (name; ["t", "t:1", "t:1.2", "t:1.2:2.1", "t:3"])
        assertThrown!CsvException(tuples.variable(name));
    foreach (bad; [":1", "t:0", "t:01", "t:", "t.0:1", "t::2", "t:1x:2", "t:18446744073709551616"])
    {
        auto malformed = fixture(config ~ bad ~ "\n1");
        assertThrown!CsvException(malformed.variable(bad));
    }
    auto vectorChain = fixture(config ~ "v.1,v.2,vv.1\n7,8,9");
    auto vector = vectorChain.variable("v");
    assert(vector.shape == [1, 2] && vector.strides == [1, 1]);
    assert(vector.series(1) is vectorChain.column("v.2"));
    assert(vectorChain.variable("vv").shape == [1, 1]);
    auto empty = vectorChain.warmupVariable("v");
    assert(empty.shape == [0, 2] && empty.strides == [1, 0]);
    assert(empty.data.length == 0 && empty.series(1).length == 0);
    assertThrown!CsvException(empty.series(2));
    // Hand-authored rank-four output with singleton axes and distinct phases.
    auto tensor = fixture(config.replace("num_warmup = 0", "num_warmup = 1")
        .replace("save_warmup = 0", "save_warmup = 1") ~
        "v.1.1.1.1,v.1.2.1.1,v.1.1.1.2,v.1.2.1.2\n-1,-2,-3,-4\n1,2,3,4");
    auto draws = tensor.variable("v");
    assert(draws.shape == [1, 1, 2, 1, 2] && draws.strides == [1, 1, 1, 2, 2]);
    auto warmDraws = tensor.warmupVariable("v");
    foreach (j; 0 .. 2)
        foreach (k; 0 .. 2)
        {
            auto label = "v.1." ~ (j + 1).to!string ~ ".1." ~ (k + 1).to!string;
            auto trace = draws.series(0, j, 0, k);
            auto warmTrace = warmDraws.series(0, j, 0, k);
            assert(trace is tensor.column(label) && warmTrace is tensor.warmupColumn(label));
            assert(trace[0] == 1 + j + 2 * k && warmTrace[0] == -trace[0]);
        }
    assertThrown!CsvException(draws.series(0, 1, 1, 0));
    foreach (labels; ["v.2,v.1", "v.1,v.3", "v,v.2", "v.1,v.2.1",
                      "v.1,x,v.2", "v.1.1,v.1.2,v.2.1,v.2.2", "v.1.1.1,v.1.2",
                      "v.1.1,v.1.1.2", "v.1.1.1,v.1.1.3", "v.4294967296.4294967296.1",
                      "v.0", "v.01", "v.real", "v.18446744073709551616"])
    {
        import std.array : replicate;
        auto fields = labels.split(",");
        auto raw = fixture(config ~ labels ~ "\n1" ~ ",1".replicate(fields.length - 1));
        assert(raw.column(fields[0])[0] == 1);
        assertThrown!CsvException(raw.variable("v"));
    }
    auto fixed = fixture("# method = sample\n# algorithm = fixed_param\n# num_samples = 3\n" ~
                         "# num_warmup = 100\n# save_warmup = true\n# thin = 2\nx\n4\n8\n");
    assert(fixed.column("x") == [4, 8] && !fixed.warmupColumn("x").length);
    foreach (bad; ["a,a\n1,2", "a,b\n1", "a\n1,2", "a\n", "a\n1oops",
                   "a\n1,", "a\n1\n2", "a\n0x1p0", "a\n1f", "a\n1_0"])
        assertThrown!CsvException(fixture(config ~ bad));
    assertThrown!CsvException(fixture(config.replace("num_samples = 1", "num_samples = 9999999999") ~ "a\n1"));
}

package(cmdstan) ChainDraws readChain(File input, string path, ulong bytes,
                                     scope const(size_t)[] delegate(ref ChainDraws) prepare = null)
{
    auto locale = numericLocale();
    enforce!CsvException(locale !is null, "Could not create C numeric locale");
    scope (exit) freeLocale(locale);
    ChainDraws chain;
    size_t lineNumber, row;
    const(string)[] sourceNames;
    const(size_t)[] destinations;
    string[string] settings;
    bool inOutput, inTiming, sawBoundary;

    void check(bool condition, lazy string detail)
    {
        if (!condition)
            throw new CsvException(path ~ "(" ~ lineNumber.to!string ~ "): " ~ detail);
    }

    foreach (raw; input.byLine())
    {
        ++lineNumber;
        auto line = raw.strip;
        if (!line.length) continue;
        if (line[0] == '#')
        {
            string comment = line[1 .. $].strip.idup;
            chain.annotations ~= comment;
            if (chain.names.length)
            {
                if (comment == "Adaptation terminated")
                    checkAdaptationBoundary(sawBoundary, row, chain.savedWarmup, path);
                readTiming(comment, chain.elapsed, inTiming, locale);
                continue;
            }
            check(comment != "Adaptation terminated", "adaptation termination marker before sample header");
            auto eq = comment.indexOf('=');
            if (eq < 0)
            {
                inOutput = comment == "output";
                continue;
            }
            auto value = comment[eq + 1 .. $].strip;
            if (value.endsWith("(Default)"))
                value = value[0 .. $ - "(Default)".length].strip;
            auto key = comment[0 .. eq].strip;
            if (inOutput && key == "file") chain.outputFile = value;
            settings[key] = value;
            continue;
        }
        if (!chain.names.length)
        {
            check(settings.get("method", "") == "sample", "expected method=sample");
            chain.layout = sampleLayout(settings, path);
            chain.savedSamples = chain.layout.saved(chain.layout.samples);
            chain.savedWarmup = chain.layout.savedWarmup;
            chain.recordedSeed = settings.get("seed", "");
            if ("max_depth" in settings)
            {
                auto depth = countSetting(settings, "max_depth", path);
                check(depth > 0 && depth <= int.max, "invalid max_depth");
                chain.maxDepth = cast(uint) depth;
            }
            if ("num_chains" in settings)
            {
                auto count = countSetting(settings, "num_chains", path);
                check(count > 0 && count <= uint.max, "invalid num_chains");
                chain.nativeChainCount = cast(uint) count;
            }
            if ("id" in settings)
            {
                auto id = countSetting(settings, "id", path);
                check(id <= uint.max, "invalid chain id");
                chain.id = cast(uint) id;
                chain.hasRecordedId = true;
            }
            chain.names = line.idup.split(",");
            foreach (index, ref name; chain.names)
            {
                name = name.strip;
                check(name.length && name !in chain.indices, "empty or duplicate column " ~ name);
                chain.indices[name] = index;
            }
            // At least one byte per cell must exist even in the smallest valid CSV.
            size_t width = chain.names.length;
            ulong limit = bytes / width;
            check(chain.savedSamples <= limit && chain.savedWarmup <= limit - chain.savedSamples,
                  "declared draws exceed file size");
            check(chain.savedSamples <= size_t.max / double.sizeof / width &&
                  chain.savedWarmup <= size_t.max / double.sizeof / width, "draw buffer too large");
            sourceNames = chain.names;
            if (prepare is null) chain.reserve(1);
            else destinations = prepare(chain);
            continue;
        }
        bool warming = row < chain.savedWarmup;
        auto count = warming ? chain.savedWarmup : chain.savedSamples;
        auto index = warming ? row : row - chain.savedWarmup;
        check(index < count, "extra draw row");
        auto target = warming ? chain.warmup : chain.posterior;
        size_t col;
        foreach (field; line.splitter(','))
        {
            check(col < sourceNames.length, "extra column");
            auto token = field.strip;
            double value;
            try
            {
                value = parseCell(token, locale);
            }
            catch (Exception)
            {
                throw new CsvException(path ~ "(" ~ lineNumber.to!string ~ "): invalid value for " ~ sourceNames[col]);
            }
            auto destination = destinations.length ? destinations[col] : col;
            ++col;
            if (destination != size_t.max)
                target[(destination * chain.chains + chain.chainIndex) * count + index] = value;
        }
        check(col == sourceNames.length, "missing column");
        ++row;
    }
    check(chain.names.length != 0, "missing header");
    check(row == chain.savedSamples + chain.savedWarmup, "incomplete chain");
    return chain;
}

// Preserve unrelated annotations, including timing text from other writers.
private void readTiming(string comment, ref ChainTiming timing, ref bool inTiming, NumericLocale locale)
{
    import std.math : isFinite;
    enum prefix = "Elapsed Time:";
    if (comment.startsWith(prefix))
    {
        inTiming = true;
        comment = comment[prefix.length .. $].strip;
    }
    else if (!inTiming) return;
    auto split = comment.indexOf(" seconds (");
    if (split <= 0) { inTiming = false; return; }
    auto label = comment[split + " seconds ".length .. $];
    inTiming = label == "(Warm-up)" || label == "(Sampling)";
    if (!inTiming && label != "(Total)") return;
    double seconds;
    try { seconds = parseCell(comment[0 .. split], locale); }
    catch (CsvException) { return; }
    if (!seconds.isFinite || seconds < 0) return;
    if (label == "(Warm-up)") timing.warmupSeconds = seconds;
    else if (label == "(Sampling)") timing.samplingSeconds = seconds;
    else timing.totalSeconds = seconds;
}

// Restrict conversion to the decimal grammar used by CmdStan CSV.
private double parseCell(const(char)[] token, NumericLocale locale)
{
    import std.ascii : isDigit;
    import std.string : icmp;
    size_t i;
    if (token.length && (token[0] == '+' || token[0] == '-')) ++i;
    auto unsigned = token[i .. $];
    if (icmp(unsigned, "nan") == 0) return double.nan;
    if (icmp(unsigned, "inf") == 0 || icmp(unsigned, "infinity") == 0)
        return token[0] == '-' ? -double.infinity : double.infinity;
    size_t digits()
    {
        size_t start = i;
        while (i < token.length && isDigit(token[i])) ++i;
        return i - start;
    }
    size_t count = digits();
    if (i < token.length && token[i] == '.')
    {
        ++i;
        count += digits();
    }
    enforce!CsvException(count, "Missing significand");
    if (i < token.length && (token[i] == 'e' || token[i] == 'E'))
    {
        ++i;
        if (i < token.length && (token[i] == '+' || token[i] == '-')) ++i;
        enforce!CsvException(digits(), "Missing exponent");
    }
    enforce!CsvException(i == token.length, "Unexpected character in number");
    // The C runtime converts directly to binary64, including halfway cases.
    // Keep ordinary fields on the stack and terminate them before the C call.
    char[64] scratch = void;
    char[] buffer = token.length < scratch.length ? scratch[] : new char[token.length + 1];
    buffer[0 .. token.length] = token;
    buffer[token.length] = 0;
    return parseDecimal(buffer.ptr, null, locale);
}

version (Windows)
{
    private alias NumericLocale = void*;
    private extern(C) NumericLocale _create_locale(int category, const(char)* name);
    private extern(C) void _free_locale(NumericLocale);
    private extern(C) double _strtod_l(const(char)*, char**, NumericLocale);
    private alias freeLocale = _free_locale;
    private alias parseDecimal = _strtod_l;
    private NumericLocale numericLocale()
    {
        import core.stdc.locale : LC_NUMERIC;
        return _create_locale(LC_NUMERIC, "C");
    }
}
else version (Posix)
{
    private import core.sys.posix.locale : NumericLocale = locale_t, newlocale,
        freeLocale = freelocale, LC_NUMERIC_MASK;
    private extern(C) double strtod_l(const(char)*, char**, NumericLocale);
    private alias parseDecimal = strtod_l;
    private NumericLocale numericLocale() { return newlocale(LC_NUMERIC_MASK, "C", null); }
}

/// Owned numeric rows from an inference method, in original CSV column order.
struct MethodTable
{
    private string[] labels;
    private size_t[string] indices;
    private double[] values;
    private size_t rows;

    /// Returns: Number of method-specific rows represented by this table.
    @property size_t rowCount() const @safe pure nothrow { return rows; }

    /// Returns: Scalar CSV labels, including any method-specific diagnostics.
    @property const(string)[] columnNames() const @safe pure nothrow { return labels; }

    /++ Params:
            name = Exact CSV column label.
        Returns: Read-only contiguous column sharing this table's storage.
        Throws: CsvException for an unknown label.
    +/
    const(double)[] column(string name) const @safe
    {
        auto index = name in indices;
        enforce!CsvException(index !is null, "Unknown CmdStan column " ~ name);
        return values[*index * rows .. (*index + 1) * rows];
    }

    /++ Params:
            name = Base name or one-based tuple member path of a scalar or dense indexed variable.
        Returns: Read-only view with row as its first axis, followed by Stan dimensions.
        Throws: CsvException for an unknown name or unsupported column layout.
    +/
    DrawView variable(string name) const @safe
    {
        return denseView(labels, name, values, rows);
    }
}

package(cmdstan) struct MethodCsv
{
    MethodTable table;
    // ADVI writes one transformed variational location before its draws.
    MethodTable estimate;
    string[string] settings;
    string[] comments;
}

private void readSetting(ref string[string] settings, string comment)
{
    auto eq = comment.indexOf('=');
    if (eq < 0) return;
    auto value = comment[eq + 1 .. $].strip;
    if (value.endsWith("(Default)")) value = value[0 .. $ - "(Default)".length].strip;
    settings[comment[0 .. eq].strip] = value;
}

private size_t variationalDrawCount(const string[string] settings,
                                    const size_t[string] columns, string path)
{
    auto algorithm = settings.get("algorithm", "");
    enforce!CsvException(algorithm == "meanfield" || algorithm == "fullrank",
                         path ~ ": invalid variational algorithm");
    foreach (label; ["lp__", "log_p__", "log_g__"])
        enforce!CsvException(label in columns, path ~ ": missing variational column " ~ label);
    auto count = countSetting(settings, "output_samples", path);
    enforce!CsvException(count > 0, path ~ ": expected positive output_samples");
    return count;
}

package(cmdstan) MethodCsv readMethodCsv(string path, string method)
{
    auto file = File(path, "rb");
    auto locale = numericLocale();
    enforce!CsvException(locale !is null, "Could not create C numeric locale");
    scope (exit) freeLocale(locale);
    MethodCsv result;
    auto table = &result.table;
    const advi = method == "variational";
    bool header;
    size_t count;
    foreach (raw; file.byLine())
    {
        auto line = raw.strip;
        if (!line.length) continue;
        if (line[0] == '#')
        {
            if (!header || advi || method == "pathfinder")
            {
                auto comment = line[1 .. $].strip.idup;
                if (!header) readSetting(result.settings, comment);
                if (advi || (header && comment.length)) result.comments ~= comment;
            }
            continue;
        }
        if (header)
        {
            ++count;
            if (method == "pathfinder") result.comments.length = 0; // Only the final footer identifies the output.
            continue;
        }
        header = true;
        table.labels = line.idup.split(",");
        foreach (i, ref label; table.labels)
        {
            label = label.strip;
            enforce!CsvException(label.length && label !in table.indices, path ~ ": invalid column " ~ label);
            table.indices[label] = i;
        }
    }
    enforce!CsvException(header && result.settings.get("method", "") == method,
                         path ~ ": expected " ~ method ~ " output");
    enforce!CsvException(count <= file.size / table.labels.length &&
                         count <= size_t.max / double.sizeof / table.labels.length,
                         path ~ ": output too large");
    const size_t firstDraw = advi ? 1 : 0;
    if (advi)
    {
        enforce!CsvException(count > 0, path ~ ": missing variational estimate");
        enforce!CsvException(count - 1 == variationalDrawCount(result.settings, table.indices, path),
                             path ~ ": unexpected number of variational draws after the location row");
        result.estimate = *table;
        result.estimate.rows = 1;
        result.estimate.values.length = table.labels.length;
    }
    table.rows = count - firstDraw;
    table.values.length = table.rows * table.labels.length;
    file.rewind();
    header = false;
    size_t row, lineNumber;
    foreach (raw; file.byLine())
    {
        ++lineNumber;
        auto line = raw.strip;
        if (!line.length || line[0] == '#') continue;
        if (!header) { header = true; continue; }
        enforce!CsvException(row < count, path ~ ": extra row");
        auto destination = row < firstDraw ? &result.estimate : table;
        const targetRow = row < firstDraw ? 0 : row - firstDraw;
        size_t col;
        foreach (field; line.splitter(','))
        {
            enforce!CsvException(col < table.labels.length, path ~ ": extra column");
            double value;
            try { value = parseCell(field.strip, locale); }
            catch (Exception)
            {
                throw new CsvException(path ~ "(" ~ lineNumber.to!string ~ "): invalid " ~ table.labels[col]);
            }
            destination.values[col * destination.rows + targetRow] = value;
            ++col;
        }
        enforce!CsvException(col == table.labels.length, path ~ ": missing column");
        ++row;
    }
    enforce!CsvException(row == count, path ~ ": incomplete file");
    return result;
}

// CmdStan's standalone GQ reader consumes every numeric row. Project a file
// onto its retained draws, preserving numeric text at the original precision.
package(cmdstan) size_t stageFittedCsv(string path, string destination)
{
    return projectFittedCsv!false(path, destination);
}

package(cmdstan) struct StagedOptimizerMode
{
    string algorithm;
    bool jacobian;
    bool converged;
}

// CmdStan's Laplace reader requires the method comment and reads only the
// first numeric row. Keep the final row of a validated optimizer history.
package(cmdstan) StagedOptimizerMode stageOptimizerMode(string path, string destination)
{
    return projectFittedCsv!true(path, destination);
}

private auto projectFittedCsv(bool forMode)(string path, string destination)
{
    static if (forMode) StagedOptimizerMode mode;
    auto input = File(path, "rb");
    auto output = File(destination, "wb");
    auto locale = numericLocale();
    enforce!CsvException(locale !is null, "Could not create C numeric locale");
    scope (exit) freeLocale(locale);
    string[string] settings;
    size_t width, row, skipped, written, statusIndex = size_t.max;
    bool finalOnly, allowHistory, sawBoundary;
    Nullable!size_t expectedSamples;
    char[] finalRow;
    double code;

    void check(bool ok, lazy string detail)
    {
        enforce!CsvException(ok, path ~ ": " ~ detail);
    }

    foreach (raw; input.byLine())
    {
        auto line = raw.strip;
        if (!line.length) continue;
        if (line[0] == '#')
        {
            auto comment = line[1 .. $].strip;
            if (!width)
            {
                if (comment == "Adaptation terminated") sawBoundary = true;
                else readSetting(settings, comment.idup);
            }
            else if (comment == "Adaptation terminated" && settings.get("method", "") == "sample")
                checkAdaptationBoundary(sawBoundary, row, skipped, path);
            continue;
        }
        if (!width)
        {
            auto labels = line.idup.split(",");
            width = labels.length;
            size_t[string] seen;
            foreach (i, label; labels)
            {
                check(label.length && label == label.strip && label !in seen, "invalid fitted CSV header");
                seen[label] = i;
                if (label == "converged__") statusIndex = i;
            }
            auto method = settings.get("method", "");
            static if (forMode)
            {
                check(method == "optimize", "expected an optimizer mode");
                mode.algorithm = settings.get("algorithm", "");
                mode.jacobian = flagSetting(settings, "jacobian", path);
                output.writeln("# method = optimize");
            }
            switch (method)
            {
                case "sample":
                    check(!sawBoundary, "adaptation termination marker before sample header");
                    auto layout = sampleLayout(settings, path);
                    skipped = layout.savedWarmup;
                    expectedSamples = layout.saved(layout.samples);
                    break;
                case "optimize":
                    finalOnly = true;
                    check("lp__" in seen && statusIndex < width, "missing optimizer columns");
                    allowHistory = optimizerAllowsHistory(settings, path);
                    break;
                case "variational":
                    skipped = 1; // The transformed variational location precedes the draws.
                    expectedSamples = variationalDrawCount(settings, seen, path);
                    break;
                case "":
                    check(!settings.length, "missing fitted method");
                    break;
                default:
                    throw new CsvException(path ~ ": unsupported fitted method " ~ method);
            }
            output.writeln(line);
            continue;
        }
        if (finalOnly && row)
        {
            check(allowHistory, "unexpected optimizer history with save_iterations disabled");
            check(code == 0, "invalid intermediate optimizer status");
        }
        size_t col;
        foreach (token; line.splitter(','))
        {
            check(col < width, "extra fitted parameter column");
            double value;
            try { value = parseCell(token.strip, locale); }
            catch (CsvException e)
            {
                throw new CsvException(path ~ ": invalid number at fitted row " ~ (row + 1).to!string ~
                                       ", column " ~ (col + 1).to!string);
            }
            if (col == statusIndex) code = value;
            ++col;
        }
        check(col == width, "missing fitted parameter column");
        ++row;
        if (row <= skipped) continue;
        if (finalOnly)
        {
            finalRow.length = line.length;
            finalRow[] = line[];
        }
        else
        {
            check(expectedSamples.isNull || written < expectedSamples.get, "extra fitted draw");
            output.writeln(line);
            ++written;
        }
    }
    if (finalOnly && row)
    {
        check(terminalOptimizationCode(code), "optimizer output ends at an incomplete or failed iteration");
        static if (forMode) mode.converged = code != 40;
        output.writeln(finalRow);
        written = 1;
    }
    check(written > 0 && (expectedSamples.isNull || written == expectedSamples.get),
          "unexpected number of fitted draws");
    output.close();
    static if (forMode) return mode;
    else return written;
}

package(cmdstan) bool optimizerAllowsHistory(const string[string] settings, string path)
{
    return "save_iterations" !in settings || flagSetting(settings, "save_iterations", path);
}

package(cmdstan) bool terminalOptimizationCode(double code)
{
    import std.algorithm : canFind;
    return [10.0, 20, 21, 30, 31, 40].canFind(code);
}

unittest
{
    import cmdstan.internal.workspace : newDirectory, removeArtifactDirectory;
    import std.exception : assertThrown;
    import std.file : readText, write;
    import std.path : buildPath;
    auto dir = newDirectory(null, "fitted-rows-");
    scope (exit) removeArtifactDirectory(dir);
    auto source = buildPath(dir, "source.csv"), staged = buildPath(dir, "staged.csv");
    enum header = "a,b\n";
    enum retained = "-0,1.0000000000000002\n1,2\n";
    enum sample = "# method = sample\n# thin = 2 (Default)\n# save_warmup = 1\n" ~
                  "# num_warmup = 3\n# num_samples = 3\n";
    foreach (prefix; [sample ~ header ~ "8,8\n7,7\n# sampler note\n",
                      sample ~ "# algorithm = fixed_param\n" ~ header, header])
    {
        write(source, prefix ~ retained);
        assert(stageFittedCsv(source, staged) == 2);
        assert(readText(staged) == header ~ retained);
    }
    enum marker = "# Adaptation terminated\n";
    enum warmup = "8,8\n7,7\n";
    write(source, sample ~ header ~ warmup ~ marker ~ retained);
    assert(readSampleCsv(source).column("b") == [1.0000000000000002, 2]);
    assert(stageFittedCsv(source, staged) == 2 && readText(staged) == header ~ retained);
    foreach (laterMarker; ["", marker])
    {
        write(source, marker ~ sample ~ header ~ warmup ~ laterMarker ~ retained);
        assertThrown!CsvException(readSampleCsv(source));
        assertThrown!CsvException(stageFittedCsv(source, staged));
    }
    // Total row counts still match when the marker moves across a draw.
    foreach (rows; ["8,8\n" ~ marker ~ "7,7\n" ~ retained,
                    warmup ~ "-0,1.0000000000000002\n" ~ marker ~ "1,2\n",
                    warmup ~ marker ~ marker ~ retained])
    {
        write(source, sample ~ header ~ rows);
        assertThrown!CsvException(readSampleCsv(source));
        assertThrown!CsvException(stageFittedCsv(source, staged));
    }
    write(source, "# method = sample\n# thin = 2\n# save_warmup = 0\n" ~
                  "# num_warmup = 3\n# num_samples = 3\n" ~ header ~ marker ~ retained);
    assert(readSampleCsv(source).warmupCount == 0);
    assert(stageFittedCsv(source, staged) == 2 && readText(staged) == header ~ retained);
    enum optimizer = "# method = optimize\n";
    enum columns = "lp__,converged__,theta\n";
    write(source, optimizer ~ columns ~ "-9,0,1\n-2,31,2\n");
    assert(stageFittedCsv(source, staged) == 1);
    assert(readText(staged) == columns ~ "-2,31,2\n");
    // Hand-authored history: keep the final decimal text exactly, including the signed zero.
    enum modeConfig = optimizer ~ "# jacobian = 1 (Default)\n# save_iterations = 1\n";
    enum finalMode = "-0,31,1.0000000000000002\n";
    write(source, modeConfig ~ columns ~ "-9,0,1\n" ~ finalMode);
    auto mode = stageOptimizerMode(source, staged);
    assert(mode.jacobian && mode.converged);
    assert(readText(staged) == optimizer ~ columns ~ finalMode);
    write(source, optimizer ~ "# jacobian = 0\n" ~ columns ~ "-3,40,2\n");
    mode = stageOptimizerMode(source, staged);
    assert(!mode.jacobian && !mode.converged);
    foreach (broken; [optimizer ~ columns ~ finalMode, sample ~ header ~ retained,
                      modeConfig ~ columns ~ "-9,0,invalid\n" ~ finalMode])
    {
        write(source, broken);
        assertThrown!CsvException(stageOptimizerMode(source, staged));
    }
    enum advi = "# method = variational\n# algorithm = meanfield\n# output_samples = 2\n";
    enum adviHeader = "lp__,log_p__,log_g__,theta\n";
    enum location = "0,0,0,42\n";
    enum draws = "0,-1,-2,1.0000000000000002\n0,-3,-4,-0\n";
    write(source, advi ~ adviHeader ~ "# Stepsize adaptation complete.\n" ~ location ~ draws);
    assert(stageFittedCsv(source, staged) == 2);
    assert(readText(staged) == adviHeader ~ draws);
    foreach (broken; [advi ~ adviHeader ~ draws, advi ~ adviHeader ~ location ~ draws ~ location,
                      advi ~ adviHeader ~ "0,0,0,invalid\n" ~ draws,
                      advi ~ "lp__,g__,log_g__,theta\n" ~ location ~ draws,
                      "# method = variational\n# algorithm = unknown\n# output_samples = 2\n" ~
                          adviHeader ~ location ~ draws,
                      "# method = variational\n# algorithm = fullrank\n# output_samples = 0\n" ~
                          adviHeader ~ location])
    {
        write(source, broken);
        assertThrown!CsvException(stageFittedCsv(source, staged));
        assertThrown!CsvException(readMethodCsv(source, "variational"));
    }
    foreach (broken; [sample ~ header ~ retained, sample ~ header ~ retained ~ retained ~ "1,2\n",
                      optimizer ~ columns ~ "0,0,1\n", optimizer ~ columns ~ "0,31,1\n-2,31,2\n",
                      optimizer ~ "# save_iterations = 0\n" ~ columns ~ "0,0,1\n-2,31,2\n",
                      optimizer ~ "theta\n1\n", "# num_warmup = 1\n" ~ header ~ retained,
                      "# method = sample\n" ~ header, "a,a\n1,2\n",
                      header ~ "1\n", header ~ "1,2,3\n", header ~ "invalid,0\n",
                      header, "# method = variational\n" ~ header ~ retained])
    {
        write(source, broken);
        assertThrown!CsvException(stageFittedCsv(source, staged));
    }
}

/// Numeric stansummary output in upstream row and column order.
struct SummaryTable
{
    private string[] rows, columns;
    private size_t[string] rowIndex, columnIndex;
    private double[] values;

    /// Returns: Parameter elements and sampler fields in output order.
    @property const(string)[] rowNames() const { return rows; }
    /// Returns: Statistic labels, including percentile labels, in output order.
    @property const(string)[] columnNames() const { return columns; }

    /++ Params:
            name = Exact stansummary row name, such as theta or A[1,2].
            statistic = Case-sensitive column label, such as Mean or R_hat.
        Returns: The reported value, including any upstream NaN or infinity.
        Throws: CsvException if either label is absent.
    +/
    double opIndex(string name, string statistic) const
    {
        auto r = name in rowIndex;
        auto c = statistic in columnIndex;
        enforce!CsvException(r, "Unknown summary row: " ~ name);
        enforce!CsvException(c, "Unknown summary statistic: " ~ statistic);
        return values[*r * columns.length + *c];
    }
}

/++ Params:
        path = Path to the CSV written by CmdStan's stansummary tool.
    Returns: An in-memory table independent of the file. Comment lines are skipped.
    Throws: CsvException for malformed tables, or an I/O exception on read failure.
+/
SummaryTable readSummaryCsv(string path)
{
    import std.csv : csvReader;
    import std.array : array;

    SummaryTable result;
    auto locale = numericLocale();
    enforce!CsvException(locale !is null, "Cannot create numeric locale");
    scope (exit) freeLocale(locale);
    size_t number;
    foreach (line; File(path).byLineCopy())
    {
        ++number;
        auto record = line.strip;
        enforce!CsvException(record.indexOf('\r') < 0,
            path ~ "(" ~ number.to!string ~ "): unexpected carriage return");
        if (!record.length || record[0] == '#') continue;
        try
        {
            auto fields = csvReader!string(record).front.array;
            if (!result.columns.length)
            {
                enforce(fields.length > 1 && fields[0] == "name", "expected summary header");
                result.columns = fields[1 .. $];
                foreach (i, label; result.columns)
                {
                    enforce(label.length && label !in result.columnIndex, "empty or duplicate statistic");
                    result.columnIndex[label] = i;
                }
                continue;
            }
            enforce(fields.length == result.columns.length + 1, "unexpected number of fields");
            auto name = fields[0];
            enforce(name.length && name !in result.rowIndex, "empty or duplicate row name");
            result.rowIndex[name] = result.rows.length;
            result.rows ~= name;
            foreach (field; fields[1 .. $]) result.values ~= parseCell(field.strip, locale);
        }
        catch (Exception e)
        {
            throw new CsvException(path ~ "(" ~ number.to!string ~ "): " ~ e.msg);
        }
    }
    enforce!CsvException(result.rows.length, path ~ ": empty summary table");
    return result;
}

unittest
{
    import cmdstan.internal.workspace : newDirectory, removeArtifactDirectory;
    import std.exception : assertThrown;
    import std.file : write;
    import std.math : isNaN;
    import std.path : buildPath;
    auto root = newDirectory(null, "summary-test-");
    scope (exit) removeArtifactDirectory(root);
    auto path = buildPath(root, "summary.csv");
    // Hand-authored to exercise quoted matrix indices and non-finite statistics.
    write(path, "name,Mean,5%,R_hat\r\n\"A[1,2]\",1.25,-inf,nan\r\n# timing, data\r\n");
    auto t = readSummaryCsv(path);
    assert(t.rowNames == ["A[1,2]"] && t.columnNames == ["Mean", "5%", "R_hat"]);
    assert(t["A[1,2]", "Mean"] == 1.25 && t["A[1,2]", "5%"] == -double.infinity);
    assert(t["A[1,2]", "R_hat"].isNaN);
    assertThrown!CsvException(t["x", "Mean"]);
    assertThrown!CsvException(t["A[1,2]", "missing"]);
    foreach (bad; ["", "name,Mean\n", "bad,Mean\nx,1", "name,M,M\nx,1,2",
                   "name,M\nx,1\nx,2", "name,M\nx", "name,M\nx,1,2", "name,M\nx,3x",
                   "name,Mean\ntheta,1\rbeta,2\n", "name,Mean\ntheta,1\n# comment\rbeta,2\n"])
    {
        write(path, bad);
        assertThrown!CsvException(readSummaryCsv(path));
    }
}

unittest
{
    auto table = readSummaryCsv("tests/fixtures/bernoulli-summary-2.40.0.csv");
    assert(table["theta", "R_hat"] == 0.99533925665013223);
    assert(table["theta", "ESS_bulk"] == 14.683073348973082);
    assert(table["theta", "ESS_tail"] == 8);
}
