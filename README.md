# CmdStanD

CmdStanD lets a D program compile Stan models, run inference, and read results by parameter name. It runs CmdStan executables as separate processes and stores draws in native D arrays. The core uses Phobos. Reading saved draws works without a CmdStan installation.

## Set up CmdStan first

To compile and fit a model from D, you need a working CmdStan installation, GNU Make and a C++ compiler. CmdStanD tests CmdStan **2.39.0** and **2.40.0**.

1. **Install CmdStan or use a copy you already have.** The [official installation guide](https://mc-stan.org/docs/cmdstan-guide/installation.html) covers Linux, macOS and Windows. To use the D installer, [set up your tools and clone CmdStanD](docs/getting-started.md#set-up-your-tools), then [build CmdStan with the CmdStanD installer](docs/getting-started.md#install-cmdstan-from-a-checkout).
2. **Check that CmdStan works from your terminal.** Follow the [Bernoulli installation check](docs/getting-started.md#check-your-cmdstan-installation) to compile the example, sample from it and summarize `theta`. Use the same terminal for the D example so the compiler and libraries stay on its search path.
3. **Run your first model from D.** From a [CmdStanD checkout](docs/getting-started.md#set-up-your-tools), [point CmdStanD at your installation](docs/getting-started.md#use-an-existing-cmdstan-installation), then [fit the Bernoulli model with DUB](docs/getting-started.md#compile-and-run-the-bernoulli-model). The program prints the draw count and first value of `theta` for each chain.

## Using CmdStanD

- [Add CmdStanD to a DUB project](docs/getting-started.md#use-cmdstand-in-your-own-project). The package is `cmdstand` and the import is `cmdstan`.
- [User manual](docs/manual.md) covers compilation, sampling, optimization, generated quantities, ADVI, Pathfinder and Laplace approximation.
- [Work with posterior draws](docs/draws.md) to plot a scalar trace, compute a determinant at each draw, or use optional Mir slices. The trace and determinant example runs with a bundled CSV.
- [Fit and predict in separate sessions](docs/inference-workflow.md) shows how to retain chains and reuse them for predictions.
- [API reference](docs/manual.md#api-reference) gives the commands to generate the core and Mir documentation.

## Developing CmdStanD

CmdStanD tests LDC 1.43.0 on Linux, macOS and Windows, and DMD 2.114.0 on Linux and Windows. Run `dub test` from the checkout for the core tests. The [development checks](docs/design.md#development-checks) cover process supervision, optional Mir integration, live CmdStan runs and benchmarks. See the [roadmap](ROADMAP.md) and [release checklist](docs/release.md).

CmdStanD follows semantic versioning. During 0.x development, minor releases may change public APIs. Patch releases are intended for compatible fixes. [Changelog](CHANGELOG.md)

CmdStanD is an independent project. Codex generated the implementation under the direction of maintainer [John Michael Hall](https://github.com/jmh530). Contributors license their original contributions under [BSD-3-Clause](LICENSE) to the extent they hold copyright in them. Stan is a registered trademark of NumFOCUS. [Third-party notices](docs/third-party.md)
