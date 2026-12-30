# Runs upstream-update.yml's script on real git repositories, with a fake `nix run
# .#autocraft-update` and a fake gh that keeps the pull requests in a file: one pull request
# follows upstream, a person's commits on it stay, and a patch that no longer applies makes it a
# draft.
{ pkgs, checks }:

let
  # Stands in for `nix run .#autocraft-update`: moves the file `pin` to $FAKE_PIN.
  fakeNix = pkgs.writeShellScriptBin "nix" ''
    case "$*" in
      "run --accept-flake-config .#autocraft-update -- --report "*" autocraft")
        [ -z "''${FAKE_REFUSE:-}" ] || { echo "autocraft-update: refusing to move" >&2; exit 1; }
        [ -n "''${FAKE_PIN:-}" ] || exit 0
        from=$(cat pin)
        echo "$FAKE_PIN" >pin
        jq -n --arg from "$from" --arg to "$FAKE_PIN" --arg patches "''${FAKE_FAILED:-}" --arg changed "''${FAKE_CHANGED:-}" \
          '{$from, $to, $patches, follow: "deploy", changed: ($changed | split(" "))}' >"$6"
        ;;
      *) echo "fake nix: unexpected $*" >&2; exit 1 ;;
    esac
  '';
  # $PRS: [{number, state, isDraft, headRefOid, title, body}], newest first.
  fakeGh = pkgs.writeShellScriptBin "gh" ''
    set -euo pipefail
    printf '%s\n' "$*" >>"$GH_LOG"
    head=$(git ls-remote origin refs/heads/update/autocraft | cut -f 1)
    save() { jq "$@" "$PRS" >"$PRS.new" && mv "$PRS.new" "$PRS"; }
    verb="$1 $2"; shift 2
    number=""
    case "$verb" in "pr edit" | "pr ready") number=$1; shift ;; esac
    title="" body=/dev/null draft=false state=open filter=.
    while [ $# -gt 0 ]; do
      case $1 in
        --title) title=$2; shift 2 ;;
        --body-file) body=$2; shift 2 ;;
        --state) state=$2; shift 2 ;;
        --jq) filter=$2; shift 2 ;;
        --draft) draft=true; shift ;;
        --undo) draft=true; shift ;;
        *) shift ;;
      esac
    done
    case "$verb" in
      "pr list")
        jq -r --arg s "$state" --arg h "$head" '
          map(if .state == "open" then .headRefOid = $h else . end | select($s == "all" or .state == $s))
          | '"$filter" "$PRS" ;;
      "pr create")
        [ -z "''${FAKE_CREATE_FAILS:-}" ] || exit 1
        save --arg t "$title" --rawfile b "$body" --argjson d "$draft" \
          '[{number: (length + 1), state: "open", isDraft: $d, title: $t, body: $b}] + .' ;;
      "pr edit")
        save --argjson n "$number" --arg t "$title" --rawfile b "$body" \
          'map(if .number == $n then .title = $t | .body = $b else . end)' ;;
      "pr ready") save --argjson n "$number" --argjson d "$draft" 'map(if .number == $n then .isDraft = $d else . end)' ;;
      "workflow run") ;;
      *) echo "fake gh: unexpected $verb" >&2; exit 1 ;;
    esac
  '';
in
checks.script "upstream-update"
  {
    tools = [
      fakeNix
      fakeGh
      pkgs.git
      pkgs.jq
    ];
  }
  ''
    failed() { echo "FAILED: $*"; cat "$PRS"; exit 1; }
    export HOME=$TMPDIR GIT_CONFIG_NOSYSTEM=1 GH_LOG=$TMPDIR/gh.log PRS=$TMPDIR/prs.json
    export GIT_AUTHOR_NAME=alice GIT_AUTHOR_EMAIL=alice@example.com
    export GIT_COMMITTER_NAME=alice GIT_COMMITTER_EMAIL=alice@example.com
    script=${../.github/scripts/upstream-update.sh}
    branch=update/autocraft
    echo '[]' >"$PRS"

    pin() { printf '%040d\n' "$1"; }
    git init -q --bare -b main origin.git
    git clone -q origin.git work 2>/dev/null
    commit() { git -C work add -A && git -C work commit -qm "$1" && git -C work push -q origin HEAD; }
    git -C work switch -qC main
    pin 1 >work/pin
    commit "chore: start"

    # run <env...>: the script in a fresh checkout of main.
    run() {
      rm -rf checkout "$GH_LOG"
      touch "$GH_LOG"
      git clone -q origin.git checkout
      (cd checkout && env "$@" bash "$script" autocraft)
    }
    tip() { git -C origin.git rev-parse -q --verify "refs/heads/$branch" || true; }
    ahead() { git -C origin.git rev-list --count "main..$branch"; }
    pr() { jq -e "$1" "$PRS" >/dev/null || failed "$2"; }
    dispatched() { [ "$(grep -c "^workflow run .* --ref $branch$" "$GH_LOG" || true)" = "$1" ] || failed "$2: dispatched"; }

    run
    [ -z "$(tip)" ] || failed "no change: pushed"
    [ ! -s "$GH_LOG" ] || failed "no change: called gh"

    if run FAKE_REFUSE=1; then failed "a refused update must fail the run"; fi
    [ -z "$(tip)" ] || failed "refused: pushed"

    # A run that ends after the push is taken up by the next one.
    if run FAKE_PIN="$(pin 2)" FAKE_CREATE_FAILS=1; then failed "a failing gh must fail the run"; fi
    before=$(tip)
    run FAKE_PIN="$(pin 2)"
    [ "$(tip)" = "$before" ] || failed "taken up: the branch moved"
    [ "$(git -C origin.git log -1 --format=%s $branch)" = "fix(deps): move the upstream pin to AutoCraft 000000000000" ] ||
      failed "update: wrong commit subject"
    [ "$(git -C origin.git show $branch:pin)" = "$(pin 2)" ] || failed "update: wrong content"
    pr 'length == 1 and (.[0] | .isDraft == false and (.body | contains("commit/0000000000000000000000000000000000000002")) and (.body | (contains("To do") or contains("To read")) | not))' \
      "update: wrong pull request"
    dispatched 2 update

    run FAKE_PIN="$(pin 2)"
    [ "$(tip)" = "$before" ] || failed "rerun: the branch moved"
    dispatched 0 rerun

    # main moves: the same update again, on top of it.
    git -C work switch -q main && echo x >work/other && commit "chore: other"
    run FAKE_PIN="$(pin 2)"
    [ "$(ahead)" = 1 ] && git -C origin.git merge-base --is-ancestor main $branch || failed "main moved: not made again from it"

    # The next commit replaces it, in the same pull request; a patch that fails makes it a draft.
    run FAKE_PIN="$(pin 3)" FAKE_FAILED='0001-x.patch: hunk 1 failed' FAKE_CHANGED='deploy/a src/b'
    [ "$(ahead)" = 1 ] || failed "next update: not one commit"
    pr 'length == 1 and (.[0] | .isDraft and (.body | contains("commit/0000000000000000000000000000000000000003")) and (.body | contains("0001-x.patch: hunk 1 failed") and contains("deploy/a\nsrc/b\n")))' \
      "drift: wrong pull request"
    dispatched 2 patch
    # One that has none is ready again.
    run FAKE_PIN="$(pin 4)"
    pr 'length == 1 and (.[0].isDraft | not)' "applies: still a draft"

    # A person's commit stays, and the next commit goes on top.
    git -C work fetch -q && git -C work switch -qC $branch origin/$branch
    echo fixed >work/manifest && commit "fix: the patch"
    person=$(tip)
    git -C work switch -q main && echo y >work/other && commit "chore: another"
    run FAKE_PIN="$(pin 4)"
    [ "$(tip)" = "$person" ] || failed "person: the branch moved with nothing new"
    run FAKE_PIN="$(pin 5)"
    [ "$(git -C origin.git rev-parse $branch^)" = "$person" ] || failed "person: not on top of their commit"
    [ "$(git -C origin.git show $branch:manifest)" = fixed ] || failed "person: their change is gone"
    pr 'length == 1 and (.[0].body | contains("commit/0000000000000000000000000000000000000005"))' "person: wrong pull request"

    # Squashed into main with the branch left behind: the next one starts from main.
    jq --arg h "$(tip)" 'map(.state = "merged" | .headRefOid = $h)' "$PRS" >p && mv p "$PRS"
    git -C work switch -q main && git -C work fetch -q && git -C work checkout -q origin/$branch -- manifest pin
    commit "fix(deps): squashed"
    run FAKE_PIN="$(pin 5)"
    pr 'length == 1' "merged: opened again for the same commit"
    run FAKE_PIN="$(pin 6)"
    [ "$(ahead)" = 1 ] || failed "merged: not made from main"
    pr 'map(.state) == ["open", "merged"]' "merged: the next commit opens none"

    # Closing the pull request is an answer for that commit, not for the next.
    git -C origin.git update-ref -d refs/heads/$branch
    echo '[]' >"$PRS"
    run FAKE_PIN="$(pin 6)"
    jq --arg h "$(tip)" 'map(.state = "closed" | .headRefOid = $h)' "$PRS" >p && mv p "$PRS"
    run FAKE_PIN="$(pin 6)"
    pr 'length == 1' "closed: opened again for the same commit"
    run FAKE_PIN="$(pin 7)"
    pr 'map(.state) == ["open", "closed"]' "closed: the next commit opens none"

    # Closed, and main has moved on since: the same update still opens none.
    jq --arg h "$(tip)" 'map(.state = "closed" | .headRefOid = $h)' "$PRS" >p && mv p "$PRS"
    git -C work switch -q main && echo z >work/other && commit "chore: moved on"
    before=$(tip)
    run FAKE_PIN="$(pin 7)" || failed "closed, main moved: the run failed"
    [ "$(tip)" = "$before" ] || failed "closed, main moved: the branch moved"
    pr 'map(.state) == ["closed", "closed"]' "closed, main moved: opened again"

    # A changed list longer than the 64 KiB pipe buffer still opens the pull request.
    run FAKE_PIN="$(pin 8)" FAKE_CHANGED="$(printf 'deploy/%0500d ' $(seq 1 200))" || failed "long changed list: the run failed"
    pr 'length == 3 and (.[0].body | contains("To read"))' "long changed list: no pull request"

    # No pull request, though the branch names this update (the last run ended before it opened one), and main moved on:
    # it is made again from main, not opened as it is.
    git -C origin.git update-ref -d refs/heads/$branch
    echo '[]' >"$PRS"
    if run FAKE_PIN="$(pin 8)" FAKE_CREATE_FAILS=1; then failed "no pull request: a failing gh must fail the run"; fi
    git -C work switch -q main && echo w >work/other && commit "chore: moved on again"
    before=$(tip)
    run FAKE_PIN="$(pin 8)" || failed "no pull request, main moved: the run failed"
    [ "$(tip)" != "$before" ] || failed "no pull request, main moved: the branch was not made again"
    [ "$(ahead)" = 1 ] && git -C origin.git merge-base --is-ancestor main $branch || failed "no pull request, main moved: not made from main"
    pr 'length == 1 and (.[0].body | contains("commit/0000000000000000000000000000000000000008"))' "no pull request, main moved: wrong pull request"

  ''
