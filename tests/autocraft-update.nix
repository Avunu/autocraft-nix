# Runs autocraft-update against a fake GitHub and a fake nix, on copies of this repository's own
# flake.nix and flake.lock: only a commit that was main and passed its checks is taken, the pin
# moves in both files, and a refusal leaves them as they were.
{
  pkgs,
  checks,
  self,
}:

let
  # What upstream's main was pushed to is $PUSHED, newest first, by digit: commit 7 is "777…".
  # $BAD maps a commit to the conclusion of one of its checks.
  fakeCurl = pkgs.writeShellScriptBin "curl" ''
    for url in "$@"; do :; done
    path=''${url#https://api.github.com/repos/storytold/autocraft/}
    case $path in
      "actions/runs?branch=main&event=push"*)
        # Two workflows ran on each.
        for c in $PUSHED; do printf "%040d\n%040d\n" 0 0 | tr 0 "$c"; done |
          jq -Rn '{workflow_runs: [inputs | {head_sha: .}]}' ;;
      commits/*/check-runs*)
        c=''${path#commits/}
        bad=$(jq -r --arg c "''${c:0:1}" '.[$c] // "success"' <<<"''${BAD:-{\}}")
        jq -n --arg bad "$bad" '
          [{conclusion: "success"}, {conclusion: "skipped"}, {conclusion: (if $bad == "running" then null else $bad end)}]
          | if $bad == "none" then [] else . end | {total_count: length, check_runs: .}' ;;
      compare/*) echo "{\"status\":\"''${COMPARE:-ahead}\"}" ;;
      commits/*) c=''${path#commits/}; printf '{"sha":"%s"}' "$(printf '%040d' 0 | tr 0 "''${c:0:1}")" ;;
      *) echo "fake curl: unexpected $url" >&2; exit 1 ;;
    esac
  '';
  fakeNix = pkgs.writeShellScriptBin "nix" ''
    shift 2 # --extra-experimental-features …
    case "$1 $2" in
      "flake prefetch")
        rev=''${3##*/}
        tree=$TMPDIR/new; case $rev in 7* | 8*) ;; *) tree=$TMPDIR/old ;; esac
        echo "{\"storePath\":\"$tree\"}" ;;
      "flake lock")
        [ -z "''${LOCK_FAILS:-}" ] || exit 1
        rev=$(sed -nE 's|.*github:storytold/autocraft/([0-9a-f]{40}).*|\1|p' "$3/flake.nix")
        jq --arg r "$rev" '.nodes[.nodes.root.inputs.autocraft].locked.rev = $r' "$3/flake.lock" >"$TMPDIR/lock"
        cat "$TMPDIR/lock" >"$3/flake.lock" ;;
      *) echo "fake nix: unexpected $*" >&2; exit 1 ;;
    esac
  '';
  update = self.packages.${pkgs.stdenv.hostPlatform.system}.autocraft-update.override {
    curl = fakeCurl;
    nix = fakeNix;
  };
in
checks.script "autocraft-update"
  {
    tools = [
      update
      pkgs.jq
    ];
  }
  ''
    failed() { echo "FAILED: $*"; exit 1; }
    sha() { printf '%040d' 0 | tr 0 "$1"; }
    mkdir -p old/deploy new/deploy
    printf 'a\nb\nc\n' | tee old/code >new/code
    echo 1 >old/deploy/run; echo 2 >new/deploy/run; echo 1 >old/deploy/gone
    echo 1 | tee old/deploy/same >new/deploy/same; echo 1 >old/README; echo 2 >new/README

    # patch <file> <line it expects>
    patch_of() { printf -- '--- a/code\n+++ b/code\n@@ -1,3 +1,3 @@\n a\n-%s\n+B\n c\n' "$2" >"repo/patches/$1"; }
    fresh() {
      rm -rf repo before
      mkdir -p repo/patches
      cp ${../flake.nix} repo/flake.nix
      cp ${../flake.lock} repo/flake.lock
      chmod -R u+w repo
      patch_of 0001-x.patch b
      cp -r repo before
    }
    unchanged() { diff -r before repo || failed "$1: files changed"; }
    # moved <commit> <why>: both files name it, and nothing else in flake.nix moved.
    moved() {
      grep -qF "\"github:storytold/autocraft/$1\"" repo/flake.nix || failed "$2: flake.nix is not at $1"
      [ "$(jq -r '.nodes[.nodes.root.inputs.autocraft].locked.rev' repo/flake.lock)" = "$1" ] || failed "$2: flake.lock is not at $1"
      [ "$(diff before/flake.nix repo/flake.nix | grep -c '^>')" = 1 ] || failed "$2: more than the pin changed"
    }
    run() { env "$@" autocraft-update --flake-dir repo --report report autocraft; }

    fresh
    run PUSHED="8 7"
    moved "$(sha 8)" newest
    jq -e '.patches == "" and .changed == ["deploy/gone", "deploy/run"] and .to == "'"$(sha 8)"'"' report || failed "newest: the report"
    before=$(cat repo/flake.nix)
    run PUSHED="8 7" | grep -q "nothing newer" || failed "a second run must do nothing"
    [ "$(cat repo/flake.nix)" = "$before" ] || failed "a second run changed the pin"

    # A commit whose checks failed, were cancelled, still run or never ran is passed over.
    for bad in failure cancelled running none; do
      fresh
      run PUSHED="8 7" BAD="{\"8\":\"$bad\"}"
      moved "$(sha 7)" "$bad"
    done
    fresh
    run PUSHED="8 7" BAD='{"8":"failure","7":"failure"}'
    unchanged "none passed"
    run PUSHED="8" COMPARE=behind
    unchanged behind
    if run PUSHED="8" COMPARE=diverged; then failed "a rewritten main must be refused"; fi
    unchanged diverged
    autocraft-update --flake-dir repo --dry-run autocraft 777
    unchanged "dry run"

    # A named commit is taken without its checks.
    BAD='{"7":"failure"}' autocraft-update --flake-dir repo autocraft 777
    moved "$(sha 7)" named

    # A patch that does not apply: refused by hand, reported in CI. One that applies is not named.
    fresh
    patch_of 0002-y.patch gone
    rm -r before; cp -r repo before
    if PUSHED=8 autocraft-update --flake-dir repo autocraft; then failed "a failing patch must be refused"; fi
    unchanged patch
    run PUSHED=8
    moved "$(sha 8)" "patch, reported"
    jq -e '.patches | contains("0002-y.patch:") and (contains("0001-x") | not)' report || failed "patch: the report"

    fresh
    if run PUSHED=8 LOCK_FAILS=1; then failed "a failed lock must fail"; fi
    unchanged "failed lock"
    if autocraft-update --flake-dir repo nixpkgs; then failed "another input must be refused"; fi
    unchanged "another input"
  ''
