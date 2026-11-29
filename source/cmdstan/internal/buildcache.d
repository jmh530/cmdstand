/// File storage for one source model. Callers hold the slot lock while using it.
module cmdstan.internal.buildcache;

import cmdstan.internal.workspace : newDirectory, removeArtifactDirectory, resolvedDirectory;
import std.digest : digest, toHexString;
import std.digest.sha : SHA256, sha256Of;
import std.file : copy, exists, mkdirRecurse, readText, remove, rename, write;
import std.json : JSONValue, parseJSON;
import std.path : absolutePath, baseName, buildPath, dirName;
import std.stdio : File;
import std.typecons : Yes;
import std.uuid : UUID;

package(cmdstan) struct BuildCache
{
    string slot;

    this(string root, string installation, string source)
    {
        auto key = (installation ~ "\0" ~ source).sha256Of.toHexString.idup;
        // Let the filesystem interpret links and .. before deriving slot paths.
        auto path = absolutePath(root);
        mkdirRecurse(path);
        slot = buildPath(resolvedDirectory(path), "cmdstand-v1", key);
        mkdirRecurse(slot);
    }

    // Opening this file never truncates it. Keep the returned File in scope
    // until the lookup, build and publication are complete.
    File lock()
    {
        auto file = File(buildPath(slot, "lock"), "a+b");
        file.lock();
        return file;
    }

    private string current()
    {
        try
        {
            auto name = readText(buildPath(slot, "current"));
            if (name.length == 36 && UUID(name).toString == name)
                return buildPath(slot, name);
        }
        catch (Exception e) {}
        return null;
    }

    private static string checksum(string path)
    {
        auto file = File(path, "rb");
        return digest!SHA256(file.byChunk(64 * 1024)).toHexString.idup;
    }

    // Use only names selected by the wrapper. Paths from the manifest never
    // become file access paths.
    private static string[] artifacts(string executable, bool tbb)
    {
        string[] files = [executable, "build.log", "build-record.json"];
        version (Windows) if (tbb) files ~= "tbb.dll";
        return files;
    }

    void publish(string target)
    {
        auto previous = current();
        auto entry = newDirectory(slot, "");
        auto name = baseName(entry);
        bool published;
        scope (failure) if (!published) removeArtifactDirectory(entry);
        auto source = dirName(target);
        bool tbb;
        version (Windows) tbb = exists(buildPath(source, "tbb.dll"));
        JSONValue manifest;
        JSONValue hashes;
        manifest["tbb"] = tbb;
        foreach (file; artifacts(baseName(target), tbb))
        {
            auto path = buildPath(entry, file);
            copy(buildPath(source, file), path, Yes.preserveAttributes);
            hashes[file] = checksum(path);
        }
        manifest["files"] = hashes;
        write(buildPath(entry, "artifacts.json"), manifest.toString);
        auto pending = buildPath(slot, name ~ ".tmp");
        scope (exit) if (exists(pending)) remove(pending);
        write(pending, name);
        rename(pending, buildPath(slot, "current"));
        published = true;
        // Failure to retire an old generation cannot invalidate publication.
        if (previous.length && exists(previous))
            try { removeArtifactDirectory(previous); } catch (Exception e) {}
    }

    // Return an independent copy, or an empty path on a miss. Keep partial
    // copies separate from the caller's prepared source and compilation log.
    string restore(string directory, string executable, scope bool delegate(string) eligible)
    {
        auto entry = current();
        if (!entry.length) return null;
        try
        {
            if (!eligible(buildPath(entry, "build-record.json"))) return null;
            auto manifest = parseJSON(readText(buildPath(entry, "artifacts.json")));
            auto files = artifacts(executable, manifest["tbb"].boolean);
            if (manifest["files"].object.length != files.length) return null;
            auto output = newDirectory(directory, "cached-");
            scope (failure) removeArtifactDirectory(output);
            import std.exception : enforce;
            foreach (file; files)
            {
                auto path = buildPath(output, file);
                copy(buildPath(entry, file), path, Yes.preserveAttributes);
                enforce(checksum(path) == manifest["files"][file].str, "Changed cache artifact: " ~ file);
            }
            auto target = buildPath(output, executable);
            version (Posix)
            {
                import core.sys.posix.unistd : access, X_OK;
                import std.string : toStringz;
                enforce(access(target.toStringz, X_OK) == 0, "Cached model cannot be executed");
            }
            return target;
        }
        catch (Exception e) { return null; }
    }
}

unittest
{
    import std.exception : assertThrown;
    auto root = newDirectory(null, "cmdstand-cache-test-");
    scope (exit) removeArtifactDirectory(root);
    auto cache = BuildCache(root, "installation", "source");
    auto locked = cache.lock();
    auto exe = buildPath(root, "fixture.exe");
    auto log = buildPath(root, "build.log");
    write(exe, "model");
    version (Posix)
    {
        import std.conv : octal;
        import std.file : setAttributes;
        setAttributes(exe, octal!700);
    }
    write(log, "original warnings");
    write(buildPath(root, "build-record.json"), "{}");
    version (Windows) write(buildPath(root, "tbb.dll"), "runtime");
    cache.publish(exe);
    version (Posix)
    {
        import std.conv : octal;
        import std.file : getAttributes;
        assert((getAttributes(cache.current()) & octal!77) == 0);
    }
    auto restore() { return cache.restore(root, baseName(exe), path => true); }
    auto first = restore();
    assert(readText(first) == "model");
    remove(log);
    assertThrown(cache.publish(exe));
    auto second = restore();
    removeArtifactDirectory(dirName(first));
    assert(readText(buildPath(dirName(second), "build.log")) == "original warnings");
    version (Windows)
    {
        remove(buildPath(cache.current(), "tbb.dll"));
        assert(!restore().length);
    }
    write(log, "new warnings");
    cache.publish(exe);
    assert(readText(buildPath(dirName(restore()), "build.log")) == "new warnings");
    write(buildPath(cache.current(), baseName(exe)), "other");
    assert(!restore().length);
    remove(buildPath(cache.current(), baseName(exe)));
    assert(!restore().length);
}

version (Posix) unittest
{
    import std.file : symlink;
    auto root = newDirectory(null, "cmdstand-cache-path-");
    scope (exit) removeArtifactDirectory(root);
    auto target = buildPath(root, "other", "nested");
    mkdirRecurse(target);
    auto link = buildPath(root, "link");
    symlink(target, link);
    auto cache = BuildCache(buildPath(link, "..", "cache"), "installation", "source");
    assert(exists(buildPath(dirName(target), "cache", "cmdstand-v1", baseName(cache.slot))));
    assert(!exists(buildPath(root, "cache")));
}
