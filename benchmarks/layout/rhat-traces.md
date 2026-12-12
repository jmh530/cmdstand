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

## Bulk ESS

The same driver checks `essBulk` through the actual CmdStanD and DStan column accessors. Bulk-ESS measurements used the DStan result module at `f08ba965f6cc1830f9293819b58e703f87b4c0f6`. Generate the bulk-ESS fixtures with the pinned R package, and compile both versions of the driver from the same checkout. The direct-only build uses the benchmark version flag to disable the FFT switch. All other compiler flags and the fixture directory are shared.

```sh
Rscript benchmarks/layout/rhat_reference.R .dub/ess-fixtures --ess
```

```powershell
$compiler = 'C:/Program Files/LDC 1.43/bin/ldc2.exe'
$dstanSource = 'C:/Users/ss4jo/Documents/Github/dstan/source'
$flags = @('-O3', '-release', '-boundscheck=on', '-i', '-Isource', "-I$dstanSource")
& $compiler @flags '-of=.dub/ess-adaptive.exe' benchmarks/layout/rhat_traces.d
& $compiler @flags --d-version=CmdStanDBenchmarkDirectEss '-of=.dub/ess-direct.exe' benchmarks/layout/rhat_traces.d
& ./.dub/ess-direct.exe .dub/ess-fixtures --ess
& ./.dub/ess-adaptive.exe .dub/ess-fixtures --ess
```

The reference is `posterior::ess_bulk()` from posterior 1.5.0. Seven columns exercise independent normal draws, an AR(1) process with coefficient 0.995, steady drift, an antithetic AR(1) with coefficient −0.9, ties, constant input, and one constant chain. The fixtures include saved warmup and odd iteration counts. Both owners agreed with all 49 reference entries at lengths 6, 9, 128, 129, 2,048, 2,051 and 16,384, including undefined values. The five-draw fixture checks the explicit minimum of three iterations per split. [Reference algorithm](https://github.com/stan-dev/posterior/blob/v1.5.0/R/convergence.R)

The calculation centers each split independently. Lag covariance uses the split length as its denominator at every lag. Consecutive even/odd lag sums must stay positive to continue, and the contributing pairs are constrained to be nonincreasing. The final even-lag term and the upper bound of S × log10(S) follow posterior's improved estimate for antithetic draws. When the algorithm advances no lag pair, posterior 1.5.0 returns half the retained draw count for otherwise valid input. A constant chain alongside varying chains can yield a finite ESS. For two million alternating binary draws, the first pair sum is slightly negative and ESS is one million. Changing only the second draw from one to zero raises ESS to the cap. The unit suite checks both values against posterior 1.5.0.

### Cost of long positive lag sequences

These Windows measurements used the R-hat environment and optimized build described above. Each entry is the median of five full named-parameter calls on a warm CmdStanD fit with four chains. The commands above reproduce both columns on identical generated fixtures. Ranges in parentheses cover the five trials for each build. Times are milliseconds per parameter.

| Draws per chain | Fixture | Direct only | Adaptive |
|---:|---|---:|---:|
| 128 | Independent | 0.039 (0.036–0.058) | 0.041 (0.037–0.065) |
| 128 | Persistent | 0.055 (0.053–0.070) | 0.064 (0.054–0.076) |
| 2,048 | Persistent | 6.611 (6.521–6.917) | 2.139 (2.046–2.212) |
| 16,384 | Independent | 12.338 (12.242–12.564) | 12.479 (12.172–14.838) |
| 16,384 | Persistent | 101.143 (93.678–130.253) | 19.110 (18.648–19.245) |
| 16,384 | Drift | 347.033 (343.920–369.335) | 13.597 (12.495–14.678) |

The direct loop stops early for short positive sequences. At lag 64, if a split contains at least 512 draws, the implementation switches to an FFT with enough zero padding for linear autocorrelation. It sums the power spectra across splits and uses one more transform for the pooled lag sums. A near-zero pair is rechecked directly before deciding whether to continue. For the initial pair the implementation sums squared adjacent-score sums and the two endpoints; this preserves precision when successive draws almost cancel. The thresholds are implementation choices tested on one host.

Both paths reuse the ranking workspace. The FFT path additionally retains its Phobos plan, two real arrays, and one complex array sized to the next power of two at or above twice the split length. The buffers are reused across chains and subsequent parameters. Phobos uses float twiddle factors on this toolchain. The largest finite relative difference against R was 5.94e-8 on the FFT-sized fixtures and below 5e-16 on the shorter fixtures. The direct-only build stayed within 1.61e-14 across these cases. The driver uses relative tolerances of 1e-7 and 1e-11 respectively and checks the direct-only build at 1e-11 for all lengths. These observations do not establish a general numerical error bound.
