/// Internal comparison of build inputs for the supported stock installations.
module cmdstan.internal.eligibility;

import cmdstan.installation : CmdStan, CompileOptions;
import cmdstan.internal.buildrecord : buildInputs, comparableSettings, defaultMake, prepareSource;
import cmdstan.internal.workspace : newDirectory, removeArtifactDirectory;
import std.algorithm : canFind, sort;
import std.digest : toHexString;
import std.digest.sha : SHA256, sha256Of;
import std.file : DirEntry, exists, isFile, read, readText;
import std.json : JSONType, JSONValue, parseJSON;
import cmdstan.internal.workspace : fullPath;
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

// Recognize the variable syntax used by the pinned release rules. Literal
// words in recipes, filenames and comments do not declare Make variables.
private string inheritedRuleVariable(string rules, string[string] env)
{
    import std.algorithm : findSplit;
    import std.regex : ctRegex, matchAll;
    import std.string : lineSplitter;
    enum name = "[A-Za-z_][A-Za-z_0-9.]*";
    enum reference = `\$[({](` ~ name ~ `)(?=[)}:])`;
    enum directive = `^[ \t]*(?:ifdef|ifndef|define)[ \t]+(` ~ name ~ `)\b`;
    enum assignment = `^[ \t]*(?:override[ \t]+)?(` ~ name ~ `)[ \t]*[?:+]?=`;
    foreach (line; rules.lineSplitter)
    {
        auto code = line.findSplit("#")[0];
        foreach (match; code.matchAll(ctRegex!(reference ~ "|" ~ directive ~ "|" ~ assignment)))
        {
            foreach (i; 1 .. match.length)
            {
                auto variable = match[i];
                if (variable.length && variable in env &&
                    !["OS", "PATH", "HOME", "USER", "SHELL", "PROCESSOR_ARCHITECTURE",
                      "PROCESSOR_ARCHITEW6432"].canFind(variable))
                    return variable;
            }
        }
    }
    return null;
}

unittest
{
    enum rules = "# $(COMMENT)\nfile_$(A)_$(B):\nifdef STAN_THREADS\n" ~
                 "override CXXFLAGS += $(COMPILE.cpp) # $(OTHER)\nendif\n";
    assert(!inheritedRuleVariable(rules, ["_": "/usr/bin/dub", "file_": "", "COMMENT": "", "OTHER": ""]));
    foreach (key; ["A", "B", "STAN_THREADS", "CXXFLAGS", "COMPILE.cpp"])
        assert(inheritedRuleVariable(rules, [key: ""]) == key);
}

private string findTool(string tool, string path, string root)
{
    import std.array : split;
    foreach (dir; path.split(pathSeparator))
    {
        version (Posix)
        {
            // Make and its compiler can resolve a relative entry from
            // different working directories.
            if (!dir.length || !isAbsolute(dir)) return null;
        }
        auto candidate = buildPath(dir.length && isAbsolute(dir) ? dir : buildPath(root, dir), tool);
        if (!exists(candidate) || !isFile(candidate)) continue;
        version (Posix)
        {
            import core.sys.posix.unistd : access, X_OK;
            import std.string : toStringz;
            if (access(candidate.toStringz, X_OK) != 0) continue;
        }
        return candidate;
    }
    return null;
}

version (Posix) unittest
{
    import std.conv : octal;
    import std.file : mkdir, setAttributes, write;
    auto root = newDirectory(null, "cmdstand-tool-");
    scope (exit) removeArtifactDirectory(root);
    auto bin = buildPath(root, "bin");
    mkdir(bin);
    auto first = buildPath(root, "g++");
    auto second = buildPath(bin, "g++");
    write(first, "");
    write(second, "");
    setAttributes(first, octal!600);
    setAttributes(second, octal!700);
    auto path = root ~ ":" ~ bin;
    assert(findTool("g++", path, root) == second);
    setAttributes(first, octal!700);
    assert(findTool("g++", path, root) == first);
    assert(!findTool("g++", ".:" ~ path, root));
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
            if (auto variable = inheritedRuleVariable(cast(string) bytes, env))
                return StockInputs(null, "Make override: " ~ variable);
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
            auto found = findTool(tool, environment.get("PATH", ""), root);
            if (!found.length) return StockInputs(null, "Cannot locate stock build tool: " ~ tool);
            addTool(found);
        }
        return StockInputs(inputs.finish.toHexString.idup);
    }
    catch (Exception e) { return StockInputs(null, "Could not inspect stock build inputs"); }
}

// Empty means the recorded inputs are eligible. Artifact checks belong to
// BuildCache. Every incomplete observation returns a reason.
package(cmdstan) string rebuildReason(CmdStan stan, string source, CompileOptions options, string recordPath)
{
    JSONValue currentInputs()
    {
        version (Windows) enum suffix = ".exe";
        else enum suffix = "";
        source = fullPath(source);
        import std.exception : enforce;
        enforce(extension(source) == ".stan", "Expected a Stan source file");
        auto directory = newDirectory(options.stagingRoot, "cmdstand-check-");
        scope (exit) removeArtifactDirectory(directory);
        auto prepared = prepareSource(buildPath(stan.path, "bin", "stanc" ~ suffix), source,
                                      directory, buildPath(directory, "stanc.log"), options);
        return buildInputs(prepared, stan.path, stan.versionString, options);
    }
    return rebuildReason(stockInputs(stan.path, stan.versionString, options), options, recordPath, currentInputs());
}

package(cmdstan) string rebuildReason(StockInputs stock, CompileOptions options, string recordPath,
                                     lazy JSONValue current)
{
    try
    {
        auto saved = parseJSON(readText(recordPath));
        if (saved["formatVersion"].integer != 2) return "Unsupported build record";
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

        foreach (key, value; current.object)
            if (saved[key] != value) return "Changed build input: " ~ key;
        return null;
    }
    catch (Exception e) { return "Could not compare build inputs: " ~ e.msg; }
}
