/// Command-line installation of supported official CmdStan release archives.
module cmdstan.installer;

import cmdstan.internal.workspace : fullPath, installMarker, makeCompatiblePath, newDirectory,
                                    removeArtifactDirectory, resolvedDirectory;
import cmdstan.installation : defaultInstallParent;
import std.algorithm : canFind;
import std.conv : to;
import std.digest : digest, toHexString;
import std.digest.sha : SHA256;
import std.exception : enforce;
import std.file : exists, isFile, mkdir, mkdirRecurse, remove, rename;
import std.path : buildPath, dirName, expandTilde;
import std.process : environment, execute, spawnProcess, wait;
import std.stdio : File, stdin, stdout, stderr, writeln;
import std.string : toLower;

private struct Release
{
    string number, archive, sha256;
}

private Release selectRelease(string number)
{
    string hash, suffix;
    version (linux)
    {
        version (X86_64) suffix = "";
        else version (AArch64) suffix = "-linux-arm64";
        else throw new Exception("The installer supports x86-64 and AArch64 Linux; " ~
                                 "install CmdStan manually for this architecture and set CMDSTAN");
    }
    switch (number)
    {
        case "2.39.0":
            hash = suffix.length ? "58f0366614120f0f7be56179bb8f89a350af05f037ab5db32f8042fc05b5a587"
                                 : "ffe03c29c9f139d77deeb156a2a0911ebf0742ae38311c739f4fcea3bc4f8909";
            break;
        case "2.40.0":
            hash = suffix.length ? "c31e9f45a701c47f547381080ee804bf7e2428aace68eff68d4262b5c406aa63"
                                 : "26d21c9737b35728e926f9b7a5d7362b38dc23e2e7d5e166c890e1fa74dac90c";
            break;
        default: throw new Exception("Supported CmdStan releases are 2.39.0 and 2.40.0");
    }
    return Release(number, "cmdstan-" ~ number ~ suffix ~ ".tar.gz", hash);
}

private string checksum(string path)
{
    auto file = File(path, "rb");
    return digest!SHA256(file.byChunk(64 * 1024)).toHexString.toLower;
}

private void run(string[] args, string directory)
{
    import std.process : Config;
    auto status = wait(spawnProcess(args, stdin, stdout, stderr, null, Config.none, directory));
    enforce(status == 0, args[0] ~ " exited with code " ~ status.to!string);
}

private void downloadRelease(Release release, string archive, string scratch)
{
    auto url = "https://github.com/stan-dev/cmdstan/releases/download/v" ~ release.number ~ "/" ~ release.archive;
    writeln("Downloading ", url);
    stdout.flush();
    version (Windows) enum curl = "curl.exe";
    else enum curl = "curl";
    run([curl, "--disable", "--fail", "--show-error", "--location", "--proto", "=https",
        "--proto-redir", "=https", "--output", archive, url], scratch);
}

// Copy only the bytes. Windows file copies also inherit the source's read-only
// attribute, which prevents removal of installer-owned scratch files.
private void copyArchive(string source, string destination)
{
    auto input = File(source, "rb");
    auto output = File(destination, "wb");
    foreach (chunk; input.byChunk(64 * 1024))
        output.rawWrite(chunk);
    output.close();
}

private string prepareArchive(alias download = downloadRelease)(Release release, string scratch,
                                                                string local, string cache)
{
    auto archive = buildPath(scratch, release.archive);
    auto cached = cache.length ? buildPath(cache, release.archive) : null;
    if (local.length)
    {
        copyArchive(local, archive);
    }
    else
    {
        if (cached.length && exists(cached))
        {
            // Verify the bytes in private storage. Another installer can replace
            // the cache entry without changing the file passed to tar.
            auto snapshot = buildPath(scratch, "cache.tar.gz");
            try
            {
                enforce(isFile(cached), "Expected a regular archive file");
                copyArchive(cached, snapshot);
                enforce(checksum(snapshot) == release.sha256, "SHA-256 mismatch");
                return snapshot;
            }
            catch (Exception e) { stderr.writeln("Ignoring cached archive ", cached, ": ", e.msg); }
        }
        download(release, archive, scratch);
    }
    enforce(checksum(archive) == release.sha256,
            "SHA-256 mismatch for " ~ (local.length ? local : release.archive));
    if (cached.length)
    {
        try
        {
            auto staging = newDirectory(cache, ".cmdstand-archive-");
            scope (exit) removeArtifactDirectory(staging);
            auto verified = buildPath(staging, release.archive);
            copyArchive(archive, verified);
            rename(verified, cached);
        }
        catch (Exception e) { stderr.writeln("Could not cache ", cached, ": ", e.msg); }
    }
    return archive;
}

version (Windows)
{
    private enum make = "mingw32-make";
    private enum exe = ".exe";
}
else
{
    private enum make = "make";
    private enum exe = "";
}

private void buildInstallation(string target, string archive, uint jobs)
{
    version (Windows) auto tar = buildPath(environment["SystemRoot"], "System32", "tar.exe");
    else enum tar = "tar";
    writeln("Extracting the verified archive to ", target);
    stdout.flush();
    run([tar, "-xzf", archive, "--strip-components", "1"], target);
    writeln("Building CmdStan in ", target);
    stdout.flush();
    run([make, "-j" ~ jobs.to!string, "build"], target);
    foreach (name; ["stanc", "stansummary", "diagnose"])
        enforce(isFile(buildPath(target, "bin", name ~ exe)), "Missing CmdStan tool: " ~ name);
    run([buildPath(target, "bin", "stanc" ~ exe), "--version"], target);
}

private string expandHome(string path)
{
    version (Windows)
    {
        import cmdstan.installation : installHome;
        if (path == "~") return installHome();
        if (path.length >= 2 && path[0] == '~' && (path[1] == '/' || path[1] == '\\'))
            return buildPath(installHome(), path[2 .. $]);
        return path;
    }
    else return expandTilde(path);
}

unittest
{
    version (Windows)
    {
        import cmdstan.installation : installHome;
        assert(expandHome("~") == installHome());
        assert(expandHome("~/.cmdstan") == defaultInstallParent());
        assert(expandHome(`~\.cmdstan`) == defaultInstallParent());
        assert(expandHome("~cache") == "~cache");
    }
}

private string installTarget(Release release, string parent)
{
    enforce(parent.length, "Expected an installation parent directory");
    parent = fullPath(expandHome(parent));
    version (Posix)
    {
        mkdirRecurse(parent);
        parent = resolvedDirectory(parent);
    }
    auto target = buildPath(parent, "cmdstan-" ~ release.number);
    enforce(makeCompatiblePath(target), "Select a Make-compatible installation path without spaces: " ~ target);
    return target;
}

private void install(alias build = buildInstallation)(Release release, string target, string local,
                                                      bool cache, uint jobs)
{
    enforce(jobs != 0, "Expected at least one build job");
    auto parent = dirName(target);
    enforce(!exists(target), "Destination already exists: " ~ target);
    auto scratch = newDirectory(parent, ".cmdstand-download-");
    scope (exit) removeArtifactDirectory(scratch);
    auto archive = prepareArchive(release, scratch, local, cache ? buildPath(parent, "cmdstan-archives") : null);

    // mkdir claims a new destination even when two installers finished downloading together.
    mkdir(target);
    auto marker = buildPath(target, installMarker);
    import std.file : write;
    write(marker, release.number);
    try { build(target, archive, jobs); }
    catch (Exception e)
    {
        throw new Exception("Failed to install CmdStan in " ~ target ~ ": " ~ e.msg ~
            ". Inspect the incomplete directory and remove it before retrying.", e);
    }
    remove(marker);
}

unittest
{
    import cmdstan.installation : CmdStan, InstallationException;
    import std.exception : assertThrown;
    import std.file : readText, write;
    auto workspace = newDirectory(null, "i");
    scope (exit) removeArtifactDirectory(workspace);
    auto archive = buildPath(workspace, "test.tar.gz");
    write(archive, "fixture archive bytes");
    version (Windows)
    {
        import core.sys.windows.windows : FILE_ATTRIBUTE_READONLY;
        import std.file : getAttributes, setAttributes;
        auto original = getAttributes(archive);
        setAttributes(archive, original | FILE_ATTRIBUTE_READONLY);
    }
    scope (exit) { version (Windows) setAttributes(archive, original); }
    Release release = selectRelease("2.40.0");
    assertThrown(selectRelease("../unknown"));
    string dest(string parent) { return buildPath(parent, "cmdstan-" ~ release.number); }
    auto parent = buildPath(workspace, "p");
    assertThrown(installTarget(release, buildPath(workspace, "a b")));
    auto target = dest(parent);
    uint calls;
    void build(string target, string verified, uint jobs)
    {
        ++calls;
        assert(jobs == 3 && verified != archive && readText(verified) == "fixture archive bytes");
        mkdirRecurse(buildPath(target, "bin"));
        write(buildPath(target, "makefile"), "CMDSTAN_VERSION := 2.40.0");
        write(buildPath(target, "bin", "stanc" ~ exe), "");
        assertThrown!InstallationException(CmdStan.at(target));
        // A second caller cannot acquire the destination during the build.
        assertThrown(install!build(release, target, archive, false, jobs));
    }
    assertThrown(install!build(release, target, archive, true, 3));
    assert(!calls && !exists(target) && !exists(buildPath(parent, "cmdstan-archives", release.archive)));
    import std.file : SpanMode, dirEntries;
    import std.range : empty;
    assert(dirEntries(parent, ".cmdstand-download-*", SpanMode.shallow).empty);
    release.sha256 = checksum(archive);
    assertThrown(install!build(release, target, archive, false, 0));
    install!build(release, target, archive, true, 3);
    assert(dirEntries(parent, ".cmdstand-download-*", SpanMode.shallow).empty);
    version (Windows) assert(getAttributes(archive) & FILE_ATTRIBUTE_READONLY);
    assert(calls == 1 && CmdStan.at(target).versionString == release.number);
    assertThrown(install!build(release, target, archive, false, 3));
    assert(calls == 1 && exists(buildPath(target, "bin", "stanc" ~ exe)));
    auto cache = buildPath(parent, "cmdstan-archives");
    auto scratch = buildPath(workspace, "s");
    mkdir(scratch);
    auto cached = buildPath(cache, release.archive);
    size_t downloads;
    void download(Release selected, string path, string directory)
    {
        assert(selected.archive == release.archive && directory == scratch);
        ++downloads;
        write(path, readText(archive));
    }
    assert(readText(prepareArchive!download(release, scratch, "", cache)) == readText(archive));
    assert(downloads == 0);
    write(cached, "corrupted cache");
    assert(readText(prepareArchive!download(release, scratch, "", cache)) == readText(archive));
    assert(downloads == 1 && readText(cached) == readText(archive));
    assert(readText(prepareArchive!download(release, scratch, "", cache)) == readText(archive));
    assert(downloads == 1);
    // An explicitly supplied archive must pass even when the cache is valid.
    auto damaged = buildPath(workspace, "damaged.tar.gz");
    write(damaged, "wrong local archive");
    assertThrown(prepareArchive!download(release, scratch, damaged, cache));
    assert(downloads == 1 && readText(cached) == readText(archive));
    // A cache path occupied by a regular file cannot prevent a verified install.
    assert(readText(prepareArchive!download(release, scratch, archive, damaged)) == readText(archive));
    auto broken = dest(buildPath(workspace, "incomplete"));
    void fail(string path, string verified, uint jobs)
    {
        throw new Exception("failed build fixture");
    }
    assertThrown(install!fail(release, broken, archive, false, 1));
    assert(exists(buildPath(broken, installMarker)));
    assertThrown!InstallationException(CmdStan.at(broken));
}

private void checkToolchain()
{
    auto info = execute([make, "--version"]);
    enforce(info.status == 0 && info.output.canFind("GNU Make"), "Expected GNU Make on PATH: " ~ make);
    version (OSX) enum compiler = "clang++";
    else enum compiler = "g++";
    // Upstream Make interprets user-provided CXX and any flags in it.
    if (!environment.get("CXX", "").length)
        enforce(execute([compiler, "--version"]).status == 0, "Expected C++ compiler on PATH: " ~ compiler);
}

package(cmdstan) int runInstaller(string[] args)
{
    import std.getopt : defaultGetoptPrinter, getopt;
    try
    {
        string number = "2.40.0", parent, archive;
        uint jobs = 1;
        bool cache;
        void setArchive(string option, string value)
        {
            enforce(value.length, "Expected a path for --archive");
            archive = value;
        }
        // getopt otherwise consumes the next argument as the value of "--archive=".
        enforce(!args.canFind("--archive="), "Expected a path for --archive");
        auto options = getopt(args, "release", "Supported release (2.39.0 or 2.40.0; default 2.40.0)", &number,
            "dir", "Installation parent (default ~/.cmdstan)", &parent,
            "archive", "Use an existing official release archive without downloading", &setArchive,
            "cache", "Reuse verified downloads under DIR/cmdstan-archives", &cache,
            "jobs", "Number of Make build jobs (default 1)", &jobs);
        if (options.helpWanted)
        {
            defaultGetoptPrinter("Install a supported CmdStan release", options.options);
            return 0;
        }
        enforce(args.length == 1, "Unexpected argument; use --help for usage");
        auto release = selectRelease(number);
        if (parent is null) parent = defaultInstallParent();
        checkToolchain();
        auto target = installTarget(release, parent);
        if (archive.length) archive = expandHome(archive);
        install(release, target, archive, cache, jobs);
        writeln("Installed CmdStan ", number, " in ", target);
        return 0;
    }
    catch (Exception e) { stderr.writeln(e.msg); return 1; }
}

unittest
{
    // Help bypasses toolchain checks. Invalid values must still fail during parsing.
    assert(runInstaller(["cmdstand-install", "--archive", "", "--help"]) == 1);
    assert(runInstaller(["cmdstand-install", "--archive=", "--help"]) == 1);
    assert(runInstaller(["cmdstand-install", "--release=2.38.0"]) == 1);
}
