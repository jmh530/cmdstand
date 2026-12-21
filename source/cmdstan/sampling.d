/// File-oriented sampling and in-memory fits.
module cmdstan.sampling;

public import cmdstan.hmc : AdaptOptions, HmcOptions, Metric, Sampler;
import cmdstan.hmc : prepareMetrics, realArg, samplerArgs, validateHmc;
import cmdstan.csv : ChainDraws, readChain;
import cmdstan.internal.workspace : fullPath, newDirectory, removeArtifactDirectory;
import cmdstan.json : JsonFile, writeStanJson;
import core.atomic : atomicLoad, atomicStore;
import core.thread : Thread;
import core.time : Duration, MonoTime, msecs;
import std.conv : to;
import std.exception : enforce, basicExceptionCtors;
import std.file : exists, isFile, mkdir, rmdirRecurse;
import std.path : buildPath;
import std.process : Pid, ProcessException, spawnProcess, wait, kill, Config;
import std.random : uniform;
import std.stdio : File, stdin;
import std.traits : isArray, Unqual;
import std.typecons : Nullable;

/// Sampling option, process or result-validation failure. Inspect `chains` for available
/// process states and log paths. Errors raised before supervision can have no chain reports.
class SamplingException : Exception
{
    /// Requested chains in launch order, including those still queued on failure.
    /// When decoding a completed run fails, process states and exit codes
    /// describe the children, and their output and log paths remain available.
    ChainRun[] chains;
    mixin basicExceptionCtors;
}

/// Cooperative cancellation flag shared with the supervising thread.
final class Cancellation
{
    private shared bool requested;
    /// Returns: Marks this token cancelled for all current and future calls.
    void cancel() @safe nothrow { requested.atomicStore(true); }
    /// Returns: Whether cancellation has been requested.
    @property bool cancelled() @safe nothrow { return requested.atomicLoad; }
}

/// Settings shared by file-oriented and in-memory sampling.
struct SampleOptions
{
    /// Number of chains and maximum number of concurrent chain processes.
    uint chains = 1, parallelChains = 1;
    /// Warmup and sampling iterations per chain, and the interval between saved draws.
    uint warmup = 1_000, samples = 1_000, thin = 1;
    uint seed; /// Zero selects one random positive seed for the run.
    /// Whether to retain warmup draws and whether to initialize at zero on the unconstrained scale.
    bool saveWarmup, zeroInit;
    string outputDir; /// Optional parent for persistent high-level runs.
    /// Optional cancellation token shared with the supervisor.
    Cancellation cancellation;
    /// Maximum threads per chain process, from 1 (default) to int.max.
    /// Values above one require a model compiled with Stan thread support.
    uint threadsPerChain = 1;
    /// Optional distinct CmdStan chain IDs in launch order, from 0 to int.max.
    /// An empty list uses 1 through chains.
    uint[] chainIds;
    /// Optional radius of random initialization on the unconstrained scale.
    /// Zero initializes all parameters at zero. Mutually exclusive with zeroInit and initial files.
    Nullable!double initRadius;
    /// Sampling algorithm. CmdStan's default uses adaptive NUTS.
    Sampler sampler;
    /// HMC tuning parameters. Leave empty for fixed-parameter sampling.
    HmcOptions hmc;
    /// Output significant digits, from 0 to 18, or -1 for the platform default.
    int sigFigs = 17;
    /// CmdStan iteration reporting interval written to each chain's stdout log. Zero disables it.
    uint refresh;
    /// Maximum wall time for all chains, including queuing, from the start of process
    /// supervision. Zero disables the timeout. A timeout stops and reaps active chains.
    Duration timeout;
    /// Optional callback on the supervising thread. Set refresh to a positive
    /// number to include iteration reports. Return promptly to allow supervision.
    void delegate(SampleProgress) onProgress;
}

/// State of a requested chain process, from queuing through termination.
enum ChainState { queued, running, succeeded, failed, cancelled }

/// Source of a progress notification.
enum SampleMessage { state, stdout, stderr }

/// Notification for one chain. Output arrives as ordered byte chunks within each
/// stream; chunks may split lines or UTF-8 characters. The text remains valid
/// after the callback. State notifications have empty text. On failure the
/// exception contains the authoritative final states, including queued siblings.
struct SampleProgress
{
    /// CmdStan ID of the chain producing this event.
    uint chainId;
    /// Observed process state at the time of the notification.
    ChainState state;
    /// State change or log stream that produced the event.
    SampleMessage source;
    /// Log bytes for stdout or stderr events, empty for state changes.
    string text;
    /// Wall time since this chain was launched, including polling latency.
    Duration elapsed;
}

/// Execution report for one requested chain. Queued chains have no command or log paths.
struct ChainRun
{
    /// Requested CmdStan chain ID.
    uint id;
    /// Last observed process state.
    ChainState state;
    /// Recorded child exit status. Check the process state to establish success.
    int exitCode;
    /// Paths assigned during launch preparation. Files can be absent after a failed launch.
    string csv, stdoutLog, stderrLog;
    /// Executable and argument vector prepared for the child.
    string[] argv;
    /// Adapted metric JSON when saveMetric is requested, otherwise empty.
    string metricFile;
    /// Observed process wall time, zero for chains that did not start.
    Duration elapsed;
    private MonoTime started;
}

/// File-oriented sampling result. The caller owns the retained directory and its contents.
struct SampleRun
{
    /// Parent of the individual chain directories.
    string directory;
    /// Seed shared by the chains of this run.
    uint seed;
    /// Process reports in requested chain order.
    ChainRun[] chains;
}

/++ Params:
        executable = Existing compiled model.
        data = Existing Stan JSON file, owned by the caller.
        outputDir = Parent directory for a new retained run directory.
        options = Sampling configuration. By default chain IDs start at one.
    Returns: Artifact paths and process metadata for all chains in launch order.
    Throws: SamplingException for invalid options, cancellation, or child failure.
+/
SampleRun runSample(string executable, JsonFile data, string outputDir, SampleOptions options = SampleOptions.init)
{
    return runFiles(executable, data, outputDir, options, null);
}

/++ Params:
        I = JsonFile or an array of JsonFile values.
        executable = Existing compiled model.
        data = Caller-owned Stan data file.
        outputDir = Parent directory for a new retained run.
        options = Sampling configuration. Leave zeroInit false and initRadius unset.
        initial = One file shared across chains, or exactly one file per chain
            in launch order. Names must end in .json. Relative paths start at
            the caller's working directory.
    Returns: Retained artifacts and process metadata in launch order.
    Throws: SamplingException for invalid options, missing files, cancellation
        or a failed child. The caller retains ownership of all input files.
+/
SampleRun runSample(I)(string executable, JsonFile data, string outputDir, SampleOptions options,
                       auto ref const I initial)
    if (is(Unqual!I == JsonFile) || (isArray!I && is(Unqual!(typeof(initial[0])) == JsonFile)))
{
    return runFiles(executable, data, outputDir, options, initialPaths(initial, options, null));
}

private SampleRun runFiles(string executable, JsonFile data, string outputDir, SampleOptions options,
                           string[] paths)
{
    enforce!SamplingException(outputDir.length, "A retained output directory is required");
    validate(executable, data, options);
    return executeChains(fullPath(executable), fullPath(data.path), newDirectory(outputDir, "run-"), options, paths);
}

private string[] initialPaths(I)(auto ref const I initial, SampleOptions o, string directory)
{
    enforce!SamplingException(!o.zeroInit && o.initRadius.isNull,
                              "Explicit initialization conflicts with zeroInit or initRadius");
    static if (isArray!I)
    {
        enforce!SamplingException(initial.length == o.chains, "Expected one initialization per chain");
        auto paths = new string[initial.length];
        foreach (i, ref value; initial)
            paths[i] = initialFile(value, directory, i + 1);
        return paths;
    }
    else return [initialFile(initial, directory, 0)];
}

private string initialFile(I)(auto ref const I value, string directory, size_t id)
{
    static if (is(Unqual!I == JsonFile))
    {
        import std.path : absolutePath;
        import std.algorithm : endsWith;
        auto path = absolutePath(value.path);
        enforce!SamplingException(path.length && exists(path) && isFile(path), "Missing initialization file " ~ path);
        enforce!SamplingException(path.endsWith(".json"), "Initialization file must end in .json: " ~ path);
        return path;
    }
    else
    {
        auto path = buildPath(directory, id ? "init-" ~ id.to!string ~ ".json" : "init.json");
        writeStanJson(path, value);
        return path;
    }
}

private void validate(string exe, JsonFile data, SampleOptions o)
{
    enforce!SamplingException(exists(exe) && isFile(exe), "Missing model executable " ~ exe);
    enforce!SamplingException(exists(data.path) && isFile(data.path), "Missing JSON data " ~ data.path);
    enforce!SamplingException(o.chains && o.parallelChains && o.samples && o.thin,
                              "chains, parallelChains, samples and thin must be positive");
    enforce!SamplingException(o.threadsPerChain > 0 && o.threadsPerChain <= int.max,
                              "threadsPerChain must be between 1 and int.max");
    enforce!SamplingException(o.chains <= int.max && o.samples <= int.max &&
                              o.warmup <= int.max && o.thin <= int.max, "Counts exceed CmdStan integer range");
    if (o.chainIds.length)
    {
        enforce!SamplingException(o.chainIds.length == o.chains, "Expected one ID per chain");
        bool[uint] seen;
        foreach (id; o.chainIds)
        {
            enforce!SamplingException(id <= int.max && id !in seen, "Expected distinct nonnegative CmdStan chain IDs");
            seen[id] = true;
        }
    }
    import std.math : isFinite;
    enforce!SamplingException(o.initRadius.isNull || (!o.zeroInit && o.initRadius.get >= 0 &&
        o.initRadius.get.isFinite), "initRadius must be finite, nonnegative, and used without zeroInit");
    enforce!SamplingException(o.sigFigs >= -1 && o.sigFigs <= 18, "sigFigs must be between -1 and 18");
    enforce!SamplingException(o.refresh <= int.max, "refresh exceeds CmdStan integer range");
    enforce!SamplingException(o.timeout >= Duration.zero, "timeout cannot be negative");
    validateHmc(o.sampler, o.hmc, o.chains, o.warmup);
}

private string[] command(string exe, string data, SampleOptions o, uint id, uint seed,
                         string[] paths, size_t index)
{
    auto args = [exe, "sample", "num_samples=" ~ o.samples.to!string,
                 "num_warmup=" ~ o.warmup.to!string, "thin=" ~ o.thin.to!string,
                 o.saveWarmup ? "save_warmup=1" : "save_warmup=0"];
    args ~= samplerArgs(o.sampler, o.hmc, index);
    args ~= ["id=" ~ id.to!string, "random", "seed=" ~ seed.to!string, "data", "file=" ~ data];
    if (o.zeroInit) args ~= "init=0";
    if (!o.initRadius.isNull) args ~= "init=" ~ realArg(o.initRadius.get);
    if (o.threadsPerChain > 1) args ~= "num_threads=" ~ o.threadsPerChain.to!string;
    if (paths.length) args ~= "init=" ~ paths[paths.length == 1 ? 0 : index];
    // CmdStan splits output names at commas. Each child already runs in its chain directory.
    return args ~ ["output", "file=draws.csv", "sig_figs=" ~ o.sigFigs.to!string,
                   "refresh=" ~ o.refresh.to!string, "save_cmdstan_config=1"];
}

version (Windows)
{
    // Wait for the process handle to signal, even if an exit code is available earlier.
    private auto pollChild(Pid child)
    {
        import std.process : waitTimeout;
        return waitTimeout(child, 0.msecs);
    }
}
else private import std.process : pollChild = tryWait;

private struct LogOffsets { ulong stdout, stderr; }

// Take independent snapshots from the spool files. Active children never wait
// for the callback to drain a pipe. Bound work on each live poll for fairness.
private void reportLog(scope void delegate(SampleProgress) notify, const ref ChainRun chain,
                       SampleMessage source, string path, ref ulong offset, bool finished)
{
    import std.algorithm : min;
    import std.file : getSize;
    auto end = getSize(path);
    if (end <= offset) return;
    if (!finished) end = offset + min(end - offset, 64 * 1024UL);
    auto log = File(path, "rb");
    log.seek(cast(long)offset);
    ubyte[8192] buffer = void;
    while (offset < end)
    {
        auto bytes = log.rawRead(buffer[0 .. cast(size_t) min(end - offset, buffer.length)]);
        if (!bytes.length) break;
        offset += bytes.length;
        notify(SampleProgress(chain.id, chain.state, source, cast(string)bytes.idup, chain.elapsed));
    }
}

private SampleRun executeChains(string exe, string data, string directory, SampleOptions o, string[] paths)
{
    SampleRun run;
    run.directory = directory;
    run.seed = o.seed ? o.seed : uniform!"[]"(1u, uint.max);
    run.chains.length = o.chains;
    foreach (i, ref c; run.chains) c.id = o.chainIds.length ? o.chainIds[i] : cast(uint)i + 1;
    Pid[] children = new Pid[o.chains];
    auto started = MonoTime.currTime;
    auto nextUpdate = started;
    LogOffsets[] offsets;
    if (o.onProgress !is null) offsets.length = o.chains;
    size_t next, active;
    void checkDeadline()
    {
        enforce!SamplingException(o.cancellation is null || !o.cancellation.cancelled, "Sampling cancelled");
        enforce!SamplingException(o.timeout == Duration.zero || MonoTime.currTime - started < o.timeout,
                                  "Sampling timed out");
    }
    void notifyProgress(SampleProgress event)
    {
        o.onProgress(event);
        checkDeadline();
    }
    scope (failure) foreach (i, child; children)
    {
        if (child is null) continue;
        finishChild(child, run.chains[i]);
        run.chains[i].elapsed = MonoTime.currTime - run.chains[i].started;
    }
    try
    {
        o.hmc.metricFiles = prepareMetrics(o.hmc, directory);
        while (next < o.chains || active)
        {
            checkDeadline();
            while (next < o.chains && active < o.parallelChains)
            {
                auto c = &run.chains[next];
                c.state = ChainState.failed; // Until spawn succeeds.
                auto cwd = buildPath(directory, "chain-" ~ c.id.to!string);
                mkdir(cwd);
                c.csv = buildPath(cwd, "draws.csv");
                c.stdoutLog = buildPath(cwd, "stdout.log");
                c.stderrLog = buildPath(cwd, "stderr.log");
                c.argv = command(exe, data, o, c.id, run.seed, paths, next);
                if (o.hmc.adapt.saveMetric) c.metricFile = buildPath(cwd, "draws_metric.json");
                auto outFile = File(c.stdoutLog, "wb");
                auto errFile = File(c.stderrLog, "wb");
                children[next] = spawnProcess(c.argv, stdin, outFile, errFile,
                                              ["STAN_NUM_THREADS": o.threadsPerChain.to!string], Config.none, cwd);
                c.started = MonoTime.currTime;
                c.state = ChainState.running;
                ++active;
                ++next;
                if (o.onProgress !is null)
                    o.onProgress(SampleProgress(c.id, c.state));
                checkDeadline();
            }
            auto now = MonoTime.currTime;
            bool report = o.onProgress !is null && now >= nextUpdate;
            if (report) nextUpdate = now + 100.msecs;
            foreach (i, ref child; children[0 .. next])
            {
                if (child is null) continue;
                auto status = pollChild(child);
                auto c = &run.chains[i];
                if (!status.terminated && !report) continue;
                c.elapsed = now - c.started;
                if (status.terminated)
                {
                    child = null;
                    --active;
                    c.exitCode = status.status;
                    c.state = status.status ? ChainState.failed : ChainState.succeeded;
                }
                if (o.onProgress !is null)
                {
                    reportLog(&notifyProgress, *c, SampleMessage.stdout, c.stdoutLog, offsets[i].stdout, status.terminated);
                    reportLog(&notifyProgress, *c, SampleMessage.stderr, c.stderrLog, offsets[i].stderr, status.terminated);
                    if (status.terminated)
                        notifyProgress(SampleProgress(c.id, c.state, SampleMessage.state, "", c.elapsed));
                }
                if (!status.terminated) continue;
                enforce!SamplingException(status.status == 0, "Chain " ~ c.id.to!string ~
                    " exited with code " ~ status.status.to!string ~ "\n" ~ tail(c.stderrLog) ~ tail(c.stdoutLog));
            }
            if (active) Thread.sleep(10.msecs);
        }
    }
    catch (Exception failure)
    {
        auto error = new SamplingException(failure.msg ~ "\nRun directory: " ~ directory);
        error.chains = run.chains;
        throw error;
    }
    return run;
}

package void finishChild(Pid child, ref ChainRun chain)
{
    auto status = pollChild(child);
    chain.exitCode = status.status;
    bool stopped;
    if (!status.terminated)
    {
        version (Windows)
        {
            enum stopCode = 0x434D44;
            enum stoppedStatus = stopCode;
        }
        else
        {
            import core.sys.posix.signal : SIGKILL;
            enum stopCode = SIGKILL;
            enum stoppedStatus = -SIGKILL;
        }
        try
        {
            kill(child, stopCode);
            stopped = true;
        }
        catch (ProcessException) { /* The child may have exited since the poll. */ }
        chain.exitCode = wait(child);
        stopped = stopped && chain.exitCode == stoppedStatus;
    }
    if (stopped) chain.state = ChainState.cancelled;
    else chain.state = chain.exitCode ? ChainState.failed : ChainState.succeeded;
}

package string tail(string path)
{
    import std.algorithm : min;
    auto f = File(path, "rb");
    auto n = min(f.size, 4096);
    f.seek(cast(long)(f.size - n));
    return cast(string) f.rawRead(new ubyte[cast(size_t)n]);
}

/// Validated draws in D-owned storage. Views keep the data alive after closing the model
/// or removing the CSV files. Keep the files listed by `csvPaths` for operations that
/// reread them, including standalone generated quantities.
struct SampleFit
{
    private ChainDraws[] draws;
    private string[] sourceFiles;
    /// Returns: Borrowed CSV paths in fit order for retained or imported draws.
    /// Transient fits have an empty list. Callers keep files available and
    /// unchanged when using them for a later CmdStan operation.
    @property const(string)[] csvPaths() const @safe pure nothrow { return sourceFiles; }
    /// Common seed. Zero also denotes missing or differing seeds in an imported fit.
    uint seed;
    /// Retained run metadata, empty for a transient run or an imported fit.
    SampleRun artifacts;

    /// Returns: Number of validated chains.
    @property size_t chainCount() const @safe pure nothrow { return draws.length; }

    /++ Params:
            index = Zero-based index in launch order or, for imports, input file order.
        Returns: Owned chain descriptor sharing the fit's numerical storage.
        Throws: RangeError if index is out of bounds.
    +/
    const(ChainDraws) chain(size_t index) const @safe { return draws[index]; }

    private struct Selection
    {
        const(string)[] variables, samplerColumns, header;
        size_t[] destinations;
    }

    private ChainDraws readNext(string path, size_t total, Selection* selection = null)
    {
        auto file = File(path, "rb");
        return readChain(file, path, file.size, (ref ChainDraws next) {
            if (!draws.length)
            {
                if (selection)
                {
                    selection.header = next.columnNames;
                    selection.destinations = next.selectColumns(selection.variables, selection.samplerColumns);
                }
                next.reserve(total);
            }
            else
            {
                ref first = draws[0];
                auto expected = selection ? selection.header : first.columnNames;
                enforce!SamplingException(expected == next.columnNames &&
                    first.sampleCount == next.sampleCount && first.warmupCount == next.warmupCount,
                    "Inconsistent chain dimensions or columns in " ~ path);
                next.share(first, draws.length);
            }
            return selection ? selection.destinations : null;
        });
    }
}

/++ Params:
        csvPaths = One or more caller-owned sampling CSV paths in the desired
            chain order. For multiple files, model names must be present and
            individual chain IDs (including zero) must be present and distinct.
            Native multi-chain files must be identifiable by their output names.
    Returns: An in-memory fit owning the decoded sampling and warmup draws.
        A common recorded seed is exposed through seed, otherwise seed is zero.
        The caller owns the input files. In-memory analysis can continue after
        removing them. Keep them at their original paths for generated quantities.
    Throws: SamplingException for empty input, an empty path, invalid seed metadata, or
        incompatible chains. CsvException or an I/O exception for invalid
        or unreadable sampling CSVs.
+/
SampleFit readSampleFit(const(string)[] csvPaths...)
{
    return importSampleFit(csvPaths, null);
}

///
unittest
{
    auto fit = readSampleFit("tests/fixtures/matrix.csv");
    assert(fit.chainCount == 1 && fit.chain(0).chainId == 7);
    assert(fit.chain(0).variable("m").series(1, 2) == [23, 123]);
}

/++ Params:
        csvPaths = Sampling CSVs in fit order, one path per chain.
        variables = Model base names or exact CSV labels with one-based indices.
            This group includes the log density lp__.
            A single * matches any sequence within a full label. Use ["*"] for
            all model columns or [] for none.
        samplerColumns = Diagnostic labels ending in __, excluding lp__. The same wildcard
            rules apply. Defaults to all such columns. Pass [] to omit them.
    Returns: A fit owning the selected sampling and warmup draws in header order.
        The reader validates every field and retains the original file paths.
        Use column for individual coefficients. A dense tuple member requires
        all its own coefficients, even when other members are omitted.
    Throws: CsvException for invalid selectors, an empty output header or malformed
        CSV. SamplingException for an empty path list, empty path or incompatible chains.
        File errors propagate from Phobos.
+/
SampleFit readSampleFit(const(string)[] csvPaths, const(string)[] variables,
                        const(string)[] samplerColumns = ["*"])
{
    auto selection = SampleFit.Selection(variables, samplerColumns);
    return importSampleFit(csvPaths, &selection);
}

///
unittest
{
    import cmdstan.posterior : column;
    auto fit = readSampleFit(["tests/fixtures/matrix.csv"], ["m.2.3"]);
    assert(fit.chain(0).columnNames == ["m.2.3"]);
    assert(fit.column("m.2.3").draws == [23, 123]);
}

/++ Params:
        csvPath = Path to one sampling CSV.
        variables = Model names, exact CSV labels or single-star patterns.
            Use ["*"] for all model draws, including lp__, or [] for none.
        samplerColumns = Diagnostic labels or single-star patterns. Defaults
            to all sampler diagnostics. Pass [] to omit them.
    Returns: A single-chain fit owning the selected sampling and warmup draws
        in header order, equivalent to passing an array containing csvPath.
    Throws: SamplingException for an empty path or invalid seed metadata.
        CsvException for invalid selectors, no retained columns or malformed
        CSV. File errors propagate from Phobos.
+/
SampleFit readSampleFit(string csvPath, const(string)[] variables,
                        const(string)[] samplerColumns = ["*"])
{
    return readSampleFit([csvPath], variables, samplerColumns);
}

///
unittest
{
    import cmdstan.posterior : samplerColumnNames, variableNames;
    auto path = "tests/fixtures/bernoulli-2.39.0.csv";
    auto diagnostics = readSampleFit(path, []);
    assert(diagnostics.chainCount == 1 && diagnostics.variableNames.length == 0);
    assert(diagnostics.chain(0).columnNames == readSampleFit([path], []).chain(0).columnNames);
    auto selected = readSampleFit(path, ["theta"], ["energy__"]);
    assert(selected.variableNames == ["theta"] && selected.samplerColumnNames == ["energy__"]);
}

unittest
{
    import std.exception : assertThrown;
    assertThrown!SamplingException(readSampleFit(""));
    assertThrown!SamplingException(readSampleFit("", ["theta"]));
    assertThrown!SamplingException(readSampleFit("tests/fixtures/bernoulli-2.39.0.csv", ""));
}

unittest
{
    import cmdstan.csv : CsvException;
    import cmdstan.posterior : column, variable, DrawPhase;
    import std.exception : assertThrown;
    import std.file : readText, write;
    import std.string : replace;

    auto directory = newDirectory(null, "selected-fit-");
    scope (exit) rmdirRecurse(directory);
    auto a = buildPath(directory, "a.csv");
    auto b = buildPath(directory, "b.csv");
    auto first = "# model = matrix_model\n# seed = 12\n" ~ readText("tests/fixtures/matrix.csv");
    auto second = first.replace("id = 7", "id = 2").replace("seed = 12", "seed = 14")
                       .replace("123", "456").replace("-23", "-56");
    write(a, first);
    write(b, second);
    const paths = [b, a];
    auto full = readSampleFit(paths);
    auto fit = readSampleFit(paths, ["m.2.3", "m.1.1", "m.2.3"]);
    assert(fit.csvPaths == paths && fit.seed == 0);
    assert(fit.chain(0).columnNames == ["m.1.1", "m.2.3"]);
    assert(fit.column("m.2.3").draws == [23, 456, 23, 123]);
    assert(fit.column("m.2.3", DrawPhase.warmup).draws == [-56, -23]);
    foreach (label; fit.chain(0).columnNames)
        foreach (phase; [DrawPhase.sampling, DrawPhase.warmup])
            assert(fit.column(label, phase).draws == full.column(label, phase).draws);
    assertThrown!CsvException(fit.column("m.1.2"));
    auto prefix = readSampleFit(paths, ["m.1.1"]);
    assertThrown!CsvException(prefix.variable("m"));
    assertThrown!CsvException(prefix.chain(1).variable("m"));
    assertThrown!CsvException(prefix.chain(1).warmupVariable("m"));
    auto matrix = readSampleFit(paths, ["m", "m.1.1"]);
    assert(matrix.variable!2("m").storage == full.variable!2("m").storage);
    assert(readSampleFit(paths, ["lp__"], []).chain(0).columnNames == ["lp__"]);
    assert(readSampleFit(paths, ["*"], []).variable("m").storage == full.variable("m").storage);
    auto subset = readSampleFit(paths, ["m.*.2", "m.1.2"], []);
    assert(subset.chain(0).columnNames == ["m.1.2", "m.2.2"]);
    assert(subset.column("m.2.2").draws == full.column("m.2.2").draws);
    assertThrown!CsvException(subset.variable("m"));
    assertThrown!CsvException(readSampleFit(paths, [], []));
    assertThrown!CsvException(readSampleFit(paths, ["m**"]));
    assertThrown!CsvException(readSampleFit(paths, ["x*"]));
    assertThrown!CsvException(readSampleFit(paths, ["m"], ["energy__"]));
    assertThrown!CsvException(readSampleFit(paths, [], ["lp__"]));
    assertThrown!CsvException(readSampleFit(paths, ["missing"]));
    assertThrown!CsvException(readSampleFit(paths, ["m.1"]));
    write(a, first.replace("m.2.2", "other"));
    assertThrown!SamplingException(readSampleFit(paths, ["m.1.1"]));
    write(a, first.replace(",22,", ",bad,"));
    assertThrown!CsvException(readSampleFit(paths, ["m.1.1"]));
    write(a, first.replace(",22,", ","));
    assertThrown!CsvException(readSampleFit(paths, ["m.1.1"]));
    write(a, first.replace("lp__", "scalar"));
    assertThrown!CsvException(readSampleFit([a], []));
    // Dropping an unrelated column must not repair a noncontiguous source block.
    write(a, first.replace("lp__,m.1.1,m.2.1", "m.1.1,other,m.2.1"));
    assertThrown!CsvException(readSampleFit([a], ["m"]).variable("m"));
}

private SampleFit importSampleFit(const(string)[] csvPaths, SampleFit.Selection* selection)
{
    import std.conv : ConvException;
    enforce!SamplingException(csvPaths.length, "Expected at least one sampling CSV");
    SampleFit fit;
    bool[uint] seen;
    foreach (path; csvPaths)
    {
        enforce!SamplingException(path.length, "Expected a nonempty sampling CSV path");
        auto chain = fit.readNext(path, csvPaths.length, selection);
        if (chain.nativeChainCount > 1) chain.id = nativeChainId(chain, path);
        if (csvPaths.length > 1)
        {
            enforce!SamplingException(chain.layout.model.length, "Missing model name in " ~ path);
            enforce!SamplingException(chain.hasRecordedId && chain.chainId !in seen,
                                      "Missing or duplicate chain ID in " ~ path);
            seen[chain.chainId] = true;
            enforce!SamplingException(!fit.draws.length || chain.layout == fit.draws[0].layout,
                                      "Incompatible model or sampling configuration in " ~ path);
        }
        uint seed;
        if (chain.recordedSeed.length)
        {
            try { seed = chain.recordedSeed.to!uint; }
            catch (ConvException e) { throw new SamplingException("Invalid seed in " ~ path); }
        }
        if (!fit.draws.length) fit.seed = seed;
        else if (fit.seed != seed) fit.seed = 0;
        fit.draws ~= chain;
        fit.sourceFiles ~= fullPath(path);
    }
    return fit;
}

version (Windows) unittest
{
    import std.file : getcwd;
    import std.path : driveName;
    auto drive = driveName(getcwd());
    if (drive.length == 2 && drive[1] == ':')
    {
        auto fit = readSampleFit(drive ~ `tests\fixtures\matrix.csv`);
        assert(readSampleFit(fit.csvPaths).chain(0).chainId == fit.chain(0).chainId);
    }
}

unittest
{
    import cmdstan.csv : CsvException;
    import std.exception : assertThrown;
    import std.file : readText, remove, write;
    import std.string : replace;
    auto directory = newDirectory(null, "saved-fit-");
    scope (exit) rmdirRecurse(directory);
    auto a = buildPath(directory, "a.csv");
    auto b = buildPath(directory, "b.csv");
    auto fixture = "# model = matrix_model\n# seed = 12\n" ~ readText("tests/fixtures/matrix.csv");
    write(a, fixture);
    auto second = fixture.replace("id = 7", "id = 2");
    write(b, second);
    const paths = [b, a];
    auto fit = readSampleFit(paths);
    assert(fit.csvPaths == paths);
    assert(fit.chainCount == 2 && fit.chain(0).chainId == 2 && fit.chain(1).chainId == 7);
    assert(fit.seed == 12 && !fit.artifacts.directory.length);
    foreach (name; fit.chain(0).columnNames)
    {
        auto left = fit.chain(0).column(name);
        assert(left.ptr + left.length == fit.chain(1).column(name).ptr);
        auto warm = fit.chain(0).warmupColumn(name);
        assert(warm.ptr + warm.length == fit.chain(1).warmupColumn(name).ptr);
    }
    auto matrix = fit.chain(1).variable("m");
    assert(matrix.strides == [1, 4, 8]);
    assert(matrix.series(1, 2) is fit.chain(1).column("m.2.3"));
    assertThrown!CsvException(matrix.data);
    assertThrown!SamplingException(readSampleFit());
    assertThrown!SamplingException(readSampleFit(a, a));
    write(b, second.replace("id = 2", "id = 0"));
    assert(readSampleFit(b, a).chain(0).chainId == 0);
    assertThrown!SamplingException(readSampleFit(b, b));
    auto native = "# num_chains = 2\n# output\n# file = a.csv,b.csv\n" ~ fixture;
    write(a, native);
    write(b, native);
    assert(readSampleFit(b, a).chain(0).chainId == 8);
    assert(readSampleFit(a).chain(0).chainId == 7);
    assertThrown!SamplingException(readSampleFit(b, b));
    write(b, native.replace("a.csv,b.csv", "numbered.csv"));
    assertThrown!SamplingException(readSampleFit(b));
    write(a, fixture);
    foreach (bad; [second.replace("model = matrix_model", "model = other"),
                   second.replace("# model = matrix_model\n", ""),
                   second.replace("# id = 2", "# no recorded ID"), second.replace("num_samples = 3", "num_samples = 4"),
                   second.replace("lp__", "other"), second.replace("seed = 12", "seed = invalid")])
    {
        write(b, bad);
        assertThrown!SamplingException(readSampleFit(a, b));
    }
    foreach (other; [second.replace("seed = 12", "seed = 13"), second.replace("# seed = 12\n", "")])
    {
        write(b, other);
        assert(readSampleFit(a, b).seed == 0);
    }
    write(b, second ~ "0,1,2,3,4,5,6\n");
    assertThrown!CsvException(readSampleFit(a, b));
    remove(a);
    remove(b);
    assert(fit.chain(0).warmupVariable("m").series(1, 2) == [-23]);
}

// Native CmdStan writes the starting ID and output specification into every
// header. Resolve the file's position independently of the caller's ordering.
private uint nativeChainId(ref const ChainDraws chain, string path)
{
    import std.algorithm : filter;
    import std.conv : ConvException;
    import std.path : baseName, extension, filenameCmp, pathSplitter, stripExtension;
    import std.range : retro;
    import std.string : indexOf, lastIndexOf, replace, split;
    auto name = baseName(path);
    string output = chain.outputFile;
    auto start = chain.chainId;
    auto count = chain.nativeChainCount;
    auto invalid = "Cannot determine native chain ID for " ~ path;
    enforce!SamplingException(chain.hasRecordedId && output.length && count - 1 <= uint.max - start, invalid);

    if (output.indexOf(',') >= 0)
    {
        auto names = output.split(",");
        enforce!SamplingException(names.length == count, invalid);
        auto actual = fullPath(path);
        int pathScore(string recorded)
        {
            if (!extension(recorded).length) recorded ~= ".csv";
            if (filenameCmp(baseName(recorded), name) != 0) return 0;
            // Ignore redundant separators and ".". Keep ".." as a component:
            // a preceding directory can be a symlink. A unique basename is
            // sufficient if the original directory layout was lost.
            auto fromFile = actual.pathSplitter.retro.filter!(part => part != ".");
            auto fromHeader = recorded.pathSplitter.retro.filter!(part => part != ".");
            while (!fromFile.empty && !fromHeader.empty &&
                   filenameCmp(fromFile.front, fromHeader.front) == 0)
            {
                fromFile.popFront();
                fromHeader.popFront();
            }
            if (!fromHeader.empty) return 1;
            return fromFile.empty ? 3 : 2;
        }
        size_t match, matches;
        int best;
        foreach (i, recorded; names)
        {
            auto score = pathScore(recorded);
            version (Posix)
            {
                // Prefer a matching native path. A backslash is legal in any
                // POSIX component, but Windows headers can travel with a fit.
                if (score > 1) score += 2;
                else if (recorded.indexOf('\\') >= 0)
                {
                    import std.algorithm : max;
                    score = max(score, pathScore(recorded.replace("\\", "/")));
                }
            }
            if (score == 0) continue;
            if (score > best) { best = score; matches = 0; }
            if (score == best) { match = i; ++matches; }
        }
        enforce!SamplingException(matches == 1, invalid);
        return start + cast(uint) match;
    }

    version (Posix)
        if (name.indexOf('\\') < 0) output = output.replace("\\", "/");
    auto prefix = stripExtension(baseName(output)) ~ "_";
    auto suffix = extension(baseName(output));
    if (!suffix.length) suffix = ".csv";
    auto stem = stripExtension(name);
    auto separator = stem.lastIndexOf('_');
    enforce!SamplingException(separator >= 0, invalid);
    auto digits = stem[separator + 1 .. $];
    enforce!SamplingException(digits.length && filenameCmp(name, prefix ~ digits ~ suffix) == 0, invalid);
    uint id;
    try { id = digits.to!uint; }
    catch (ConvException e) { throw new SamplingException(invalid); }
    enforce!SamplingException(id >= start && id - start < count && digits == id.to!string, invalid);
    return id;
}

unittest
{
    import std.exception : assertThrown;
    import std.file : readText, write;
    auto directory = newDirectory(null, "native-chains-");
    scope (exit) rmdirRecurse(directory);
    auto left = buildPath(directory, "left");
    auto right = buildPath(directory, "right");
    mkdir(left);
    mkdir(right);
    auto a = buildPath(left, "draws.csv");
    auto b = buildPath(right, "draws.csv");
    auto fixture = readText("tests/fixtures/matrix.csv");
    auto header = "# model = matrix_model\n# num_chains = 2\n# output\n# file = ";
    auto native = header ~ "./left/draws.csv,./right/./draws.csv\n" ~ fixture;
    write(a, native);
    write(b, native);
    auto fit = readSampleFit(b, a);
    assert(fit.chain(0).chainId == 8 && fit.chain(1).chainId == 7);
    auto moved = buildPath(directory, "draws.csv");
    write(moved, native);
    assertThrown!SamplingException(readSampleFit(moved));

    version (Windows)
    {
        assert(readSampleFit(buildPath(left, "DRAWS.CSV")).chain(0).chainId == 7);
        auto numbered = buildPath(directory, "NUMBERED_8.CSV");
        write(numbered, header ~ "numbered.csv\n" ~ fixture);
        assert(readSampleFit(numbered).chain(0).chainId == 8);
    }
    version (Posix)
    {
        auto literal = buildPath(directory, `left\side`);
        mkdir(literal);
        auto c = buildPath(literal, "draws.csv");
        auto literalHeader = header ~ `./left\side/draws.csv,./right/draws.csv` ~ "\n" ~ fixture;
        write(c, literalHeader);
        write(b, literalHeader);
        assert(readSampleFit(c, b).chain(0).chainId == 7);
        write(a, header ~ `.\left\draws.csv,.\right\draws.csv` ~ "\n" ~ fixture);
        assert(readSampleFit(a).chain(0).chainId == 7);
    }
    write(a, header ~ "draws.csv,left/draws.csv\n" ~ fixture);
    assertThrown!SamplingException(readSampleFit(a));
    auto nested = buildPath(left, "nested");
    mkdir(nested);
    auto nestedCsv = buildPath(nested, "draws.csv");
    write(nestedCsv, header ~ "nested/draws.csv,left/nested/draws.csv\n" ~ fixture);
    assertThrown!SamplingException(readSampleFit(nestedCsv));
}

package SampleFit sampleData(T, I)(string exe, auto ref const T data, SampleOptions o,
                                  auto ref const I initial)
{
    enforce!SamplingException(!o.hmc.adapt.saveMetric || o.outputDir.length,
                              "Saving adapted metric files requires outputDir");
    auto directory = newDirectory(o.outputDir, "run-");
    JsonFile input;
    string[] paths;
    try
    {
        static if (is(T == JsonFile)) input = JsonFile(fullPath(data.path));
        else
        {
            input = JsonFile(buildPath(directory, "data.json"));
            writeStanJson(input.path, data);
        }
        validate(exe, input, o);
        static if (!is(I == typeof(null))) paths = initialPaths(initial, o, directory);
    }
    catch (Exception e) { rmdirRecurse(directory); throw e; }

    auto run = executeChains(exe, input.path, directory, o, paths);
    SampleFit fit;
    foreach (ref c; run.chains)
    {
        try
        {
            auto draws = fit.readNext(c.csv, run.chains.length);
            enforce!SamplingException(draws.hasRecordedId && draws.chainId == c.id &&
                draws.sampleCount == 1 + (o.samples - 1) / o.thin &&
                draws.warmupCount == (o.sampler != Sampler.fixedParam && o.saveWarmup && o.warmup ?
                                      1 + (o.warmup - 1) / o.thin : 0),
                "Unexpected chain ID or draw counts in " ~ c.csv);
            fit.draws ~= draws;
        }
        catch (Exception cause)
        {
            auto error = new SamplingException("Chain " ~ c.id.to!string ~ " output: " ~ cause.msg ~
                                               "\nRun directory: " ~ directory, cause);
            error.chains = run.chains;
            throw error;
        }
    }
    fit.seed = run.seed;
    if (o.outputDir.length)
    {
        fit.artifacts = run;
        foreach (ref child; run.chains) fit.sourceFiles ~= child.csv;
    }
    else removeArtifactDirectory(directory);
    return fit;
}
