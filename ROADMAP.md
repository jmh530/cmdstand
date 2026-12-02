# Roadmap to v0.1.0

## Starting point

At `0ed7491` the public workflow covers existing CmdStan installations, model compilation, JSON data, MCMC sampling, reopening chains, and running the installed `stansummary` and `diagnose`. Compilation supports nested includes, threading, pedantic warnings, saved executables and opt-in cache reuse. Both CmdStan 2.39.0 and 2.40.0 are tested. The CI compiler matrix uses LDC 1.43.0 on Linux, macOS and Windows, and DMD 2.114.0 on Linux and Windows. Earlier compiler compatibility remains unverified.

The core owns a contiguous buffer per chain and phase with contiguous iterations for each scalar column. Dense multidimensional views and optional Mir output slices already exist. The checked-in non-square integration model exercises Stan column ordering. The Python reference test currently compares retained Bernoulli columns against CmdStanPy 1.3.2. [Design and upstream source record](docs/design.md)

### Performance reference

On Windows x86-64 with LDC 1.43.0 and DUB's release build, the existing benchmark parsed a 9,912,678-byte LF CSV with 100,000 retained rows and eight columns at 51.47 MiB/s (4.36 million values/s). Traversing the contiguous theta column took 85.1 microseconds. Peak process working set was 14.27 MiB. The input repeated the checked-in Bernoulli fixture's 16 sampling rows 6,250 times with an updated header and no warmup.

Serializing a native 100,000-by-3 matrix with the same benchmark produced 31.15 MiB/s and a 10.63 MiB peak working set. Values are medians of three measured runs after a warmup. Model compilation was also active on the host. Use these as observational baselines, and repeat under matched load before drawing performance conclusions.

## Delivered since the baseline

- PR #19 added upstream syntax checking and model metadata inspection.
- PR #20 added HMC tuning, fixed-parameter sampling, chain-specific progress and timeouts.
- PR #21 added phase-aware fit-level variable views, explicit chain combination, per-chain metadata and timing, and structured HMC diagnostics over retained draws.
- PR #22 added Newton, BFGS and L-BFGS optimization, opt-in iteration history, final estimates, Jacobian settings and reopening retained CSVs. The integration suite checks the Bernoulli mode and compares saved optimizer output with CmdStanPy.
- PR #23 added standalone generated quantities for retained and imported sampling chains and saved optimizer estimates. The prediction example uses the included Bernoulli fixture.
- PR #24 added mean-field and full-rank ADVI. Both algorithms return the transformed variational location and approximate draws separately. Retained draws can supply standalone generated quantities.
- Pathfinder supports single and multiple paths, optional importance resampling, and reopening primary and individual path CSVs.

## Remaining release work

Each item calls for independent review and tests against the relevant CmdStan versions before it is marked complete.

| Workstream | Deliverable and verification |
| --- | --- |
| Approximate inference | Implement standalone Laplace. Verify Laplace consumes the final mode when optimization saved iterations. Validate method-specific metadata, counts, options and output against actual CmdStan. |
| Installation tools | Add an opt-in installer for supported official release archives. Cover integrity, incomplete installations, concurrent installation, platform prerequisites and existing-installation discovery. Keep caching best effort. |
| Optional Mir | Stream numerical inputs by logical index, including transposed and strided slices. Test read-only output views across ranks and lifetimes and supply a runnable input/output example. Test the core dependency graph independently. |
| Reliability and usability | Audit cleanup, child management, parsing, numerical semantics and public Ddoc across methods. Add linear, logistic and hierarchical examples, a practical inference guide and a focused clean-checkout review. Compare performance with the baseline before changing storage or parsers. |
| Release | Test core and optional adapter as dependencies in clean DUB projects. Review naming, license and fixture provenance, minimum compiler versions, compatibility, changelog, release notes and publishing instructions. Gate tagging, GitHub release and DUB publication on maintainer authorization. |

## Dependencies and open decisions

Method-specific CSV readers should reuse validated numerical primitives as each format is implemented. Generated quantities depends on retained input artifacts. Laplace depends on a usable optimum and compatible Jacobian convention. Each method keeps its own statistical result type.

Recheck the DUB package name immediately before registration. The registry had no entry for `cmdstand` on 2026-11-29. The maintainer should confirm the proposed name with the Stan Governing Body or select an alternative before publication. [Stan naming guidance](https://discourse.mc-stan.org/t/using-the-name-stan-for-packages-derived-from-stan-cmdstan-cmdstanpy/40964)

Evaluate selective/header-only reading, gradient and transformation utilities, additional compiler options and GDC testing after required workflows work. File-backed fits, native R-hat/ESS/MCSE, advanced OpenCL, embedded inference, plotting, toolchain installation and full CmdStanPy parity are outside v0.1.0.
