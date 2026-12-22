<!--
SPDX-FileCopyrightText: 2026 Damián Búho <damian.buho@proton.me>
SPDX-License-Identifier: MIT
-->

<!-- textlint-disable terminology,common-misspellings -->

# Rules reference

Every file goes through the same pipeline: universal checks, format-specific checks for its [file type](formats.md), filesystem dead-rule checks, then a deterministic sort of the findings. Suppressions (below) are applied last.

## Diagnostic codes

| Code | Default severity | Meaning | Autofix |
| --- | --- | --- | --- |
| IG-001 | warn | Trailing whitespace | ✓ |
| IG-002 | — | Retired: `#` mid-pattern is literal in every format | — |
| IG-003 | error | Double negation | ✓ (`.npmignore`) |
| IG-004 | error | Empty pattern | — |
| IG-005 | error (warn in `.gitignore`, where git collapses a run of stars) | Consecutive asterisks | — |
| IG-006 | error | Malformed brackets | — |
| IG-007 | warn | Space in pattern | — |
| IG-008 | warn | Duplicate rule | ✓ |
| IG-009 | warn (error in `.dockerignore`, unless the `**` ends the rule) | Invalid doublestar: a `**` that is not a whole path segment | — |
| IG-010 | info | Rooted shallow pattern, reported only when an unignored entry of that name sits below the root | — |
| IG-011 | — | Retired: a leading `/` anchors a negation as it anchors any pattern | — |
| IG-012 | warn | Redundant pair | — |
| IG-013 | error | Negation unsupported | — |
| IG-014 | error | Path traversal | — |
| IG-015 | info | Slash has no effect | ✓ |
| IG-016 | error | Doublestar unsupported: Helm rejects any `.helmignore` rule containing `**` | — |
| IG-017 | — | Retired: `.eslintignore` matches unrooted patterns at any depth | — |
| IG-018 | info | Redundant built-in exclude | ✓ |
| IG-019 | warn | Built-in include protected | — |
| IG-020 | info | Path not found, reported only with a clue: a close spelling or a deletion in git history | — |
| IG-021 | info | Dead glob rule, reported only with a clue: matching files deleted in git history, or a match at another depth | — |
| IG-022 | warn | Double slash | ✓ |
| IG-023 | info | Unsorted rule | ✓ |
| IG-024 | warn | Leading whitespace | ✓ |
| IG-025 | info | Case mismatch: a literal path that matches nothing exists in another case | — |
| IG-026 | info | Suppression directive: lists each directive and the codes it silences | — |
| IG-027 | info | Hint: a known clutter path exists but is not ignored | — |
| IG-028 | info | Shadowed rule: a rule under a directory another rule already ignores (gitignore-style formats) | ✓ |

Severities are `error`, `warn`, and `info`; every code is emitted in all output formats. Any default can be changed for the whole run with `--error`, `--warning`, or `--info` (see [USAGE.md](../../USAGE.md)).

## Autofix

`--fix` corrects the codes marked ✓ above: IG-001, IG-003, IG-008, IG-015, IG-018, IG-022, IG-023, IG-024 and IG-028. Same-line fixes compose in one pass, line endings (LF or CRLF) are preserved, and the file is written atomically via temp file plus rename, keeping its permissions. Sorting is skipped while any pattern is negated, since negation order decides the match. Double negation is rewritten only in `.npmignore`, where npm’s matcher cancels each `!!` pair; every other format negates once and reads `!!x` as re-including a file named `!x`, so the finding names that file instead. A shadowed rule is deleted outright: the covering directory rule already ignores everything below it. Symlinks are linted but never rewritten. Fixed findings are relabelled `fixed` and no longer affect the exit code. `--diff` (or its alias `--dry-run`) previews the same changes without writing: it lists each replacement as `line N: "old" → "new"`, each deletion as `line N: delete "old"`, and any reordering as `would reorder N lines`, then reports the unfixed findings with the usual exit code. It cannot be combined with `--fix`.

## Suppressions

A comment silences codes on the next pattern line:

```gitignore
# ignorelint: disable-next-line IG-020, IG-021
legacy-path/
```

Blank lines and other comments between the directive and the pattern are skipped; several codes may be listed separated by commas or spaces. Unknown codes match nothing, so a mistyped code fails safe and the finding is still reported. Suppressed findings never reach autofix or the exit code. To silence a rule for the whole run instead of one line, use `--disabled-rules` (see the [configuration guide](configuration.md)).

## Filesystem checks

Literal patterns are tested for existence, glob patterns for at least one match on disk. Negated patterns are skipped (they re-include rather than ignore), as are patterns containing `..` segments. A literal missing only by case warns with the on-disk spelling instead of plain absence. A path that is simply absent is not a finding, because a fresh clone lacks build output, caches and secrets by design: IG-020 and IG-021 speak only when something suggests the rule went stale. For a literal that is a sibling spelled within one edit (two for names over nine characters, none under five) that the file does not name itself, the finding suggests it; otherwise a path or glob that matched files deleted within the last 2000 commits is reported. Outside a git work tree, or in a shallow clone, only the spelling clue remains.

IG-010 follows the same rule. A rooted name such as `/build` is the usual way to ignore only the top level, so it is reported only when git lists an untracked, unignored entry of that name below the root (`packages/a/build`), and the finding names it. Outside a git work tree it stays silent. Paths resolve against the directory of the linted file, or the working directory for `--stdin` input.

<!-- textlint-enable -->
