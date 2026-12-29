# shellcheck shell=bash
usage() {
  cat <<'EOF'
Usage: autocraft-update [--flake-dir DIR] [--dry-run] [--report FILE] INPUT [COMMIT]

Run in a checkout of autocraft-nix (default: the current directory). Moves INPUT, which is
"autocraft" or "craft-repo-status-app", in flake.nix and flake.lock.

Upstream has no releases. Without COMMIT, it takes the newest commit pushed to upstream's
main whose checks have all finished and passed, and never moves back. COMMIT is taken as
it is, whatever its checks say.

If a carried patch no longer applies it refuses, and both files are put back. Any other
failure does the same. It never commits, pushes or rebuilds.

With --report FILE it moves the pin all the same and writes JSON to FILE: the commits
(from, to), the output of the patches that failed (patches, empty when none did), and the
files that changed among those this repository follows by hand (changed).
EOF
}

die() {
  echo "autocraft-update: $*" >&2
  exit 1
}

nix_() { nix --extra-experimental-features 'nix-command flakes' "$@"; }

flake_dir=. dry_run=0 report="" input="" target=""
while [ $# -gt 0 ]; do
  case $1 in
    --flake-dir) flake_dir=${2:?--flake-dir needs a directory}; shift 2 ;;
    --dry-run) dry_run=1; shift ;;
    --report) report=${2:?--report needs a file}; shift 2 ;;
    -h | --help) usage; exit 0 ;;
    -*) usage >&2; exit 2 ;;
    *)
      if [ -z "$input" ]; then input=$1; else target=$1; fi
      shift
      ;;
  esac
done

# follow: what the modules, the pods and the docs repeat from upstream, for a person to read
# when it changes (docs/reference/layout.md, "Move an upstream").
case $input in
  autocraft)
    patches=$flake_dir/patches
    follow=(package.json deploy docs/operations.md src/github/app.ts src/build/kube-api.ts src/build/pods.ts src/build/workspace-pods.ts)
    ;;
  craft-repo-status-app)
    patches=$flake_dir/patches/craft-repo-status
    follow=()
    ;;
  *) usage >&2; exit 2 ;;
esac
repo=storytold/$input

flakenix=$flake_dir/flake.nix flakelock=$flake_dir/flake.lock
[ -f "$flakenix" ] && [ -f "$flakelock" ] || die "no flake.nix and flake.lock in $flake_dir"
url="github:$repo/"
current=$(sed -nE "s|^ *url = \"$url([0-9a-f]{40})\";\$|\1|p" "$flakenix")
[[ $current =~ ^[0-9a-f]{40}$ ]] || die "$flakenix must name $input once, as url = \"$url<commit>\";"

# github <path>: GitHub's API, with GH_TOKEN when there is one (60 requests an hour without).
github() {
  local auth=()
  if [ -n "${GH_TOKEN:-}" ]; then auth=(-H "Authorization: Bearer $GH_TOKEN"); fi
  curl -fsS -H 'Accept: application/vnd.github+json' "${auth[@]}" "https://api.github.com/repos/$repo/$1"
}

# passed <commit>: every check on it has finished, and none failed or was cancelled.
passed() {
  local runs
  runs=$(github "commits/$1/check-runs?per_page=100") || die "could not read the checks of $1"
  jq -e '.total_count > 0 and .total_count <= 100
    and all(.check_runs[]; .conclusion | IN("success", "skipped", "neutral"))
    and any(.check_runs[]; .conclusion == "success")' <<<"$runs" >/dev/null
}

if [ -n "$target" ]; then
  target=$(github "commits/$target" | jq -re .sha) || die "can't find that commit in $repo"
else
  # The runs a push to main started name main's own commits; its history also holds the
  # commits of merged branches, which were never main.
  pushed=$(github 'actions/runs?branch=main&event=push&per_page=100' |
    jq -r 'reduce .workflow_runs[].head_sha as $c ([]; if index([$c]) then . else . + [$c] end) | .[:25][]') ||
    die "could not list the commits pushed to $repo"
  for commit in $pushed; do
    [ "$commit" != "$current" ] || break
    if passed "$commit"; then
      target=$commit
      break
    fi
    echo "autocraft-update: passing over $commit, its checks have not all passed" >&2
  done
  if [ -z "$target" ]; then
    echo "$input: nothing newer than $current has passed upstream's checks."
    exit 0
  fi
  relation=$(github "compare/$current...$target?per_page=1" | jq -re .status) ||
    die "could not compare $target with the current pin"
  case $relation in
    ahead) ;;
    behind | identical)
      echo "$input: the pin ($current) is not behind $target. Nothing to do."
      exit 0
      ;;
    *) die "$target does not follow the current pin ($relation): upstream's main was rewritten. Name a commit to move to it." ;;
  esac
fi
[[ $target =~ ^[0-9a-f]{40}$ ]] || die "'$target' is not a commit"
if [ "$target" = "$current" ]; then
  echo "$input: already at $current. Nothing to do."
  exit 0
fi
echo "$input: $current -> $target"
if [ "$dry_run" = 1 ]; then
  echo "Dry run: nothing changed."
  exit 0
fi

work=$(mktemp -d)
cp "$flakenix" "$work/flake.nix"
cp "$flakelock" "$work/flake.lock"
finished=0
cleanup() {
  if [ "$finished" = 0 ]; then
    cat "$work/flake.nix" >"$flakenix"
    cat "$work/flake.lock" >"$flakelock"
    echo "autocraft-update: failed; flake.nix and flake.lock are back as they were" >&2
  fi
  rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

source_of() {
  nix_ flake prefetch "$url$1" --json | jq -re .storePath || die "could not fetch $repo at $1"
}
old=$(source_of "$current")
new=$(source_of "$target")

# As the build applies them: in name order, each on top of the ones before.
cp -r "$new" "$work/source"
chmod -R u+w "$work/source"
: >"$work/failed"
for file in "$patches"/*.patch; do
  [ -e "$file" ] || continue
  if ! patch -d "$work/source" -p1 --batch --forward --no-backup-if-mismatch <"$file" >"$work/log" 2>&1; then
    { echo "$(basename "$file"):"; cat "$work/log"; echo; } | tee -a "$work/failed" >&2
  fi
done
if [ -s "$work/failed" ] && [ -z "$report" ]; then
  die "refusing to move to $target: a carried patch does not apply (above)"
fi

sed "s|\"$url$current\"|\"$url$target\"|" "$work/flake.nix" >"$flakenix"
nix_ flake lock "$(realpath "$flake_dir")"
[ "$(jq -r --arg i "$input" '.nodes[.nodes.root.inputs[$i]].locked.rev' "$flakelock")" = "$target" ] ||
  die "flake.lock did not move to $target"

if [ -n "$report" ]; then
  sums() {
    local path
    cd "$1"
    for path in "${follow[@]}"; do
      if [ -e "$path" ]; then find "$path" -type f -exec sha256sum {} +; fi
    done | sort
  }
  (sums "$old") >"$work/old"
  (sums "$new") >"$work/new"
  comm -3 "$work/old" "$work/new" | sed -E 's/^\t?[0-9a-f]{64}  //' | sort -u >"$work/changed"
  jq -n --arg from "$current" --arg to "$target" --rawfile patches "$work/failed" \
    --rawfile changed "$work/changed" --arg follow "${follow[*]}" \
    '{$from, $to, $patches, $follow, changed: ($changed | split("\n") | map(select(. != "")))}' >"$report"
fi

finished=1
echo "Changed flake.nix and flake.lock. Nothing is committed; run nix flake check."
