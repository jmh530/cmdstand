# Working with posterior draws

The examples below read saved CmdStan output and run from the repository root. Start with [a trace and a determinant per draw](#analyze-and-plot-a-chain), or [use Mir slices](#select-a-matrix-with-mir) for strided matrix access.

## Start with files

```d
import cmdstan.csv : readSampleCsv;

auto chain = readSampleCsv("draws.csv");
const(double)[] theta = chain.column("theta");
auto warmup = chain.warmupColumn("theta");
```

Columns use the exact labels in the CSV, including one-based Stan indices such as `beta.1`. Both accessors return views into owned D storage. The input file can be closed or removed after reading.

For a dense variable, use the base variable name. The first axis is saved iteration, followed by one axis per numeric index in the CSV label. Variable coordinates use zero-based D indices.

```d
auto m = chain.variable("m");          // For a 2-by-3 matrix with n draws:
auto shape = m.shape;                  // [n, 2, 3]
auto strides = m.strides;              // [1, n, 2*n], in doubles
assert(m.series(1, 2) is chain.column("m.2.3"));
auto warmup = chain.warmupVariable("m");
```

`data` exposes the flat read-only slice for just this variable and phase. The view keeps that storage alive. Look up a view once before looping over its elements.

## Reopen saved sampling chains

Pass the chain CSVs from a run to `readSampleFit` in the order you want to analyze them. It returns the same `SampleFit` as `model.sample` and works without a CmdStan installation.

```d
import cmdstan.sampling : readSampleFit;

auto fit = readSampleFit("chain-1/draws.csv", "chain-2/draws.csv");
auto theta = fit.chain(1).column("theta");  // Second file supplied
auto warmup = fit.chain(1).warmupColumn("theta");
```

You can also pass an array of paths. For multiple files the reader checks distinct recorded chain IDs (including zero), the model name, column names and order, sampler algorithm and engine, iteration counts, thinning, and warmup retention. For native multi-chain runs, CmdStan records the starting ID in every header. Keep the original output filenames so the importer can identify each chain, even when you pass a subset or change the order. Choose files from the same analysis: two runs on different data can have identical headers. The fit owns its draws and leaves the CSVs in place. Its `seed` is the common recorded seed, or zero when seeds differ or are missing.

## Load selected columns

Pass a single path or an array of paths, followed by an array of selectors, to `readSampleFit`. A base name selects the entire variable. An exact CSV label selects a coefficient. These two calls use the hand-authored chains from the summary example.

```d
import cmdstan;

auto paths = ["examples/column-summary/chain-5.csv", "examples/column-summary/chain-2.csv"];
auto selected = readSampleFit(paths, ["beta.1"]);
assert(selected.chain(0).columnNames == ["beta.1"]);
assert(selected.column("beta.1").draws == [5, 7, 1, 3]);

auto whole = readSampleFit(paths, ["beta"]);
assert(whole.variable!1("beta").shape == [2, 2, 2]);
```

The optional third argument selects sampler columns independently. The log density `lp__` belongs to the model draws. Omit the third argument to keep all sampler diagnostics. The following examples use a Bernoulli fit with HMC diagnostics.

```d
auto file = "tests/fixtures/bernoulli-2.39.0.csv";
auto modelOnly = readSampleFit(file, ["*"], []);
assert(modelOnly.chain(0).columnNames == ["lp__", "theta"]);

auto checks = readSampleFit(file, [], ["divergent__", "energy__"]);
auto stats = checks.samplerDiagnostics();
assert(stats.totalDivergences.get == 0 && stats.minimumEbfmi.get > 0);
assert(stats.totalMaxDepthHits.isNull);  // treedepth__ was omitted

auto both = readSampleFit(file, ["th*"], ["energy*"]);
assert(both.chain(0).columnNames == ["energy__", "theta"]);
```

Each list accepts `[]` for none and `["*"]` for all. Pass `readSampleFit(paths)` to load everything. A single `*` matches zero or more characters anywhere in a full CSV label, including dots. For example, `"beta_*"` selects labels starting with `beta_`, and `"m.*.2"` selects the second column of a matrix named `m`. Every other character matches literally. Matching is case-sensitive. Duplicate and overlapping selectors keep each column once in CSV order. An unmatched name or pattern other than `"*"`, multiple stars in a selector, or a selection with no retained columns raises `CsvException`.

Selection applies to both sampling and saved warmup. Access a partial variable by its exact labels. In the example, `selected.variable("beta")` would throw `CsvException` because the second coefficient is missing. The same rule applies to per-chain structured views.

The reader validates complete headers and parses every numerical field, including omitted columns. Selection reduces retained draw memory. File-based operations such as standalone generated quantities still read the original complete CSVs through `fit.csvPaths`.

## Summarize named columns

Use `fit.variable("beta")` for the entire vector and `fit.column("beta.1")` for its first coefficient. The latter accepts exact CSV labels, including tuple and complex components. Its `.draws` slice pools iterations in fit order and `.byChain` retains the chain boundaries. Both borrow the fit's numerical storage.

`foreach (c; fit.columns)` visits model draws, including `lp__`, in CSV order. To include sampler diagnostics such as `energy__`, use `fit.columns(DrawPhase.sampling, true)`. To summarize saved warmup, use `fit.columns(DrawPhase.warmup)`.

Run the [Phobos column summary example](../examples/column-summary/app.d) from the repository root. Supply one or more chain CSVs from the same fit.

```sh
dub run --quiet --root=examples/column-summary -- examples/column-summary/chain-5.csv examples/column-summary/chain-2.csv
```

The two hand-authored chains contain `beta.1` traces [5, 7] and [1, 3]. The example prints one row per coefficient, using the sample standard deviation and linearly interpolated percentiles. It sorts values in a reusable workspace. A singleton has undefined sample standard deviation. An empty column or one containing nonfinite values yields NaN statistics.

```csv
column,mean,sd,q05,median,q95
lp__,0,0,0,0,0
beta.1,4,2.5819889,1.3,4,6.7
beta.2,2,0,2,2,2
```

## Read tuple members

Use the CSV path through the last tuple position to read a scalar, vector or matrix member. For a Stan declaration such as `tuple(real, vector[3], tuple(matrix[2, 3], complex)) t;`, each colon selects a one-based tuple position.

```d
import cmdstan : column, complexColumn, variable;

auto weight = fit.column("t:1");
auto coefficients = fit.variable!1("t:2");
auto matrix = fit.variable!2("t:3:1");
auto z = fit.complexColumn("t:3:2");
assert(matrix.element(1, 2).draws is fit.column("t:3:1.2.3").draws);
```

Dots before a tuple position select array elements. For `array[2] tuple(real, vector[3]) records;`, `fit.variable!1("records.2:2")` reads the second record's vector. Only dimensions after the final tuple position count toward the rank. CSV indices start at one and D indices into the returned view start at zero.

To reopen just that vector, use `readSampleFit(paths, ["records.2:2.*"], [])`. The view requires all three coefficients in their original contiguous order. Other records and members can be omitted. If you keep only one coefficient, access it by its exact label with `fit.column("records.2:2.1")`.

Use `fit.variable("t:3:1", DrawPhase.warmup)` for saved warmup or `chain.warmupVariable("t:3:1")` for one chain. A tuple has no single dense shape. Select an individual member. A member with no CSV columns cannot be recovered, and later members keep their original positions.

## Read complex draws

For a Stan `complex z` and `complex_matrix[2, 3] Z`, use the coefficient name without its final `.real` or `.imag` suffix. CSV indices start at one. D range indices start at zero.

```d
import cmdstan : complexColumn, DrawPhase;
import std.algorithm : map;

auto z = fit.complexColumn("z");
auto first = z.byChain[0][0];
auto power = z.draws.map!(x => x.re * x.re + x.im * x.im);
auto corner = fit.complexColumn("Z.2.3");
auto warmup = fit.complexColumn("z", DrawPhase.warmup);
```

`draws` is a lazy random-access range in fit order. Each access constructs a `std.complex.Complex!double` from the two borrowed component columns. `byChain` preserves chain boundaries, including one empty range per chain when no warmup draws were saved. Keep the column for repeated access. Both ranges retain the underlying phase storage.

When reopening a subset, select `["z", "Z.2.3.*"]` to keep both components of each coefficient. If either component is missing, `complexColumn` throws `CsvException`. You can still use `fit.column("z.real")` for a retained real component. Use the scalar columns separately for diagnostics such as R-hat.

## Compute R-hat

Use the chain traces for one scalar coefficient. The default column accessor selects sampling draws and excludes saved warmup.

```d
import cmdstan : column, columns, rhat, RhatWorkspace;
import std.stdio : writefln;

auto thetaRhat = rhat(fit.column("theta").byChain);

RhatWorkspace work;
foreach (coefficient; fit.columns)
    writefln("%s: %.4f", coefficient.name, rhat(coefficient.byChain, work));
```

The result is the maximum of rank-normalized split R-hat and its folded counterpart. The folded calculation detects differences in scale across chains. Each call uses scratch for one parameter. The workspace overload reuses that scratch for subsequent columns. Ordinary D arrays and strided Phobos ranges work as long as the outer range and each trace have a length and all chains contain the same number of draws.

Fewer than four draws per chain, nonfinite inputs, and constant split values before or after folding give `double.nan`. A single chain can be split to compare its halves. Unequal chain lengths throw an exception.

## Compute bulk effective sample size

Use `essBulk` to estimate how many independent draws would carry comparable information about the central part of one scalar posterior. Preserve the chain boundaries with `byChain`. This example reuses scratch for both diagnostics and across model coefficients.

```d
import cmdstan : columns, ConvergenceWorkspace, essBulk, rhat;
import std.stdio : writefln;

ConvergenceWorkspace work;
foreach (coefficient; fit.columns)
{
    auto traces = coefficient.byChain;
    writefln("%s R-hat %.4f, bulk ESS %.1f", coefficient.name,
             rhat(traces, work), essBulk(traces, work));
}
```

Each call ranks the selected parameter independently. Bulk ESS drops the middle draw from each odd-length chain, rank-normalizes the retained draws together, and estimates dependence within split chains. It returns NaN for fewer than six draws per chain, any nonfinite input, or constant retained values. Unequal trace lengths throw. Negative autocorrelation can produce an estimate larger than the retained draw count. Long, persistent traces use a double-precision FFT to calculate autocovariances. [Reference validation and timings](../benchmarks/layout/rhat-traces.md#bulk-ess)

## Compute tail effective sample size

Use `essTail` to check how well the chains explore the two tails of a scalar posterior. The result is the smaller ESS for the 5th and 95th percentiles. A parameter can have a large bulk ESS while its tail ESS is small.

```d
import cmdstan : column, ConvergenceWorkspace, essBulk, essTail;
import std.stdio : writefln;

auto traces = fit.column("theta").byChain;
ConvergenceWorkspace work;
writefln("Bulk ESS %.1f, tail ESS %.1f", essBulk(traces, work), essTail(traces, work));
```

For a single calculation, use `essTail(fit.column("theta").byChain)`. Each call computes both percentiles from all sampling draws using linear interpolation. It then estimates ESS for two sequences of indicators, one for draws at or below each cutoff. Splitting drops the middle iteration of odd-length chains after computing the cutoffs.

If either indicator is constant across the retained draws, tail ESS is undefined and returns NaN. For example, in a balanced binary sample every draw is at or below the 95th percentile. Empty input, fewer than six draws per chain or any nonfinite draw also give NaN. Unequal chain lengths throw. [Reference validation](../benchmarks/layout/rhat-traces.md#tail-ess)

## Estimate the Monte Carlo error of a mean

Use `mcseMean` to estimate how much the reported posterior mean varies due to finite sampling. The result has the same units as the parameter. For example, an MCSE of 0.02 estimates the standard error of the simulated mean, even if individual posterior draws vary much more widely.

```d
import cmdstan : column, ConvergenceWorkspace, essMean, mcseMean;
import std.stdio : writefln;

auto traces = fit.column("theta").byChain;
ConvergenceWorkspace work;
writefln("Mean ESS %.1f, MCSE %.4g", essMean(traces, work), mcseMean(traces, work));
```

If you only need the standard error, call `mcseMean(traces)` once. It divides the pooled sample standard deviation by the square root of mean ESS. Mean ESS uses the original draw values, so replacing it with rank-normalized bulk ESS can change the answer. Each call reads the traces independently. The workspace reuses storage across calls.

For odd-length chains the middle draw contributes to the standard deviation and is excluded from split-chain ESS. Both functions return NaN for empty input, fewer than six draws per chain, any nonfinite draw or constant retained draws. Unequal chain lengths throw. [Reference validation](../benchmarks/layout/rhat-traces.md#mean-ess-and-mcse)

## Analyze and plot a chain

The [draw traces example](../examples/draws/app.d) follows a scalar parameter through a chain and computes a second trace by taking the determinant of a 2×2 matrix at each saved draw. From the repository root, run:

```sh
dub run --quiet --root=examples/draws -- examples/draws/square.csv > traces.csv
```

For the hand-authored example, the scalar trace is `[1, 4, 7]` (mean 4) and the determinant trace is `[5, -2, 6]` (mean 3). The CSV on standard output has one row per saved draw. For example, to plot both traces in gnuplot:

```gnuplot
set datafile separator ","
set xlabel "Saved draw"
plot "traces.csv" using 1:2 with linespoints title "theta", \
     "traces.csv" using 1:3 with linespoints title "det(A)"
```

## Select a variable across chains

`fit.variable("m")` discovers the rank from the CSV header. Use `variable!2("m")` when the caller expects two Stan axes. Selection checks that expectation immediately and throws `CsvException` on a mismatch. A scalar has rank 0, a vector or row vector rank 1, and a matrix rank 2. An array of matrices has one additional axis per array dimension. The CSV labels establish the extents but cannot distinguish a matrix from a two-dimensional array with the same labels.

```d
import cmdstan;

auto fit = readSampleFit("tests/fixtures/matrix.csv");
auto lp = fit.variable!0("lp__").draws;   // Expect a scalar at lookup.
string name = "lp__";                     // Or get the name from the caller.
assert(fit.variable(name).element().draws is lp);

auto m = fit.variable!2("m");
assert(m.shape == [1, 2, 2, 3]);          // chains, iterations, rows, columns
assert(m.at(0, 1)[1, 2] == 123);          // chain 0, iteration 1
assert(fit.variable("m").at(1)[1, 2] == 123);

auto coefficient = m.element(1, 2);        // Stan m[2, 3]
assert(coefficient.draws == [23, 123]);    // native const(double)[]
assert(coefficient.byChain[0] is fit.chain(0).column("m.2.3"));
assert(fit.variable!2("m", DrawPhase.warmup).element(1, 2).draws == [-23]);
```

`m.draws` is a random-access range of borrowed matrices. Pooled index `chain * iterations + draw` advances through each chain in fit order. Use `m.byChain` to retain chain boundaries. Each scalar coefficient occupies one contiguous slice across chains. The coefficients within a matrix at one draw are strided. Index the matrix directly for read-only calculations. For a factorization that overwrites a dense column-major matrix, allocate one workspace and refill it for each draw.

```d
double[6] workspace;                       // 2 rows by 3 columns
foreach (matrix; m.draws)
{
    matrix.copyTo(workspace[]);
    // Pass workspace to a routine accepting a writable column-major matrix.
}
assert(workspace[] == [111, 121, 112, 122, 113, 123]);
```

With the optional Mir adapter, a checked rank gives a native read-only slice directly. Pooling the draw and chain axes gives a three-dimensional slice whose elements are matrices.

```d
import cmdstan.mir : asSlice;

auto matrices = m.draws.asSlice;
assert(matrices.shape == [2, 2, 3]);
foreach (matrix; matrices)
    assert(matrix[0, 0] < matrix[1, 0]);

auto selected = fit.variable("m").asSlice[0, 1, 0 .. $, 0 .. $];
assert(selected.shape == [2, 3] && selected[1, 2] == 123);
```

The runtime-rank selector uses one argument per logical axis. The two ranges in the last example determine the Mir result rank at compile time. All these views share the fit's read-only numerical storage. Retaining a view can keep the entire phase allocation alive. For a structured variable in one chain of a multi-chain fit, use `series` or strided indexing. Its `storage` span includes intervening chains and `data` throws when that span has gaps.

Inspect `fit.variableNames` and `fit.samplerColumnNames` to discover available outputs. Read individual components by exact CSV label, [select a dense tuple member](#read-tuple-members) or [pair the components of a complex coefficient](#read-complex-draws). Variables with zero-length dimensions emit no columns, so a CSV cannot establish their presence or shape. `fit.chain(i).metadata` reports sampler settings; `fit.chain(i).timing` reports the recorded phase durations in seconds when available.

Use `fit.samplerDiagnostics()` to inspect divergent transitions, maximum-depth hits, acceptance, step sizes, leapfrog steps and energies in the retained HMC draws. Each entry in `diagnostics.chains` identifies its chain. For example, `diagnostics.totalDivergences` counts divergences across chains and `diagnostics.minimumEbfmi` gives the lowest chain E-BFMI. Inspect `.isNull` before reading `.get` when a statistic may be unavailable, such as E-BFMI for constant energy or a tree-depth count for static HMC.

## How draws are stored

CmdStan writes one saved draw per CSV row. Within that row it walks down each matrix column before moving to the next column. Here are the matrix columns from the example:

| Saved draw | A.1.1 | A.2.1 | A.1.2 | A.2.2 |
|---|---:|---:|---:|---:|
| 1 | 2 | 1 | 3 | 4 |
| 2 | 1 | 3 | 2 | 4 |
| 3 | 3 | 0 | 1 | 2 |

**To follow a coefficient, read down the table.** CmdStanD stores each of these columns contiguously, so `a.series(0, 1)` gives a view of `[3, 2, 1]`, the trace for Stan's `A[1, 2]`. Stan indices start at one and D indices start at zero.

**To work with a whole draw, read across the table.** For draw 1, the matrix rows are `[2, 3]` and `[1, 4]`, giving determinant `2*4 - 3*1 = 5`. In CmdStanD's buffer, the first value of each coefficient trace belongs to that draw. For a numerical routine that accepts strides, the distances between adjacent rows and adjacent columns are `N` and `N*R` doubles, respectively, for `N` saved draws and `R` matrix rows. A routine that requires a packed row-major matrix needs the entries copied in row order. The example computes directly from the traces.

**What about an array of matrices?** Suppose the model declares `array[2] matrix[3, 4] A`, one matrix per group. The axes of the view are saved draw, group, row, and column. To follow the bottom-right entry of the second group's matrix through the chain:

```d
auto a = chain.variable("A");
auto n = chain.sampleCount;
assert(a.shape == [n, 2, 3, 4]);
assert(a.strides == [1, n, 2*n, 6*n]);
assert(a.series(1, 2, 3) is chain.column("A.2.3.4"));
```

**What can a CSV tell you about the Stan type?** The labels give the indexed extents. The model declaration tells you what each axis means. For example, a `vector[3]`, a `row_vector[3]`, and an `array[3] real` all produce the labels `x.1, x.2, x.3`. Use the declaration to choose row or column orientation for linear algebra. See the [CmdStan CSV format](https://mc-stan.org/docs/cmdstan-guide/stan_csv_apdx.html).

## Select a matrix with Mir

Add the optional DUB dependency `cmdstand:mir` and import `cmdstan.mir : asSlice`. Use one selector for each axis, starting with the saved draw. An integer fixes one coordinate. A range keeps that axis, and `0 .. $` keeps its full length. For the array of matrices above:

```d
import cmdstan.mir : asSlice;

auto draws = a.asSlice;                         // [draw, group, row, column]
auto trace = draws[0 .. $, 1, 2, 3];            // One entry across all draws
auto matrices = draws[0 .. $, 1, 0 .. $, 0 .. $]; // All matrices for group 1 (zero-based)
foreach (matrix; matrices) { /* use matrix[row, col] */ }
assert(matrices[0][2, 3] == trace[0]);         // Random access to the first matrix
```

The first bracket expression returns a native Mir slice with one axis per range, or a single value if every selector is an integer. A slice shares the draw buffer, keeps it alive, and exposes its elements as read-only. The selected matrix retains its row and column strides. To call an in-place factorization, copy the selected matrix into a writable workspace of the layout that routine expects. You can reuse the workspace for successive draws.

The [Mir example](../examples/mir-draws/app.d) follows a scalar trace and computes a determinant directly from each strided 2×2 matrix. Run it from the repository root to produce the same three plotting columns as the core example:

```sh
dub run --quiet --root=examples/mir-draws -- examples/draws/square.csv > traces.csv
```

## Supply a Mir slice

Use `asStanArray` for an ndslice field in the same struct or string-keyed associative array you would pass to `model.sample` or `writeStanJson`. The writer reads logical coordinates directly from the view. A transpose or stride changes which elements appear in JSON without packing a temporary matrix. The view borrows its input until serialization finishes.

```d
import cmdstan.json : writeStanJson;
import cmdstan.mir : asStanArray;
import mir.ndslice.dynamic : transposed;
import mir.ndslice.slice : sliced;

auto columns = [1, 2, 3, 10, 20, 30].sliced(2, 3);
writeStanJson("data.json", ["X": columns.transposed.asStanArray]);
// X is [[1,10],[2,20],[3,30]], suitable for Stan matrix[3, 2] X.
```

The [Mir linear regression example](../examples/mir-regression/app.d) samples with a transposed design matrix, exposes the coefficients as read-only Mir slices, and checks all fitted means against the input rows. With CmdStan configured, run `dub run --root=examples/mir-regression -- examples/mir-regression/regression.stan` from the repository root.
