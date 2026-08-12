{
  description = "binp-age-sealed-env — age-encrypted env vault, sealed/unsealed with Bun + age";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";
  };

  outputs =
    {
      self,
      nixpkgs,
      flake-utils,
    }:
    # The overlay is system-independent, so it sits outside eachDefaultSystem:
    # a NixOS or home-manager config adds this flake's overlay and then reaches
    # `pkgs.ensure-env` from `environment.systemPackages` — the installation path
    # that replaces "check the repo out and put its scripts on $PATH".
    {
      overlays.default = final: _prev: {
        ensure-env = final.callPackage ./nix/ensure-env.nix { };
      };
    }
    // flake-utils.lib.eachDefaultSystem (
      system:
      let
        pkgs = nixpkgs.legacyPackages.${system};

        # Everything the seal/unseal/demo scripts need at runtime:
        #   - bun     runs the TypeScript entry points directly
        #   - age     the encryption tool the scripts shell out to
        #   - openssh provides the SSH keys used as age identities
        #   - git     used by the wrapper below to find the project root
        runtimeInputs = [
          pkgs.bun
          pkgs.age
          pkgs.openssh
          pkgs.git
        ];

        # The seal/unseal scripts read and write the working tree's secrets/
        # directory (they resolve paths relative to their own location, per
        # ADR-0011), so they must run against the developer's CHECKOUT — not the
        # read-only copy Nix would otherwise place in the store. The wrapper
        # locates the project root from the current directory (git toplevel,
        # falling back to $PWD) and runs the in-tree script there, with bun and
        # age put on PATH.
        mkVaultApp =
          { name, scriptRelativePath }:
          let
            program = pkgs.writeShellApplication {
              inherit name runtimeInputs;
              text = ''
                projectRoot="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
                scriptPath="$projectRoot/${scriptRelativePath}"
                if [ ! -f "$scriptPath" ]; then
                  echo "${name}: cannot find $scriptPath — run this from inside the binp-age-sealed-env checkout." >&2
                  exit 1
                fi
                exec bun run "$scriptPath" "$@"
              '';
            };
          in
          {
            type = "app";
            program = "${program}/bin/${name}";
          };
        # The `ensure-env` CLI, built by Nix rather than shipped as a repo
        # script: `age` is pinned by the derivation and the result is a
        # self-contained store path, so it needs neither Bun nor a checkout to
        # run. See nix/ensure-env.nix for the contract it keeps.
        ensure-env = pkgs.callPackage ./nix/ensure-env.nix { };
      in
      {
        packages = {
          inherit ensure-env;
          default = ensure-env;
        };

        apps = {
          seal = mkVaultApp {
            name = "seal";
            scriptRelativePath = "scripts/secrets-seal.ts";
          };
          unseal = mkVaultApp {
            name = "unseal";
            scriptRelativePath = "scripts/secrets-unseal.ts";
          };
          demo = mkVaultApp {
            name = "demo";
            scriptRelativePath = "src/demo.ts";
          };
          ensure-env = {
            type = "app";
            program = "${ensure-env}/bin/ensure-env";
          };
          default = self.apps.${system}.seal;
        };

        devShells.default = pkgs.mkShell {
          packages = runtimeInputs ++ [ ensure-env ];
        };
      }
    );
}
