{ config, pkgs, ... }:
let
  # See the JetBrains package comment below for what this works around.
  # Has to run as a postFixupHooks entry, not a plain postFixup string:
  # genericBuild's runHook invokes the postFixup *variable* before the
  # postFixupHooks *array* (autoPatchelfHook registers itself into that
  # array) — a plain postFixup patch gets silently clobbered when
  # autoPatchelf runs its own pass afterwards and re-derives the same bad
  # rpath. Appending to the array from preFixup (which does run first)
  # guarantees this runs last instead. Verified 2026-08-15 by rebuilding
  # both ways and diffing the resulting RUNPATH.
  jetbrainsFixDeadRpath =
    pkg:
    pkg.overrideAttrs (old: {
      preFixup = ''
        ${old.preFixup or ""}
        _fixDeadSelfcontainedRpath() {
          local goodLibs="${
            pkgs.lib.makeLibraryPath [
              pkgs.libGL
              pkgs.libx11
              pkgs.fontconfig
              pkgs.stdenv.cc.cc.lib
              pkgs.zlib
            ]
          }"
          local rel
          for rel in \
            lib/skiko-awt-runtime-all/libskiko-linux-x64.so \
            plugins/code-provenance/lib/chatter-native/linux-x86_64/chatter \
            plugins/python-ce/helpers/pydev/pydevd_attach_to_process/attach_linux_amd64.so
          do
            local f="$out/${pkg.pname}/$rel"
            if [ -f "$f" ]; then
              patchelf --set-rpath "$goodLibs" "$f"
            fi
          done
        }
        postFixupHooks+=(_fixDeadSelfcontainedRpath)
      '';
    });

  # Launching a JetBrains IDE from a terminal is the whole point — it's how
  # the IDE inherits the calling shell's env (project devShell/direnv), which
  # a desktop-file launch never would. But run plain, the IDE ties up that
  # terminal until it quits, and everything it prints to stdout/stderr (JVM
  # crashes, plugin errors, the dead-RPATH class of bug fixed above) just
  # scrolls past and is gone. This wraps the launcher so it detaches
  # immediately and logs somewhere that outlives the terminal.
  #
  # `lib.hiPrio` makes this win the home.packages profile's bin/<name>
  # collision against the real IDE package below it in the same list — that
  # package is still installed in full (icons, desktop entry, every other
  # bin/* helper), only its own bin/<name> entry loses the collision.
  #
  # setsid fully detaches the IDE into its own session (survives the
  # terminal closing) without touching its inherited environment at all —
  # no env -i, no re-exec through a login shell — so whatever devShell/
  # direnv env the calling shell had is exactly what the IDE gets.
  jetbrainsCliWrapper =
    pkg: binName:
    pkgs.lib.hiPrio (
      pkgs.writeShellScriptBin binName ''
        logDir="$HOME/.local/state/jetbrains-logs"
        ${pkgs.coreutils}/bin/mkdir -p "$logDir"
        logFile="$logDir/${binName}-$(${pkgs.coreutils}/bin/date +%Y%m%d-%H%M%S)-$$.log"
        ${pkgs.util-linux}/bin/setsid "${pkg}/bin/${binName}" "$@" \
          > "$logFile" 2>&1 < /dev/null &
        disown
        ${pkgs.coreutils}/bin/ln -sf "$logFile" "$logDir/${binName}-latest.log"
        echo "${binName} started in background (pid $!) — logging to $logFile"
      ''
    );
in
{
  # Language-AGNOSTIC tooling. The distinction that matters: everything here
  # is wanted on $PATH in every project, which is exactly what disqualifies
  # compilers and runtimes — those belong in per-project devShells, not here.

  # The keystone. Without direnv the no-global-toolchains rule is just an
  # inconvenience; with it, cd'ing into a repo is the whole workflow.
  programs.direnv = {
    enable = true;
    nix-direnv.enable = true;
    enableFishIntegration = true;
  };

  programs.helix = {
    enable = true;
    # Written by noctalia's helix template (modules/noctalia.nix). Its
    # transparent background is what lets foot's alpha show through.
    settings.theme = "noctalia";
    # .git/info/exclude hides files from git, not from the editor.
    settings.editor.file-picker.git-exclude = false;

    # rumdl lints and reflows markdown to the width on save. It is the only
    # markdown server: setting the list replaces Helix's default of marksman
    # and markdown-oxide, whose link navigation is for Obsidian vaults, which
    # are edited in Obsidian. Its settings are the user config below.
    languages = {
      language-server.rumdl = {
        command = "${pkgs.rumdl}/bin/rumdl";
        args = [ "server" ];
      };
      language = [
        {
          name = "markdown";
          text-width = 75;
          auto-format = true;
          language-servers = [ "rumdl" ];
        }
        # The same nixfmt the Claude hook runs. nil is dropped from the
        # default list rather than installed: nixd covers it.
        {
          name = "nix";
          language-servers = [ "nixd" ];
          formatter.command = "${pkgs.nixfmt}/bin/nixfmt";
          auto-format = true;
        }
        # ruff's server formats. The default server list stays, so a
        # project's own type checker is still picked up through direnv.
        {
          name = "python";
          auto-format = true;
        }
        # Single servers: drops tombi, and the ansible server for yaml.
        {
          name = "toml";
          language-servers = [ "taplo" ];
          auto-format = true;
        }
        {
          name = "yaml";
          language-servers = [ "yaml-language-server" ];
          auto-format = true;
        }
        {
          name = "json";
          auto-format = true;
        }
        {
          name = "just";
          auto-format = true;
        }
      ];
    };

    # On Helix's own PATH, so its built-in server definitions find them.
    # Go is absent on purpose: it comes from each project's devShell.
    extraPackages = with pkgs; [
      taplo
      yaml-language-server
      vscode-langservers-extracted
      just-lsp
    ];
  };

  # rumdl's google preset (`rumdl init --preset google`), reflowed to 75
  # columns. As the user-level config it is read by both the LSP above and
  # the Claude hook in ./claude-code.nix, and a repo's own .rumdl.toml still
  # wins over it.
  xdg.configFile."rumdl/rumdl.toml".source = (pkgs.formats.toml { }).generate "rumdl.toml" {
    global = {
      exclude = [
        ".git"
        ".github"
        "node_modules"
        "vendor"
        "dist"
        "build"
        "CHANGELOG.md"
        "LICENSE.md"
      ];
      respect-gitignore = true;
    };
    MD003.style = "atx";
    MD004.style = "dash";
    MD007.indent = 4;
    MD009.strict = true;
    MD013 = {
      line-length = 75;
      reflow = true;
      code-blocks = false;
      tables = false;
    };
    MD026.punctuation = ".,;:!。，；：！";
    MD046.style = "fenced";
    MD049.style = "underscore";
    MD050.style = "asterisk";
  };

  # On trial as the ACP host for Claude Code: the agent runs in a panel and
  # its edits land as reviewable diffs in the buffer, not in a terminal.
  #
  # Settings stay mutable (the module default): home-manager merges these
  # keys into settings.json on activation and Zed may write the rest, so
  # tweaks made in the UI while trying it out are not refused. Anything
  # worth keeping gets copied back here.
  #
  # No noctalia template exists for Zed, so it keeps a stock theme.
  programs.zed-editor = {
    enable = true;

    # Nix syntax and LSP wiring. The language server itself is nixd from
    # PATH (modules/workstation.nix); `!nil` stops the extension fetching
    # nil as a fallback.
    extensions = [ "nix" ];

    userSettings = {
      # Helix keybindings, so the editor's grammar is the one already in use.
      # Implies vim_mode.
      helix_mode = true;

      buffer_font_family = "JetBrainsMono Nerd Font";

      # The nix store, not Zed, decides the version.
      auto_update = false;
      telemetry = {
        diagnostics = false;
        metrics = false;
      };

      # The nixpkgs adapter rather than the one Zed fetches from npm at first
      # use: pinned by the flake and nothing downloaded at runtime. Pointed at
      # the same Claude Code that programs.claude-code installs, so the
      # ~/.claude settings, permissions and hooks in ./claude-code.nix apply
      # unchanged inside Zed.
      agent_servers."Claude Code" = {
        type = "custom";
        command = "${pkgs.claude-agent-acp}/bin/claude-agent-acp";
        env.CLAUDE_CODE_EXECUTABLE = "${config.programs.claude-code.finalPackage}/bin/claude";
      };

      languages.Nix = {
        language_servers = [
          "nixd"
          "!nil"
        ];
        formatter.external.command = "${pkgs.nixfmt}/bin/nixfmt";
      };

      # Option completion from this flake's own evaluated configuration,
      # rather than from a generic nixpkgs. Evaluated lazily by nixd on
      # first request; a broken flake only costs completion, not the editor.
      lsp.nixd.settings =
        let
          flake = ''(builtins.getFlake "${config.home.homeDirectory}/code/nix-config")'';
        in
        {
          nixpkgs.expr = "import ${flake}.inputs.nixpkgs { }";
          options = {
            nixos.expr = "${flake}.nixosConfigurations.laptop.options";
            home-manager.expr = "${flake}.homeConfigurations.stablefly.options";
          };
        };
    };
  };

  home.packages = with pkgs; [
    ### forges
    gh
    glab

    ### linters / formatters — language-specific but small and always wanted
    shellcheck
    ruff
    mdformat
    golangci-lint # loads packages with the project's own go, from its devShell
    (import ./golangci.nix { inherit pkgs; }).init

    ### task runner — this repo and krump both use it
    just

    ### data wrangling
    jq
    yq-go # NB: nixpkgs `yq` is the python jq wrapper; this is mikefarah's Go one

    ### per-project python lives in devShells; uv is the tool that manages it,
    ### which makes uv itself a dev tool rather than a toolchain
    uv

    # ***

    ### JetBrains. All three are the UNIFIED distributions — JetBrains merged
    ### the Community/Ultimate split in mid-2025, so there is one package per
    ### IDE and you activate it with your licence. The `-ultimate`,
    ### `-community` and `-professional` variants all throw on eval now.
    ###
    ### RubyMine deliberately absent — not writing Ruby.
    ###
    ### jetbrainsFixDeadRpath works around a nixpkgs packaging gap shared by
    ### all three 2026.2 builds. The shared JetBrains linux builder
    ### (`rm -rf $out/$pname/plugins/remote-dev-server/selfcontained/` in its
    ### installPhase) deletes a directory of vendored libGL/libX11/
    ### fontconfig/libstdc++/zlib copies from $out — but that's *after*
    ### autoPatchelfHook has already indexed it from the still-present build
    ### sandbox copy at /build/<ide>-<version>/plugins/remote-dev-server/
    ### selfcontained/lib, so any bundled .so whose deps only resolve there
    ### gets an RPATH pointing at a directory that no longer exists once the
    ### sandbox is torn down — even though libGL, libx11, fontconfig and
    ### stdenv.cc.cc are already in this builder's own buildInputs and would
    ### resolve correctly if autoPatchelf preferred them instead.
    ###
    ### First noticed 2026-08-15 as PyCharm's first-ever launch on this
    ### machine appearing to hang on network: lib/skiko-awt-runtime-all/
    ### libskiko-linux-x64.so backs a Compose-rendered UI piece under the
    ### new remote-dev-server backend/frontend split, its RPATH was made up
    ### *entirely* of the dead path, and every native call into it threw
    ### UnsatisfiedLinkError on RenderNodeContext_nMake instead of the UI
    ### element it was drawing ever completing. Auditing the rest of the
    ### tree while tracking that down turned up two more files with the
    ### identical dead-RPATH problem: code-provenance's `chatter` helper
    ### (needs libz) and PyCharm-only pydevd's `attach_linux_amd64.so`
    ### (Attach to Process debugging, needs libstdc++). Same bug, same fix,
    ### applied wherever each file actually exists — the plugin set differs
    ### per IDE (`chatter` ships with idea but not goland; pydevd's
    ### attach-to-process helper only ships with pycharm).
    (jetbrainsFixDeadRpath jetbrains.idea) # 2026.2.0.1 — Ultimate via licence
    (jetbrainsFixDeadRpath jetbrains.goland) # 2026.2.0.1
    (jetbrainsFixDeadRpath jetbrains.pycharm) # 2026.2

    # CLI launchers — see jetbrainsCliWrapper above for why these exist.
    # Backgrounds the IDE and logs to ~/.local/state/jetbrains-logs instead
    # of blocking/spamming whatever terminal `idea .` etc. was run from.
    (jetbrainsCliWrapper (jetbrainsFixDeadRpath jetbrains.idea) "idea")
    (jetbrainsCliWrapper (jetbrainsFixDeadRpath jetbrains.goland) "goland")
    (jetbrainsCliWrapper (jetbrainsFixDeadRpath jetbrains.pycharm) "pycharm")

    ### These are large and unfree. allowUnfree is already set for the NVIDIA
    ### driver, so nothing extra is needed — but if a downloaded IDE plugin or
    ### bundled toolchain refuses to run, that is a nix-ld question
    ### (modules/nix-ld.nix), not a packaging problem.
  ];
}
