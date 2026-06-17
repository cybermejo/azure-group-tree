#!/usr/bin/env bash
set -uo pipefail

# =============================================================================
# test-group-tree — offline tests for group-tree.sh (fake az on PATH, no login)
# =============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SUT="${SCRIPT_DIR}/../group-tree.sh"

PASS=0
FAIL=0

assert_eq() {            # assert_eq <desc> <expected> <actual>
  if [[ "$2" == "$3" ]]; then
    PASS=$((PASS+1)); echo "ok   - $1"
  else
    FAIL=$((FAIL+1)); echo "FAIL - $1"; echo "       expected: [$2]"; echo "       actual:   [$3]"
  fi
}

assert_contains() {      # assert_contains <desc> <haystack> <needle>
  if [[ "$2" == *"$3"* ]]; then
    PASS=$((PASS+1)); echo "ok   - $1"
  else
    FAIL=$((FAIL+1)); echo "FAIL - $1"; echo "       missing: [$3]"; echo "       in:      [$2]"
  fi
}

# --- fake az -----------------------------------------------------------------
# A fake `az` is placed first on PATH. It reads canned responses from files in
# $FAKE_AZ_DIR keyed by the group id passed to `member list`. Tests set
# FAKE_AZ_LOGGED_IN and write fixtures before invoking the SUT.
FAKE_BIN="$(mktemp -d)"
trap 'rm -rf "$FAKE_BIN" "$FAKE_AZ_DIR"' EXIT
export FAKE_AZ_DIR="$(mktemp -d)"

cat > "${FAKE_BIN}/az" <<'FAKE'
#!/usr/bin/env bash
# Minimal az stand-in. Supports: account show, ad group show, ad group member list.
if [[ "${1:-}" == "account" && "${2:-}" == "show" ]]; then
  [[ "${FAKE_AZ_LOGGED_IN:-1}" == "1" ]] && { echo '{"user":{"name":"tester"}}'; exit 0; }
  echo "ERROR: Please run 'az login' to setup account." >&2; exit 1
fi
if [[ "${1:-}" == "ad" && "${2:-}" == "group" && "${3:-}" == "show" ]]; then
  # -g <name-or-id> ; resolve from $FAKE_AZ_DIR/show-<name>.json
  g=""; shift 3
  while [[ $# -gt 0 ]]; do case "$1" in -g|--group) g="$2"; shift 2;; *) shift;; esac; done
  f="${FAKE_AZ_DIR}/show-${g}.json"
  [[ -f "$f" ]] && { cat "$f"; exit 0; }
  echo "ERROR: Group '${g}' not found" >&2; exit 1
fi
if [[ "${1:-}" == "ad" && "${2:-}" == "group" && "${3:-}" == "member" && "${4:-}" == "list" ]]; then
  g=""; shift 4
  while [[ $# -gt 0 ]]; do case "$1" in -g|--group) g="$2"; shift 2;; *) shift;; esac; done
  # A `fail-<id>` marker simulates a member-list failure (e.g. permission denied).
  [[ -f "${FAKE_AZ_DIR}/fail-${g}" ]] && { echo "ERROR: Authorization_RequestDenied" >&2; exit 1; }
  f="${FAKE_AZ_DIR}/members-${g}.json"
  [[ -f "$f" ]] && { cat "$f"; exit 0; }
  echo "[]"; exit 0
fi
echo "fake az: unhandled args: $*" >&2; exit 99
FAKE
chmod +x "${FAKE_BIN}/az"
export PATH="${FAKE_BIN}:${PATH}"

# --- Test: not logged in -----------------------------------------------------
test_not_logged_in() {
  # NOTE: `FAKE_AZ_LOGGED_IN=0 out="$(...)"` is a prefix on a shell *assignment*,
  # not on an external command, so bash does NOT export the var into the command-
  # substitution subshell -- the fake `az` (a grandchild) would never see it and
  # would default to logged-in. Export it explicitly so the not-logged-in path is
  # actually exercised, then unset to avoid leaking into later tests.
  export FAKE_AZ_LOGGED_IN=0
  out="$("$SUT" -g "Anything" 2>&1)"; rc=$?
  unset FAKE_AZ_LOGGED_IN
  assert_contains "not-logged-in: message" "$out" "Not logged in"
  assert_eq "not-logged-in: nonzero exit" "1" "$rc"
}

test_not_logged_in

# --- Test: group not found ---------------------------------------------------
test_group_not_found() {
  out="$(FAKE_AZ_LOGGED_IN=1 "$SUT" -g "Nope" 2>&1)"; rc=$?
  assert_contains "not-found: message" "$out" "not found or not unique"
  assert_eq "not-found: nonzero exit" "1" "$rc"
}

test_group_not_found

# --- Test: visited-set helpers persist across subshells ----------------------
test_visited_set() {
  # Source the SUT without running main.
  GROUP_TREE_SOURCED=1 source "$SUT"
  # The SUT enables `set -euo pipefail`; sourcing leaks `-e` into this test
  # process. Restore the harness's intended no-`-e` state so tests added after
  # this one (all inserted above the summary) aren't aborted by a stray nonzero.
  set +e
  WORKDIR="$(mktemp -d)"; VISITED_FILE="${WORKDIR}/visited"; : > "$VISITED_FILE"
  is_visited "aaa" && r1="yes" || r1="no"
  mark_visited "aaa"
  # mutate inside a subshell, then check from parent
  ( mark_visited "bbb" )
  is_visited "aaa" && r2="yes" || r2="no"
  is_visited "bbb" && r3="yes" || r3="no"
  is_visited "ccc" && r4="yes" || r4="no"
  rm -rf "$WORKDIR"
  assert_eq "visited: absent before mark" "no"  "$r1"
  assert_eq "visited: present after mark" "yes" "$r2"
  assert_eq "visited: subshell mark seen by parent" "yes" "$r3"
  assert_eq "visited: unmarked absent" "no" "$r4"
}

test_visited_set

# --- Test: group resolution by display name ---------------------------------
test_resolve_by_name() {
  echo '{"id":"11111111-1111-1111-1111-111111111111","displayName":"Engineering"}' \
    > "${FAKE_AZ_DIR}/show-Engineering.json"
  echo '[]' > "${FAKE_AZ_DIR}/members-11111111-1111-1111-1111-111111111111.json"
  out="$(FAKE_AZ_LOGGED_IN=1 "$SUT" -g "Engineering" --format json 2>/dev/null)"
  root_id="$(echo "$out" | jq -r '.id')"
  root_name="$(echo "$out" | jq -r '.displayName')"
  assert_eq "resolve-by-name: id"   "11111111-1111-1111-1111-111111111111" "$root_id"
  assert_eq "resolve-by-name: name" "Engineering" "$root_name"
}

test_resolve_by_name

# --- Test: nested JSON structure + classification ----------------------------
test_nested_json() {
  echo '{"id":"g-root","displayName":"Engineering"}' > "${FAKE_AZ_DIR}/show-Engineering.json"
  cat > "${FAKE_AZ_DIR}/members-g-root.json" <<'J'
[
  {"@odata.type":"#microsoft.graph.group","id":"g-backend","displayName":"Backend Team"},
  {"@odata.type":"#microsoft.graph.servicePrincipal","id":"sp-1","displayName":"my-app"},
  {"@odata.type":"#microsoft.graph.user","id":"u-bob","displayName":"Bob Jones"}
]
J
  cat > "${FAKE_AZ_DIR}/members-g-backend.json" <<'J'
[
  {"@odata.type":"#microsoft.graph.user","id":"u-alice","displayName":"Alice Smith"}
]
J
  out="$(FAKE_AZ_LOGGED_IN=1 "$SUT" -g "Engineering" --format json 2>/dev/null)"
  assert_eq "json: root type" "group" "$(echo "$out" | jq -r '.type')"
  assert_eq "json: root name" "Engineering" "$(echo "$out" | jq -r '.displayName')"
  # children sorted groups-first then alpha: Backend Team(group), my-app(sp), Bob(user)
  assert_eq "json: child0 is group" "group" "$(echo "$out" | jq -r '.members[0].type')"
  assert_eq "json: child0 name" "Backend Team" "$(echo "$out" | jq -r '.members[0].displayName')"
  assert_eq "json: nested user" "Alice Smith" "$(echo "$out" | jq -r '.members[0].members[0].displayName')"
  assert_eq "json: sp leaf type" "servicePrincipal" "$(echo "$out" | jq -r '.members[1].type')"
  assert_eq "json: sp no members" "0" "$(echo "$out" | jq -r '.members[1].members | length')"
  assert_eq "json: user leaf type" "user" "$(echo "$out" | jq -r '.members[2].type')"
}

test_nested_json

# --- Test: shared sub-group expanded once, second marked repeated ------------
test_shared_subgroup() {
  echo '{"id":"s-root","displayName":"Root"}' > "${FAKE_AZ_DIR}/show-Root.json"
  cat > "${FAKE_AZ_DIR}/members-s-root.json" <<'J'
[
  {"@odata.type":"#microsoft.graph.group","id":"s-shared","displayName":"Shared Team"},
  {"@odata.type":"#microsoft.graph.group","id":"s-platform","displayName":"Platform"}
]
J
  cat > "${FAKE_AZ_DIR}/members-s-shared.json" <<'J'
[ {"@odata.type":"#microsoft.graph.user","id":"u-a","displayName":"Alice"} ]
J
  cat > "${FAKE_AZ_DIR}/members-s-platform.json" <<'J'
[ {"@odata.type":"#microsoft.graph.group","id":"s-shared","displayName":"Shared Team"} ]
J
  out="$(FAKE_AZ_LOGGED_IN=1 "$SUT" -g "Root" --format json 2>/dev/null)"
  # Root's two groups sort alpha: Platform(.members[0]), Shared Team(.members[1]).
  # Depth-first in sorted order: Platform is visited first, so its nested copy of
  # Shared Team is the one that gets fully expanded (Alice lives at
  # .members[0].members[0].members[0]). By the time the loop reaches the direct
  # Shared Team sibling at .members[1], s-shared is already visited -> repeated leaf.
  assert_eq "shared: first occ expanded (has user)" "Alice" \
    "$(echo "$out" | jq -r '.members[0].members[0].members[0].displayName')"
  assert_eq "shared: second occ repeated=true" "true" \
    "$(echo "$out" | jq -r '.members[1].repeated')"
  assert_eq "shared: second occ no children" "0" \
    "$(echo "$out" | jq -r '.members[1].members | length')"
}

# --- Test: cycle terminates --------------------------------------------------
test_cycle_terminates() {
  echo '{"id":"c-a","displayName":"A"}' > "${FAKE_AZ_DIR}/show-A.json"
  cat > "${FAKE_AZ_DIR}/members-c-a.json" <<'J'
[ {"@odata.type":"#microsoft.graph.group","id":"c-b","displayName":"B"} ]
J
  cat > "${FAKE_AZ_DIR}/members-c-b.json" <<'J'
[ {"@odata.type":"#microsoft.graph.group","id":"c-a","displayName":"A"} ]
J
  out="$(FAKE_AZ_LOGGED_IN=1 "$SUT" -g "A" --format json 2>/dev/null)"; rc=$?
  assert_eq "cycle: completes (exit 0)" "0" "$rc"
  assert_eq "cycle: B->A marked repeated" "true" \
    "$(echo "$out" | jq -r '.members[0].members[0].repeated')"
}

test_shared_subgroup
test_cycle_terminates

# --- Test: text rendering + format modes + --out ----------------------------
test_text_render() {
  echo '{"id":"g-root","displayName":"Engineering"}' > "${FAKE_AZ_DIR}/show-Engineering.json"
  cat > "${FAKE_AZ_DIR}/members-g-root.json" <<'J'
[
  {"@odata.type":"#microsoft.graph.group","id":"g-backend","displayName":"Backend Team"},
  {"@odata.type":"#microsoft.graph.user","id":"u-bob","displayName":"Bob Jones"}
]
J
  cat > "${FAKE_AZ_DIR}/members-g-backend.json" <<'J'
[ {"@odata.type":"#microsoft.graph.user","id":"u-alice","displayName":"Alice Smith"} ]
J
  # text (default)
  out="$(FAKE_AZ_LOGGED_IN=1 "$SUT" -g "Engineering" 2>/dev/null)"
  assert_contains "text: root line" "$out" "Engineering (group)"
  assert_contains "text: branch group" "$out" "Backend Team (group)"
  assert_contains "text: nested user connector" "$out" "Alice Smith (user)"
  assert_contains "text: last child connector" "$out" "└── Bob Jones (user)"
  assert_contains "text: mid connector" "$out" "├── Backend Team (group)"

  # json only: no tree glyphs
  jout="$(FAKE_AZ_LOGGED_IN=1 "$SUT" -g "Engineering" --format json 2>/dev/null)"
  if [[ "$jout" == *"├──"* ]]; then jbad="yes"; else jbad="no"; fi
  assert_eq "json: no tree glyphs" "no" "$jbad"

  # both: contains JSON, separator, and tree
  bout="$(FAKE_AZ_LOGGED_IN=1 "$SUT" -g "Engineering" --format both 2>/dev/null)"
  assert_contains "both: has json key" "$bout" '"displayName": "Engineering"'
  assert_contains "both: has separator" "$bout" "---"
  assert_contains "both: has tree" "$bout" "└── Bob Jones (user)"

  # --out writes a file matching stdout
  tmpf="$(mktemp)"
  sout="$(FAKE_AZ_LOGGED_IN=1 "$SUT" -g "Engineering" --format text --out "$tmpf" 2>/dev/null)"
  fout="$(cat "$tmpf")"; rm -f "$tmpf"
  assert_eq "out: file matches stdout" "$sout" "$fout"
}

test_text_render

# --- Test: repeated group marked in text output -----------------------------
test_repeated_text_marker() {
  echo '{"id":"s-root","displayName":"Root"}' > "${FAKE_AZ_DIR}/show-Root.json"
  cat > "${FAKE_AZ_DIR}/members-s-root.json" <<'J'
[
  {"@odata.type":"#microsoft.graph.group","id":"s-platform","displayName":"Platform"},
  {"@odata.type":"#microsoft.graph.group","id":"s-shared","displayName":"Shared Team"}
]
J
  cat > "${FAKE_AZ_DIR}/members-s-shared.json" <<'J'
[ {"@odata.type":"#microsoft.graph.user","id":"u-a","displayName":"Alice"} ]
J
  cat > "${FAKE_AZ_DIR}/members-s-platform.json" <<'J'
[ {"@odata.type":"#microsoft.graph.group","id":"s-shared","displayName":"Shared Team"} ]
J
  out="$(FAKE_AZ_LOGGED_IN=1 "$SUT" -g "Root" --format text 2>/dev/null)"
  assert_contains "repeated-text: marker present" "$out" "Shared Team (group) [already shown above]"
}

# --- Test: subgroup member-list failure -> error node, run still succeeds ----
test_error_node() {
  echo '{"id":"e-root","displayName":"Eng"}' > "${FAKE_AZ_DIR}/show-Eng.json"
  cat > "${FAKE_AZ_DIR}/members-e-root.json" <<'J'
[ {"@odata.type":"#microsoft.graph.group","id":"e-locked","displayName":"Restricted"} ]
J
  # Mark the nested group's member list to fail (simulates permission denied).
  : > "${FAKE_AZ_DIR}/fail-e-locked"
  out="$(FAKE_AZ_LOGGED_IN=1 "$SUT" -g "Eng" --format json 2>/dev/null)"; rc=$?
  rm -f "${FAKE_AZ_DIR}/fail-e-locked"
  assert_eq "error-node: run still exits 0" "0" "$rc"
  assert_eq "error-node: json carries error" "member list failed" \
    "$(echo "$out" | jq -r '.members[0].error')"
  # text mode must make the error visible, not look like an empty group
  : > "${FAKE_AZ_DIR}/fail-e-locked"
  tout="$(FAKE_AZ_LOGGED_IN=1 "$SUT" -g "Eng" --format text 2>/dev/null)"
  rm -f "${FAKE_AZ_DIR}/fail-e-locked"
  assert_contains "error-node: text shows error" "$tout" "Restricted (group) [error: member list failed]"
}

test_error_node

# --- Test: root group with no displayName renders empty, not literal "null" --
test_root_null_name() {
  echo '{"id":"n-root"}' > "${FAKE_AZ_DIR}/show-NoName.json"
  echo '[]' > "${FAKE_AZ_DIR}/members-n-root.json"
  out="$(FAKE_AZ_LOGGED_IN=1 "$SUT" -g "NoName" --format text 2>/dev/null)"
  if [[ "$out" == *"null (group)"* ]]; then bad="yes"; else bad="no"; fi
  assert_eq "root-null-name: no literal null" "no" "$bad"
}

test_root_null_name

# --- Test: --out to an unwritable path fails loudly ---------------------------
test_out_write_failure() {
  echo '{"id":"o-root","displayName":"Eng"}' > "${FAKE_AZ_DIR}/show-Eng.json"
  echo '[]' > "${FAKE_AZ_DIR}/members-o-root.json"
  err="$(FAKE_AZ_LOGGED_IN=1 "$SUT" -g "Eng" --format text --out "/no/such/dir/out.txt" 2>&1 >/dev/null)"; rc=$?
  assert_eq "out-fail: nonzero exit" "1" "$rc"
  assert_contains "out-fail: clear message" "$err" "Cannot write --out file"
}

test_out_write_failure

# --- Test: --counts without --groups-only is a usage error -------------------
test_counts_requires_groups_only() {
  echo '{"id":"f-root","displayName":"Eng"}' > "${FAKE_AZ_DIR}/show-Eng.json"
  echo '[]' > "${FAKE_AZ_DIR}/members-f-root.json"
  out="$(FAKE_AZ_LOGGED_IN=1 "$SUT" -g "Eng" --counts 2>&1)"; rc=$?
  assert_contains "counts-guard: message" "$out" "--counts requires --groups-only"
  assert_eq "counts-guard: nonzero exit" "1" "$rc"
}

# --- Test: --groups-only flag is accepted and runs --------------------------
test_groups_only_accepted() {
  echo '{"id":"a-root","displayName":"Eng"}' > "${FAKE_AZ_DIR}/show-Eng.json"
  echo '[]' > "${FAKE_AZ_DIR}/members-a-root.json"
  out="$(FAKE_AZ_LOGGED_IN=1 "$SUT" -g "Eng" --groups-only --format json 2>/dev/null)"; rc=$?
  assert_eq "groups-only: accepted exit 0" "0" "$rc"
  assert_eq "groups-only: root type" "group" "$(echo "$out" | jq -r '.type')"
}

test_counts_requires_groups_only
test_groups_only_accepted

# --- Test: --groups-only drops users + servicePrincipals from JSON ----------
test_groups_only_filters() {
  echo '{"id":"go-root","displayName":"Eng"}' > "${FAKE_AZ_DIR}/show-Eng.json"
  cat > "${FAKE_AZ_DIR}/members-go-root.json" <<'J'
[
  {"@odata.type":"#microsoft.graph.group","id":"go-back","displayName":"Backend"},
  {"@odata.type":"#microsoft.graph.servicePrincipal","id":"go-sp","displayName":"my-app"},
  {"@odata.type":"#microsoft.graph.user","id":"go-bob","displayName":"Bob"}
]
J
  cat > "${FAKE_AZ_DIR}/members-go-back.json" <<'J'
[
  {"@odata.type":"#microsoft.graph.user","id":"go-al","displayName":"Alice"},
  {"@odata.type":"#microsoft.graph.group","id":"go-plat","displayName":"Platform"}
]
J
  echo '[]' > "${FAKE_AZ_DIR}/members-go-plat.json"
  out="$(FAKE_AZ_LOGGED_IN=1 "$SUT" -g "Eng" --groups-only --format json 2>/dev/null)"
  assert_eq "go-filter: root member count" "1" "$(echo "$out" | jq '.members | length')"
  assert_eq "go-filter: root child is group" "Backend" "$(echo "$out" | jq -r '.members[0].displayName')"
  assert_eq "go-filter: nested member count" "1" "$(echo "$out" | jq '.members[0].members | length')"
  assert_eq "go-filter: nested child is group" "Platform" "$(echo "$out" | jq -r '.members[0].members[0].displayName')"
  assert_eq "go-filter: no users in tree" "0" "$(echo "$out" | jq '[.. | objects | select(.type=="user")] | length')"
  assert_eq "go-filter: no memberCount w/o --counts" "0" "$(echo "$out" | jq '[.. | objects | select(has("memberCount"))] | length')"
}

# --- Test: --groups-only --counts attaches correct direct non-group counts --
test_groups_only_counts() {
  echo '{"id":"gc-root","displayName":"Eng"}' > "${FAKE_AZ_DIR}/show-Eng.json"
  cat > "${FAKE_AZ_DIR}/members-gc-root.json" <<'J'
[
  {"@odata.type":"#microsoft.graph.group","id":"gc-back","displayName":"Backend"},
  {"@odata.type":"#microsoft.graph.servicePrincipal","id":"gc-sp","displayName":"my-app"},
  {"@odata.type":"#microsoft.graph.user","id":"gc-bob","displayName":"Bob"}
]
J
  cat > "${FAKE_AZ_DIR}/members-gc-back.json" <<'J'
[
  {"@odata.type":"#microsoft.graph.user","id":"gc-al","displayName":"Alice"},
  {"@odata.type":"#microsoft.graph.user","id":"gc-cy","displayName":"Cy"}
]
J
  out="$(FAKE_AZ_LOGGED_IN=1 "$SUT" -g "Eng" --groups-only --counts --format json 2>/dev/null)"
  assert_eq "gc: root memberCount" "2" "$(echo "$out" | jq '.memberCount')"
  assert_eq "gc: backend memberCount" "2" "$(echo "$out" | jq '.members[0].memberCount')"
  assert_eq "gc: field order" "memberCount" "$(echo "$out" | jq -r 'keys_unsorted[4]')"
}

# --- Test: --groups-only --counts text shows "(group, N members)" -----------
test_groups_only_counts_text() {
  echo '{"id":"tc-root","displayName":"Engineering"}' > "${FAKE_AZ_DIR}/show-Engineering.json"
  cat > "${FAKE_AZ_DIR}/members-tc-root.json" <<'J'
[
  {"@odata.type":"#microsoft.graph.group","id":"tc-back","displayName":"Backend"},
  {"@odata.type":"#microsoft.graph.user","id":"tc-bob","displayName":"Bob"}
]
J
  cat > "${FAKE_AZ_DIR}/members-tc-back.json" <<'J'
[ {"@odata.type":"#microsoft.graph.user","id":"tc-al","displayName":"Alice"} ]
J
  out="$(FAKE_AZ_LOGGED_IN=1 "$SUT" -g "Engineering" --groups-only --counts --format text 2>/dev/null)"
  assert_contains "tc: root with count" "$out" "Engineering (group, 1 members)"
  assert_contains "tc: child with count" "$out" "Backend (group, 1 members)"
  if [[ "$out" == *"Bob (user)"* || "$out" == *"Alice (user)"* ]]; then ub="yes"; else ub="no"; fi
  assert_eq "tc: no user lines" "no" "$ub"
}

# --- Test: --groups-only WITHOUT --counts renders plain "(group)" -----------
test_groups_only_plain_text() {
  echo '{"id":"tp-root","displayName":"Engineering"}' > "${FAKE_AZ_DIR}/show-Engineering.json"
  cat > "${FAKE_AZ_DIR}/members-tp-root.json" <<'J'
[ {"@odata.type":"#microsoft.graph.group","id":"tp-back","displayName":"Backend"},
  {"@odata.type":"#microsoft.graph.user","id":"tp-bob","displayName":"Bob"} ]
J
  echo '[]' > "${FAKE_AZ_DIR}/members-tp-back.json"
  out="$(FAKE_AZ_LOGGED_IN=1 "$SUT" -g "Engineering" --groups-only --format text 2>/dev/null)"
  assert_contains "tp: plain group line" "$out" "Backend (group)"
  if [[ "$out" == *"members)"* ]]; then mb="yes"; else mb="no"; fi
  assert_eq "tp: no count suffix" "no" "$mb"
}

# --- Test: groups-only summary suppresses user/other counts -----------------
test_summary_groups_only() {
  echo '{"id":"sg-root","displayName":"Eng"}' > "${FAKE_AZ_DIR}/show-Eng.json"
  cat > "${FAKE_AZ_DIR}/members-sg-root.json" <<'J'
[ {"@odata.type":"#microsoft.graph.group","id":"sg-back","displayName":"Backend"},
  {"@odata.type":"#microsoft.graph.user","id":"sg-bob","displayName":"Bob"} ]
J
  echo '[]' > "${FAKE_AZ_DIR}/members-sg-back.json"
  err="$(FAKE_AZ_LOGGED_IN=1 "$SUT" -g "Eng" --groups-only --format json 2>&1 >/dev/null)"
  assert_contains "sum-go: marked groups-only" "$err" "(groups-only)"
  if [[ "$err" == *"users"* ]]; then uw="yes"; else uw="no"; fi
  assert_eq "sum-go: no users word" "no" "$uw"
}

# --- Test: groups-only --counts summary includes total non-group members ----
test_summary_groups_only_counts() {
  echo '{"id":"sc-root","displayName":"Eng"}' > "${FAKE_AZ_DIR}/show-Eng.json"
  cat > "${FAKE_AZ_DIR}/members-sc-root.json" <<'J'
[ {"@odata.type":"#microsoft.graph.group","id":"sc-back","displayName":"Backend"},
  {"@odata.type":"#microsoft.graph.user","id":"sc-bob","displayName":"Bob"} ]
J
  cat > "${FAKE_AZ_DIR}/members-sc-back.json" <<'J'
[ {"@odata.type":"#microsoft.graph.user","id":"sc-al","displayName":"Alice"} ]
J
  err="$(FAKE_AZ_LOGGED_IN=1 "$SUT" -g "Eng" --groups-only --counts --format json 2>&1 >/dev/null)"
  assert_contains "sum-gc: total members" "$err" "2 direct non-group members"
}

# --- Test: default-mode summary unchanged -----------------------------------
test_summary_default_unchanged() {
  echo '{"id":"sd-root","displayName":"Eng"}' > "${FAKE_AZ_DIR}/show-Eng.json"
  cat > "${FAKE_AZ_DIR}/members-sd-root.json" <<'J'
[ {"@odata.type":"#microsoft.graph.user","id":"sd-bob","displayName":"Bob"} ]
J
  err="$(FAKE_AZ_LOGGED_IN=1 "$SUT" -g "Eng" --format json 2>&1 >/dev/null)"
  assert_contains "sum-def: has users word" "$err" "users"
  if [[ "$err" == *"(groups-only)"* ]]; then go="yes"; else go="no"; fi
  assert_eq "sum-def: not marked groups-only" "no" "$go"
}

test_groups_only_filters
test_groups_only_counts
test_groups_only_counts_text
test_groups_only_plain_text
test_summary_groups_only
test_summary_groups_only_counts
test_summary_default_unchanged

# --- Test: groups-only preserves repeated-group structure -------------------
test_groups_only_repeated() {
  echo '{"id":"gr-root","displayName":"Root"}' > "${FAKE_AZ_DIR}/show-Root.json"
  cat > "${FAKE_AZ_DIR}/members-gr-root.json" <<'J'
[ {"@odata.type":"#microsoft.graph.group","id":"gr-plat","displayName":"Platform"},
  {"@odata.type":"#microsoft.graph.group","id":"gr-shared","displayName":"Shared"} ]
J
  cat > "${FAKE_AZ_DIR}/members-gr-shared.json" <<'J'
[ {"@odata.type":"#microsoft.graph.user","id":"gr-u","displayName":"Ann"} ]
J
  cat > "${FAKE_AZ_DIR}/members-gr-plat.json" <<'J'
[ {"@odata.type":"#microsoft.graph.group","id":"gr-shared","displayName":"Shared"} ]
J
  out="$(FAKE_AZ_LOGGED_IN=1 "$SUT" -g "Root" --groups-only --format json 2>/dev/null)"
  assert_eq "gr: first Shared expanded" "Shared" \
    "$(echo "$out" | jq -r '.members[0].members[0].displayName')"
  assert_eq "gr: second Shared repeated" "true" \
    "$(echo "$out" | jq -r '.members[1].repeated')"
}

# --- Test: default mode emits no memberCount key on any node ----------------
test_default_no_member_count() {
  echo '{"id":"dn-root","displayName":"Eng"}' > "${FAKE_AZ_DIR}/show-Eng.json"
  cat > "${FAKE_AZ_DIR}/members-dn-root.json" <<'J'
[ {"@odata.type":"#microsoft.graph.group","id":"dn-back","displayName":"Backend"},
  {"@odata.type":"#microsoft.graph.user","id":"dn-bob","displayName":"Bob"} ]
J
  cat > "${FAKE_AZ_DIR}/members-dn-back.json" <<'J'
[ {"@odata.type":"#microsoft.graph.user","id":"dn-al","displayName":"Alice"} ]
J
  out="$(FAKE_AZ_LOGGED_IN=1 "$SUT" -g "Eng" --format json 2>/dev/null)"
  assert_eq "default: no memberCount anywhere" "0" \
    "$(echo "$out" | jq '[.. | objects | select(has("memberCount"))] | length')"
  assert_eq "default: users still present" "2" \
    "$(echo "$out" | jq '[.. | objects | select(.type=="user")] | length')"
}

# --- Test: counts on a group whose only members are users (empty-children) --
test_counts_users_only_group() {
  echo '{"id":"cu-root","displayName":"Eng"}' > "${FAKE_AZ_DIR}/show-Eng.json"
  cat > "${FAKE_AZ_DIR}/members-cu-root.json" <<'J'
[ {"@odata.type":"#microsoft.graph.group","id":"cu-team","displayName":"Team"} ]
J
  cat > "${FAKE_AZ_DIR}/members-cu-team.json" <<'J'
[ {"@odata.type":"#microsoft.graph.user","id":"cu-a","displayName":"Al"},
  {"@odata.type":"#microsoft.graph.user","id":"cu-b","displayName":"Bo"} ]
J
  out="$(FAKE_AZ_LOGGED_IN=1 "$SUT" -g "Eng" --groups-only --counts --format json 2>/dev/null)"
  # Team has only users -> members:[] but memberCount must reflect the 2 users
  assert_eq "cu: empty members" "0" "$(echo "$out" | jq '.members[0].members | length')"
  assert_eq "cu: memberCount on user-only group" "2" "$(echo "$out" | jq '.members[0].memberCount')"
}

# --- Test: repeated + error nodes deliberately carry no memberCount ---------
test_counts_omitted_on_repeated_and_error() {
  echo '{"id":"ce-root","displayName":"Root"}' > "${FAKE_AZ_DIR}/show-Root.json"
  cat > "${FAKE_AZ_DIR}/members-ce-root.json" <<'J'
[ {"@odata.type":"#microsoft.graph.group","id":"ce-plat","displayName":"Platform"},
  {"@odata.type":"#microsoft.graph.group","id":"ce-shared","displayName":"Shared"},
  {"@odata.type":"#microsoft.graph.group","id":"ce-locked","displayName":"Locked"} ]
J
  cat > "${FAKE_AZ_DIR}/members-ce-shared.json" <<'J'
[ {"@odata.type":"#microsoft.graph.user","id":"ce-u","displayName":"Ann"} ]
J
  cat > "${FAKE_AZ_DIR}/members-ce-plat.json" <<'J'
[ {"@odata.type":"#microsoft.graph.group","id":"ce-shared","displayName":"Shared"} ]
J
  : > "${FAKE_AZ_DIR}/fail-ce-locked"
  out="$(FAKE_AZ_LOGGED_IN=1 "$SUT" -g "Root" --groups-only --counts --format json 2>/dev/null)"
  rm -f "${FAKE_AZ_DIR}/fail-ce-locked"
  # Root groups sort alphabetically: Locked(0, error), Platform(1), Shared(2, repeated).
  # repeated Shared leaf has no memberCount
  assert_eq "ce: repeated has no memberCount" "false" \
    "$(echo "$out" | jq '.members[2] | has("memberCount")')"
  # error node Locked has no memberCount, carries error
  assert_eq "ce: error node has no memberCount" "false" \
    "$(echo "$out" | jq '.members[0] | has("memberCount")')"
  assert_eq "ce: error node carries error" "member list failed" \
    "$(echo "$out" | jq -r '.members[0].error')"
}

test_default_no_member_count
test_counts_users_only_group
test_counts_omitted_on_repeated_and_error
echo "----"
echo "PASS=$PASS FAIL=$FAIL"
[[ "$FAIL" -eq 0 ]]
