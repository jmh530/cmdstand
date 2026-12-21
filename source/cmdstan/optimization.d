/// Run CmdStan optimization and read constrained parameter estimates.
module cmdstan.optimization;

import cmdstan.csv : CsvException, MethodTable, optimizerAllowsHistory, readMethodCsv, terminalOptimizationCode;
import cmdstan.inference;
import cmdstan.json : JsonFile;
import cmdstan.model : CompiledModel;
import std.algorithm : canFind;
import std.conv : ConvException, to;
import std.exception : enforce;
import std.math : isFinite;
import std.typecons : Nullable;

/// Optimization algorithm. L-BFGS is the default.
enum Optimizer
{
    /// Limited-memory BFGS (default).
    lbfgs,
    /// BFGS with a dense inverse-Hessian approximation.
    bfgs,
    /// Newton optimization using curvature at each iteration.
    newton
}

package(cmdstan) Optimizer parseOptimizer(string value, string path)
{
    try { return value.to!Optimizer; }
    catch (ConvException) { throw new CsvException(path ~ ": invalid optimizer algorithm: " ~ value); }
}

/// Model optimization settings. Empty numerical options use the installed CmdStan defaults.
struct OptimizeOptions
{
    /// Execution settings, including initialization, seed, timeout and output retention.
    InferenceOptions run;
    /// Select L-BFGS (default), BFGS or Newton.
    Optimizer algorithm = Optimizer.lbfgs;
    /// Maximum number of optimizer iterations.
    Nullable!int iterations;
    /// Include the unconstraining Jacobian in the objective. CmdStan defaults to false.
    Nullable!bool jacobian;
    /// Save intermediate estimates in addition to the final estimate.
    bool saveIterations;
    /// Positive L-BFGS history length.
    Nullable!int historySize;
    /// Positive BFGS/L-BFGS initial line-search step and convergence tolerances.
    Nullable!double initAlpha, tolObj, tolRelObj, tolGrad, tolRelGrad, tolParam;
}

/// Optimization estimates in constrained coordinates, with optional iteration history.
struct OptimizationResult
{
    /// Rows follow the optimizer's output order. The last row contains the final estimate.
    MethodTable iterations;
    /// Whether the optimized objective included the unconstraining Jacobian.
    bool jacobian;
    /// Optimizer recorded in the output file.
    Optimizer algorithm;
    /// Final termination code recorded in the CSV. Code 40 denotes the iteration limit.
    /// Use at least two significant digits to preserve the precise convergence reason.
    int terminationCode;
    /// Returns: Whether CmdStan met a convergence criterion before the iteration limit.
    @property bool converged() const @safe pure nothrow
    {
        return terminationCode > 0 && terminationCode != 40;
    }
    /// Paths and command for an explicitly retained run. Empty when imported or transient.
    MethodRun artifacts;

    /++ Params:
            name = Exact CSV column label, including one-based indices for a parameter element.
        Returns: Value in the final optimizer row.
        Throws: CsvException if the label or final row is missing.
    +/
    double estimate(string name) const @safe
    {
        auto values = iterations.column(name);
        enforce!CsvException(values.length, "Missing final optimizer row");
        return values[$-1];
    }
}

/++ Params:
        path = Existing caller-owned optimize-method CSV from CmdStan 2.39 or 2.40.
    Returns: Owned estimate and all recorded iteration rows, usable after removing the file.
    Throws: CsvException for malformed or incompatible output. File errors propagate.
+/
OptimizationResult readOptimization(string path)
{
    auto csv = readMethodCsv(path, "optimize");
    enforce!CsvException(csv.table.rowCount, path ~ ": missing optimizer estimate");
    csv.table.column("lp__");
    auto codes = csv.table.column("converged__");
    foreach (prior; codes[0 .. $-1])
        enforce!CsvException(prior == 0, path ~ ": invalid intermediate optimizer status");
    auto allowHistory = optimizerAllowsHistory(csv.settings, path);
    enforce!CsvException(codes.length == 1 || allowHistory,
                         path ~ ": unexpected optimizer history with save_iterations disabled");
    auto code = codes[$-1];
    enforce!CsvException(terminalOptimizationCode(code),
                         path ~ ": optimizer CSV ends without a recognized termination code");
    auto jacobian = csv.settings.get("jacobian", "");
    enforce!CsvException(["0", "1", "false", "true"].canFind(jacobian), path ~ ": invalid jacobian");
    auto algorithm = parseOptimizer(csv.settings.get("algorithm", ""), path);
    return OptimizationResult(csv.table, jacobian == "1" || jacobian == "true", algorithm, cast(int)code);
}

unittest
{
    import cmdstan.internal.workspace : newDirectory, removeArtifactDirectory;
    import std.exception : assertThrown;
    import std.file : write;
    import std.path : buildPath;
    auto dir = newDirectory(null, "optimizer-fixture-");
    scope (exit) removeArtifactDirectory(dir);
    auto path = buildPath(dir, "mode.csv");
    enum prefix = "# method = optimize\n# jacobian = 0 (Default)\n# algorithm = lbfgs\n";
    enum header = "lp__,converged__,b.1,b.2\n";
    write(path, prefix ~ header ~ "-3,0,1,2\n-1,31,4,5\n");
    auto result = readOptimization(path);
    assert(result.converged && result.terminationCode == 31);
    assert(result.estimate("b.2") == 5 && result.iterations.variable("b").series(0) == [1,4]);

    // Hand-authored optimizer history with a vector in the second tuple slot.
    write(path, prefix ~ "lp__,converged__,t:1,t:2.1,t:2.2,t:2.3\n" ~
          "-3,0,7,11,12,13\n-1,31,8,21,22,23\n");
    auto table = readOptimization(path).iterations;
    auto member = table.variable("t:2");
    assert(member.shape == [2, 3] && member.strides == [1, 2]);
    assert(member.series(2) is table.column("t:2.3"));
    assert(member.series(2) == [13, 23]);
    assertThrown!CsvException(table.variable("t"));

    foreach (body; [header, header ~ "1,0,0\n", header ~ "1,no,3,4\n",
                    header ~ "1,0,3,4\n", header ~ "1,-1,3,4\n", "lp__,lp__\n0,0\n",
                    header ~ "-3,nan,1,2\n-1,31,4,5\n", header ~ "-3,31,1,2\n-1,40,4,5\n",
                    "# save_iterations = 0\n" ~ header ~ "-3,0,1,2\n-1,31,4,5\n"])
    {
        write(path, prefix ~ body);
        assertThrown!CsvException(readOptimization(path));
    }
}

private string[] arguments(OptimizeOptions o)
{
    enforce!InferenceException(o.iterations.isNull || o.iterations.get > 0, "iter must be positive");
    enforce!InferenceException(o.historySize.isNull || (o.algorithm == Optimizer.lbfgs && o.historySize.get > 0),
                               "history_size requires L-BFGS and a positive value");
    auto args = ["optimize", "algorithm=" ~ o.algorithm.to!string];
    void tuning(string name, Nullable!double value)
    {
        enforce!InferenceException(value.isNull || (o.algorithm != Optimizer.newton &&
            value.get.isFinite && value.get > 0), name ~ " requires BFGS or L-BFGS and a positive finite value");
        addOption(args, name, value);
    }
    tuning("init_alpha", o.initAlpha);
    tuning("tol_obj", o.tolObj);
    tuning("tol_rel_obj", o.tolRelObj);
    tuning("tol_grad", o.tolGrad);
    tuning("tol_rel_grad", o.tolRelGrad);
    tuning("tol_param", o.tolParam);
    addOption(args, "history_size", o.historySize);
    addOption(args, "iter", o.iterations);
    addOption(args, "jacobian", o.jacobian);
    if (o.saveIterations) args ~= "save_iterations=1";
    return args;
}

unittest
{
    import std.exception : assertThrown;
    OptimizeOptions o;
    assert(arguments(o) == ["optimize", "algorithm=lbfgs"]);
    o.tolObj = 0.25;
    o.jacobian = false;
    assert(arguments(o) == ["optimize", "algorithm=lbfgs", "tol_obj=0.25", "jacobian=0"]);
    o.algorithm = Optimizer.newton;
    assertThrown!InferenceException(arguments(o));
}

/++ Params:
        executable = Existing compiled model.
        data = Existing caller-owned Stan JSON data.
        outputDir = Parent of a new caller-owned run directory.
        options = Optimizer configuration. outputDir takes precedence over options.run.outputDir.
    Returns: Paths to the CSV, logs and actual argument vector.
    Throws: InferenceException for invalid settings or a failed process. I/O errors can propagate.
+/
MethodRun runOptimize(string executable, JsonFile data, string outputDir, OptimizeOptions options = OptimizeOptions.init)
{
    enforce!InferenceException(outputDir.length, "A retained output directory is required");
    options.run.outputDir = outputDir;
    return executeMethod(executable, data, arguments(options), options.run);
}

/++ Params:
        T = Native named data type supported by writeStanJson, or JsonFile.
        model = Open compiled model.
        data = Model data or a caller-owned JSON file.
        options = Optimizer configuration including initialization and output retention.
    Returns: Final constrained estimate and any saved optimizer iterations. Successful files are
        removed unless options.run.outputDir names a directory in which to retain them.
    Throws: Exception for a closed model, invalid inputs, malformed output or a failed process.
+/
OptimizationResult optimize(T)(CompiledModel model, auto ref const T data,
                               OptimizeOptions options = OptimizeOptions.init)
{
    auto run = executeMethod(model.executableForRun, data, arguments(options), options.run);
    return finishMethod!readOptimization(run, options.run.outputDir.length != 0);
}
