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

The same driver checks `essBulk` through the actual CmdStanD and DStan column accessors. Bulk-ESS measurements used the DStan result module at `277150ad7daa56590ecd8bfa964fea321b0e7162`. Generate the bulk-ESS fixtures with the pinned R package, and compile both versions of the driver from the same checkout. The direct-only build uses the benchmark version flag to disable the FFT switch. All other compiler flags and the fixture directory are shared.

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
| 128 | Independent | 0.015 (0.014–0.022) | 0.023 (0.022–0.034) |
| 128 | Persistent | 0.021 (0.020–0.026) | 0.031 (0.030–0.041) |
| 2,048 | Persistent | 2.377 (2.373–2.518) | 0.675 (0.668–0.707) |
| 16,384 | Independent | 4.454 (4.215–4.496) | 4.671 (4.522–5.114) |
| 16,384 | Persistent | 35.184 (34.266–44.818) | 6.864 (6.543–8.772) |
| 16,384 | Drift | 127.805 (121.424–138.695) | 4.722 (4.633–4.919) |

The direct loop stops early for short positive sequences. At lag 64, if a split contains at least 512 draws, the implementation switches to an FFT with enough zero padding for linear autocorrelation. Each forward FFT packs the two centered halves of one chain into the real and imaginary parts of its input. The real part of their complex autocorrelation adds the two within-half product sums. Cross terms contribute only to the imaginary part. Pooling the power spectra before inversion reduces four chains to four forward transforms and one inverse per ESS estimate. A near-zero pair is rechecked directly before deciding whether to continue. For the initial pair the implementation sums squared adjacent-score sums and the two endpoints; this preserves precision when successive draws almost cancel. The thresholds are implementation choices tested on one host.

Both paths reuse the ranking workspace. For a padded length N (the next power of two at or above twice the split length), the FFT retains N complex values, N real power sums and N/2 complex roots. These arrays hold 32N bytes in total and serve all splits and both ESS diagnostics. The forward transform leaves frequency bins in bit-reversed order. The inverse consumes the accumulated powers in that order, avoiding a separate permutation.

Both builds use a relative tolerance of 1e-11. The largest finite relative difference against R for bulk ESS was 1.61e-14 in both builds. The unit tests also compare every lag of small pooled transforms with direct linear products, including non-power-of-two splits and changes of workspace size.

## Tail ESS

Generate the tail fixtures with R 4.3.3 and posterior 1.5.0. Use the same two Windows builds as in [Bulk ESS](#bulk-ess), compiled from the revision being tested. The DStan checkout for these measurements was at `277150ad7daa56590ecd8bfa964fea321b0e7162`.

```sh
Rscript benchmarks/layout/rhat_reference.R .dub/ess-fixtures --tail
```

```powershell
& ./.dub/ess-direct.exe .dub/ess-fixtures --tail
& ./.dub/ess-adaptive.exe .dub/ess-fixtures --tail
```

The [posterior 1.5.0 reference](https://github.com/stan-dev/posterior/blob/v1.5.0/R/convergence.R) takes the minimum of two indicator ESS values. Select the pooled 5th and 95th percentiles with type-7 interpolation before splitting. Compare each value with each cutoff using `<=`. On the nine-draw middle fixture all four extreme low draws are middle iterations. Removing them before computing the cutoffs gives 16 instead of the expected undefined result. On the binary fixtures the upper indicator is constant and the lower estimate alone cannot determine tail ESS.

The driver adds binary, sparse and middle-iteration cases to the seven bulk fixtures. Both owners matched all 80 reference values at six or more draws per chain in both builds, including undefined results. Ten additional columns at five draws check the minimum length. As with bulk ESS, CmdStanD requires at least three observations per split even when R drops a dimension for very short chains. CmdStanD tests whether the retained indicators are constant. R also treats an original range smaller than machine epsilon as constant, so very small scales can differ.

The 3,000-draw fixture checks a precision regression. With R 4.3.3, set `set.seed(10)`, construct `x <- matrix(sample.int(1000000, 12000, replace = TRUE), 3000)` and set `x[, 1] <- 500000`. The reference `posterior::ess_tail(x)` is 2740.077320512841. The Phobos FFT in LDC 1.43.0 uses single-precision roots. Even postponing the FFT until lag 128 gave 2740.073866154354. The double-precision transform switches at lag 64, as for bulk ESS, and gave 2740.077320512184. Across the tail fixtures the largest finite relative differences were 2.40e-13 for the adaptive build and 4.85e-13 for direct products. These measurements do not guarantee an error bound on other inputs.

Median milliseconds per parameter for five warm CmdStanD calls on Windows x86-64 with LDC 1.43.0 and four chains, including column selection and both indicators.

| Draws per chain | Fixture | Direct only | Adaptive |
|---:|---|---:|---:|
| 2,048 | Persistent | 1.681 | 0.641 |
| 2,048 | Drift | 3.069 | 0.663 |
| 16,384 | Persistent | 48.184 | 5.650 |
| 16,384 | Drift | 205.976 | 5.796 |

## Mean ESS and MCSE

Generate the fixtures with R posterior 1.5.0, then use the two Windows builds from [Bulk ESS](#bulk-ess). The DStan source used here was at `fe4e7667e7e29ab575eac0be764b32fe9d7337fc`.

```sh
Rscript benchmarks/layout/rhat_reference.R .dub/ess-fixtures --mean
Rscript benchmarks/layout/rhat_reference.R .dub/ess-fixtures --mcse
```

```powershell
foreach ($mode in '--mean', '--mcse') {
    & ./.dub/ess-direct.exe .dub/ess-fixtures $mode
    & ./.dub/ess-adaptive.exe .dub/ess-fixtures $mode
}
```

The [posterior reference](https://github.com/stan-dev/posterior/blob/v1.5.0/R/convergence.R) computes `ess_mean` from split draws on their original scale. For `mcse_mean` it divides the sample standard deviation of all draws by the square root of that ESS. Two additional columns extend the seven bulk fixtures. One replaces the central iteration with -1,000 to test the different treatment of odd middle draws. The other adds an offset of one billion to integer draws.

A separate 20-draw chain and a copy shifted by one check the truncation boundary. The correlations at lags two and three sum to zero in exact arithmetic. Choosing a different origin when the range crosses zero used to change the sign of the rounding error and move the truncation point. Both traces give mean ESS 20.38461538461539 and MCSE 0.1590687896512456.

For each diagnostic, both packed CmdStanD and strided DStan traces matched all 65 reference cases in each build at relative tolerance 1e-11. The five-draw fixtures separately check the short-chain NaN policy. The largest observed relative differences were 6.87e-12 for mean ESS and 3.44e-12 for MCSE. CmdStanD checks for exact constancy of retained draws. R posterior 1.5.0 also treats a range below machine epsilon as constant, so extremely small scales can give different results.

For each owner the driver selects the drift column, warms the workspace once and measures ten more calls using `GC.allocatedInCurrentThread`. Windows LDC 1.43.0 reported zero GC bytes for both diagnostics in both builds at 128, 129, 2,048, 2,051 and 16,384 draws per chain. The measurement includes column selection. Initial workspace growth and other inputs, including the fallback for near-zero lag sums, are outside this measurement.
