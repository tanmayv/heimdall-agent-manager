{ pkgs, version }:
let
  inherit (pkgs) lib;
  host = pkgs.stdenv.hostPlatform;
  linux = host.isLinux;
  dispatch = linux && host.isx86_64;
  target = if linux then pkgs.pkgsStatic else pkgs;
  openssl = if linux then target.openssl else (pkgs.openssl.override { static = true; });

  # llama.cpp b6620. The release recipe never clones a moving tag or enables
  # the upstream network, plugin, GPU, or host-native build paths.
  llamaSource = pkgs.fetchFromGitHub {
    owner = "ggml-org";
    repo = "llama.cpp";
    rev = "b887d2f3413ac231e3cb5925260c39902af4a70c";
    hash = "sha256-vyBzmnDI1DDr2DF9tnTbZK9cWLIkQeX+MtR5v9nZJy4=";
  };

  worker = name: avx2: target.stdenv.mkDerivation {
    pname = name;
    inherit version;
    src = ../tools/bridge_embedding;
    strictDeps = true;
    # These run on the builder. Only the worker and its link inputs need musl.
    nativeBuildInputs = [ pkgs.buildPackages.cmake pkgs.buildPackages.ninja ];
    buildInputs = [ openssl ];
    cmakeFlags = [
      "-DLLAMA_SOURCE=${llamaSource}"
      "-DHEIMDALL_EMBEDDING_NATIVE=OFF"
      "-DHEIMDALL_EMBEDDING_AVX2=${if avx2 then "ON" else "OFF"}"
      "-DOPENSSL_USE_STATIC_LIBS=TRUE"
      "-DGGML_BACKEND_DL=OFF"
      "-DGGML_METAL=OFF"
      "-DGGML_ACCELERATE=${if host.isDarwin then "ON" else "OFF"}"
    ] ++ lib.optionals linux [
      "-DCMAKE_EXE_LINKER_FLAGS=-static"
    ] ++ lib.optionals dispatch [
      "-DCMAKE_C_FLAGS=-march=x86-64"
      "-DCMAKE_CXX_FLAGS=-march=x86-64"
    ];
    ninjaFlags = [ "ham-embedding" ];
    installPhase = ''
      runHook preInstall
      install -Dm755 ham-embedding "$out/bin/${name}"
      runHook postInstall
    '';
  };
in
if dispatch then
  target.stdenv.mkDerivation {
    pname = "ham-embedding";
    inherit version;
    src = ../tools/bridge_embedding/launcher.c;
    dontUnpack = true;
    dontConfigure = true;
    buildPhase = ''
      runHook preBuild
      "$CC" -march=x86-64 -O2 -static -Wall -Wextra -Werror "$src" -o ham-embedding
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      install -Dm755 ham-embedding "$out/bin/ham-embedding"
      install -m755 ${worker "ham-embedding-baseline" false}/bin/ham-embedding-baseline "$out/bin/"
      install -m755 ${worker "ham-embedding-avx2" true}/bin/ham-embedding-avx2 "$out/bin/"
      runHook postInstall
    '';
  }
else worker "ham-embedding" false
