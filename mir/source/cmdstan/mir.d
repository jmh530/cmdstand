/++ Optional Mir ndslice adapters, available through the `cmdstand:mir` DUB subpackage.

    Use `asStanArray` on an input slice and keep its elements valid until JSON
    serialization completes. The writer visits logical indices, including for transposed
    and strided views. Use `asSlice` on a posterior variable to select a read-only
    view of its draw buffer. A full fit variable starts with chain and saved
    iteration. A pooled draw sequence starts with the combined iteration axis.
+/
module cmdstan.mir;

public import cmdstan.json : asStanArray;
import cmdstan.csv : CsvException, DrawView;
import cmdstan.posterior : FitVariable, DrawRange, DrawValue;
import mir.ndslice.slice : Slice, Universal;
import std.exception : enforce;
import std.meta : allSatisfy, Filter;
import std.traits : isIntegral;

unittest
{
    import cmdstan.json : StanDataException, writeStanJson;
    import mir.ndslice.dynamic : strided, transposed;
    import mir.ndslice.slice : sliced;
    import std.array : appender;
    import std.exception : assertThrown;

    string encode(S)(S slice)
    {
        auto sink = appender!string;
        writeStanJson(sink, ["x": slice.asStanArray]);
        return sink.data;
    }
    const data = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11];
    assert(encode(data.sliced) == `{"x":[0,1,2,3,4,5,6,7,8,9,10,11]}`);
    auto matrix = data.sliced(3, 4);
    assert(encode(matrix.strided!1(2).transposed) == `{"x":[[0,4,8],[2,6,10]]}`);
    assert(encode(data.sliced(2, 2, 3)) ==
        `{"x":[[[0,1,2],[3,4,5]],[[6,7,8],[9,10,11]]]}`);
    assert(encode(matrix[0 .. 2, 0 .. 0]) == `{"x":[[],[]]}`);
    assert(encode(matrix[0 .. 0, 0 .. 3]) == `{"x":[]}`);

    import std.complex : complex;
    const z = [complex(1., -1.), complex(2., -2.), complex(3., -3.),
               complex(4., -4.), complex(5., -5.), complex(6., -6.)];
    assert(encode(z.sliced(2, 3).transposed) ==
        `{"x":[[[1,-1],[4,-4]],[[2,-2],[5,-5]],[[3,-3],[6,-6]]]}`);

    auto first = matrix[0 .. 0, 0 .. 2].asStanArray;
    auto second = matrix[0 .. 0, 0 .. 3].asStanArray;
    auto sink = appender!string;
    assertThrown!StanDataException(writeStanJson(sink, ["x": [first, second]]));
    auto xs = [0.0, double.infinity, -double.infinity, double.nan];
    auto view = xs.sliced(2, 2).asStanArray;
    xs[0] = 1;
    sink = appender!string;
    writeStanJson(sink, ["x": [view, view]]);
    assert(sink.data == `{"x":[[[1,"Inf"],["-Inf","NaN"]],[[1,"Inf"],["-Inf","NaN"]]]}`);
}

version (unittest)
{
    private string fixturePath(string relativePath)
    {
        import std.path : buildNormalizedPath, dirName;
        // Resolve from mir/source/cmdstan even when DUB runs in the subpackage.
        return buildNormalizedPath(dirName(__FILE_FULL_PATH__), "..", "..", "..", relativePath);
    }
}

/++ Params:
        view = Sampling or warmup view from one chain.
    Returns: A read-only handle for selecting Mir slices from the draw buffer.
        Supply one selector per axis, starting with saved iteration. Each range
        retains an axis in the result and each integer selects one position.
    Examples:
    ---
    import cmdstan.csv : readSampleCsv;
    import cmdstan.mir : asSlice;

    auto draws = readSampleCsv("tests/fixtures/matrix.csv").variable("m").asSlice;
    auto trace = draws[0 .. $, 1, 2];
    assert(trace[0] == 23 && trace[1] == 123);
    ---
+/
IndexedDraws asSlice(DrawView view) @safe
{
    return IndexedDraws(view.shape, view.strides, view.storage);
}

unittest
{
    import cmdstan.csv : readSampleCsv;
    auto draws = readSampleCsv(fixturePath("tests/fixtures/matrix.csv")).variable("m").asSlice;
    auto values = draws[0 .. $, 1, 2];
    assert(values[0] == 23 && values[1] == 123);
    auto a = readSampleCsv(fixturePath("mir/tests/groups.csv")).variable("A").asSlice;
    auto trace = a[0 .. $, 0, 1, 2];
    auto matrices = a[0 .. $, 0, 0 .. $, 0 .. $];
    assert(matrices.shape == [2, 2, 3]);
    assert(matrices[1][1, 2] == trace[1]);
}

/++ Params:
        rank = Number of Stan axes, or -1 for runtime rank.
        view = Packed fit variable with axes chain, iteration and Stan coordinates.
    Returns: A borrowed read-only Mir slice for checked ranks, or a selector
        handle for runtime rank. Ranges retain axes and integers select positions.
    Throws: CsvException for an invalid shape or backing span.
+/
auto asSlice(int rank)(FitVariable!rank view) @safe
{
    auto indexed = IndexedDraws(view.shape, view.strides, view.storage);
    static if (rank < 0) return indexed;
    else return indexed.all!(rank + 2);
}

///
unittest
{
    import cmdstan.sampling : readSampleFit;
    import cmdstan.posterior : variable;
    auto m = readSampleFit(fixturePath("tests/fixtures/matrix.csv")).variable!2("m");
    auto all = m.asSlice;
    assert(all.shape == [1, 2, 2, 3]);
    assert(all[0, 1, 1, 2] == m.at(0, 1)[1, 2]);
    auto matrices = m.draws.asSlice;
    assert(matrices.shape == [2, 2, 3]);
    foreach (i; 0 .. matrices.length)
        assert(&matrices[i][1, 2] == &m.element(1, 2).draws[i]);
}

unittest
{
    import cmdstan.internal.workspace : newDirectory, removeArtifactDirectory;
    import cmdstan.posterior : variable, DrawPhase;
    import cmdstan.sampling : readSampleFit;
    import std.file : readText, write;
    import std.path : buildPath;
    import std.string : replace;

    auto dir = newDirectory(null, "mir-packed-");
    scope (exit) removeArtifactDirectory(dir);
    auto a = buildPath(dir, "a.csv");
    auto b = buildPath(dir, "b.csv");
    auto fixture = "# model = matrix_model\n" ~ readText(fixturePath("tests/fixtures/matrix.csv"));
    write(a, fixture);
    write(b, fixture.replace("id = 7", "id = 3").replace("123", "456").replace("-23", "-56"));
    auto fit = readSampleFit(a, b);
    auto m = fit.variable!2("m");
    auto matrices = m.draws.asSlice;
    assert(matrices.shape == [4, 2, 3]);
    assert(matrices[1, 1, 2] == 123 && matrices[3, 1, 2] == 456);
    static assert(!__traits(compiles, matrices[3, 1, 2] = 0));
    auto cursor = m.byChain[1];
    auto head = m.byChain[0];
    head.popBack();
    assert(head.storage is m.storage[0 .. 21]); // Last coefficient starts at 5 * 4.
    assert(&head.asSlice[0, 1, 2] == &head.storage[$ - 1]);
    assert(&head.front.asSlice[1, 2] == &head.storage[$ - 1]);
    head.popFront();
    assert(head.asSlice.shape == [0, 2, 3]);
    cursor.popFront();
    assert(cursor.asSlice.shape == [1, 2, 3]);
    assert(&cursor.asSlice[0, 1, 2] == &fit.chain(1).column("m.2.3")[1]);
    auto last = fit.variable("m").asSlice[1, 1, 0 .. $, 0 .. $];
    assert(&last[1, 2] == &matrices[3, 1, 2]);
    auto warm = fit.variable!2("m", DrawPhase.warmup).draws.asSlice;
    assert(warm.shape == [2, 2, 3] && warm[1, 1, 2] == -56);
}

/++ Params:
        rank = Number of Stan axes, or -1 for runtime rank.
        view = Remaining pooled or chain-local sequence of draws.
    Returns: Shared Mir slice with leading iteration axis for a checked rank,
        or a runtime-rank selector handle.
    Throws: CsvException for an invalid shape or backing span.
+/
auto asSlice(int rank)(DrawRange!rank view) @safe
{
    auto indexed = IndexedDraws(view.shape, view.strides, view.storage);
    static if (rank < 0) return indexed;
    else return indexed.all!(rank + 1);
}

/++ Params:
        rank = Number of Stan axes, or -1 for runtime rank.
        view = Structured value at one saved draw.
    Returns: A read-only Mir slice for a checked positive rank, or a runtime-rank
        selector handle. Elements retain their original physical strides.
    Throws: CsvException for an invalid shape or backing span.
+/
auto asSlice(int rank)(DrawValue!rank view) @safe
    if (rank != 0)
{
    auto indexed = IndexedDraws(view.shape, view.strides, view.storage);
    static if (rank < 0) return indexed;
    else return indexed.all!rank;
}

private struct Interval { size_t lower, upper; }
private enum isInterval(T) = is(T == Interval);
private enum isSelector(T) = isIntegral!T || isInterval!T;

/// Runtime-rank draw view supporting D multidimensional indexing and slicing.
struct IndexedDraws
{
    private const(size_t)[] extents, steps;
    private const(double)[] data;

    private auto all(size_t rank)() const @safe
    {
        import std.meta : Repeat;
        import std.typecons : Tuple;
        enforce!CsvException(extents.length == rank, "Unexpected Mir slice rank");
        Tuple!(Repeat!(rank, Interval)) ranges;
        static foreach (axis; 0 .. rank) ranges[axis] = Interval(0, extents[axis]);
        return opIndex(ranges.expand);
    }

    /++ Params:
            axis = Zero-based dimension supplied by D for a dollar expression.
        Returns: Length of this axis in the underlying view.
        Throws: CsvException if the axis does not exist.
    +/
    size_t opDollar(size_t axis)() const @safe
    {
        enforce!CsvException(axis < extents.length, "Draw axis out of bounds");
        return extents[axis];
    }

    /++ Params:
            axis = Dimension of the range in a bracket expression.
            lower = Inclusive lower bound.
            upper = Exclusive upper bound.
        Returns: Range selector for opIndex. Equal bounds select an empty range.
    +/
    auto opSlice(size_t axis)(size_t lower, size_t upper) const @safe
    {
        return Interval(lower, upper);
    }

    /++ Params:
            S = Integer and range selector types inferred from the bracket expression.
            selectors = One zero-based index or half-open range per input axis.
        Returns: A double for all-integer indexing. Otherwise, a read-only Mir
            slice with one axis per range, in the original axis order. Slices
            of chain data keep the GC-owned draw storage alive.
        Throws: CsvException for the wrong selector count, invalid indices or
            ranges, or a layout inconsistent with the backing storage.
    +/
    auto opIndex(S...)(S selectors) const @safe
        if (S.length && allSatisfy!(isSelector, S))
    {
        import std.conv : to;
        enforce!CsvException(extents.length == S.length && steps.length == S.length,
            "Expected one selector per axis for draw shape " ~ extents.to!string);
        enum rank = Filter!(isInterval, S).length;
        size_t[rank] lengths;
        ptrdiff_t[rank] strides;
        size_t retained, offset;
        import std.algorithm : canFind;
        bool empty = extents.canFind(0);
        size_t last;
        foreach (axis, extent; extents)
        {
            auto step = steps[axis];
            enforce!CsvException(step <= ptrdiff_t.max, "Unrepresentable draw stride");
            if (!empty)
            {
                enforce!CsvException(last < data.length &&
                    (extent == 1 || step <= (data.length - 1 - last) / (extent - 1)),
                    "Draw shape exceeds backing span");
                last += (extent - 1) * step;
            }
        }
        foreach (axis, selector; selectors)
        {
            auto extent = extents[axis];
            auto step = steps[axis];
            static if (isInterval!(typeof(selector)))
            {
                enforce!CsvException(selector.lower <= selector.upper && selector.upper <= extent,
                                     "Draw range out of bounds");
                lengths[retained] = selector.upper - selector.lower;
                strides[retained++] = cast(ptrdiff_t) step;
                empty = empty || selector.lower == selector.upper;
                if (!empty) offset += selector.lower * step;
            }
            else
            {
                enforce!CsvException(selector >= 0 && selector < extent, "Draw index out of bounds");
                if (!empty) offset += cast(size_t) selector * step;
            }
        }
        static if (rank == 0)
            return data[offset];
        else
        {
            // Empty selections need no offset, including a range starting at $.
            auto tail = data[empty ? 0 : offset .. $];
            alias Result = Slice!(const(double)*, rank, Universal);
            return (() @trusted => Result(lengths, strides, tail.ptr))();
        }
    }
}

unittest
{
    import cmdstan.csv : readSampleCsv;
    import core.memory : GC;
    import std.exception : assertThrown;

    auto chain = readSampleCsv(fixturePath("mir/tests/groups.csv"));
    auto v = chain.variable("A");
    auto a = v.asSlice;
    auto draws = a[0 .. $, 0 .. $, 0 .. $, 0 .. $];
    assert(draws.shape == [2, 1, 2, 3] && draws.strides == [1, 2, 2, 4]);
    auto matrices = a[0 .. $, 0, 0 .. $, 0 .. $];
    size_t t;
    foreach (matrix; matrices)
    {
        foreach (r; 0 .. 2)
            foreach (c; 0 .. 3)
            {
                auto trace = a[0 .. $, 0, r, c];
                assert(&matrix[r, c] == &trace[t]);
                assert(&trace[t] == &v.series(0, r, c)[t]);
                assert(a[t, 0, r, c] == matrix[r, c]);
            }
        ++t;
    }
    assert(t == 2 && matrices[1][1, 0] == 121);
    static assert(!__traits(compiles, matrices[1, 0, 0] = 0));
    auto block = a[1 .. $, 0, 0 .. $, 1 .. 3];
    assert(block.shape == [1, 2, 2] && block[0, 1, 0] == 122);
    assert(a[$ .. $, 0, 1, 2].length == 0);
    auto w = chain.warmupVariable("A").asSlice;
    auto warm = w[0 .. $, 0 .. $, 0 .. $, 0 .. $];
    assert(warm.shape == [0, 1, 2, 3] && warm.strides == [1, 0, 0, 0]);
    auto x = chain.variable("x").asSlice;
    assert(x[$ - 1] == 2 && &x[0 .. $][1] == &chain.column("x")[1]);
    assertThrown!CsvException(a[0, 0]);
    assertThrown!CsvException(a[0, 0, 0, 0, 0 .. $]);
    assertThrown!CsvException(a[0, -1, 0, 0]);
    assertThrown!CsvException(a[0, 0, 0, 2 .. 1]);
    assertThrown!CsvException(a[0, 0, 0, 0 .. 4]);
    assertThrown!CsvException(w[0, 0, 0, 0]);
    assertThrown!CsvException(DrawView.init.asSlice[0]);
    assertThrown!CsvException(DrawView([size_t(2)], [size_t(1)], [0.0]).asSlice[0 .. $]);
    assertThrown!CsvException(DrawView([size_t(2)], [size_t(3)], [0.0, 1.0]).asSlice[0 .. $]);

    auto savedMatrix()
    {
        auto other = readSampleCsv(fixturePath("tests/fixtures/matrix.csv"));
        return other.warmupVariable("m").asSlice[0, 0 .. $, 0 .. $];
    }
    auto matrix = savedMatrix();
    GC.collect();
    assert(matrix[0, 2] == -13 && matrix[1, 0] == -21);
}
