#!/usr/bin/env bash
# upstream-update.sh <input>, run by upstream-update.yml in a full clone of main: runs
# `autocraft-update` and keeps one pull request, from the branch update/<input>, at what it gives.
#
# While only this script has committed to the branch, each run makes it again from main. Once a
# person has (a patch rebased, a module changed), the branch is theirs: later commits go on top
# as one more commit, and nothing is ever force-pushed over them.
#
# A carried patch that no longer applies does not stop the update. The pull request is opened as
# a draft that says which.
set -euo pipefail

input=$1
case $input in
  autocraft) product=AutoCraft ;;
  craft-repo-status-app) product="Craft Repo Status" ;;
  *) echo "unknown input: $input" >&2; exit 2 ;;
esac
repo=storytold/$input
branch=update/$input
bot_name='github-actions[bot]'
bot_email='41898282+github-actions[bot]@users.noreply.github.com'

# pr_of <jq filter>: the open pull request's field, or nothing.
pr_of() {
  gh pr list --head "$branch" --base main --state open --json number,isDraft --jq "$1"
}

# tip_has_pr <state>: whether a pull request in that state ends at the branch's tip.
tip_has_pr() {
  gh pr list --head "$branch" --base main --state "$1" --json headRefOid --jq "any(.headRefOid == \"$tip\")"
}

main() {
  local base tip="" theirs="" report body title name from to number failed

  base=$(git rev-parse HEAD)
  if git fetch --quiet origin "+refs/heads/$branch:refs/remotes/origin/$branch" 2>/dev/null; then
    tip=$(git rev-parse "origin/$branch")
    theirs=$(git log --format=%ae "$base..$tip" | grep -vxF "$bot_email" || true)
    # Squashed into main, and the branch left behind: there is nothing on it to keep.
    if [ -n "$theirs" ] && [ "$(tip_has_pr merged)" = true ]; then theirs=""; fi
  fi
  if [ -n "$theirs" ]; then
    echo "$branch has commits by a person: adding to it"
    git switch --quiet -C "$branch" "$tip"
  else
    git switch --quiet -C "$branch" "$base"
  fi

  report=$(mktemp)
  body=$(mktemp)
  nix run --accept-flake-config .#autocraft-update -- --report "$report" "$input"
  git add -A
  if git diff --cached --quiet; then
    echo "the pin is current"
    exit 0
  fi

  from=$(jq -re .from "$report")
  to=$(jq -re .to "$report")
  failed=$(jq -r .patches "$report")
  name="$product ${to:0:12}"
  title="fix(deps): move the upstream pin to $name"

  number=$(pr_of '.[0].number // empty')
  at_tip=false
  if [ -z "$theirs" ] && [ -n "$tip" ]; then at_tip=$(tip_has_pr all); fi
  # Only the whole tree says the tip is this update on the current main: a moved main makes it differ. So an open pull
  # request, and a branch a run left without one, are both made again on top of main.
  same=false
  if [ -z "$theirs" ] && [ -n "$tip" ] && git diff --cached --quiet "$tip"; then same=true; fi
  # Closed without one open, for this commit: an answer, which main moving on does not undo.
  closed=false
  if [ -z "$theirs" ] && [ -n "$tip" ] && [ -z "$number" ] && [ "$at_tip" = true ] && git grep -q -F "$to" "$tip"; then
    closed=true
  fi
  if [ "$same" = true ] || [ "$closed" = true ]; then
    # Nothing to commit: an open pull request is it already, and a closed one is not opened again. Without either, the
    # last run ended before it could open one, so it is made now.
    if [ -n "$number" ] || [ "$at_tip" = true ]; then
      echo "$branch is already at $name"
      exit 0
    fi
  else
    GIT_AUTHOR_NAME=$bot_name GIT_AUTHOR_EMAIL=$bot_email \
      GIT_COMMITTER_NAME=$bot_name GIT_COMMITTER_EMAIL=$bot_email \
      git commit --quiet -m "$title"
    if [ -n "$theirs" ] || [ -z "$tip" ]; then
      git push origin "$branch"
    else
      # Refused if the branch moved since it was read.
      git push --force-with-lease="$branch:$tip" origin "$branch"
    fi
  fi

  {
    echo "\`autocraft-update\` moved the pin to the newest commit of [$product](https://github.com/$repo) that passed"
    echo "upstream's own checks: [\`${to:0:12}\`](https://github.com/$repo/commit/$to), from \`${from:0:12}\`"
    echo "([compare](https://github.com/$repo/compare/$from...$to))."
    echo
    if [ -n "$failed" ]; then
      echo "## To do: a carried patch"
      echo
      echo "This does not apply to the new commit, so the package does not build. Push the rebased patch to"
      echo "this branch (patches/README.md), then mark this ready for review."
      echo
      echo '~~~text'
      # GitHub refuses a body over 65536 characters.
      head -c 40000 <<<"$failed"
      echo '~~~'
      echo
    fi
    if jq -e '.changed | length > 0' "$report" >/dev/null; then
      echo "## To read"
      echo
      echo "The modules, the pods and the docs repeat parts of these files by hand, and these changed:"
      echo
      echo '~~~text'
      head -c 10000 <<<"$(jq -r '.changed[]' "$report")"
      echo '~~~'
      echo
      echo "In a clone of upstream: \`git diff ${from:0:12} ${to:0:12} -- $(jq -r .follow "$report")\`"
      echo
    fi
    if [ "$input" = autocraft ]; then
      echo "The server changes its database schema as it starts, so back up before a host takes this"
      echo "(docs/production/operations.md)."
      echo
    fi
    echo "Before merging, select **Approve workflows to run**. A newer commit updates this pull request."
    echo "Commits pushed to \`$branch\` are kept."
  } >"$body"

  if [ -n "$number" ]; then
    gh pr edit "$number" --title "$title" --body-file "$body"
    if [ -n "$failed" ] && [ "$(pr_of '.[0].isDraft')" = false ]; then
      gh pr ready "$number" --undo || echo "::warning::could not make #$number a draft"
    elif [ -z "$failed" ] && [ -z "$theirs" ] && [ "$(pr_of '.[0].isDraft')" = true ]; then
      # Drafted for an earlier commit's patch failure, which this one does not have.
      gh pr ready "$number" || echo "::warning::could not mark #$number ready"
    fi
  else
    local draft=()
    if [ -n "$failed" ]; then draft=(--draft); fi
    gh pr create --base main --head "$branch" --title "$title" --body-file "$body" "${draft[@]}"
  fi

  # A GITHUB_TOKEN push raises no event.
  local workflow
  for workflow in check.yml pr-policy.yml; do
    gh workflow run "$workflow" --ref "$branch"
  done
}

# In a function, so that bash has read it all before `git switch` replaces this file.
main
exit
