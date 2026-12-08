/// CmdStan sampling algorithms and their tuning parameters.
module cmdstan.hmc;

import cmdstan.json : JsonFile;
import cmdstan.sampling : SamplingException;
import std.exception : enforce;
import std.typecons : Nullable;

/// NUTS chooses its trajectory length, static HMC uses an integration time,
/// and fixed-parameter sampling keeps the initialized parameters unchanged.
enum Sampler { nuts, staticHmc, fixedParam }

/// Euclidean metric in the model's unconstrained parameter space.
enum Metric { unit, diagonal, dense }

/// Unset adaptation fields leave CmdStan's own settings in effect.
struct AdaptOptions
{
    /// Enable step-size and metric adaptation during warmup.
    Nullable!bool engaged;
    /// Target acceptance probability, from 0.1 up to but excluding 1.
    Nullable!double delta;
    /// Positive dual-averaging regularization, relaxation and offset.
    Nullable!double gamma, kappa, t0;
    /// Initial fast interval, first slow window and final fast interval (iterations).
    Nullable!uint initBuffer, window, termBuffer;
    /// Save the final metric and step size as JSON for each adaptive NUTS chain.
    /// Set SampleOptions.outputDir when using CompiledModel.sample. The file-oriented
    /// runSample writes the files under its explicit output directory.
    bool saveMetric;
}

/// Unset fields leave CmdStan's own HMC settings in effect.
struct HmcOptions
{
    /// Positive maximum NUTS tree depth, at most int.max.
    Nullable!uint maxDepth;
    /// Positive integration time for static HMC.
    Nullable!double integrationTime;
    /// Initial integrator step size (positive) and relative jitter (0 to 1).
    Nullable!double stepSize, stepSizeJitter;
    /// Alternative to stepSize, with one positive initial step size per chain in launch order.
    double[] chainStepSizes;
    /// CmdStan defaults to a diagonal metric.
    Nullable!Metric metric;
    /// Existing JSON files containing inv_metric. Supply one shared file or
    /// one per chain in launch order. A dense metric requires metric = Metric.dense.
    JsonFile[] metricFiles;
    /// Warmup adaptation settings.
    AdaptOptions adapt;
}

package(cmdstan) string realArg(double value)
{
    import std.format : format;
    return format!"%.17g"(value);
}

private void positive(string name, const ref Nullable!double value)
{
    import std.math : isFinite;
    enforce!SamplingException(value.isNull || (value.get.isFinite && value.get > 0),
                              name ~ " must be positive and finite");
}

package(cmdstan) void validateHmc(Sampler sampler, const ref HmcOptions h, uint chains, uint warmup)
{
    import std.algorithm : endsWith;
    import std.file : isFile, exists;
    enforce!SamplingException(sampler == Sampler.nuts || sampler == Sampler.staticHmc ||
                              sampler == Sampler.fixedParam, "Unknown sampler");
    if (sampler == Sampler.fixedParam)
    {
        enforce!SamplingException(h == HmcOptions.init, "HMC settings do not apply to fixed parameters");
        return;
    }
    enforce!SamplingException(h.maxDepth.isNull || (sampler == Sampler.nuts &&
        h.maxDepth.get > 0 && h.maxDepth.get <= int.max), "maxDepth requires NUTS and a positive CmdStan integer");
    enforce!SamplingException(sampler == Sampler.staticHmc || h.integrationTime.isNull,
                              "integrationTime requires static HMC");
    positive("integrationTime", h.integrationTime);
    positive("stepSize", h.stepSize);
    if (h.chainStepSizes.length)
    {
        import std.math : isFinite;
        enforce!SamplingException(h.stepSize.isNull && h.chainStepSizes.length == chains,
                                  "Use one shared stepSize or one chainStepSizes entry per chain");
        foreach (s; h.chainStepSizes)
            enforce!SamplingException(s > 0 && s.isFinite, "Per-chain step sizes must be positive and finite");
    }
    enforce!SamplingException(h.stepSizeJitter.isNull || (h.stepSizeJitter.get >= 0 &&
                              h.stepSizeJitter.get <= 1), "stepSizeJitter must be in [0, 1]");
    enforce!SamplingException(h.metric.isNull || (h.metric.get >= Metric.min && h.metric.get <= Metric.max),
                              "Unknown HMC metric");
    if (h.metricFiles.length)
    {
        enforce!SamplingException(h.metricFiles.length == 1 || h.metricFiles.length == chains,
                                  "Supply one metric file or one per chain");
        enforce!SamplingException(h.metric != Metric.unit, "A unit metric cannot use an inverse metric file");
        foreach (f; h.metricFiles)
            enforce!SamplingException(f.path.endsWith(".json") && exists(f.path) && isFile(f.path),
                                      "Expected an existing inverse metric JSON file: " ~ f.path);
    }
    auto a = h.adapt;
    if (a.engaged == false)
    {
        AdaptOptions disabled;
        disabled.engaged = false;
        enforce!SamplingException(a == disabled, "Adaptation settings require adaptation to be engaged");
    }
    else enforce!SamplingException(warmup > 0, "HMC requires warmup while adaptation is engaged");
    enforce!SamplingException(!a.saveMetric || sampler == Sampler.nuts, "saveMetric requires adaptive NUTS");
    enforce!SamplingException(a.delta.isNull || (a.delta.get >= 0.1 && a.delta.get < 1),
                              "delta must be in [0.1, 1)");
    positive("gamma", a.gamma);
    positive("kappa", a.kappa);
    positive("t0", a.t0);
}

package(cmdstan) JsonFile[] prepareMetrics(const ref HmcOptions h, string directory)
{
    import cmdstan.json : writeStanJson;
    import std.conv : to;
    import std.file : readText;
    import std.json : parseJSON, JSONType, JSONValue;
    import std.path : absolutePath, buildPath;
    JsonFile[] result;
    foreach (i, f; h.metricFiles)
    {
        auto path = absolutePath(f.path);
        try
        {
            auto json = parseJSON(readText(path));
            enforce!SamplingException(json.type == JSONType.object && "inv_metric" in json.object,
                                      "Missing inv_metric");
            if (auto type = "metric_type" in json.object)
            {
                // Saved metrics include a string field that Stan's numeric JSON reader rejects.
                auto expected = h.metric == Metric.dense ? "dense_e" : "diag_e";
                enforce!SamplingException(type.str == expected, "Expected saved metric type " ~ expected);
                path = buildPath(directory, "metric-" ~ i.to!string ~ ".json");
                JSONValue numeric;
                numeric["inv_metric"] = json["inv_metric"];
                writeStanJson(path, numeric);
            }
        }
        catch (Exception e)
        {
            throw new SamplingException("Invalid inverse metric " ~ f.path ~ ": " ~ e.msg);
        }
        result ~= JsonFile(path);
    }
    return result;
}

package(cmdstan) string[] samplerArgs(Sampler sampler, const ref HmcOptions h, size_t index)
{
    import std.conv : to;
    if (sampler == Sampler.fixedParam) return ["algorithm=fixed_param"];
    string[] args;
    auto a = h.adapt;
    if (a != AdaptOptions.init)
    {
        args ~= "adapt";
        if (!a.engaged.isNull) args ~= a.engaged.get ? "engaged=1" : "engaged=0";
        if (!a.delta.isNull) args ~= "delta=" ~ realArg(a.delta.get);
        if (!a.gamma.isNull) args ~= "gamma=" ~ realArg(a.gamma.get);
        if (!a.kappa.isNull) args ~= "kappa=" ~ realArg(a.kappa.get);
        if (!a.t0.isNull) args ~= "t0=" ~ realArg(a.t0.get);
        if (!a.initBuffer.isNull) args ~= "init_buffer=" ~ a.initBuffer.get.to!string;
        if (!a.window.isNull) args ~= "window=" ~ a.window.get.to!string;
        if (!a.termBuffer.isNull) args ~= "term_buffer=" ~ a.termBuffer.get.to!string;
        if (a.saveMetric) args ~= "save_metric=1";
    }
    if (sampler == Sampler.staticHmc || !h.maxDepth.isNull || !h.metric.isNull || h.metricFiles.length ||
        !h.stepSize.isNull || h.chainStepSizes.length || !h.stepSizeJitter.isNull)
    {
        args ~= "algorithm=hmc";
        if (!h.metric.isNull)
        {
            final switch (h.metric.get)
            {
                case Metric.unit: args ~= "metric=unit_e"; break;
                case Metric.diagonal: args ~= "metric=diag_e"; break;
                case Metric.dense: args ~= "metric=dense_e"; break;
            }
        }
        if (h.metricFiles.length)
            args ~= "metric_file=" ~ h.metricFiles[h.metricFiles.length == 1 ? 0 : index].path;
        if (!h.stepSize.isNull) args ~= "stepsize=" ~ realArg(h.stepSize.get);
        if (h.chainStepSizes.length) args ~= "stepsize=" ~ realArg(h.chainStepSizes[index]);
        if (!h.stepSizeJitter.isNull) args ~= "stepsize_jitter=" ~ realArg(h.stepSizeJitter.get);
        if (sampler == Sampler.staticHmc)
        {
            args ~= "engine=static";
            if (!h.integrationTime.isNull) args ~= "int_time=" ~ realArg(h.integrationTime.get);
        }
        else if (!h.maxDepth.isNull) args ~= ["engine=nuts", "max_depth=" ~ h.maxDepth.get.to!string];
    }
    return args;
}

unittest
{
    import std.exception : assertThrown;
    HmcOptions h;
    assert(!samplerArgs(Sampler.nuts, h, 0).length);
    assert(samplerArgs(Sampler.fixedParam, h, 0) == ["algorithm=fixed_param"]);
    h.maxDepth = 12;
    h.metric = Metric.dense;
    h.stepSize = 0.03125;
    h.stepSizeJitter = 1;
    h.adapt.delta = 0.9375;
    h.adapt.initBuffer = 0;
    h.adapt.window = 16;
    h.adapt.termBuffer = 3;
    h.adapt.saveMetric = true;
    validateHmc(Sampler.nuts, h, 2, 100);
    assert(samplerArgs(Sampler.nuts, h, 0) == ["adapt", "delta=0.9375", "init_buffer=0", "window=16",
        "term_buffer=3", "save_metric=1", "algorithm=hmc", "metric=dense_e", "stepsize=0.03125",
        "stepsize_jitter=1", "engine=nuts", "max_depth=12"]);
    assertThrown!SamplingException(validateHmc(Sampler.fixedParam, h, 1, 100));
    assertThrown!SamplingException(validateHmc(Sampler.staticHmc, h, 1, 100));
    h.adapt.engaged = false;
    assertThrown!SamplingException(validateHmc(Sampler.nuts, h, 1, 100));
    h = HmcOptions.init;
    h.adapt.delta = 1 - double.epsilon;
    assert(realArg(h.adapt.delta.get) == "0.99999999999999978", realArg(h.adapt.delta.get));
    foreach (delta; [0.09, 1.0, double.nan])
    {
        h.adapt.delta = delta;
        assertThrown!SamplingException(validateHmc(Sampler.nuts, h, 1, 100));
    }
    h = HmcOptions.init;
    h.stepSize = double.infinity;
    assertThrown!SamplingException(validateHmc(Sampler.nuts, h, 1, 100));
    h = HmcOptions.init;
    h.chainStepSizes = [1.0, 0.125];
    validateHmc(Sampler.nuts, h, 2, 100);
    assert(samplerArgs(Sampler.nuts, h, 1) == ["algorithm=hmc", "stepsize=0.125"]);
    assertThrown!SamplingException(validateHmc(Sampler.nuts, h, 1, 100));
}
