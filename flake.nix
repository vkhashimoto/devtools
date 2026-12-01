{
  description = "devtools.el: Postgres databases and HTTP APIs inside Emacs";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs =
    { self, nixpkgs }:
    let
      inherit (nixpkgs) lib;
      forAllSystems =
        f:
        lib.genAttrs [ "x86_64-linux" "aarch64-linux" "x86_64-darwin" "aarch64-darwin" ] (
          system: f nixpkgs.legacyPackages.${system}
        );

      # Every devtools*.el at the top, so a new module needs no edit here.
      elispFiles = map (name: ./. + "/${name}") (
        lib.filter (name: lib.hasPrefix "devtools" name && lib.hasSuffix ".el" name) (
          lib.attrNames (builtins.readDir ./.)
        )
      );

      src = lib.fileset.toSource {
        root = ./.;
        fileset = lib.fileset.unions (
          elispFiles
          ++ [
            ./examples
            ./scripts
            ./test
            ./run-tests.sh
          ]
        );
      };

      version = "0.0.4";

      # Elisp dependencies, shared by the package and the tests.
      elispDeps = epkgs: [ epkgs.transient ];

      # The tests also try expand-region, which devtools supports when it
      # is installed.
      testElispDeps = epkgs: elispDeps epkgs ++ [ epkgs.expand-region ];

      mkDevtools =
        epkgs:
        epkgs.trivialBuild {
          pname = "devtools";
          inherit version src;
          packageRequires = elispDeps epkgs;
        };

      # devtools-server, which Emacs starts to run queries and send requests.
      # Its tests that need Postgres skip here; checks.server runs them.
      mkServer =
        pkgs:
        pkgs.buildGoModule {
          pname = "devtools-server";
          inherit version;
          src = ./server;
          # Update when server/go.mod changes: a wrong hash fails the build
          # and prints the right one.
          vendorHash = "sha256-9lMQHbaI8xx6FanfHc7NlOEjdshJ58D8d4Xw8f6A8EU=";
          meta.mainProgram = "devtools-server";
        };
    in
    {
      # emacsPackages.devtools, built against the consumer's Emacs, and
      # devtools-server.
      overlays.default = final: prev: {
        devtools-server = mkServer final;
        emacsPackagesFor =
          emacs:
          (prev.emacsPackagesFor emacs).overrideScope (efinal: eprev: { devtools = mkDevtools efinal; });
      };

      packages = forAllSystems (pkgs: {
        default = mkDevtools pkgs.emacsPackages;
        devtools-server = mkServer pkgs;
      });

      # psql and the demo database server, and Go for server/ (its
      # dependencies come from go.mod, so it also builds without Nix).
      devShells = forAllSystems (pkgs: {
        default = pkgs.mkShell {
          packages = [
            pkgs.postgresql
            pkgs.go
            # sops and its keys, for the sops tests.
            pkgs.sops
            pkgs.age
            pkgs.gnupg
          ];
        };
      });

      # Byte-compile and run every test, Postgres ones included: the Emacs
      # tests with devtools-server, and the server's own.
      checks = forAllSystems (
        pkgs:
        let
          server = mkServer pkgs;
        in
        {
          default =
            pkgs.runCommand "devtools-tests"
              {
                nativeBuildInputs = [
                  (pkgs.emacs.pkgs.withPackages testElispDeps)
                  pkgs.postgresql
                  server
                  pkgs.sops
                  pkgs.age
                  pkgs.gnupg
                ];
              }
              ''
                export HOME=$TMPDIR
                cp -r ${src} src && chmod -R u+w src && cd src
                bash scripts/demo-db.sh start
                trap 'bash scripts/demo-db.sh stop' EXIT
                DEVTOOLS_PG_PORT=54329 bash run-tests.sh
                touch $out
              '';

          server = server.overrideAttrs (old: {
            nativeCheckInputs = (old.nativeCheckInputs or [ ]) ++ [ pkgs.postgresql ];
            preCheck = ''
              export HOME=$TMPDIR
              bash ${./scripts/demo-db.sh} start
              export DEVTOOLS_PG_PORT=54329
            ''
            + (old.preCheck or "");
            postCheck = ''
              bash ${./scripts/demo-db.sh} stop
            '';
          });
        }
      );
    };
}
