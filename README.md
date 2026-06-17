# Azure AD Group Hierarchy Tree (`group-tree.sh`)

An on-demand bash script that recursively walks a Microsoft Entra (Azure AD) group via the
Azure CLI and renders a **nesting-preserving hierarchy tree** of nested groups and users.
Output is canonical nested JSON (the source of truth) and/or an indented text tree rendered
from that JSON.

See [CHANGELOG.md](CHANGELOG.md) for the release history.

## Requirements

- [`az`](https://learn.microsoft.com/cli/azure/) (Azure CLI) and [`jq`](https://jqlang.github.io/jq/).
- An authenticated session: run `az login` first. The script uses your own session and never
  logs in or stores credentials itself.
- Reading group membership requires your account to have directory-read permission in the tenant.

## What this is

- **Files:** `group-tree.sh` (tool), `test/test-group-tree.sh` (offline test suite).
- **Auth model:** uses the running user's own `az login` session; the script never logs in itself.
- **Testing:** run `./test/test-group-tree.sh` — the suite runs fully offline using a fake `az` on
  PATH, so it needs neither network nor login.

## Usage

```
./group-tree.sh -g <group> [--format text|json|both] [--out <file>] [--groups-only] [--counts]
```

| Flag            | Meaning                                                                | Default |
| --------------- | ---------------------------------------------------------------------- | ------- |
| `-g, --group`   | Starting group: display name **or** object ID (required)               | —       |
| `--format`      | `text`, `json`, or `both`                                              | `text`  |
| `--out <file>`  | Also write the chosen output to a file (still prints to stdout)        | none    |
| `--groups-only` | Show only nested groups; drop users/servicePrincipals/devices          | off     |
| `--counts`      | With `--groups-only`, show per-group count of direct non-group members | off     |
| `-h, --help`    | Usage                                                                  | —       |

`--counts` without `--groups-only` is a usage error.

Examples:

```
./group-tree.sh -g "Engineering"                          # text tree (groups + users)
./group-tree.sh -g <object-id> --format json --out eng.json
./group-tree.sh -g "Engineering" --format both            # JSON, then ---, then tree
./group-tree.sh -g "Engineering" --groups-only            # only nested groups
./group-tree.sh -g "Engineering" --groups-only --counts   # groups + per-group member counts
```

The one-line summary (`Resolved N groups, M users, K other; D max depth; R repeated refs.`)
is printed to **stderr**, so it never pollutes redirected JSON/text on stdout.

## Design decisions

- **Two-pass architecture (Approach A).** Pass 1 (`build_subtree`) recurses the group and
  assembles canonical nested JSON; Pass 2 (`render_text`) walks that finished JSON to draw
  the tree. Presentation is fully separated from fetching.
- **File-based visited set.** Bash `$(...)` recursion runs in subshells, so an in-memory
  `declare -A` array would lose its marks. The visited set is a temp file (one object ID per
  line); `mark_visited` runs **before** fetching members, which guarantees cycles terminate.
- **Expand-once-then-mark.** A group is fully expanded the first time it is seen; later
  occurrences (shared sub-group under two parents, or a membership cycle) render as a leaf
  marked `[already shown above]` and are not re-expanded.
- **Member classification by `@odata.type`.** Groups recurse; users are leaves; any other
  type (servicePrincipal, device, …) is a labeled leaf, not recursed.
- **Sort order: groups → other → users**, alphabetical by displayName within each rank.
- **Graceful degradation.** A per-subgroup `az` failure (e.g. permission denied) produces an
  `error` node and the rest of the tree still completes (exit 0). In text mode that branch
  renders as `Name (group) [error: member list failed]` so it is distinguishable from an
  empty group.
- **Groups-only mode (`--groups-only`).** Filtering of non-group members happens inside the
  single `jq -c` sort/stream pass in `build_subtree`, **before** the per-member bash loop, so a
  group with thousands of users never spawns thousands of node-building `jq` processes — this is
  the performance lever for user-heavy groups. All groups are kept (visited or not), so the
  expand-once/repeated-group logic is unaffected.
- **Per-group counts (`--counts`, requires `--groups-only`).** Each expanded group node gains a
  `memberCount` = count of its **direct** members whose type is not group (users +
  servicePrincipals + devices), computed in the same jq pass from the full member list (no extra
  API calls). Text shows `(group, N members)`; the summary totals them. `memberCount` is
  **deliberately absent on repeated-group leaves and error nodes** — those are created without
  fetching members, so a count would require an extra API call and is undefined mid-cycle. The
  full count always appears on the group's first, fully-expanded occurrence.

## Known limitations / future follow-ups

- **Deep linear nesting (~126+ levels)** can silently truncate due to the recursive
  `$(...)` + `jq -s` re-slurp (O(depth²)). Unreachable for real Entra groups (which nest <15),
  so intentionally not guarded (YAGNI). If ever needed, add a depth counter that emits a
  `truncated:true` node instead of recursing.
- **No explicit pagination handling** — relies on `az ad group member list` paging internally
  (correct for current `az`). If a future `az` caps results, large groups could undercount.
- **`@odata.type` dependency** — member classification relies on the `@odata.type` discriminator
  returned by `az ad group member list`. If a future `az`/tenant omits it, the fallback is to
  fetch members via `az rest` against Microsoft Graph with an explicit `$select`. Not needed for
  current `az`.
