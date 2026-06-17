# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com); this
project uses date-based releases.

## 2026-06-16

### Added

- `--groups-only` mode: render only the nested-group structure, dropping
  users, service principals, and devices. Keeps the tool usable on groups that
  contain thousands of users — non-group members are filtered inside a single
  `jq` pass, so they never spawn per-member work.
- `--counts` (only valid with `--groups-only`): show a per-group count of
  direct non-group members, rendered as `(group, N members)` in text output and
  totalled in the summary line.

### Changed

- The stderr summary line is now mode-aware in groups-only mode (it omits the
  user/other breakdown and reports the group/count totals instead).
- Default-mode output (groups + users) is unchanged.

## 2026-06-10

### Added

- Initial release: recursive Microsoft Entra (Azure AD) group hierarchy tree.
  Walks a group and its nested groups and users, rendering canonical nested
  JSON and/or an indented text tree.
- Output formats: `--format text|json|both`, plus `--out <file>` to also write
  the result to a file.
- Expand-once-then-mark handling for shared sub-groups and membership cycles
  (later occurrences render as `[already shown above]`; cycles terminate).
- Visible error nodes: a per-subgroup lookup failure degrades that branch to an
  `[error: ...]` node instead of aborting the whole run.
- One-line summary on stderr (groups / users / other counts, max depth,
  repeated references).
