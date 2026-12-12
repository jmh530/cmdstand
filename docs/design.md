# Design and source record

## Layers

The root DUB package owns native D data and numerical buffers. Every inference method, posterior summary and diagnostic must be usable with the core and the relevant upstream CmdStan executables. Only explicitly selected adapter subpackages may depend on Mir. An adapter may borrow native storage, or traverse a numerical input by logical index for serialization. The core provides neither a Mir-specific overload nor a transitive Mir dependency. Statistical functionality can overlap with mir-stat without coupling the two releases.

The optional `cmdstand:install` executable downloads a pinned release archive or accepts one supplied by the caller. It verifies a private copy before extraction against SHA-256 digests recorded for each official release asset. Optional cache writes are best effort. [CmdStan 2.39.0 assets](https://api.github.com/repos/stan-dev/cmdstan/releases/tags/v2.39.0) and [CmdStan 2.40.0 assets](https://api.github.com/repos/stan-dev/cmdstan/releases/tags/v2.40.0)

Creating the versioned destination reserves it for one installer, and a marker excludes incomplete builds from discovery and explicit selection. CmdStan builds at its final path so absolute paths recorded by upstream Make remain valid. The installer clears the marker only after checking the build and tools. [Upstream installation procedure](https://mc-stan.org/docs/cmdstan-guide/installation.html)

The file contracts are the foundation. A CSV reader owns numeric buffers and knows nothing about model compilation. A streaming JSON writer accepts named D data or a JSON object. A synchronous process supervisor accepts an executable and existing JSON, then returns artifact paths. The model convenience method composes these pieces and manages temporary files.

An explicit installation snapshots the selected root and release. Compilation prepares the Stan source in a fresh staging directory and invokes GNU Make when a build is needed. The target retains the source basename for ordinary identifiers. Other filenames use a Make-compatible identifier with a digest of the original name so the CSV records a distinguishable model name. The build directory holds the executable, its runtime companions, model info and compiler log. The model records its source and installation. Closing the handle removes the directory. Builds against one installation use a lock across wrapper processes sharing a temp directory. Calls to close must occur after active uses of that model have finished.

CmdStanD runs `stanc --info` in the original model directory with an ordered include search path. When the metadata lists included files, it runs `stanc --auto-format --canonicalize=includes` with the same source, working directory and search path, and writes the expanded program into staging. Make translates that file using the installation's build settings. This lets stanc resolve nested includes and report missing files against the original sources. Runtime diagnostics refer to the staged program's line numbers. Single-file models are staged byte for byte in a new file. The staged file has its own permissions so closing the model can remove it even when the original is read-only.

When requested, pedantic warnings are enabled during Stan-to-C++ translation. A second Make file appends the flag after CmdStan loads its configuration, preserving installation flags. The model handle exposes the combined compiler and Make log through `buildLogPath` until close.

Persistent caching needs the resolved transitive include graph, effective options, installation and compiler identity, platform, and build-local settings. An executable timestamp alone cannot capture these inputs. For explicit reuse, CompiledModel.save copies the executable and any adjacent Windows TBB runtime into a new caller-owned directory. CompiledModel.open borrows an executable by path. Closing a borrowed handle leaves the files in place. Opening does not recover build metadata or check source freshness.

Native Windows and Linux probes on both supported releases found that Make can consider a model current after translation flags change, and that identical displayed compile commands can resolve different headers. Fresh builds are the default. A caller can opt into source-based reuse or force a new build. [Build cache investigation](build-cache.md)

Each fresh build writes an internal `build-record.json` in the private directory removed by `CompiledModel.close`. Format version 2 records the SHA-256 of the exact staged Stan bytes, the staged filename stem (`sourceStem`), ordered source search directories, installation path and release, host OS and architecture, Make command and requested threading and pedantic settings. For example, a staged file named `bernoulli.stan` has the stem `bernoulli` even when a stanc option changes the model name reported in the CSV.

After reading the installation configuration and CmdStanD's overrides, Make reports the global translation, compiler and linker settings in the build log. The record stores literal values and values Make has already expanded. A recursive definition containing a dollar sign gets JSON null for that setting, so recording it never evaluates a recipe-time expression such as `$@` (the current target). If the log lacks a complete block of single-line settings, the whole `makeSettings` field is null.

The record deliberately omits the temporary staging path. Its fields describe inputs for comparison. Target-specific Make overrides, compiler binaries, system headers and linked library contents can still change outside those fields. Setting CompileOptions.cacheDir enables lookup after source preparation.

The lookup compares the prepared source and requested options with a completed build record. A miss uses the same staged bytes for compilation. Running Make even in query mode would run upstream compiler probes. Instead, for stock 2.39.0 and 2.40.0 installations, CmdStanD checks the release Make rules against their SHA-256 digests and fingerprints the inherited environment and the paths, sizes and modification times of stanc, Make and the stock C++ driver. On POSIX, the tool search skips non-executable files. An empty or relative `PATH` entry before the selected tool requires a fresh build because the result can depend on the working directory. Only the aggregate digest is stored. An unrelated environment change can therefore require a fresh build.

For these stock rules a deferred compiler or linker flag can be compared through its defining inputs. A missing settings block, unknown required literal, custom Make configuration, changed fingerprint or older record requires a fresh build. This assumes the installation's generated dependency files still come from the stock build. Replacing a tool while preserving its path, size and modification time can escape detection, as can changes to a system header or linked library. The cache verifies SHA-256 checksums of the copied executable, build log, build record and any adjacent Windows TBB runtime before returning a handle.

`CompileOptions.enableThreads` requests `STAN_THREADS=true` on the Make command line. Its default leaves installation settings in effect. CmdStan 2.39.0 and 2.40.0 distinguish the threaded main object and precompiled model header by filename. Each call returns privately owned model files.

A slot under the caller's cache directory is keyed by the absolute installation and source paths. Callers hold a slot lock across lookup, build and publication. Each eligible build copies its artifacts into a new generation and atomically replaces the current-generation pointer after all copies and checksums succeed. A hit copies from the selected generation under the same lock. Closing a model removes its private workspace. Replacing a generation leaves all live handles usable. An interrupted writer can leave an unreferenced generation, which can be cleared with the cache.

## Chain and file ownership

The [posterior draw layout investigation](draw-layout-investigation.md) compares independent chain storage with three packed alternatives and measures the cost of converting an existing fit.

A fresh directory per run and per-chain working directories isolate auxiliary outputs. Each child receives an argv vector, numeric chain ID, and shared seed. Log files avoid pipe backpressure. Cancellation stops and reaps direct model children. Compiler process-tree cancellation is future work. A failed run is retained, and the exception includes its location. Callers own existing input files and retained outputs.

`parallelChains` limits the number of simultaneous chain processes. Each child receives its own `STAN_NUM_THREADS` value from `threadsPerChain`, which defaults to one. For a larger count the runner also passes `num_threads` explicitly so an executable built without thread support reports an argument error. Thread counts are positive and fit in a CmdStan integer. The parent environment is unchanged.

The file-oriented sampler resolves all caller-owned initialization files before launching any chain. One file is shared, and an array is checked against the requested chain count and indexed by launch order. The model API also accepts named D values, which it serializes once per shared value or once per chain into the run directory. An explicit initialization and zero initialization are mutually exclusive.

Stan data is a named JSON object. Arrays use logical nested indexing, matrices enter by row, and real nonfinite values use quoted Stan spellings. Sampling CSV uses one-based labels and enumerates the first parameter index fastest. The reader validates expected thinned row counts from configuration and preserves original comments. When an adaptation marker is present, it must fall after exactly the declared number of saved warmup draws. Markerless files use the configured counts alone. Sampling and saved-fit import write directly into one numerical allocation per phase. The offset is `(column * chains + chain) * savedIterations + iteration`. Standalone CSV reads have one chain. This layout gives each scalar coefficient a native pooled slice and supports borrowed matrix sequences. A view keeps its phase alive. The tradeoff is a larger stride between coefficients of one chain and an up-front allocation for all requested chains. [Measurements and decision](draw-layout-investigation.md)

Native bulk ESS shares R-hat’s input shape, rank normalization and reusable workspace. It computes early autocovariance lags directly and switches to pooled, zero-padded power spectra when a long positive lag sequence persists. Each diagnostic call gathers the selected parameter independently. [Bulk ESS validation](../benchmarks/layout/rhat-traces.md#bulk-ess)

Native R-hat accepts one sized range of equal-length traces per scalar parameter. It gathers the selected values into scratch storage for pooled ranking and keeps the chain indices for split-chain variance calculations. The same function accepts contiguous and strided traces. [API example](draws.md#compute-r-hat)

Fits use zero-based D indexing in launch order for live runs and in caller-supplied file order for imports. A saved-fit import decodes each chain once. It validates the recorded model, sampler and draw layout, accepts zero and nonconsecutive IDs and differing seeds, and leaves process artifacts empty. For native multi-chain output, the recorded output names and chain count identify each file within the range beginning at the recorded ID. A matching directory suffix can distinguish repeated basenames, including relative names beginning with `./`. A unique basename suffices after relocation. Ambiguous names are rejected. Source files remain caller-owned.

For a parameter with shape 2 by 3, the first two CSV columns are `m.1.1` and `m.2.1`. The core `DrawView` exposes axes [iteration, row, column] and element strides [1, C*n, 2*C*n] for C chains and n saved iterations per chain. Sampling and warmup views use their own phase lengths. A lookup scans the header and validates the requested block's rank, contiguity, indices and ordering. The resulting view holds small shape and stride arrays and a read-only slice of the original draw buffer. Coordinate access requires no further header lookup.

For selected imports the first full header determines a source-to-destination column map. Each later file must match that full header. Numeric conversion validates every cell and writes retained values directly into the packed phase buffers. The fit records incomplete variable blocks so a retained prefix cannot silently change the shape. Generated quantities use the original files. [Selective loading](draws.md#load-selected-columns)

Fit-level scalar column lookup uses the reader’s exact-label index and returns a borrowed slice of the packed phase. Column iteration follows CSV order, including individual elements of structured variables. The log density `lp__` belongs to model draws in both selection and iteration. Other labels ending in `__` are sampler diagnostics and are opt-in during iteration. [Named column access](draws.md#summarize-named-columns)

The header establishes indexed extents for dense numeric outputs of any rank. The last label in a canonical block gives its extents, including singleton axes. The reader checks their product against the observed column count by successive division, then verifies every label with the first index varying fastest. A vector, row vector and one-dimensional array can have identical CSV labels. Variables that emitted no columns have no recoverable shape. Other output encodings remain accessible by exact column label.

The optional DUB subpackage `cmdstand:mir` exposes a runtime-rank indexing handle through `DrawView.asSlice`. The first bracket expression supplies one integer or half-open range per input axis. The number of ranges determines the compile-time rank of the native Mir result, a `Slice!(const(double)*, N, Universal)`. All-integer selection returns a scalar. The adapter checks dimensions, bounds and strides against the buffer, and shares the GC-owned numeric storage. The resulting slice supports Mir iteration and random access. A rank-checked fit variable exposes its native Mir slice directly. Its `draws.asSlice` combines chain and iteration into one leading axis.

Like the [dstan Mir example](https://github.com/jmh530/dstan/blob/7c7d797/examples/mir-draws/source/columns.d), the adapter exposes the native buffer through ordinary Mir indexing. CmdStanD keeps posterior views read-only and groups them in the existing optional subpackage. Model inputs cross a JSON file boundary, so the writer visits their logical coordinates during serialization.

An input container opts into rectangular numerical serialization with `asStanArray`. Its shape is a fixed-length `size_t[N]` and its index operation accepts a coordinate of that type. The core owns JSON formatting, shape checks, and recursion over axes. It allocates no packed copy of the input. The optional Mir package exposes this operation for ndslice views, including transposed, strided and read-only data. A zero-length axis emits an empty list at that nesting depth; JSON cannot encode the extents of subsequent axes in that branch. When writing an array of views the writer checks their full shapes, including those hidden extents.

## Posterior summaries

`fit.samplerDiagnostics()` computes counts and means over saved post-warmup rows in each HMC chain, including for transient fits. Depth hits use each NUTS chain's recorded maximum. Static HMC and fixed-parameter output omit diagnostics specific to NUTS. Missing statistics are represented by null. E-BFMI uses the mean squared difference of adjacent saved energies divided by the sample variance within that chain. This follows [ArviZ 0.22.0](https://github.com/arviz-devs/arviz/blob/v0.22.0/arviz/stats/diagnostics.py#L444-L469). Thinning changes the lag between successive saved energies. The overall report takes the lowest defined chain E-BFMI only when all chains have one. Upstream `diagnose` on the two supported releases flattens chains for this calculation. CmdStanR 0.9.0 uses a different finite-sample numerator normalization in its [per-chain implementation](https://github.com/stan-dev/cmdstanr/blob/v0.9.0/R/utils.R#L299-L318).

`CmdStan.summary` passes chain CSV paths to the selected installation's `bin/stansummary`. CmdStan computes the statistics and writes its machine-readable CSV at 17 significant digits. Each invocation owns a temporary directory for the output and process log. The caller owns the chain files. The returned table owns its data, so callers can query it after removing those files. A transient fit must be sampled with output retention enabled if its chain CSVs will be needed later.

`readSummaryCsv` is independently usable. It preserves upstream row and statistic labels, including bracketed parameter indices and percentile columns. Undefined diagnostics retain their upstream floating-point values. The parser shares the sampling reader's locale-independent numeric conversion.

Before launching the tool on multiple chains, CmdStanD checks the identity of each file so aliases of the same file cannot count twice. For chains with saved warmup, it streams through the warmup rows to check for the comment where the upstream reader resumes. The first comment must follow exactly the expected number of thinned warmup rows. An earlier comment would make the tool include warmup in its statistics, and a missing separator can leave it waiting at end of file.

`CmdStan.diagnose` uses the same chain file checks and returns the installed tool's text report. CmdStan 2.39.0 and 2.40.0 exit successfully even when they report divergences or poor mixing. A nonzero exit raises `DiagnoseException` with the captured output. Both versions can also skip an unreadable file and exit successfully when another file opens. The wrapper treats that upstream message as a failure so the report covers every requested chain.

## Optimization

`runOptimize` retains the command, CSV and logs for callers working with an existing executable and JSON file. `model.optimize` also accepts native D data and reads the result into memory before cleaning up a successful transient run. Failed runs retain their files for inspection. The result owns the decoded iteration history and its final constrained estimate independently of those files.

Optimization and sampling share numeric conversion and dense variable indexing. Optimizer rows have their own table because they represent successive estimates of a mode. The final `converged__` code distinguishes a convergence criterion from the iteration limit. The Jacobian setting changes the objective and is recorded on the imported result.

## Upstream evidence

- [CmdStan 2.40.0 build rules](https://github.com/stan-dev/cmdstan/blob/v2.40.0/make/program) and [upstream multi-chain tests](https://github.com/stan-dev/cmdstan/blob/v2.40.0/src/test/interface/multi_chain_test.cpp) define the actual process contract. Inspected 2.39.0, 2.40.0 and development revision 11c2e3d1.
- [CmdStanPy 1.3.2 compiler](https://github.com/stan-dev/cmdstanpy/blob/v1.3.2/cmdstanpy/compilation.py) and [fit implementation](https://github.com/stan-dev/cmdstanpy/blob/v1.3.2/cmdstanpy/stanfit/mcmc.py) inform include discovery, toolchain handling and separate warmup access. The development snapshot was 6b280445.
- [CmdStanR 0.9.0 runner](https://github.com/stan-dev/cmdstanr/blob/v0.9.0/R/run.R) and [development compilation note](https://github.com/stan-dev/cmdstanr/blob/fb57d0826c7bb4f743ea1b37ddaf08e971aa7a56/dev-notes/compilation-state.md) inform failure reporting and future persistent caching.
- [Stan.jl 10.8.4](https://github.com/StanJulia/Stan.jl/tree/v10.8.4), StanBase 4.12.4 and [StanSample 7.10.3](https://github.com/StanJulia/StanSample.jl/blob/v7.10.3/src/stansamples/read_csv_files.jl) distinguish the numerical storage layer from downstream adapters.
- [Stan JSON](https://mc-stan.org/docs/cmdstan-guide/json_apdx.html) and [CSV](https://mc-stan.org/docs/cmdstan-guide/stan_csv_apdx.html) specify different multidimensional orders. The checked-in matrix fixture is hand-authored with distinguishable coordinates.

The Bernoulli CSV fixture is chain 1 from the CmdStan 2.39.0 integration run using the release's Bernoulli model and data, seed 12345, zero initialization, 100 warmup iterations, 31 sampling iterations, thinning by two and 17 significant digits. The two file paths and trailing whitespace were normalized. The cross-interface test compares every saved sampling column with CmdStanPy.

`tests/fixtures/bernoulli-summary-2.40.0.csv` is the output of CmdStan 2.40.0 on Linux from `stansummary --sig_figs=17 --csv_filename=tests/fixtures/bernoulli-summary-2.40.0.csv tests/fixtures/bernoulli-2.39.0.csv`.

## Reusing fitted parameter files

Standalone generated quantities launches one process per fitted CSV in the caller's order. The single-input writer produces correctly labeled columns on both supported versions. CmdStan 2.39.0's multi-input writer prepends unlabeled parameter columns, and its single-input RNG uses stream 1. CmdStan 2.40.0 honors the requested ID. CmdStanD increments the ID and any explicit 32-bit seed for each subsequent file, wrapping the seed at its unsigned limit. Each invocation has its own timeout and start callback.

CmdStan reads every numeric row supplied to standalone generated quantities. To avoid generating predictions from saved warmup or intermediate optimizer estimates, CmdStanD streams the selected rows into a private fitted file and preserves their original numeric text. A sampling file supplies its retained rows after warmup, an optimization file supplies its final estimate, and an ADVI file supplies its approximate draws after the location row. CmdStan checks the parameter names and order against the prediction model before generating each group. [Upstream fitted CSV reader](https://github.com/stan-dev/cmdstan/blob/v2.40.0/src/cmdstan/command_helper.hpp)

Callers own imported and explicitly retained files. Keep them accessible and unchanged for subsequent runs. Set `GeneratedQuantitiesOptions.run.outputDir` to preserve generated CSVs, staged input files and process logs. A successful transient prediction releases these files after decoding its numeric tables. Each table contains only generated quantities. A live prediction checks the output row count against its fitted input. When importing generated output alone, a file cut short between two complete rows can still parse successfully.

## Variational inference

Both ADVI algorithms write a row evaluated at the fitted location in unconstrained coordinates, followed by `output_samples` approximate draws. The model transforms the location before writing it. For example, a bounded parameter's value in that row may differ from its mean across the draws. CmdStanD exposes the location as a one-row `estimate` table and the draws as a separate `draws` table. A retained stdout log can supply the termination reason when reopening a fit. [Stan 2.40.0 ADVI implementation](https://github.com/stan-dev/stan/blob/v2.40.0/src/stan/variational/advi.hpp)

## Pathfinder

The primary CSV contains draws from one path, all successful paths pooled together, or an importance-resampled mixture. CmdStanD records which layout was requested and exposes the original `path__` column alongside model variables. A resampled path can appear many times or contribute no rows. Individual path CSVs, when retained, preserve the draws before resampling. See the [Pathfinder guide](pathfinder.md) for import and retention semantics.

## Standalone Laplace

CmdStan accepts modes on the constrained scale and builds the Gaussian in unconstrained coordinates. A mode taken from an optimizer carries its Jacobian setting into the approximation. Both supported CmdStan releases consume the first numeric row of an optimizer CSV, so CmdStanD stages a mode containing only the final estimate before launching Laplace. The same handoff works with an in-memory optimizer result after its temporary files have been removed. [Mode handling and result semantics](laplace.md)

## Development checks

- `dub test` runs fixture, discovery, and data tests.
- `dub test :mir` runs the optional ndslice adapter tests from the repository root.
- `dub run --root=tests/process` exercises subprocess scheduling and cleanup without CmdStan.
- With `CMDSTAN` set, run `dub run --root=tests/integration -- examples/bernoulli/bernoulli.stan` from the repository root.
- An additional empty output parent argument makes the integration suite export D-decoded columns. Run `python tests/cross_interface/check.py OUTPUT_PARENT` with CmdStanPy 1.3.2 installed to compare them independently.
- `dub run --root=benchmarks --build=release -- CHAIN.csv COLUMN` reports parser throughput and column traversal time. Use `--json ROWS` as the benchmark arguments to time typed matrix serialization. Measure peak RSS externally and record input dimensions and compiler alongside results.
