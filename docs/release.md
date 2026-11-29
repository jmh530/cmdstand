# Releasing CmdStanD

## Local verification record

The validation checkout at `80aea4d` contains all required inference methods. Windows and Ubuntu each passed 17 core unittest modules and the subprocess suite. Tests used LDC 1.43.0 and DMD 2.114.0. The opt-in installer and Mir adapter have separate test targets. Separate, offline consumer projects on both systems exercised root and adapter dependencies.

On both platforms the complete LDC integration suite passed on CmdStan 2.39.0 and 2.40.0. For each of the four runs CmdStanPy 1.3.2 agreed on the 16 × 2 × 8 sampling array, optimizer history, ADVI location and traces, Pathfinder and Laplace columns, and fitted probabilities used for predictions. Deterministic checks also cover matrix coordinates, diagnostics and artifact lifetimes.

Independent reviews covered draw ownership and strides, native diagnostics, optimizer termination, the ADVI location row, staged prediction inputs, approximation metadata, installer integrity, subprocess lifetime, compilation reuse, and public Ddoc. Corrections included preserving POSIX symlink traversal for output paths, selecting the final optimizer row for Laplace, and obtaining valid per-file prediction output on CmdStan 2.39.0. Regression tests exercise these behaviors.

The automated matrix includes macOS with LDC. Local validation took place on Windows and Ubuntu. The release decision requires the hosted result on the proposed revision.

## Verify a candidate

- Record the exact Git revision, compiler versions, CmdStan versions and platform results. Check the core, Mir and integration jobs on the revision proposed for release. Integration covers CmdStan 2.39.0 and 2.40.0 and compares against CmdStanPy 1.3.2.
- Build and run separate DUB consumer projects against a clean checkout. Resolve the standalone consumer offline and confirm its only library dependency is `cmdstand`. In the optional consumer select `cmdstand:mir` and exercise the adapter.
- Generate Ddoc with `dub build --build=docs`. Check that the public module pages contain declarations and examples. Check the first-run commands from the README and record the examples exercised.
- Set the release date in the changelog before selecting the final candidate SHA. Review the changelog, supported configurations, known limitations, fixture attribution and BSD-3-Clause license. CmdStan installations and Mir packages retain their own licenses.
- Obtain the maintainer's decision on the project name and the Stan naming guidance. Recheck the DUB registry for `cmdstand` immediately before registration. A free listing at an earlier date does not reserve a name.

## Tag and publish after approval

Start from a clean checkout of the reviewed, merged default branch. The following commands assume its name is `main`. Compare the displayed SHA with the exact revision that passed CI before tagging.

```sh
git switch main
git pull --ff-only origin main
git status --short --branch
git rev-parse HEAD
git tag -a v0.1.0 -m "CmdStanD v0.1.0" HEAD
git push origin refs/tags/v0.1.0
```

After approval to create the GitHub release, select the existing `v0.1.0` tag, use `CmdStanD v0.1.0` as the title, and use the reviewed 0.1.0 changelog entry as the description. [GitHub release page](https://github.com/jmh530/cmdstand/releases/new)

After approval to publish to DUB, sign in to the DUB registry, register the Git repository `https://github.com/jmh530/cmdstand`, and verify it indexes version `0.1.0` from the tag. In fresh DUB projects verify that `dub add cmdstand@0.1.0` and `dub add cmdstand:mir@0.1.0` resolve their respective consumer graphs. [Official DUB publishing instructions](https://dub.pm/getting-started/first-steps/#publishing-packages)
