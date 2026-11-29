module cmdstan.internal.workspace;

import std.file : exists, mkdir, mkdirRecurse, tempDir;
import std.path : buildPath;
import std.uuid : randomUUID;

package(cmdstan) enum installMarker = ".cmdstand-installing";

package(cmdstan) bool makeCompatiblePath(string path)
{
    import std.algorithm : canFind;
    foreach (c; path)
        if (c < 32 || " \t#$%&'()*;<>?[]^`{|}!\"".canFind(c)) return false;
    return true;
}

package(cmdstan) string fullPath(string path)
{
    version (Windows)
    {
        import core.sys.windows.windows : DWORD, GetFullPathNameW;
        import std.algorithm : startsWith;
        import std.utf : toUTF16z, toUTF8;
        import std.windows.syserror : wenforce;

        // Extended-length and device paths already name their OS namespace.
        if (path.startsWith(`\\?\`) || path.startsWith(`\\.\`)) return path;
        auto name = path.toUTF16z;
        wchar[] buffer;
        for (;;)
        {
            auto length = GetFullPathNameW(name, cast(DWORD) buffer.length, buffer.ptr, null);
            wenforce(length, "Resolving path " ~ path);
            if (length < buffer.length) return toUTF8(buffer[0 .. length]);
            buffer.length = length;
        }
    }
    else
    {
        import std.algorithm : endsWith, startsWith;
        import std.path : absolutePath, buildNormalizedPath, pathSplitter;
        auto absolute = absolutePath(path);
        // A trailing slash requires a directory. POSIX also gives an initial
        // double slash implementation-defined semantics.
        if (absolute.endsWith("/") || absolute.endsWith("/.") || absolute.startsWith("//"))
            return absolute;
        foreach (component; absolute.pathSplitter)
            if (component == "..") return absolute;
        return buildNormalizedPath(absolute);
    }
}

version (Posix) unittest
{
    import cmdstan.json : writeStanJson;
    import std.exception : assertThrown;
    import std.file : FileException, readText, rmdirRecurse, symlink, write;
    auto root = newDirectory(tempDir(), "cmdstand-path-");
    scope (exit) rmdirRecurse(root);
    auto actual = buildPath(root, "actual");
    auto child = buildPath(actual, "child");
    mkdirRecurse(child);
    auto aliasPath = buildPath(root, "alias");
    symlink(child, aliasPath);
    auto linkedParent = buildPath(aliasPath, "..");
    auto sentinel = buildPath(root, "data.json");
    write(sentinel, "original");
    assertThrown!FileException(readText(fullPath(buildPath(sentinel, "..", "data.json"))));
    writeStanJson(buildPath(linkedParent, "data.json"), ["x": 2]);
    assert(readText(sentinel) == "original");
    assert(readText(buildPath(actual, "data.json")) == `{"x":2}`);
    auto run = newDirectory(buildPath(linkedParent, "new"), "run-");
    assert(exists(run) && exists(buildPath(actual, "new")) && !exists(buildPath(root, "new")));
}

version (Windows) unittest
{
    import std.file : getcwd;
    import std.path : driveName, filenameCmp;
    auto cwd = getcwd();
    auto drive = driveName(cwd);
    if (drive.length == 2 && drive[1] == ':')
    {
        auto name = "cmdstand-future-\u03b8.json";
        assert(filenameCmp(fullPath(drive ~ name), buildPath(cwd, name)) == 0);
        assert(filenameCmp(fullPath(`\` ~ name), drive ~ `\` ~ name) == 0);
    }
    auto extended = `\\?\C:\folder\..\name.`;
    assert(fullPath(extended) == extended);
}

// Resolve an existing directory through filesystem links, including Windows junctions.
package(cmdstan) string resolvedDirectory(string path)
{
    version (Windows)
    {
        import core.sys.windows.windows;
        import std.utf : toUTF16z, toUTF8;
        import std.windows.syserror : wenforce;
        auto handle = CreateFileW(path.toUTF16z, 0,
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, null, OPEN_EXISTING,
            FILE_FLAG_BACKUP_SEMANTICS, null);
        wenforce(handle != INVALID_HANDLE_VALUE, "Opening directory " ~ path);
        scope (exit) CloseHandle(handle);
        wchar[] buffer;
        for (;;)
        {
            auto length = GetFinalPathNameByHandleW(handle, buffer.ptr, cast(DWORD) buffer.length, 0);
            wenforce(length, "Resolving directory " ~ path);
            if (length < buffer.length) return toUTF8(buffer[0 .. length]);
            buffer.length = length;
        }
    }
    else version (Posix)
    {
        import core.stdc.stdlib : free;
        import core.sys.posix.stdlib : realpath;
        import std.exception : errnoEnforce;
        import std.string : fromStringz, toStringz;
        auto resolved = realpath(path.toStringz, null);
        errnoEnforce(resolved !is null, "Resolving directory " ~ path);
        scope (exit) free(resolved);
        return resolved.fromStringz.idup;
    }
}

package(cmdstan) string newDirectory(string parent, string prefix)
{
    parent = fullPath(parent.length ? parent : tempDir());
    mkdirRecurse(parent);
    auto path = buildPath(parent, prefix ~ randomUUID().toString);
    version (Posix)
    {
        import core.sys.posix.sys.stat : posixMkdir = mkdir;
        import std.exception : errnoEnforce;
        import std.string : toStringz;
        import std.conv : octal;
        errnoEnforce(posixMkdir(path.toStringz, octal!700) == 0, "Creating " ~ path);
    }
    else mkdir(path);
    return path;
}

// Removing a run or model can race a short-lived Windows file lock.
package(cmdstan) void removeArtifactDirectory(string path)
{
    import std.file : FileException, rmdirRecurse;
    version (Windows)
    {
        import core.sys.windows.winerror : ERROR_ACCESS_DENIED, ERROR_SHARING_VIOLATION;
        import core.thread : Thread;
        import core.time : msecs;
        for (int attempt = 0; ; ++attempt)
        {
            try { rmdirRecurse(path); return; }
            catch (FileException e)
            {
                if (attempt == 7 || (e.errno != ERROR_SHARING_VIOLATION && e.errno != ERROR_ACCESS_DENIED))
                    throw e;
                Thread.sleep((10 << attempt).msecs);
            }
        }
    }
    else rmdirRecurse(path);
}
