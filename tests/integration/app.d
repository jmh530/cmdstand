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
    import std.exception : assertThrown, collectException;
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

    // A comment inside saved warmup makes both utilities stop skipping draws early.
    auto annotated = buildPath(directory, "annotated warmup.csv");
    {
        auto input = File(paths[0], "rb");
        auto output = File(annotated, "wb");
        bool afterHeader, inserted;
        foreach (line; input.byLine())
        {
            output.writeln(line);
            if (afterHeader && !inserted)
            {
                output.writeln("# imported chain annotation");
                inserted = true;
            }
            if (line.length && line[0] != '#') afterHeader = true;
        }
        assert(inserted);
    }
    auto summaryError = collectException!SummaryException(stan.summary(annotated));
    auto diagnoseError = collectException!DiagnoseException(stan.diagnose(annotated));
    foreach (error; [cast(Exception) summaryError, diagnoseError])
        assert(error !is null && error.msg.canFind("comment before the end of saved warmup"));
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
    mkdir(buildPath(root, "left"));
    mkdir(buildPath(root, "right"));
    sample("./left/draws.csv,./right/draws.csv", "7", "2");
    auto named = readSampleFit(buildPath(root, "right", "draws.csv"), buildPath(root, "left", "draws.csv"));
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
    version (Windows)
    {
        import core.sys.windows.windows : FILE_ATTRIBUTE_READONLY;
        auto attributes = getAttributes(source);
        setAttributes(source, attributes | FILE_ATTRIBUTE_READONLY);
    }
    scope (exit) { version (Windows) setAttributes(source, attributes); }
    CompileOptions options;
    options.cacheDir = buildPath(root, "Bernoulli cache");
    auto first = stan.compile(source, options);
    scope (exit) first.close();
    auto original = readText(first.buildLogPath);
    auto hit = stan.compile(source, options);
    scope (failure) hit.close();
    assert(first.executable != hit.executable && readText(hit.buildLogPath) == original);
    auto firstDirectory = dirName(first.executable);
    first.close();
    assert(!exists(firstDirectory));
    version (Windows) assert(getAttributes(source) & FILE_ATTRIBUTE_READONLY);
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

private void writeMethodReference(string directory, string name, string raw, const ref MethodTable draws)
{
    import std.array : join;
    mkdirRecurse(directory);
    copy(raw, buildPath(directory, name ~ "-raw.csv"));
    auto file = File(buildPath(directory, name ~ "-parsed.csv"), "wb");
    auto labels = draws.columnNames;
    file.writeln(labels.join(","));
    foreach (row; 0 .. draws.rowCount)
    {
        foreach (i, label; labels)
        {
            if (i) file.write(",");
            file.writef("%.17g", draws.column(label)[row]);
        }
        file.writeln();
    }
}

private string checkOptimization(T)(CompiledModel model, const T data, JsonFile input,
                                  string root, string comparison)
{
    import std.math : isClose;
    string savedMode;
    foreach (algorithm; [Optimizer.lbfgs, Optimizer.bfgs, Optimizer.newton])
    {
        OptimizeOptions o;
        o.algorithm = algorithm;
        if (algorithm == Optimizer.newton)
        {
            // Both upstream releases can reach the iteration limit from theta=0.5.
            // Check termination at the stationary point, then exercise the limit below.
            o.run.initial = JsonFile(buildPath(root, "Newton initial.json"));
            writeStanJson(o.run.initial.path, ["theta": 0.2]);
            o.iterations = 10;
        }
        else o.run.initRadius = 0.0;
        o.run.seed = 12345u;
        o.saveIterations = true;
        if (comparison.length || algorithm == Optimizer.lbfgs) o.run.outputDir = root;
        auto result = model.optimize(data, o);
        assert(result.algorithm == algorithm && !result.jacobian);
        assert(result.iterations.rowCount > 1);
        if (algorithm == Optimizer.lbfgs) savedMode = result.artifacts.csv;
        assert(result.converged && isClose(result.estimate("theta"), 0.2, 1e-4, 1e-5),
               algorithm.to!string ~ " final theta: " ~ result.estimate("theta").to!string);
        if (comparison.length)
            writeMethodReference(comparison, "optimize-" ~ algorithm.to!string, result.artifacts.csv, result.iterations);
    }
    OptimizeOptions limited;
    limited.run.initRadius = 0.0;
    limited.algorithm = Optimizer.newton;
    limited.iterations = 1;
    auto partial = model.optimize(data, limited);
    assert(!partial.converged && partial.terminationCode == 40 && partial.iterations.rowCount == 1);
    assert(!partial.artifacts.directory.length);
    OptimizeOptions adjusted;
    adjusted.jacobian = true;
    adjusted.run.initRadius = 0.0;
    auto files = runOptimize(model.executable, input, root, adjusted);
    auto result = readOptimization(files.csv);
    assert(result.jacobian && result.iterations.rowCount == 1);
    assert(isClose(result.estimate("theta"), 0.25, 1e-4, 1e-5));
    return savedMode;
}

private string[] checkVariational(T)(CompiledModel model, const T data, string root, string comparison)
{
    import std.array : join;
    string[] paths;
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
        paths ~= fit.artifacts.csv;
        auto reopened = readVariational(fit.artifacts.csv);
        assert(reopened.termination == VariationalTermination.unknown && reopened.algorithm == algorithm);
        assert(readVariational(fit.artifacts.csv, fit.artifacts.stdoutLog).termination == fit.termination);
        auto names = fit.draws.columnNames;
        assert(reopened.draws.columnNames == names && reopened.estimate.columnNames == names);
        foreach (name; names)
        {
            assert(reopened.estimate.column(name) == fit.estimate.column(name));
            assert(reopened.draws.column(name) == fit.draws.column(name));
        }
        if (comparison.length)
        {
            auto decoded = File(buildPath(o.run.outputDir, "parsed.csv"), "wb");
            decoded.writeln(names.join(","));
            foreach (table; [fit.estimate, fit.draws])
            {
                foreach (row; 0 .. table.rowCount)
                {
                    foreach (i, name; names)
                    {
                        if (i) decoded.write(",");
                        decoded.writef("%.17g", table.column(name)[row]);
                    }
                    decoded.writeln();
                }
            }
        }
    }
    return paths;
}

private void checkPathfinder(CompiledModel model, JsonFile data, string root, string comparison)
{
    import std.exception : assertThrown;
    auto good = JsonFile(buildPath(root, "shared path init.json"));
    writeStanJson(good.path, ["theta": 0.4]);
    // Passing the shared name directly to CmdStan would select these siblings.
    foreach (id; [1, 2])
        writeStanJson(buildPath(root, "shared path init_" ~ id.to!string ~ ".json"), ["theta": 2.0]);
    PathfinderOptions o;
    o.run.seed = 142;
    o.run.initial = good;
    o.run.outputDir = root;
    o.numDraws = 30;
    o.numPsisDraws = 7;
    o.numElboDraws = 5;
    foreach (paths; [1, 2])
    {
        foreach (requestPsis; [false, true])
        {
            o.numPaths = paths;
            o.psisResample = requestPsis;
            o.saveSinglePaths = requestPsis;
            auto fit = model.pathfinder(data, o);
            auto reopened = readPathfinder(fit.artifacts.csv);
            const resampled = paths > 1 && requestPsis;
            assert(fit.numPaths == paths && fit.resampled == resampled && fit.calculateLp);
            assert(fit.successfulPaths.get == paths);
            if (!resampled) assert(reopened.successfulPaths.get == paths);
            else assert(readPathfinder(fit.artifacts.csv, fit.artifacts.stdoutLog).successfulPaths.get == paths);
            assert(fit.draws.rowCount == (resampled ? 7 : 30 * paths));
            assert(reopened.resampled == fit.resampled && reopened.savedSinglePaths == o.saveSinglePaths);
            assert(reopened.draws.columnNames == fit.draws.columnNames);
            foreach (name; fit.draws.columnNames) assert(reopened.draws.column(name) == fit.draws.column(name));
            auto directory = buildPath(comparison, "pathfinder-" ~ paths.to!string ~ (requestPsis ? "-psis" : "-raw"));
            if (comparison.length)
                writeMethodReference(directory, "combined", fit.artifacts.csv, fit.draws);
            if (o.saveSinglePaths)
            {
                foreach (i; 0 .. paths)
                {
                    auto saved = fit.savedPath(i);
                    auto draws = readPathfinderPath(saved.csv);
                    assert(draws.rowCount == 30 && exists(saved.diagnostics));
                    foreach (id; draws.column("path__")) assert(id == saved.id);
                    if (comparison.length)
                        writeMethodReference(directory, "path-" ~ saved.id.to!string, saved.csv, draws);
                }
            }
            else assertThrown!InferenceException(fit.savedPath(0));
        }
    }
    // An out-of-range Bernoulli parameter deterministically fails the first path.
    auto bad = JsonFile(buildPath(root, "invalid, per-path init.json"));
    writeStanJson(bad.path, ["theta": 2.0]);
    o.run.initial = JsonFile.init;
    o.initialPerPath = [bad, good];
    o.calculateLp = false;
    auto partial = model.pathfinder(data, o);
    assert(!partial.resampled && !partial.calculateLp && partial.draws.rowCount == 30);
    assert(partial.successfulPaths.get == 1 && readPathfinder(partial.artifacts.csv).successfulPaths.get == 1);
    foreach (id; partial.draws.column("path__")) assert(id == partial.firstId + 1);
    assertThrown!CsvException(readPathfinderPath(partial.savedPath(0).csv));
    auto saved = partial.savedPath(1);
    auto draws = readPathfinderPath(saved.csv);
    assert(draws.rowCount == 30);
    if (comparison.length)
    {
        auto directory = buildPath(comparison, "pathfinder-partial");
        writeMethodReference(directory, "combined", partial.artifacts.csv, partial.draws);
        writeMethodReference(directory, "path-" ~ saved.id.to!string, saved.csv, draws);
    }

    // Resampling can hide successful paths. Only the complete log identifies
    // how many paths actually finished when the resampled CSV omits an ID.
    o.calculateLp = true;
    o.saveSinglePaths = false;
    auto mixture = model.pathfinder(data, o);
    assert(mixture.resampled && mixture.draws.rowCount == 7 && mixture.successfulPaths.get == 1);
    foreach (id; mixture.draws.column("path__")) assert(id == mixture.firstId + 1);
    assert(readPathfinder(mixture.artifacts.csv).successfulPaths.isNull);
    assert(readPathfinder(mixture.artifacts.csv, mixture.artifacts.stdoutLog).successfulPaths.get == 1);
}

private void checkLaplace(CompiledModel model, JsonFile data, string modeCsv,
                          string root, string comparison)
{
    import std.exception : assertThrown;
    import std.math : isNaN;

    // checkOptimization saved the full L-BFGS history without a Jacobian adjustment.
    const mode = readOptimization(modeCsv);
    assert(mode.converged && !mode.jacobian && mode.iterations.rowCount > 1);
    assert(mode.iterations.column("theta")[0] != mode.estimate("theta"));
    // Both entry points must reject the same unrecognized optimizer.
    auto invalidMode = buildPath(root, "invalid optimizer algorithm.csv");
    std.file.write(invalidMode, "# method = optimize\n# algorithm = misspelled\n# jacobian = 0\n" ~
                       "lp__,converged__,theta\n-5,31,0.2\n");
    assertThrown!CsvException(readOptimization(invalidMode));
    assertThrown!CsvException(runLaplace(model.executable, data, invalidMode, root));
    LaplaceOptions options;
    options.draws = 20;
    options.run.seed = 765u;
    auto fromFit = model.laplace(data, mode, options);
    assert(!fromFit.jacobian && fromFit.calculateLp && fromFit.draws.rowCount == 20);
    assert(!fromFit.artifacts.directory.length);

    auto files = runLaplace(model.executable, data, modeCsv, root, options);
    auto reopened = readLaplace(files.csv);
    assert(!reopened.jacobian && reopened.calculateLp && !reopened.artifacts.directory.length);

    // A constrained JSON mode containing just the final estimate anchors both history paths.
    options.jacobian = false;
    auto finalMode = ["theta": mode.estimate("theta")];
    auto finalOnly = model.laplace(data, finalMode, options);
    assert(finalOnly.draws.columnNames == reopened.draws.columnNames);
    assert(finalOnly.draws.columnNames == fromFit.draws.columnNames);
    foreach (name; finalOnly.draws.columnNames)
    {
        auto expected = finalOnly.draws.column(name);
        assert(reopened.draws.column(name) == expected, name);
        assert(fromFit.draws.column(name) == expected, name);
    }
    if (comparison.length)
        writeMethodReference(comparison, "laplace", files.csv, reopened.draws);

    auto modePath = buildPath(root, "final mode for Laplace.json");
    writeStanJson(modePath, finalMode);
    options.calculateLp = false;
    options.run.outputDir = root;
    auto fast = model.laplace(data, JsonFile(modePath), options);
    assert(!fast.calculateLp && !fast.jacobian && exists(fast.artifacts.csv));
    foreach (name; ["theta", "log_q__"])
        assert(fast.draws.column(name) == finalOnly.draws.column(name), name);
    foreach (value; fast.draws.column("log_p__")) assert(value.isNaN);
    if (comparison.length)
        writeMethodReference(comparison, "laplace-no-lp", fast.artifacts.csv, fast.draws);

    options.jacobian = true;
    assertThrown!InferenceException(model.laplace(data, mode, options));

    OptimizeOptions optimizer;
    optimizer.jacobian = true;
    optimizer.run.initRadius = 0;
    auto adjusted = model.optimize(data, optimizer);
    assert(adjusted.jacobian && !adjusted.artifacts.directory.length);
    options.jacobian.nullify();
    options.calculateLp.nullify();
    auto adjustedFit = model.laplace(data, adjusted, options);
    auto adjustedJson = model.laplace(data, ["theta": adjusted.estimate("theta")], options);
    assert(adjustedFit.jacobian && adjustedJson.jacobian && adjustedFit.calculateLp);
    foreach (name; adjustedFit.draws.columnNames)
        assert(adjustedFit.draws.column(name) == adjustedJson.draws.column(name), name);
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
    std.file.write(source, read(args[1]));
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
    auto comparison = args.length == 3 ? absolutePath(args[2]) : null;
    auto modeCsv = checkOptimization(model, data, input, root, comparison);
    auto adviCsv = checkVariational(model, data, root, comparison);
    checkPathfinder(model, input, root, comparison);
    checkLaplace(model, input, modeCsv, root, comparison);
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
    data {
        complex z;
        complex_matrix[2, 3] Z;
        tuple(real,) singleton;
        tuple(real, tuple(int, vector[2])) settings;
        array[2] tuple(real, vector[3]) records;
    }
    transformed data {
        if (settings.1 != 1.5 || settings.2.1 != 7 ||
            settings.2.2[1] != 8 || settings.2.2[2] != 9)
            reject("Unexpected nested tuple");
        for (i in 1:2) {
            if (records[i].1 != i + 0.5) reject("Unexpected tuple scalar");
            for (j in 1:3)
                if (records[i].2[j] != 10 * i + j + (i - 1) * 0.25)
                    reject("Unexpected tuple vector");
        }
    }
    generated quantities {
        real singleton_value = singleton.1;
        complex z_out = z;
        complex_matrix[2, 3] Z_out = Z;
        real included_value = centered(8);
        real x = 42;
        vector[3] v;
        matrix[2, 3] m;
        tuple(real, tuple(matrix[2, 3], complex)) t_out;
        array[2] tuple(real, vector[3]) records_out = records;
        tuple(vector[0], real) sparse_out = (rep_vector(0, 0), singleton.1);
        array[2] matrix[3, 4] A;
        for (j in 1:3) {
            v[j] = 100 + j;
            for (i in 1:2) m[i, j] = 10 * i + j;
        }
        t_out = (x, (m, z));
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
    import std.complex : Complex, complex;
    import std.typecons : Tuple, tuple;
    struct FixedData
    {
        Complex!double z;
        Complex!double[3][2] Z;
        Tuple!double singleton;
        Tuple!(double, Tuple!(int, double[])) settings;
        Tuple!(double, double[])[2] records;
    }
    FixedData fixedData;
    fixedData.singleton = tuple(7.25);
    fixedData.settings = tuple(1.5, tuple(7, [8.0, 9.0]));
    // The first vector writes as JSON integers. The second requires promotion to real.
    fixedData.records = [tuple(1.5, [11.0, 12.0, 13.0]), tuple(2.5, [21.25, 22.25, 23.25])];
    fixedData.z = complex(7.5, -8.25);
    foreach (i, ref row; fixedData.Z)
        foreach (j, ref element; row)
            element = complex(double(10 * i + j + 1), -double(10 * i + j + 4));
    auto fixedJson = buildPath(root, "fixed.json");
    writeStanJson(fixedJson, fixedData);
    auto fixedCsv = buildPath(root, "fixed.csv");
    auto fixedRun = execute([fixedModel.executable, "sample", "algorithm=fixed_param",
        "num_warmup=100", "save_warmup=1", "num_samples=3", "thin=2",
        "data", "file=" ~ fixedJson, "output", "file=" ~ fixedCsv], null, Config.none, size_t.max, root);
    enforce(fixedRun.status == 0, fixedRun.output);
    auto fixedChain = readSampleCsv(fixedCsv);
    SampleOptions fixedOptions;
    fixedOptions.sampler = Sampler.fixedParam;
    fixedOptions.warmup = 100;
    fixedOptions.samples = 3;
    fixedOptions.thin = 2;
    fixedOptions.saveWarmup = true;
    auto fixedFit = fixedModel.sample(fixedData, fixedOptions);
    assert(fixedChain.column("singleton_value") == [7.25, 7.25]);
    assert(fixedFit.column("singleton_value").draws == [7.25, 7.25]);
    auto zOut = fixedFit.complexColumn("z_out");
    assert(zOut.draws.length == 2 && zOut.draws[0] == fixedData.z);
    auto warmZ = fixedFit.complexColumn("z_out", DrawPhase.warmup);
    assert(warmZ.draws.empty && warmZ.byChain.length == 1 && warmZ.byChain[0].empty);
    assert(fixedFit.column("z_out.real").draws == [7.5, 7.5]);
    assert(fixedFit.column("z_out.imag").draws == [-8.25, -8.25]);
    foreach (i, row; fixedData.Z)
        foreach (j, element; row)
        {
            auto label = "Z_out." ~ (i + 1).to!string ~ "." ~ (j + 1).to!string;
            auto values = fixedFit.complexColumn(label).byChain[0];
            assert(values.length == 2 && values[0] == element && values[1] == element);
            assert(fixedFit.column(label ~ ".real").draws == [element.re, element.re]);
            assert(fixedFit.column(label ~ ".imag").draws == [element.im, element.im]);
        }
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
    // The empty vector emits no columns. The scalar retains its original slot.
    import std.exception : assertThrown;
    assertThrown!CsvException(fixedFit.variable("sparse_out:1"));
    auto secondSlot = fixedFit.variable!0("sparse_out:2");
    assert(secondSlot.draws is fixedFit.column("sparse_out:2").draws);
    assert(secondSlot.draws == [7.25, 7.25]);
    auto member = fixedFit.variable!2("t_out:2:1");
    assert(member.shape == [1, 2, 2, 3]);
    assert(member.storage == fixedFit.variable("m").storage);
    assert(member.element(1, 2).draws is fixedFit.column("t_out:2:1.2.3").draws);
    assert(fixedFit.complexColumn("t_out:2:2").draws[0] == fixedData.z);
    auto subset = readSampleFit([fixedCsv], ["t_out:2:1.*", "records_out.2:2.*"], []);
    assert(subset.variable("t_out:2:1").storage == member.storage);
    auto record = subset.variable!1("records_out.2:2");
    assert(record.shape == [1, 2, 3] && record.at(0)[2] == 23.25);
    auto importedFixedFit = readSampleFit(fixedCsv);
    auto selected = readSampleFit([fixedCsv], ["A.1.1.1", "m"]);
    assert(selected.column("A.1.1.1").draws == importedFixedFit.column("A.1.1.1").draws);
    assert(selected.variable("m").storage == importedFixedFit.variable("m").storage);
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
                auto pooled = allMatrices.element(g, r, c).draws;
                assert(pooled == trace);
                assert(pooled is importedFixedFit.chain(0).column(label));
                assert(warmA.series(g, r, c).length == 0);
            }
    auto files = runSample(model.executable, input, root, o);
    checkSummary(stan, [files.chains[0].csv, files.chains[1].csv], root);
    auto reopened = readSampleFit(files.chains[1].csv, files.chains[0].csv);
    checkGeneratedQuantities(stan, fit, transient, modeCsv, adviCsv, root, args.length == 3 ? o.outputDir : null);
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

private void checkGeneratedQuantities(CmdStan stan, SampleFit fit, SampleFit transient,
                                      string modeCsv, string[] adviCsv, string root, string referenceParent)
{
    import std.exception : collectException;
    import std.math : abs;
    struct Prediction { int trials; }
    auto source = buildPath(dirName(__FILE_FULL_PATH__), "..", "..", "examples", "predict", "predict.stan");
    auto model = stan.compile(source);
    scope (exit) model.close();
    GeneratedQuantitiesOptions options;
    options.firstId = 7;
    options.run.seed = uint.max;
    auto unavailable = collectException!InferenceException(model.generateQuantities(Prediction(20), transient, options));
    assert(unavailable !is null && unavailable.msg.canFind("SampleOptions.outputDir"));
    assert(fit.csvPaths.length == 2);
    auto reversed = readSampleFit(fit.csvPaths[1], fit.csvPaths[0]);
    options.run.outputDir = buildPath(referenceParent.length ? referenceParent : root, "predictions, retained");
    auto diagnosticsOnly = readSampleFit(reversed.csvPaths, [], ["divergent__", "energy*"]);
    assert(diagnosticsOnly.variableNames.length == 0);
    assert(diagnosticsOnly.samplerColumnNames == ["divergent__", "energy__"]);
    assert(diagnosticsOnly.samplerDiagnostics().totalDivergences == reversed.samplerDiagnostics().totalDivergences);
    auto prediction = model.generateQuantities(Prediction(20), diagnosticsOnly, options);
    auto imported = readGeneratedQuantities(prediction.artifacts.csvFiles);
    options.run.outputDir = null;
    auto repeat = model.generateQuantities(Prediction(20), reversed.csvPaths, options);
    assert(!repeat.artifacts.directory.length && prediction.groups.length == 2);
    foreach (i, group; prediction.groups)
    {
        if (referenceParent.length)
            copy(prediction.artifacts.csvFiles[i], buildPath(referenceParent, "prediction-" ~ i.to!string ~ ".csv"));
        auto theta = reversed.chain(i).column("theta");
        auto argv = prediction.artifacts.processes[i].argv;
        assert(argv.canFind("id=" ~ (7 + i).to!string));
        assert(argv.canFind(i == 0 ? "seed=4294967295" : "seed=0"));
        assert(group.columnNames == ["expected_successes", "successes"] && group.rowCount == theta.length);
        foreach (j, expected; group.column("expected_successes"))
            assert(abs(expected - 20 * theta[j]) < 1e-12);
        assert(repeat.groups[i].column("successes") == group.column("successes"));
        assert(imported.groups[i].column("successes") == group.column("successes"));
    }
    // Reuse an optimizer CSV with several saved iterations. Only the final mode is an input.
    auto input = JsonFile(buildPath(root, "prediction data.json"));
    writeStanJson(input.path, Prediction(20));
    auto fromMode = runGenerateQuantities(model.executable, input, [modeCsv], root, options);
    assert(fromMode.drawCounts == [1]);
    auto modeGroup = readGeneratedQuantities(fromMode.csvFiles).groups[0];
    assert(modeGroup.rowCount == 1);
    assert(abs(modeGroup.column("expected_successes")[0] - 20 * readOptimization(modeCsv).estimate("theta")) < 1e-12);
    if (referenceParent.length)
        copy(fromMode.csvFiles[0], buildPath(referenceParent, "mode-prediction.csv"));
    // ADVI has a separate location before the draws. Predict once for each draw.
    auto fromAdvi = runGenerateQuantities(model.executable, input, adviCsv, root, options);
    assert(fromAdvi.drawCounts == [7, 7]);
    auto reopened = readGeneratedQuantities(fromAdvi.csvFiles);
    foreach (i, path; adviCsv)
    {
        auto fitAdvi = readVariational(path);
        auto theta = fitAdvi.draws.column("theta");
        auto expected = reopened.groups[i].column("expected_successes");
        assert(expected.length == theta.length);
        foreach (j, value; expected)
            assert(abs(value - 20 * theta[j]) < 1e-12);
        if (referenceParent.length)
            copy(fromAdvi.csvFiles[i], buildPath(referenceParent, fitAdvi.algorithm.to!string, "prediction.csv"));
    }
}
