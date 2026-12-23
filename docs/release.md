# Publishing CmdStanD

## Prepare the changelog first

- [ ] Compare the last published tag with the proposed release. Check that [CHANGELOG.md](../CHANGELOG.md) covers the changes, including any migration steps.
- [ ] Move the entries for this release from `## Unreleased` to a heading matching the intended tag, such as `## v0.3.0`. Leave later work under `## Unreleased`.
- [ ] Obtain approval for the preparation commit and its push separately. Once the change reaches `master`, fetch from origin and verify the versioned entry at the exact remote commit before handing off release notes or tagging. If the section is missing or contains no release entries, stop and correct the changelog first.

## Verify the candidate

- [ ] Record the full commit ID of the merged release candidate on `master`. Verify that all 12 [routine CI jobs](../.github/workflows/ci.yml) passed on that commit across Linux and Windows.
- [ ] Run [CmdStanD macOS](https://github.com/jmh530/cmdstand/actions/workflows/macos.yml) manually on `master`. Verify that all four jobs passed on the same commit. These cover core and Mir with LDC, plus CmdStan 2.39.0 and 2.40.0 integration with CmdStanPy comparisons and the macOS build-cache probe.
- [ ] Include both run links and the verified commit ID in the release handoff. Queued, cancelled or skipped jobs do not count as passes. If `master` advances, verify both workflows on the new candidate before tagging.
- [ ] From a clean checkout of that commit, generate the core and Mir references. Open `docs/cmdstan.html` and `docs/cmdstan.mir.html` and check the links from the core index. Run the first Bernoulli example. From the repository root, run `pwsh -File tests/consumers/check.ps1 core`, then `dub test :mir` to populate the optional dependency cache, followed by `pwsh -File tests/consumers/check.ps1 mir`. [Generate the API reference](manual.md#api-reference) · [Run the Bernoulli example](getting-started.md#compile-and-run-the-bernoulli-model) · [Development checks](design.md#development-checks)
- [ ] Review the versioned changelog entry, package metadata and third-party notices. Confirm the maintainer's decision on use of the CmdStanD name. The Stan Governing Body gives `board@mc-stan.org` as the contact for a written naming confirmation. [Naming guidance](https://discourse.mc-stan.org/t/using-the-name-stan-for-packages-derived-from-stan-cmdstan-cmdstanpy/40964/9) · [Third-party notices](third-party.md)
- [ ] Recheck the registry entry for `cmdstand` and confirm the release tag is available. Record approval for publishing the tag, the GitHub release and the DUB package. [Registry lookup](https://code.dlang.org/api/packages/cmdstand/latest)

## Publish after approval

1. Run the entire block together so a failed check stops the sequence. Enter the approved stable tag and the full commit ID whose checks passed. Run the verification steps again if `origin/master` has changed.

   ```powershell
   & {
       $tag = Read-Host "Approved tag (vMAJOR.MINOR.PATCH)"
       if ($tag -cnotmatch '^v[0-9]+\.[0-9]+\.[0-9]+$') { throw "Invalid release tag" }
       $releaseCommit = Read-Host "Verified 40-character release commit"
       git fetch origin master --tags
       if ($LASTEXITCODE) { throw "Fetch failed" }
       $remoteCommit = git rev-parse origin/master
       if ($LASTEXITCODE -or $releaseCommit -cne $remoteCommit) { throw "Recheck the origin/master revision" }

       $changelog = git show "${releaseCommit}:CHANGELOG.md"
       if ($LASTEXITCODE) { throw "Cannot read CHANGELOG.md" }
       $inRelease = $false
       $hasEntry = $false
       foreach ($line in $changelog) {
           if ($line -match '^##\s') { $inRelease = $line -ceq "## $tag" }
           if ($inRelease -and $line -match '^-\s+\S') {
               $hasEntry = $true
               break
           }
       }
       if (!$hasEntry) { throw "Missing changelog entry for $tag" }

       git tag -a $tag $releaseCommit -m "CmdStanD $tag"
       if ($LASTEXITCODE) { throw "Tag creation failed" }
       git push origin "refs/tags/$tag"
       if ($LASTEXITCODE) { throw "Tag push failed" }
       $peeled = git ls-remote --exit-code origin "refs/tags/$tag^{}"
       if ($LASTEXITCODE -or ($peeled -split '\s+')[0] -cne $releaseCommit) { throw "Check the remote tag" }
   }
   ```

2. Select the verified existing tag on [GitHub](https://github.com/jmh530/cmdstand/releases/new). Use `CmdStanD vMAJOR.MINOR.PATCH` with the actual version as the title. Base the description on the versioned changelog entry and link to files at that tag. Review the preview and publish with approval.

3. DUB discovers the version from the Git tag. The existing registration covers `cmdstand`, `cmdstand:mir` and `cmdstand:install`. [Registry lookup](https://code.dlang.org/api/packages/cmdstand/latest)

4. Substitute the published version without the leading `v` for `MAJOR.MINOR.PATCH`. After indexing, confirm that the registry lists `MAJOR.MINOR.PATCH` and points to the intended repository. In two fresh DUB applications, run `dub add cmdstand@MAJOR.MINOR.PATCH` and `dub add cmdstand:mir@MAJOR.MINOR.PATCH` respectively. In each application, copy the corresponding consumer program to `source/app.d` and run `dub run -- /absolute/path/to/cmdstand/tests/fixtures/matrix.csv`. Both programs exit successfully after checking numerical values. Also run `dub run cmdstand:install@MAJOR.MINOR.PATCH -- --help` to check the published executable. [Core consumer](../tests/consumers/core.d) | [Mir consumer](../tests/consumers/mir.d) | [Matrix fixture](../tests/fixtures/matrix.csv)
