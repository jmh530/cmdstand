# Roadmap to v0.1.0

## Starting point

At `0ed7491` the public workflow covers existing CmdStan installations, model compilation, JSON data, MCMC sampling, reopening chains, and running the installed `stansummary` and `diagnose`. Compilation supports nested includes, threading, pedantic warnings, saved executables and opt-in cache reuse. Both CmdStan 2.39.0 and 2.40.0 are tested. The CI compiler matrix uses LDC 1.43.0 on Linux, macOS and Windows, and DMD 2.114.0 on Linux and Windows. Earlier compiler compatibility remains unverified.

The core owns a contiguous buffer per chain and phase with contiguous iterations for each scalar column. Dense multidimensional views and optional Mir output slices already exist. The checked-in non-square integration model exercises Stan column ordering. The Python reference test currently compares retained Bernoulli columns against CmdStanPy 1.3.2. [Design and upstream source record](docs/design.md)

### Performance reference

On Windows x86-64 with LDC 1.43.0 and DUB's release build, the existing benchmark parsed a 9,912,678-byte LF CSV with 100,000 retained rows and eight columns at 51.47 MiB/s (4.36 million values/s). Traversing the contiguous theta column took 85.1 microseconds. Peak process working set was 14.27 MiB. The input repeated the checked-in Bernoulli fixture's 16 sampling rows 6,250 times with an updated header and no warmup.

Serializing a native 100,000-by-3 matrix with the same benchmark produced 31.15 MiB/s and a 10.63 MiB peak working set. Values are medians of three measured runs after a warmup. Model compilation was also active on the host. Use these as observational baselines, and repeat under matched load before drawing performance conclusions.

## Candidate status

The local integration branch is `codex/release-candidate`. Keep the focused workstream commits independently reviewable. As of 2026-11-29 the candidate includes sampler controls and progress, fit-level variables and diagnostics, optimization, ADVI, Pathfinder, standalone Laplace, model information, the opt-in installer, and optional Mir input. The hierarchical logistic, Mir linear regression, and four-method Bernoulli examples have run against actual CmdStan. The baseline performance figures above predate these changes.

Standalone generated quantities, the filesystem path correction, direct per-chain Mir selection and subprocess interruption tests were integrated by `80aea4d`. Separate core and Mir consumer projects built and ran from a clean checkout of `7b2d641` on Windows and Ubuntu with LDC 1.43.0. The core consumer resolved only CmdStanD. The Mir consumer selected mir-algorithm 3.22.5 and its dependencies. Release validation still requires final cross-platform CI on the reviewed revision and the maintainer's naming decision.

In nine alternating matched Windows benchmark pairs using identical release-mode drivers, the baseline and candidate (`641327d`) parsed the 100,000-row fixture at median rates of 53.47 and 51.31 MiB/s, respectively, with overlapping ranges. The median within-pair difference was −1.78%. Peak memory was 14.28 and 14.27 MiB and trace traversal took 89.0 and 89.2 microseconds. Native JSON serialization medians were 42.93 and 43.59 MiB/s. These observations support retaining the current storage layout.

## Release workstreams and verification criteria

Each item calls for independent review and tests against the relevant CmdStan versions before it is marked complete.

| Workstream | Deliverable and verification |
| --- | --- |
| Sampler controls and progress | Extend existing chains, thinning, warmup, initialization, thread and cancellation options with explicit IDs, init radius, NUTS/static/fixed-parameter algorithms, adaptation, metrics and output controls. Test fixed-parameter warmup behavior, invalid combinations, timeout and chain-specific progress with file-backed logging. |
| Fit access | Preserve per-chain storage. Expose variable discovery, phase-aware per-chain views from a fit, explicit chain combination, sampler metadata and timing. Compare asymmetric arrays of matrices with an independent reader. Test complex labels, absent/zero-column variables, empty phases and inconsistent imports. |
| Diagnostics | Keep the structured upstream summary table and text diagnostic report. Add native per-chain and overall HMC diagnostics for divergences, depth, acceptance, step size, leapfrogs and energy. Test E-BFMI per chain on retained draws, constant energy and inapplicable methods. |
| Optimization | Start shared method infrastructure with file-oriented optimization. Support Newton, BFGS and L-BFGS, final estimates, optional iteration history and Jacobian settings. Compare the optimized mode on a model with a known optimum. |
| Generated quantities | Accept compatible fit CSVs in explicit order, from a retained run or a previous session. Explain how to retain inputs. Test predictions from external files and give a useful error for a transient fit with unavailable CSVs. |
| Approximate inference | Implement ADVI (mean-field/full-rank), single- and multi-path Pathfinder, then standalone Laplace. Distinguish the ADVI estimate from draws and Pathfinder paths from chains. Verify Laplace consumes the final mode when optimization saved iterations. Validate method-specific metadata, counts, options and output against actual CmdStan. |
| Model and installation tools | Expose upstream syntax checking and model information. Add an opt-in installer for supported official release archives. Cover integrity, incomplete installations, concurrent installation, platform prerequisites and existing-installation discovery. Keep caching best effort. |
| Optional Mir | Stream numerical inputs by logical index, including transposed and strided slices. Test read-only output views across ranks and lifetimes and supply a runnable input/output example. Test the core dependency graph independently. |
| Reliability and usability | Audit cleanup, child management, parsing, numerical semantics and public Ddoc across methods. Add linear, logistic and hierarchical examples, a practical inference guide and a focused clean-checkout review. Compare performance with the baseline before changing storage or parsers. |
| Release | Test core and optional adapter as dependencies in clean DUB projects. Review naming, license and fixture provenance, minimum compiler versions, compatibility, changelog, release notes and publishing instructions. Gate tagging, GitHub release and DUB publication on maintainer authorization. |

## Dependencies and open decisions

Sampler and fit improvements can proceed independently. Method-specific CSV readers should reuse validated numerical primitives as each format is implemented. Generated quantities depends on retained input artifacts; Laplace depends on a usable optimum and compatible Jacobian convention. Sharing a process runner does not require sharing statistical result types.

Recheck the DUB package name immediately before registration. The registry had no entry for `cmdstand` on 2026-11-29. The maintainer should confirm the proposed name with the Stan Governing Body or select an alternative before publication. [Stan naming guidance](https://discourse.mc-stan.org/t/using-the-name-stan-for-packages-derived-from-stan-cmdstan-cmdstanpy/40964)

Evaluate selective/header-only reading, gradient and transformation utilities, additional compiler options and GDC testing after required workflows work. File-backed fits, native R-hat/ESS/MCSE, advanced OpenCL, embedded inference, plotting, toolchain installation and full CmdStanPy parity are outside v0.1.0.

The CSV reader currently validates whole rows and uses contiguous columns for later variable selection. Selective loading would require recording the original schema separately from retained columns and defining how partial fits interact with diagnostics. Keep whole-fit loading for 0.1.0. An application can retain the original CSVs to reopen them later.

CI caches verified release archives and compiles each CmdStan installation at its final path. Sharing a compiled installation between different hosted images or C++ toolchains would require stronger identity checks. Each integration run reuses its compiled model for multiple inference methods. The broader compiler matrix exercises core and Mir independently without rebuilding CmdStan for each D compiler.
