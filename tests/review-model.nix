# AUTOCRAFT_REVIEW_MODEL (patches/0002) in the built server: the model of every review
# prompt, and of no other. A review prompt that upstream adds on a model of its own fails
# here.
{
  pkgs,
  checks,
  self,
}:

let
  inherit (self.packages.${pkgs.stdenv.hostPlatform.system}) autocraft;
in
checks.script "review-model" { tools = [ autocraft.nodejs ]; } ''
  export AUTOCRAFT_SRC=${autocraft}/lib/autocraft/src
  node --no-warnings ${./review-model.mjs} > unset
  for model in opus sonnet haiku; do
    AUTOCRAFT_REVIEW_MODEL=$model node --no-warnings ${./review-model.mjs} $model unset
  done
''
