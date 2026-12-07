/// Select an existing CmdStan installation and build Stan models.
module cmdstan.installation;

import cmdstan.internal.workspace;
import cmdstan.internal.buildcache : BuildCache;
import cmdstan.internal.buildrecord : buildInputs, buildRecordMakefile, defaultMake, prepareSource, writeBuildRecord;
import cmdstan.internal.eligibility : rebuildReason, stockInputs;
import cmdstan.csv : SummaryTable, readSummaryCsv;
import cmdstan.model : CompiledModel;
import cmdstan.sampling : tail;
import std.algorithm : canFind, startsWith, endsWith;
import std.array : split;
import std.conv : to;
import std.exception : basicExceptionCtors, enforce;
import std.file;
import std.json : JSONValue;
import std.path : absolutePath, baseName, buildPath, dirName, expandTilde, extension;
import std.process : Config, ProcessException, environment, execute, spawnProcess, wait;
import std.stdio : File, stdin;
import std.string : splitLines, strip;

version (Windows) private enum suffix = ".exe";
else private enum suffix = "";

/// Invalid or undiscoverable CmdStan installation.
class InstallationException : Exception { mixin basicExceptionCtors; }
/// Invalid summary inputs or an unsuccessful stansummary invocation.
class SummaryException : Exception { mixin basicExceptionCtors; }
/// Invalid diagnostic inputs or an unsuccessful diagnose invocation.
class DiagnoseException : Exception { mixin basicExceptionCtors; }

// Discovery and the optional installer must agree on the default location.
package(cmdstan) string installHome()
{
    import std.path : isAbsolute;
    version (Windows) auto home = environment.get("USERPROFILE", "");
    else auto home = expandTilde("~");
    enforce!InstallationException(home.length && isAbsolute(home),
        "Cannot locate the user's home directory; specify a CmdStan path explicitly");
    return home;
}

package(cmdstan) string defaultInstallParent()
{
    return buildPath(installHome(), ".cmdstan");
}

/// Model inspection or compilation failed. When compilation retained a build directory,
/// inspect `directory` and its build.log if present.
class CompilationException : Exception
{
    /// Owned staging directory retained after a build attempt.
    string directory;
    mixin basicExceptionCtors;
}

/// Settings for building a model with an existing CmdStan installation.
struct CompileOptions
{
    /// Parent for unique build directories. GNU Make must accept this path.
    string stagingRoot;
    /// GNU Make executable path or command. Empty selects the platform default.
    string make;
    /// Additional Stan include directories in search order, after the model's
    /// directory. Relative paths start at the caller's working directory.
    string[] includePaths;
    /// Request stanc's pedantic warnings during translation. Defaults to false.
    bool warnPedantic;
    /// Request STAN_THREADS=true for this build. By default, use the installation's settings.
    bool enableThreads;
    /// Caller-owned cache directory. Empty (default) always compiles fresh.
    string cacheDir;
    /// Bypass lookup and publish a fresh eligible build in cacheDir. Defaults to false.
    bool forceRebuild;
}

/// An existing CmdStan installation used to build models and run its command-line tools.
struct CmdStan
{
    private string root, release;

    /// Returns: Absolute path of the selected installation.
    @property string path() const @safe pure nothrow { return root; }
    /// Returns: CmdStan version from the installation makefile.
    @property string versionString() const @safe pure nothrow { return release; }

    /++ Params:
            path = Existing CmdStan root containing makefile and bin/stanc.
        Returns: An installation bound to its absolute root.
        Throws: InstallationException if the installation is incomplete.
    +/
    static CmdStan at(string path)
    {
        enforce!InstallationException(path.length, "Empty CmdStan path");
        auto root = fullPath(path);
        auto manifest = buildPath(root, "makefile");
        auto stanc = buildPath(root, "bin", "stanc" ~ suffix);
        enforce!InstallationException(exists(manifest) && isFile(manifest) && exists(stanc) &&
            isFile(stanc), "Incomplete CmdStan installation: " ~ root);
        // The installer creates its marker before extracting any upstream tools.
        // Check it after the tools exist so discovery cannot accept an in-progress build.
        enforce!InstallationException(!exists(buildPath(root, installMarker)),
                                      "CmdStan installation has not finished: " ~ root);
        foreach (line; readText(manifest).splitLines)
        {
            auto kv = line.split(":=");
            if (kv.length == 2 && kv[0].strip == "CMDSTAN_VERSION")
            {
                auto release = kv[1].strip;
                enforce!InstallationException(release.length, "Missing CmdStan version: " ~ manifest);
                return CmdStan(root, release);
            }
        }
        throw new InstallationException("Missing CMDSTAN_VERSION: " ~ manifest);
    }

    /++ Returns: Installation specified by CMDSTAN or newest stable cmdstan-X.Y.Z
            installation under the user's ~/.cmdstan directory.
        Throws: InstallationException if no usable installation is found.
    +/
    static CmdStan discover()
    {
        if ("CMDSTAN" in environment) return at(environment["CMDSTAN"]);
        return findRelease(defaultInstallParent());
    }

    /++ Params:
            source = Existing Stan program to check with the installation's stanc compiler.
            includePaths = Optional directories searched for includes, after the model directory.
        Returns: Owned stanc --info JSON. CmdStan 2.39 and 2.40 describe inputs,
            parameters, transformed parameters and generated quantities by name, type
            and number of dimensions. Data-dependent sizes are determined at runtime.
            A successful check requires no C++ compilation.
        Throws: CompilationException for an invalid source, include path, or stanc failure.
            Compiler diagnostics are included in the message. The check removes
            its temporary files and leaves the exception directory empty.
            File errors can propagate.
    +/
    JSONValue modelInfo(string source, const(string)[] includePaths = null) const
    {
        import cmdstan.internal.buildrecord : inspectSource, sourceIncludePaths;
        source = absolutePath(source);
        enforce!CompilationException(root.length && exists(source) && isFile(source) && extension(source) == ".stan",
                                     "Expected an installation and a Stan source file: " ~ source);
        auto paths = sourceIncludePaths(includePaths);
        auto directory = newDirectory(null, "cmdstand-info-");
        scope (exit) removeArtifactDirectory(directory);
        auto log = buildPath(directory, "stanc.log");
        try { return inspectSource(buildPath(root, "bin", "stanc" ~ suffix), source, paths, directory, log); }
        catch (Exception e)
        {
            throw new CompilationException(source ~ ": " ~ e.msg ~ (exists(log) ? "\n" ~ tail(log) : ""));
        }
    }

    /++ Params:
            source = Existing .stan file. Its directory is searched first for includes.
            options = Build settings and optional cache directory. With cacheDir set,
                reuse a matching stock build unless forceRebuild is true.
        Returns: A compiled model with privately owned files and its original build log.
            Call close when finished. Cached files remain available to later calls.
        Throws: CompilationException for invalid include directories or if
            translation, the upstream build or cache publication fails. Additional directory paths
            must be representable in stanc's comma-separated search list.
    +/
    CompiledModel compile(string source, CompileOptions options = CompileOptions.init) const
    {
        source = absolutePath(source);
        enforce!CompilationException(exists(source) && isFile(source) && extension(source) == ".stan",
                                     "Expected a Stan source file: " ~ source);
        auto directory = newDirectory(options.stagingRoot, "cmdstand-");
        auto log = buildPath(directory, "build.log");
        try
        {
            foreach (p; [root, directory])
                enforce!CompilationException(makeCompatiblePath(p),
                    "GNU Make requires a compatible installation and staging path: " ~ p);
            auto stanc = buildPath(root, "bin", "stanc" ~ suffix);
            auto prepared = prepareSource(stanc, source, directory, log, options);
            string make = options.make.length ? options.make : defaultMake;
            auto target = buildPath(directory, prepared.stem ~ suffix);
            // Upstream Make may update shared installation objects even for a fresh target.
            synchronized
            {
                auto lockFile = installationLockFile(root);
                lockFile.lock();
                BuildCache cache;
                File cacheLock;
                if (options.cacheDir.length)
                {
                    cache = BuildCache(options.cacheDir, root, source);
                    cacheLock = cache.lock();
                }
                auto stock = stockInputs(root, release, options);
                auto eligible = (string record) => !rebuildReason(stock, options, record,
                    buildInputs(prepared, root, release, options)).length;
                if (cache.slot.length && stock.digest.length && !options.forceRebuild)
                {
                    auto hit = cache.restore(directory, baseName(target), eligible);
                    if (hit.length)
                        return new CompiledModel(directory, hit, source, root, release,
                                                 buildPath(dirName(hit), "build.log"));
                }
                auto output = File(log, "ab");
                import std.string : replace;
                auto makeTarget = target;
                version (Windows) makeTarget = target.replace("\\", "/");
                string[] command = [make];
                if (options.enableThreads) command ~= "STAN_THREADS=true";
                // Read the record fragment after CmdStan and its make/local settings.
                auto fragment = buildPath(directory, "build-record.mk");
                write(fragment, buildRecordMakefile(options.warnPedantic));
                version (Windows) fragment = fragment.replace("\\", "/");
                auto makefile = "makefile";
                // Ordinary builds previously used GNU Make's default search order.
                // Pedantic builds explicitly selected CmdStan's makefile.
                if (!options.warnPedantic && exists(buildPath(root, "GNUmakefile")))
                    makefile = "GNUmakefile";
                command ~= ["-f", makefile, "-f", fragment];
                auto status = wait(spawnProcess(command ~ makeTarget, stdin, output, output, null,
                                                Config.none, root));
                enforce!CompilationException(status == 0 && exists(target),
                                              "GNU Make failed (exit " ~ status.to!string ~ ")");
                output.close();
                if (stock.digest.length && stockInputs(root, release, options).digest != stock.digest)
                    stock.digest = null;
                writeBuildRecord(directory, prepared, root, release, make, options, log, stock.digest);
                if (cache.slot.length && stock.digest.length && eligible(buildPath(directory, "build-record.json")))
                    cache.publish(target);
            }
            return new CompiledModel(directory, target, source, root, release, log);
        }
        catch (Exception e)
        {
            auto error = new CompilationException(source ~ ": " ~ e.msg ~ "\nBuild directory: " ~ directory ~
                                                  (exists(log) ? "\n" ~ tail(log) : ""));
            error.directory = directory;
            throw error;
        }
    }

    /++ Params:
            csvPaths = One or more caller-owned CmdStan chain CSV files from one fit.
        Returns: The installed stansummary tool's default statistics across the
            supplied chains, with numeric output requested at 17 significant digits.
            Temporary summary and log files are removed before returning.
        Throws: SummaryException for missing or repeated input files, incomplete
            saved warmup, invalid warmup settings, or a tool failure.
            CsvException for malformed summary output. I/O exceptions for filesystem errors.
    +/
    SummaryTable summary(const(string)[] csvPaths...) const
    {
        enforce!SummaryException(root.length && csvPaths.length,
            "Expected a CmdStan installation and at least one chain CSV");
        auto program = buildPath(root, "bin", "stansummary" ~ suffix);
        enforce!SummaryException(exists(program) && isFile(program), "Missing stansummary: " ~ program);
        auto inputs = chainCsvInputs!SummaryException(csvPaths);
        auto directory = newDirectory(null, "cmdstand-summary-");
        scope (exit) removeArtifactDirectory(directory);
        auto csv = buildPath(directory, "summary.csv");
        auto log = buildPath(directory, "summary.log");
        int status;
        try
        {
            auto output = File(log, "wb");
            status = wait(spawnProcess([program, "--csv_filename=" ~ csv, "--sig_figs=17"] ~ inputs,
                stdin, output, output));
        }
        catch (ProcessException e)
        {
            throw new SummaryException(program ~ ": " ~ e.msg);
        }
        enforce!SummaryException(status == 0, "stansummary exited with code " ~ status.to!string ~ "\n" ~ tail(log));
        return readSummaryCsv(csv);
    }

    /++ Run CmdStan's sampler diagnostics on the saved chains from one HMC fit.

        The selected installation's `diagnose` executable checks the available
        sampler columns for divergences, transitions that hit maximum tree depth,
        and poor energy exploration (low E-BFMI). It also checks parameter draws
        for low effective sample size and high split R-hat.

        Params:
            csvPaths = Paths to one or more distinct CmdStan sampling CSV files.
                Pass the paths individually or as an array. Relative paths start
                at the current working directory. For a fit retained with
                `SampleOptions.outputDir`, use the CSV path from each entry in
                `fit.artifacts.chains`. The caller retains ownership of the files.
        Returns: The tool's human-readable report as a string, including any
            sampling problems it found. The report remains usable after the
            caller removes the chain files.
        Throws: `DiagnoseException` if no paths are supplied, an input is missing
            or repeated, or the saved warmup settings or boundary are invalid.
            It also indicates that the executable is unavailable, failed, or
            skipped a requested file. For a nonzero exit, the exception message
            includes the exit code and captured output. Filesystem errors may
            raise I/O exceptions.
    +/
    string diagnose(const(string)[] csvPaths...) const
    {
        enforce!DiagnoseException(root.length && csvPaths.length,
            "Expected a CmdStan installation and at least one chain CSV");
        auto program = buildPath(root, "bin", "diagnose" ~ suffix);
        enforce!DiagnoseException(exists(program) && isFile(program), "Missing diagnose: " ~ program);
        auto inputs = chainCsvInputs!DiagnoseException(csvPaths);
        try
        {
            auto result = execute([program] ~ inputs);
            enforce!DiagnoseException(result.status == 0,
                "diagnose exited with code " ~ result.status.to!string ~ "\n" ~ result.output);
            // Both supported releases report skipped files first and can exit zero
            // if another input was readable (e.g. a path disappeared after validation).
            enforce!DiagnoseException(!result.output.startsWith("File "), result.output);
            return result.output;
        }
        catch (ProcessException e)
        {
            throw new DiagnoseException(program ~ ": " ~ e.msg);
        }
    }

    ///
    unittest
    {
        // Run this after saving both chains from the same fit.
        void printDiagnostics(CmdStan stan, string firstChain, string secondChain)
        {
            import std.stdio : write;
            auto report = stan.diagnose(firstChain, secondChain);
            write(report);
        }
    }

    private static CmdStan findRelease(string parent)
    {
        uint[] best;
        CmdStan selected;
        if (exists(parent) && isDir(parent))
            foreach (entry; dirEntries(parent, SpanMode.shallow))
            {
                auto name = baseName(entry.name);
                if (!entry.isDir || !name.startsWith("cmdstan-")) continue;
                auto parts = name[8 .. $].split(".");
                if (parts.length != 3) continue;
                try
                {
                    uint[] numbers;
                    foreach (part; parts) numbers ~= part.to!uint;
                    if (best.length && numbers <= best) continue;
                    auto candidate = at(entry.name);
                    if (candidate.versionString != name[8 .. $]) continue;
                    selected = candidate;
                    best = numbers;
                }
                catch (Exception) { continue; }
            }
        enforce!InstallationException(best.length, "Set CMDSTAN to an existing installation; searched " ~ parent);
        return selected;
    }

    unittest
    {
        import std.exception : assertThrown;
        auto home = newDirectory(null, "discovery-");
        scope (exit) rmdirRecurse(home);
        version (Windows) enum homeVariable = "USERPROFILE";
        else enum homeVariable = "HOME";
        auto priorHome = environment.get(homeVariable, null);
        bool homeWasSet = homeVariable in environment;
        scope (exit)
        {
            if (homeWasSet) environment[homeVariable] = priorHome;
            else environment.remove(homeVariable);
        }
        environment[homeVariable] = home;
        auto parent = buildPath(home, ".cmdstan");
        assert(defaultInstallParent() == parent);
        foreach (v; ["2.9.0", "2.40.0", "2.39.0", "2.99.0-rc1"])
        {
            auto p = buildPath(parent, "cmdstan-" ~ v);
            mkdirRecurse(buildPath(p, "bin"));
            write(buildPath(p, "makefile"), "CMDSTAN_VERSION := " ~ v);
            write(buildPath(p, "bin", "stanc" ~ suffix), "");
        }
        mkdir(buildPath(parent, "cmdstan-3.0.0"));
        assert(findRelease(parent).versionString == "2.40.0");
        assertThrown!InstallationException(at(buildPath(parent, "cmdstan-3.0.0")));
        auto previous = environment.get("CMDSTAN", null);
        bool wasSet = "CMDSTAN" in environment;
        scope (exit)
        {
            if (wasSet) environment["CMDSTAN"] = previous;
            else environment.remove("CMDSTAN");
        }
        environment.remove("CMDSTAN");
        auto newest = buildPath(parent, "cmdstan-2.40.0");
        auto marker = buildPath(newest, installMarker);
        write(marker, "2.40.0");
        assertThrown!InstallationException(at(newest));
        assert(discover().versionString == "2.39.0");
        environment["CMDSTAN"] = newest;
        assertThrown!InstallationException(discover());
        remove(marker);
        assert(discover().versionString == "2.40.0");
        environment["CMDSTAN"] = buildPath(parent, "cmdstan-2.9.0");
        assert(discover().versionString == "2.9.0");
        environment["CMDSTAN"] = buildPath(parent, "missing");
        assertThrown!InstallationException(discover());
    }
}

private struct FileIdentity
{
    ulong device, index;
}

version (Windows)
{
    import core.sys.windows.windef : HANDLE;

    private FileIdentity handleIdentity(HANDLE handle, string path)
    {
        import core.sys.windows.winbase : BY_HANDLE_FILE_INFORMATION, GetFileInformationByHandle;
        import std.windows.syserror : wenforce;
        BY_HANDLE_FILE_INFORMATION info;
        wenforce(GetFileInformationByHandle(handle, &info), path);
        return FileIdentity(info.dwVolumeSerialNumber,
            (cast(ulong) info.nFileIndexHigh << 32) | info.nFileIndexLow);
    }
}

private FileIdentity fileIdentity(File file)
{
    version (Windows) return handleIdentity(file.windowsHandle, file.name);
    else version (Posix)
    {
        import core.sys.posix.sys.stat : fstat, stat_t;
        import std.exception : errnoEnforce;
        stat_t info;
        errnoEnforce(fstat(file.fileno, &info) == 0, file.name);
        return FileIdentity(info.st_dev, info.st_ino);
    }
}

// Upstream Make writes shared objects in the installation regardless of which
// path a caller used to reach it. Keep the lock itself in the shared temp dir.
package(cmdstan) File installationLockFile(string root)
{
    version (Windows)
    {
        import core.sys.windows.windows;
        import std.utf : toUTF16z;
        import std.windows.syserror : wenforce;
        auto handle = CreateFileW(root.toUTF16z, 0,
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, null, OPEN_EXISTING,
            FILE_FLAG_BACKUP_SEMANTICS, null);
        wenforce(handle != INVALID_HANDLE_VALUE, "Opening CmdStan directory " ~ root);
        scope (exit) CloseHandle(handle);
        auto id = handleIdentity(handle, root);
    }
    else version (Posix)
    {
        import core.sys.posix.sys.stat : stat, stat_t;
        import std.exception : errnoEnforce;
        import std.string : toStringz;
        stat_t info;
        errnoEnforce(stat(root.toStringz, &info) == 0, "Inspecting CmdStan directory " ~ root);
        auto id = FileIdentity(info.st_dev, info.st_ino);
    }
    auto name = "cmdstand-build-" ~ id.device.to!string ~ "-" ~ id.index.to!string ~ ".lock";
    return File(buildPath(tempDir(), name), "a+b");
}

package(cmdstan) string[] chainCsvInputs(E)(const(string)[] paths, bool checkWarmup = true)
{
    string[] inputs;
    bool[FileIdentity] seen;
    foreach (path; paths)
    {
        enforce!E(path.length && exists(path) && isFile(path), "Missing chain CSV: " ~ path);
        auto file = File(path, "rb");
        if (paths.length > 1)
        {
            auto id = fileIdentity(file);
            enforce!E(id !in seen, "Repeated chain CSV: " ~ path);
            seen[id] = true;
        }
        if (checkWarmup) checkWarmupBoundary!E(file);
        inputs ~= fullPath(path);
    }
    return inputs;
}

private void checkWarmupBoundary(E)(File file)
{
    import std.conv : ConvException;
    import std.string : indexOf;
    bool headerRead, saved, fixedParam;
    size_t warmup, thin = 1, remaining;
    foreach (line; file.byLine())
    {
        // Upstream stops skipping saved warmup at a '#' in column one.
        if (headerRead)
        {
            if (line.startsWith("#"))
            {
                enforce!E(remaining == 0, file.name ~ ": comment before the end of saved warmup");
                return;
            }
            auto row = line.strip;
            if (!row.length) continue;
            enforce!E(remaining && row[0] != '#', file.name ~ ": expected saved warmup rows followed by a comment");
            --remaining;
            continue;
        }
        if (!line.startsWith("#"))
        {
            if (!saved || !warmup || fixedParam) return;
            remaining = 1 + (warmup - 1) / thin;
            headerRead = true;
            continue;
        }
        auto eq = line.indexOf('=');
        if (eq < 0) continue;
        auto key = line[1 .. eq].strip;
        auto value = line[eq + 1 .. $].strip;
        if (value.endsWith(" (Default)")) value = value[0 .. $ - " (Default)".length].strip;
        switch (key)
        {
            case "algorithm": fixedParam = value == "fixed_param"; break;
            case "save_warmup":
                enforce!E(["1", "0", "true", "false"].canFind(value),
                    file.name ~ ": invalid save_warmup");
                saved = value == "1" || value == "true";
                break;
            case "num_warmup":
                try { warmup = value.to!size_t; }
                catch (ConvException) { throw new E(file.name ~ ": invalid num_warmup"); }
                break;
            case "thin":
                try { thin = value.to!size_t; }
                catch (ConvException) { throw new E(file.name ~ ": invalid thin"); }
                enforce!E(thin > 0, file.name ~ ": thin must be positive");
                break;
            default: break;
        }
    }
    enforce!E(!headerRead, file.name ~ ": missing comment after saved warmup");
}

unittest
{
    import std.exception : assertThrown;
    auto root = newDirectory(null, "summary-inputs-");
    scope (exit) removeArtifactDirectory(root);
    auto path = buildPath(root, "chain.csv");
    enum saved = "# save_warmup = true (Default)\n# num_warmup = 3\n# thin = 2\n";
    write(path, saved ~ "lp__,x\n1,2\n  # not a boundary\n");
    assertThrown!SummaryException(chainCsvInputs!SummaryException([path]));
    foreach (rows; ["1,2\n# early comment\n1,2\n", "1,2\n1,2\n1,2\n"])
    {
        write(path, saved ~ "lp__,x\n" ~ rows ~ "# Adaptation terminated\n1,3\n");
        assertThrown!SummaryException(chainCsvInputs!SummaryException([path]));
        assertThrown!DiagnoseException(chainCsvInputs!DiagnoseException([path]));
    }
    foreach (badThin; ["0", "invalid"])
    {
        write(path, saved ~ "# thin = " ~ badThin ~ "\nlp__,x\n1,2\n# Adaptation terminated\n");
        assertThrown!SummaryException(chainCsvInputs!SummaryException([path]));
    }
    write(path, saved ~ "lp__,x\n1,2\n\n1,2\n# Adaptation terminated\n1,3\n");
    assert(chainCsvInputs!SummaryException([path]) == [path]);
    assertThrown!SummaryException(chainCsvInputs!SummaryException([path, path]));
    enum fixture = "tests/fixtures/bernoulli-2.39.0.csv";
    assertThrown!SummaryException(chainCsvInputs!SummaryException([fixture, absolutePath(fixture)]));
    version (Posix)
    {
        auto aliasPath = buildPath(root, "alias.csv");
        symlink(path, aliasPath);
        assertThrown!SummaryException(chainCsvInputs!SummaryException([path, aliasPath]));
    }
    foreach (setting; ["# num_warmup = 0\n", "# save_warmup = 0\n", "# algorithm = fixed_param\n"])
    {
        write(path, saved ~ setting ~ "lp__,x\n1,2\n");
        assert(chainCsvInputs!SummaryException([path]) == [path]);
    }
}
