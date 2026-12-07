/// This executable serves as both test driver and stand-in CmdStan child.
module cmdstan.process_check;

import cmdstan;
import core.thread : Thread;
import core.time : MonoTime, msecs, seconds;
import std.algorithm : endsWith, startsWith;
import std.array : replicate;
import std.conv : to;
import std.exception : enforce;
import std.file;
import std.path;
import std.process : environment, spawnProcess, wait;
import std.stdio : stdout, stderr;
import std.uuid : randomUUID;

private void checkSkippedDiagnoseInput(string root)
{
    import std.exception : collectException;
    auto bin = buildPath(root, "bin");
    mkdir(bin);
    version (Windows) enum suffix = ".exe";
    else enum suffix = "";
    write(buildPath(root, "makefile"), "CMDSTAN_VERSION := 2.40.0\n");
    write(buildPath(bin, "stanc" ~ suffix), "");
    auto tool = buildPath(bin, "diagnose" ~ suffix);
    copy(thisExePath(), tool);
    version (Posix) setAttributes(tool, getAttributes(thisExePath()));

    auto first = buildPath(root, "first chain.csv");
    auto skipped = buildPath(root, "skipped chain.csv");
    foreach (path; [first, skipped]) write(path, "divergent__\n0\n");
    auto error = collectException!DiagnoseException(CmdStan.at(root).diagnose(first, skipped));
    assert(error !is null, "diagnose accepted a partial report");
    assert(error.msg.startsWith("File " ~ skipped ~ " not found"), error.msg);
}

private void checkOptimizerInterruption(string root)
{
    import std.exception : collectException;
    auto data = JsonFile(buildPath(root, "optimizer input.json"));
    write(data.path, "{}");
    OptimizeOptions invalid;
    invalid.run.initial = JsonFile(buildPath(root, "wrong.JSON"));
    write(invalid.run.initial.path, "{}");
    auto rejected = collectException!InferenceException(runOptimize(thisExePath(), data, root, invalid));
    assert(rejected !is null && rejected.msg.startsWith("Initialization file must end in .json:"));
    assert(!rejected.run.directory.length);
    foreach (reason; ["callback stopped the child", "Inference cancelled", "Inference timed out"])
    {
        OptimizeOptions options;
        if (reason == "Inference cancelled") options.run.cancellation = new Cancellation;
        if (reason == "Inference timed out") options.run.timeout = 100.msecs;
        int childPid;
        version (Windows)
        {
            import core.sys.windows.windows : CloseHandle, HANDLE, OpenProcess, SYNCHRONIZE,
                                              WAIT_OBJECT_0, WaitForSingleObject;
            HANDLE handle;
            scope (exit) if (handle) CloseHandle(handle);
        }
        options.run.onStart = (const MethodRun run) {
            auto ready = buildPath(run.directory, "child.pid");
            auto deadline = MonoTime.currTime + 10.seconds;
            while (!exists(ready) && MonoTime.currTime < deadline) Thread.sleep(5.msecs);
            enforce(exists(ready), "Timed out waiting for optimizer startup");
            childPid = readText(ready).to!int;
            version (Windows)
            {
                handle = OpenProcess(SYNCHRONIZE, false, childPid);
                enforce(handle !is null, "Could not open the live optimizer");
            }
            if (options.run.cancellation !is null) options.run.cancellation.cancel();
            if (reason == "callback stopped the child") throw new Exception(reason);
        };
        auto error = collectException!InferenceException(runOptimize(thisExePath(), data, root, options));
        assert(error !is null && error.msg.startsWith(reason));
        assert(readText(error.run.stderrLog).startsWith("optimizer started"));
        assert(exists(error.run.stdoutLog));
        assert(!exists(buildPath(error.run.directory, "child-finished")));
        version (Windows) assert(WaitForSingleObject(handle, 0) == WAIT_OBJECT_0);
        else version (Posix)
        {
            import core.stdc.errno : errno, ECHILD;
            import core.sys.posix.sys.wait : waitpid, WNOHANG;
            int status;
            assert(waitpid(childPid, &status, WNOHANG) == -1 && errno == ECHILD);
        }
    }
    assert(readText(data.path) == "{}");
}

version (Posix) private void checkRetainedOptimizer(string root)
{
    auto actual = buildPath(root, "actual");
    auto target = buildPath(actual, "target");
    mkdirRecurse(target);
    auto link = buildPath(root, "alias");
    symlink(target, link);
    auto parent = buildPath(link, "..", "saved");
    auto data = JsonFile(buildPath(root, "input.json"));
    write(data.path, "{}");
    OptimizeOptions options;
    options.algorithm = Optimizer.newton; // The fast-exiting fixture.
    auto retained = runOptimize(thisExePath(), data, parent, options);
    assert(exists(buildPath(parent, baseName(retained.directory), "stdout.log")));
    assert(exists(buildPath(actual, "saved")) && !exists(buildPath(root, "saved")));

    options.run.timeout = 1.msecs;
    options.run.onStart = (const MethodRun run) {
        import std.process : execute;
        import std.string : lineSplitter, strip;
        // Observe this child's exit without reaping it, then let the runner poll.
        auto ready = buildPath(run.directory, "child.pid");
        auto deadline = MonoTime.currTime + 10.seconds;
        string observed;
        while (MonoTime.currTime < deadline)
        {
            if (exists(ready))
            {
                auto state = execute(["ps", "-p", readText(ready), "-o", "stat="]);
                enforce(state.status == 0, "Checking optimizer process state: " ~ state.output);
                observed = state.output.strip;
                foreach (line; observed.lineSplitter)
                    if (line.strip.startsWith("Z"))
                    {
                        Thread.sleep(2.msecs);
                        return;
                    }
            }
            Thread.sleep(5.msecs);
        }
        throw new Exception("Timed out waiting for the optimizer fixture to exit (state: " ~ observed ~ ")");
    };
    runOptimize(thisExePath(), data, root, options);
}

private void checkPredictionDecodeFailure(string root)
{
    import std.algorithm : canFind;
    import std.exception : collectException;
    auto model = CompiledModel.open(thisExePath());
    scope (exit) model.close();
    string[] files;
    foreach (i; 1 .. 4)
    {
        auto path = buildPath(root, "fitted group " ~ i.to!string ~ ".csv");
        write(path, "theta\n1\n2\n");
        files ~= path;
    }
    GeneratedQuantitiesOptions options;
    options.run.outputDir = buildPath(root, "prediction outputs");
    mkdir(options.run.outputDir);
    string[] started;
    options.run.onStart = (const MethodRun run) { started ~= run.directory; };
    auto error = collectException!InferenceException(
        model.generateQuantities(["x": 1], files, options));
    assert(error !is null);
    assert(started.length == 2, error.msg);
    foreach (directory; started)
        assert(dirName(dirName(directory)) == options.run.outputDir);
    assert(error.msg.canFind(files[1]) && error.msg.canFind("one generated row per fitted draw"), error.msg);
    assert(error.run.directory == started[1]);
    assert(cast(CsvException) error.next !is null);
    assert(exists(error.run.stdoutLog) && exists(error.run.stderrLog));
    assert(readText(buildPath(started[0], "output.csv")).endsWith("1\n2\n"));
    assert(readText(error.run.csv).endsWith("1\n"));
}

private void checkInstallationLock(string root)
{
    import cmdstan.installation : installationLockFile;
    auto installation = buildPath(root, "installation");
    auto aliasPath = buildPath(root, "installation-alias");
    mkdir(installation);
    version (Windows)
    {
        import std.process : Config, execute;
        auto result = execute(["cmd.exe", "/d", "/c", "mklink", "/J", "installation-alias", "installation"],
            null, Config.none, size_t.max, root);
        enforce(result.status == 0, result.output);
    }
    else version (Posix) symlink(installation, aliasPath);

    void check(string path, bool available)
    {
        auto child = spawnProcess([thisExePath(), "test-build-lock", path, available.to!string]);
        enforce(wait(child) == 0, "Unexpected build lock state for " ~ path);
    }
    auto lock = installationLockFile(installation);
    auto independent = installationLockFile(root);
    auto independentName = independent.name;
    independent.close();
    scope (exit) remove(independentName);
    auto lockName = lock.name;
    scope (exit)
    {
        if (lock.isOpen) lock.close();
        remove(lockName);
    }
    lock.lock();
    check(aliasPath, false);
    check(root, true);
    lock.close();
    check(aliasPath, true);
}

int main(string[] args)
{
    if (args.length == 4 && args[1] == "test-build-lock")
    {
        import cmdstan.installation : installationLockFile;
        auto lock = installationLockFile(args[2]);
        return lock.tryLock() == args[3].to!bool ? 0 : 1;
    }
    if (stripExtension(baseName(args[0])) == "diagnose")
    {
        enforce(args.length == 3);
        // CmdStan can skip a file and still report success for the other chain.
        stdout.writeln("File ", args[2], " not found");
        stdout.writeln("Processing complete, no problems detected.");
        return 0;
    }
    if (args.length > 1 && args[1] == "sample") return fakeChild(args);
    if (args.length > 1 && args[1] == "generate_quantities")
    {
        import std.algorithm : canFind;
        enum header = "# method = generate_quantities\ny\n";
        if (args.canFind("id=3")) return 17;
        write("output.csv", header ~ (args.canFind("id=1") ? "1\n2\n" : "1\n"));
        return 0;
    }
    if (args.length > 1 && args[1] == "optimize")
    {
        import std.process : thisProcessID;
        stderr.writeln("optimizer started");
        stderr.flush();
        write("pid.tmp", thisProcessID.to!string);
        rename("pid.tmp", "child.pid");
        if (args.length > 2 && args[2] == "algorithm=newton") return 0;
        Thread.sleep(30.seconds);
        write("child-finished", "");
        return 0;
    }
    if (args.length == 3 && args[1] == "exit") return args[2].to!int;
    // Deterministically exercise cleanup after siblings have already exited.
    import cmdstan.sampling : finishChild;
    foreach (code; [0, 17])
    {
        auto sibling = spawnProcess([thisExePath(), "exit", code.to!string]);
        auto actual = wait(sibling);
        assert(actual == code);
        ChainRun report;
        finishChild(sibling, report);
        assert(report.exitCode == code);
        assert(report.state == (code ? ChainState.failed : ChainState.succeeded));
    }
    auto root = buildPath(tempDir(), "cmdstand process " ~ randomUUID.toString);
    environment["STAN_NUM_THREADS"] = "3";
    mkdir(root);
    scope (success) rmdirRecurse(root);
    checkInstallationLock(root);
    version (Posix) checkRetainedOptimizer(root);
    checkOptimizerInterruption(root);
    checkSkippedDiagnoseInput(root);
    checkPredictionDecodeFailure(root);
    version (Windows)
    {
        import cmdstan.internal.workspace : removeArtifactDirectory;
        import std.exception : assertThrown;
        import std.stdio : File;
        auto temporary = buildPath(root, "locked run");
        mkdir(temporary);
        auto log = buildPath(temporary, "stderr.log");
        auto locked = File(log, "wb");
        assertThrown!FileException(remove(log));
        auto release = new Thread({
            Thread.sleep(100.msecs);
            locked.close();
        });
        release.start();
        scope (exit) release.join();
        removeArtifactDirectory(temporary);
        assert(!exists(temporary));
    }
    auto input = JsonFile(buildPath(root, "borrowed data.json"));
    {
        import cmdstan.internal.workspace : removeArtifactDirectory;
        import std.algorithm : canFind;
        import std.exception : collectException;
        auto model = CompiledModel.open(thisExePath());
        scope (exit) model.close();
        SampleOptions decode;
        decode.chains = 2;
        decode.chainIds = [7u, 0u];
        decode.samples = decode.threadsPerChain = 2;
        decode.warmup = 1;
        foreach (scenario; ["missing CSV", "truncated CSV", "different schema", "missing ID"])
        {
            write(input.path, scenario);
            decode.outputDir = scenario == "truncated CSV" ? null : root;
            auto error = collectException!SamplingException(model.sample(input, decode));
            assert(error !is null && error.next !is null, scenario);
            assert(error.chains.length == 2 && error.chains[0].id == 7 && error.chains[1].id == 0);
            auto directory = dirName(dirName(error.chains[1].csv));
            scope (exit) removeArtifactDirectory(directory);
            assert(error.msg.canFind("Chain 0") && error.msg.canFind(directory), error.msg);
            foreach (ref chain; error.chains)
            {
                assert(chain.state == ChainState.succeeded && chain.exitCode == 0);
                assert(chain.argv.length && exists(chain.stdoutLog) && exists(chain.stderrLog));
            }
            assert(readSampleCsv(error.chains[0].csv).column("theta") == [1, 2]);
            assert(exists(error.chains[1].csv) == (scenario != "missing CSV"));
        }
    }
    {
        import std.exception : assertThrown;
        auto previous = getcwd();
        chdir(root);
        scope (exit) chdir(previous);
        SampleOptions serial;
        serial.chains = 2;
        serial.chainIds = [8u, 0u];
        JsonFile[] initial = [JsonFile("start one.json"), JsonFile("start two.json")];
        write(initial[0].path, "first");
        write(initial[1].path, "second");
        write(input.path, "inspect init");
        auto perChain = runSample(thisExePath(), input, root, serial, initial);
        assert(readText(perChain.chains[0].csv) == "first");
        assert(readText(perChain.chains[1].csv) == "second");
        assert(perChain.chains[0].id == 8 && perChain.chains[1].id == 0);
        auto sharedRun = runSample(thisExePath(), input, root, serial, initial[0]);
        foreach (c; sharedRun.chains) assert(readText(c.csv) == "first");
        assertThrown!SamplingException(runSample(thisExePath(), input, root, serial, initial[0 .. 1]));
        auto rejected = buildPath(root, "rejected initializations");
        mkdir(rejected);
        foreach (name; ["second.txt", "second.JSON", "second.R"])
        {
            import std.algorithm : canFind;
            import std.range : empty;
            initial[1] = JsonFile(name);
            write(name, `{"theta":0.75}`);
            try { runSample(thisExePath(), input, rejected, serial, initial); assert(0); }
            catch (SamplingException e) { assert(e.msg.canFind(absolutePath(name)), e.msg); }
            assert(dirEntries(rejected, SpanMode.shallow).empty);
        }
        initial[1] = JsonFile("absent.json");
        assertThrown!SamplingException(runSample(thisExePath(), input, root, serial, initial));
        serial.zeroInit = true;
        assertThrown!SamplingException(runSample(thisExePath(), input, root, serial, initial[0]));
        assert(readText(initial[0].path) == "first");
    }
    SampleOptions o;
    o.chains = 3;
    o.parallelChains = 2;
    o.seed = 123;
    foreach (invalid; [0u, cast(uint) int.max + 1])
    {
        import std.exception : assertThrown;
        o.threadsPerChain = invalid;
        assertThrown!SamplingException(runSample(thisExePath(), input, root, o));
    }
    o.threadsPerChain = 2;
    write(input.path, "success");
    ulong[uint] stdoutBytes, stderrBytes;
    uint[] completed;
    o.onProgress = (event) {
        final switch (event.source)
        {
            case SampleMessage.stdout: stdoutBytes[event.chainId] += event.text.length; break;
            case SampleMessage.stderr: stderrBytes[event.chainId] += event.text.length; break;
            case SampleMessage.state:
                if (event.state == ChainState.succeeded) completed ~= event.chainId;
                break;
        }
    };
    auto run = runSample(thisExePath(), input, root, o);
    assert(environment["STAN_NUM_THREADS"] == "3");
    foreach (c; run.chains)
    {
        assert(c.state == ChainState.succeeded && c.exitCode == 0);
        assert(getSize(c.stdoutLog) >= 131072 && getSize(c.stderrLog) >= 131072);
        assert(stdoutBytes[c.id] == getSize(c.stdoutLog) && stderrBytes[c.id] == getSize(c.stderrLog));
        assert(c.elapsed > 0.msecs);
        assert(readText(c.csv) == "verified");
    }
    assert(completed.length == o.chains);
    o.onProgress = null;

    write(input.path, "live");
    SampleOptions live;
    live.threadsPerChain = 2;
    live.timeout = 10.seconds;
    string observed;
    live.onProgress = (event) {
        if (event.source == SampleMessage.stdout && event.state == ChainState.running)
        {
            observed ~= event.text;
            if (observed == "progress") write(input.path ~ ".ack", "");
        }
    };
    auto acknowledged = runSample(thisExePath(), input, root, live);
    assert(acknowledged.chains[0].state == ChainState.succeeded && observed == "progress");

    write(input.path, "terminal backlog");
    SampleOptions backlog;
    backlog.chains = backlog.parallelChains = backlog.threadsPerChain = 2;
    backlog.cancellation = new Cancellation;
    size_t terminalChunks;
    backlog.onProgress = (event) {
        if (event.chainId == 1 && event.state == ChainState.succeeded && event.source == SampleMessage.stdout)
        {
            ++terminalChunks;
            backlog.cancellation.cancel();
        }
    };
    try { runSample(thisExePath(), input, root, backlog); assert(0); }
    catch (SamplingException e)
    {
        assert(e.msg.startsWith("Sampling cancelled"), e.msg);
        assert(terminalChunks == 1, "Delivered more output after cancellation");
        assert(e.chains[0].state == ChainState.succeeded && e.chains[1].state == ChainState.cancelled);
        assert(getSize(e.chains[0].stdoutLog) == 1024 * 1024);
    }

    write(input.path, "wait");
    o.timeout = 500.msecs;
    try { runSample(thisExePath(), input, root, o); assert(0); }
    catch (SamplingException e)
    {
        import std.algorithm : canFind;
        assert(e.msg.canFind("timed out"));
        assert(e.chains[0].state == ChainState.cancelled && e.chains[2].state == ChainState.queued);
        assert(e.chains[0].elapsed > 0.msecs && exists(e.chains[0].stdoutLog));
    }
    o.timeout = 0.msecs;
    o.onProgress = (event) { throw new Exception("observer stopped"); };
    try { runSample(thisExePath(), input, root, o); assert(0); }
    catch (SamplingException e)
    {
        import std.algorithm : canFind;
        assert(e.msg.canFind("observer stopped"));
        assert(e.chains[0].state == ChainState.cancelled && e.chains[1].state == ChainState.queued);
    }
    o.onProgress = null;

    write(input.path, "fail");
    try { runSample(thisExePath(), input, root, o); assert(0); }
    catch (SamplingException e)
    {
        assert(e.chains[0].state == ChainState.failed && e.chains[0].exitCode == 17);
        assert(e.chains[1].state == ChainState.cancelled && e.chains[2].state == ChainState.queued);
        assert(exists(e.chains[0].stderrLog));
    }
    write(input.path, "cancel");
    o.cancellation = new Cancellation;
    auto thread = new Thread({
        auto deadline = MonoTime.currTime + 10.seconds;
        while (!exists(input.path ~ ".started") && MonoTime.currTime < deadline) Thread.sleep(5.msecs);
        o.cancellation.cancel();
    });
    thread.start();
    scope (exit) thread.join();
    try { runSample(thisExePath(), input, root, o); assert(0); }
    catch (SamplingException e)
    {
        assert(e.chains[0].state == ChainState.cancelled && e.chains[2].state == ChainState.queued);
    }
    assert(exists(input.path));
    return 0;
}

private int fakeChild(string[] args)
{
    string input, output, id, initial, threads = "1";
    foreach (i, arg; args)
    {
        if (arg == "data") input = args[i + 1]["file=".length .. $];
        if (arg == "output") output = args[i + 1]["file=".length .. $];
        if (arg.startsWith("id=")) id = arg[3 .. $];
        if (arg.startsWith("init=")) initial = arg[5 .. $];
        if (arg.startsWith("num_threads=")) threads = arg["num_threads=".length .. $];
    }
    enforce(baseName(getcwd()) == "chain-" ~ id);
    // getcwd can resolve a symlink in the supplied output directory.
    write("ready", "");
    enforce(exists(buildPath(dirName(output), "ready")));
    auto scenario = readText(input);
    enforce(threads == (scenario == "inspect init" ? "1" : "2"));
    enforce(environment["STAN_NUM_THREADS"] == threads);
    if (scenario == "missing CSV" || scenario == "truncated CSV" ||
        scenario == "different schema" || scenario == "missing ID")
    {
        string csv = "# method = sample\n# num_warmup = 1\n# num_samples = 2\n" ~
                     "# thin = 1\n# save_warmup = 0\n";
        if (id != "0" || scenario != "missing ID") csv ~= "# id = " ~ id ~ "\n";
        csv ~= id == "0" && scenario == "different schema" ? "other\n" : "theta\n";
        csv ~= id == "0" && scenario == "truncated CSV" ? "1\n" : "1\n2\n";
        if (id != "0" || scenario != "missing CSV") write(output, csv);
        return 0;
    }
    if (scenario == "inspect init")
    {
        write(output, readText(initial));
        return 0;
    }
    if (scenario == "fail" && id == "1") return 17;
    if (scenario == "terminal backlog" && id == "1")
    {
        auto sibling = buildPath(dirName(getcwd()), "chain-2", "ready");
        auto deadline = MonoTime.currTime + 10.seconds;
        while (!exists(sibling) && MonoTime.currTime < deadline) Thread.sleep(5.msecs);
        enforce(exists(sibling));
        stdout.write("x".replicate(1024 * 1024));
        return 0;
    }
    if (scenario == "live")
    {
        stdout.write("progress");
        stdout.flush();
        while (!exists(input ~ ".ack")) Thread.sleep(10.msecs);
        return 0;
    }
    if (scenario == "cancel" && id == "1") write(input ~ ".started", "ready");
    if (scenario != "success") { Thread.sleep(15.seconds); return 1; }

    // Both slots must start, and chain 3 must remain queued until one is free.
    auto run = dirName(getcwd());
    if (id == "1" || id == "2")
    {
        auto other = id == "1" ? "chain-2" : "chain-1";
        auto deadline = MonoTime.currTime + 5.seconds;
        while (!exists(buildPath(run, other, "ready")) && MonoTime.currTime < deadline)
            Thread.sleep(5.msecs);
        enforce(exists(buildPath(run, other, "ready")));
        enforce(!exists(buildPath(run, "chain-3", "ready")) || exists(buildPath(run, other, "done")));
    }
    stdout.write("x".replicate(131072));
    stderr.write("y".replicate(131072));
    write(output, "verified");
    write(buildPath(getcwd(), "done"), "");
    return 0;
}
