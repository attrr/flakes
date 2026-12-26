# NixOS Flakes Rules

## Context variables (`ctx`)

- `ctx` lives in the `./ctx` git submodule (private repo `attrr/ctx`). This repo is PUBLIC.
- Schema: `ctx/modules/perhost/` (per host, including unified `services.exitnode` for `vless`/`hysteria2`/`shadowsocks` + `egress.{type,dns,usque,wireguard}`), `ctx/modules/perhome/` (per home user), `ctx/modules/shared/` (`base`, `credentials`, `vars`), and `ctx/modules/cluster/` (registry, global). Data: `ctx/hosts/<hostname>/`, `ctx/home/<user>/`, `ctx/common/`.
- **Data ownership layering**: Machine-generated drifting facts live in `facts.json` (merged at `lib.mkOverride 900`); human overrides live in `default.nix` (normal priority 100, never touched by automation). Never generate or regex-patch `.nix` manifests from scripts.
- `flake.nix` imports `ctx/flake.nix` and adds `ctx.nixosModules.<hostname>` (or `ctx.homeModules.<user>` for Home Manager), which both inject `ctx`, `registry`, and `global` as module args (never exposing raw `hosts` to `flakes`). `ctx` prepares thin pure-data views; `flakes` handles OS/HM-specific config mapping and derivations. Trust boundaries are unidirectional (`hosts` never read or receive shares from `home`).
- NEVER copy values from `ctx` (private domains, internal URLs, IPs, ports, hostnames, keys, secret names) into files outside `ctx/`, `.gitmodules`, or **commit messages**. Reference them through `ctx.*` instead. Even if local `origin` / `submodule.ctx.url` points to a private forge, `flakes` is mirrored publicly to GitHub — keep `.gitmodules` on the public URL and ensure every `flakes` commit message is safe for public visibility.
- Secrets are sops-encrypted files under `ctx/vars/` (made by `vars`); never decrypt them or write plaintext secrets.
- New secrets are declared under `vars` in ctx and materialized with `nix run ./ctx -- generate` (or `vars generate` in devShell; see `ctx/README.md`). `vars` (from `_module.args.vars`) is internal to `ctx` (`vars` and `providers` are stripped from exported modules): bind `vars.<name>.<file>` onto typed domain/host options inside `ctx` and consume those options from `flakes`. Check consistency with `nix run ./ctx -- check`; `-- types` lists built-in generator types.
- Nix only sees files tracked by git: `git -C ctx add` any new file under `ctx/`.
