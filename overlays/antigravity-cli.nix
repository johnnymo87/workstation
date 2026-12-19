# antigravity-cli >= 1.6.1 overlay.
#
# Bump antigravity-cli from 1.5.13 to 1.6.1. Version 1.5.13 does not list
# gemini-helium in `agy models` even though businessaicode.googleapis.com serves
# gemini-helium-{low,medium,high,xhigh}. Upstream antigravity-cli 1.6.1 lists
# all 4 gemini-helium effort tiers.
#
# The override retires itself: once nixpkgs brings a recipe at or past
# minVersion, that recipe is used as-is. Drop this overlay once nixpkgs ships
# antigravity-cli >= minVersion.
final: prev:
let
  minVersion = "1.6.1";
  buildId = "5833254750781440";
  wholeVersion = "${minVersion}-${buildId}";

  sourceData = {
    x86_64-linux = prev.fetchurl {
      url = "https://storage.googleapis.com/antigravity-public/antigravity-cli/${wholeVersion}/linux-x64/cli_linux_x64.tar.gz";
      hash = "sha256-dz1+a9zUjV1SLgn/oQC1bTJHqV1XD0Gtcv5M5N0vljs=";
    };
    aarch64-linux = prev.fetchurl {
      url = "https://storage.googleapis.com/antigravity-public/antigravity-cli/${wholeVersion}/linux-arm/cli_linux_arm64.tar.gz";
      hash = "sha256-ylB1redWA1wRHE56lDh+KKpR0H4uun883r1EoBrolao=";
    };
    aarch64-darwin = prev.fetchurl {
      url = "https://storage.googleapis.com/antigravity-public/antigravity-cli/${wholeVersion}/darwin-arm/cli_mac_arm64.tar.gz";
      hash = "sha256-kwi79gamUah7zjqlVMKarU9OP3zsOvDBsQmadEbfzK8=";
    };
  };
in
{
  antigravity-cli =
    if prev.lib.versionAtLeast prev.antigravity-cli.version minVersion
    then prev.antigravity-cli
    else
      prev.antigravity-cli.overrideAttrs (_: {
        version = minVersion;
        src =
          sourceData.${prev.stdenv.hostPlatform.system}
          or (throw "Unsupported system: ${prev.stdenv.hostPlatform.system}");
        passthru = (prev.antigravity-cli.passthru or { }) // {
          inherit wholeVersion;
        };
      });
}
