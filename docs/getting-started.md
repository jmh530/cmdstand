# Getting started with CmdStanD

Fit a Bernoulli model to two successes in ten trials and read 1,000 draws of the success probability from each of two chains.

## Set up your tools

Install DUB and a D compiler. CmdStanD tests LDC 1.43.0 on Linux, macOS and Windows, and DMD 2.114.0 on Linux and Windows. Earlier compiler releases are unverified. Clone the CmdStanD repository. Run the DUB commands in this guide from the checkout root.

```sh
git clone https://github.com/jmh530/cmdstand.git
cd cmdstand
```

Compiling a Stan model requires GNU Make and a C++17 toolchain. Use GCC and GNU Make on Linux, or the Xcode Command Line Tools on macOS. On Windows, install the MSYS2 UCRT64 GCC and `mingw32-make` packages, and put the UCRT64 `bin` and MSYS2 `usr/bin` directories on your terminal's `PATH`. CmdStanD tests CmdStan 2.39.0 and 2.40.0. [Upstream toolchain, manual and conda installation instructions](https://mc-stan.org/docs/cmdstan-guide/installation.html)

## Check your CmdStan installation

From the CmdStan installation directory, follow [Stan's Bernoulli check for your platform](https://mc-stan.org/docs/cmdstan-guide/installation.html#checking-the-stan-compiler). On Windows, add the CmdStan installation's `stan/lib/stan_math/lib/tbb` directory to your terminal's `PATH` so the model can load `tbb.dll`. With the MSYS2 UCRT64 toolchain above, use this command for the compilation step, then run the sampling and summary commands in the upstream guide.

```powershell
mingw32-make examples/bernoulli/bernoulli.exe
```

A successful run produces `output.csv`, and `stansummary` prints a row for `theta`. If compilation or sampling fails here, start with [CmdStan's troubleshooting guide](https://mc-stan.org/docs/cmdstan-guide/installation.html#troubleshooting-the-installation).

## Use an existing CmdStan installation

In the same terminal, return to the CmdStanD checkout and set `CMDSTAN` to the root of the built CmdStan installation. For example, on Linux or macOS:

```sh
export CMDSTAN="$HOME/.cmdstan/cmdstan-2.40.0"
```

In Windows PowerShell, substitute your installation path:

```powershell
$env:CMDSTAN = 'C:\stan\cmdstan-2.40.0'
```

`CmdStan.discover()` uses this setting. With `CMDSTAN` unset it selects the newest valid versioned installation under `~/.cmdstan`. To select an installation directly in D, use `CmdStan.at(path)`. With an existing installation you can go straight to the [Bernoulli example](#compile-and-run-the-bernoulli-model).

## Install CmdStan from a checkout

The optional `cmdstand:install` executable downloads, verifies and builds an official release. It uses `tar` for extraction and `curl` for downloading.

```sh
dub run :install -- --release=2.40.0 --jobs=2
```

The installer checks the archive against its pinned SHA-256 digest and builds in `~/.cmdstan/cmdstan-2.40.0` by default. On Linux it selects the x86-64 or AArch64 archive. To change the installation parent, pass `--dir=PATH` and set `CMDSTAN` to the versioned directory printed on success. Use a Make-compatible path without spaces, such as `C:\stan` on Windows. If your temporary directory contains spaces, set `CompileOptions.stagingRoot` to a Make-compatible path when compiling a model.

For offline installation, pass a previously downloaded official release tarball with `--archive=PATH`. An invalid explicitly supplied archive stops the installation. With `--cache`, the installer reuses verified downloads in `DIR/cmdstan-archives` and fetches a fresh copy if the cache entry is corrupt. Installation requires a new destination. If building or extracting fails, inspect the marked incomplete directory, resolve the error, and remove that incomplete directory before retrying.

After installation, [check CmdStan](#check-your-cmdstan-installation) and [configure discovery](#use-an-existing-cmdstan-installation) before running the D example.

## Compile and run the Bernoulli model

With a D compiler and DUB installed, run this command from the CmdStanD checkout root.

```sh
dub run --root=examples/bernoulli -- examples/bernoulli/bernoulli.stan
```

The [example program](../examples/bernoulli/app.d) compiles the [Stan model](../examples/bernoulli/bernoulli.stan) and passes it a D struct. Its `N` and `y` fields match the declarations in the model's data block.

```d
struct Survey { int N; int[] y; }
auto model = CmdStan.discover().compile("examples/bernoulli/bernoulli.stan");
scope (exit) model.close();

SampleOptions options;
options.chains = options.parallelChains = 2;
options.seed = 12345;
auto fit = model.sample(Survey(10, [0, 1, 0, 0, 0, 0, 0, 0, 0, 1]), options);
auto theta = fit.chain(0).column("theta");
```

The program prints two lines beginning `Chain 1: 1000 draws, first theta =` and `Chain 2: 1000 draws, first theta =`. Each ends with a probability between zero and one. Each chain discards 1,000 warmup iterations before its 1,000 retained draws. `fit.chain(0)` selects the first chain by position. Its `theta` column is a read-only view of the retained values.

Call `sample` again on the same model to reuse the executable. The fit owns its numerical draws after the model closes. To keep the CSVs for another session, set `options.outputDir` before sampling. [Model and inference manual](manual.md) · [Working with draws](draws.md)

## Use CmdStanD in your own project

The DUB package is `cmdstand`. Import `cmdstan` in your D code. To use a local checkout, add `"cmdstand": {"path": "../cmdstand"}` under `dependencies` in your application's `dub.json`, adjusting the path to the checkout.

Once v0.1.0 is published in the DUB registry, run `dub add cmdstand@0.1.0` from your project. For Mir input and output slices, use `dub add cmdstand:mir@0.1.0`. The [inference walkthrough](inference-workflow.md) includes a complete standalone DUB application that fits a model, checks its chains and predicts from the saved files in a second process.
