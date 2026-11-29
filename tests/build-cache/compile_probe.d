// Invoked by probe.py against a real installation.
import cmdstan;
import std.conv : to;
import std.datetime.stopwatch : StopWatch;
import std.exception : enforce;
import std.file : exists;
import std.path : buildPath, dirName;
import std.process : Config, execute;
import std.stdio : writeln;

void main(string[] args)
{
    enforce(args.length == 5 || args.length == 6,
            "Expected INSTALLATION SOURCE STAGING_ROOT EXPECTED_VALUE [CACHE_DIR]");
    CompileOptions options;
    options.stagingRoot = args[3];
    if (args.length == 6) options.cacheDir = args[5];
    StopWatch clock;
    clock.start();
    auto model = CmdStan.at(args[1]).compile(args[2], options);
    clock.stop();
    scope (exit) model.close();
    if (options.cacheDir.length)
    {
        checkDraw(model.executable, args[3], args[4].to!double);
        return;
    }
    string target = model.executable;
    version (Windows)
    {
        import std.string : replace;
        target = target.replace("\\", "/");
        enum make = "mingw32-make";
    }
    else enum make = "make";
    foreach (flags; ["", "STANCFLAGS=--warn-pedantic"])
    {
        string[] command = [make, "-q"];
        if (flags.length) command ~= flags;
        auto query = execute(command ~ target, null, Config.none, size_t.max, args[1]);
        auto label = flags.length ? flags : "baseline";
        enforce(query.status == 0 || query.status == 1,
                "make -q (" ~ label ~ ") failed with status " ~ query.status.to!string ~ "\n" ~ query.output);
        writeln("make -q (", label, "): ", query.status, query.status == 0 ? " (current)" : " (would rebuild)");
    }
    auto saved = model.save(buildPath(args[3], "saved-" ~ args[4]));
    version (Windows)
    {
        auto adjacentTbb = exists(buildPath(dirName(model.executable), "tbb.dll"));
        enforce(exists(buildPath(dirName(saved), "tbb.dll")) == adjacentTbb);
        writeln("Adjacent tbb.dll at build and save: ", adjacentTbb);
    }
    model.close();
    enforce(!exists(model.executable), "Expected original build to be removed");
    checkDraw(saved, args[3], args[4].to!double);
    writeln("Value ", args[4], " from saved executable; fresh compile: ",
            clock.peek.total!"msecs", " ms");
}

private void checkDraw(string executable, string directory, double expected)
{
    auto csv = buildPath(directory, "draw.csv");
    auto result = execute([executable, "sample", "algorithm=fixed_param",
        "num_samples=1", "num_warmup=0", "output", "file=" ~ csv], null,
        Config.none, size_t.max, directory);
    enforce(result.status == 0, result.output);
    enforce(readSampleCsv(csv).column("value") == [expected],
            "Compiled model returned the wrong nested-include value");
}
