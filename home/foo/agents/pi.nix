{
  config,
  lib,
  pkgs,
  pkgsUnstable,
  ...
}:
let
  models = {
    providers.openrouter.compat.openRouterRouting = {
      # gate out fp4/mxfp4/int4 endpoints of open-weight models
      quantizations = [
        "fp8"
        "bf16"
        "fp16"
        "unknown"
      ];

      only = [
        # official providers
        "openai"
        "azure"
        "anthropic"
        "amazon-bedrock"
        "claude-on-aws"
        "google-vertex"
        "google-ai-studio"
        "xai"

        # major providers
        "meta"
        "deepinfra"
        "together"
        "fireworks"
        "nebius"
        "coreweave"
        "cloudflare"
        "baseten"
        "parasail"
        "groq"
        "cerebras"
        "sambanova"
        "nvidia"
        "inference-net"

        # low-cost / experimental (429 / quantization risk)
        "particle-ai"
        "wafer"
        "primeintellect"
        "sail-research"
        "ionstream"
        "morph"
        "relace"
        "digitalocean"
        "cohere"
        "venice"
      ];
      sort = "price";
      require_parameters = true;
      allow_fallbacks = true;
    };
  };
in
{
  home.packages = [ pkgsUnstable.pi-coding-agent ];

  home.file.".pi/agent/models.json".text = builtins.toJSON models;

  programs.vscode.profiles.default = lib.mkIf config.programs.vscode.enable {
    extensions = [ pkgs.pi-vscode ];
    userSettings."pi-vscode.path" = "${pkgsUnstable.pi-coding-agent}/bin/pi";
  };
}
