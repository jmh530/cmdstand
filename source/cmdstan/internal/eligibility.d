/// Internal comparison of build inputs for the supported stock installations.
module cmdstan.internal.eligibility;

import cmdstan.installation : CmdStan, CompileOptions;
import cmdstan.internal.buildrecord : buildInputs, comparableSettings, defaultMake, prepareSource;
import cmdstan.internal.workspace : fullPath, newDirectory, removeArtifactDirectory;
import std.algorithm : canFind, sort;
import std.digest : toHexString;
import std.digest.sha : SHA256, sha256Of;
import std.file : DirEntry, exists, isFile, read, readText;
import std.json : JSONType, JSONValue, parseJSON;
import std.path : buildPath, extension, isAbsolute, pathSeparator;
import std.process : environment;

version (OSX) private enum stockCxx = "clang++";
else private enum stockCxx = "g++";

// SHA-256 over the concatenated binary SHA-256 digests of the release files
// below, in this order. A changed rule could read arbitrary additional inputs.
private enum ruleFiles = ["makefile", "make/stanc", "make/program", "make/tests", "make/command",
    "stan/lib/stan_math/make/compiler_flags", "stan/lib/stan_math/make/dependencies",
    "stan/lib/stan_math/make/libraries"];

package(cmdstan) struct StockInputs
{
    string digest;
    string reason;
}

package(cmdstan) StockInputs stockInputs(string root, string release, CompileOptions options)
{
    string expected;
    switch (release)
    {
        case "2.39.0": expected = "6B97AA727F3B13F1A84536DACFC74BB2E05D0BCE1607D66AEFF2DD76F93A8947"; break;
        case "2.40.0": expected = "A08B4E28168652968737CC516CDC6BCBBAE61448CE4DD83C0C52B6AE328CACB9"; break;
        default: return StockInputs(null, "Unrecognized CmdStan release");
    }
    if (options.make.length) return StockInputs(null, "Custom Make executable");
    try
    {
        foreach (file; ["GNUmakefile", "make/local", "make/ucrt"])
            if (exists(buildPath(root, file))) return StockInputs(null, "Custom Make configuration: " ~ file);

        auto env = environment.toAA;
        foreach (key; ["MAKEFLAGS", "GNUMAKEFLAGS", "MAKEFILES", "MFLAGS", "MAKEOVERRIDES",
                      "STAN", "MATH", "COMPILE.cpp", "LINK.cpp", "OUTPUT_OPTION"])
            if (env.get(key, "").length) return StockInputs(null, "Make override: " ~ key);

        SHA256 rules;
        rules.start();
        foreach (file; ruleFiles)
        {
            auto bytes = read(buildPath(root, file));
            rules.put(bytes.sha256Of[]);
            // Reject inherited overrides of variables used by these rules.
            // Stock host inputs are covered by the environment digest below.
            import std.algorithm : splitter;
            import std.ascii : isAlphaNum;
            foreach (word; (cast(string) bytes).splitter!(c => !isAlphaNum(c) && c != '_'))
                if (word.length && word in env &&
                    !["OS", "PATH", "HOME", "USER", "SHELL", "PROCESSOR_ARCHITECTURE",
                      "PROCESSOR_ARCHITEW6432"].canFind(word))
                    return StockInputs(null, "Make override: " ~ word);
        }
        if (rules.finish.toHexString != expected)
            return StockInputs(null, "Modified CmdStan Make rules");

        SHA256 inputs;
        inputs.start();
        void add(string value)
        {
            inputs.put(cast(const(ubyte)[]) value);
            inputs.put(0);
        }
        add(expected);
        // NUL cannot occur in an environment name or value. Keep values,
        // including credentials, out of the record and diagnostics.
        foreach (key; env.keys.sort)
        {
            add(key);
            add(env[key]);
        }
        // Detect replacement or a new earlier match on PATH without executing
        // a tool. These stamps are best effort, not binary content hashes.
        version (Windows) enum tools = [defaultMake ~ ".exe", stockCxx ~ ".exe"];
        else enum tools = [defaultMake, stockCxx];
        import std.array : split;
        import std.conv : to;
        void addTool(string path)
        {
            auto entry = DirEntry(path);
            add(path);
            add(entry.size.to!string);
            add(entry.timeLastModified.stdTime.to!string);
        }
        version (Windows) addTool(buildPath(root, "bin", "stanc.exe"));
        else addTool(buildPath(root, "bin", "stanc"));
        foreach (tool; tools)
        {
            string found;
            foreach (dir; environment.get("PATH", "").split(pathSeparator))
            {
                auto candidate = buildPath(dir.length && isAbsolute(dir) ? dir : buildPath(root, dir), tool);
                if (exists(candidate) && isFile(candidate))
                {
                    found = candidate;
                    break;
                }
            }
            if (!found.length) return StockInputs(null, "Cannot locate stock build tool: " ~ tool);
            addTool(found);
        }
        return StockInputs(inputs.finish.toHexString.idup);
    }
    catch (Exception e) { return StockInputs(null, "Could not inspect stock build inputs"); }
}

// Empty means the recorded inputs are eligible. Artifact checks belong to
// the eventual cache owner. Every incomplete observation returns a reason.
package(cmdstan) string rebuildReason(CmdStan stan, string source, CompileOptions options, string recordPath)
{
    version (Windows) enum suffix = ".exe";
    else enum suffix = "";
    try
    {
        auto saved = parseJSON(readText(recordPath));
        if (saved["formatVersion"].integer != 2) return "Unsupported build record";
        auto stock = stockInputs(stan.path, stan.versionString, options);
        if (stock.reason.length) return stock.reason;
        if (saved["make"].str != defaultMake) return "Previous build used a custom Make executable";
        auto settings = saved["makeSettings"];
        if (!comparableSettings(settings)) return "Incomplete recorded Make settings";
        import std.string : strip;
        if (settings["CXX"].str != stockCxx ||
            settings["STANCFLAGS"].str.strip != (options.warnPedantic ? "--warn-pedantic" : "") ||
            settings["STAN_THREADS"].str != (options.enableThreads ? "true" : ""))
            return "Recorded compiler or flags differ from the requested stock build";
        if (saved["stockInputs"].type != JSONType.string) return "Previous build configuration was unknown";
        if (saved["stockInputs"].str != stock.digest) return "Build configuration changed";

        source = fullPath(source);
        if (extension(source) != ".stan") return "Expected a Stan source file";
        auto directory = newDirectory(options.stagingRoot, "cmdstand-check-");
        scope (exit) removeArtifactDirectory(directory);
        auto prepared = prepareSource(buildPath(stan.path, "bin", "stanc" ~ suffix), source,
                                      directory, buildPath(directory, "stanc.log"), options);
        auto current = buildInputs(prepared, stan.path, stan.versionString, options);
        foreach (key, value; current.object)
            if (saved[key] != value) return "Changed build input: " ~ key;
        return null;
    }
    catch (Exception e) { return "Could not compare build inputs: " ~ e.msg; }
}
