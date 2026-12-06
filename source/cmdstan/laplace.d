/// Standalone Laplace approximation around a mode in constrained coordinates.
module cmdstan.laplace;

import cmdstan.csv : CsvException, MethodTable, countSetting, flagSetting, readMethodCsv, stageOptimizerMode;
import cmdstan.inference;
import cmdstan.json : JsonFile, writeStanJson;
import cmdstan.model : CompiledModel;
import cmdstan.optimization : OptimizationResult, parseOptimizer;
import std.exception : enforce;
import std.path : buildPath, extension;
import std.traits : isSomeString;
import std.typecons : Nullable;

/// Unset controls use CmdStan defaults, except that an optimizer supplies its Jacobian setting.
struct LaplaceOptions
{
    /// Shared execution settings including the seed, output directory, timeout and start callback.
    InferenceOptions run;
    /// Positive number of approximate posterior draws.
    Nullable!int draws;
    /// Evaluate the target density for each approximate draw. CmdStan defaults to true.
    Nullable!bool calculateLp;
    /// Include the unconstraining Jacobian in the target. Must agree with a known optimizer setting.
    Nullable!bool jacobian;
}

/// Owned draws on the constrained parameter scale from a Gaussian approximation in unconstrained space.
struct LaplaceResult
{
    /// One row per approximate draw. Includes the log_p__ and log_q__ columns.
    MethodTable draws;
    /// Whether the recorded run included the Jacobian and evaluated the target log density.
    bool jacobian, calculateLp;
    /// Paths and command for a retained run. Empty when imported or transient.
    MethodRun artifacts;
}

/++ Params:
        path = Existing caller-owned Laplace-method CSV from CmdStan.
    Returns: Approximate draws in constrained parameter coordinates and the recorded
        Jacobian and log-density settings. The numerical arrays remain usable after file removal.
    Throws: CsvException for invalid settings, missing diagnostic columns or incomplete output, or if a Gaussian log density is NaN.
        File errors propagate.
+/
LaplaceResult readLaplace(string path)
{
    auto csv = readMethodCsv(path, "laplace");
    auto count = countSetting(csv.settings, "draws", path);
    enforce!CsvException(count && count == csv.table.rowCount, path ~ ": incomplete Laplace draws");
    csv.table.column("log_p__");
    import std.math : isNaN;
    foreach (logQ; csv.table.column("log_q__"))
        enforce!CsvException(!logQ.isNaN, path ~ ": NaN in log_q__; check the supplied mode and its curvature");
    return LaplaceResult(csv.table, flagSetting(csv.settings, "jacobian", path),
                         flagSetting(csv.settings, "calculate_lp", path));
}

unittest
{
    import cmdstan.internal.workspace : newDirectory, removeArtifactDirectory;
    import std.exception : assertThrown;
    import std.file : write;
    import std.math : isNaN;
    auto dir = newDirectory(null, "laplace-fixture-");
    scope (exit) removeArtifactDirectory(dir);
    auto path = buildPath(dir, "approx.csv");
    enum prefix = "# method = laplace\n# draws = 2\n# jacobian = 1\n# calculate_lp = 0\n";
    enum header = "log_p__,log_q__,beta.1,beta.2\n";
    write(path, prefix ~ header ~ "nan,-1,1,2\nnan,-3,3,4\n");
    auto r = readLaplace(path);
    assert(r.jacobian && !r.calculateLp && r.draws.column("log_p__")[0].isNaN);
    assert(r.draws.variable("beta").series(1) == [2,4]);
    foreach (bad; [header ~ "nan,-1,1,2\nnan,nan,3,4\n", header ~ "nan,-1,1,2\n", "lp__,log_q__\n1,2\n3,4\n"])
    {
        write(path, prefix ~ bad);
        assertThrown!CsvException(readLaplace(path));
    }
}

private string[] arguments(LaplaceOptions o)
{
    enforce!InferenceException(!o.run.initial.path.length && o.run.initRadius.isNull,
                               "Laplace requires a mode instead of initialization");
    enforce!InferenceException(o.draws.isNull || o.draws.get > 0, "Laplace draws must be positive");
    auto args = ["laplace"];
    addOption(args, "draws", o.draws);
    addOption(args, "jacobian", o.jacobian);
    addOption(args, "calculate_lp", o.calculateLp);
    return args;
}

unittest
{
    import std.exception : assertThrown;
    LaplaceOptions o;
    assert(arguments(o) == ["laplace"]);
    o.draws = 12;
    o.jacobian = true;
    o.calculateLp = false;
    assert(arguments(o) == ["laplace", "draws=12", "jacobian=1", "calculate_lp=0"]);
    o.draws = 0;
    assertThrown!InferenceException(arguments(o));
    o.draws = 1;
    o.run.initRadius = 0;
    assertThrown!InferenceException(arguments(o));
}

private void matchOptimizer(bool converged, bool jacobian, Nullable!bool requested)
{
    enforce!InferenceException(converged, "Laplace requires a converged optimizer estimate");
    enforce!InferenceException(requested.isNull || requested.get == jacobian,
                               "Laplace and optimization must use the same Jacobian setting");
}

private MethodRun fromEstimate(T)(string executable, auto ref const T data, ref const OptimizationResult mode,
                                  LaplaceOptions options)
{
    import std.array : join;
    import std.stdio : File;
    matchOptimizer(mode.converged, mode.jacobian, options.jacobian);
    options.jacobian = mode.jacobian;
    string[] stage(string directory)
    {
        // CmdStan reads the first CSV data row, even when the optimizer saved its history.
        auto path = buildPath(directory, "mode.csv");
        auto file = File(path, "wb");
        file.writeln("# method = optimize");
        file.writeln(mode.iterations.columnNames.join(","));
        foreach (i, name; mode.iterations.columnNames)
        {
            if (i) file.write(",");
            file.writef("%.17g", mode.estimate(name));
        }
        file.writeln();
        file.close();
        return ["mode=mode.csv"];
    }
    return executeMethod(executable, data, arguments(options), options.run, &stage);
}

private MethodRun invoke(T, M)(string executable, auto ref const T data, auto ref const M mode,
                                LaplaceOptions options)
{
    static if (is(M == OptimizationResult)) return fromEstimate(executable, data, mode, options);
    else static if (isSomeString!M || is(M == JsonFile))
    {
        static if (is(M == JsonFile)) auto path = inputPath(mode.path);
        else
        {
            import std.conv : to;
            auto path = inputPath(mode.to!string);
        }
        static if (!is(M == JsonFile))
            if (extension(path) == ".csv")
            {
                auto requested = options.jacobian;
                options.jacobian.nullify();
                string[] stage(string directory)
                {
                    auto m = stageOptimizerMode(path, buildPath(directory, "mode.csv"));
                    parseOptimizer(m.algorithm, path);
                    matchOptimizer(m.converged, m.jacobian, requested);
                    return ["mode=mode.csv", m.jacobian ? "jacobian=1" : "jacobian=0"];
                }
                return executeMethod(executable, data, arguments(options), options.run, &stage);
            }
        enforce!InferenceException(extension(path) == ".json", "Laplace requires a .json or optimizer .csv mode");
        return executeMethod(executable, data, arguments(options) ~ ("mode=" ~ path), options.run);
    }
    else
    {
        string[] stage(string directory)
        {
            auto path = buildPath(directory, "mode.json");
            writeStanJson(path, mode);
            return ["mode=mode.json"];
        }
        return executeMethod(executable, data, arguments(options), options.run, &stage);
    }
}

/++ Params:
        M = OptimizationResult, a CSV or JSON filename, JsonFile, or a native named JSON object.
        executable = Existing compiled Stan model.
        data = Existing caller-owned model data JSON.
        mode = Constrained mode for this model and data. Optimizer inputs use their final estimate.
        outputDir = Parent of a new retained run directory, overriding options.run.outputDir.
        options = Draw count, density settings and run configuration.
    Returns: Paths to caller-owned output, logs, any staged mode and the actual command.
    Throws: Exception for invalid or inconsistent settings, incomplete input, or process failure.
+/
MethodRun runLaplace(M)(string executable, JsonFile data, auto ref const M mode, string outputDir,
                        LaplaceOptions options = LaplaceOptions.init)
{
    enforce!InferenceException(outputDir.length, "A retained output directory is required");
    options.run.outputDir = outputDir;
    return invoke(executable, data, mode, options);
}

/++ Params:
        T = Native named data type supported by writeStanJson, or JsonFile.
        M = OptimizationResult, a CSV or JSON filename, JsonFile, or a native named JSON object.
        model = Open compiled model.
        data = Model data matching the data used to find the mode.
        mode = Constrained parameter mode. A converged optimizer supplies its final
            estimate and Jacobian setting. For JSON modes the caller selects the matching setting.
        options = Approximation and output configuration. CmdStan defaults to Jacobian adjustment
            for JSON modes and evaluates the target density by default.
    Returns: Owned approximate draws and configuration. Successful files are removed unless
        options.run.outputDir names a directory in which to retain them.
    Throws: Exception for incompatible inputs, failed inference, or malformed output.
+/
LaplaceResult laplace(T, M)(CompiledModel model, auto ref const T data, auto ref const M mode,
                            LaplaceOptions options = LaplaceOptions.init)
{
    auto run = invoke(model.executableForRun, data, mode, options);
    return finishMethod!readLaplace(run, options.run.outputDir.length != 0);
}
