#!/usr/bin/env bash
set -euo pipefail

# =============================================================================
# group-tree — recursive Entra (Azure AD) group hierarchy tree
# Usage: ./group-tree.sh -g <group> [--format text|json|both] [--out <file>] [--groups-only] [--counts]
# =============================================================================

GROUP=""
FORMAT="text"
OUT=""
TREE_JSON=""
GROUPS_ONLY=""
COUNTS=""

usage() {
  cat >&2 <<USAGE
Usage: group-tree.sh -g <group> [--format text|json|both] [--out <file>] [--groups-only] [--counts]
  -g, --group     Starting group: display name or object ID (required)
      --format    text | json | both   (default: text)
      --out       Also write output to <file> (still prints to stdout)
      --groups-only  Show only nested groups; drop users/servicePrincipals/devices
      --counts    With --groups-only, show per-group count of direct non-group members
  -h, --help      Show this help
USAGE
}

die() { echo "$1" >&2; exit "${2:-1}"; }

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -g|--group)  GROUP="${2:-}"; shift 2;;
      --format)    FORMAT="${2:-}"; shift 2;;
      --out)       OUT="${2:-}"; shift 2;;
      --groups-only) GROUPS_ONLY=1; shift;;
      --counts)      COUNTS=1; shift;;
      -h|--help)   usage; exit 0;;
      *)           usage; die "Unknown argument: $1";;
    esac
  done
  [[ -n "$GROUP" ]] || { usage; die "Missing required -g/--group"; }
  case "$FORMAT" in text|json|both) ;; *) die "Invalid --format: $FORMAT (text|json|both)";; esac
  [[ -z "$COUNTS" || -n "$GROUPS_ONLY" ]] || die "--counts requires --groups-only"
}

preflight() {
  command -v az >/dev/null 2>&1 || die "Required tool not found: az"
  command -v jq >/dev/null 2>&1 || die "Required tool not found: jq"
  az account show >/dev/null 2>&1 || die "Not logged in. Run: az login"
}

# Sets RESOLVED_ID and RESOLVED_NAME from $GROUP (GUID used directly, else lookup).
RESOLVED_ID=""
RESOLVED_NAME=""
GUID_RE='^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'

resolve_group() {
  local info
  if [[ "$GROUP" =~ $GUID_RE ]]; then
    info="$(az ad group show -g "$GROUP" -o json 2>/dev/null)" \
      || die "Group '$GROUP' not found or not unique"
  else
    info="$(az ad group show -g "$GROUP" -o json 2>/dev/null)" \
      || die "Group '$GROUP' not found or not unique"
  fi
  RESOLVED_ID="$(echo "$info" | jq -r '.id')"
  RESOLVED_NAME="$(echo "$info" | jq -r '.displayName // ""')"
  [[ -n "$RESOLVED_ID" && "$RESOLVED_ID" != "null" ]] \
    || die "Group '$GROUP' not found or not unique"
}

# File-based visited set: survives across $(...) subshells (an in-memory
# associative array would not). One object id per line.
WORKDIR=""
VISITED_FILE=""

init_workdir() {
  WORKDIR="$(mktemp -d)"
  VISITED_FILE="${WORKDIR}/visited"
  : > "$VISITED_FILE"
  trap 'rm -rf "$WORKDIR"' EXIT
}

mark_visited() { printf '%s\n' "$1" >> "$VISITED_FILE"; }
is_visited()   { grep -qxF "$1" "$VISITED_FILE" 2>/dev/null; }

# Strip "#microsoft.graph." prefix → short type label.
short_type() { printf '%s' "${1#\#microsoft.graph.}"; }

# build_subtree <group_id> <display_name>  -> prints node JSON to stdout
build_subtree() {
  local gid="$1" gname="$2"
  mark_visited "$gid"

  local members_json
  if ! members_json="$(az ad group member list -g "$gid" -o json 2>/dev/null)"; then
    jq -n --arg id "$gid" --arg name "$gname" \
      '{id:$id, displayName:$name, type:"group", repeated:false, error:"member list failed", members:[]}'
    return 0
  fi

  # Sort: groups first (rank 0), other (rank 1), users last (rank 2); then by displayName.
  # In --groups-only mode, drop non-group members here (before the per-member loop)
  # so thousands of users never spawn node-building jq processes.
  local go=false
  if [[ -n "$GROUPS_ONLY" ]]; then go=true; fi
  local sorted
  sorted="$(echo "$members_json" | jq -c --argjson go "$go" '
    def rank: (."@odata.type" // "") as $t
      | if $t=="#microsoft.graph.group" then 0
        elif $t=="#microsoft.graph.user" then 2
        else 1 end;
    [ .[] | select(($go | not) or (."@odata.type" == "#microsoft.graph.group")) ]
    | sort_by(rank, (.displayName // "")) | .[]')"

  # Direct non-group member count (only when --counts); computed from the FULL
  # member list, before the groups-only filter above removed anything.
  local mcount=""
  if [[ -n "$COUNTS" ]]; then
    mcount="$(echo "$members_json" | jq '[.[] | select(."@odata.type" != "#microsoft.graph.group")] | length')"
  fi

  local children=()   # array of child node JSON strings
  local line mtype mid mname st child
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    mtype="$(echo "$line" | jq -r '."@odata.type" // ""')"
    mid="$(echo "$line" | jq -r '.id')"
    mname="$(echo "$line" | jq -r '.displayName // ""')"
    case "$mtype" in
      "#microsoft.graph.group")
        if is_visited "$mid"; then
          child="$(jq -n --arg id "$mid" --arg name "$mname" \
            '{id:$id, displayName:$name, type:"group", repeated:true, members:[]}')"
        else
          child="$(build_subtree "$mid" "$mname")"
        fi
        ;;
      "#microsoft.graph.user")
        child="$(jq -n --arg id "$mid" --arg name "$mname" \
          '{id:$id, displayName:$name, type:"user", members:[]}')"
        ;;
      *)
        st="$(short_type "$mtype")"
        child="$(jq -n --arg id "$mid" --arg name "$mname" --arg t "$st" \
          '{id:$id, displayName:$name, type:$t, members:[]}')"
        ;;
    esac
    children+=("$child")
  done <<< "$sorted"

  # Empty group: assemble with empty members array directly.
  if [[ ${#children[@]} -eq 0 ]]; then
    jq -n --arg id "$gid" --arg name "$gname" --argjson count "${mcount:-null}" \
      '{id:$id, displayName:$name, type:"group", repeated:false}
       + (if $count != null then {memberCount:$count} else {} end)
       + {members:[]}'
    return 0
  fi

  # Assemble this group node with its children array.
  printf '%s\n' "${children[@]}" | jq -s \
    --arg id "$gid" --arg name "$gname" --argjson count "${mcount:-null}" \
    '{id:$id, displayName:$name, type:"group", repeated:false}
     + (if $count != null then {memberCount:$count} else {} end)
     + {members:.}'
}

# render_text <node_json>  -> prints indented tree to stdout
# Root printed flush-left; children get ├──/└── with │  /'   ' continuations.
render_text() {
  local node="$1"
  local rname rtype rmc rtypestr
  rname="$(echo "$node" | jq -r '.displayName')"
  rtype="$(echo "$node" | jq -r '.type')"
  rmc="$(echo "$node" | jq -r '.memberCount // empty')"
  rtypestr="$rtype"
  [[ -n "$rmc" ]] && rtypestr="${rtype}, ${rmc} members"
  printf '%s (%s)\n' "$rname" "$rtypestr"
  _render_children "$node" ""
}

_render_children() {
  local node="$1" prefix="$2"
  local count i last child cname ctype crep cerr cmc typestr glyph nextprefix suffix
  count="$(echo "$node" | jq '.members | length')"
  for (( i=0; i<count; i++ )); do
    child="$(echo "$node" | jq -c ".members[$i]")"
    cname="$(echo "$child" | jq -r '.displayName')"
    ctype="$(echo "$child" | jq -r '.type')"
    crep="$(echo "$child" | jq -r '.repeated // false')"
    cerr="$(echo "$child" | jq -r '.error // ""')"
    cmc="$(echo "$child" | jq -r '.memberCount // empty')"
    typestr="$ctype"
    [[ -n "$cmc" ]] && typestr="${ctype}, ${cmc} members"
    if [[ $i -eq $((count-1)) ]]; then glyph="└── "; nextprefix="${prefix}    ";
    else glyph="├── "; nextprefix="${prefix}│   "; fi
    suffix=""
    [[ "$crep" == "true" ]] && suffix=" [already shown above]"
    [[ -n "$cerr" ]] && suffix="${suffix} [error: ${cerr}]"
    printf '%s%s%s (%s)%s\n' "$prefix" "$glyph" "$cname" "$typestr" "$suffix"
    _render_children "$child" "$nextprefix"
  done
}

# Summary counts (to stderr) computed from the finished JSON.
print_summary() {
  local node="$1"
  local groups users other depth repeated total
  groups="$(echo "$node"  | jq '[.. | objects | select(.type=="group" and (.repeated // false|not))] | length')"
  repeated="$(echo "$node"| jq '[.. | objects | select(.repeated==true)] | length')"
  depth="$(echo "$node"   | jq '
    def d: if (.members|length)==0 then 0 else 1 + (.members|map(d)|max) end; d')"
  if [[ -n "$GROUPS_ONLY" ]]; then
    if [[ -n "$COUNTS" ]]; then
      total="$(echo "$node" | jq '[.. | objects | .memberCount // empty] | add // 0')"
      printf 'Resolved %s groups, %s direct non-group members; %s max depth; %s repeated refs. (groups-only)\n' \
        "$groups" "$total" "$depth" "$repeated" >&2
    else
      printf 'Resolved %s groups; %s max depth; %s repeated refs. (groups-only)\n' \
        "$groups" "$depth" "$repeated" >&2
    fi
  else
    users="$(echo "$node"   | jq '[.. | objects | select(.type=="user")] | length')"
    other="$(echo "$node"   | jq '[.. | objects | select(.type!="group" and .type!="user")] | length')"
    printf 'Resolved %s groups, %s users, %s other; %s max depth; %s repeated refs.\n' \
      "$groups" "$users" "$other" "$depth" "$repeated" >&2
  fi
}

# Build the chosen output into a single string and print it; honor --out.
emit_output() {
  local node="$1" payload=""
  case "$FORMAT" in
    json) payload="$(echo "$node" | jq '.')";;
    text) payload="$(render_text "$node")";;
    both) payload="$(echo "$node" | jq '.')"$'\n'"---"$'\n'"$(render_text "$node")";;
  esac
  printf '%s\n' "$payload"
  if [[ -n "$OUT" ]]; then
    printf '%s\n' "$payload" > "$OUT" || die "Cannot write --out file: $OUT"
  fi
  return 0
}

main() {
  parse_args "$@"
  preflight
  resolve_group
  init_workdir
  TREE_JSON="$(build_subtree "$RESOLVED_ID" "$RESOLVED_NAME")"
  emit_output "$TREE_JSON"
  print_summary "$TREE_JSON"
}

if [[ -z "${GROUP_TREE_SOURCED:-}" ]]; then
  main "$@"
fi
