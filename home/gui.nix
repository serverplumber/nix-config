{
  inputs,
  pkgs,
  ...
}:
let
  mkNixPak = inputs.nixpak.lib.nixpak {
    inherit (pkgs) lib;
    inherit pkgs;
  };

  # The desktop's look, read-only, for every app. Without these the apps
  # can't see the theme they are told to use: nixpak writes /.flatpak-info,
  # so GTK takes its settings from the portal, which names "Breeze" — and
  # Breeze lives in the system profile, which the sandbox never sees. GTK3
  # then drops the dark variant and falls back to light Adwaita, so
  # LibreOffice's own Dark setting did nothing — measured 2026-09-29 by
  # reading /proc/<pid>/root of a live instance (/run held only
  # opengl-driver and user).
  #
  # Breeze alone is still light: the dark colours are the colors.css that
  # Plasma writes into ~/.config/gtk-{3,4}.0, which Breeze's CSS reads by
  # name. Theme, colours and icons are all public data — nothing in these
  # dirs is worth hiding from the app.
  desktopTheme = sloth: [
    "/run/current-system/sw/share/themes"
    "/run/current-system/sw/share/icons"
    (sloth.concat' sloth.homeDir "/.config/gtk-3.0")
    (sloth.concat' sloth.homeDir "/.config/gtk-4.0")
  ];

  # Shared wrapper. Every app here gets: a Wayland socket, GPU, notifications,
  # its own config dir, the desktop theme (desktopTheme above) — and NOTHING
  # else from $HOME. No ~/.ssh, no ~/code, no
  # ~/.aws. That is the entire point; nix does not give you this for free.
  #
  # `rw` and `ro` are FUNCTIONS of sloth, not lists. sloth only exists inside
  # the config function, so paths have to be built in there.
  #
  # ***
  #
  # ⚠️ The attribute names below are the least-verified thing in this repo.
  # `bubblewrap.sockets.*` and `gpu.enable` are believed correct but were not
  # confirmed against a real evaluation. If the first build complains about an
  # unknown option, this file is why — check https://github.com/nixpak/nixpak
  # for the current schema.
  sandbox =
    {
      package,
      appId,
      network ? true,
      rw ? (_: [ ]),
      ro ? (_: [ ]),
      binPath ? null,
      # Bus names this app needs to own (GApplication-style single-instance
      # registration), beyond the "talk" policies every app gets below.
      ownBus ? [ ],
      # PulseAudio-protocol socket ($XDG_RUNTIME_DIR/pulse, served by
      # pipewire-pulse here) — off by default like nixpak's own toggle;
      # apps that only play/notify get audio through the pipewire socket
      # already bound below. Needed by anything using a PulseAudio client
      # lib directly (e.g. cubeb, as used by Signal's calling engine) —
      # without it such libraries fail to connect, fall into their
      # autospawn-a-local-daemon path, and that path crashes instead of
      # failing gracefully. See signal's entry below — measured 2026-08-14.
      pulseAudio ? false,
      # "env" gives a full package (bin + share/applications, so it shows up in
      # the launcher). "script" gives the wrapped binary alone.
      #
      # env is right for almost everything. It fails on packages that ship
      # many binaries symlinked into their own lib/ — nixpak's override layer
      # then produces dangling symlinks and buildEnv refuses the collision.
      # LibreOffice is the one such package here; see its entry below.
      mode ? "env",
      path ? [ ],
    }:
    let
      pak = (
        mkNixPak {
          config =
            { sloth, ... }:
            {
              # binPath is a plain string option with no null allowed, so only
              # define it when we actually have one.
              app = {
                inherit package;
              }
              // pkgs.lib.optionalAttrs (binPath != null) { inherit binPath; };

              flatpak.appId = appId;

              dbus.policies = {
                "org.freedesktop.portal.*" = "talk";
                "org.freedesktop.Notifications" = "talk";
              }
              // pkgs.lib.genAttrs ownBus (_: "own");

              gpu.enable = true;

              bubblewrap = {
                inherit network;
                env = pkgs.lib.optionalAttrs (path != [ ]) {
                  PATH = sloth.concat' "${pkgs.lib.makeBinPath path}:" (sloth.env "PATH");
                };
                sockets = {
                  wayland = true;
                  pipewire = true;
                  pulse = pulseAudio;
                };
                # Private, per-launch tmpfs — none of these apps should be
                # able to see the real host /tmp anyway, but several need
                # *a* writable /tmp to exist at all. Without this bwrap
                # simply doesn't create /tmp, and LibreOffice in particular
                # dies immediately ("ERROR: no valid pipe path found") since
                # it uses /tmp for its single-instance IPC socket — measured
                # 2026-08-17.
                tmpfs = [ "/tmp" ];
                # Files picked outside the sandbox. /.flatpak-info makes these
                # apps use the portal's file chooser, and the portal hands
                # back a document-portal path (/run/user/$UID/doc/<id>/<name>)
                # for every pick, even one inside a bind above — it can't
                # tell what nixpak binds. Without the portal mount that path
                # doesn't exist, so an Obsidian vault picked from the dialog
                # failed to open — measured 2026-09-29. by-app/<appId> is
                # the per-app view Flatpak mounts: only what was picked for
                # this app, so the sandbox still sees nothing it wasn't
                # handed.
                bind.rw = [
                  [
                    (sloth.concat' sloth.runtimeDir "/doc/by-app/${appId}")
                    (sloth.concat' sloth.runtimeDir "/doc")
                  ]
                ]
                ++ rw sloth;
                bind.ro = desktopTheme sloth ++ ro sloth;
              };
            };
        }
      );
      launcher = if mode == "script" then pak.config.script else pak.config.env;
      mainProgram = baseNameOf (pkgs.lib.getExe pak.config.script);

      # A sloth value as a jq expression for the same path, so the revoke
      # below resolves $HOME/$XDG_* exactly as the nixpak launcher does. An
      # unset variable is an error, not an empty prefix — that would keep a
      # bare "/Downloads" and match nothing, or worse, "" and match all.
      slothToJq =
        v:
        if builtins.isString v then
          builtins.toJSON v
        else if v.type == "env" then
          "($ENV.${v.key} // ${if v ? "or" then slothToJq v."or" else ''error("${v.key} unset")''})"
        else if v.type == "concat" then
          "(${slothToJq v.a} + ${slothToJq v.b})"
        else
          throw "slothToJq: unsupported sloth value ${v.type}";

      # Host side of each rw bind ([ src dest ] pairs keep src). Only rw: a
      # grant under a ro bind can carry write, which the bind withholds.
      keep = map (b: if builtins.isList b then builtins.head b else b) (rw pak._module.args.sloth);

      # Portal grants outlive the app: the permission store keeps them across
      # restarts, so a file picked once stayed reachable indefinitely. On each
      # launch, withdraw this app's grants for anything outside its own rw
      # binds; inside them a grant reveals nothing the bind doesn't already.
      # RevokePermissions rather than Delete, so the same file handed to a
      # different app keeps working there.
      #
      # Paths come back as bytes and are compared after implode, which is
      # exact for ASCII. A non-ASCII path never matches a keep prefix, so the
      # error direction is revoking too much, never too little.
      #
      # Best effort: if the portal is unreachable the app still launches, and
      # says so on stderr.
      wrapper = pkgs.writeShellApplication {
        name = mainProgram;
        runtimeInputs = [
          pkgs.systemd
          pkgs.jq
        ];
        text = ''
          portal=(org.freedesktop.portal.Documents /org/freedesktop/portal/documents org.freedesktop.portal.Documents)
          revoke() {
            local docs
            docs=$(busctl --user --json=short --timeout=3 call "''${portal[@]}" List s ${appId} |
              jq -r '[${pkgs.lib.concatMapStringsSep ", " slothToJq keep}] as $keep
                | .data[0] | to_entries[]
                | (.value | implode | rtrimstr("\u0000")) as $p
                | select([$keep[] as $k | $p == $k or ($p | startswith($k + "/"))] | any | not)
                | .key') || return
            for doc in $docs; do
              busctl --user --timeout=3 call "''${portal[@]}" RevokePermissions ssas "$doc" ${appId} \
                4 read write grant-permissions delete
            done
          }
          revoke || echo "${mainProgram}: could not revoke document-portal grants" >&2
          exec ${launcher}/bin/${mainProgram} "$@"
        '';
      };
    in
    # hiPrio so the wrapper, not nixpak's launcher, is bin/<mainProgram>.
    pkgs.buildEnv {
      inherit (launcher) name;
      paths = [
        (pkgs.lib.hiPrio wrapper)
        launcher
      ];
    };

  ### Obsidian — one vault directory, nothing else. Electron, and it indexes
  ### everything it can reach, so the narrower this is the better.
  ###
  ### The vault is not on this machine yet — most writing happens elsewhere.
  ### ~/Documents/obsidian_vault is created empty (see home.file below) so the
  ### bind target exists on first launch; drop the real vault in there later
  ### and nothing needs changing.
  obsidian = sandbox {
    package = pkgs.obsidian;
    appId = "md.obsidian.Obsidian";
    rw = sloth: [
      (sloth.concat' sloth.homeDir "/Documents/obsidian_vault")
      (sloth.concat' sloth.homeDir "/.config/obsidian")
    ];
    ro = _: [
      # Chromium hits a FATAL "Not implemented" in Skia's font manager and
      # dies with SIGTRAP at startup when fontconfig can't load its config.
      # Same two-hop /etc chain as libreoffice's fonts bind below. Measured
      # 2026-09-29 on electron 43.6.0.
      "/etc/fonts"
      "/etc/static/fonts"
    ];
  };

  ### Signal — own data dir plus somewhere to save attachments. pulseAudio:
  ### calling (libringrtc's cubeb backend) needs the PulseAudio-protocol
  ### socket, not just pipewire's native one — see sandbox's pulseAudio doc.
  signal = sandbox {
    package = pkgs.signal-desktop;
    appId = "org.signal.Signal";
    pulseAudio = true;
    rw = sloth: [
      (sloth.concat' sloth.homeDir "/.config/Signal")
      (sloth.concat' sloth.homeDir "/Downloads")
    ];
  };

  ### Telegram — same shape.
  telegram = sandbox {
    package = pkgs.telegram-desktop;
    appId = "org.telegram.desktop";
    rw = sloth: [
      (sloth.concat' sloth.homeDir "/.local/share/TelegramDesktop")
      (sloth.concat' sloth.homeDir "/Downloads")
    ];
  };

  ### Okular — NO NETWORK, and it matters more here than anywhere else in this
  ### file. Untrusted PDFs (libgen and similar) go into poppler, which is a
  ### large C++ parser with a long CVE history. Cutting the network means a
  ### successful parser exploit has nothing to phone home to and nothing to
  ### exfiltrate to — and PDFs can embed JS and remote-content fetches of their
  ### own accord, which this also kills.
  ###
  okular = sandbox {
    package = pkgs.kdePackages.okular;
    appId = "org.kde.okular";
    network = false;
    path = [ pkgs.cups ];
    rw = sloth: [
      (sloth.concat' sloth.homeDir "/Documents")
      (sloth.concat' sloth.homeDir "/Downloads")
      # Annotations, bookmarks and last-read position live in docdata — bind
      # rw or none of it survives a restart.
      (sloth.concat' sloth.homeDir "/.local/share/okular")

      # ⚠️ The ONE remapped bind in this file: host ~/.config/okular is
      # mounted as ~/.config *inside* the sandbox, so what Okular writes to
      # ~/.config/okularrc lands in ~/.config/okular/okularrc on the host.
      # Every other entry here binds a path to itself; this one does not.
      #
      # nixpak's bind lists take `[ source dest ]` pairs as well as plain
      # paths (bubblewrap.nix's bindType is `oneOf [ (pairOf sloth.type)
      # sloth.type ]`), which launch.nix turns into `--bind-try src dest`.
      #
      # The obvious alternative — binding ~/.config/okularrc and
      # ~/.config/okularpartrc directly, which is what this did until
      # 2026-09-21 — is wrong twice over:
      #
      #   - Those are FILES, so each bind is a mount point, and KConfig
      #     saves through QSaveFile: write a temp file, rename over the
      #     target. rename(2) onto a mount point fails with EBUSY. KConfig
      #     sets QSaveFile's direct-write fallback so it may recover by
      #     writing in place, but that is relying on a fallback rather than
      #     on the save path working. Binding the directory instead makes
      #     temp and target siblings in one real directory and the rename an
      #     ordinary rename.
      #   - It requires enumerating every file Okular writes. kdeglobals,
      #     okular.categoriesrc and anything a future version reaches for
      #     were all silently landing in the per-launch tmpfs. A directory
      #     catches the whole config namespace without maintenance.
      #
      # Remapping rather than setting XDG_CONFIG_HOME (nixpak has
      # bubblewrap.env, which would keep the paths identical inside and out)
      # is deliberate: this is a real mount, so it holds even for a
      # component that ignores the variable and opens ~/.config directly.
      [
        (sloth.concat' sloth.homeDir "/.config/okular")
        (sloth.concat' sloth.homeDir "/.config")
      ]

      # Printing. CUPS is reached over this unix socket, which the sandbox
      # otherwise cuts — the symptom is an empty printer list rather than an
      # error. Qt/KDE talks to CUPS directly, so the portal dbus policy above
      # does not cover it. /var/run, not /run, on purpose: libcups dials
      # /var/run/cups/cups.sock, and the sandbox has no /var -> /run symlink,
      # so a bind at the canonical /run path is never found.
      "/var/run/cups/cups.sock"
    ];
    ro = sloth: [
      # PDFs living beside source. READ-ONLY on purpose: Okular never needs to
      # write here, and ro means a poppler exploit cannot modify the source
      # tree — which is most of the point of boxing this one up.
      (sloth.concat' sloth.homeDir "/code")

      # CUPS client config, so it knows which server to talk to.
      "/etc/cups"

      # The colour scheme. KDE apps take their palette from the [Colors:*]
      # groups of kdeglobals, and the ~/.config remap above means Okular only
      # ever sees its own, which has none — so it drew default light Breeze.
      # The host file goes in as the system-wide layer instead: /etc/xdg is on
      # XDG_CONFIG_DIRS, KConfig cascades kdeglobals across those dirs, and
      # anything Okular writes still lands in its own ~/.config copy on top.
      # A bind over ~/.config/kdeglobals itself would be read-only and a
      # file mount point, which is the EBUSY trap described above.
      [
        (sloth.concat' sloth.homeDir "/.config/kdeglobals")
        "/etc/xdg/kdeglobals"
      ]
    ];
  };

  ### Stremio — sandboxed on request, and it earns it: a streaming client that
  ### pulls from third-party addons and runs a local HTTP server on :11470.
  ### Network is obviously required, so the containment that matters here is
  ### filesystem — it sees its own dirs and nothing else.
  ###
  ### `stremio` proper was removed from nixpkgs in Feb 2026 (vulnerable qt5
  ### webengine); stremio-linux-shell is the replacement.
  stremio = sandbox {
    # doInstallCheck disabled: upstream's versionCheckPhase runs
    # `stremio --version`, which tries to create its data directory and dies
    # with PermissionDenied inside nix's build sandbox (no writable HOME).
    # The package simply cannot build as packaged on this nixpkgs pin —
    # measured 2026-08-10, it is the only thing in the whole closure that
    # failed. Skipping the check is safe; it tests nothing about the binary
    # beyond it being able to print a version string.
    package = pkgs.stremio-linux-shell.overrideAttrs (_: {
      doInstallCheck = false;
    });
    appId = "com.stremio.Stremio";
    # GApplication single-instance registration: the app ships
    # share/dbus-1/services/com.stremio.Stremio.service and calls
    # g_application_register(), which needs to own this bus name. Without
    # "own" (only "talk" on the portal/notifications names below), the
    # xdg-dbus-proxy filter drops the RequestName call, registration fails
    # with "Failed to register: GDBus.Error:...ServiceUnknown", and the app
    # exits immediately before drawing a window — measured 2026-08-14.
    ownBus = [ "com.stremio.Stremio" ];
    # ⚠️ Every homeDir path in this list ALSO needs a `.keep` in home.file
    # below, or it does nothing at all. nixpak emits bwrap `--bind-try`,
    # which silently skips a bind whose source is missing on the host — and
    # bwrap's root is a writable tmpfs, so the app then cheerfully
    # `mkdir -p`s that exact path *inside* the sandbox. A missing host dir
    # therefore never errors; it yields a scratch copy that dies with the
    # process. This — not a wrong path — is why addons and history kept
    # vanishing across the 2026-08-14 and 2026-08-24 attempts: none of these
    # three dirs had ever existed on the host, so all three binds were
    # no-ops the whole time. Verified 2026-08-26 by reading
    # /proc/<pid>/root/home/stablefly of a live sandbox: .stremio-server,
    # .config and .local were all tmpfs dirs stamped with the launch time,
    # while Downloads (the one path that does exist) kept its real mtime.
    rw = sloth: [
      (sloth.concat' sloth.homeDir "/.stremio-server")
      (sloth.concat' sloth.homeDir "/.config/stremio")
      # WebKitGTK's website-data dir (localStorage/IndexedDB) — this is where
      # the Stremio web UI actually keeps installed addons and
      # continue-watching/history client-side, distinct from the server
      # state in ~/.stremio-server above. The shell binary resolves it via
      # the `dirs` crate to $XDG_DATA_HOME/stremio; the payload is
      # storage/<origin-hash>/<origin-hash>/LocalStorage/localstorage.sqlite3
      # (keys: profile, library, installation_id, …). The origin is
      # http://127.0.0.1:11470 — the shell loads the UI through its own
      # server's /proxy/ rather than from web.stremio.com, and that port is
      # fixed, so the origin hash is stable across launches and the same
      # store is reused every time. Confirmed 2026-08-26.
      (sloth.concat' sloth.homeDir "/.local/share/stremio")
      (sloth.concat' sloth.homeDir "/Downloads")
    ];
    ro = _: [
      # Unlike the Electron apps above (which bundle Chromium's own CA
      # store), this uses glib-networking for TLS, which reads the system
      # trust store directly. Without these binds every HTTPS request fails
      # ("Failed to load TLS database: System trust contains zero trusted
      # certificates"), surfacing in the UI as "Env: Failed to fetch: Load
      # failed". The symlink chain is
      # /etc/ssl/certs/ca-certificates.crt -> /etc/static/ssl/certs/ca-certificates.crt
      # -> /nix/store/...: two hops through /etc before it lands in
      # /nix/store, and only the first hop is inside /etc/ssl/certs — the
      # 2026-08-14 fix bound only that hop, so the second symlink dangled
      # inside the sandbox and this was still broken. Both /etc paths need
      # binding; /nix/store is already ro-bound wholesale so the final hop
      # needs nothing extra — measured 2026-08-14.
      "/etc/ssl/certs"
      "/etc/static/ssl/certs"
    ];
  };

  ### LibreOffice — NO NETWORK. It opens untrusted documents and ships a macro
  ### engine; there is no reason for it to reach the internet.
  ### LibreOffice must use script mode. With mode = "env" the build dies:
  ###
  ###   pkgs.buildEnv error: two given paths contain a conflicting subpath:
  ###     dangling symlink .../nixpak-overrides-libreoffice/bin/soffice
  ###
  ### LibreOffice ships soffice/swriter/scalc/smath as symlinks into its own
  ### lib/libreoffice/program/. nixpak's override layer re-links each one, the
  ### links dangle, and buildEnv refuses the collision. Setting binPath does
  ### not help — measured; it fails identically on whichever binary comes
  ### first alphabetically.
  ###
  ### script mode yields bin/soffice alone and no share/applications, hence
  ### the hand-written desktop entry below.
  libreoffice = sandbox {
    package = pkgs.libreoffice-stable;
    appId = "org.libreoffice.LibreOffice";
    mode = "script";
    binPath = "bin/soffice";
    network = false;
    rw = sloth: [
      (sloth.concat' sloth.homeDir "/Documents")
      (sloth.concat' sloth.homeDir "/Downloads")
      # bootstraprc sets UserInstallation=$SYSUSERCONFIG/libreoffice/4, i.e.
      # ~/.config/libreoffice/4. Without this bind that directory can't be
      # created inside the sandbox, and LO can't create its IPC pipe there
      # either — it fails immediately with "ERROR: no valid pipe path
      # found" before ever drawing a window. Measured 2026-08-17.
      (sloth.concat' sloth.homeDir "/.config/libreoffice")

      # Printing — VCL links libcups directly; same socket, same /var/run
      # reason as okular's.
      "/var/run/cups/cups.sock"
    ];
    ro = _: [
      # VCL throws a fatal WrappedTargetRuntimeException at startup without
      # a loadable fontconfig config — same two-hop symlink chain as
      # stremio's CA-cert fix above: /etc/fonts -> /etc/static/fonts ->
      # /nix/store/...; both /etc hops need binding, the store leg is
      # already covered by the wholesale ro bind. Measured 2026-08-17.
      "/etc/fonts"
      "/etc/static/fonts"

      # Without this LO repeatedly retries an ENOENT openat on /etc/passwd
      # (user/home lookup) and then SIGABRTs outright instead of falling
      # back gracefully — measured 2026-08-17 via strace.
      "/etc/passwd"

      # CUPS client config, as okular's. client.conf is empty today, so
      # printing works without it — but anything later set through
      # services.printing.clientConf would silently not reach LO. Its
      # files link straight into the store, so one hop is enough.
      "/etc/cups"
    ];
  };

  # Chromium's Wayland backend double-counts scale on Hyprland: it
  # multiplies the legacy wl_output integer scale by the
  # wp_fractional_scale_v1 value instead of treating them as the same
  # measurement, so the whole UI renders ~2x too large (confirmed live —
  # GTK/Qt apps read the compositor scale correctly, only Chromium-family
  # browsers are affected). --disable-features=WaylandFractionalScaleV1
  # makes it fall back to the legacy protocol, which is correct here since
  # every monitor uses an integer scale (2) anyway. Upstream tracking:
  # https://github.com/hyprwm/Hyprland/discussions/11627
  vivaldi = pkgs.vivaldi.override {
    commandLineArgs = "--disable-features=WaylandFractionalScaleV1";
  };

  greyscaleIcon = pkgs.callPackage ../pkgs/greyscale-icon.nix { };

  # The browser's own logo in greyscale marks the private launcher.
  privateWindow = name: exec: logo: {
    inherit name exec;
    icon = "${greyscaleIcon logo}";
    genericName = "Private Web Browser";
    terminal = false;
    categories = [
      "Network"
      "WebBrowser"
    ];
  };
in
{
  home.packages = [
    ### sandboxed via nixpak
    obsidian
    signal
    telegram
    okular
    libreoffice
    stremio
  ]
  ++ (with pkgs; [
    ### plain nixpkgs, NOT sandboxed — deliberate, see the note below
    brave
    vivaldi # with the scale fix, defined above

    # firefox is installed system-wide, with its policies: modules/firefox.nix

    ### Tier 3 — sandboxing these would fight what they are for
    kdePackages.dolphin # needs to see all of $HOME; that IS the job
    obs-studio # screen capture, camera, virtual device
    proton-vpn # renamed from protonvpn-gui; rewrites routes and DNS — see modules/network.nix

    # Send/receive files to/from anywhere on the LAN — that's the entire
    # product. A sandboxed rw list would mean either only ever sending from
    # ~/Downloads or re-editing this file every time a transfer wants a
    # different source directory, which defeats the point. Same argument as
    # Dolphin above. appId for reference (not used here, only where nixpak
    # needs it): org.localsend.localsend_app.
    localsend

    ### Deliberately NOT sandboxed, and not a future candidate either. It is
    ### used as a dev artifact — the front end to the accounting in `dirt` —
    ### so it has to reach dev data and test fixtures freely. Real financial
    ### data lives elsewhere. Jailing it would only make the work harder.
    gnucash

    ### Tier 3 — both want hardware a sandbox would take away
    prusa-slicer # USB to the printer, plus GPU for the 3D preview
    kdePackages.skanpage # needs SANE — see modules/scanning.nix

    ### Password manager. NOT sandboxed: its browser extension reaches the
    ### desktop app over native messaging, which a sandbox cuts — and the
    ### browsers are unsandboxed anyway, so a cage here would only break the
    ### pairing without protecting much.
    bitwarden-desktop

    ### Plays files from anywhere by definition — same argument as Dolphin.
    ### A sandbox would mean binding every directory you ever keep media in.
    vlc

    # ***

    ### Occasional-use tools. Unsandboxed for the same reason as VLC and
    ### Dolphin: they exist to open arbitrary files, so a cage would mean
    ### binding every directory you might ever point them at.

    krita # 6.0.2.1

    # PipeWire mixer. Without this there is NO way to set per-app volume or
    # switch output device outside the Plasma session — the media keys only
    # move the master. pwvucontrol is the PipeWire-native one (pavucontrol is
    # the older PulseAudio-era GUI).
    pwvucontrol

    # Screenshots. Nothing in a DE-less Wayland session provides this.
    # grim captures, slurp selects a region, swappy annotates.
    # niri has screenshots built in and uses its own; Hyprland calls these.
    grim
    slurp
    swappy

    # Fast, Wayland-native, keyboard-driven — suits a tiling session far
    # better than a thumbnail browser. `imv <file>`, hjkl to navigate.
    imv

    # Basic / Advanced (scientific) / FINANCIAL / Programming modes. The
    # financial mode is the reason for this one specifically — most
    # calculators do not have it. Self-contained GTK4, so unlike the GNOME
    # Calendar/Contacts family it needs no evolution-data-server or
    # gnome-keyring to work outside GNOME.
    gnome-calculator

    # Ships alongside as the power option: units, currency conversion,
    # symbolic algebra. Better than gnome-calculator at everything except
    # having a labelled financial mode.
    qalculate-gtk
  ])
  ++ [
    # Apple Music, from the project's own flake rather than nixpkgs (it is not
    # in nixpkgs at all). Free, unlike Cider — see the input in flake.nix.
    #
    # Exposes bi-directional MPRIS over D-Bus as
    # org.mpris.MediaPlayer2.sidra, so the XF86AudioPlay/Next/Prev binds
    # already wired to playerctl in both compositors control it with no
    # extra configuration.
    inputs.sidra.packages.${pkgs.stdenv.hostPlatform.system}.default
  ];

  # script mode drops share/applications, so LibreOffice would otherwise be
  # invisible to the launcher. `soffice` handles every document type and takes
  # --writer/--calc/--impress if you want a specific module.
  xdg.desktopEntries.libreoffice = {
    name = "LibreOffice";
    genericName = "Office Suite";
    exec = "soffice %U";
    icon = "libreoffice-startcenter";
    terminal = false;
    categories = [
      "Office"
      "X-Sandboxed"
    ];
  };

  # Private windows as launcher entries of their own. Every browser's desktop
  # file already has a new-private-window action, but the launcher only lists
  # entries, not actions. Commands go through PATH so they pick up the
  # vivaldi override above and the system-wide firefox (modules/firefox.nix).
  xdg.desktopEntries.brave-private =
    privateWindow "Brave (Private)" "brave --incognito"
      "${pkgs.brave}/share/icons/hicolor/256x256/apps/brave-browser.png";
  xdg.desktopEntries.vivaldi-private =
    privateWindow "Vivaldi (Private)" "vivaldi --incognito"
      "${vivaldi}/share/icons/hicolor/256x256/apps/vivaldi.png";
  # 128px is the largest Firefox ships.
  xdg.desktopEntries.firefox-private =
    privateWindow "Firefox (Private)" "firefox --private-window"
      "${pkgs.firefox-unwrapped}/lib/firefox/browser/chrome/icons/default/default128.png";

  # Creates ~/Documents/obsidian_vault so the sandbox bind target exists before
  # the vault itself does. Without it, nixpak binds a non-existent path and
  # Obsidian opens to an empty picker.
  home.file."Documents/obsidian_vault/.keep".text = "";

  # Same problem as the obsidian vault above, different symptom: bwrap's
  # --bind-try silently skips a bind whose *source* doesn't exist on the
  # host, so a never-before-created ~/.config/libreoffice bind target
  # results in no config dir inside the sandbox at all. LibreOffice needs
  # to write its UserInstallation profile there before it can even create
  # its IPC pipe, so it dies immediately with "ERROR: no valid pipe path
  # found" instead of drawing a window — measured 2026-08-17.
  home.file.".config/libreoffice/.keep".text = "";

  # Same `--bind-try` trap again, and the reason Stremio kept losing its
  # addons and watch history: all three of its rw binds pointed at dirs that
  # had never been created on the host, so bwrap skipped every one and the
  # app wrote to its per-launch tmpfs instead. Creating them here is what
  # actually makes those binds take effect — see the ⚠️ block on stremio's
  # rw list above for the full mechanism and how it was measured.
  #
  # .local/share/stremio is the one that carries addons + history (WebKit
  # localStorage); .stremio-server is the streaming server's settings and
  # cache. .config/stremio is unused by stremio-linux-shell 1.1.4 — it never
  # creates it — but it's cheap to keep bound and pre-created so that a
  # future version reaching for it doesn't silently reintroduce this exact
  # bug.
  home.file.".local/share/stremio/.keep".text = "";
  home.file.".stremio-server/.keep".text = "";
  home.file.".config/stremio/.keep".text = "";

  # And once more, for every remaining app whose bind targets had never been
  # created. Auditing all of them against the host on 2026-09-21 turned up
  # five more dead binds — the four below plus okular's two rc files, which
  # need different handling and are dealt with after this. In each case the
  # path was simply missing, bwrap skipped the bind, and the app wrote to its
  # per-launch tmpfs: the state looks like it "resets" on every start because
  # it was never reaching disk at all. Signal is the only one of these that
  # had actually been used, so it is the only one where the bug had a chance
  # to show itself.
  #
  # .config/Signal is the whole Electron profile: config.json (which holds
  # the SQLCipher key), the sql/ message database, and the device linking
  # itself. Signal keeps its linking there rather than in a separate
  # credential store, which is why it asked to be re-linked every launch.
  #
  # .config/obsidian is app state — window layout, recent vaults, enabled
  # plugins — and is distinct from the vault directory pre-created above.
  # Both binds were listed on the obsidian entry; only the vault one worked.
  #
  # .local/share/TelegramDesktop is Telegram's session store, the same shape
  # of problem as Signal's: without it the QR code has to be re-scanned on
  # every start.
  #
  # .local/share/okular is the docdata directory that okular's own entry
  # above already calls out as "bind rw or none of it survives a restart".
  # The bind was right; the directory just never existed.
  #
  # .config/okular is the host side of okular's remapped bind — it appears
  # as ~/.config inside that sandbox, so okularrc, okularpartrc, kdeglobals
  # and anything else Okular writes all land under it. See the ⚠️ block on
  # okular's rw list above for why the config is remapped rather than bound
  # file by file.
  home.file.".config/Signal/.keep".text = "";
  home.file.".config/obsidian/.keep".text = "";
  home.file.".local/share/TelegramDesktop/.keep".text = "";
  home.file.".local/share/okular/.keep".text = "";
  home.file.".config/okular/.keep".text = "";

  # Keyboard-driven video. VLC is a mouse-first GUI; mpv is a window you shove
  # in a tiling slot and drive from the keyboard. With yt-dlp on PATH
  # (home/cli.nix) `mpv <url>` plays YouTube/Twitch directly — no browser tab,
  # and it tiles like any other window. This is the "TV while coding"
  # combination and now the default handler for local video files too; VLC
  # stays installed (above) for the times a mouse-first GUI is actually
  # wanted.
  #
  # target-colorspace-hint: mpv asks the compositor (via the Wayland
  # color-management protocol) what the display actually supports and
  # tone-maps or passes HDR through accordingly — this is the flag that lets
  # HDR content reach an HDR-capable output at all, see the Hyprland monitor
  # rule in home/hyprland.nix. Hyprland implements that protocol; niri (as
  # currently pinned — flake.lock rev 01be0e6, corresponding to release
  # 26.04) does not expose any HDR/color-management config yet, so this only
  # does anything in the Hyprland session — measured 2026-08-14 by reading
  # niri's own source, no `cm`/HDR fields exist on its Output config struct.
  # Checked again 2026-08-15: still true upstream through niri v26.04, and
  # per a maintainer this is blocked on Smithay adding the underlying
  # protocol support first (Smithay/smithay#1143), with no near-term
  # timeline. A community fork ("niri-spicy") carries an experimental HDR
  # branch, but it's pre-release quality and tracked outside niri-flake (our
  # `niri` input), so not worth adopting here — the practical answer for now
  # is to use the Hyprland session when HDR actually matters and niri
  # otherwise.
  # hwdec: HDR content is virtually always 10-bit HEVC/AV1; software
  # decoding that is a good way to cook the laptop, hardware decode is not
  # optional here.
  programs.mpv = {
    enable = true;
    config = {
      hwdec = "auto-safe";
      target-colorspace-hint = "yes";
    };
  };

  # foot, moved here from modules/desktop.nix (see the comment there).
  # Bindings are left at stock defaults on purpose: foot's out-of-the-box
  # bindings already are the X11 clipboard model. Dragging a selection copies
  # it to the primary selection, BTN_MIDDLE — a 3-finger tap on this
  # trackpad — pastes primary back, and Control+Shift+c/v are the clipboard
  # pair. Shift+drag (foot's `selection-override-modifiers`) takes the
  # selection back from a TUI that has grabbed the mouse, which is what makes
  # copying out of helix work.
  programs.foot = {
    enable = true;

    # 5% transparent, to sit over noctalia's blurred backdrop
    # (modules/noctalia.nix). This is the only setting overridden here.
    #
    # alpha applies to the *background colour* only — text and any cell with
    # an explicit background stay opaque, so legibility does not depend on
    # what is behind the window. It also needs the compositor to blend; niri
    # and Hyprland both do, Plasma's Wayland session does too.
    settings.colors-dark.alpha = 0.95;
    settings.colors-light.alpha = 0.95;

    # Colours come from noctalia's foot template (modules/noctalia.nix). The
    # theme file sets no alpha, so the two lines above still hold.
    settings.main.include = "~/.config/foot/themes/noctalia";
  };

  # Double-clicking a text file opens helix in foot, rooted at that file's
  # directory. Two things make the obvious approaches unreliable:
  #
  #   - The packaged Helix.desktop is `Terminal=true`, which hands "find a
  #     terminal" to whatever launched it. There is no agreed answer on a bare
  #     Wayland compositor: GIO hunts for gnome-terminal/xterm and gives up if
  #     neither is installed (neither is, here), while KIO reads KDE's own
  #     TerminalApplication setting. Under niri or Hyprland that is a coin
  #     flip, so this entry is `terminal = false` and names foot itself.
  #   - Exec= is not shell-interpreted, so the working directory cannot be
  #     derived from %F inline — hence the wrapper script.
  #
  # This reuses the desktop ID `Helix.desktop` rather than adding a second
  # entry: ~/.local/share/applications outranks the profile for a given ID, so
  # this SHADOWS the packaged entry instead of sitting beside it in the
  # launcher. Which also means the packaged MimeType= line disappears with it —
  # the associations now come from modules/mime.nix, same as LibreOffice.
  xdg.desktopEntries.Helix = {
    name = "Helix";
    genericName = "Text Editor";
    icon = "helix";
    terminal = false;
    categories = [
      "Utility"
      "TextEditor"
      "Development"
    ];
    exec = "${pkgs.writeShellScript "helix-in-foot" ''
      # The file manager passes absolute paths, so the first argument's parent
      # is the directory to start in — that is what makes helix's file picker
      # and :open land somewhere useful rather than in $PWD of the compositor.
      # No arguments means this came from the launcher, not from a file.
      if [ "$#" -gt 0 ]; then
        dir=$(${pkgs.coreutils}/bin/dirname -- "$1")
      else
        dir=$HOME
      fi

      # No `--` before hx: foot stops parsing options at the first non-option
      # argument and treats the rest as the command, so the separator is both
      # unnecessary and not accepted consistently across foot versions.
      exec ${pkgs.foot}/bin/foot \
        --app-id=helix \
        --working-directory="$dir" \
        ${pkgs.helix}/bin/hx "$@"
    ''} %F";
  };

  # Deliberately empty. Every actual default lives in modules/mime.nix
  # (/etc/xdg/mimeapps.list); this exists only so ~/.config/mimeapps.list is a
  # read-only store symlink instead of a file Brave and Vivaldi take turns
  # rewriting. An empty [Default Applications] claims no mimetype, so every
  # lookup falls through to the system file — read the header of
  # modules/mime.nix before adding anything here, because anything that IS
  # added outranks the system defaults for that one mimetype.
  #
  # The video associations that used to be here never took effect: this option
  # was left at its default of false, so home-manager wrote no file at all.
  #
  # Enabling this also takes over ~/.local/share/applications/mimeapps.list —
  # home-manager points the deprecated location at the same store file.
  xdg.mimeApps.enable = true;

  # Browsers are installed the ordinary way on purpose. They keep full access
  # to $HOME, same as on any other distro — sandboxing them is Tier 2 and is
  # parked until there is a working system to iterate on.
  #
  # Worth being precise about what is and isn't lost: all three still have
  # their own internal sandbox (site isolation), which is what protects the
  # browser from the web. What's absent is the outer cage that would protect
  # ~/.ssh and ~/code from the browser.
  #
  # ***
  #
  # Two things that should already work, because of config elsewhere:
  #   - Wayland natively — NIXOS_OZONE_WL=1 is set in modules/hyprland.nix and
  #     applies session-wide, not just under Hyprland.
  #   - Screenshare and camera for the throwaway Brave conferencing profile,
  #     via xdg-desktop-portal + pipewire (modules/desktop.nix, audio.nix).
  #     This is the case that would have been hardest to get through a
  #     sandbox, and unsandboxed it is simply the normal path.
  #
  # If Vivaldi won't play H.264/proprietary media, it wants
  # `vivaldi-ffmpeg-codecs` alongside it. Not added pre-emptively.
}
