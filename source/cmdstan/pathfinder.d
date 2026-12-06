/// Run single- or multi-path Pathfinder and read approximate posterior draws.
module cmdstan.pathfinder;

import cmdstan.csv : CsvException, MethodTable, readMethodCsv;
import cmdstan.inference;
import cmdstan.json : JsonFile;
import cmdstan.model : CompiledModel;
import std.algorithm : canFind, endsWith, startsWith;
import std.conv : ConvException, to;
import std.exception : enforce;
import std.math : isFinite;
import std.path : buildPath;
import std.stdio : File;
import std.string : strip;
import std.typecons : Nullable;

/// Unset controls delegate to CmdStan. The supported releases default to four paths.
struct PathfinderOptions
{
    /// Shared execution settings including the seed, output directory, timeout and start callback.
    InferenceOptions run;
    /// Number of independent paths, approximate draws per path, PSIS draws from
    /// their mixture, and Monte Carlo samples used to estimate each ELBO.
    Nullable!int numPaths, numDraws, numPsisDraws, numElboDraws;
    /// Positive L-BFGS iteration limit and correction history length.
    Nullable!int maxLbfgsIterations, historySize;
    /// Positive line-search scale and L-BFGS stopping tolerances.
    Nullable!double initAlpha, tolObj, tolRelObj, tolGrad, tolRelGrad, tolParam;
    /// Calculate the target log density and importance-resample multiple paths.
    /// Both default to true. Disabling either returns unresampled draws.
    Nullable!bool calculateLp, psisResample;
    /// Retain upstream per-path CSVs and optimization diagnostics. Requires retained output.
    bool saveSinglePaths;
    /// One existing initialization JSON file per path, in path-ID order. When
    /// numPaths is unset, select the file count. Exclusive with shared initialization.
    JsonFile[] initialPerPath;
}

/// Files for one requested path. A failed path may have empty or header-only
/// files. Check the run logs for warnings about paths that failed.
struct PathfinderPath
{
    /// CmdStan ID assigned to this path.
    uint id;
    /// Expected locations of this path's draws and JSON diagnostics.
    string csv, diagnostics;
}

/// Approximate draws with their recorded path IDs. Paths are optimization
/// trajectories. Rows of the resampled output can repeat a draw.
struct PathfinderResult
{
    /// Combined approximate draws. The path__ column identifies the originating path.
    MethodTable draws;
    /// Requested number of paths and first recorded CmdStan path ID.
    uint numPaths, firstId;
    /// True for importance-resampled multi-path output. Rows can repeat.
    bool resampled;
    /// Whether the run evaluated the target log density for approximate draws.
    bool calculateLp;
    /// Whether CmdStan enabled individual output via save_single_paths or diagnostic_file.
    bool savedSinglePaths;
    /// Number of completed paths. From CSV alone this is unknown when resampling
    /// omitted a requested ID. A complete matching stdout log resolves that case.
    Nullable!uint successfulPaths;
    /// Retained successful run; empty for imported or transient results.
    MethodRun artifacts;

    /++ Params:
            index = Zero-based path index in the requested run.
        Returns: Upstream paths to the CSV and JSON diagnostics for that path.
            A single path uses the primary CSV. The files belong to the caller.
            Their existence alone does not establish that the path succeeded.
        Throws: InferenceException for an invalid index or unavailable retained artifacts.
    +/
    PathfinderPath savedPath(size_t index) const
    {
        enforce!InferenceException(index < numPaths && savedSinglePaths && artifacts.directory.length,
                                  "Path artifacts require saved paths from a retained run");
        uint id = firstId + cast(uint)index;
        auto stem = buildPath(artifacts.directory, numPaths == 1 ? "output" : "output_path_" ~ id.to!string);
        return PathfinderPath(id, stem ~ ".csv", stem ~ ".json");
    }
}

private uint number(string[string] settings, string key, string path)
{
    try { return settings.get(key, "").to!uint; }
    catch (Exception e) { throw new CsvException(path ~ ": invalid " ~ key); }
}

// CmdStan writes path__ as a floating-point column using the CSV precision.
// All consecutive IDs through 10^precision are exact, including the endpoint.
private bool exactPathIds(uint first, uint paths, int precision)
{
    if (precision < -1 || precision > 18) return false;
    uint last = first + (paths - 1); // Callers validate the range first.
    if (paths == 1)
        while (last && last % 10 == 0) last /= 10;
    int digits = precision == -1 ? 6 : (precision == 0 ? 1 : precision);
    ulong limit = 1;
    foreach (_; 0 .. digits) limit *= 10;
    return last <= limit;
}

private void checkCsvPrecision(const string[string] settings, uint first, uint paths, string path)
{
    // Without a recorded precision only IDs exact at every precision are safe.
    int precision;
    try { precision = settings.get("sig_figs", "1").to!int; }
    catch (ConvException) { throw new CsvException(path ~ ": invalid sig_figs"); }
    enforce!CsvException(exactPathIds(first, paths, precision),
                         path ~ ": sig_figs cannot preserve all requested Pathfinder path IDs");
}

private bool flag(string[string] settings, string key, string path)
{
    auto s = settings.get(key, "");
    enforce!CsvException(["0", "1", "true", "false"].canFind(s), path ~ ": invalid " ~ key);
    return s == "1" || s == "true";
}

// The supported releases distinguish a multi-path primary file from a
// per-path file in the timing footer, even when both contain one path ID.
private void checkFooter(const(string)[] comments, bool multi, bool psis, string path)
{
    enforce!CsvException(comments.length == (psis ? 3 : 2) &&
        comments[0].startsWith("Elapsed Time: ") &&
        comments[0].endsWith(multi ? " seconds (Pathfinders)" : " seconds (Pathfinder)") &&
        (!psis || comments[1].endsWith(" seconds (PSIS)")) &&
        comments[$ - 1].endsWith(" seconds (Total)"),
        path ~ ": expected complete " ~ (multi ? "multi-path" : "individual path") ~ " timing footer");
}

private uint successfulPathCount(string stdoutLog, uint paths)
{
    // In both supported releases, a successful run with some failed paths
    // emits this exact summary. Individual path errors may be interleaved.
    auto suffix = " of the " ~ paths.to!string ~ " pathfinders succeeded.";
    enum prefix = "Only ";
    auto log = File(stdoutLog, "rb");
    foreach (raw; log.byLine())
    {
        auto line = raw.strip;
        if (!line.startsWith(prefix) || !line.endsWith(suffix) ||
            line.length <= prefix.length + suffix.length) continue;
        auto count = line[prefix.length .. $ - suffix.length];
        try
        {
            auto n = count.to!uint;
            if (n && n < paths) return n;
        }
        catch (ConvException) { continue; } // Unrelated model output.
    }
    return paths;
}

/++ Params:
        path = Caller-owned primary Pathfinder output CSV, including CmdStan's
            configuration and trailing timing comments.
        stdoutLog = Optional complete stdout log from the same run. Supplies the
            successful path count when resampling omits some path IDs. CmdStan
            and model print statements share stdout; avoid printing CmdStan's
            exact partial-success message when relying on this count.
    Returns: Owned approximate draws, path labels and resampling configuration.
        Unresampled multi-path output includes only the successful paths. In PSIS
        output, the absence of a path ID does not imply that its optimization failed.
    Throws: CsvException for invalid configuration, path IDs, incomplete draws or
        a logged partial failure during PSIS with individual path output enabled.
        File errors can propagate.
+/
PathfinderResult readPathfinder(string path, string stdoutLog = null)
{
    auto csv = readMethodCsv(path, "pathfinder");
    auto paths = number(csv.settings, "num_paths", path);
    auto first = number(csv.settings, "id", path);
    auto perPath = number(csv.settings, "num_draws", path);
    auto psis = number(csv.settings, "num_psis_draws", path);
    auto calc = flag(csv.settings, "calculate_lp", path);
    auto requestedPsis = flag(csv.settings, "psis_resample", path);
    auto save = flag(csv.settings, "save_single_paths", path);
    enforce!CsvException(paths && perPath && psis && paths - 1 <= uint.max - first,
                         path ~ ": invalid Pathfinder counts");
    checkCsvPrecision(csv.settings, first, paths, path);
    save = save || csv.settings.get("diagnostic_file", "").length != 0;
    bool resampled = paths > 1 && requestedPsis && calc;
    checkFooter(csv.comments, paths > 1, resampled, path);
    csv.table.column("lp__");
    csv.table.column("lp_approx__");
    size_t[uint] counts;
    foreach (value; csv.table.column("path__"))
    {
        enforce!CsvException(value >= first && value <= first + (paths - 1) && value == cast(uint)value,
                             path ~ ": invalid Pathfinder path ID");
        ++counts[cast(uint)value];
    }
    enforce!CsvException(csv.table.rowCount && (!resampled || csv.table.rowCount == psis),
                         path ~ ": incomplete combined Pathfinder output; inspect the path logs and files");
    if (!resampled)
        foreach (n; counts) enforce!CsvException(n == perPath, path ~ ": incomplete individual path");
    auto result = PathfinderResult(csv.table, paths, first, resampled, calc, save);
    if (!resampled || counts.length == paths) result.successfulPaths = cast(uint)counts.length;
    else if (stdoutLog.length)
    {
        auto completed = successfulPathCount(stdoutLog, paths);
        enforce!CsvException(completed >= counts.length,
                             path ~ ": path count differs from the supplied log");
        enforce!CsvException(!save || completed == paths,
                             path ~ ": cannot verify saved-path PSIS output after a path failure");
        result.successfulPaths = completed;
    }
    return result;
}

/++ Params:
        path = Caller-owned individual Pathfinder CSV, including its configuration
            and timing footer. A one-path run's primary CSV can also be used.
    Returns: Owned approximate draws from one successful path before resampling.
    Throws: CsvException for empty, malformed or incomplete path output or mixed path IDs.
        File errors can propagate.
+/
MethodTable readPathfinderPath(string path)
{
    auto csv = readMethodCsv(path, "pathfinder");
    checkFooter(csv.comments, false, false, path);
    auto ids = csv.table.column("path__");
    auto first = number(csv.settings, "id", path);
    auto paths = number(csv.settings, "num_paths", path);
    enforce!CsvException(paths && ids.length && ids.length == number(csv.settings, "num_draws", path) &&
                         paths - 1 <= uint.max - first, path ~ ": missing or incomplete Pathfinder path");
    checkCsvPrecision(csv.settings, first, paths, path);
    csv.table.column("lp__");
    csv.table.column("lp_approx__");
    enforce!CsvException(ids[0] >= first && ids[0] <= first + (paths - 1) && ids[0] == cast(uint)ids[0],
                         path ~ ": invalid path ID");
    foreach (id; ids[1 .. $]) enforce!CsvException(id == ids[0], path ~ ": mixed Pathfinder path IDs");
    return csv.table;
}

unittest
{
    import cmdstan.internal.workspace : newDirectory, removeArtifactDirectory;
    import std.exception : assertThrown;
    import std.file : write;
    import std.string : replace;
    auto dir = newDirectory(null, "pathfinder-table-");
    scope (exit) removeArtifactDirectory(dir);
    auto file = buildPath(dir, "out.csv");
    // Hand-authored: the first path failed and the two remaining rows belong to path 8.
    enum prefix = "# method = pathfinder\n# id = 7\n# num_paths = 2\n# num_draws = 2\n" ~
        "# num_psis_draws = 3\n# psis_resample = true\n# calculate_lp = false\n# save_single_paths = true\n";
    enum rows = "lp_approx__,lp__,path__,b\n-1,nan,8,0.5\n-2,-3,8,0.25\n";
    enum single = "# Elapsed Time: 0.1 seconds (Pathfinder)\n# 0.1 seconds (Total)\n";
    enum multi = "# Elapsed Time: 0.1 seconds (Pathfinders)\n# 0.1 seconds (Total)\n";
    enum psis = "# Elapsed Time: 0.1 seconds (Pathfinders)\n# 0.1 seconds (PSIS)\n# 0.2 seconds (Total)\n";
    write(file, prefix ~ rows ~ multi);
    auto result = readPathfinder(file);
    assert(!result.resampled && result.draws.column("b") == [0.5, 0.25]);
    assert(result.successfulPaths.get == 1);
    assertThrown!CsvException(readPathfinderPath(file));
    assertThrown!InferenceException(result.savedPath(0));
    auto rounded = prefix.replace("id = 7", "id = 10") ~ "# sig_figs = 1\n";
    auto roundedRows = rows.replace(",8,", ",10,");
    write(file, rounded ~ roundedRows ~ multi);
    assertThrown!CsvException(readPathfinder(file));
    write(file, rounded ~ roundedRows ~ single);
    assertThrown!CsvException(readPathfinderPath(file));
    write(file, rounded.replace("sig_figs = 1", "sig_figs = 2") ~ roundedRows ~ single);
    assert(readPathfinderPath(file).rowCount == 2);
    write(file, prefix ~ rows ~ single);
    assert(readPathfinderPath(file).rowCount == 2);
    assertThrown!CsvException(readPathfinder(file));
    foreach (bad; [rows.replace("nan,8", "nan,10"), rows.replace("nan,8", "nan,7"),
                   rows.replace("nan,8", "nan,7.5"), rows.replace("path__", "other__")])
    {
        write(file, prefix ~ bad ~ multi);
        assertThrown!CsvException(readPathfinder(file));
    }
    write(file, prefix ~ rows);
    assertThrown!CsvException(readPathfinder(file)); // Truncated exactly at a path boundary.
    auto resampling = prefix.replace("calculate_lp = false", "calculate_lp = true");
    write(file, resampling ~ rows ~ psis);
    assertThrown!CsvException(readPathfinder(file)); // num_psis_draws = 3.
    resampling = resampling.replace("num_psis_draws = 3", "num_psis_draws = 2");
    write(file, resampling ~ rows ~ psis);
    assert(readPathfinder(file).successfulPaths.isNull);
    assertThrown!CsvException(readPathfinderPath(file));
    auto log = buildPath(dir, "stdout.log");
    write(log, "Only 1 of the 2 pathfinders succeeded.\n");
    assertThrown!CsvException(readPathfinder(file, log)); // Partial saved-path PSIS.
    write(file, resampling.replace("save_single_paths = true", "save_single_paths = false") ~ rows ~ psis);
    assert(readPathfinder(file, log).successfulPaths.get == 1);
    auto diagnostic = resampling.replace("save_single_paths = true", "save_single_paths = false") ~
        "# diagnostic_file = path diagnostics.json\n";
    write(file, diagnostic ~ rows ~ psis);
    assert(readPathfinder(file).savedSinglePaths);
    assertThrown!CsvException(readPathfinder(file, log));
    write(file, diagnostic.replace("path diagnostics.json", " (Default)") ~ rows ~ psis);
    write(log, "Only some samples were selected.\n");
    assert(readPathfinder(file, log).successfulPaths.get == 2);
    // An unrelated model print cannot override conclusive CSV path labels.
    write(log, "Only 1 of the 2 pathfinders succeeded.\n");
    write(file, resampling ~ rows.replace("nan,8", "nan,7") ~ psis);
    assert(readPathfinder(file, log).successfulPaths.get == 2);
    write(file, prefix ~ rows ~ "-1,-1,7,0.5\n-1,-1,7,0.5\n" ~ multi);
    assert(readPathfinder(file, log).successfulPaths.get == 2);
}

private string[] arguments(PathfinderOptions o)
{
    auto args = ["pathfinder"];
    if (o.initialPerPath.length)
    {
        enforce!InferenceException(!o.run.initial.path.length && o.run.initRadius.isNull &&
            o.initialPerPath.length <= int.max && (o.numPaths.isNull || o.numPaths.get == o.initialPerPath.length),
            "Supply exactly one initialization per path or one shared initialization");
        o.numPaths = cast(int)o.initialPerPath.length;
    }
    void count(string name, Nullable!int value)
    {
        enforce!InferenceException(value.isNull || value.get > 0, name ~ " must be positive");
        addOption(args, name, value);
    }
    void positive(string name, Nullable!double value)
    {
        enforce!InferenceException(value.isNull || (value.get.isFinite && value.get > 0),
                                   name ~ " must be finite and positive");
        addOption(args, name, value);
    }
    count("num_paths", o.numPaths);
    // The supported versions default to four paths starting at ID 1.
    enforce!InferenceException(exactPathIds(1, cast(uint)o.numPaths.get(4), o.run.sigFigs),
                               "sigFigs cannot preserve all requested Pathfinder path IDs");
    count("num_draws", o.numDraws);
    count("num_psis_draws", o.numPsisDraws);
    count("num_elbo_draws", o.numElboDraws);
    count("max_lbfgs_iters", o.maxLbfgsIterations);
    count("history_size", o.historySize);
    positive("init_alpha", o.initAlpha);
    positive("tol_obj", o.tolObj);
    positive("tol_rel_obj", o.tolRelObj);
    positive("tol_grad", o.tolGrad);
    positive("tol_rel_grad", o.tolRelGrad);
    positive("tol_param", o.tolParam);
    addOption(args, "psis_resample", o.psisResample);
    addOption(args, "calculate_lp", o.calculateLp);
    if (o.saveSinglePaths)
    {
        enforce!InferenceException(o.run.outputDir.length, "Saving individual paths requires outputDir");
        args ~= "save_single_paths=1";
    }
    return args;
}

unittest
{
    import std.exception : assertThrown;
    PathfinderOptions o;
    assert(arguments(o) == ["pathfinder"]);
    o.run.sigFigs = 1;
    o.numPaths = 10;
    assert(arguments(o) == ["pathfinder", "num_paths=10"]);
    o.numPaths = 11;
    assertThrown!InferenceException(arguments(o));
    assert(exactPathIds(100, 1, 0) && !exactPathIds(101, 1, 0));
    assert(exactPathIds(1, 1_000_000, -1) && !exactPathIds(1, 1_000_001, -1));
    o.run.sigFigs = 17;
    o.numPaths = 2;
    o.numDraws = 5;
    o.calculateLp = false;
    assert(arguments(o) == ["pathfinder", "num_paths=2", "num_draws=5", "calculate_lp=0"]);
    o.maxLbfgsIterations = 0;
    assertThrown!InferenceException(arguments(o));
    o.maxLbfgsIterations = 20;
    o.numPsisDraws = 3;
    o.numElboDraws = 4;
    o.historySize = 5;
    o.initAlpha = 0.5;
    o.tolObj = 0.125;
    o.tolRelObj = 0.25;
    o.tolGrad = 0.5;
    o.tolRelGrad = 0.25;
    o.tolParam = 0.125;
    o.psisResample = false;
    o.saveSinglePaths = true;
    assertThrown!InferenceException(arguments(o));
    o.run.outputDir = ".";
    assert(arguments(o) == ["pathfinder", "num_paths=2", "num_draws=5", "num_psis_draws=3",
                            "num_elbo_draws=4", "max_lbfgs_iters=20", "history_size=5", "init_alpha=0.5",
                            "tol_obj=0.125", "tol_rel_obj=0.25", "tol_grad=0.5", "tol_rel_grad=0.25",
                            "tol_param=0.125", "psis_resample=0", "calculate_lp=0", "save_single_paths=1"]);
    o.initAlpha = double.infinity;
    assertThrown!InferenceException(arguments(o));
    o = PathfinderOptions.init;
    o.initialPerPath = [JsonFile("a.json"), JsonFile("b.json")];
    assert(arguments(o) == ["pathfinder", "num_paths=2"]);
    o.numPaths = 3;
    assertThrown!InferenceException(arguments(o));
    o.numPaths = 2;
    o.run.initRadius = 0.0;
    assertThrown!InferenceException(arguments(o));
}

/++ Params:
        executable = Compiled Stan model executable.
        data = Caller-owned Stan JSON input.
        outputDir = Parent for the retained run directory.
        options = Pathfinder settings. outputDir takes precedence over options.run.outputDir.
    Returns: Paths to the retained output and logs and the executed argument vector.
    Throws: InferenceException for invalid settings, cancellation, timeout, or process failure.
        File errors can propagate.
+/
MethodRun runPathfinder(string executable, JsonFile data, string outputDir, PathfinderOptions options = PathfinderOptions.init)
{
    enforce!InferenceException(outputDir.length, "A retained output directory is required");
    options.run.outputDir = outputDir;
    return executePathfinder(executable, data, options);
}

/++ Params:
        T = Native named data supported by writeStanJson, or JsonFile.
        model = Open compiled model.
        data = Model data or a borrowed file.
        options = Approximate draw, optimizer, thread and artifact settings.
    Returns: Owned approximate draws. Files are retained when options.run.outputDir is set.
    Throws: Exception for a closed model, invalid data or configuration, failed process or invalid output.
+/
PathfinderResult pathfinder(T)(CompiledModel model, auto ref const T data, PathfinderOptions options = PathfinderOptions.init)
{
    auto run = executePathfinder(model.executableForRun, data, options);
    auto read(string path) { return readPathfinder(path, run.stdoutLog); }
    return finishMethod!read(run, options.run.outputDir.length != 0);
}

private MethodRun executePathfinder(T)(string executable, auto ref const T data, PathfinderOptions options)
{
    import cmdstan.internal.workspace : copyFileContents;
    import std.array : join;
    import std.path : extension;
    auto args = arguments(options);
    auto files = options.initialPerPath;
    if (options.run.initial.path.length)
    {
        enforce!InferenceException(options.run.initRadius.isNull,
                                   "Supply either an initialization file or a radius");
        files = [options.run.initial];
        options.run.initial = JsonFile.init;
    }
    if (!files.length) return executeMethod(executable, data, args, options.run);

    // Multi-path CmdStan interprets commas as separators and looks for numbered
    // siblings before using a shared file. Supply exact private basenames.
    string[] stage(string directory)
    {
        string[] names;
        foreach (i, file; files)
        {
            auto path = inputPath(file.path);
            enforce!InferenceException(extension(path) == ".json", "Expected an initialization JSON file");
            auto name = "initial-" ~ i.to!string ~ ".json";
            copyFileContents(path, buildPath(directory, name));
            names ~= name;
        }
        return ["init=" ~ names.join(",")];
    }
    return executeMethod(executable, data, args, options.run, &stage);
}

unittest
{
    import cmdstan.internal.workspace : newDirectory, removeArtifactDirectory;
    import std.exception : collectException;
    import std.file : dirEntries, readText, SpanMode, write;
    import std.range : empty;

    auto root = newDirectory(null, "pf-init-");
    scope (exit) removeArtifactDirectory(root);
    auto init = buildPath(root, "init.json");
    auto missing = buildPath(root, "missing.json");
    auto runs = newDirectory(root, "runs-");
    write(init, "{}");
    version (Windows)
    {
        import core.sys.windows.windows : FILE_ATTRIBUTE_READONLY;
        import std.file : getAttributes, setAttributes;
        auto attributes = getAttributes(init);
        setAttributes(init, attributes | FILE_ATTRIBUTE_READONLY);
    }
    scope (exit) { version (Windows) setAttributes(init, attributes); }
    PathfinderOptions options;
    options.initialPerPath = [JsonFile(init), JsonFile(missing)];
    // The first file has been staged when the second fails, before launch.
    auto error = collectException!InferenceException(runPathfinder(init, JsonFile(init), runs, options));
    assert(error !is null && error.msg.canFind(missing));
    assert(dirEntries(runs, SpanMode.shallow).empty && readText(init) == "{}");
    version (Windows) assert(getAttributes(init) & FILE_ATTRIBUTE_READONLY);
}
