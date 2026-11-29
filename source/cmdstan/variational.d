/// CmdStan automatic differentiation variational inference (ADVI).
module cmdstan.variational;

import cmdstan.csv : CsvException, MethodTable, readMethodCsv;
import cmdstan.inference;
import cmdstan.json : JsonFile;
import cmdstan.model : CompiledModel;
import std.algorithm : canFind;
import std.conv : to;
import std.exception : enforce;
import std.math : isFinite;
import std.stdio : File;
import std.typecons : Nullable;

/// Mean-field uses a diagonal Gaussian covariance. Full-rank fits a dense covariance.
enum VariationalAlgorithm { meanfield, fullrank }

/// ADVI configuration. Empty optional settings are supplied by CmdStan.
struct VariationalOptions
{
    /// Shared execution settings including the seed, output directory, timeout and start callback.
    InferenceOptions run;
    VariationalAlgorithm algorithm = VariationalAlgorithm.meanfield;
    /// Maximum fitting iterations and number of approximate posterior draws.
    Nullable!int iterations, outputSamples;
    /// Monte Carlo samples for each gradient and lower bound evaluation.
    Nullable!int gradientSamples, elboSamples;
    /// Interval between lower bound evaluations.
    Nullable!int evalElbo;
    /// Positive learning-rate scale and relative objective convergence tolerance.
    Nullable!double eta, tolRelObj;
    /// Enable learning-rate adaptation and optionally set its iteration limit.
    Nullable!bool adapt;
    Nullable!int adaptIterations;
}

/// Status explicitly reported by CmdStan. CSV alone carries no termination criterion.
enum VariationalTermination { unknown, converged, iterationLimit }

/// Fitted variational location and approximate posterior draws in two owned tables.
struct VariationalFit
{
    /// Approximate posterior draws, excluding the separately reported location.
    MethodTable draws;
    /// Single output row at the unconstrained variational mean, transformed by the model.
    MethodTable estimate;
    /// Recorded covariance parameterization of the fitted Gaussian.
    VariationalAlgorithm algorithm;
    /// Completion reason reported in stdout. Unknown when only the CSV is available.
    VariationalTermination termination;
    /// Original configuration and ADVI annotations in CSV order.
    string[] comments;
    /// Paths and command for an explicitly retained run.
    MethodRun artifacts;
}

/++ Params:
        path = Completed caller-owned variational CSV from CmdStan 2.39 or 2.40.
        stdoutLog = Optional log from the same run for determining the termination reason.
    Returns: Owned location and draw tables. Generated quantities in the location row
        are evaluated at the fitted location; the row is excluded from draw counts.
    Throws: CsvException for malformed data, incompatible metadata or a draw count
        different from output_samples. File errors propagate.
+/
VariationalFit readVariational(string path, string stdoutLog = null)
{
    auto csv = readMethodCsv(path, "variational");
    foreach (label; ["lp__", "log_p__", "log_g__"]) csv.table.column(label);
    auto count = csv.settings.get("output_samples", "");
    enforce!CsvException(csv.table.rowCount && count == csv.table.rowCount.to!string,
                         path ~ ": expected " ~ count ~ " ADVI draws after the location row");
    VariationalFit fit;
    try { fit.algorithm = csv.settings.get("algorithm", "").to!VariationalAlgorithm; }
    catch (Exception) { throw new CsvException(path ~ ": invalid variational algorithm"); }
    fit.draws = csv.table;
    fit.estimate = csv.estimate;
    fit.comments = csv.comments;
    if (stdoutLog.length)
    {
        auto log = File(stdoutLog, "rb");
        foreach (line; log.byLine())
        {
            if (line.canFind("The maximum number of iterations is reached!"))
                fit.termination = VariationalTermination.iterationLimit;
            else if (line.canFind("ELBO CONVERGED"))
                fit.termination = VariationalTermination.converged;
        }
    }
    return fit;
}

unittest
{
    import cmdstan.internal.workspace : newDirectory, removeArtifactDirectory;
    import std.exception : assertThrown;
    import std.file : write;
    import std.path : buildPath;
    auto dir = newDirectory(null, "advi-fixture-");
    scope (exit) removeArtifactDirectory(dir);
    auto path = buildPath(dir, "advi.csv");
    enum estimates = "# method = variational\n# algorithm = fullrank\n# output_samples = 2\n" ~
        "lp__,log_p__,log_g__,a.1,a.2\n0,0,0,5,6\n0,-3,-2,1,2\n";
    write(path, estimates);
    assertThrown!CsvException(readVariational(path));
    write(path, estimates ~ "0,-1,-1,3,4\n");
    auto fit = readVariational(path);
    assert(fit.termination == VariationalTermination.unknown && fit.algorithm == VariationalAlgorithm.fullrank);
    assert(fit.estimate.variable("a").series(1) == [6]);
    assert(fit.draws.variable("a").series(0) == [1,3]);
    auto log = buildPath(dir, "stdout.log");
    write(log, "  100  -10  0.001  0.002  MEDIAN ELBO CONVERGED\n");
    assert(readVariational(path, log).termination == VariationalTermination.converged);
    write(log, "MEAN ELBO CONVERGED\nThe maximum number of iterations is reached!\n");
    assert(readVariational(path, log).termination == VariationalTermination.iterationLimit);
}

private string[] arguments(VariationalOptions o)
{
    auto args = ["variational", "algorithm=" ~ o.algorithm.to!string];
    void positive(T)(string key, Nullable!T value)
    {
        if (value.isNull) return;
        enforce!InferenceException(value.get > 0, key ~ " must be positive");
        static if (is(T == double))
            enforce!InferenceException(value.get.isFinite, key ~ " must be finite");
        addOption(args, key, value);
    }
    positive("iter", o.iterations);
    positive("grad_samples", o.gradientSamples);
    positive("elbo_samples", o.elboSamples);
    positive("eval_elbo", o.evalElbo);
    positive("output_samples", o.outputSamples);
    positive("eta", o.eta);
    positive("tol_rel_obj", o.tolRelObj);
    if (!o.adapt.isNull || !o.adaptIterations.isNull)
    {
        enforce!InferenceException(o.adaptIterations.isNull || o.adapt != false,
                                   "adaptIterations requires enabled ADVI adaptation");
        args ~= "adapt";
        addOption(args, "engaged", o.adapt);
        positive("iter", o.adaptIterations);
    }
    return args;
}

unittest
{
    import std.exception : assertThrown;
    VariationalOptions o;
    assert(arguments(o) == ["variational", "algorithm=meanfield"]);
    o.iterations = 200;
    o.adaptIterations = 30;
    assert(arguments(o) == ["variational", "algorithm=meanfield", "iter=200", "adapt", "iter=30"]);
    o.adapt = false;
    assertThrown!InferenceException(arguments(o));
    o.adaptIterations.nullify();
    assert(arguments(o)[$-2 .. $] == ["adapt", "engaged=0"]);
    o.gradientSamples = 0;
    assertThrown!InferenceException(arguments(o));
    o.gradientSamples = 1;
    o.eta = double.infinity;
    assertThrown!InferenceException(arguments(o));
    o.eta = double.nan;
    assertThrown!InferenceException(arguments(o));
}

/++ Params:
        executable = Existing compiled model.
        data = Caller-owned input JSON file.
        outputDir = Parent directory for a new, retained run.
        options = ADVI and execution settings. outputDir selects the destination.
    Returns: Paths to the output CSV, stdout and stderr logs and the actual command.
    Throws: InferenceException for invalid settings or child failure. File errors can propagate.
+/
MethodRun runVariational(string executable, JsonFile data, string outputDir,
                         VariationalOptions options = VariationalOptions.init)
{
    enforce!InferenceException(outputDir.length, "A retained output directory is required");
    options.run.outputDir = outputDir;
    return executeMethod(executable, data, arguments(options), options.run);
}

/++ Params:
        T = Native named data type supported by writeStanJson, or JsonFile.
        model = Open compiled model.
        data = Model data or a caller-owned JSON file.
        options = ADVI and execution settings. Set run.outputDir to retain files.
    Returns: Owned approximate draws, location row and termination metadata.
    Throws: Exception for a closed model, invalid input, failed inference or malformed output.
+/
VariationalFit variational(T)(CompiledModel model, auto ref const T data,
                              VariationalOptions options = VariationalOptions.init)
{
    auto run = executeMethod(model.executableForRun, data, arguments(options), options.run);
    auto read(string path) { return readVariational(path, run.stdoutLog); }
    return finishMethod!read(run, options.run.outputDir.length != 0);
}
