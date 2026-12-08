/// CmdStan automatic differentiation variational inference (ADVI).
module cmdstan.variational;

import cmdstan.csv : CsvException, MethodTable, readMethodCsv;
import cmdstan.inference;
import cmdstan.json : JsonFile;
import cmdstan.model : CompiledModel;
import std.algorithm : canFind;
import std.ascii : isDigit;
import std.conv : to;
import std.exception : enforce;
import std.math : isFinite;
import std.stdio : File;
import std.string : strip;
import std.typecons : Nullable;

/// Gaussian approximation in unconstrained coordinates. Mean-field fits independent
/// components, while full-rank fits their joint covariance.
enum VariationalAlgorithm
{
    /// Fit independent Gaussian components (default).
    meanfield,
    /// Fit a Gaussian with a full covariance matrix.
    fullrank
}

/// ADVI configuration. Empty optional settings are supplied by CmdStan.
struct VariationalOptions
{
    /// Shared execution settings, including initialization, seed and output retention.
    InferenceOptions run;
    /// Gaussian family to fit. CmdStan defaults to mean-field.
    VariationalAlgorithm algorithm = VariationalAlgorithm.meanfield;
    /// Maximum fitting iterations and number of approximate posterior draws.
    Nullable!int iterations, outputSamples;
    /// Monte Carlo samples for each gradient and lower bound evaluation.
    Nullable!int gradientSamples, elboSamples;
    /// Interval between lower bound evaluations.
    Nullable!int evalElbo;
    /// Positive learning-rate scale and relative objective convergence tolerance.
    Nullable!double eta, tolRelObj;
    /// Whether to adapt the learning-rate scale before fitting.
    Nullable!bool adapt;
    /// Positive iteration limit for learning-rate adaptation. Requires enabled adaptation.
    Nullable!int adaptIterations;
}

/// The stopping criterion reported in stdout. Unknown when only CSV is available.
/// A limit warning takes precedence if CmdStan also reports ELBO convergence
/// on the final iteration. Convergence refers to the ELBO stopping criterion.
enum VariationalTermination
{
    /// No stdout log was supplied, or its contents did not identify a stopping criterion.
    unknown,
    /// The log reports that the ELBO convergence criterion was met.
    converged,
    /// The log reports that the iteration limit was reached.
    iterationLimit
}

/// Results of one ADVI run. Both tables own their data independently of the output files.
struct VariationalFit
{
    /// Approximate posterior draws, excluding the separately reported location.
    MethodTable draws;
    /// Single output row at the unconstrained variational mean, transformed by the model.
    /// For nonlinear transformations this can differ from the mean of the reported draws.
    MethodTable estimate;
    /// Gaussian family recorded in the CSV configuration.
    VariationalAlgorithm algorithm;
    /// Reason that CmdStan ended stochastic gradient ascent.
    VariationalTermination termination;
    /// Original configuration and ADVI annotations in CSV order.
    string[] comments;
    /// Paths and command for an explicitly retained run. Empty for transient or imported fits.
    MethodRun artifacts;
}

/++ Params:
        path = Completed caller-owned variational CSV from CmdStan 2.39 or 2.40.
        stdoutLog = Optional log from the same run for determining the termination reason.
    Returns: Owned location and draw tables. CmdStan evaluates generated quantities in
        the location row at the fitted location. The draw count excludes this row.
    Throws: CsvException for malformed data, incompatible metadata or a draw count
        different from output_samples. File errors propagate.
+/
VariationalFit readVariational(string path, string stdoutLog = null)
{
    auto csv = readMethodCsv(path, "variational");
    VariationalFit fit;
    fit.algorithm = csv.settings["algorithm"].to!VariationalAlgorithm;
    fit.draws = csv.table;
    fit.estimate = csv.estimate;
    fit.comments = csv.comments;
    if (stdoutLog.length)
    {
        auto log = File(stdoutLog, "rb");
        const drawBanner = "Drawing a sample of size " ~ fit.draws.rowCount.to!string ~
                           " from the approximate posterior...";
        bool optimizing;
        foreach (raw; log.byLine())
        {
            auto line = raw.strip;
            if (!optimizing)
                optimizing = line == "Begin stochastic gradient ascent.";
            else if (line == "Informational Message: The maximum number of iterations is reached! " ~
                             "The algorithm may not have converged.")
            {
                fit.termination = VariationalTermination.iterationLimit;
                break;
            }
            else if (line == drawBanner)
                break;
            else if (line.length && line[0].isDigit &&
                     (line.canFind("   MEAN ELBO CONVERGED") || line.canFind("   MEDIAN ELBO CONVERGED")))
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
    enum ascent = "Begin stochastic gradient ascent.\n";
    enum progress = "  100  -10  0.001  0.002   MEDIAN ELBO CONVERGED\n";
    enum limit = "Informational Message: The maximum number of iterations is reached! " ~
                 "The algorithm may not have converged.\n";
    write(log, ascent ~ progress);
    assert(readVariational(path, log).termination == VariationalTermination.converged);
    write(log, ascent ~ "Drawing a sample of size 42 for debugging\n" ~ progress ~ limit);
    assert(readVariational(path, log).termination == VariationalTermination.iterationLimit);
    write(log, limit ~ ascent ~ "printing: ELBO CONVERGED\nDrawing a sample of size 2 " ~
               "from the approximate posterior...\n" ~ progress);
    assert(readVariational(path, log).termination == VariationalTermination.unknown);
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
        enforce!InferenceException(o.adaptIterations.isNull || o.adapt.isNull || o.adapt.get,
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
    o.algorithm = VariationalAlgorithm.fullrank;
    o.outputSamples = 17;
    o.elboSamples = 5;
    o.evalElbo = 3;
    o.eta = 0.5;
    o.tolRelObj = 0.125;
    assert(arguments(o) == ["variational", "algorithm=fullrank", "iter=200", "grad_samples=1",
                            "elbo_samples=5", "eval_elbo=3", "output_samples=17", "eta=0.5",
                            "tol_rel_obj=0.125", "adapt", "engaged=0"]);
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
