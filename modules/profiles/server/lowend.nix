{
  config,
  lib,
  ...
}:
let
  cfg = config.infra.server;
in
{
  options.infra.server.lowend = lib.mkEnableOption "low-memory server tuning";

  config = lib.mkIf cfg.lowend (
    lib.mkMerge [
      {
        services.tailscale.lowMemory = lib.mkDefault true;
      }

      (lib.mkIf (!config.boot.isContainer) {
        zramSwap.memoryPercent = lib.mkDefault 100;

        boot.kernel.sysctl = {
          # Pair page-cluster=0 with high swappiness; default readahead amplifies zram swaps
          "vm.page-cluster" = lib.mkDefault 0;
          "vm.swappiness" = lib.mkDefault 180;
          # Paired with transparent_hugepage=never to stop idle kcompactd scans and watermark boosts
          "vm.compaction_proactiveness" = lib.mkDefault 0;
          "vm.watermark_boost_factor" = lib.mkDefault 0;
        };

        boot.kernelParams = [
          "transparent_hugepage=never"
          # sysctl. prefix required; bare mem_profiling=never is ignored by the kernel
          "sysctl.vm.mem_profiling=never"
          "kfence.sample_interval=0"
          "audit=0"
        ];

        boot.blacklistedKernelModules = [
          "cfg80211"
          "kvm"
          "kvm_amd"
          "kvm_intel"
          "snd_intel8x0"
          "snd_hda_intel"
          "snd_pcsp"
          "pcspkr"
          "floppy"
          "psmouse"
          "joydev"
        ];
      })
    ]
  );
}
