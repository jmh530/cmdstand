/// Run single- or multi-path Pathfinder and read approximate posterior draws.
module cmdstan.pathfinder;

import cmdstan.csv : CsvException, MethodTable, readMethodCsv;
import cmdstan.inference;
import cmdstan.json : JsonFile;
import cmdstan.model : CompiledModel;
import std.algorithm : canFind;
import std.conv : to;
import std.exception : enforce;
import std.math : isFinite;
import std.path : buildPath;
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
    uint id;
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
    /// Whether the run requested individual path output in addition to the primary CSV.
    bool savedSinglePaths;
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

private bool flag(string[string] settings, string key, string path)
{
    auto s = settings.get(key, "");
    enforce!CsvException(["0", "1", "true", "false"].canFind(s), path ~ ": invalid " ~ key);
    return s == "1" || s == "true";
}

/++ Params:
        path = Caller-owned primary Pathfinder output CSV.
    Returns: Owned approximate draws, path labels and resampling configuration.
        Unresampled multi-path output includes only the successful paths. In PSIS
        output, the absence of a path ID does not imply that its optimization failed.
    Throws: CsvException for invalid configuration, path IDs, or incomplete draws.
        File errors can propagate.
+/
PathfinderResult readPathfinder(string path)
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
    bool resampled = paths > 1 && requestedPsis && calc;
    csv.table.column("lp__");
    csv.table.column("lp_approx__");
    size_t[uint] counts;
    foreach (value; csv.table.column("path__"))
    {
        enforce!CsvException(value >= first && value <= first + (paths - 1) && value == cast(uint)value,
                             path ~ ": invalid Pathfinder path ID");
        if (!resampled) ++counts[cast(uint)value];
    }
    enforce!CsvException(csv.table.rowCount && (!resampled || csv.table.rowCount == psis),
                         path ~ ": incomplete combined Pathfinder output; inspect the path logs and files");
    foreach (n; counts) enforce!CsvException(n == perPath, path ~ ": incomplete individual path");
    return PathfinderResult(csv.table, paths, first, resampled, calc, save);
}

/++ Params:
        path = Caller-owned per-path CSV produced with save_single_paths.
    Returns: Owned approximate draws from one successful path before resampling.
    Throws: CsvException for empty, malformed or incomplete path output or mixed path IDs.
        File errors can propagate.
+/
MethodTable readPathfinderPath(string path)
{
    auto csv = readMethodCsv(path, "pathfinder");
    auto ids = csv.table.column("path__");
    auto first = number(csv.settings, "id", path);
    auto paths = number(csv.settings, "num_paths", path);
    enforce!CsvException(paths && ids.length && ids.length == number(csv.settings, "num_draws", path) &&
                         paths - 1 <= uint.max - first, path ~ ": missing or incomplete Pathfinder path");
    csv.table.column("lp__");
    csv.table.column("lp_approx__");
    enforce!CsvException(ids[0] >= first && ids[0] <= first + (paths - 1) && ids[0] == cast(uint)ids[0],
                         path ~ ": invalid path ID");
    foreach (id; ids[1 .. $]) enforce!CsvException(id == ids[0], path ~ ": mixed Pathfinder path IDs");
    return csv.table;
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
    o.numPaths = 2;
    o.numDraws = 5;
    o.calculateLp = false;
    assert(arguments(o) == ["pathfinder", "num_paths=2", "num_draws=5", "calculate_lp=0"]);
    o.maxLbfgsIterations = 0;
    assertThrown!InferenceException(arguments(o));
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
    write(file, prefix ~ rows);
    auto result = readPathfinder(file);
    assert(!result.resampled && result.draws.column("b") == [0.5, 0.25]);
    assert(readPathfinderPath(file).rowCount == 2);
    assertThrown!InferenceException(result.savedPath(0));
    foreach (bad; [rows.replace("nan,8", "nan,10"), rows.replace("nan,8", "nan,7"),
                   rows.replace("nan,8", "nan,7.5"), rows.replace("path__", "other__")])
    {
        write(file, prefix ~ bad);
        assertThrown!CsvException(readPathfinder(file));
    }
    write(file, prefix.replace("calculate_lp = false", "calculate_lp = true") ~ rows);
    assertThrown!CsvException(readPathfinder(file));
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
    return finishMethod!readPathfinder(run, options.run.outputDir.length != 0);
}

private MethodRun executePathfinder(T)(string executable, auto ref const T data, PathfinderOptions options)
{
    import std.array : join;
    import std.file : copy;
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
            copy(path, buildPath(directory, name));
            names ~= name;
        }
        return ["init=" ~ names.join(",")];
    }
    return executeMethod(executable, data, args, options.run, &stage);
}
