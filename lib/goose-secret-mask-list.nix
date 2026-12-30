# The list goose reads through GOOSE_SECRET_MASK_LIST: one `NAME PATH` line per
# credential. goose replaces those values in tool output, so a command that
# prints one by accident does not put it in a transcript. Commands still get the
# real value. See docs/runbooks/goose-secret-mask.md.
#
# Every sops secret that `user` can read is listed unless it is named in
# `identifiers`, so a new secret is covered without anyone remembering to.
# Identifiers are values that turn up in ordinary output (ids, addresses);
# hiding them would only confuse.
#
# `canary` is a path to a made-up value, listed so that masking can be tested
# without printing a real one.
{ lib, secrets, user, identifiers, canary }:

let
  unknown = lib.subtractLists (lib.attrNames secrets) identifiers;
  listed = lib.filterAttrs (name: s: s.owner == user && !(lib.elem name identifiers)) secrets;
in
assert lib.assertMsg (unknown == [ ])
  "goose-secret-mask-list: not a sops secret: ${lib.concatStringsSep ", " unknown}";
"mask_canary ${canary}\n"
+ lib.concatStrings (lib.mapAttrsToList (name: s: "${name} ${s.path}\n") listed)
