# The carried patches in a directory: every *.patch there, to apply to an upstream source
# in name order. Each is its own store path, so a change elsewhere in this flake (the
# README) rebuilds nothing.
lib: dir:
map
  (
    name:
    builtins.path {
      path = dir + "/${name}";
      inherit name;
    }
  )
  (lib.sort lib.lessThan (lib.filter (lib.hasSuffix ".patch") (lib.attrNames (builtins.readDir dir))))
