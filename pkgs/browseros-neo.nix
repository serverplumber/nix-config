{ lib, pkgs }:

# BrowserOS neo: a Chromium fork for agent workflows, from the browserclaw/*
# release line of browseros-ai/BrowserOS.
#
# ***
#
# The .deb is a stock Chromium tree, so this follows nixpkgs' google-chrome — same dependency list, patched interpreter and rpath, LD_LIBRARY_PATH for what Chromium dlopens at runtime (GL, Vulkan, VA-API, pulse/pipewire).
#
# The release tag and the build version disagree: tag browserclaw/v0.52.0
# carries maintenance build 0.52.1.1, and the asset names follow the build.
# The .deb's own Version field (155.x) is the Chromium base, not this.
pkgs.stdenvNoCC.mkDerivation (finalAttrs: {
  pname = "browseros-neo";
  version = "0.52.1.1";
  releaseTag = "browserclaw/v0.52.0";

  src = pkgs.fetchurl {
    url = "https://github.com/browseros-ai/BrowserOS/releases/download/${finalAttrs.releaseTag}/BrowserOS_neo_v${finalAttrs.version}_amd64.deb";
    hash = "sha256-1evjMthjdor7PGOZWwkvbKsNtZKQrFhZy8xHrgAeato=";
  };

  nativeBuildInputs = with pkgs; [
    dpkg
    makeWrapper
    patchelf
  ];

  # XDG_ICON_DIRS and GSETTINGS_SCHEMAS_PATH for the wrapper, as in
  # google-chrome: without them GTK file pickers come up iconless and
  # schema lookups abort.
  buildInputs = with pkgs; [
    adwaita-icon-theme
    glib
    gtk3
    gsettings-desktop-schemas
  ];

  unpackPhase = ''
    runHook preUnpack
    dpkg-deb -x $src .
    runHook postUnpack
  '';

  deps = with pkgs; [
    alsa-lib
    at-spi2-atk
    at-spi2-core
    atk
    cairo
    cups
    dbus
    expat
    fontconfig
    freetype
    gcc-unwrapped.lib
    gdk-pixbuf
    glib
    gtk3
    libdrm
    libglvnd
    libkrb5
    libpulseaudio
    libva
    libx11
    libxcb
    libxcomposite
    libxcursor
    libxdamage
    libxext
    libxfixes
    libxi
    libxkbcommon
    libxrandr
    libxrender
    libxscrnsaver
    libxshmfence
    libxtst
    libgbm
    nspr
    nss
    pango
    pciutils
    pipewire
    systemd
    vulkan-loader
    wayland
  ];

  installPhase = ''
    runHook preInstall

    dir=$out/lib/browserclaw
    rpath=${lib.makeLibraryPath finalAttrs.deps}:$dir

    mkdir -p $out/bin $out/lib $out/share
    cp -a usr/lib/browserclaw $dir
    cp -a usr/share/{applications,icons,metainfo} $out/share

    # The Qt shims back Chromium's "Use Qt" appearance and would drag in a
    # Qt build; without them that option just isn't offered. The bundled
    # Vulkan loader is swapped for nixpkgs', which knows where NixOS keeps
    # the ICDs.
    rm $dir/libqt5_shim.so $dir/libqt6_shim.so
    ln -sf ${lib.getLib pkgs.vulkan-loader}/lib/libvulkan.so.1 $dir/libvulkan.so.1

    # chrome_sandbox is patched like the rest but can never be setuid in
    # the store; Chromium falls back to its user-namespace sandbox, which
    # NixOS permits.
    for elf in browserclaw chrome_crashpad_handler chrome_sandbox chromedriver \
               BrowserClawServer/default/resources/bin/browseros-claw-server; do
      patchelf --set-interpreter ${pkgs.stdenv.cc.bintools.dynamicLinker} \
               --set-rpath "$rpath" $dir/$elf
    done

    # The .deb's /usr/bin/browserclaw is just this LD_LIBRARY_PATH plus an
    # exec. --simulate-outdated-no-au silences the update nag: the store
    # copy can only be updated by bumping the version here.
    makeWrapper $dir/browserclaw $out/bin/browserclaw \
      --prefix LD_LIBRARY_PATH : "$rpath" \
      --suffix PATH : ${lib.makeBinPath [ pkgs.xdg-utils ]} \
      --prefix XDG_DATA_DIRS : "$XDG_ICON_DIRS:$GSETTINGS_SCHEMAS_PATH:${pkgs.addDriverRunpath.driverLink}/share" \
      --add-flags "--ozone-platform-hint=auto --enable-wayland-ime=true" \
      --add-flags "--simulate-outdated-no-au='Tue, 31 Dec 2099 23:59:59 GMT'"

    substituteInPlace $out/share/applications/browserclaw.desktop \
      --replace-fail /usr/bin/browserclaw $out/bin/browserclaw

    runHook postInstall
  '';

  meta = {
    description = "Chromium-based browser for web agents";
    homepage = "https://www.browseros.com/";
    license = lib.licenses.agpl3Only;
    mainProgram = "browserclaw";
    platforms = [ "x86_64-linux" ];
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
  };
})
