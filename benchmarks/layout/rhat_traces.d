// Standalone benchmark. Compile with the CmdStanD and DStan source paths.
module rhat_traces;

import cmdstan : column, readSampleFit, rhat, essBulk, essTail, essMean, mcseMean, ConvergenceWorkspace;
import dstan.result : Draws;
import std.algorithm : map, max, sort;
import std.array : array, split;
import std.conv : to;
import std.datetime.stopwatch : StopWatch;
import std.exception : enforce;
import std.file : readText;
import std.math : abs, isClose, isNaN;
import std.path : buildPath;
import std.range : iota, repeat, zip;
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

private double[string] readReference(string path, string[] targets)
{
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
    version (CmdStanDBenchmarkDirectEss) enum directOnly = true;
    else enum directOnly = false;
    const mode = args.length == 3 ? args[2] : "";
    const tail = mode == "--tail";
    const mean = mode == "--mean" || mode == "--mcse";
    const ess = tail || mean || mode == "--ess";
    enforce(args.length == 2 || ess, "Supply a fixture root and optionally --ess, --tail, --mean or --mcse");
    if (ess) writefln("%s autocovariance mode: %s", mode[2 .. $],
                     directOnly ? "direct" : "adaptive");
    auto targets = ess ? ["iid", "sticky", "drift", "anti", "ties", "constant", "oneflat"] :
                         ["theta", "scale", "shift", "constant", "binary", "oneflat"];
    if (mean) targets ~= ["middle", "offset"];
    if (tail) targets ~= ["binary", "sparse", "middle"];
    auto lengths = ess ? [5, 6, 9, 128, 129, 2048, 2051, 16384] : [3, 8, 9, 2000];
    if (tail) lengths ~= 3000;
    if (mean) lengths ~= 20;
    foreach (n; lengths)
    {
        auto dir = buildPath(args[1], (ess ? mode[2 .. $] : "n") ~ n.to!string);
        const boundary = mean && n == 20;
        auto paths = iota(1, boundary ? 2 : 5).map!(c => buildPath(dir, c.to!string ~ ".csv")).array;
        auto fit = readSampleFit(paths);
        auto native = nativeFixture(paths);
        ConvergenceWorkspace work;
        double evaluate(Chains)(Chains chains)
        {
            if (mode == "--mean") return essMean(chains, work);
            if (mode == "--mcse") return mcseMean(chains, work);
            if (tail) return essTail(chains, work);
            return ess ? essBulk(chains, work) : rhat(chains, work);
        }
        auto packedStat(string name) { return evaluate(fit.column(name).byChain); }
        auto nativeStat(string name)
        {
            // Carry the name in the range to avoid allocating a closure per column.
            auto traces = zip(iota(native.shape[0]), repeat(name, native.shape[0]))
                .map!(t => native.posteriorColumn(t[0], t[1]));
            return evaluate(traces);
        }
        if (mean && n >= 128)
        {
            import core.memory : GC;
            foreach (i, op; [&packedStat, &nativeStat])
            {
                double check = op("drift");
                const before = GC.allocatedInCurrentThread();
                foreach (trial; 0 .. 10) check += op("drift");
                const bytes = GC.allocatedInCurrentThread() - before;
                writefln("%s %s: %s GC bytes for 10 warmed calls (checksum %.8g)",
                         n, i ? "DStan" : "CmdStanD", bytes, check);
            }
        }
        double maxRelative = 0;
        auto names = boundary ? ["original", "shifted"] : targets;
        foreach (name, expected; readReference(buildPath(dir, "expected.txt"), names))
        {
            foreach (op; [&packedStat, &nativeStat])
            {
                auto result = op(name);
                enum tolerance = 1e-11;
                if (!isNaN(expected) && expected != 0)
                    maxRelative = max(maxRelative, abs(result - expected) / abs(expected));
                enforce(n < (ess ? 6 : 4) || isNaN(expected) ? isNaN(result) : isClose(result, expected, tolerance),
                        name ~ ": expected " ~ expected.to!string ~ ", got " ~ result.to!string);
            }
        }
        if (n < (ess ? 6 : 4)) writefln("Validated short-chain NaN policy for %s draws/chain", n);
        else writefln("Validated both owners against R for %s draws/chain (max relative error %.3g)", n, maxRelative);
        if (ess)
        {
            if (n != 128 && n != 2048 && n != 16384) continue;
            foreach (name; ["iid", "sticky", "drift"])
            {
                long[5] times;
                double result;
                foreach (ref elapsed; times)
                {
                    StopWatch timer;
                    timer.start();
                    result = packedStat(name);
                    elapsed = timer.peek.total!"nsecs";
                }
                times[].sort;
                writefln("%s %s: %.8g, median %.3f ms (%.3f-%.3f)", n, name,
                         result, times[2]/1e6, times[0]/1e6, times[$-1]/1e6);
            }
            continue;
        }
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
