{
  description = "Restore a Vaultwarden vault from a restic backup into a throwaway local copy";

  # The restore environment must be at least as new as the server whose backups it reads
  # (Vaultwarden and restic read older data, not newer): move the lock before the server.
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs =
    { self, nixpkgs }:
    let
      # The tool runs on Linux, in a container (README.md); the checks run everywhere.
      linux = [
        "x86_64-linux"
        "aarch64-linux"
      ];
      all = linux ++ [
        "aarch64-darwin"
        "x86_64-darwin"
      ];
      forSystems = systems: f: nixpkgs.lib.genAttrs systems (s: f nixpkgs.legacyPackages.${s});
      version = self.shortRev or self.dirtyShortRev or "unknown";
    in
    {
      packages = forSystems linux (pkgs: rec {
        # ssh runs it without a shell or a tty and takes the first line as the password.
        askpass = pkgs.writeShellApplication {
          name = "vwr-askpass";
          text = ''printf '%s\n' "$VWR_SFTP_PASS"'';
        };
        default = pkgs.writeShellApplication {
          name = "vaultwarden-restore";
          runtimeInputs = with pkgs; [
            age
            bashInteractive
            bitwarden-cli
            coreutils
            curl
            findutils
            gawk
            git
            gnused
            jq
            openssh
            openssl
            restic
            sqlite
            vaultwarden
          ];
          text = ''
            VWR_VERSION=${version}
            VWR_WEBVAULT=${pkgs.vaultwarden.webvault}/share/vaultwarden/vault
            VWR_ASKPASS=${askpass}/bin/vwr-askpass
          ''
          + builtins.readFile ./lib.sh
          + builtins.readFile ./main.sh;
        };
      });

      checks = forSystems all (pkgs: {
        parse = pkgs.runCommand "vaultwarden-restore-parse-test" { nativeBuildInputs = [ pkgs.jq ]; } ''
          ${pkgs.bash}/bin/bash ${./tests/parse-test.sh} ${./lib.sh}
          touch $out
        '';
        shellcheck = pkgs.runCommand "vaultwarden-restore-shellcheck" { } ''
          # The values flake.nix prepends to the package.
          printf 'VWR_VERSION=x VWR_WEBVAULT=x VWR_ASKPASS=x\n' > all.sh
          cat ${./lib.sh} ${./main.sh} >> all.sh
          ${pkgs.shellcheck}/bin/shellcheck --shell=bash --external-sources all.sh ${./tests/parse-test.sh}
          touch $out
        '';
      });

      formatter = forSystems all (pkgs: pkgs.nixfmt);
    };
}
