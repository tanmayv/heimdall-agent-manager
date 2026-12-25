{
  description = "Heimdall Agent Manager";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    nixpkgs-darwin-x86.url = "github:NixOS/nixpkgs/nixpkgs-26.05-darwin";
    # crane: hermetic Rust builds for the ham-pty-host spike (PTYH-4). Follows
    # our nixpkgs so the Rust toolchain comes from the same pinned set.
    crane.url = "github:ipetkov/crane";
  };

  outputs = { self, nixpkgs, nixpkgs-darwin-x86, crane }:
    let
      systems = [ "x86_64-linux" "aarch64-linux" "x86_64-darwin" "aarch64-darwin" ];
      forAllSystems = nixpkgs.lib.genAttrs systems;
      pkgsFor = system:
        if system == "x86_64-darwin" then
          import nixpkgs-darwin-x86 {
            inherit system;
            config.allowDeprecatedx86_64Darwin = true;
          }
        else
          import nixpkgs { inherit system; };

      # Keep appVersion in sync with src/contracts/protocol.odin APP_VERSION.
      appVersion = "0.5.171";
      npmDepsHash = "sha256-LYQwi/MLe1ZBS+Q+xDR5YGHB3WJEFgv9vAGx3rXlv1o=";

      # Every Odin binary that links src/lib/httpc links the ONE libcurl pinned
      # in nix/libcurl-pin.json (built by nix/libcurl.nix). Nix-native packages
      # (below) link its shared library from the store; the release-* attrs
      # link it statically. -define:HAM_CURL_VERSION makes httpc.init() refuse
      # any other libcurl at startup.
      hamCurlFor = pkgs: import ./nix/libcurl.nix { inherit pkgs; inherit (pkgs) lib; };
      hamNatsFor = pkgs: import ./nix/nats.nix { inherit pkgs; };
      curlPinDefine = "-define:HAM_CURL_VERSION=${(nixpkgs.lib.importJSON ./nix/libcurl-pin.json).curl.version}";

      mkOdinPackage = pkgs: odin: name: srcDir: pkgs.stdenv.mkDerivation {
        pname = name;
        version = appVersion;
        src = ./.;
        nativeBuildInputs = [ odin ];
        buildInputs = [ (hamCurlFor pkgs).native.curl ];
        dontConfigure = true;
        dontInstall = true;
        buildPhase = ''
          runHook preBuild
          mkdir -p $out/bin
          # BT-6: regenerate the static-skills table from src/prompts/skills/ before
          # compiling any package that embeds the hub agent service (the golden test
          # imports it). Committed + regenerated-clean so local `odin build` also works.
          ${if name == "ham-bootstrap-golden-test" then "odin run tools/gen_static_skills -collection:odin_test=src -- src/prompts/skills src/contracts/agent_scaffold_skills_gen.odin" else ""}
          odin build ${srcDir} -collection:odin_test=src -define:HAM_APP_VERSION=${appVersion} ${curlPinDefine} -out:$out/bin/${name}
          ${if name == "ham-test-agent" then "ln -s ham-test-agent $out/bin/bc-test-agent" else ""}
          runHook postBuild
        '';
      };

      mkOdinPackageWithRuntime = pkgs: odin: name: srcDir: runtimeInputs: pkgs.stdenv.mkDerivation {
        pname = name;
        version = appVersion;
        src = ./.;
        nativeBuildInputs = [ odin pkgs.makeWrapper ];
        # runtimeInputs are PATH tools; a curl CLI there is passed as
        # pkgs.curl.bin so the nixpkgs libcurl never reaches the link line.
        buildInputs = runtimeInputs ++ [ (hamCurlFor pkgs).native.curl ] ++ pkgs.lib.optionals (name == "ham-hub") [ (hamNatsFor pkgs) ];
        dontConfigure = true;
        dontInstall = true;
        buildPhase = ''
          runHook preBuild
          mkdir -p $out/bin
          # BT-6/F11: regenerate the static-skills table from src/prompts/skills/
          # before the hub and bridge compiles so AGENT_SCAFFOLD_SKILLS can never
          # drift from the folder (the bridge writes these compiled copies).
          # Committed to the repo (reviewable) + regenerated here (verify-clean).
          ${if name == "ham-hub" || name == "ham-bridge" then "odin run tools/gen_static_skills -collection:odin_test=src -- src/prompts/skills src/contracts/agent_scaffold_skills_gen.odin" else ""}
          odin build ${srcDir} -collection:odin_test=src -define:HAM_APP_VERSION=${appVersion} ${curlPinDefine} -out:$out/bin/${name}
          wrapProgram $out/bin/${name} --prefix PATH : ${pkgs.lib.makeBinPath runtimeInputs}
          # Bundle the hub migrations SQL into the store output so the apps.hub
          # wrapper can inject an absolute --migrations-dir (NRX-1/NRX-4) and
          # `nix run .#hub` works from any CWD.
          ${if name == "ham-hub" then "mkdir -p $out/share/ham-hub && cp -r src/hub/repository/sqlite/migrations $out/share/ham-hub/migrations" else ""}
          ${if name == "ham-bridge" then "mkdir -p $out/share/heimdall && cp -r extensions $out/share/heimdall/extensions" else ""}
          ${if name == "ham-bridge" then "ln -s ${pkgs.openssl}/bin/openssl $out/bin/openssl" else ""}
          # SOCAT-1: socat is the default bridge->hub TLS transport (HAM_TLS_BACKEND);
          # openssl above stays for the s_client fallback + socat's OpenSSL engine.
          ${if name == "ham-bridge" then "ln -s ${pkgs.socat}/bin/socat $out/bin/socat" else ""}
          ${if name == "ham-test-agent" then "ln -s ham-test-agent $out/bin/bc-test-agent" else ""}
          runHook postBuild
        '';
      };

      mkOdinCtlPackage = pkgs: odin: pkgs.stdenv.mkDerivation {
        pname = "ham-ctl";
        version = appVersion;
        src = ./.;
        nativeBuildInputs = [ odin ];
        buildInputs = [ (hamCurlFor pkgs).native.curl ];
        dontConfigure = true;
        dontInstall = true;
        buildPhase = ''
          runHook preBuild
          mkdir -p $out/bin
          odin build src/ctl -collection:odin_test=src -define:HAM_APP_VERSION=${appVersion} ${curlPinDefine} -out:$out/bin/ham-ctl
          runHook postBuild
        '';
      };

      # REQ-INST-16: portable release binaries. The regular attrs above are
      # Nix-native (wrapProgram + nix-store runtime deps, ELF interpreter
      # under /nix/store) and CANNOT run on hosts without /nix/store -- which
      # is every machine the public tarballs target. The release workflow
      # used to build the regular attrs, which is how bin/ham-bridge shipped
      # as a 652-byte nix wrapper script. These release attrs build the same
      # sources for the tarball, with the pinned libcurl linked STATICALLY
      # (nix/libcurl.nix), so no host needs a libcurl at all:
      #   Linux (Odin): fully static musl ELF (-static -no-pie, no PT_INTERP,
      #     no NEEDED): libcurl.a + OpenSSL 3 + zlib + (bridge) sqlite from
      #     pkgsStatic, linked by the musl cc-wrapper (ODIN_CLANG_PATH; Odin
      #     hard-codes `-lpthread -lm -lc`, which musl's libc.a satisfies).
      #     Runs on any Linux kernel/distro (Alpine, old glibc). musl's resolver
      #     reads /etc/resolv.conf and /etc/hosts itself (no NSS). The CA store
      #     is probed at run time (src/lib/httpc/ca.odin) with Mozilla's bundle
      #     (nixpkgs cacert) embedded as the last resort.
      #   Darwin (Odin): libcurl.a + static OpenSSL 3 + zlib, Apple SecTrust
      #     verification; links only libSystem and system frameworks (the
      #     bridge's libsqlite3 is rewritten to /usr/lib by
      #     scripts/release/package-local-binary-tarball.sh).
      # Never wrapProgram and never stage nix-store runtime deps here.
      #
      # mkStaticLinuxOdin is shared with the termux bundle: `staticPkgs` is a
      # pkgsStatic set (native, or pkgsCross.<x>.pkgsStatic), `odinTarget` the
      # matching -target. HAM_LIBC_MUSL selects crashlog's unwinder backtrace
      # (musl has no execinfo).
      mkStaticLinuxOdin = { pkgs, odin, name, srcDir, staticPkgs, pnamePrefix, odinTarget ? null, extraDefines ? "" }:
        let
          curl = (hamCurlFor pkgs).linuxStatic staticPkgs;
          muslCc = staticPkgs.stdenv.cc;
          # sqlite's own test suite (make devtest) fails under the aarch64-musl
          # cross build; we only need the static library, so skip its checks.
          sqlite = staticPkgs.sqlite.overrideAttrs (_: { doCheck = false; });
          nats = hamNatsFor staticPkgs;
          libDirs = pkgs.lib.optionals (name == "ham-hub") [ "${nats}/lib" ] ++ curl.libDirs ++ pkgs.lib.optionals (name == "ham-bridge" || name == "ham-hub") [ "${pkgs.lib.getLib sqlite}/lib" ];
          # -z stack-size: musl's default thread stack is 128 KiB (glibc: 8 MiB).
          # Odin's core:thread asks for RLIMIT_STACK, but under `ulimit -s
          # unlimited` that request fails and musl's default applies -- to every
          # Odin thread and libcurl's resolver threads. musl raises its default
          # to PT_GNU_STACK's size (capped at 8 MiB), so record 8 MiB there.
        in
        pkgs.stdenv.mkDerivation {
          pname = "${pnamePrefix}${name}";
          version = appVersion;
          src = ./.;
          nativeBuildInputs = [ odin ];
          dontConfigure = true;
          dontInstall = true;
          dontPatchELF = true;
          dontStrip = true;
          passthru = { inherit curl; };
          buildPhase = ''
            runHook preBuild
            mkdir -p $out/bin
            ODIN_CLANG_PATH=${muslCc}/bin/${muslCc.targetPrefix}cc \
              odin build ${srcDir} ${pkgs.lib.optionalString (odinTarget != null) "-target:${odinTarget}"} -collection:odin_test=src \
              -define:HAM_APP_VERSION=${appVersion} ${curlPinDefine} -define:HAM_CURL_STATIC=true -define:HAM_LIBC_MUSL=true \
              -define:HAM_CA_BUNDLE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt ${extraDefines} \
              -out:$out/bin/${name} -extra-linker-flags:"-static -no-pie -Wl,-z,stack-size=8388608 ${pkgs.lib.concatMapStringsSep " " (d: "-L${d}") libDirs}"
            runHook postBuild
          '';
        };

      mkReleaseOdinPackage = pkgs: odin: name: srcDir:
        if pkgs.stdenv.hostPlatform.isLinux then
          mkStaticLinuxOdin {
            inherit pkgs odin name srcDir;
            staticPkgs = pkgs.pkgsStatic;
            pnamePrefix = "release-";
          }
        else
          let curl = (hamCurlFor pkgs).darwinStatic;
              nats = hamNatsFor pkgs;
          in pkgs.stdenv.mkDerivation {
            pname = "release-${name}";
            version = appVersion;
            src = ./.;
            nativeBuildInputs = [ odin ];
            buildInputs = pkgs.lib.optionals (name == "ham-bridge") [ pkgs.sqlite ] ++ pkgs.lib.optionals (name == "ham-hub") [ nats ];
            dontConfigure = true;
            dontInstall = true;
            dontStrip = true;
            passthru = { inherit curl; };
            # The -L dirs hold only .a archives and come before the SDK's
            # /usr/lib, so -lcurl -lssl -lcrypto -lz resolve statically.
            buildPhase = ''
              runHook preBuild
              mkdir -p $out/bin
              odin build ${srcDir} -collection:odin_test=src -define:HAM_APP_VERSION=${appVersion} ${curlPinDefine} -define:HAM_CURL_STATIC=true \
                -out:$out/bin/${name} -extra-linker-flags:"${pkgs.lib.concatMapStringsSep " " (d: "-L${d}") curl.libDirs}"
              runHook postBuild
            '';
          };

      # T12: the termux-arm64 bundle's Odin binaries. Android's app seccomp
      # allowlist is bionic-derived and SIGSYS-kills a process on syscalls bionic
      # never makes; static glibc calls set_robust_list unconditionally in
      # __libc_setup_tls (device trace, Android 15: execve, brk, brk,
      # set_tid_address, set_robust_list -> SIGSYS SYS_SECCOMP), so NO
      # glibc-static binary starts under Termux. musl registers no robust list at
      # start-up, uses clone (not clone3) and never calls rseq.
      # Built for linux_arm64 from either Linux host with the same static-musl
      # recipe (and pinned static libcurl) as the Linux release binaries.
      # HAM_RELEASE_TARGET=termux-arm64 (src/contracts/release_target.odin) makes
      # the bridge hello, Hub update catalog and `ham-bridge update` resolve the
      # termux bundle instead of linux-arm64 (REQ-T13-1). The Linux release
      # binaries are musl-static now too; the termux bundle stays separate for
      # that update-channel identity.
      mkTermuxOdinPackage = pkgs: odin: name: srcDir:
        mkStaticLinuxOdin {
          inherit pkgs odin name srcDir;
          staticPkgs = pkgs.pkgsCross.aarch64-multiplatform.pkgsStatic;
          pnamePrefix = "release-termux-";
          odinTarget = "linux_arm64";
          extraDefines = "-define:HAM_RELEASE_TARGET=termux-arm64";
        };

      # The web UI. The cloud bridge origins come from the UI BUILD, never from the hub
      # (src/ui/utils/remoteWorkerOrigin.ts), so a deployment sets them here:
      #   packages.<system>.heimdall.override {
      #     remoteWorkerOrigin = "https://<worker>.workers.dev"; # = the hub's HEIMDALL_REMOTE_WORKER_URL
      #     remoteHubOrigin = "https://hub.example.com";          # only when the Worker's HUB_URL is not the UI's own origin
      #   }
      # Empty (the default) leaves the variable unset: no Worker means no cloud bridge
      # Enable; no hub origin means the page's own. See deploy/cloudflare/README.md.
      mkOdinUiPackage = pkgs: pkgs.lib.makeOverridable ({ remoteWorkerOrigin ? "", remoteHubOrigin ? "" }:
        let
          lib = pkgs.lib;
          # Mirrors parseRemoteWorkerOrigin: an https origin (http only for loopback), no
          # path. The UI silently drops anything else, so fail the build instead.
          checkOrigin = name: value:
            lib.assertMsg (value == "" || builtins.match "https://[^/[:space:]?#@]+|http://(localhost|127\\.0\\.0\\.1)(:[0-9]{1,5})?" value != null)
              "heimdall: ${name} must be an https origin without a path (got '${value}')";
        in
        assert checkOrigin "remoteWorkerOrigin" remoteWorkerOrigin;
        assert checkOrigin "remoteHubOrigin" remoteHubOrigin;
        pkgs.buildNpmPackage ({
        pname = "heimdall";
        version = appVersion;
        src = ./.;
        inherit npmDepsHash;
        nativeBuildInputs = [ pkgs.makeWrapper ];
        npmBuildScript = "build";
        npmFlags = [ "--ignore-scripts" "--legacy-peer-deps" ];
        npmInstallFlags = [ "--ignore-scripts" "--legacy-peer-deps" ];
        installPhase = ''
          runHook preInstall
          mkdir -p $out/share/heimdall/{dist,electron-dist}
          cp -r dist/* $out/share/heimdall/dist/
          cp -r electron-dist/* $out/share/heimdall/electron-dist/
          mkdir -p $out/bin
          makeWrapper ${pkgs.electron}/bin/electron $out/bin/heimdall \
            --add-flags "$out/share/heimdall/electron-dist/main.cjs"
          runHook postInstall
        '';
      } // lib.optionalAttrs (remoteWorkerOrigin != "") { VITE_REMOTE_WORKER_ORIGIN = remoteWorkerOrigin; }
        // lib.optionalAttrs (remoteHubOrigin != "") { VITE_REMOTE_HUB_ORIGIN = remoteHubOrigin; })) { };

      mkNodeModules = pkgs: pkgs.buildNpmPackage {
        pname = "heimdall-node-modules";
        version = appVersion;
        src = ./.;
        inherit npmDepsHash;
        dontBuild = true;
        npmFlags = [ "--ignore-scripts" "--legacy-peer-deps" ];
        npmInstallFlags = [ "--ignore-scripts" "--legacy-peer-deps" ];
        installPhase = ''
          runHook preInstall
          mkdir -p $out
          cp -r node_modules $out/node_modules
          runHook postInstall
        '';
      };

      # PTYH-4: hermetic Rust build for tools/pty_host via crane. Kept fully
      # separate from the Odin targets. Uses the default rustc/cargo from the
      # pinned nixpkgs (no rustup, no network fetches at build time).
      mkPtyHost = pkgs:
        let
          craneLib = crane.mkLib pkgs;
          src = craneLib.cleanCargoSource ./tools/pty_host;
          commonArgs = {
            inherit src;
            strictDeps = true;
            # portable-pty / crossterm need no extra system libs on Linux; on
            # Darwin the default clang stdenv suffices. Keep buildInputs minimal.
            buildInputs = pkgs.lib.optionals pkgs.stdenv.isDarwin [ ];
          };
          cargoArtifacts = craneLib.buildDepsOnly commonArgs;
        in
        craneLib.buildPackage (commonArgs // {
          inherit cargoArtifacts;
          pname = "ham-pty-host";
          version = appVersion;
          doCheck = true;
          # Server/host tests bind unix sockets + spawn shells; run them serially
          # to avoid cross-test socket contention. Tests that need a POSIX shell
          # skip gracefully when one isn't on PATH (the nix sandbox has no
          # /bin/sh), so the suite stays green hermetically.
          cargoTestExtraArgs = "-- --test-threads=1";
        });

      # REQ-INST-16: release ham-pty-host. Linux cross-builds against musl via
      # crane (pkgsCross.*-musl) with +crt-static, yielding a static-PIE binary
      # with no loader at all -- cargo's link invocation is fully controllable,
      # which is what makes musl practical here where odin's hard-coded
      # -lc/-lm makes glibc-static the simpler path. Darwin keeps the plain
      # clang build; package-local-binary-tarball.sh rewrites its single nix
      # dylib (libiconv) to /usr/lib when staging the tarball.
      mkReleasePtyHost = pkgs:
        if pkgs.stdenv.hostPlatform.isDarwin then
          mkPtyHost pkgs
        else
          let
            crossPkgs =
              if pkgs.stdenv.hostPlatform.isAarch64 then
                pkgs.pkgsCross.aarch64-multiplatform-musl
              else
                pkgs.pkgsCross.musl64;
            craneLib = crane.mkLib crossPkgs;
            src = craneLib.cleanCargoSource ./tools/pty_host;
            rustTarget = crossPkgs.stdenv.hostPlatform.rust.rustcTarget;
            rustflagsEnv = "CARGO_TARGET_${pkgs.lib.toUpper (pkgs.lib.replaceStrings [ "-" ] [ "_" ] rustTarget)}_RUSTFLAGS";
            commonArgs = {
              inherit src;
              strictDeps = true;
            };
            cargoArtifacts = craneLib.buildDepsOnly (commonArgs // {
              pname = "ham-pty-host";
              version = appVersion;
              cargoToml = ./tools/pty_host/Cargo.toml;
            });
          in
          craneLib.buildPackage (commonArgs // {
            inherit cargoArtifacts;
            pname = "ham-pty-host";
            version = appVersion;
            # Cross-built: cargo cannot execute the foreign test binaries
            # without qemu; the native ham-pty-host attr keeps doCheck=true.
            doCheck = false;
          } // pkgs.lib.listToAttrs [
            (pkgs.lib.nameValuePair rustflagsEnv "-C target-feature=+crt-static")
          ]);

      mkOdin = pkgs:
        let
          # x86_64-darwin builds from nixpkgs-26.05-darwin (26.11 dropped it), whose
          # Odin (dev-2026-05) predates the core:crypto ecdsa/ecdh API the vault uses
          # (`private_key_public_bytes`, `curve`). Build that target's Odin from the
          # main nixpkgs recipe so every release target compiles with one compiler;
          # callPackage on the recipe keeps its patches matched to its source.
          baseOdin =
            if pkgs.stdenv.hostPlatform.system == "x86_64-darwin" then
              pkgs.callPackage "${nixpkgs}/pkgs/by-name/od/odin/package.nix" { }
            else
              pkgs.odin;
          fArgs = baseOdin.override.__functionArgs or {};
          llvmOdin =
            if fArgs ? llvmPackages then
              baseOdin.override { llvmPackages = pkgs.llvmPackages_21; }
            else if fArgs ? llvmPackages_18 then
              baseOdin.override { llvmPackages_18 = pkgs.llvmPackages_21; }
            else
              baseOdin;
          # One Odin everywhere: the tag pinned in ci/pins.json, which the
          # Nix-free CI jobs and the Windows builds also use
          # (scripts/ci/check-pins.sh). nixpkgs' recipe and patches, newer source.
          odinPin = (nixpkgs.lib.importJSON ./ci/pins.json).odin;
        in
        llvmOdin.overrideAttrs (old: {
          version = odinPin.tag;
          # system-raylib.patch no longer applies to the newer vendor/raylib, and
          # Heimdall links no raylib; the vendored copies are removed in postPatch.
          # Then Heimdall's own core: fixes, ci/pins.json odin.patches (also
          # applied by scripts/ci/install-odin.sh to the Nix-free CI toolchain).
          patches = builtins.filter
            (p: !(nixpkgs.lib.hasSuffix "system-raylib.patch" (toString p)))
            (old.patches or [ ])
          ++ map (p: ./. + "/${p}") (odinPin.patches or [ ]);
          # The recipe prebuilds vendor:cgltf/stb/miniaudio C sources with their
          # Makefiles; dev-2026-09 dropped the cgltf one. Heimdall imports no
          # vendor: package, so build each only where a Makefile still exists.
          installPhase = builtins.replaceStrings
            (map (v: "make -C \"$out/share/vendor/${v}/src/\"") [ "cgltf" "stb" "miniaudio" ])
            (map (v: "if [ -f \"$out/share/vendor/${v}/src/Makefile\" ]; then make -C \"$out/share/vendor/${v}/src/\"; fi") [ "cgltf" "stb" "miniaudio" ])
            old.installPhase;
          src = pkgs.fetchFromGitHub {
            owner = "odin-lang";
            repo = "Odin";
            tag = odinPin.tag;
            hash = odinPin.nix_src_hash;
          };
        });

      homeManagerModule = import ./nix/home-manager.nix { inherit self; };
    in
    {
      homeModules.default = homeManagerModule;
      homeManagerModules.default = homeManagerModule;

      packages = forAllSystems (system:
        let
          pkgs = pkgsFor system;
          # On current nixpkgs-unstable Darwin, pkgs.odin's default LLVM 18 path can
          # try to locally build compiler-rt against a newer Apple SDK/libc++ and fail.
          # Building Odin with LLVM 21 avoids that compiler-rt mismatch and stays on
          # nixpkgs-unstable.
          odin = mkOdin pkgs;
        in
        {
          # sqlite backs the hub repository. Outbound HTTPS (OIDC, Paddle, Loki,
          # Web Push) goes through src/lib/httpc, i.e. the linked libcurl, so the
          # hub needs no TLS helper binaries on PATH any more.
          ham-hub = mkOdinPackageWithRuntime pkgs odin "ham-hub" "src/hub" [ pkgs.sqlite ];
          ham-mcp-probe = mkOdinPackageWithRuntime pkgs odin "ham-mcp-probe" "src/mcp_probe" [ pkgs.sqlite ];
          # SOCAT-1: socat is the DEFAULT bridge->hub WebSocket (wss://) TLS
          # transport (HAM_TLS_BACKEND); openssl stays for the s_client fallback
          # and socat's OpenSSL engine. Outbound HTTPS uses the linked libcurl;
          # the curl CLI stays on the runtime PATH for the bridge's child processes.
          # ffmpeg encodes shared-browser recordings (`ham-ctl browser record`,
          # src/bridge/browser_record.odin); [bridge] video_encoder overrides it.
          ham-bridge = mkOdinPackageWithRuntime pkgs odin "ham-bridge" "src/bridge" [ pkgs.sqlite pkgs.curl.bin pkgs.openssl pkgs.socat pkgs.ffmpeg-headless ];
          ham-dev-proxy = mkOdinPackage pkgs odin "ham-dev-proxy" "src/dev_proxy";
          ham-ctl = mkOdinCtlPackage pkgs odin;
          ham-test-agent = mkOdinPackage pkgs odin "ham-test-agent" "src/test_agent";
          ham-task-store-repository-test = mkOdinPackageWithRuntime pkgs odin "ham-task-store-repository-test" "tests/task_store_repository_test" [ pkgs.sqlite ];
          # Web Push (WP-TEST-SERVER): the crypto vector test reproduces the RFC
          # 8291 Appendix A example; the repo test exercises the push_subscriptions
          # sqlite repo (needs sqlite for the migration run).
          ham-push-crypto-test = mkOdinPackage pkgs odin "ham-push-crypto-test" "tests/push_crypto_test";
          ham-push-repo-test = mkOdinPackageWithRuntime pkgs odin "ham-push-repo-test" "tests/push_repo_test" [ pkgs.sqlite ];
          # TC-API: unit-tests the project-grouped / per-project task-chains list
          # helpers (grouping, 5-preview cap, updated_at cursor pagination,
          # Unassigned bucket, wire serializer). Pure transport helpers — no sqlite.
          ham-taskchain-grouping-test = mkOdinPackage pkgs odin "ham-taskchain-grouping-test" "tests/taskchain_grouping_test";
          ham-bootstrap-golden-test = mkOdinPackage pkgs odin "ham-bootstrap-golden-test" "tests/hub_bootstrap_golden_test";
          ham-vcs-backend-test = mkOdinPackageWithRuntime pkgs odin "ham-vcs-backend-test" "tests/vcs_backend_test" [ pkgs.git pkgs.jujutsu ];
          # BUG-14 / REQ-MIGRATE-1: boots an EMPTY database to migration head on
          # both the embedded-constant path (what a packaged binary uses when
          # --migrations-dir is absent) and the on-disk path, and fails if the
          # two build different schemas. Pass the migrations dir as argv[1] to
          # enable the disk half from outside the repo root.
          ham-migration-bootstrap-test = mkOdinPackageWithRuntime pkgs odin "ham-migration-bootstrap-test" "tests/migration_bootstrap_test" [ pkgs.sqlite ];
          ham-pty-host = mkPtyHost pkgs;
          heimdall = mkOdinUiPackage pkgs;
          heimdall-node-modules = mkNodeModules pkgs;
          # REQ-INST-16: portable release attrs consumed by
          # scripts/release/package-local-binary-tarball.sh. Static on Linux,
          # clean load commands on Darwin; nothing references /nix/store.
          release-ham-hub = mkReleaseOdinPackage pkgs odin "ham-hub" "src/hub";
          release-ham-bridge = mkReleaseOdinPackage pkgs odin "ham-bridge" "src/bridge";
          release-ham-ctl = mkReleaseOdinPackage pkgs odin "ham-ctl" "src/ctl";
          release-ham-pty-host = mkReleasePtyHost pkgs;
          ham-embedding = import ./nix/ham-embedding.nix { inherit pkgs; version = appVersion; };
          # T15 (Phase 1, report §7): the launcher and supervisor ship in every
          # linux/darwin bundle (bin/ham-launcher, bin/ham-supervisor) but are NOT
          # the service entry point yet (Phase 2 switches the service to the
          # launcher). Same static recipe; no test defines.
          release-ham-launcher = mkReleaseOdinPackage pkgs odin "ham-launcher" "src/launcher";
          release-ham-supervisor = mkReleaseOdinPackage pkgs odin "ham-supervisor" "src/supervisor";
        } // pkgs.lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
          # T12: termux-arm64 bundle (musl-static Odin binaries; see
          # mkTermuxOdinPackage). Its pty host is release-ham-pty-host, already
          # musl-static, built on the aarch64-linux runner.
          release-termux-ham-bridge = mkTermuxOdinPackage pkgs odin "ham-bridge" "src/bridge";
          release-termux-ham-ctl = mkTermuxOdinPackage pkgs odin "ham-ctl" "src/ctl";
        } // pkgs.lib.optionalAttrs (system == "x86_64-linux") {
          copilot-acp = pkgs.callPackage ./nix/copilot-acp.nix { };
        } // {
          bc-test-agent = self.packages.${system}.ham-test-agent;
          default = self.packages.${system}.ham-hub;
        });

      nixosModules.heimdall-nats = import ./nix/nats-server.nix;

      # `nix flake check`: repository invariants that need no build.
      checks = forAllSystems (system:
        let pkgs = pkgsFor system;
        in {
          nats = pkgs.stdenv.mkDerivation {
            name = "check-nats-jetstream";
            src = ./.;
            nativeBuildInputs = [ (mkOdin pkgs) pkgs.nats-server pkgs.openssl ] ++ pkgs.lib.optionals pkgs.stdenv.hostPlatform.isLinux [ pkgs.valgrind ];
            buildInputs = [ (hamNatsFor pkgs) pkgs.openssl ];
            dontConfigure = true;
            dontInstall = true;
            buildPhase = ''
              mkdir -p $out/bin
              (
                ${pkgs.lib.optionalString pkgs.stdenv.hostPlatform.isLinux ''
                  # Keep file-backed fixtures off the host's shared disk without
                  # changing request deadlines. Scope cleanup to this subshell
                  # so stdenv retains its own EXIT trap.
                  nats_test_tmpdir=$(mktemp -d /dev/shm/heimdall-nats-check.XXXXXX) || {
                    echo "NATS check requires writable existing tmpfs at /dev/shm" >&2
                    exit 1
                  }
                  trap 'rm -rf -- "$nats_test_tmpdir"' EXIT
                  export TMPDIR="$nats_test_tmpdir"
                  available_bytes=$(df -B1 --output=avail "$TMPDIR" | tail -n 1 | tr -d '[:space:]')
                  case "$available_bytes" in
                    ""|*[!0-9]*) echo "Cannot determine NATS tmpfs capacity: $TMPDIR" >&2; exit 1 ;;
                  esac
                  if [ "$(stat -f -c %T "$TMPDIR")" != tmpfs ] ||
                     [ "$(stat -c %a "$TMPDIR")" != 700 ] ||
                     [ "$available_bytes" -lt 268435456 ]; then
                    echo "NATS check requires private tmpfs with at least 256 MiB free: $TMPDIR" >&2
                    exit 1
                  fi
                  echo "NATS fixture TMPDIR=$TMPDIR filesystem=tmpfs mode=700 available_bytes=$available_bytes"
                ''}
                odin test src/lib/nats -collection:odin_test=src -keep-executable -out:$out/bin/nats-tests
                ${pkgs.lib.optionalString pkgs.stdenv.hostPlatform.isLinux "valgrind --suppressions=src/lib/nats/valgrind.supp --leak-check=full --show-leak-kinds=definite,indirect,possible --errors-for-leak-kinds=definite,indirect --error-exitcode=99 $out/bin/nats-tests"}
              )
            '';
          };

          events-relay = pkgs.stdenv.mkDerivation {
            name = "check-events-relay";
            src = ./.;
            nativeBuildInputs = [ (mkOdin pkgs) pkgs.nats-server ] ++ pkgs.lib.optionals pkgs.stdenv.hostPlatform.isLinux [ pkgs.valgrind ];
            buildInputs = [ (hamNatsFor pkgs) pkgs.openssl pkgs.sqlite ];
            dontConfigure = true;
            dontInstall = true;
            buildPhase = ''
              mkdir -p $out/bin
              odin test src/hub/service/eventrelay -collection:odin_test=src -keep-executable -out:$out/bin/events-tests
              ${pkgs.lib.optionalString pkgs.stdenv.hostPlatform.isLinux "valgrind --suppressions=src/lib/nats/valgrind.supp --leak-check=full --show-leak-kinds=definite,indirect,possible --errors-for-leak-kinds=definite,indirect --error-exitcode=99 $out/bin/events-tests"}
              odin test src/hub/repository/sqlite -collection:odin_test=src -define:ODIN_TEST_NAMES=test_event_outbox_transactions -out:$out/bin/outbox-tests
            '';
          };
          actions-runtime = pkgs.stdenv.mkDerivation {
            name = "check-actions-runtime";
            TZDIR = "${pkgs.tzdata}/share/zoneinfo";
            src = ./.;
            nativeBuildInputs = [ (mkOdin pkgs) pkgs.nats-server ] ++ pkgs.lib.optionals pkgs.stdenv.hostPlatform.isLinux [ pkgs.valgrind ];
            buildInputs = [ (hamNatsFor pkgs) pkgs.openssl pkgs.sqlite ];
            dontConfigure = true;
            dontInstall = true;
            buildPhase = ''
              mkdir -p $out/bin
              odin test src/hub/service/actions -collection:odin_test=src -define:ODIN_TEST_THREADS=1 -keep-executable -out:$out/bin/actions-tests
              ${pkgs.lib.optionalString pkgs.stdenv.hostPlatform.isLinux "valgrind --suppressions=src/lib/nats/valgrind.supp --leak-check=full --show-leak-kinds=definite,indirect,possible --errors-for-leak-kinds=definite,indirect --error-exitcode=99 $out/bin/actions-tests"}
            '';
          };
          delivery-pipeline = pkgs.stdenv.mkDerivation {
            name = "check-delivery-pipeline";
            src = ./.;
            nativeBuildInputs = [ (mkOdin pkgs) pkgs.nats-server ] ++ pkgs.lib.optionals pkgs.stdenv.hostPlatform.isLinux [ pkgs.valgrind ];
            buildInputs = [ (hamNatsFor pkgs) pkgs.openssl pkgs.sqlite ];
            dontConfigure = true;
            dontInstall = true;
            buildPhase = ''
              mkdir -p $out/bin
              odin test src/hub/service/delivery -collection:odin_test=src -define:ODIN_TEST_THREADS=1 -keep-executable -out:$out/bin/delivery-tests
              ${pkgs.lib.optionalString pkgs.stdenv.hostPlatform.isLinux "valgrind --suppressions=src/lib/nats/valgrind.supp --leak-check=full --show-leak-kinds=definite,indirect,possible --errors-for-leak-kinds=definite,indirect --error-exitcode=99 $out/bin/delivery-tests"}
            '';
          };
          hub-requires-nats = pkgs.runCommand "check-hub-requires-nats" {} ''
            set +e
            env -u HEIMDALL_NATS_URL ${self.packages.${system}.release-ham-hub}/bin/ham-hub > startup.log 2>&1
            status=$?
            set -e
            cat startup.log
            test "$status" -eq 2
            grep -F -- "--nats-url / HEIMDALL_NATS_URL is required" startup.log
            touch $out
          '';
          # Only src/lib/httpc may touch libcurl; src/lib/http_client must not
          # come back; no hand-rolled HTTP clients over core:net.
          http-boundary = pkgs.runCommand "check-http-boundary" { nativeBuildInputs = [ pkgs.bash pkgs.gnugrep pkgs.coreutils ]; } ''
            bash ${./scripts/check-http-boundary.sh} ${./.}
            bash ${./scripts/check-http-boundary.sh} --self-test
            touch $out
          '';
          sqlite-boundary = pkgs.runCommand "check-sqlite-boundary" { nativeBuildInputs = [ pkgs.bash pkgs.gnugrep pkgs.coreutils pkgs.gawk ]; } ''
            bash ${./scripts/check-sqlite-boundary.sh} ${./.}
            bash ${./scripts/check-sqlite-boundary.sh} --self-test
            touch $out
          '';
          # Shared code must not branch on provider or transport names (G9,
          # docs/adding-a-provider.md); the self-test plants violations in a copy.
          provider-branches = pkgs.runCommand "check-provider-branches" { nativeBuildInputs = [ pkgs.bash pkgs.gnugrep pkgs.gnused pkgs.gawk pkgs.coreutils ]; } ''
            bash ${./scripts/check-provider-branches.sh} ${./.}
            bash ${./scripts/check-provider-branches.sh} --self-test ${./.}
            touch $out
          '';
        } // pkgs.lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
          nats-module = import ./nix/tests/nats-server.nix {
            inherit pkgs nixpkgs;
            module = self.nixosModules.heimdall-nats;
          };
        });

      apps = forAllSystems (system:
        let pkgs = pkgsFor system;
        in {
        # hub: wraps ham-hub so `nix run .#hub` works from any CWD. The ham-hub
        # package bundles its migrations under share/ham-hub/migrations; this
        # wrapper injects the absolute store path via --migrations-dir and
        # forwards all user args (e.g. `nix run .#hub -- --port 9000 --db x.db`).
        hub = {
          type = "app";
          program = "${(pkgs.writeShellScriptBin "ham-hub" ''
            #!/usr/bin/env bash
            set -euo pipefail
            HAM_HUB="${self.packages.${system}.ham-hub}/bin/ham-hub"
            MIGRATIONS="${self.packages.${system}.ham-hub}/share/ham-hub/migrations"
            exec "$HAM_HUB" --migrations-dir "$MIGRATIONS" "$@"
          '')}/bin/ham-hub";
        };
        bridge = {
          type = "app";
          program = "${(pkgs.writeShellScriptBin "ham-bridge" ''
            #!/usr/bin/env bash
            set -euo pipefail
            export HEIMDALL_HAM_PTY_HOST_BIN="${self.packages.${system}.ham-pty-host}/bin/ham-pty-host"
            export HEIMDALL_BRIDGE_PTY_HOST="true"
            export HEIMDALL_HAM_CTL_BIN="${self.packages.${system}.ham-ctl}/bin/ham-ctl"
            exec "${self.packages.${system}.ham-bridge}/bin/ham-bridge" "$@"
          '')}/bin/ham-bridge";
        };
        pty-host = {
          type = "app";
          program = "${self.packages.${system}.ham-pty-host}/bin/ham-pty-host";
        };
        dev-proxy = {
          type = "app";
          program = "${self.packages.${system}.ham-dev-proxy}/bin/ham-dev-proxy";
        };
        ctl = {
          type = "app";
          program = "${self.packages.${system}.ham-ctl}/bin/ham-ctl";
        };
        test-agent = {
          type = "app";
          program = "${self.packages.${system}.ham-test-agent}/bin/ham-test-agent";
        };
        heimdall = {
          type = "app";
          program = "${pkgs.writeShellScriptBin "heimdall" ''
            #!/usr/bin/env bash
            set -euo pipefail

            WATCH=0
            PORT=5173
            REST=()
            while [ "$#" -gt 0 ]; do
              case "$1" in
                --watch)
                  WATCH=1
                  shift
                  ;;
                --port)
                  if [ "$#" -lt 2 ]; then
                    echo "[heimdall] --port requires a value" >&2
                    exit 2
                  fi
                  PORT="$2"
                  shift 2
                  ;;
                --help|-h)
                  echo "Usage: nix run .#heimdall -- [--watch] [--port PORT] [electron args...]"
                  echo "  default: release build; Electron loads dist/index.html (no Vite watcher/HMR)"
                  echo "  --watch: run Vite dev server and launch Electron against it"
                  exit 0
                  ;;
                --)
                  shift
                  REST+=("$@")
                  break
                  ;;
                *)
                  REST+=("$1")
                  shift
                  ;;
              esac
            done

            echo "[heimdall] Checking for node_modules..."
            if [ ! -d "node_modules" ]; then
              echo "[heimdall] node_modules not found. Running npm install..."
              ${pkgs.nodejs}/bin/npm install
            fi

            if [ "$WATCH" -eq 0 ]; then
              echo "[heimdall] Building release UI (no Vite watcher/HMR)..."
              ${pkgs.nodejs}/bin/npm run build
              unset VITE_DEV_SERVER_URL
              echo "[heimdall] Launching Electron in release mode..."
              exec ${pkgs.electron}/bin/electron electron-dist/main.cjs "''${REST[@]}"
            fi

            echo "[heimdall] Building Electron TypeScript for watch mode..."
            ${pkgs.nodejs}/bin/npm run build:electron

            while ! (${pkgs.python3}/bin/python3 -c "import socket; s = socket.socket(); s.bind(('127.0.0.1', $PORT)); s.close()" 2>/dev/null); do
              PORT=$((PORT + 1))
            done

            echo "[heimdall] Starting Vite dev server on port $PORT (--watch mode)..."
            ${pkgs.nodejs}/bin/npx vite --host 127.0.0.1 --port "$PORT" &
            VITE_PID=$!
            cleanup() {
              echo "[heimdall] Cleaning up Vite dev server (PID: $VITE_PID)..."
              kill "$VITE_PID" 2>/dev/null || true
            }
            trap cleanup EXIT INT TERM

            echo "[heimdall] Waiting for Vite server at http://127.0.0.1:$PORT..."
            while ! ${pkgs.curl}/bin/curl -s "http://127.0.0.1:$PORT" > /dev/null 2>&1; do
              if ! kill -0 "$VITE_PID" 2>/dev/null; then
                echo "[heimdall] Vite server process died unexpectedly." >&2
                exit 1
              fi
              sleep 0.1
            done

            echo "[heimdall] Vite ready. Launching Electron in watch/dev mode..."
            export VITE_DEV_SERVER_URL="http://127.0.0.1:$PORT"
            exec ${pkgs.electron}/bin/electron electron-dist/main.cjs "''${REST[@]}"
          ''}/bin/heimdall";
        };
        heimdall-browser = {
          type = "app";
          program = "${pkgs.writeShellScriptBin "heimdall-browser" ''
            #!/usr/bin/env bash
            MODE="dev"
            PORT="5173"

            while [[ "$#" -gt 0 ]]; do
                case $1 in
                    --dev) MODE="dev"; shift ;;
                    --release) MODE="release"; shift ;;
                    --port) PORT="$2"; shift 2 ;;
                    *) echo "Unknown parameter passed: $1"; exit 1 ;;
                esac
            done

            echo "[heimdall] Starting Vite server ($MODE mode) on port $PORT..."
            if [ ! -d "node_modules" ]; then
              echo "[heimdall] node_modules not found. Copying from Nix store..."
              cp -r "${self.packages.${system}.heimdall-node-modules}/node_modules" node_modules
              chmod -R u+w node_modules
            fi

            if [ "$MODE" == "release" ]; then
              echo "[heimdall] Building for release..."
              ${pkgs.nodejs}/bin/npm run build
              ${pkgs.nodejs}/bin/npx vite preview --host 127.0.0.1 --port $PORT
            else
              ${pkgs.nodejs}/bin/npx vite --host 127.0.0.1 --port $PORT
            fi
          ''}/bin/heimdall-browser";
        };
        ham-ui-server = {
          type = "app";
          program = "${pkgs.writeShellScriptBin "ham-ui-server" ''
            #!/usr/bin/env bash
            PORT="5173"

            while [[ "$#" -gt 0 ]]; do
                case $1 in
                    --port) PORT="$2"; shift 2 ;;
                    *) echo "Unknown parameter passed: $1"; exit 1 ;;
                esac
            done

            echo "[ham-ui-server] Starting Vite production server on port $PORT..."
            if [ ! -d "node_modules" ]; then
              echo "[ham-ui-server] node_modules not found. Copying from Nix store..."
              cp -r "${self.packages.${system}.heimdall-node-modules}/node_modules" node_modules
              chmod -R u+w node_modules
            fi

            echo "[ham-ui-server] Building UI..."
            ${pkgs.nodejs}/bin/npm run build
            exec ${pkgs.nodejs}/bin/npx vite preview --host 127.0.0.1 --port "$PORT"
          ''}/bin/ham-ui-server";
        };
        default = self.apps.${system}.hub;
      });

      devShells = forAllSystems (system:
        let
          pkks = pkgsFor system;
          odin = mkOdin pkks;
          # nixpkgs' ols (dev-2026-06) no longer compiles with the pinned Odin
          # (dev-2026-09: AST and os.Error changes). ols dev-2026-10 builds with
          # it; dev-2026-08 does not (ast.Inline_Asm_Expr).
          ols = (pkks.ols.override { inherit odin; }).overrideAttrs (_: rec {
            version = "dev-2026-10";
            src = pkks.fetchFromGitHub {
              owner = "DanielGavin";
              repo = "ols";
              tag = version;
              hash = "sha256-tVg9g5aN4ovUElpDzTSLpTQUq3OEiYUaq3YO98ex8wA=";
            };
          });
          hamCurl = (hamCurlFor pkks).native.curl;
          hamNats = hamNatsFor pkks;
        in
        {
          default = pkks.mkShell {
            packages = [
              odin
              ols
              hamNats
              pkks.nats-server
              pkks.tmux
              # src/lib/httpc links the pinned libcurl (nix/libcurl.nix; its
              # curl CLI comes along). Only this libcurl may be on the link
              # path, so nixpkgs' curl is not in the shell. The TLS tests run
              # a throwaway openssl-generated CA behind a socat server.
              hamCurl.bin
              hamCurl.out
              hamCurl.dev
              pkks.openssl
              pkks.socat
              pkks.jq
              pkks.sqlite
              # PTYH-4: Rust toolchain for tools/pty_host so `nix develop` gives
              # cargo/rustc/clippy without rustup.
              pkks.cargo
              pkks.rustc
              pkks.rustfmt
              pkks.clippy
              pkks.rust-analyzer
            ];
          };
        });
    };
}
