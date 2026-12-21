{
  description = "freebuff2 0.1.0 published binaries and development files (e8f21ee4eb05)";
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  outputs = { self, nixpkgs }:
    let
      systems = [ "x86_64-linux" ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems (system: f system nixpkgs.legacyPackages.${system});
    in {
      packages = forAllSystems (system: pkgs: {
        ipfs-public = import ./ipfs-public.nix { inherit pkgs; };
        ipfs-core-wasm = import ./ipfs-core-wasm.nix { inherit pkgs; };
        zos-ipfs-public = import ./zos-ipfs-public.nix { inherit pkgs; };
        freebuff2-chat-client = import ./freebuff2-chat-client.nix { inherit pkgs; };
        freebuff2-source = import ./freebuff2-source.nix { inherit pkgs; };
        freebuff2-git-bundle = import ./freebuff2-git-bundle.nix { inherit pkgs; };
        default = import ./ipfs-public.nix { inherit pkgs; };
      });
      apps = forAllSystems (system: pkgs: {
        ipfs-public = { type = "app"; program = "${self.packages.${system}.ipfs-public}/bin/ipfs-public"; };
        default = self.apps.${system}.ipfs-public;
      });
      devShells = forAllSystems (system: pkgs: {
        default = pkgs.mkShell {
          packages = [
            (import ./ipfs-public.nix { inherit pkgs; })
            (import ./freebuff2-source.nix { inherit pkgs; })
          ];
        };
      });
    };
}
