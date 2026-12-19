# The carried patches: every patches/*.patch, applied to the upstream source in name order.
# Each is its own store path, so a change elsewhere in this flake (the README) rebuilds
# nothing.
lib:
map
  (
    name:
    builtins.path {
      path = ../patches + "/${name}";
      inherit name;
    }
  )
  (
    lib.sort lib.lessThan (
      lib.filter (lib.hasSuffix ".patch") (lib.attrNames (builtins.readDir ../patches))
    )
  )
