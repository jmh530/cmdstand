// Standalone benchmark. Compile with the CmdStanD and DStan source paths.
module rhat_traces;

import cmdstan : column, readSampleFit, rhat, RhatWorkspace;
import dstan.result : Draws;
import std.algorithm : map, sort;
import std.array : array, split;
import std.conv : to;
import std.datetime.stopwatch : StopWatch;
import std.exception : enforce;
import std.file : readText;
import std.math : isClose, isNaN;

import std.path : buildPath;
import std.range : iota;
import std.stdio : writefln;
import std.string : splitLines, startsWith;

// Independently load the generated fixture in native row order, including warmup.
private Draws nativeFixture(string[] paths)
{
    immutable(string)[] names;
    double[] buffer;
    foreach (path; paths)
    {
        bool header = true;
        foreach (line; path.readText.splitLines)
        {
            if (line.startsWith("#")) continue;
            if (header)
            {
                names = line.split(",").idup;
                header = false;
                continue;
            }
            foreach (field; line.split(",")) buffer ~= field.to!double;
        }
    }
    auto rows = buffer.length / names.length / paths.length;
    return Draws(buffer, names, [paths.length, rows, names.length], 1);
}

private double[string] readReference(string path)
{
    enum targets = ["theta", "scale", "shift", "constant", "binary", "oneflat"];
    double[string] values;
    foreach (line; path.readText.splitLines)
    {
        import std.algorithm : canFind;
        auto fields = line.split;
        enforce(fields.length == 2, path ~ ": expected a name and value");
        auto name = fields[0];
        enforce(targets.canFind(name), path ~ ": unknown parameter " ~ name);
        enforce(name !in values, path ~ ": duplicate parameter " ~ name);
        values[name] = fields[1].to!double;
    }
    foreach (name; targets)
        enforce(name in values, path ~ ": missing parameter " ~ name);
    return values;
}

void main(string[] args)
{
    enforce(args.length == 2, "Supply the generated fixture root");
    foreach (n; [3, 8, 9, 2000])
    {
        auto dir = buildPath(args[1], "n" ~ n.to!string);
        auto paths = iota(1, 5).map!(c => buildPath(dir, c.to!string ~ ".csv")).array;
        auto fit = readSampleFit(paths);
        auto native = nativeFixture(paths);
        RhatWorkspace work;
        auto packedStat(string name) { return rhat(fit.column(name).byChain, work); }
        auto nativeStat(string name)
        {
            auto traces = iota(native.shape[0]).map!(c => native.posteriorColumn(c, name));
            return rhat(traces, work);
        }
        foreach (name, expected; readReference(buildPath(dir, "expected.txt")))
        {
            foreach (op; [&packedStat, &nativeStat])
            {
                auto result = op(name);
                enforce(n < 4 || isNaN(expected) ? isNaN(result) : isClose(result, expected, 1e-11),
                        name ~ ": expected " ~ expected.to!string ~ ", got " ~ result.to!string);
            }
        }
        if (n < 4) writefln("Validated short-chain NaN policy for %s draws/chain", n);
        else writefln("Validated both owners against R for %s draws/chain", n);
        if (n != 2000) continue;
        // Alternate owners. Each timed call includes selection and gathering.
        long[15][2] times;
        double checksum = 0;
        foreach (trial; 0 .. 15)
            foreach (step; 0 .. 2)
            {
                auto owner = (trial + step) % 2;
                auto op = owner ? &nativeStat : &packedStat;
                StopWatch timer;
                timer.start();
                foreach (name; ["theta", "shift", "scale"]) checksum += op(name);
                times[owner][trial] = timer.peek.total!"nsecs" / 3;
            }
        foreach (owner, ref samples; times)
        {
            samples[].sort;
            writefln("%s us/call: median %.1f, range %.1f-%.1f",
                     owner ? "DStan" : "CmdStanD", samples[7]/1e3, samples[0]/1e3, samples[$-1]/1e3);
        }
        writefln("Checksum %.10f", checksum);
    }
}
