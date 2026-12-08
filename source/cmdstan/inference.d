/// Process artifacts and settings for single CmdStan method invocations.
module cmdstan.inference;

import cmdstan.internal.workspace : fullPath, newDirectory, removeArtifactDirectory;
import cmdstan.json : JsonFile, writeStanJson;
import cmdstan.sampling : Cancellation, ChainRun, finishChild, tail;
import core.thread : Thread;
import core.time : Duration, MonoTime, msecs;
import std.conv : to;
import std.exception : enforce, basicExceptionCtors;
import std.file : exists, isFile;
import std.path : buildPath;
import std.process : Config, spawnProcess, wait;
import std.stdio : File, stdin;
import std.typecons : Nullable;

/// Command and artifact paths for one invocation. The onStart callback receives these
/// paths while the child is running. Retained directories and files belong to the caller.
struct MethodRun
{
    /// Absolute paths to the run directory, primary result CSV, stdout and stderr logs.
    string directory, csv, stdoutLog, stderrLog;
    /// Exact executable and arguments passed to the child. Relative paths use directory.
    string[] argv;
}

/// Failure to run or decode a method. Started runs are retained for inspection.
class InferenceException : Exception
{
    /// Command and retained paths when execution was attempted. Empty for pre-launch validation errors.
    MethodRun run;
    mixin basicExceptionCtors;
}

/// Execution settings used by optimization, generated quantities and approximate inference.
struct InferenceOptions
{
    /// Parent for retained output. Empty selects a temporary directory.
    string outputDir;
    /// Empty delegates seed selection to CmdStan. Zero is an explicit seed.
    Nullable!uint seed;
    /// Optional caller-owned initialization file with a lowercase .json extension.
    JsonFile initial;
    /// Optional nonnegative initialization radius, exclusive with initial.
    Nullable!double initRadius;
    /// Significant digits in CSV output, from -1 to 18.
    int sigFigs = 17;
    /// CmdStan output refresh interval. Zero (default) suppresses periodic updates
    /// for methods that honor refresh, including L-BFGS, BFGS, Pathfinder and Laplace.
    /// Newton reports each iteration. ADVI uses VariationalOptions.evalElbo for its ELBO interval.
    int refresh;
    /// Positive per-process Stan thread limit. Values above one require a threaded model.
    int threads = 1;
    /// Cooperative cancellation token, optionally shared with a supervising thread.
    Cancellation cancellation;
    /// Time limit measured from process launch. Zero disables the limit.
    Duration timeout;
    /// Called after spawning with the paths of the live stdout and stderr logs.
    /// Return promptly. Throwing stops the child and retains the run.
    void delegate(const MethodRun) onStart;
}

package(cmdstan) string inputPath(string path)
{
    enforce!InferenceException(path.length && exists(path) && isFile(path), "Missing input file: " ~ path);
    return fullPath(path);
}

package(cmdstan) void addOption(T)(ref string[] args, string key, Nullable!T value)
{
    if (value.isNull) return;
    static if (is(T == bool)) args ~= key ~ (value.get ? "=1" : "=0");
    else static if (is(T == double))
    {
        import std.format : format;
        args ~= key ~ "=" ~ format!"%.17g"(value.get);
    }
    else args ~= key ~ "=" ~ value.get.to!string;
}

package(cmdstan) MethodRun executeMethod(T)(string executable, auto ref const T data,
        string[] methodArgs, InferenceOptions options,
        scope string[] delegate(string directory) stageArguments = null)
{
    import std.math : isFinite;
    auto exe = inputPath(executable);
    string[] common;
    enforce!InferenceException(options.sigFigs >= -1 && options.sigFigs <= 18 && options.refresh >= 0,
                               "Invalid output precision or refresh interval");
    enforce!InferenceException(options.threads > 0 && options.timeout >= Duration.zero,
                               "Invalid thread count or timeout");
    enforce!InferenceException(options.cancellation is null || !options.cancellation.cancelled,
                               "Inference cancelled");
    enforce!InferenceException(options.initRadius.isNull ||
        (!options.initial.path.length && options.initRadius.get.isFinite && options.initRadius.get >= 0),
        "Initialization needs one file or a finite nonnegative radius");
    if (options.initial.path.length)
    {
        import std.algorithm : endsWith;
        auto initial = inputPath(options.initial.path);
        enforce!InferenceException(initial.endsWith(".json"), "Initialization file must end in .json: " ~ initial);
        common ~= "init=" ~ initial;
    }
    addOption(common, "init", options.initRadius);
    if (!options.seed.isNull) common ~= ["random", "seed=" ~ options.seed.get.to!string];
    if (options.threads > 1) common ~= "num_threads=" ~ options.threads.to!string;
    string input;
    static if (is(T == JsonFile)) input = inputPath(data.path);
    MethodRun run;
    run.directory = newDirectory(options.outputDir, "run-");
    {
        scope (failure) removeArtifactDirectory(run.directory);
        static if (!is(T == JsonFile))
        {
            input = "data.json";
            writeStanJson(buildPath(run.directory, input), data);
        }
        if (stageArguments !is null) methodArgs ~= stageArguments(run.directory);
        enforce!InferenceException(options.cancellation is null || !options.cancellation.cancelled,
                                   "Inference cancelled");
    }
    run.csv = buildPath(run.directory, "output.csv");
    run.stdoutLog = buildPath(run.directory, "stdout.log");
    run.stderrLog = buildPath(run.directory, "stderr.log");
    run.argv = [exe] ~ methodArgs ~ common ~ ["data", "file=" ~ input, "output", "file=output.csv",
        "sig_figs=" ~ options.sigFigs.to!string, "refresh=" ~ options.refresh.to!string];
    try
    {
        auto outFile = File(run.stdoutLog, "wb");
        auto errFile = File(run.stderrLog, "wb");
        auto child = spawnProcess(run.argv, stdin, outFile, errFile,
                                  ["STAN_NUM_THREADS": options.threads.to!string], Config.none, run.directory);
        auto started = MonoTime.currTime;
        scope (failure) if (child !is null)
        {
            ChainRun stopped;
            finishChild(child, stopped);
        }
        outFile.close();
        errFile.close();
        if (options.onStart !is null) options.onStart(run);
        int status;
        if (options.cancellation is null && options.timeout == Duration.zero)
            status = wait(child);
        else for (;;)
        {
            enforce(options.cancellation is null || !options.cancellation.cancelled, "Inference cancelled");
            version (Windows)
            {
                import std.process : waitTimeout;
                auto state = waitTimeout(child, 0.msecs);
            }
            else
            {
                import std.process : tryWait;
                auto state = tryWait(child);
            }
            if (state.terminated) { status = state.status; break; }
            auto pause = 10.msecs;
            if (options.timeout != Duration.zero)
            {
                import std.algorithm : min;
                auto remaining = options.timeout - (MonoTime.currTime - started);
                enforce(remaining > Duration.zero, "Inference timed out");
                pause = min(pause, remaining);
            }
            Thread.sleep(pause);
        }
        child = null;
        enforce(status == 0, "CmdStan exited with code " ~ status.to!string ~ "\n" ~
                tail(run.stderrLog) ~ tail(run.stdoutLog));
    }
    catch (Exception e)
    {
        auto error = new InferenceException(e.msg ~ "\nRun directory: " ~ run.directory);
        error.run = run;
        throw error;
    }
    return run;
}

package(cmdstan) auto finishMethod(alias reader)(MethodRun run, bool retain)
{
    try
    {
        auto result = reader(run.csv);
        if (retain) result.artifacts = run;
        else removeArtifactDirectory(run.directory);
        return result;
    }
    catch (Exception e)
    {
        auto error = new InferenceException(e.msg ~ "\nRun directory: " ~ run.directory);
        error.run = run;
        throw error;
    }
}
