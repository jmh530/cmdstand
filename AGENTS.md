# CmdStanD development

- Keep CSV reading, JSON writing, and execution of an existing model independently usable. Build convenience APIs on these operations.
- Use DUB. Run `dub test` and `dub run --root=tests/process` for core changes. Run the actual CmdStan integration for argument, build, sampling, or file-format changes.
- Consult the shared Codex D compiler inventory when present. Verify and pass the explicit selected compiler path. Compare the same compiler release across platforms.
- Group D overloads and their Ddoc examples and unittests together. Document public inputs, outputs, relevant defaults, ownership, and failure modes.
- Preserve exact upstream fixtures or document hand-authored values. Use non-square deterministic examples for shape and layout changes.
- Keep the core Phobos-only, including transitive dependencies. Compilation, inference, serialization, result access, summaries and diagnostics must work with the core alone. Keep Mir imports and dependencies in explicitly selected DUB subpackages. Changes to Mir repositories are independent of this release.
- Track reviewed design and milestone decisions in docs/design.md and ROADMAP.md.
- Routine CI covers Linux and Windows. Run the manual CmdStanD macOS workflow for macOS-specific changes or investigations. Before tagging, verify that both workflows passed on the exact release commit.
- Before handing off release notes or tagging, move the release entries in CHANGELOG.md under the target version and verify the exact release commit on `origin/master`. Follow docs/release.md and obtain separate authorization for commits, pushes, tags and publication.
