# Roadmap to v0.1.0

## Starting point

At `0ed7491` the public workflow covers existing CmdStan installations, model compilation, JSON data, MCMC sampling, reopening chains, and running the installed `stansummary` and `diagnose`. Compilation supports nested includes, threading, pedantic warnings, saved executables and opt-in cache reuse. Both CmdStan 2.39.0 and 2.40.0 are tested. The CI compiler matrix uses LDC 1.43.0 on Linux, macOS and Windows, and DMD 2.114.0 on Linux and Windows. Earlier compiler compatibility remains unverified.

SampleFit packs each phase by scalar column, chain and iteration. Standalone chain reads own their phase storage. The fit exposes pooled and per-chain views through the same variable lookup. Dense multidimensional views and optional Mir output slices already exist. The checked-in non-square integration model exercises Stan column ordering. The Python reference test currently compares retained Bernoulli columns against CmdStanPy 1.3.2. [Design and upstream source record](docs/design.md)

### Performance reference

On Windows x86-64 with LDC 1.43.0 and DUB's release build, the existing benchmark parsed a 9,912,678-byte LF CSV with 100,000 retained rows and eight columns at 51.47 MiB/s (4.36 million values/s). Traversing the contiguous theta column took 85.1 microseconds. Peak process working set was 14.27 MiB. The input repeated the checked-in Bernoulli fixture's 16 sampling rows 6,250 times with an updated header and no warmup.

Serializing a native 100,000-by-3 matrix with the same benchmark produced 31.15 MiB/s and a 10.63 MiB peak working set. Values are medians of three measured runs after a warmup. Model compilation was also active on the host. Use these as observational baselines, and repeat under matched load before drawing performance conclusions.

## Delivered since the baseline

- [Mean ESS and MCSE](docs/draws.md#estimate-the-monte-carlo-error-of-a-mean) estimate the sampling efficiency and Monte Carlo error of a posterior mean directly from chain traces.
- Native [tail ESS](docs/draws.md#compute-tail-effective-sample-size) measures sampling efficiency at the 5th and 95th percentiles using the same borrowed traces and workspace.
- Native [bulk ESS](docs/draws.md#compute-bulk-effective-sample-size) shares ranking and workspace storage with R-hat and estimates autocorrelation on split-chain traces.
- Native [rank-normalized split R-hat](docs/draws.md#compute-r-hat) consumes borrowed chain traces and supports reusable per-parameter scratch.
- [Selective saved-fit import](docs/draws.md#load-selected-columns) supports independent model and sampler selections by name or wildcard.

- Fit-level named columns expose pooled and per-chain scalar traces for analysis. The [summary example](examples/column-summary/app.d) computes one row per coefficient with Phobos.

- PR #19 added upstream syntax checking and model metadata inspection.
- PR #20 added HMC tuning, fixed-parameter sampling, chain-specific progress and timeouts.
- PR #21 added phase-aware fit-level variable views, explicit chain combination, per-chain metadata and timing, and structured HMC diagnostics over retained draws.
- PR #22 added Newton, BFGS and L-BFGS optimization, opt-in iteration history, final estimates, Jacobian settings and reopening retained CSVs. The integration suite checks the Bernoulli mode and compares saved optimizer output with CmdStanPy.
- PR #23 added standalone generated quantities for retained and imported sampling chains and saved optimizer estimates. The prediction example uses the included Bernoulli fixture.
- PR #24 added mean-field and full-rank ADVI. Both algorithms return the transformed variational location and approximate draws separately. Retained draws can supply standalone generated quantities.
- PR #25 added Pathfinder support for single and multiple paths, optional importance resampling, and reopening primary and individual path CSVs.
- PR #26 added standalone Laplace support for optimizer results, saved optimizer CSVs and constrained JSON modes. The inference example runs optimization and Laplace with a shared Jacobian setting.
- The opt-in DUB installer verifies and builds supported official releases. Existing installations can still be selected directly.
- The optional Mir workflow streams transposed and strided input slices to JSON and uses read-only posterior slices in a runnable regression example.
- The core hierarchical logistic example demonstrates sampler tuning and per-chain diagnostics, and checks every group probability against the parameters of its draw.
- The inference output audit covered partial runs, unreadable output and reuse of fitted results. Live sampling decode errors retain chain reports and the underlying exception. Generated quantities validates each group before launching the next. Pathfinder stages caller-owned read-only initialization files with removable private copies. Integration coverage includes reopening retained sampling CSVs for predictions and reusing both transient optimizer estimates and reopened optimizer CSVs for Laplace.

- The compilation reliability review covered cleanup of read-only model sources on Windows and cross-process build locking through installation aliases.
- The CSV reliability review covered saved warmup boundaries in sampling imports, generated quantities, summaries and diagnostics, and native multi-chain IDs for relative output paths with repeated basenames.
- The [inference walkthrough](docs/inference-workflow.md) follows a standalone core DUB application from fitting through prediction in a second session. Its example ran on Windows with LDC 1.43.0 against CmdStan 2.39.0 and 2.40.0 using the retained chain files.
- External DUB consumers exercised the core and optional Mir adapter on Windows and Ubuntu with LDC 1.43.0 and DMD 2.114.0. The CI consumer checks resolve path dependencies with registry access disabled, verify the standalone dependency graph, and exercise native draws, transposed Mir inputs and non-square posterior slices.
- The [local API reference](docs/manual.md#api-reference) indexes the public core modules and documents model, draw and file lifetimes. The optional Mir reference includes a fixture-backed slice example. Generated links, member entries and examples were checked on Windows and Ubuntu.

## Release candidate verification

The implementation at `80c8c87` passed all 16 hosted jobs, including both CmdStan releases on all three operating systems. Fresh Windows and Ubuntu checkouts also exercised standalone dependency consumers and generated the public core and Mir references. The preparation changes cover documentation, attribution and package metadata. The merged preparation revision still needs its own checks before tagging. [Hosted run](https://github.com/jmh530/cmdstand/actions/runs/47728730540) | [Release checklist](docs/release.md)

Under the Windows baseline protocol, the candidate measured 48.41 MiB/s for CSV, 93.7 microseconds for column traversal, and 42.70 MiB/s for JSON. Median peak working sets were 13.41 and 9.78 MiB for CSV and JSON respectively. A separate interleaved Ubuntu comparison of the baseline and candidate measured 74.42 and 80.26 MiB/s for CSV, 27.99 and 28.54 MiB/s for JSON, and 108 microseconds for traversal in both revisions. Concurrent compilation and host load limit timing comparisons.

## Remaining release work

Verify the merged release revision, settle the naming question and obtain publication approval. The checklist gives the tag commands, GitHub release notes, registry submission steps and post-publication consumer checks. [Publishing CmdStanD v0.1.0](docs/release.md)

## Dependencies and open decisions

Method-specific CSV readers should reuse validated numerical primitives as each format is implemented. Generated quantities depends on retained input artifacts. Laplace depends on a usable optimum and compatible Jacobian convention. Each method keeps its own statistical result type.

Recheck the DUB package name immediately before registration. The registry had no entry for `cmdstand` on 2026-12-08. The maintainer should confirm the proposed name with the Stan Governing Body or select an alternative before publication. [Stan naming guidance](https://discourse.mc-stan.org/t/using-the-name-stan-for-packages-derived-from-stan-cmdstan-cmdstanpy/40964)

Evaluate selective/header-only reading, gradient and transformation utilities, additional compiler options and GDC testing after required workflows work. File-backed fits, native R-hat/ESS/MCSE, advanced OpenCL, embedded inference, plotting, toolchain installation and full CmdStanPy parity are outside v0.1.0.
