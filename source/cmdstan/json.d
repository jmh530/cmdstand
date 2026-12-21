/// Serialize named data for CmdStan.
module cmdstan.json;

import std.algorithm : among;
import std.complex : Complex;
import std.exception : basicExceptionCtors, enforce;
import std.format : formattedWrite;
import std.json : JSONType, JSONValue;
import std.math : isInfinity, isNaN;
import std.range.primitives : put;
import std.stdio : File;
import std.traits;
import std.typecons : Tuple;

/// Data that cannot be represented as a named Stan JSON input.
class StanDataException : Exception
{
    /// Inherit the standard exception constructors.
    mixin basicExceptionCtors;
}

/// An existing, caller-owned Stan JSON file.
struct JsonFile { string path; }

/// A multidimensional numeric field read by logical index during serialization.
/// Construct it with `asStanArray`.
struct StanArray(T)
{
    private T source;
    private alias Shape = Unqual!(typeof(source.shape));
    static assert(is(Shape == size_t[N], size_t N) && Shape.length > 0,
        "Expected a positive-rank size_t[N] shape");
    private alias ReadOnly = const(T);
    private alias Element = typeof(ReadOnly.init[Shape.init]);
    static assert(isIntegral!Element || isFloatingPoint!Element || isBoolean!Element ||
                  isInstanceOf!(Complex, Unqual!Element),
        "Expected numeric elements accessible by a size_t[N] index");
}

/++ Params:
        T = Container exposing `size_t[N] shape` for a positive compile-time rank
            and read-only indexing with a `size_t[N]` coordinate. Its elements
            must be floating-point numbers, integers, booleans or std.complex.Complex values.
        source = Container to use as a field of named Stan data.
    Returns: A `StanArray!T` holding the container by value. For a view this
        copies its descriptor and borrows its storage. Keep the elements valid
        until serialization completes. The writer visits logical coordinates
        with the last index varying fastest and does not pack a temporary array.
+/
StanArray!T asStanArray(T)(T source)
{
    return StanArray!T(source);
}

///
unittest
{
    import std.array : appender;
    struct Matrix
    {
        double[] columns;
        size_t[2] shape;
        double opIndex(size_t[2] ij) const { return columns[ij[1] * shape[0] + ij[0]]; }
    }
    auto matrix = Matrix([1, 4, 2, 5, 3, 6], [2, 3]);
    auto sink = appender!string;
    writeStanJson(sink, ["X": matrix.asStanArray]);
    assert(sink.data == `{"X":[[1,2,3],[4,5,6]]}`);
}

/++ Params:
        Sink = Character output range.
        T = Struct with named fields, string-keyed associative array, or JSONValue object.
        sink = Destination for the JSON characters. If writing or validation fails,
            the sink may already contain an incomplete JSON object.
        data = Named values. Native arrays and `asStanArray` fields must be rectangular.
            A nonempty std.typecons.Tuple field writes an object
            with one-based positional keys, ignoring any D element names.
            Each std.complex.Complex value writes a real and imaginary pair in that order.
    Returns: Writes a single JSON object to sink.
    Throws: StanDataException for unsupported JSON values, ragged arrays,
        complex values inside arrays of tuples (CmdStan 2.39 and 2.40 limitation), or
        a null class or interface used as a numerical view.
+/
void writeStanJson(Sink, T)(ref Sink sink, auto ref const T data)
if (!isSomeString!Sink)
{
    static if (is(T == JSONValue))
        enforce!StanDataException(data.type == JSONType.object, "Stan data requires a named object");
    else
        static assert((is(T == struct) && !isInstanceOf!(StanArray, Unqual!T) &&
                       !isInstanceOf!(Complex, Unqual!T) && !isInstanceOf!(Tuple, Unqual!T)) ||
                      isAssociativeArray!T, "Stan data requires a named object");
    auto shape = ValueShape("$");
    writeValue(sink, data, shape, 0);
}

///
unittest
{
    import std.array : appender;
    struct Data { int N; double[] y; }
    auto sink = appender!string;
    writeStanJson(sink, Data(2, [1.0, -double.infinity]));
    assert(sink.data == `{"N":2,"y":[1,"-Inf"]}`);
}

///
unittest
{
    import std.array : appender;
    import std.complex : complex;
    auto sink = appender!string;
    writeStanJson(sink, ["z": complex(1.5, -2.0)]);
    assert(sink.data == `{"z":[1.5,-2]}`);
}

///
unittest
{
    import std.array : appender;
    import std.typecons : tuple;
    auto sink = appender!string;
    auto row = tuple!("weight", "counts")(1.5, [2, 3]);
    writeStanJson(sink, ["record": row]);
    assert(sink.data == `{"record":{"1":1.5,"2":[2,3]}}`);
    static assert(!__traits(compiles, writeStanJson(sink, row)));
}

///
unittest
{
    import std.array : appender;
    import std.typecons : tuple;
    auto sink = appender!string;
    // Stan declares a one-element tuple with a trailing comma.
    writeStanJson(sink, ["x": tuple(7.25)]);
    assert(sink.data == `{"x":{"1":7.25}}`);
}

unittest
{
    import std.array : appender;
    import std.typecons : tuple;
    auto sink = appender!string;
    Tuple!() emptyTuple;
    static assert(!__traits(compiles, writeStanJson(sink, ["x": emptyTuple])));
    auto row = tuple!("value")(tuple(1));
    writeStanJson(sink, ["rows": [row]]);
    assert(sink.data == `{"rows":[{"1":{"1":1}}]}`);
}

unittest
{
    import std.array : appender;
    import std.exception : collectException;
    import std.typecons : tuple;
    auto sink = appender!string;
    auto a = tuple([1, 2], tuple(true, [3, 4, 5]));
    auto b = tuple([6, 7], tuple(false, [8, 9, 10]));
    writeStanJson(sink, ["rows": [a, b]]);
    assert(sink.data == `{"rows":[{"1":[1,2],"2":{"1":1,"2":[3,4,5]}},` ~
                        `{"1":[6,7],"2":{"1":0,"2":[8,9,10]}}]}`);
    b[1][1] = [8, 9];
    auto error = collectException!StanDataException(writeStanJson(sink, ["rows": [[a], [b]]]));
    assert(error !is null && error.msg == "Ragged array at $.rows.2.2");
}

unittest
{
    import std.array : appender;
    import std.exception : collectException;
    import std.typecons : tuple;

    struct Matrix
    {
        size_t[2] shape;
        int opIndex(size_t[2] ij) const { return cast(int)(10 * ij[0] + ij[1]); }
    }

    auto sink = appender!string;
    auto a = tuple(1, Matrix([2, 3]).asStanArray);
    auto b = tuple(2, Matrix([2, 3]).asStanArray);
    writeStanJson(sink, ["rows": [a, b]]);
    assert(sink.data == `{"rows":[{"1":1,"2":[[0,1,2],[10,11,12]]},` ~
                        `{"1":2,"2":[[0,1,2],[10,11,12]]}]}`);

    // Check the second extent even when the first axis is empty.
    foreach (rows; [size_t(2), size_t(0)])
    {
        a[1] = Matrix([rows, 3]).asStanArray;
        b[1] = Matrix([rows, 2]).asStanArray;
        auto error = collectException!StanDataException(writeStanJson(sink, ["rows": [a, b]]));
        assert(error !is null && error.msg == "Ragged array at $.rows.2");
    }
}

unittest
{
    import std.array : appender;
    import std.complex : complex;
    import std.exception : assertThrown;
    import std.typecons : tuple;
    auto sink = appender!string;
    auto z = complex(1.5, -2.0);
    writeStanJson(sink, ["x": tuple(1, [z])]);
    assert(sink.data == `{"x":{"1":1,"2":[[1.5,-2]]}}`);
    assertThrown!StanDataException(writeStanJson(sink, ["x": [tuple(1, z)]]));
    assertThrown!StanDataException(writeStanJson(sink, ["x": [tuple(1, tuple(2, [z]))]]));
}

unittest
{
    import std.array : appender;
    import std.complex : complex;
    import std.exception : assertThrown;
    auto sink = appender!string;
    const z = complex(float.infinity, float.nan);
    writeStanJson(sink, ["z": [z, complex(-1f, 2f)]]);
    assert(sink.data == `{"z":[["Inf","NaN"],[-1,2]]}`);
    assertThrown!StanDataException(writeStanJson(sink, ["z": [[z], [z, z]]]));
    static assert(!__traits(compiles, writeStanJson(sink, z)));

    struct View
    {
        size_t[2] shape = [2, 3];
        Complex!double opIndex(size_t[2] ij) const
        {
            return complex(double(ij[0]), -double(ij[1] + 1));
        }
    }
    auto output = appender!string;
    writeStanJson(output, ["z": View().asStanArray]);
    assert(output.data == `{"z":[[[0,-1],[0,-2],[0,-3]],[[1,-1],[1,-2],[1,-3]]]}`);
}

unittest
{
    import std.array : appender;
    import std.exception : collectException;
    static class Vector
    {
        size_t[1] shape = [2];
        int opIndex(size_t[1] i) const { return cast(int) i[0] + 1; }
    }
    struct Data { StanArray!Vector X; }
    Vector missing;
    foreach (data; [Data.init, Data(missing.asStanArray)])
    {
        auto sink = appender!string;
        auto error = collectException!StanDataException(writeStanJson(sink, data));
        assert(error !is null && error.msg == "Null numerical view at $.X");
    }
    auto sink = appender!string;
    writeStanJson(sink, Data((new Vector).asStanArray));
    assert(sink.data == `{"X":[1,2]}`);
}

unittest
{
    import std.array : appender;
    import std.exception : assertThrown;
    import std.json : parseJSON;
    auto outp = appender!string;
    auto obj = parseJSON(`{"m":[[1,2,3],[4,5,6]],"y":[]}`);
    writeStanJson(outp, obj);
    assert(parseJSON(outp.data) == obj);
    foreach (bad; [`{"x":[1,[2]]}`, `{"x":[[1],[]]}`, `{"x":null}`, "[]"])
        assertThrown!StanDataException(writeStanJson(outp, parseJSON(bad)));
}

/++ Params:
        T = Named data type accepted by the output-range overload.
        path = Destination file to create or replace after successful serialization.
            POSIX replacement preserves the existing group and read/write/execute bits.
        data = Named data to serialize.
    Returns: Writes the JSON object to the specified file.
    Throws: StanDataException for invalid data or an I/O exception, including
        failure to preserve the destination group.
+/
void writeStanJson(T)(string path, auto ref const T data)
{
    import cmdstan.internal.workspace : fullPath, newDirectory;
    import std.file : exists, rename, rmdirRecurse;
    import std.path : buildPath, dirName;
    auto destination = fullPath(path);
    auto staging = newDirectory(dirName(destination), ".cmdstand-json-");
    scope (exit) rmdirRecurse(staging);
    auto temporary = buildPath(staging, "data.json");
    auto file = File(temporary, "wb");
    {
        auto writer = file.lockingTextWriter();
        writeStanJson(writer, data);
    }
    file.close();
    version (Posix)
    {
        import core.stdc.errno : errno, ENOENT;
        import core.sys.posix.sys.stat : stat, stat_t;
        import core.sys.posix.sys.types : uid_t;
        import core.sys.posix.unistd : chown;
        import std.conv : octal;
        import std.exception : errnoEnforce;
        import std.file : setAttributes;
        import std.string : toStringz;
        stat_t original, staged;
        if (stat(destination.toStringz, &original) == 0)
        {
            auto tmp = temporary.toStringz;
            errnoEnforce(stat(tmp, &staged) == 0, temporary);
            if (staged.st_gid != original.st_gid)
                errnoEnforce(chown(tmp, cast(uid_t) -1, original.st_gid) == 0, destination);
            setAttributes(temporary, original.st_mode & octal!777);
        }
        else errnoEnforce(errno == ENOENT, destination);
    }
    else version (Windows)
    {
        if (exists(destination))
        {
            import core.sys.windows.winbase : ReplaceFileW;
            import std.utf : toUTF16z;
            import std.windows.syserror : wenforce;
            wenforce(ReplaceFileW(destination.toUTF16z, temporary.toUTF16z,
                                  null, 0, null, null), destination);
            return;
        }
    }
    rename(temporary, destination);
}

unittest
{
    import cmdstan.internal.workspace : newDirectory;
    import std.exception : assertThrown;
    import std.file : readText, rmdirRecurse;
    import std.path : buildPath;
    auto directory = newDirectory(null, "stan-json-");
    scope (exit) rmdirRecurse(directory);
    auto path = buildPath(directory, "input.json");
    writeStanJson(path, ["x": [1, 2]]);
    version (Posix)
    {
        import std.conv : octal;
        import core.sys.posix.sys.stat : stat, stat_t;
        import core.sys.posix.sys.types : gid_t, uid_t;
        import core.sys.posix.unistd : chown, getgroups;
        import std.exception : errnoEnforce;
        import std.file : setAttributes;
        import std.string : toStringz;
        auto name = path.toStringz;
        stat_t original;
        errnoEnforce(stat(name, &original) == 0);
        auto expectedGroup = original.st_gid;
        auto count = getgroups(0, null);
        errnoEnforce(count >= 0);
        auto groups = new gid_t[count];
        if (count)
        {
            auto n = getgroups(count, groups.ptr);
            errnoEnforce(n >= 0);
            foreach (group; groups[0 .. n])
                if (group != expectedGroup)
                {
                    errnoEnforce(chown(name, cast(uid_t) -1, group) == 0);
                    expectedGroup = group;
                    break;
                }
        }
        setAttributes(path, octal!640);
    }
    assertThrown!StanDataException(writeStanJson(path, ["x": [[1], [2, 3]]]));
    assert(readText(path) == `{"x":[1,2]}`);
    writeStanJson(path, ["x": [3]]);
    assert(readText(path) == `{"x":[3]}`);
    version (Posix)
    {
        stat_t replacement;
        errnoEnforce(stat(name, &replacement) == 0);
        assert(replacement.st_gid == expectedGroup);
        assert((replacement.st_mode & octal!777) == octal!640);
    }
}

private struct ValueShape
{
    string path;
    size_t[] dimensions;
    // Reuse one independent shape per position across all tuples in an array.
    ValueShape[] slots;
    bool inTupleArray;

    void extent(size_t depth, size_t length)
    {
        if (dimensions.length == depth) dimensions ~= length;
        else enforce!StanDataException(dimensions[depth] == length, "Ragged array at " ~ path);
    }
}

private void writeValue(S, T)(ref S sink, auto ref const T value, ref ValueShape shape, size_t depth)
{
    static if (is(Unqual!T == JSONValue))
    {
        final switch (value.type)
        {
            case JSONType.object:
                writeValue(sink, value.object, shape, depth); break;
            case JSONType.array:
                writeValue(sink, value.array, shape, depth); break;
            case JSONType.integer:
                writeValue(sink, value.integer, shape, depth); break;
            case JSONType.uinteger:
                writeValue(sink, value.uinteger, shape, depth); break;
            case JSONType.float_:
                writeValue(sink, value.floating, shape, depth); break;
            case JSONType.true_: case JSONType.false_:
                writeValue(sink, value.boolean, shape, depth); break;
            case JSONType.string:
                enforce!StanDataException(value.str.among!("Inf", "-Inf", "Infinity", "-Infinity", "NaN"),
                                          "Unsupported string at " ~ shape.path);
                shape.extent(depth, size_t.max);
                put(sink, value.toString()); break;
            case JSONType.null_:
                throw new StanDataException("Null at " ~ shape.path);
        }
    }
    else static if (isInstanceOf!(Tuple, Unqual!T))
    {
        import std.conv : to;
        enum tupleKey(size_t i) = `"` ~ to!string(i + 1) ~ `":`;
        static assert(T.length > 0, "Stan tuples require at least one element");
        if (!shape.slots.length)
        {
            shape.slots = new ValueShape[T.length];
            foreach (i, ref slot; shape.slots)
            {
                slot.path = shape.path ~ "." ~ to!string(i + 1);
                slot.inTupleArray = shape.inTupleArray || depth > 0;
            }
        }
        put(sink, '{');
        static foreach (i; 0 .. T.length)
        {
            static if (i) put(sink, ',');
            put(sink, tupleKey!i);
            writeValue(sink, value[i], shape.slots[i], 0);
        }
        put(sink, '}');
    }
    else static if (isInstanceOf!(Complex, Unqual!T))
    {
        // stan-dev/stan#3437 affects CmdStan 2.39 and 2.40.
        enforce!StanDataException(!shape.inTupleArray,
            "Complex value in tuple array at " ~ shape.path ~ ". Use vector[2] and to_complex in Stan.");
        typeof(value.re)[2] pair = [value.re, value.im];
        writeValue(sink, pair, shape, depth);
    }
    else static if (isIntegral!T || isFloatingPoint!T || isBoolean!T)
    {
        shape.extent(depth, size_t.max); // A scalar leaf at this depth.
        static if (isBoolean!T) put(sink, value ? '1' : '0');
        else static if (isFloatingPoint!T)
        {
            if (isNaN(value)) put(sink, `"NaN"`);
            else if (isInfinity(value)) put(sink, value < 0 ? `"-Inf"` : `"Inf"`);
            else
            {
                enum roundTripDigits = 2 + T.mant_dig * 30103 / 100000;
                formattedWrite!("%.*g")(sink, roundTripDigits, value);
            }
        }
        else formattedWrite!("%d")(sink, value);
    }
    else static if (isArray!T && !isSomeString!T)
    {
        shape.extent(depth, value.length);
        put(sink, '[');
        foreach (i, ref item; value)
        {
            if (i) put(sink, ',');
            writeValue(sink, item, shape, depth + 1);
        }
        put(sink, ']');
    }
    else static if (isInstanceOf!(StanArray, Unqual!T))
    {
        static if (is(typeof(value.source) == class) || is(typeof(value.source) == interface))
            enforce!StanDataException(value.source !is null, "Null numerical view at " ~ shape.path);
        auto lengths = value.source.shape;
        size_t[lengths.length] index;
        foreach (axis, length; lengths)
            shape.extent(depth + axis, length);
        static if (!isInstanceOf!(Complex, Unqual!(typeof(value.source[index]))))
            shape.extent(depth + lengths.length, size_t.max);
        void writeAxis(size_t axis)()
        {
            put(sink, '[');
            foreach (i; 0 .. lengths[axis])
            {
                if (i) put(sink, ',');
                index[axis] = i;
                static if (axis + 1 == lengths.length)
                    writeValue(sink, value.source[index], shape, depth + lengths.length);
                else writeAxis!(axis + 1)();
            }
            put(sink, ']');
        }
        writeAxis!0();
    }
    else static if (is(T == struct) || isAssociativeArray!T)
    {
        enforce!StanDataException(depth == 0 && !shape.inTupleArray,
                                   "Unsupported object in array at " ~ shape.path);
        put(sink, '{');
        bool first = true;
        void field(U)(string key, auto ref const U item)
        {
            if (!first) put(sink, ',');
            first = false;
            put(sink, JSONValue(key).toString());
            put(sink, ':');
            auto fieldShape = ValueShape(shape.path ~ "." ~ key);
            writeValue(sink, item, fieldShape, 0);
        }
        static if (isAssociativeArray!T)
        {
            static assert(is(Unqual!(KeyType!T) == string), "Expected string keys");
            foreach (key, ref item; value) field(key, item);
        }
        else static foreach (name; FieldNameTuple!T)
            field(name, __traits(getMember, value, name));
        put(sink, '}');
    }
    else static assert(false, "Unsupported Stan data type: " ~ T.stringof);
}
