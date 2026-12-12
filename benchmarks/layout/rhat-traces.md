# Rank-normalized split R-hat over borrowed traces

One Phobos function can consume a sampling-fit column or a TinyStan result column. In this experiment the owners differ only in how the caller obtains a range of chain traces. The function traverses each trace once, records each value with its original index, and performs the rest of the calculation in reusable storage. It leaves both fits usable for subsequent analysis.

```d
RhatWorkspace work;
auto fromCsv = rhat(fit.column("theta").byChain, work);

auto traces = iota(native.shape[0]).map!(c => native.posteriorColumn(c, "theta"));
auto fromTinyStan = rhat(traces, work);
```

Both calls use the actual result types. The driver reads synthetic sampling CSVs with CmdStanD and independently loads the same rows into a DStan `Draws` with one saved warmup row per chain. The reference uses just the sampling rows. DStan's accessor resolves a column name per chain and returns a Phobos strided range. Neither caller needs to own a converted fit. The experiment requires a DStan source checkout to compile the driver. CmdStanD's core dependencies are unchanged.

## Reference behavior

The driver requires each of the six expected parameter names exactly once per fixture. The R script pins posterior 1.5.0 and uses its public `rhat()` as the oracle. Four chains with 8, 9 and 2,000 sampling draws cover six columns each, including ties, location and scale differences, a globally constant column, a binary column that becomes constant after folding, and one constant chain among varying chains. Both owners matched all 18 reference results to relative tolerance 1e-11, including undefined results. Each contains an extreme warmup value excluded by its sampling accessor.

For odd lengths, folding uses the median of *all* sampling draws, including the middle draw of each chain. Ranking uses the retained split-chain values. On the nine-draw scale fixture the unfolded component was 0.8660254, the folded component was 1.6770152 and taking the median after splitting instead produced 1.9411876. A shortcut that discards the middle values during gathering changes the reported diagnostic. [Reference implementation](https://github.com/stan-dev/posterior/blob/v1.5.0/R/convergence.R)

There is one deliberate boundary difference. Splitting three draws leaves one observation in each half, so the experiment returns NaN for fewer than four draws per chain. For four chains of three draws, posterior 1.5.0 drops a matrix dimension during subsetting and constructs a 4-by-2 matrix. It can return finite results, including 0.926239 for the fixture's theta column. The driver checks the D policy separately. The finite-input fixtures do not establish parity for nonfinite draws, extreme floating-point magnitudes or other posterior versions.

## Measurements

Windows x86-64, Intel Core Ultra 7 258V, LDC 1.43.0 (DMD frontend 2.113.0), optimized with bounds checks. Four chains, 2,000 sampling draws each, 100 stored columns. Each trial times selecting and computing three named columns (two with many distinct values, one with extensive ties), then divides elapsed time by three. Fifteen trials alternate owner order. Fixture generation, parsing, first allocation and reference checks are outside the timing. The checksum consumes every timed result.

| Borrowed source | Median per parameter | Trial range |
|---|---:|---:|
| CmdStanD packed column | 0.998 ms | 0.981–1.081 ms |
| DStan strided column | 1.064 ms | 0.990–1.178 ms |

The corrected public implementation produced checksum 127.0962994257. The trial ranges overlap on this host.

The two reusable arrays hold 8,000 value/index pairs and 8,000 normal scores, or 192,000 payload bytes on this 64-bit build. This accounts for algorithm-owned numerical arrays, excluding object headers, allocator overhead and sort stack. Sorting and scattering by original index preserve split-chain membership. The same storage serves the next column. The figures describe repeated analysis of a warm fit on one host and column selection pattern.

**Recommendation.** Keep the statistical input as a sized range of equal-length chain traces. The function checks chain lengths at entry and sorts the gathered column once. It ranks folded draws from both ends of the sorted values using the two central draws, which preserves ties even when their midpoint rounds to an endpoint. This example provides no reason to add a shared owning container or a public stride descriptor. For a second diagnostic, bulk ESS would test whether a workload with per-chain autocovariance needs anything more. The public implementation in cmdstan.convergence returns NaN for nonfinite inputs and for fewer than four draws per chain. The driver exercises that implementation directly.

## Reproduction

From the worktree root, generate fixtures with R 4.3.3 and posterior 1.5.0. The output directory is under the ignored DUB build tree. R can run in WSL on the same checkout.

```sh
Rscript benchmarks/layout/rhat_reference.R .dub/rhat-fixtures
```

On Windows, set the two paths below to the verified compiler and the DStan source directory. The tested DStan result module was at commit `a99df28065d38cc248dfd0655ea84f6e8170ee9b`. The driver uses its D-owned result type and does not launch inference.

```powershell
$compiler = 'C:/Program Files/LDC 1.43/bin/ldc2.exe'
$dstanSource = 'C:/Users/ss4jo/Documents/Github/dstan/source'
& $compiler -O3 -release -boundscheck=on -i -Isource "-I$dstanSource" '-of=.dub/rhat-traces.exe' benchmarks/layout/rhat_traces.d
& ./.dub/rhat-traces.exe .dub/rhat-fixtures
```
