# Path to the aigateway operator-intent flag, as a bare string.
#
# This lives in its own file because it has multiple readers that must agree:
#
#   1. systemd.services.aigateway   -- ConditionPathExists (hosts/cloudbox/configuration.nix)
#   2. systemd.services.aigateway-canary -- decides whether a down gateway is a
#      breakage or a legitimate opt-out (same file)
#   3. systemd.services.goose-serve ExecStart -- decides whether goose's Gemini
#      (GCP_VERTEX_GEMINI_HOST) points at :8789 (cfp -> agy-first / aigateway)
#      (hosts/cloudbox/configuration.nix)
#
# A copy-pasted string in multiple places is a silent drift hazard: the failure it
# produces is pointing at a gateway that is gated off, which nothing
# reports. One file, imported by readers, removes that class entirely.
#
# Changing this path requires migrating the live flag by hand -- a rebuild will
# happily gate the unit on a path that does not exist yet, and the first thing
# you would notice is the gateway not coming back after a reboot.
"/var/lib/aigateway/enabled"
