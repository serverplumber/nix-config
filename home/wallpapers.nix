{ config, pkgs, ... }:
let
  wallhaven-wallpapers = pkgs.callPackage ../pkgs/wallhaven-wallpapers.nix { };

  # noctalia isn't a nixpkgs attribute — it comes from the flake input's home
  # module — so the binary is passed in explicitly, the same way
  # modules/sdbackup.nix reaches for it.
  wallpaper-pool-link = pkgs.callPackage ../pkgs/wallpaper-pool-link.nix {
    noctalia = config.programs.noctalia.package;
  };
  wallpaper-blackout = pkgs.callPackage ../pkgs/wallpaper-blackout.nix {
    noctalia = config.programs.noctalia.package;
    inherit wallpaper-pool-link;
  };
  wallpaper-save = pkgs.callPackage ../pkgs/wallpaper-save.nix {
    noctalia = config.programs.noctalia.package;
    inherit wallpaper-pool-link;
  };

  # Both sources fill the same directory and want the same failure handling,
  # so the unit shape is written once. What differs is only the name, the
  # description and the binary.
  #
  # Restart=on-failure is load-bearing for both: it stands in for
  # network-online.target (a system-manager unit, not reliably visible to the
  # user session that would need to gate on it). Five tries over five minutes
  # covers a laptop that logged in before the wifi associated. reddit's 429s
  # are not its job; pkgs/reddit-wallpapers.nix waits those out itself.
  # Exit 69 is the script saying no retry can help (a 4xx such as a gone
  # subreddit), so it fails once instead of five times.
  refreshService = description: program: {
    Unit = {
      Description = description;
      StartLimitIntervalSec = 300;
      StartLimitBurst = 5;
    };
    Service = {
      Type = "oneshot";
      ExecStart = program;
      Restart = "on-failure";
      RestartSec = 30;
      RestartPreventExitStatus = 69;
      # WALLHAVEN_API_KEY and REDDIT_SUBREDDIT; see each package. `-` means
      # "skip silently if absent".
      EnvironmentFile = "-%h/.config/wallpaper-pool/env";
      # ~/.local/state/wallpaper-pool-state, passed in as $STATE_DIRECTORY:
      # both pools' images and the reddit marks. Not plain `wallpaper-pool`:
      # with ~/.config/wallpaper-pool present, systemd takes that for a
      # pre-254 state directory and symlinks to it instead.
      StateDirectory = "wallpaper-pool-state";
      # Rebuild the ~/Pictures/Wallpapers/rotation arc after either pool changes.
      # Skipped when ExecStart fails, which leaves the old links in place.
      ExecStartPost = pkgs.lib.getExe wallpaper-pool-link;
    };
  };

  # At login and at midnight, and only if the machine is up: no
  # Persistent=true, so a laptop that was asleep or off at 00:00 does not fire
  # a catch-up run the moment it comes back — the login-time run already
  # covers that case, and firing both would just mean two refreshes in a
  # minute.
  #
  # The login run is OnStartupSec rather than the service being WantedBy
  # default.target: home-manager's sd-switch starts every inactive unit wanted
  # by an active target on each switch, and a oneshot is inactive between
  # runs, so switch would block on a network fetch. A timer is already active,
  # so switch leaves it alone.
  #
  # The jitter is per-unit, applies to both triggers, and keeps the two
  # sources off the same instant.
  refreshTimer = description: {
    Unit.Description = description;
    Timer = {
      OnStartupSec = 0;
      OnCalendar = "*-*-* 00:00:00";
      RandomizedDelaySec = "5m";
    };
    Install.WantedBy = [ "timers.target" ];
  };
in
{
  # noctalia ships a Wallhaven panel, but it's an interactive search-and-pick
  # UI, not a curation feature — there's nothing there to drive declaratively.
  # Cheaper to just refresh a capped pool of top wallpapers on disk and let
  # noctalia's existing directory-based random rotation pick from it like any
  # other local wallpaper. That the pool then also accepts a second source
  # (reddit) for free is the payoff of having gone that way.
  #
  # The three directory settings that point noctalia at this pool are declared
  # in modules/noctalia.nix — NOT set by hand in the Settings UI, which is how
  # `directory` ended up empty (and therefore meaning all of ~/Pictures, camera
  # roll included) while only the light/dark pair were right.
  #
  # This stays on the home side rather than moving in with them: these are
  # plain user units running downloaders, with nothing noctalia-specific in
  # them, and keeping them here means the pool still refreshes under the
  # standalone home profile, which does not get modules/.
  systemd.user.services = {
    wallhaven-wallpapers = refreshService "Refresh the wallhaven toplist wallpaper pool" (
      pkgs.lib.getExe wallhaven-wallpapers
    );
    # Off: reddit 404s its anonymous RSS feeds now, the last unauthenticated
    # route pkgs/reddit-wallpapers.nix had. The reddit_* images already
    # pooled stay — wallpaper-pool-link keeps linking them and the wallhaven
    # cap never touches them.
  };

  systemd.user.timers = {
    wallhaven-wallpapers = refreshTimer "Nightly wallhaven wallpaper pool refresh";
  };

  # ***

  # Mod+Alt+B: black background, rotation off — and the same key back again.
  # Mod+Ctrl+Alt+B: keep the current wallpaper (pkgs/wallpaper-save.nix).
  #
  # Alt+b rather than plain b because plain Mod+B is the SD-card backup run
  # (modules/sdbackup.nix) and stays that way.
  #
  # The binds live here rather than in home/{niri,hyprland}.nix for the reason
  # modules/sdbackup.nix's header gives about its own: this is one small
  # feature, and the script, the reason it exists and the keys that reach it
  # should be one file to read and one file to delete. Both compositor files
  # are signposted at their lock binds so nobody hunts for a missing bind.
  #
  # Not bound under Plasma. noctalia isn't started there (see
  # modules/plasma.nix), so there is no wallpaper daemon to talk to and
  # nothing this script could do — unlike sdbackup, which has a real Plasma
  # equivalent via loginctl and therefore does bind all three.
  programs.niri.settings.binds =
    let
      inherit (config.lib.niri.actions) spawn;
    in
    {
      # Lowercase `b`, as in modules/sdbackup.nix: niri treats Mod+B and Mod+b
      # as the same bind, and the capital would imply a Shift that is not
      # actually pressed. Mod+Alt+b is a genuinely distinct bind from Mod+b,
      # so the two coexist without a duplicate-keybind error.
      "Mod+Alt+b".action = spawn "${pkgs.lib.getExe wallpaper-blackout}";
      "Mod+Ctrl+Alt+b".action = spawn "${pkgs.lib.getExe wallpaper-save}";
    };

  # `extraConfig` is a `lines` option with no override mechanism, so this must
  # not collide with home/hyprland.nix or modules/sdbackup.nix — both of which
  # append to this same option. "SUPER + ALT + b" and "SUPER + CTRL + ALT + b"
  # are free in both: sdbackup owns plain "SUPER + b", and hyprland.nix owns
  # "SUPER + ALT + Backspace" and only h/j/k/l under CTRL + ALT.
  wayland.windowManager.hyprland.extraConfig = ''

    -------------------------------------------------------- wallpaper blackout
    -- Black, static background ⇄ the rotating pool — see home/wallpapers.nix.
    hl.bind("SUPER + ALT + b", hl.dsp.exec_cmd(${builtins.toJSON "${pkgs.lib.getExe wallpaper-blackout}"}))
    -- Keep the current wallpaper out of the pool's eviction.
    hl.bind("SUPER + CTRL + ALT + b", hl.dsp.exec_cmd(${builtins.toJSON "${pkgs.lib.getExe wallpaper-save}"}))
  '';
}
