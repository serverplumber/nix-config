{
  lib,
  pkgs,
  # Extra Chromium flags, e.g. the Hyprland scale fix (see home/gui.nix).
  commandLineArgs ? "",
}:

# Claude Desktop (Linux beta), repackaged from Anthropic's apt repository —
# not in nixpkgs. An Electron app; the bundled Electron is kept and patched
# rather than swapped for nixpkgs', since the app's native modules are built
# against exactly that one.
#
# ***
#
# The app code hardcodes Debian paths for a few tools it shells out to, with
# no PATH fallback, so app.asar is unpacked, rewritten to store paths and
# repacked. --replace-fail-style checks make an upstream move a build
# failure rather than a quietly broken feature. Repacking trips Electron's
# embedded asar integrity check, so that fuse is turned off; the store is
# read-only, which is the tampering the check exists to catch.
#
# The app doesn't update itself on Linux: bump version and hash here. The
# repository's Packages index lists the newest filename and its SHA256:
#   https://downloads.claude.ai/claude-desktop/apt/stable/dists/stable/main/binary-amd64/Packages
#
# Cowork's QEMU/OVMF/virtiofsd paths are left for the KVM pass.
pkgs.stdenv.mkDerivation (finalAttrs: {
  pname = "claude-desktop";
  version = "18.35363.2";

  src = pkgs.fetchurl {
    url = "https://downloads.claude.ai/claude-desktop/apt/stable/pool/main/c/claude-desktop/claude-desktop_${finalAttrs.version}_amd64.deb";
    hash = "sha256-Uk8SNfPVtJvNc1FWne91xXRBVdgdtPHC0FxC6U9A6kA=";
  };

  nativeBuildInputs = with pkgs; [
    asar
    autoPatchelfHook
    dpkg
    makeWrapper
    python3
    wrapGAppsHook3
  ];

  # Linked by the Electron binary, the two native node modules and the
  # helper executables under resources/.
  buildInputs = with pkgs; [
    alsa-lib
    at-spi2-atk
    at-spi2-core
    atk
    cairo
    cups
    dbus
    expat
    gdk-pixbuf
    glib
    gtk3
    libcap_ng
    libdrm
    libgbm
    libseccomp
    libuuid
    libx11
    libxcb
    libxcomposite
    libxdamage
    libxext
    libxfixes
    libxkbcommon
    libxrandr
    libxtst
    nspr
    nss
    pango
    pipewire
    stdenv.cc.cc.lib
    systemd
  ];

  # dlopened at runtime rather than linked, so autoPatchelf can't see them:
  # GL/Vulkan, the keyring, notifications, the tray icon, audio.
  runtimeDependencies = with pkgs; [
    libayatana-appindicator
    libglvnd
    libnotify
    libpulseaudio
    libsecret
    libva
    systemd
    vulkan-loader
    wayland
  ];
  appendRunpaths = [ "${pkgs.addDriverRunpath.driverLink}/lib" ];

  dontWrapGApps = true;
  dontStrip = true;

  unpackPhase = ''
    runHook preUnpack
    # chrome-sandbox is setuid in the .deb, which the build sandbox refuses;
    # the store couldn't keep the bit anyway, and Chromium falls back to its
    # user-namespace sandbox.
    dpkg-deb --fsys-tarfile $src | tar -x --no-same-owner --no-same-permissions
    runHook postUnpack
  '';

  installPhase = ''
    runHook preInstall

    dir=$out/lib/claude-desktop
    mkdir -p $out/bin $out/lib $out/share/mime/packages
    cp -a usr/lib/claude-desktop $dir
    cp -a usr/share/{applications,icons,pixmaps} $out/share
    cp $dir/resources/linux-mime/com.anthropic.Claude.xml $out/share/mime/packages/

    # nixpkgs' Vulkan loader knows where NixOS keeps the ICDs.
    ln -sf ${lib.getLib pkgs.vulkan-loader}/lib/libvulkan.so.1 $dir/libvulkan.so.1

    asar extract $dir/resources/app.asar app
    rm -r $dir/resources/app.asar $dir/resources/app.asar.unpacked

    # compile-cache/ holds V8 bytecode caches of some of these files. A cache
    # for changed source would only be rejected and recompiled, but deleting
    # it makes the launcher load the plain source straight away.
    rewrite() {
      local files
      files=$(grep -rlF --exclude-dir=compile-cache "$1" app) ||
        { echo "app.asar no longer mentions $1" >&2; exit 1; }
      for f in $files; do
        substituteInPlace "$f" --replace-fail "$1" "$2"
        find app/compile-cache -name "$(basename "$f").*.jsc" -delete
      done
    }
    rewrite /usr/bin/pgrep ${pkgs.procps}/bin/pgrep
    rewrite /usr/bin/busctl ${pkgs.systemd}/bin/busctl # keyring detection
    rewrite /usr/bin/secret-tool ${pkgs.libsecret}/bin/secret-tool

    # Native modules and the bundled GitHub MCP server have to stay outside
    # the archive to be loadable/executable, as upstream ships them.
    asar pack app $dir/resources/app.asar \
      --unpack '*.node' --unpack-dir 'resources/github-mcp'

    python3 - $dir/claude-desktop <<'EOF'
    import sys
    path = sys.argv[1]
    data = bytearray(open(path, "rb").read())
    sentinel = b"dL7pKGdnNz796PbbjQWNKmHXBZaB9tsX"
    i = data.find(sentinel)
    assert i >= 0, "Electron fuse sentinel not found"
    # sentinel, version, count, then one byte per fuse; index 4 is
    # EnableEmbeddedAsarIntegrityValidation.
    fuse = i + len(sentinel) + 2 + 4
    assert data[fuse] in b"01", "unexpected fuse layout"
    data[fuse] = ord("0")
    open(path, "wb").write(data)
    EOF

    runHook postInstall
  '';

  # After fixup, because that is when wrapGAppsHook3 fills gappsWrapperArgs.
  postFixup = ''
    # Chromium picks its secret store by desktop name, and outside GNOME and
    # KDE (niri, Hyprland) that means plaintext — the app then refuses to
    # keep a sign-in. gnome-libsecret is the Secret Service API, which every
    # session here serves (gnome-keyring, modules/desktop.nix).
    #
    # Recommends of the .deb: bubblewrap and socat back Claude Code's
    # sandboxed Bash; gio is one of the trash backends it accepts. Suffixed so
    # anything on the user's PATH wins.
    makeWrapper $out/lib/claude-desktop/claude-desktop $out/bin/claude-desktop \
      "''${gappsWrapperArgs[@]}" \
      --suffix PATH : ${
        lib.makeBinPath (
          with pkgs;
          [
            bubblewrap
            glib
            socat
            xdg-utils
          ]
        )
      } \
      --add-flags "--ozone-platform-hint=auto --enable-wayland-ime=true" \
      --add-flags "--password-store=gnome-libsecret" \
      --add-flags ${lib.escapeShellArg commandLineArgs}
  '';

  meta = {
    description = "Claude desktop app: chat, Cowork and Claude Code";
    homepage = "https://code.claude.com/docs/en/desktop-linux";
    license = lib.licenses.unfree;
    mainProgram = "claude-desktop";
    platforms = [ "x86_64-linux" ];
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
  };
})
