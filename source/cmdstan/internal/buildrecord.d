module cmdstan.internal.buildrecord;

import cmdstan.installation : CompilationException, CompileOptions;
import cmdstan.internal.workspace : copyFileContents;
import std.algorithm : canFind;
import std.array : join;
import std.conv : to;
import std.exception : enforce;
import std.file : exists, isDir, readText, write;
import std.json : JSONType, JSONValue;
import std.path : absolutePath, baseName, buildPath, dirName;
import std.process : Config, spawnProcess, wait;
import std.stdio : File, stdin;

version (Windows) package(cmdstan) enum defaultMake = "mingw32-make";
else package(cmdstan) enum defaultMake = "make";

package(cmdstan) struct PreparedSource
{
    string stem;
    string sourceSha256;
    string[] includePaths;
}

package(cmdstan) string[] sourceIncludePaths(const(string)[] includePaths)
{
    string[] paths = ["."];
    foreach (path; includePaths)
    {
        enforce!CompilationException(path.length, "Empty Stan include directory");
        // Let the filesystem resolve .. after following directory symlinks.
        auto resolved = absolutePath(path);
        enforce!CompilationException(exists(resolved) && isDir(resolved) && !resolved.canFind(','),
            "Expected a Stan include directory with no comma in its path: " ~ resolved);
        paths ~= resolved;
    }
    return paths;
}

private void runStanc(string stanc, string source, string[] paths, string[] flags,
                      string destination, string log)
{
    auto output = File(destination, "wb");
    auto err = File(log, "ab");
    auto status = wait(spawnProcess([stanc] ~ flags ~ ["--include-paths=" ~ paths.join(","), source],
        stdin, output, err, null, Config.none, dirName(source)));
    enforce!CompilationException(status == 0, "stanc exited with code " ~ status.to!string);
}

package(cmdstan) JSONValue inspectSource(string stanc, string source, string[] paths,
                                         string directory, string log)
{
    import std.json : parseJSON;
    auto infoPath = buildPath(directory, "model-info.json");
    runStanc(stanc, source, paths, ["--info"], infoPath, log);
    return parseJSON(readText(infoPath));
}

package(cmdstan) PreparedSource prepareSource(string stanc, string source, string directory,
                                             string log, CompileOptions options)
{
    import std.digest : digest, toHexString;
    import std.digest.sha : SHA256;
    auto paths = sourceIncludePaths(options.includePaths);
    auto info = inspectSource(stanc, source, paths, directory, log);
    auto stem = modelStem(baseName(source)[0 .. $ - ".stan".length]);
    auto staged = buildPath(directory, stem ~ ".stan");
    if ("included_files" in info.object && info["included_files"].array.length)
        runStanc(stanc, source, paths, ["--auto-format", "--canonicalize=includes"], staged, log);
    else
        copyFileContents(source, staged);
    paths[0] = dirName(source);
    auto input = File(staged, "rb");
    auto hash = digest!SHA256(input.byChunk(64 * 1024)).toHexString.idup;
    return PreparedSource(stem, hash, paths);
}

// Record global Make settings after upstream rules and our requested overrides
// have been read. $(info) works with GNU Make 3.81 and does not invoke a shell.
private enum settingNames = ["STANCFLAGS", "STAN_THREADS", "CMDSTAN_MAIN_O", "PRECOMPILED_MODEL_HEADER",
                             "MAKE_VERSION", "CXX", "CXX_TYPE", "CXX_VERSION", "CXXFLAGS", "CXXFLAGS_PROGRAM",
                             "CPPFLAGS", "LDFLAGS", "LDLIBS", "ARCH"];
private enum settingsBegin = "cmdstand build settings begin";
private enum settingsEnd = "cmdstand build settings end";

// The stock rules derive these flags from other Make variables. Their
// definitions and inputs are covered separately by the stock configuration.
package(cmdstan) bool comparableSettings(JSONValue settings)
{
    if (settings.type != JSONType.object) return false;
    foreach (name; settingNames)
    {
        auto value = name in settings.object;
        if (!value) return false;
        if (value.type == JSONType.string) continue;
        if (value.type != JSONType.null_ ||
            !["CMDSTAN_MAIN_O", "PRECOMPILED_MODEL_HEADER", "CXXFLAGS", "CXXFLAGS_PROGRAM",
              "CPPFLAGS", "LDFLAGS", "LDLIBS"].canFind(name)) return false;
    }
    return settings["CXX"].str.length && settings["MAKE_VERSION"].str.length &&
           settings["CXX_VERSION"].str.length;
}

unittest
{
    JSONValue settings;
    foreach (name; settingNames) settings[name] = "";
    assert(!comparableSettings(settings));
    settings["MAKE_VERSION"] = "4.4";
    settings["CXX"] = "g++";
    settings["CXX_VERSION"] = "13";
    settings["CXXFLAGS_PROGRAM"] = JSONValue.init;
    assert(comparableSettings(settings));
    settings["STANCFLAGS"] = JSONValue.init;
    assert(!comparableSettings(settings));
    settings["STANCFLAGS"] = "";
    settings.object.remove("CXXFLAGS_PROGRAM");
    assert(!comparableSettings(settings));
}

package(cmdstan) string buildRecordMakefile(bool warnPedantic)
{
    string fragment;
    if (warnPedantic)
        fragment = "ifeq ($(filter --warn-pedantic,$(STANCFLAGS)),)\n" ~
                   "override STANCFLAGS += --warn-pedantic\nendif\n";
    fragment ~= "$(info " ~ settingsBegin ~ ")\n";
    foreach (name; settingNames)
    {
        // Recursive definitions can depend on $@ or run Make functions. Only
        // the recipe can expand them in the proper context.
        auto raw = "$(value " ~ name ~ ")";
        auto deferred = "$(and $(filter recursive,$(flavor " ~ name ~ ")),$(findstring $$," ~ raw ~ "))";
        fragment ~= "$(info " ~ name ~ "$(if " ~ deferred ~ ",?,=" ~ raw ~ "))\n";
    }
    return fragment ~ "$(info " ~ settingsEnd ~ ")\n";
}

private JSONValue readBuildSettings(string log)
{
    import std.utf : UTFException, validate;
    // Compiler diagnostics may use a local encoding. Decode only values
    // destined for JSON, leaving unrelated log lines as raw bytes.
    static char[] trimCR(char[] line)
    {
        while (line.length && line[$ - 1] == '\r') line = line[0 .. $ - 1];
        return line;
    }
    auto file = File(log, "rb");
    auto lines = file.byLine();
    JSONValue settings;
    while (!lines.empty)
    {
        bool begins = trimCR(lines.front) == settingsBegin;
        lines.popFront();
        if (!begins) continue;
        // A missing or multiline setting cannot be compared reliably. A Make
        // restart may emit a new block after it remakes an included makefile.
        settings = JSONValue.init;
        JSONValue block;
        foreach (name; settingNames)
        {
            if (lines.empty) return settings;
            auto line = trimCR(lines.front);
            if (line.length <= name.length || line[0 .. name.length] != name) break;
            if (line[name.length .. $] == "?")
            {
                block[name] = JSONValue.init;
                lines.popFront();
                continue;
            }
            if (line[name.length] != '=') break;
            auto value = line[name.length + 1 .. $];
            try { validate(value); }
            catch (UTFException e) { break; }
            block[name] = value.idup;
            lines.popFront();
        }
        if (!lines.empty && trimCR(lines.front) == settingsEnd &&
            block.type == JSONType.object && block.object.length == settingNames.length)
            settings = block;
    }
    return settings;
}

unittest
{
    import cmdstan.internal.workspace : newDirectory, removeArtifactDirectory;
    auto directory = newDirectory(null, "cmdstand-build-settings-");
    scope (exit) removeArtifactDirectory(directory);
    auto log = buildPath(directory, "build.log");
    string block = settingsBegin ~ "\r\n";
    foreach (name; settingNames)
        block ~= name ~ (name == "CPPFLAGS" ? "= -DVALUE=a=b " : "=") ~ "\r\n";
    write(log, "diagnostic \xff\n" ~ block ~ settingsEnd ~ "\r\n");
    auto settings = readBuildSettings(log);
    assert(settings["CPPFLAGS"].str == " -DVALUE=a=b ");
    assert(settings["STANCFLAGS"].str == "");
    import std.string : replace;
    write(log, block.replace("CXXFLAGS_PROGRAM=", "CXXFLAGS_PROGRAM?") ~ settingsEnd ~ "\n");
    settings = readBuildSettings(log);
    assert(settings["CXXFLAGS_PROGRAM"].type == JSONType.null_ && settings["STANCFLAGS"].str == "");
    write(log, block.replace("STANCFLAGS=", "STANCFLAGS=\xff") ~ settingsEnd ~ "\n");
    assert(readBuildSettings(log).type == JSONType.null_);
    write(log, block ~ settingsEnd ~ "\n" ~ settingsBegin ~ "\nSTANCFLAGS=incomplete\n");
    assert(readBuildSettings(log).type == JSONType.null_);
    write(log, "custom Make wrapper output\n");
    assert(readBuildSettings(log).type == JSONType.null_);
}

package(cmdstan) JSONValue buildInputs(PreparedSource source, string installation,
                                      string release, CompileOptions options)
{
    import std.system : instructionSetArchitecture, os;
    JSONValue record;
    record["formatVersion"] = 2;
    record["sourceStem"] = source.stem;
    record["sourceSha256"] = source.sourceSha256;
    record["includePaths"] = source.includePaths;
    record["installation"] = installation;
    record["cmdstanVersion"] = release;
    record["hostOS"] = os.to!string;
    record["hostArchitecture"] = instructionSetArchitecture.to!string;
    record["enableThreads"] = options.enableThreads;
    record["warnPedantic"] = options.warnPedantic;
    return record;
}

package(cmdstan) void writeBuildRecord(string directory, PreparedSource source, string installation,
                                      string release, string make, CompileOptions options, string log,
                                      string stockDigest)
{
    auto record = buildInputs(source, installation, release, options);
    record["make"] = make;
    auto settings = readBuildSettings(log);
    record["makeSettings"] = settings;
    record["stockInputs"] = settings.type == JSONType.object && stockDigest.length
                          ? JSONValue(stockDigest) : JSONValue.init;
    write(buildPath(directory, "build-record.json"), record.toPrettyString);
}

private string modelStem(string name)
{
    import std.ascii : isAlpha, isAlphaNum;
    import std.digest : toHexString;
    import std.digest.sha : sha256Of;
    bool valid = name.length && isAlpha(name[0]);
    foreach (c; name) valid = valid && (isAlphaNum(c) || c == '_');
    if (valid) return name;

    // Keep non-identifier filenames recognizable and distinguish e.g. "a-b" and "a b".
    string stem = "m_";
    foreach (c; name[0 .. (name.length > 160 ? 160 : name.length)])
        stem ~= isAlphaNum(c) ? c : '_';
    return stem ~ "_" ~ name.sha256Of.toHexString[0 .. 12].idup;
}

unittest
{
    assert(modelStem("bernoulli") == "bernoulli");
    assert(modelStem("a b") != modelStem("a-b"));
}
