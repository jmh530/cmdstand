module cmdstan.integration;

import cmdstan;
import cmdstan.internal.eligibility : rebuildReason;
import std.algorithm : canFind;
import std.conv : to;
import std.exception : enforce;
import std.file;
import std.path;
import std.json : JSONType, JSONValue, parseJSON;
import std.process : Config, environment, execute;
import std.stdio;
import std.uuid : randomUUID;

private JSONValue buildRecord(CompiledModel model)
{
    return parseJSON(readText(buildPath(dirName(model.executable), "build-record.json")));
}

private void checkSourceRecords(CmdStan stan, string root)
{
    import std.datetime : SysTime;
    import std.digest : toHexString;
    import std.digest.sha : sha256Of;
    auto source = buildPath(root, "record.stan");
    auto middle = buildPath(root, "middle.stan");
    auto first = buildPath(root, "record library A");
    auto second = buildPath(root, "record library B");
    mkdir(first);
    mkdir(second);
    std.file.write(source, "functions {\n#include middle.stan\n}\ngenerated quantities { real value = f(); }");
    std.file.write(middle, "#include leaf.stan\n");
    version (Posix)
    {
        auto aliasDir = buildPath(root, "alias");
        mkdir(aliasDir);
        symlink(first, buildPath(aliasDir, "link"));
        std.file.write(buildPath(aliasDir, "record.stan"), "generated quantities { real wrong = -1; }");
        // The physical parent of the link target is root, which contains the real model.
        source = buildPath(aliasDir, "link", "..", "record.stan");
    }
    auto leaf = buildPath(first, "leaf.stan");
    std.file.write(leaf, "real f() { return 1; }\n");
    auto modified = SysTime.fromUnixTime(1_600_000_000);
    setTimes(leaf, modified, modified);
    std.file.write(buildPath(second, "leaf.stan"), "real f() { return 3; }\n");
    CompileOptions options;
    options.cacheDir = buildPath(root, "include cache");
    options.includePaths = [first, second];
    auto info = stan.modelInfo(source, options.includePaths);
    assert(info["included_files"].array.length == 2);
    assert(info["generated quantities"]["value"]["type"].str == "real");
    JSONValue compileRecord(double expected, bool fresh = true)
    {
        auto model = stan.compile(source, options);
        scope (exit) model.close();
        auto record = buildRecord(model);
        auto staged = buildPath(dirName(model.executable), "record.stan");
        if (fresh) assert(record["sourceSha256"].str == read(staged).sha256Of.toHexString);
        auto csv = buildPath(root, "include draw.csv");
        auto run = execute([model.executable, "sample", "algorithm=fixed_param",
            "num_warmup=0", "num_samples=1", "output", "file=" ~ csv], null, Config.none, size_t.max, root);
        enforce(run.status == 0, run.output);
        assert(readSampleCsv(csv).column("value") == [expected]);
        assert(record["sourceStem"].str == "record" && record["cmdstanVersion"].str == stan.versionString);
        assert(record["installation"].str == stan.path && record["makeSettings"]["MAKE_VERSION"].str.length);
        return record;
    }
    auto original = compileRecord(1);
    options.forceRebuild = true;
    assert(original == compileRecord(1), "Record depends on the temporary build directory");
    options.forceRebuild = false;
    assert(original == compileRecord(1, false));
    auto recordFile = buildPath(root, "previous-build.json");
    std.file.write(recordFile, original.toString);
    options.stagingRoot = buildPath(tempDir(), "cmdstand-checks-" ~ randomUUID.toString);
    mkdir(options.stagingRoot);
    scope (exit) rmdir(options.stagingRoot); // Each lookup and build releases its own workspace.
    auto reason = rebuildReason(stan, source, options, recordFile);
    assert(!reason.length, reason);
    {
        auto hadPath = "CPATH" in environment;
        auto previous = environment.get("CPATH", "");
        scope (exit)
        {
            if (hadPath) environment["CPATH"] = previous;
            else environment.remove("CPATH");
        }
        environment["CPATH"] = buildPath(root, "other headers");
        assert(rebuildReason(stan, source, options, recordFile) == "Build configuration changed");
    }
    std.file.write(leaf, "real f() { return 2; }\n");
    setTimes(leaf, modified, modified);
    assert(timeLastModified(leaf) == modified);
    assert(rebuildReason(stan, source, options, recordFile).canFind("sourceSha256"));
    auto edited = compileRecord(2);
    assert(original["sourceSha256"] != edited["sourceSha256"]);
    options.includePaths = [second, first];
    std.file.write(recordFile, edited.toString);
    assert(rebuildReason(stan, source, options, recordFile).length);
    auto reversed = compileRecord(3);
    assert(edited["sourceSha256"] != reversed["sourceSha256"]);
    assert(reversed["includePaths"] == JSONValue([dirName(source), second, first]));

    std.file.write(recordFile, "{");
    assert(rebuildReason(stan, source, options, recordFile).length);
    std.file.write(recordFile, `{"formatVersion":1}`);
    assert(rebuildReason(stan, source, options, recordFile) == "Unsupported build record");
    reversed["makeSettings"]["STANCFLAGS"] = JSONValue.init;
    std.file.write(recordFile, reversed.toString);
    assert(rebuildReason(stan, source, options, recordFile) == "Incomplete recorded Make settings");
    remove(recordFile);
    assert(rebuildReason(stan, source, options, recordFile).length);
}

private void checkTargetDependentFlags(CmdStan stan, string root)
{
    import std.string : replace;
    auto source = buildPath(root, "flag_test.stan");
    std.file.write(source, "generated quantities { real value = 1; }");
    // MAKEFILES takes a whitespace-separated list. Use the same Make-compatible
    // temporary parent as the compiler's staging directories.
    auto config = buildPath(tempDir(), "cmdstand-flags-" ~ randomUUID.toString ~ ".mk");
    std.file.write(config, "CXXFLAGS_PROGRAM += $(if $@,-DCMDSTAND_HAS_TARGET,$(error target required))\n" ~
                           "override STANCFLAGS += --name=record_override\n");
    scope (exit) remove(config);
    auto hadMakefiles = "MAKEFILES" in environment;
    auto previous = environment.get("MAKEFILES", "");
    scope (exit)
    {
        if (hadMakefiles) environment["MAKEFILES"] = previous;
        else environment.remove("MAKEFILES");
    }
    environment["MAKEFILES"] = previous ~ " " ~ config.replace("\\", "/");
    auto model = stan.compile(source);
    scope (exit) model.close();
    auto record = buildRecord(model);
    assert(record["makeSettings"]["CXXFLAGS_PROGRAM"].type == JSONType.null_);
    assert(record["makeSettings"]["STANCFLAGS"].str.canFind("--name=record_override"));
    assert(record["sourceStem"].str == "flag_test");
    auto reason = rebuildReason(stan, source, CompileOptions.init,
                                buildPath(dirName(model.executable), "build-record.json"));
    assert(reason.canFind("MAKEFILES"), reason);
    assert(readText(model.buildLogPath).canFind("-DCMDSTAND_HAS_TARGET"));
}

private void checkPedanticWarnings(CmdStan stan, string directory)
{
    auto source = buildPath(directory, "pedantic.stan");
    enum prior = "y ~ normal(0, 1000);\n";
    std.file.write(buildPath(directory, "prior.stan"), prior);
    // Give these fixture builds known effective flags, independent of make/local.
    auto hadMakeFlags = "MAKEFLAGS" in environment;
    auto previous = environment.get("MAKEFLAGS", "");
    scope (exit)
    {
        if (hadMakeFlags) environment["MAKEFLAGS"] = previous;
        else environment.remove("MAKEFLAGS");
    }
    foreach (inherited; [false, true])
    foreach (body; [prior, "#include prior.stan\n"])
    {
        environment["MAKEFLAGS"] = inherited ? "STANCFLAGS=--warn-pedantic" : "STANCFLAGS=";
        std.file.write(source, "parameters { real y; }\nmodel {\n" ~ body ~ "}\n");
        foreach (enabled; [false, true])
        {
            CompileOptions options;
            options.warnPedantic = enabled;
            auto model = stan.compile(source, options);
            scope (exit) model.close();
            auto record = buildRecord(model);
            assert(record["warnPedantic"].boolean == enabled);
            assert(record["makeSettings"]["STANCFLAGS"].str.canFind("--warn-pedantic") == (enabled || inherited));
            auto log = readText(model.buildLogPath);
            assert(log.canFind("Argument 1000 suggests") == (inherited || enabled), log);
            assert(!log.canFind("Duplicated flag '--warn-pedantic'"), log);
            model.close();
            assert(!exists(model.buildLogPath));
        }
    }
}

private void checkWithinChainThreads(CmdStan stan, string root)
{
    import std.exception : collectException;
    import std.math : isClose;
    auto source = buildPath(root, "threaded_sum.stan");
    std.file.write(source, `functions {
        real partial_sum(array[] int chunk, int start, int end, real scale) {
            return sum(chunk) * scale;
        }
    }
    data { array[8] int weights; }
    parameters { real x; }
    model { target += -0.5 * reduce_sum(partial_sum, weights, 1, square(x)); }
    generated quantities { real total = reduce_sum(partial_sum, weights, 1, 1.0); }`);
    auto data = JsonFile(buildPath(root, "thread weights.json"));
    std.file.write(data.path, `{"weights":[1,2,3,4,5,6,7,8]}`);
    SampleOptions options;
    options.threadsPerChain = 2;
    options.seed = 77;
    options.warmup = 30;
    options.samples = 4;
    options.zeroInit = true;

    CompileOptions build;
    build.enableThreads = true;
    auto threaded = stan.compile(source, build);
    scope (exit) threaded.close();
    CompiledModel ordinary;
    {
        // Override only threading; preserve Make's options and variable assignments.
        auto hadFlags = "MAKEFLAGS" in environment;
        auto flags = environment.get("MAKEFLAGS", "");
        scope (exit)
        {
            if (hadFlags) environment["MAKEFLAGS"] = flags;
            else environment.remove("MAKEFLAGS");
        }
        environment["MAKEFLAGS"] = flags ~ " STAN_THREADS=";
        ordinary = stan.compile(source);
    }
    scope (exit) ordinary.close();
    auto threadedRecord = buildRecord(threaded);
    auto ordinaryRecord = buildRecord(ordinary);
    assert(threadedRecord["enableThreads"].boolean && !ordinaryRecord["enableThreads"].boolean);
    assert(threadedRecord["makeSettings"]["STAN_THREADS"].str == "true");
    assert(!ordinaryRecord["makeSettings"]["STAN_THREADS"].str.length);
    auto failure = collectException!SamplingException(runSample(ordinary.executable, data, root, options));
    assert(failure !is null && failure.msg.canFind("num_threads"), "Expected an unthreaded model to reject two threads");

    auto fit = threaded.sample(data, options);
    auto csv = buildPath(root, "direct threaded.csv");
    auto direct = execute([threaded.executable, "sample", "num_samples=4", "num_warmup=30",
        "init=0", "random", "seed=77", "num_threads=2", "data", "file=" ~ data.path,
        "output", "file=" ~ csv, "sig_figs=17"], ["STAN_NUM_THREADS": "2"], Config.none, size_t.max, root);
    enforce(direct.status == 0, direct.output);
    auto reference = readSampleCsv(csv);
    foreach (chain; [fit.chain(0), reference])
    {
        assert(chain.comments.canFind("num_threads = 2") || chain.comments.canFind("num_threads = 2 (Default)"));
        assert(chain.column("total") == [36, 36, 36, 36]);
        foreach (i, x; chain.column("x"))
            assert(isClose(chain.column("lp__")[i], -18 * x * x));
    }
}

private void checkSummary(CmdStan stan, string[] paths, string directory)
{
    import std.exception : assertThrown;
    import std.math : isClose, isNaN;
    auto table = stan.summary(paths);
    double total = 0;
    size_t count;
    foreach (path; paths)
        foreach (theta; readSampleCsv(path).column("theta"))
        {
            total += theta;
            ++count;
        }
    assert(isClose(table["theta", "Mean"], total / count));

    version (Windows) enum tool = "stansummary.exe";
    else enum tool = "stansummary";
    auto csv = buildPath(directory, "direct summary.csv");
    auto direct = execute([buildPath(stan.path, "bin", tool), "--sig_figs=17",
        "--csv_filename=" ~ csv] ~ paths);
    enforce(direct.status == 0, direct.output);
    auto expected = readSummaryCsv(csv);
    assert(table.rowNames == expected.rowNames && table.columnNames == expected.columnNames);
    foreach (row; expected.rowNames)
        foreach (column; expected.columnNames)
        {
            auto value = expected[row, column];
            assert(value.isNaN ? table[row, column].isNaN : table[row, column] == value);
        }
    assertThrown!SummaryException(stan.summary());
    assertThrown!SummaryException(stan.summary(paths[0], paths[0]));
    assertThrown!SummaryException(stan.summary(buildPath(directory, "missing.csv")));
    auto invalid = buildPath(directory, "invalid chain.csv");
    std.file.write(invalid, "not a sampling CSV\n");
    assertThrown!SummaryException(stan.summary(invalid));
}

private void checkDiagnose(CmdStan stan, string directory)
{
    import std.exception : assertThrown, collectException;
    // Hand-authored projection of the divergent__ sampler column: four
    // transitions per chain, with one divergence in the second chain.
    auto first = buildPath(directory, "clean chain.csv");
    auto second = buildPath(directory, "divergent chain.csv");
    enum header = "# method = sample\n# algorithm = hmc\n# num_samples = 4\n";
    std.file.write(first, header ~ "# id = 1\ndivergent__\n0\n0\n0\n0\n");
    std.file.write(second, header ~ "# id = 2\ndivergent__\n0\n1\n0\n0\n");
    version (Windows) enum tool = "diagnose.exe";
    else enum tool = "diagnose";
    foreach (paths; [[first], [first, second]])
    {
        auto direct = execute([buildPath(stan.path, "bin", tool)] ~ paths);
        enforce(direct.status == 0, direct.output);
        auto report = stan.diagnose(paths);
        assert(report == direct.output);
        assert(report.canFind(paths.length == 1 ? "no problems detected" :
            "1 of 8 (12.50%) transitions ended with a divergence"));
    }
    assertThrown!DiagnoseException(stan.diagnose());
    assertThrown!DiagnoseException(stan.diagnose(first, first));
    assertThrown!DiagnoseException(stan.diagnose(first, buildPath(directory, "missing.csv")));
    std.file.write(second, "# save_warmup = true\n# num_warmup = 4\ndivergent__\n0\n");
    assertThrown!DiagnoseException(stan.diagnose(second));
    std.file.write(second, "123\n");
    auto failure = collectException!DiagnoseException(stan.diagnose(first, second));
    assert(failure !is null && failure.msg.canFind("Cannot parse input csv file"), "Expected diagnose parse failure");
}

private void checkImportedChainIds(CompiledModel model, JsonFile data, string root)
{
    import std.exception : assertThrown;
    void sample(string output, string id, string count)
    {
        auto result = execute([model.executable, "sample", "num_samples=3", "num_warmup=0",
            "num_chains=" ~ count, "adapt", "engaged=0", "id=" ~ id, "random", "seed=369",
            "data", "file=" ~ data.path, "output", "file=" ~ output], null, Config.none, size_t.max, root);
        enforce(result.status == 0, result.output);
    }
    sample("native.csv", "7", "2");
    auto a = buildPath(root, "native_7.csv");
    auto b = buildPath(root, "native_8.csv");
    auto native = readSampleFit(b, a);
    assert(native.chain(0).chainId == 8 && native.chain(1).chainId == 7);
    assert(native.chain(0).column("theta") == readSampleCsv(b).column("theta"));
    assert(readSampleFit(b).chain(0).chainId == 8);
    assertThrown!SamplingException(readSampleFit(b, b));
    sample("left.csv,right.csv", "7", "2");
    auto named = readSampleFit(buildPath(root, "right.csv"), buildPath(root, "left.csv"));
    assert(named.chain(0).chainId == 8 && named.chain(1).chainId == 7);
    sample("zero.csv", "0", "1");
    sample("one.csv", "1", "1");
    auto singletons = readSampleFit(buildPath(root, "zero.csv"), buildPath(root, "one.csv"));
    assert(singletons.chain(0).chainId == 0 && singletons.chain(1).chainId == 1);
}

private void checkInitialValues(CompiledModel model, JsonFile data, string root)
{
    struct Init { double theta; }
    auto starts = [Init(0.25), Init(0.75)];
    SampleOptions o;
    o.chains = 2;
    o.seed = 12345;
    o.warmup = 30;
    o.samples = 8;
    {
        import std.exception : assertThrown;
        import std.json : parseJSON;
        import std.range : empty;
        o.outputDir = buildPath(root, "invalid initial values");
        auto values = [parseJSON(`{"theta":0.25}`), parseJSON("[]")];
        assertThrown!StanDataException(model.sample(data, o, values));
        assert(dirEntries(o.outputDir, SpanMode.shallow).empty);
    }
    foreach (sharedStart; [true, false])
    {
        o.outputDir = sharedStart ? null : root;
        auto fit = sharedStart ? model.sample(data, o, starts[0]) : model.sample(data, o, starts);
        assert((fit.artifacts.directory.length == 0) == sharedStart);
        foreach (i; 0 .. starts.length)
        {
            auto init = buildPath(root, "reference init.json");
            writeStanJson(init, starts[sharedStart ? 0 : i]);
            if (!sharedStart)
                assert(readText(buildPath(fit.artifacts.directory, "init-" ~ (i + 1).to!string ~ ".json"))
                       == readText(init));
            auto csv = buildPath(root, "reference init draws.csv");
            auto result = execute([model.executable, "sample", "num_warmup=30", "num_samples=8",
                "init=" ~ init, "id=" ~ (i + 1).to!string, "random", "seed=12345",
                "data", "file=" ~ data.path, "output", "file=" ~ csv, "sig_figs=17", "refresh=0"],
                null, Config.none, size_t.max, root);
            enforce(result.status == 0, result.output);
            auto direct = readSampleCsv(csv);
            foreach (name; direct.columnNames)
                assert(fit.chain(i).column(name) == direct.column(name), name);
        }
    }
}

private CompiledModel checkCachedBernoulli(CmdStan stan, string source, string root)
{
    CompileOptions options;
    options.cacheDir = buildPath(root, "Bernoulli cache");
    auto first = stan.compile(source, options);
    scope (exit) first.close();
    auto original = readText(first.buildLogPath);
    auto hit = stan.compile(source, options);
    scope (failure) hit.close();
    assert(first.executable != hit.executable && readText(hit.buildLogPath) == original);
    first.close();
    options.forceRebuild = true;
    options.make = buildPath(root, "missing Make");
    try { stan.compile(source, options); assert(0, "forced build unexpectedly succeeded"); }
    catch (CompilationException e) { rmdirRecurse(e.directory); }
    options.make = null;
    options.forceRebuild = false;
    auto recovered = stan.compile(source, options);
    scope (exit) recovered.close();
    assert(readText(recovered.buildLogPath) == original);

    options.forceRebuild = true;
    auto fresh = stan.compile(source, options);
    scope (exit) fresh.close();
    auto replacement = readText(fresh.buildLogPath);
    assert(replacement != original && readText(hit.buildLogPath) == original);
    options.forceRebuild = false;
    auto latest = stan.compile(source, options);
    scope (exit) latest.close();
    assert(readText(latest.buildLogPath) == replacement);

    foreach (entry; dirEntries(options.cacheDir, "build.log", SpanMode.depth))
        remove(entry.name);
    auto repaired = stan.compile(source, options);
    scope (exit) repaired.close();
    assert(readText(repaired.buildLogPath) != replacement);
    return hit; // Sample this private copy after the original and replacement have closed.
}

private void exportApproximation(string parent, string name, string csv, ref const MethodTable draws)
{
    import std.array : join;
    if (!parent.length) return;
    mkdirRecurse(parent);
    copy(csv, buildPath(parent, name ~ "-raw.csv"));
    auto file = File(buildPath(parent, name ~ "-parsed.csv"), "wb");
    file.writeln(draws.columnNames.join(","));
    foreach (i; 0 .. draws.rowCount)
    {
        foreach (j, label; draws.columnNames)
        {
            if (j) file.write(",");
            file.writef("%.17g", draws.column(label)[i]);
        }
        file.writeln();
    }
}

private void checkPathfinder(CompiledModel model, JsonFile data, string root, string comparison = null)
{
    import std.exception : assertThrown;
    PathfinderOptions o;
    o.run.seed = 142;
    o.numPaths = 1;
    o.numDraws = 30;
    o.numElboDraws = 5;
    o.numPsisDraws = 7;
    auto single = model.pathfinder(data, o);
    assert(!single.artifacts.directory.length && !single.resampled && single.draws.rowCount == 30);
    o.numPaths = 2;
    o.run.outputDir = root;
    o.saveSinglePaths = true;
    auto good = JsonFile(buildPath(root, "valid, shared path init.json"));
    writeStanJson(good.path, ["theta": 0.4]);
    o.run.initial = good;
    auto multi = model.pathfinder(data, o);
    exportApproximation(comparison, "pathfinder", multi.artifacts.csv, multi.draws);
    assert(multi.resampled && multi.draws.rowCount == 7);
    auto first = multi.savedPath(0);
    assert(readPathfinderPath(first.csv).rowCount == 30 && exists(first.diagnostics));
    assert(readPathfinder(multi.artifacts.csv).draws.column("theta") == multi.draws.column("theta"));
    auto bad = JsonFile(buildPath(root, "invalid, per-path init.json"));
    writeStanJson(bad.path, ["theta": 2.0]);
    o.run.initial = JsonFile.init;
    o.initialPerPath = [bad, good];
    o.calculateLp = false;
    auto partial = model.pathfinder(data, o);
    assert(!partial.resampled && partial.draws.rowCount == 30);
    foreach (id; partial.draws.column("path__")) assert(id == 2);
    assertThrown!CsvException(readPathfinderPath(partial.savedPath(0).csv));
    assert(readPathfinderPath(partial.savedPath(1).csv).rowCount == 30);
}

private void checkLaplace(CompiledModel model, JsonFile data, string root, string comparison = null)
{
    import std.exception : assertThrown;
    import std.math : isNaN;
    OptimizeOptions optim;
    optim.jacobian = true;
    optim.saveIterations = true;
    optim.run.initRadius = 0;
    optim.run.seed = 543;
    auto mode = model.optimize(data, optim);
    assert(mode.iterations.rowCount > 1 && !mode.artifacts.directory.length);
    assert(mode.iterations.column("theta")[0] != mode.estimate("theta"));
    LaplaceOptions options;
    options.draws = 20;
    options.run.seed = 765;
    immutable immutableData = JsonFile(data.path);
    // Transfer the newly parsed table to an immutable owner for this overload check.
    immutable immutableMode = cast(immutable) model.optimize(immutableData, optim);
    auto fromFit = model.laplace(immutableData, immutableMode, options);
    assert(fromFit.jacobian && fromFit.calculateLp && fromFit.draws.rowCount == 20);
    assert(!fromFit.artifacts.directory.length);
    auto fromJson = model.laplace(data, ["theta": mode.estimate("theta")], options);
    foreach (name; fromFit.draws.columnNames)
        assert(fromFit.draws.column(name) == fromJson.draws.column(name), name);
    auto csvMode = runOptimize(model.executable, data, root, optim).csv;
    if (comparison.length)
    {
        auto importedMode = readOptimization(csvMode);
        exportApproximation(comparison, "optimize", csvMode, importedMode.iterations);
    }
    auto files = runLaplace(model.executable, data, csvMode, root, options);
    const imported = readLaplace(files.csv);
    assert(imported.draws.column("theta") == fromJson.draws.column("theta"));
    exportApproximation(comparison, "laplace", files.csv, imported.draws);
    options.calculateLp = false;
    auto path = buildPath(root, "mode for laplace.json");
    writeStanJson(path, ["theta": mode.estimate("theta")]);
    auto fast = model.laplace(data, JsonFile(path), options);
    assert(!fast.calculateLp && fast.draws.column("theta") == fromJson.draws.column("theta"));
    foreach (value; fast.draws.column("log_p__")) assert(value.isNaN);
    options.jacobian = false;
    assertThrown!InferenceException(model.laplace(data, mode, options));
    optim.algorithm = Optimizer.newton;
    optim.iterations = 1;
    auto stopped = model.optimize(data, optim);
    assert(!stopped.converged);
    options.jacobian = true;
    assertThrown!InferenceException(model.laplace(data, stopped, options));
}

private void checkOptimization(CompiledModel model, JsonFile data, string root)
{
    import std.math : isClose;
    foreach (algorithm; [Optimizer.lbfgs, Optimizer.bfgs, Optimizer.newton])
    {
        OptimizeOptions o;
        o.algorithm = algorithm;
        o.run.initRadius = 0.0;
        o.run.seed = 12345u;
        o.saveIterations = true;
        if (algorithm == Optimizer.newton) o.iterations = 1;
        auto result = model.optimize(data, o);
        assert(result.algorithm == algorithm && !result.jacobian);
        assert(!result.artifacts.directory.length && result.iterations.rowCount > 1);
        if (algorithm == Optimizer.newton)
            assert(!result.converged && result.terminationCode == 40);
        else assert(result.converged && isClose(result.estimate("theta"), 0.2, 1e-4, 1e-5));
    }
    OptimizeOptions adjusted;
    adjusted.jacobian = true;
    auto files = runOptimize(model.executable, data, root, adjusted);
    auto result = readOptimization(files.csv);
    assert(result.jacobian && result.iterations.rowCount == 1);
    assert(isClose(result.estimate("theta"), 0.25, 1e-4, 1e-5));
}

private void checkVariational(CompiledModel model, JsonFile data, string root, string comparison)
{
    foreach (algorithm; [VariationalAlgorithm.meanfield, VariationalAlgorithm.fullrank])
    {
        VariationalOptions o;
        o.algorithm = algorithm;
        o.adapt = true;
        o.run.seed = 12345u;
        o.run.initRadius = 0.0;
        o.iterations = 50;
        o.evalElbo = 10;
        o.outputSamples = 7;
        o.run.outputDir = buildPath(comparison.length ? comparison : root, algorithm.to!string);
        auto fit = model.variational(data, o);
        assert(fit.algorithm == algorithm && fit.estimate.rowCount == 1 && fit.draws.rowCount == 7);
        assert(fit.termination != VariationalTermination.unknown);
        if (comparison.length)
        {
            auto decoded = File(buildPath(o.run.outputDir, "theta.csv"), "w");
            decoded.writefln("%.17g", fit.estimate.column("theta")[0]);
            foreach (value; fit.draws.column("theta")) decoded.writefln("%.17g", value);
        }
    }
}

private void checkSamplerControls(CompiledModel model, JsonFile data, string root)
{
    import std.exception : assertThrown;
    auto seed = 412u;
    SampleOptions o;
    o.seed = seed;
    o.chains = o.parallelChains = 2;
    o.chainIds = [7u, 3u];
    o.warmup = 80;
    o.samples = 8;
    o.refresh = 2;
    o.initRadius = 0.25;
    o.hmc.maxDepth = 4;
    o.hmc.stepSize = 0.0625;
    o.hmc.stepSizeJitter = 0.125;
    o.hmc.adapt.delta = 0.875;
    o.hmc.adapt.initBuffer = 15;
    o.hmc.adapt.window = 20;
    o.hmc.adapt.termBuffer = 10;
    o.hmc.metric = Metric.dense;
    o.hmc.adapt.saveMetric = true;
    assertThrown!SamplingException(model.sample(data, o));
    o.outputDir = buildPath(root, "retained, with metrics");
    auto fit = model.sample(data, o);
    assert(fit.chainCount == 2);
    JsonFile[] metrics;
    foreach (i, chain; fit.artifacts.chains)
    {
        assert(fit.chain(i).chainId == o.chainIds[i] && fit.chain(i).sampleCount == o.samples);
        auto comments = fit.chain(i).comments;
        assert(comments.canFind("delta = 0.875") && comments.canFind("max_depth = 4"));
        assert(comments.canFind("metric = dense_e") && comments.canFind("stepsize_jitter = 0.125"));
        auto metric = parseJSON(readText(chain.metricFile));
        assert(metric["inv_metric"].array.length == 1 && metric["inv_metric"][0].array.length == 1);
        assert(readText(chain.stdoutLog).canFind("Iteration:"));
        metrics ~= JsonFile(chain.metricFile);
    }
    o.sampler = Sampler.staticHmc;
    o.warmup = 0;
    o.hmc = HmcOptions.init;
    o.hmc.adapt.engaged = false;
    o.hmc.metric = Metric.dense;
    o.hmc.metricFiles = metrics;
    o.hmc.integrationTime = 1.5;
    o.hmc.stepSize = 0.125;
    auto stat = model.sample(data, o);
    foreach (i, chain; stat.artifacts.chains)
    {
        auto supplied = buildPath(stat.artifacts.directory, "metric-" ~ i.to!string ~ ".json");
        assert(chain.argv.canFind("metric_file=" ~ supplied));
        auto inverse = parseJSON(readText(supplied));
        assert(inverse.object.length == 1 && inverse["inv_metric"] == parseJSON(readText(metrics[i].path))["inv_metric"]);
        assert(stat.chain(i).comments.canFind("engine = static") && stat.chain(i).comments.canFind("int_time = 1.5"));
    }
}

void main(string[] args)
{
    enforce(args.length == 2 || args.length == 3,
            "Usage: integration MODEL.stan [OUTPUT_PARENT_FOR_PYTHON]");
    auto root = buildPath(tempDir(), "cmdstand integration " ~ randomUUID.toString);
    mkdir(root);
    version (Windows)
    {
        // Cache entries below this test-owned directory can exceed MAX_PATH.
        import cmdstan.internal.workspace : resolvedDirectory;
        auto cleanupRoot = resolvedDirectory(root);
    }
    else alias cleanupRoot = root;
    scope (success) rmdirRecurse(cleanupRoot);
    auto source = buildPath(root, "Bernoulli survey.stan");
    copy(args[1], source);
    auto stan = CmdStan.discover();
    checkDiagnose(stan, root);
    checkWithinChainThreads(stan, root);
    checkSourceRecords(stan, root);
    checkTargetDependentFlags(stan, root);
    checkPedanticWarnings(stan, root);
    auto broken = buildPath(root, "broken.stan");
    std.file.write(broken, "parameters { this is invalid Stan; }");
    try { stan.compile(broken); assert(0, "invalid Stan was accepted"); }
    catch (CompilationException error)
    {
        assert(error.directory.length && exists(buildPath(error.directory, "build.log")));
        rmdirRecurse(error.directory);
    }
    std.file.write(broken, "functions {\n#include missing-helper.stan\n}\n");
    try { stan.modelInfo(broken); assert(0, "metadata accepted a missing include"); }
    catch (CompilationException error) { assert(error.msg.canFind("missing-helper.stan")); }
    try { stan.compile(broken); assert(0, "missing include was accepted"); }
    catch (CompilationException error)
    {
        assert(readText(buildPath(error.directory, "build.log")).canFind("missing-helper.stan"));
        rmdirRecurse(error.directory);
    }
    auto model = checkCachedBernoulli(stan, source, root);
    scope (exit) model.close();
    auto recordFile = buildPath(dirName(model.executable), "build-record.json");
    auto reason = rebuildReason(stan, source, CompileOptions.init, recordFile);
    assert(!reason.length, reason);
    CompileOptions different;
    different.enableThreads = true;
    assert(rebuildReason(stan, source, different, recordFile).length);
    different = CompileOptions.init;
    different.warnPedantic = true;
    assert(rebuildReason(stan, source, different, recordFile).length);

    struct Survey { int N; int[] y; }
    auto data = Survey(10, [0, 1, 0, 0, 0, 0, 0, 0, 0, 1]);
    auto input = JsonFile(buildPath(root, "survey data.json"));
    writeStanJson(input.path, data);
    checkOptimization(model, input, root);

    auto comparison = args.length == 3 ? absolutePath(args[2]) : null;
    checkVariational(model, input, root, comparison);
    checkPathfinder(model, input, root, comparison);
    checkLaplace(model, input, root, comparison);
    checkImportedChainIds(model, input, root);
    checkInitialValues(model, input, root);
    checkSamplerControls(model, input, root);

    SampleOptions o;
    o.chains = o.parallelChains = 2;
    o.warmup = 100;
    o.samples = 31;
    o.thin = 2;
    o.saveWarmup = o.zeroInit = true;
    o.seed = 12345;

    // First exercise transient output, then read the same fit from retained files.
    auto transient = model.sample(data, o);
    assert(!transient.artifacts.directory.length);
    o.outputDir = args.length == 3 ? absolutePath(args[2]) : root;
    auto fit = model.sample(input, o);
    auto diagnostics = fit.samplerDiagnostics();
    assert(diagnostics.chains.length == 2 && !diagnostics.totalDivergences.isNull);
    if (args.length == 3)
    {
        auto refFile = File(buildPath(o.outputDir, "sampler-diagnostics.csv"), "w");
        refFile.writeln("chain,divergences,max_depth_hits,mean_acceptance,mean_stepsize,mean_leapfrog,mean_energy,ebfmi");
        foreach (d; diagnostics.chains)
            refFile.writefln("%d,%d,%d,%.17g,%.17g,%.17g,%.17g,%.17g", d.chainId,
                d.divergences.get, d.maxDepthHits.get, d.meanAcceptance.get, d.meanStepSize.get,
                d.meanLeapfrogSteps.get, d.meanEnergy.get, d.eBfmi.get);
    }
    auto stem = stripExtension(baseName(model.executable));
    assert(fit.chain(0).comments.canFind("model = " ~ stem ~ "_model"));
    assert(stem != "fixed_draws");
    auto models = buildPath(root, "model sources");
    auto first = buildPath(root, "first library");
    auto second = buildPath(root, "second library");
    mkdirRecurse(buildPath(models, "helpers"));
    mkdir(first);
    mkdir(second);
    std.file.write(buildPath(models, "helpers", "functions.stan"),
        "#include midpoint.stan\n#include centered.stan\n");
    std.file.write(buildPath(models, "midpoint.stan"), "real midpoint() { return 3; }\n");
    std.file.write(buildPath(first, "midpoint.stan"), "real midpoint() { return 100; }\n");
    std.file.write(buildPath(first, "centered.stan"),
        "real centered(real x) { return x - midpoint(); }\n");
    std.file.write(buildPath(second, "centered.stan"), "real centered(real x) { return 999; }\n");
    auto fixedSource = buildPath(models, "fixed_draws.stan");
    std.file.write(fixedSource, `functions {
        #include helpers/functions.stan
    }
    generated quantities {
        real included_value = centered(8);
        real x = 42;
        vector[3] v;
        matrix[2, 3] m;
        array[2] matrix[3, 4] A;
        for (j in 1:3) {
            v[j] = 100 + j;
            for (i in 1:2) m[i, j] = 10 * i + j;
        }
        for (g in 1:2)
            for (r in 1:3)
                for (c in 1:4) A[g, r, c] = 100 * g + 10 * r + c;
    }`);
    CompileOptions build;
    // Relative include paths start at the caller, independently of the model directory.
    build.includePaths = [baseName(first), baseName(second)];
    version (Posix)
    {
        // link/.. reaches the first library. Lexically collapsing it would
        // select the decoy in the caller's working directory instead.
        auto child = buildPath(first, "child");
        mkdir(child);
        symlink(child, buildPath(root, "library link"));
        std.file.write(buildPath(root, "centered.stan"), "real centered(real x) { return -1; }\n");
        build.includePaths[0] = buildPath("library link", "..");
    }
    CompiledModel fixedModel;
    {
        auto previous = getcwd();
        chdir(root);
        scope (exit) chdir(previous);
        fixedModel = stan.compile(fixedSource, build);
    }
    scope (exit) fixedModel.close();
    auto fixedCsv = buildPath(root, "fixed.csv");
    auto fixedRun = execute([fixedModel.executable, "sample", "algorithm=fixed_param",
        "num_warmup=100", "save_warmup=1", "num_samples=3", "thin=2",
        "output", "file=" ~ fixedCsv], null, Config.none, size_t.max, root);
    enforce(fixedRun.status == 0, fixedRun.output);
    auto fixedChain = readSampleCsv(fixedCsv);
    SampleOptions fixedOptions;
    fixedOptions.sampler = Sampler.fixedParam;
    fixedOptions.warmup = 100;
    fixedOptions.samples = 3;
    fixedOptions.thin = 2;
    fixedOptions.saveWarmup = true;
    auto fixedFit = fixedModel.sample(input, fixedOptions);
    assert(fixedFit.chain(0).warmupCount == 0 && fixedFit.chain(0).column("m.2.3") == fixedChain.column("m.2.3"));
    assert(fixedChain.comments.canFind("model = fixed_draws_model"));
    assert(fixedChain.column("included_value") == [5, 5]);
    assert(fixedChain.column("x") == [42, 42] && fixedChain.warmupCount == 0);
    assert(fixedChain.variable("x").series() is fixedChain.column("x"));
    auto v = fixedChain.variable("v");
    auto m = fixedChain.variable("m");
    assert(v.shape == [2, 3] && v.strides == [1, 2]);
    assert(m.shape == [2, 2, 3] && m.strides == [1, 2, 4]);
    foreach (j; 0 .. 3)
    {
        assert(v.series(j) == [101 + j, 101 + j]);
        foreach (i; 0 .. 2)
        {
            auto expected = 10 * (i + 1) + j + 1;
            assert(m.series(i, j) == [expected, expected]);
            assert(m.series(i, j) is fixedChain.column("m." ~ (i + 1).to!string ~ "." ~ (j + 1).to!string));
        }
    }
    auto importedFixedFit = readSampleFit(fixedCsv);
    auto allMatrices = importedFixedFit.variable("A");
    assert(allMatrices.shape == [1, 2, 2, 3, 4]);
    if (args.length == 3)
        copy(fixedCsv, buildPath(o.outputDir, "fixed-draws.csv"));
    auto a = fixedChain.variable("A");
    auto warmA = fixedChain.warmupVariable("A");
    auto n = fixedChain.sampleCount;
    assert(a.shape == [n, 2, 3, 4] && a.strides == [1, n, 2*n, 6*n]);
    assert(warmA.shape == [0, 2, 3, 4] && warmA.strides == [1, 0, 0, 0]);
    foreach (g; 0 .. 2)
        foreach (r; 0 .. 3)
            foreach (c; 0 .. 4)
            {
                auto label = "A." ~ (g + 1).to!string ~ "." ~ (r + 1).to!string ~ "." ~ (c + 1).to!string;
                auto trace = a.series(g, r, c);
                assert(trace is fixedChain.column(label));
                auto expected = 100 * (g + 1) + 10 * (r + 1) + c + 1;
                assert(trace == [expected, expected]);
                assert(allMatrices.combinedSeries(g, r, c) == trace);
                assert(warmA.series(g, r, c).length == 0);
            }
    auto files = runSample(model.executable, input, root, o);
    checkSummary(stan, [files.chains[0].csv, files.chains[1].csv], root);
    auto reopened = readSampleFit(files.chains[1].csv, files.chains[0].csv);
    checkGeneratedQuantities(stan, reopened, fit, transient, root, args.length == 3 ? o.outputDir : null);
    assert(reopened.chainCount == 2 && reopened.seed == o.seed);
    assert(fit.chainCount == 2 && fit.seed == o.seed);
    foreach (i; 0 .. fit.chainCount)
    {
        auto chain = fit.chain(i);
        auto imported = reopened.chain(1 - i);
        assert(imported.chainId == chain.chainId);
        auto id = to!string(i + 1);
        auto direct = buildPath(root, "direct " ~ id ~ ".csv");
        auto result = execute([model.executable, "sample", "num_samples=31", "num_warmup=100",
            "thin=2", "save_warmup=1", "init=0", "random", "seed=12345", "id=" ~ id,
            "data", "file=" ~ input.path, "output", "file=" ~ direct, "sig_figs=17", "refresh=0"],
            null, Config.none, size_t.max, root);
        enforce(result.status == 0, result.output);
        auto raw = readSampleCsv(direct);
        auto fileRun = readSampleCsv(files.chains[i].csv);
        assert(chain.sampleCount == 16 && chain.warmupCount == 50);
        assert(chain.chainId == i + 1 && chain.columnNames == raw.columnNames);
        foreach (name; chain.columnNames)
        {
            assert(chain.column(name) == raw.column(name));
            assert(imported.column(name) == raw.column(name));
            assert(imported.warmupColumn(name) == raw.warmupColumn(name));
            assert(chain.warmupColumn(name) == raw.warmupColumn(name));
            assert(chain.column(name) == transient.chain(i).column(name));
            assert(chain.column(name) == fileRun.column(name));
        }
        if (args.length == 3)
        {
            // Round-trip D's decoded values for comparison with Python's independent reader.
            auto refFile = File(buildPath(o.outputDir, "parsed-" ~ id ~ ".csv"), "w");
            import std.array : join;
            refFile.writeln(chain.columnNames.join(","));
            foreach (row; 0 .. chain.sampleCount)
            {
                foreach (col, name; chain.columnNames)
                {
                    if (col) refFile.write(",");
                    refFile.writef("%.17g", chain.column(name)[row]);
                }
                refFile.writeln();
            }
        }
    }
    assert(exists(input.path) && exists(fit.artifacts.chains[0].csv));
    auto saved = model.save(buildPath(root, "saved model"));
    model.close();
    assert(!exists(model.executable) && fit.chain(0).column("theta").length == 16);
    auto restored = CompiledModel.open(saved);
    scope (exit) restored.close();
    o.outputDir = null;
    auto repeated = restored.sample(input, o);
    foreach (i; 0 .. repeated.chainCount)
        assert(repeated.chain(i).column("theta") == fit.chain(i).column("theta"));
    restored.close();
    assert(exists(saved));
    writeln("Validated CmdStan ", stan.versionString, " in ", fit.artifacts.directory);
}

private void checkGeneratedQuantities(CmdStan stan, SampleFit reversed, SampleFit fit,
                                      SampleFit transient, string root, string referenceParent)
{
    import std.exception : assertThrown;
    import std.math : abs;
    struct Prediction { int trials; }
    auto source = buildPath(dirName(__FILE_FULL_PATH__), "..", "..", "examples", "predict", "predict.stan");
    auto model = stan.compile(source);
    scope (exit) model.close();
    GeneratedQuantitiesOptions options;
    options.firstId = 7;
    options.run.seed = 1234;
    assertThrown!InferenceException(model.generateQuantities(Prediction(20), transient, options));
    assert(fit.csvPaths.length == 2 && reversed.csvPaths.length == 2);
    options.run.outputDir = buildPath(referenceParent.length ? referenceParent : root, "predictions, retained");
    auto prediction = model.generateQuantities(Prediction(20), reversed, options);
    auto imported = readGeneratedQuantities(prediction.artifacts.csvFiles);
    options.run.outputDir = null;
    auto repeat = model.generateQuantities(Prediction(20), reversed.csvPaths, options);
    foreach (i, group; prediction.groups)
    {
        if (referenceParent.length)
            copy(prediction.artifacts.csvFiles[i], buildPath(referenceParent, "prediction-" ~ i.to!string ~ ".csv"));
        auto theta = reversed.chain(i).column("theta");
        assert(group.columnNames == ["expected_successes", "successes"] && group.rowCount == theta.length);
        foreach (j, expected; group.column("expected_successes"))
            assert(abs(expected - 20 * theta[j]) < 1e-12);
        assert(repeat.groups[i].column("successes") == group.column("successes"));
        assert(imported.groups[i].column("successes") == group.column("successes"));
    }
}
