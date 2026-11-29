/// Standalone generated quantities from ordered, caller-owned fitted draw files.
module cmdstan.generated_quantities;

import cmdstan.csv : CsvException, MethodTable, readMethodCsv, stageFittedCsv;
import cmdstan.inference : InferenceException, InferenceOptions, MethodRun, executeMethod, inputPath;
import cmdstan.installation : chainCsvInputs;
import cmdstan.internal.workspace : newDirectory, removeArtifactDirectory;
import cmdstan.json : JsonFile, writeStanJson;
import cmdstan.model : CompiledModel;
import cmdstan.sampling : SampleFit;
import std.conv : to;
import std.exception : enforce;
import std.path : buildPath;

/// Standalone prediction settings. Inputs supply the parameter values for each draw.
struct GeneratedQuantitiesOptions
{
    /// Settings for each child process. Each fitted file gets its own timeout
    /// from launch and its own onStart callback. Initialization is invalid.
    InferenceOptions run;
    /// First CmdStan ID. Subsequent inputs increment both the ID and any
    /// explicit seed. Seeds wrap from uint.max to zero. IDs must fit an int.
    int firstId = 1;
}

/// Files for a completed invocation, in fitted input order.
struct GeneratedQuantitiesRun
{
    /// Parent containing the per-input runs and any native JSON data.
    string directory;
    /// Actual commands and logs in original input order.
    MethodRun[] processes;
    /// Actual output CSV paths, one per fitted input.
    string[] csvFiles;
    /// Number of selected input rows per file.
    size_t[] drawCounts;
}

/// Generated quantities grouped by input file. Group and row order match the fitted draws.
struct GeneratedQuantitiesResult
{
    /// Each owned table contains only variables from the model's generated quantities block.
    MethodTable[] groups;
    /// Caller-owned run files when retained, empty for imported or transient output.
    GeneratedQuantitiesRun artifacts;
}

private GeneratedQuantitiesRun executeGenerated(T)(string executable, auto ref const T data,
    const(string)[] files, GeneratedQuantitiesOptions options)
{
    enforce!InferenceException(files.length && files.length <= int.max && options.firstId >= 0 &&
        files.length - 1 <= cast(size_t)(int.max - options.firstId),
        "Expected fitted CSV files and nonnegative representable consecutive IDs");
    enforce!InferenceException(!options.run.initial.path.length && options.run.initRadius.isNull,
                               "Generated quantities takes fitted draws instead of initialization");
    auto inputs = chainCsvInputs!InferenceException(files, false);
    GeneratedQuantitiesRun run;
    run.directory = newDirectory(options.run.outputDir, "predictions-");
    bool retainFailure;
    scope (failure) if (!retainFailure) removeArtifactDirectory(run.directory);
    JsonFile input;
    static if (is(T == JsonFile)) input = JsonFile(inputPath(data.path));
    else
    {
        input = JsonFile(buildPath(run.directory, "data.json"));
        writeStanJson(input.path, data);
    }
    options.run.outputDir = run.directory;
    auto seed = options.run.seed;
    foreach (i, path; inputs)
    {
        // CmdStan 2.39's multi-input writer includes unlabeled constrained parameters.
        // Its single-input writer produces correctly labeled generated quantities.
        auto id = options.firstId + cast(int)i;
        if (!seed.isNull) options.run.seed = seed.get + cast(uint)i;
        size_t count;
        string[] stage(string directory)
        {
            count = stageFittedCsv(path, buildPath(directory, "fitted.csv"));
            return ["fitted_params=fitted.csv", "id=" ~ id.to!string];
        }
        try
        {
            auto process = executeMethod(executable, input, ["generate_quantities"], options.run, &stage);
            retainFailure = true;
            run.processes ~= process;
            run.csvFiles ~= process.csv;
            run.drawCounts ~= count;
        }
        catch (InferenceException e)
        {
            if (e.run.directory.length) retainFailure = true;
            if (retainFailure) e.msg ~= "\nPrediction directory: " ~ run.directory;
            throw e;
        }
        catch (Exception e)
        {
            if (!retainFailure) throw e;
            auto error = new InferenceException(e.msg ~ "\nPrediction directory: " ~ run.directory);
            error.run = run.processes[$-1];
            throw error;
        }
    }
    return run;
}

/++ Params:
        executable = Compiled Stan model with generated quantities.
        data = Borrowed JSON file for the prediction data.
        files = Ordered, distinct fitted CSV paths. Saved warmup, ADVI means and intermediate
            optimizer rows are excluded. Plain numeric CSVs supply all rows.
        outputDir = Parent directory for the caller-owned run, including staged fitted rows.
        options = Execution settings and first RNG stream ID. outputDir overrides run.outputDir.
    Returns: Command, logs and one generated CSV per input in the supplied order.
    Throws: Exception on malformed inputs, invalid options, process or file errors.
+/
GeneratedQuantitiesRun runGenerateQuantities(string executable, JsonFile data, const(string)[] files,
    string outputDir, GeneratedQuantitiesOptions options = GeneratedQuantitiesOptions.init)
{
    enforce!InferenceException(outputDir.length, "A retained output directory is required");
    options.run.outputDir = outputDir;
    return executeGenerated(executable, data, files, options);
}

/++ Params:
        files = Paths to compatible generate_quantities output CSVs in the desired group order.
    Returns: Owned generated quantities, usable after deleting the source files.
    Throws: CsvException for an empty group, inconsistent columns or malformed output.
        File errors propagate.
+/
GeneratedQuantitiesResult readGeneratedQuantities(const(string)[] files...)
{
    enforce!CsvException(files.length, "Expected generated quantities CSV files");
    GeneratedQuantitiesResult result;
    foreach (path; files)
    {
        auto table = readMethodCsv(path, "generate_quantities").table;
        enforce!CsvException(table.rowCount && (!result.groups.length ||
            table.columnNames == result.groups[0].columnNames), path ~ ": incompatible generated quantities output");
        result.groups ~= table;
    }
    return result;
}

/++ Params:
        T = Named native Stan data type or JsonFile.
        model = Open prediction model with parameter declarations compatible with the inputs.
        data = Prediction data, which may differ from the data originally fitted.
        files = Distinct fitted CSV files in desired order. Each input produces one group.
        options = Output retention, RNG and execution settings.
    Returns: Owned generated quantities. Successful transient runs release staged files and logs.
    Throws: Exception for incompatible draws, model/process failure, or malformed output.
+/
GeneratedQuantitiesResult generateQuantities(T)(CompiledModel model, auto ref const T data,
    const(string)[] files, GeneratedQuantitiesOptions options = GeneratedQuantitiesOptions.init)
{
    auto run = executeGenerated(model.executableForRun, data, files, options);
    size_t index;
    try
    {
        GeneratedQuantitiesResult result;
        foreach (i, path; run.csvFiles)
        {
            index = i;
            auto table = readMethodCsv(path, "generate_quantities").table;
            enforce!CsvException(table.rowCount == run.drawCounts[i] &&
                (!i || table.columnNames == result.groups[0].columnNames),
                path ~ ": expected a matching schema and one generated row per fitted draw");
            result.groups ~= table;
        }
        if (options.run.outputDir.length) result.artifacts = run;
        else removeArtifactDirectory(run.directory);
        return result;
    }
    catch (Exception e)
    {
        auto error = new InferenceException(e.msg ~ "\nPrediction directory: " ~ run.directory);
        error.run = run.processes[index];
        throw error;
    }
}

/++ Params:
        T = Named native Stan data type or JsonFile.
        model = Open prediction model with compatible parameters.
        data = Prediction data.
        fit = Sampling fit with retained or imported, still accessible source CSVs.
        options = Output retention, RNG and execution settings.
    Returns: One owned generated table for each chain, in the fit's order.
    Throws: Exception if original files are unavailable or generation fails.
+/
GeneratedQuantitiesResult generateQuantities(T)(CompiledModel model, auto ref const T data,
    const SampleFit fit, GeneratedQuantitiesOptions options = GeneratedQuantitiesOptions.init)
{
    enforce!InferenceException(fit.csvPaths.length, "Generated quantities needs retained sampling CSVs. " ~
        "Set SampleOptions.outputDir when sampling or supply existing fitted files.");
    return generateQuantities(model, data, fit.csvPaths, options);
}
