"""Run from the repository root with Python 3 and an explicit LDC executable."""
import argparse
import csv
import os
from pathlib import Path
import random
from statistics import NormalDist, variance, mean
import subprocess
import tempfile
import tarfile
from io import BytesIO

ROOT = Path(__file__).resolve().parents[2]
ORDERS = ["separate", "parameter", "chain", "draw"]
SHAPES = [(1, 1000, 10), (4, 1000, 10), (4, 2000, 100),
          (4, 2000, 1000), (4, 2000, 10000), (4, 1000, 20000), (8, 4000, 100)]


def build(directory, compiler, mir_sources):
    # Compile the real reader plus a private test instantiation in a temporary
    # source tree. Fail on drift instead of benchmarking a stale parser fork.
    # Keep the production baseline used in the published measurements reproducible
    # after changes to CmdStanD's importer and public views.
    baseline = "18d526300a4837bf72385c740a3f279c39c8a27a"
    tree = directory / "baseline"
    archive = subprocess.check_output(["git", "archive", baseline, "source", "mir/source"], cwd=ROOT)
    with tarfile.open(fileobj=BytesIO(archive)) as files:
        for entry in files:
            if entry.isfile():
                target = tree / entry.name
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_bytes(files.extractfile(entry).read())
    orig = (tree / "source/cmdstan/csv.d").read_text()
    body = orig[orig.index("private ChainDraws readChain("):orig.index("// Preserve unrelated annotations")]
    edits = {
        "private ChainDraws readChain(File input, string path, ulong bytes)":
            "ChainDraws readExperiment(S)(string path, ref S sink)",
        "auto locale = numericLocale();":
            'auto input = File(path, "rb"); auto bytes = input.size;\n    auto locale = numericLocale();',
        "chain.posterior.length = chain.savedSamples * width;\n            chain.warmup.length = chain.savedWarmup * width;":
            "sink.header(chain.names, chain.savedSamples, chain.savedWarmup);",
        "auto target = warming ? chain.warmup : chain.posterior;":
            "auto target = warming ? sink.warm[sink.current] : sink.post[sink.current];",
        "target[col++ * count + index] = value;":
            "static if (S.selected) { if (col == 0) target.at(index, 0) = value; } "
            "else target.at(index, col) = value; ++col;",

    }
    for old, new in edits.items():
        if body.count(old) != 1:
            raise ValueError(f"Unexpected parser revision at {old}")
        body = body.replace(old, new)
    package = directory / "cmdstan"
    package.mkdir()
    source = package / "csv.d"
    source.write_text(orig + "\n" + body + """
double decimalProbe(string[] fields, size_t repeats) {
    auto locale = numericLocale();
    enforce(locale !is null);
    scope(exit) freeLocale(locale);
    double sum = 0;
    foreach (_; 0 .. repeats)
        foreach (field; fields) sum += parseCell(field,locale);
    return sum;
}
""")
    # Reuse the fit importer's model, ID, seed, path and schema validation.
    sampling = (tree / "source/cmdstan/sampling.d").read_text()
    signature = "SampleFit readSampleFit(const(string)[] csvPaths...)"
    start = sampling.index(signature)
    end = sampling.index("\n}\n", start) + 2
    assembly = sampling[start:end].replace(signature,
        "void importExperiment(S)(const(string)[] csvPaths, ref S sink)")
    assembly = assembly.replace("foreach (path; csvPaths)", "foreach (i, path; csvPaths)")
    assembly = assembly.replace("auto chain = readSampleCsv(path);",
        "import cmdstan.csv : readExperiment; import std.datetime.stopwatch : StopWatch; "
        "sink.current = i; auto chain = readExperiment(path, sink); StopWatch timer; timer.start(); "
        'scope(exit) sink.assemblyNs += timer.peek.total!"nsecs";')
    if "readExperiment(path, sink)" not in assembly or "return fit;" not in assembly:
        raise ValueError("Unexpected fit importer revision")
    (package / "sampling.d").write_text(sampling + "\n" + assembly.replace("return fit;", "return;"))
    exe = directory / ("layout.exe" if os.name == "nt" else "layout")
    mir_flags = (["-d-version=BenchMir", "-I" + str(tree / "mir/source")]
                 + ["-I" + str(p.resolve()) for p in mir_sources]) if mir_sources else []
    subprocess.run([compiler, "-O3", "-release", "-boundscheck=on", *mir_flags,
                    "-i", "-I" + str(directory), "-I" + str(tree / "source"),
                    "-of=" + str(exe), str(ROOT / "benchmarks/layout/layout.d"), str(source),
                    str(package / "sampling.d")],
                   cwd=directory, check=True)
    return exe


def fixture(directory, chains, draws, columns):
    files = []
    for c in range(chains):
        path = directory / f"chain-{c}.csv"
        with path.open("w", newline="\n") as f:
            f.write(f"# method = sample\n# model = synthetic\n# id = {2*c+1}\n"
                    f"# num_samples = {draws}\n# num_warmup = 2\n# save_warmup = 1\n# thin = 1\n")
            f.write(",".join(f"x.{p+1}" for p in range(columns)) + "\n")
            for d in range(draws + 2):
                f.write(",".join(str((c*71+d*239+p*97+(p%17)*(d%31))%997/128)
                                 for p in range(columns)) + "\n")
        files.append(str(path))
    return files


def verify(directory, exe):
    """Independently check split and folded rank R-hat, including tied draws."""
    from math import isclose, sqrt
    from statistics import median
    c, n, p = 4, 64, 7
    x = [(chain*71+d*239) % 997 / 128 for chain in range(c) for d in range(n)]
    def split_rhat(y):
        chunks = [y[i:i+n//2] for i in range(0, len(y), n//2)]
        return sqrt(1-2/n + variance(map(mean, chunks))/mean(map(variance, chunks)))
    def ranked(y):
        ordered = sorted(y)
        scale = NormalDist().inv_cdf
        ranks = {v: scale((1 + ordered.index(v) + (ordered.count(v)-1)/2 - .375)
                          / (len(y)+.25)) for v in set(y)}
        return [ranks[v] for v in y]
    folded = [abs(v-median(x)) for v in x]
    reference = max(split_rhat(ranked(x)), split_rhat(ranked(folded)))
    for order in ORDERS:
        output = subprocess.check_output([exe, order, "memory", *map(str, (c,n,p))], text=True)
        stats = {name: float(val) for name, _, val in csv.reader(output.splitlines())}
        if not (isclose(stats["rankFoldRhat"], reference, rel_tol=1e-12)
                and isclose(stats["splitRhat"], split_rhat(x), rel_tol=1e-12)):
            raise ValueError("split-chain reference mismatch")
        tied = [(1+chain)*(d%7-3) for chain in range(c) for d in range(n)]
        bulk = split_rhat(ranked(tied))
        folded = split_rhat(ranked([abs(v-median(tied)) for v in tied]))
        output = subprocess.check_output([exe, order, "rankCheck", "fixture"], text=True)
        stats = {name: float(val) for name, _, val in csv.reader(output.splitlines())}
        if not (folded > bulk and isclose(stats["foldedRef"], folded, rel_tol=1e-12)
                and isclose(stats["bulkRef"], bulk, rel_tol=1e-12)
                and isclose(stats["rankFoldRhat"], folded, rel_tol=1e-12)):
            raise ValueError("folded-dominant tied reference mismatch")
    paths = fixture(directory, 3, 7, 6)
    for order in ORDERS:
        for mode in ["verify", "verifyConvert", "verifySelect"]:
            subprocess.run([exe, order, mode, *reversed(paths)], check=True,
                           stdout=subprocess.DEVNULL)
    bad = directory / "bad.csv"
    original = Path(paths[1]).read_text()
    for replacement, mode, message in [
        (original.replace("# id = 3", "# id = 1"), "csv", "duplicate chain ID"),
        (original.replace("# model = synthetic", "# model = other"), "csv", "Incompatible model"),
        (original.replace("x.1,", "other,"), "csv", "incompatible header"),
        (original.replace("# thin = 1", "# thin = 0"), "csv", "thin must be positive"),
        (original.replace("# thin = 1", "# seed = invalid\n# thin = 1"), "select", "Invalid seed"),
        (original.replace("# num_samples = 7\n", ""), "csv", "missing num_samples"),
        (original.rstrip() + "junk\n", "select", "invalid value"),
    ]:
        bad.write_text(replacement)
        result = subprocess.run([exe, "parameter", mode, paths[0], bad], capture_output=True)
        if result.returncode == 0 or message.encode() not in result.stderr:
            raise ValueError((message, result.stderr))
    broken = Path(paths[1])
    broken.write_text(broken.read_text().rsplit("\n", 2)[0] + "\n")
    for order in ORDERS:
        result = subprocess.run([exe, order, "csv", *paths], capture_output=True)
        if result.returncode == 0 or b"incomplete chain" not in result.stderr:
            raise ValueError("expected truncated chain rejection")
    for path in paths:
        Path(path).unlink()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("compiler")
    parser.add_argument("output", type=Path)
    parser.add_argument("--trials", type=int, default=5)
    shapes = parser.add_mutually_exclusive_group()
    shapes.add_argument("--quick", action="store_true", help="4 x 2000 x 100 only")
    shapes.add_argument("--representative", action="store_true", help="100 and 10000 columns")
    parser.add_argument("--mir-source", type=Path, action="append", default=[],
                        help="optional dependency source root for existing Mir adapter timing")
    args = parser.parse_args()
    if args.trials < 1:
        parser.error("positive trial count required")
    with tempfile.TemporaryDirectory() as tmp, args.output.open("x", newline="") as results:
        directory = Path(tmp)
        exe = build(directory, args.compiler, args.mir_source)
        verify(directory, exe)
        writer = csv.writer(results)
        writer.writerow(["chains", "draws", "columns", "trial", "order", "operation", "ns", "checksum", "peak_KiB"])
        for order in ORDERS:
            for file in ["matrix.csv", "bernoulli-2.39.0.csv"]:
                subprocess.run([exe, order, "verify", ROOT / "tests/fixtures" / file], check=True,
                               stdout=subprocess.DEVNULL)
        matrices = []
        template = (ROOT / "tests/fixtures/matrix.csv").read_text()
        for i in range(4):
            path = directory / f"matrix-{i}.csv"
            path.write_text("# model = matrix\n" + template.replace("id = 7", f"id = {2*i+1}"))
            matrices.append(path)
        for trial in range(args.trials):
            output = subprocess.check_output([exe, "separate", "decimal",
                ROOT / "tests/fixtures/bernoulli-2.39.0.csv"], text=True)
            op, ns, check = output.strip().split(",")
            writer.writerow([1, 66, 8, trial, "separate", op, ns, check, ""])
            for order in ORDERS:
                out = subprocess.check_output([exe, order, "views", *matrices], text=True)
                stats = {}
                for op, ns, check in csv.reader(out.splitlines()):
                    stats[op] = check
                    writer.writerow([4, 2, 7, trial, order, op, ns, check, ""])
                if any(stats[k] != stats["structuredLookup"]
                       for k in ["matrixAffine","mirSelect"] if k in stats):
                    raise ValueError("structured coordinate mismatch")
        rng = random.Random(481)
        shapes = [*SHAPES, (4, 64, 20000)]
        if args.quick or args.representative:
            shapes = [(4, 2000, 100)]
        if args.representative:
            shapes.append((4, 2000, 10000))
        for shape in shapes:
            paths = fixture(directory, *shape) if shape[2] <= 1000 or shape[1] == 64 else []
            expected = {}
            for trial in range(args.trials):
                orders = ORDERS.copy()
                rng.shuffle(orders)
                for order in orders:
                    modes = [["memory", *map(str, shape)]]
                    if shape == (4, 2000, 100):
                        modes.append(["essWork", *map(str, shape)])
                    if paths:
                        modes.extend([["csv", *paths], ["convert", *paths], ["select", *paths]])
                    for mode in modes:
                        command = [exe, order, *mode]
                        rss = directory / "rss"
                        if os.name == "posix" and Path("/usr/bin/time").is_file():
                            command = ["/usr/bin/time", "-o", rss, "-f", "%M", *command]
                        out = subprocess.check_output(command, text=True)
                        for line in out.splitlines():
                            op, ns, check = line.split(",")
                            if expected.setdefault(op, check) != check:
                                raise ValueError((shape, op, order, check, expected[op]))
                            writer.writerow([*shape, trial, order, op, ns, check,
                                             rss.read_text().strip() if rss.exists() else ""])
                        results.flush()
            for path in paths:
                Path(path).unlink()


if __name__ == "__main__":
    main()
