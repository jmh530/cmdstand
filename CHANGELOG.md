# Changelog

## 0.1.0 (unreleased)

CmdStanD provides a native D workflow from model compilation through posterior analysis using an existing CmdStan installation. The standalone core uses Phobos. Python is used only in development comparisons.

- Compile Stan source with includes, inspect model metadata, retain a compiled executable or opt into verified compilation-cache reuse.
- Sample parallel chains with typed HMC settings, initialization, fixed-parameter sampling, progress callbacks, cancellation and timeouts.
- Inspect saved warmup and sampling draws separately. Access scalar traces and arbitrary-rank dense variables across chains, or explicitly copy a trace into chain order.
- Summarize per-chain HMC divergences, tree depth, acceptance, step sizes, leapfrog counts and energies. Use the installed CmdStan tools for posterior summaries and convergence checks.
- Find modes with Newton, BFGS or L-BFGS. Fit mean-field or full-rank ADVI and single- or multi-path Pathfinder approximations with method-specific results.
- Stream native data into Stan JSON. Select the optional Mir subpackage to stream strided ndslices and access posterior draws through read-only ndslice views.

The compatibility target is CmdStan 2.39.0 and 2.40.0. Complex and tuple outputs are available by exact CSV column label. Zero-length dimensions cannot be inferred from a CSV header. The first release uses in-memory numerical storage and delegates rank-based convergence diagnostics to CmdStan.
