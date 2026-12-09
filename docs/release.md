# Publishing CmdStanD v0.1.0

## Verify the candidate

- [ ] Record the full commit ID of the merged release candidate. Check the workflow for that commit on `main`. The 16 jobs cover standalone core and optional Mir consumers across the supported compiler matrix, and actual installation and inference against CmdStan 2.39.0 and 2.40.0 on Linux, macOS and Windows. Each integration job checks the decoded results against CmdStanPy. [Workflow](../.github/workflows/ci.yml)
- [ ] From a clean checkout of that commit, generate the core and Mir references. Open `docs/cmdstan.html` and `docs/cmdstan.mir.html` and check the links from the core index. Run the first Bernoulli example. From the repository root, run `pwsh -File tests/consumers/check.ps1 core`, then `dub test :mir` to populate the optional dependency cache, followed by `pwsh -File tests/consumers/check.ps1 mir`. [Generate the API reference](manual.md#api-reference) · [Run the Bernoulli example](getting-started.md#compile-and-run-the-bernoulli-model) · [Development checks](design.md#development-checks)
- [ ] Review the v0.1.0 changelog entry, package metadata and third-party notices. Confirm the maintainer's decision on use of the CmdStanD name. The Stan Governing Body gives `board@mc-stan.org` as the contact for a written naming confirmation. [Naming guidance](https://discourse.mc-stan.org/t/using-the-name-stan-for-packages-derived-from-stan-cmdstan-cmdstanpy/40964/9) · [Third-party notices](third-party.md)
- [ ] Recheck the registry entry for `cmdstand` and confirm the release tag is available. Record approval for publishing the tag, the GitHub release and the DUB package. [Registry lookup](https://code.dlang.org/api/packages/cmdstand/latest)

## Publish after approval

1. From a checkout of `jmh530/cmdstand`, fetch the current remote refs. In PowerShell, enter the full commit ID whose checks you verified. The guard ties the tag to that revision.

   ```powershell
   git fetch origin main --tags
   if ($LASTEXITCODE) { throw "Fetch failed" }
   $releaseCommit = Read-Host "Verified 40-character release commit"
   if ($releaseCommit -cne (git rev-parse origin/main)) { throw "Recheck the main revision" }
   git tag -a v0.1.0 $releaseCommit -m "CmdStanD v0.1.0"
   if ($LASTEXITCODE) { throw "Tag creation failed" }
   git push origin refs/tags/v0.1.0
   if ($LASTEXITCODE) { throw "Tag push failed" }
   git ls-remote origin 'refs/tags/v0.1.0^{}'
   ```

2. Check that the peeled remote tag reports the verified commit. Select the existing `v0.1.0` tag on GitHub, use **CmdStanD v0.1.0** as the title, and paste the v0.1.0 entry from the changelog as the description. Review the preview and publish. [Create the GitHub release](https://github.com/jmh530/cmdstand/releases/new?tag=v0.1.0) · [Release notes](../CHANGELOG.md#v010)

3. Sign in to DUB, open **My packages**, and register the GitHub repository `jmh530/cmdstand`. DUB discovers the version from the Git tag. The one root registration supplies `cmdstand`, `cmdstand:mir` and `cmdstand:install`. [DUB account](https://code.dlang.org/my_packages) · [Registry publishing guide](https://dub.pm/dub-guide/publishing/)

4. After indexing, confirm that the registry lists `0.1.0` and points to the intended repository. In two fresh DUB applications, run `dub add cmdstand@0.1.0` and `dub add cmdstand:mir@0.1.0` respectively. In each application, copy the corresponding consumer program to `source/app.d` and run `dub run -- /absolute/path/to/cmdstand/tests/fixtures/matrix.csv`. Both programs exit successfully after checking numerical values. Also run `dub run cmdstand:install@0.1.0 -- --help` to check the published executable. [Core consumer](../tests/consumers/core.d) | [Mir consumer](../tests/consumers/mir.d) | [Matrix fixture](../tests/fixtures/matrix.csv)
