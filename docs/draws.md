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

## How draws are stored

Use `fit.variable("A")` to select a model variable across chains. Its shape starts with chain and saved iteration, followed by the Stan indices. For a matrix, `fit.variable("A").series(0, 1)` returns a read-only trace per chain for Stan's `A[1, 2]`. Use `combinedSeries(0, 1)` when a plot or calculation needs one contiguous array. It copies draws in chain order. The default phase contains sampling draws; pass `DrawPhase.warmup` to select saved warmup. Each entry of `byChain` is a `DrawView` that also works with the optional Mir adapter.

Inspect `fit.variableNames` and `fit.samplerColumnNames` to discover available outputs. Complex and tuple outputs can be read by exact CSV column label on a chain. Variables with zero-length dimensions emit no columns, so a CSV cannot establish their presence or shape. `fit.chain(i).metadata` reports sampler settings; `fit.chain(i).timing` reports the recorded phase durations in seconds when available.

Use `fit.samplerDiagnostics()` to inspect divergent transitions, maximum-depth hits, acceptance, step sizes, leapfrog steps and energies in the retained HMC draws. Each entry in `diagnostics.chains` identifies its chain. For example, `diagnostics.totalDivergences` counts divergences across chains and `diagnostics.minimumEbfmi` gives the lowest chain E-BFMI. Inspect `.isNull` before reading `.get` when a statistic may be unavailable, such as E-BFMI for constant energy or a tree-depth count for static HMC.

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
