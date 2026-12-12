{ lib, buildGoModule }:

buildGoModule {
  pname = "whatsapp-mcp";
  version = "0.1.0";

  src = ./src;

  vendorHash = "sha256-892avusGhANwpN8fHlFyAlsQDuEsBtPSxaPR8Bcg97I=";

  subPackages = [ "cmd/whatsapp-mcp" ];

  # subPackages narrows the default checkPhase to cmd/whatsapp-mcp only;
  # explicitly run the full unit test suite across all internal packages.
  checkPhase = ''
    runHook preCheck
    go test -v ./...
    runHook postCheck
  '';

  ldflags = [ "-s" "-w" ];

  meta = {
    description = "Single-contact scoped WhatsApp MCP server on whatsmeow";
    license = lib.licenses.mit;
    mainProgram = "whatsapp-mcp";
  };
}
