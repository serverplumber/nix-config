{ pkgs, ... }:
# How every browser is set up, as opposed to which are installed — that is
# home/gui.nix. Lives under home/ because it is user-facing taste, but is a
# NixOS module (imported from hosts/laptop/default.nix): Chromium-family
# browsers read policy only from /etc/<browser>/policies, and Firefox's
# policies.json is written by the NixOS programs.firefox. The launchers at the
# bottom are home-manager, reached through home-manager.users.
#
# ***
#
# Policy rather than profile prefs throughout, because policy is the one
# setting a browser can't override at runtime: onboarding prompts and "reset
# settings" put prefs back, while a managed policy greys the toggle out.
# Changing one means editing this file. brave://policy, vivaldi://policy,
# chrome://policy (Neo) and about:policies show what was picked up.
#
# Each Chromium-family browser compiles in its own path: /etc/brave,
# /etc/vivaldi, and BrowserOS neo the stock /etc/chromium. They are written
# directly rather than through programs.chromium, which writes the same
# policies to /etc/chromium, /etc/opt/chrome and /etc/brave at once — Neo's
# settings would land in Brave.
#
# Extensions are fetched from their stores at browser start and kept current
# there, not pinned by nix: the pinned routes are package sources outside
# nixpkgs, and a blocklist engine is better kept current than pinned.
#
# Bitwarden goes only where there is something to log into: Brave and Neo.
let
  browseros-neo = pkgs.callPackage ../../pkgs/browseros-neo.nix { };
  greyscaleIcon = pkgs.callPackage ../../pkgs/greyscale-icon.nix { };

  chromeWebStore = id: "${id};https://clients2.google.com/service/update2/crx";
  bitwarden = "nngceckbapebfimnlniiiahkandclblb";
  ublockLite = "ddkjiahejlhfcafbddmgiahcphecmpfh";

  # Set in every Chromium-family browser; Firefox's equivalents are in its
  # own schema below.
  everyChromium = {
    # Bitwarden holds the passwords, so the built-in manager never offers to
    # save one.
    PasswordManagerEnabled = false;

    DefaultSearchProviderEnabled = true;
    DefaultSearchProviderName = "DuckDuckGo";
    DefaultSearchProviderKeyword = "duckduckgo.com";
    DefaultSearchProviderSearchURL = "https://duckduckgo.com/?q={searchTerms}";
    DefaultSearchProviderSuggestURL = "https://duckduckgo.com/ac/?q={searchTerms}&type=list";
  };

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
  ### Brave — the default browser (modules/mime.nix). Strips the upsells;
  ### Tor windows, Speedreader and the Wayback prompt stay, being privacy and
  ### reading tools rather than products being sold.
  environment.etc."brave/policies/managed/policies.json".text = builtins.toJSON (
    everyChromium
    // {
      BraveRewardsDisabled = true;
      BraveWalletDisabled = true;
      BraveVPNDisabled = true;
      BraveAIChatEnabled = false;
      BraveNewsDisabled = true;
      BraveTalkDisabled = true;
      BravePlaylistEnabled = false;

      # Telemetry: P3A analytics, the daily usage ping, and Web Discovery
      # (opt-in page-visit reporting for Brave Search).
      BraveP3AEnabled = false;
      BraveStatsPingEnabled = false;
      BraveWebDiscoveryEnabled = false;

      # The desktop-app pairing needs nothing here: bitwarden-desktop writes
      # its own native-messaging manifest into Brave's profile.
      ExtensionInstallForcelist = [ (chromeWebStore bitwarden) ];
    }
  );

  ### Vivaldi. Its search engines are its own system layered over
  ### Chromium's, so check the address bar, not just vivaldi://policy.
  environment.etc."vivaldi/policies/managed/policies.json".text = builtins.toJSON everyChromium;

  ### BrowserOS neo. Nothing else here reads /etc/chromium, so this is Neo's
  ### alone.
  environment.etc."chromium/policies/managed/policies.json".text = builtins.toJSON (
    everyChromium
    // {
      # uBO Lite because a Chromium 155 base no longer loads Manifest V2
      # extensions at all. No blocklist alongside: Neo bundles two
      # extensions of its own, updated from cdn.browseros.com, and
      # ExtensionInstallBlocklist "*" or ExtensionInstallSources would cut
      # off the agent features.
      ExtensionInstallForcelist = map chromeWebStore [
        ublockLite
        bitwarden
      ];

      # Telemetry and the Google-side services a Chromium build still calls.
      MetricsReportingEnabled = false;
      UrlKeyedAnonymizedDataCollectionEnabled = false;
      SafeBrowsingExtendedReportingEnabled = false;
      SpellCheckServiceEnabled = false;
      FeedbackSurveysEnabled = false;

      # Nags. The default-browser prompt could never succeed anyway:
      # modules/mime.nix owns every default.
      PromotionsEnabled = false;
      DefaultBrowserSettingEnabled = false;
    }
  );

  # bitwarden-desktop writes this manifest into each browser's profile only
  # for browsers it knows, and ~/.config/browser-claw isn't one. The
  # system-wide directory sidesteps that; the origins are the desktop app's
  # own list.
  environment.etc."chromium/native-messaging-hosts/com.8bit.bitwarden.json".text = builtins.toJSON {
    name = "com.8bit.bitwarden";
    description = "Bitwarden desktop <-> browser bridge";
    path = "${pkgs.bitwarden-desktop}/libexec/desktop_proxy";
    type = "stdio";
    allowed_origins = [
      "chrome-extension://${bitwarden}/"
      "chrome-extension://hccnnhgbibccigepcmlgppchkpfdophk/"
      "chrome-extension://jbkfoedolllekgbhcbcoahefnbanhhlh/"
      "chrome-extension://ccnckbpmaceehanjmeomladnmlffdjgn/"
    ];
  };

  ### Firefox, hardened by policy rather than by switching to a fork:
  ### LibreWolf is mostly this same config, and Zen lags Firefox's security
  ### releases while its UI patches get rebased. This is also where Firefox
  ### is installed — NixOS ties the package to the policy writer.
  ###
  ### programs.firefox.preferences becomes the Preferences policy, which
  ### Firefox honours only for an allowlist of pref prefixes
  ### (modules/policies/Policies.sys.mjs in omni.ja) — notably not
  ### privacy.resistFingerprinting, which is left off anyway: it forces UTC
  ### and letterboxing and breaks too many sites.
  programs.firefox = {
    enable = true;

    policies = {
      DisableTelemetry = true;
      DisableFirefoxStudies = true;
      DontCheckDefaultBrowser = true;
      PasswordManagerEnabled = false; # Bitwarden holds the passwords

      EnableTrackingProtection = {
        Value = true;
        Category = "strict";
        Locked = true;
      };
      HttpsOnlyMode = "force_enabled";

      SearchEngines = {
        Default = "DuckDuckGo";
        DefaultPrivate = "DuckDuckGo";
      };

      # Upsells, sponsored content, and anything else Mozilla puts in front
      # of you to read. The new tab keeps only search and your own shortcuts.
      FirefoxHome = {
        Search = true;
        TopSites = true;
        SponsoredTopSites = false;
        Highlights = false;
        Pocket = false;
        Stories = false; # "Popular today"
        SponsoredPocket = false;
        SponsoredStories = false;
        Weather = false;
        Snippets = false;
        Widgets.Enabled = false;
        Locked = true;
      };
      OverrideFirstRunPage = "";
      OverridePostUpdatePage = "";
      NoDefaultBookmarks = true;
      FirefoxSuggest = {
        SponsoredSuggestions = false;
        ImproveSuggest = false;
        Locked = true;
      };
      UserMessaging = {
        ExtensionRecommendations = false;
        FeatureRecommendations = false;
        MoreFromMozilla = false;
        WhatsNew = false;
        UrlbarInterventions = false;
        FirefoxLabs = false;
        SkipOnboarding = true;
        Locked = true;
      };
      GenerativeAI = {
        Enabled = false;
        Locked = true;
      };

      ExtensionSettings."uBlock0@raymondhill.net" = {
        installation_mode = "force_installed";
        install_url = "https://addons.mozilla.org/firefox/downloads/latest/ublock-origin/latest.xpi";
      };

      # uBO's managed storage. Both keys replace rather than add, on every
      # start, so filters and lists belong here, not in the dashboard.
      "3rdparty".Extensions."uBlock0@raymondhill.net".toOverwrite = {
        filters = [
          # Wikipedia's donation banners, which CentralNotice injects here.
          "wikipedia.org###centralNotice"
        ];

        # uBO's default-on lists (the entries in its assets/assets.json
        # without "off": true) — they must be restated, since this replaces
        # the whole selection — plus the EasyList/uBO cookie-notice pair.
        # Cookie notices are hidden, not answered: Firefox's own
        # reject-for-you service (cookiebanners.*) is gone from current
        # releases, so there is nothing left that clicks "reject".
        filterLists = [
          "user-filters"
          "ublock-filters"
          "ublock-badware"
          "ublock-privacy"
          "ublock-unbreak"
          "ublock-quick-fixes"
          "easylist"
          "easyprivacy"
          "urlhaus-1"
          "plowe-0"

          "fanboy-cookiemonster"
          "ublock-cookies-easylist"

          # EasyList – Annoyances: donation appeals ("support the Guardian"),
          # newsletter, notification, chat and AI widgets.
          "easylist-annoyances"
          "easylist-newsletters"
          "easylist-notifications"
          "easylist-chat"
          "fanboy-ai-suggestions"
        ];
      };
    };

    preferences = {
      "privacy.globalprivacycontrol.enabled" = true;
      "privacy.fingerprintingProtection" = true;

      # Connections made to pages that were never clicked.
      "network.prefetch-next" = false;
      "network.dns.disablePrefetch" = true;
      "network.predictor.enabled" = false;
    };
  };

  ### Private windows as launcher entries of their own. Every browser's
  ### desktop file already has a new-private-window action, but the launcher
  ### only lists entries, not actions. Commands go through PATH so they pick
  ### up the vivaldi override in home/gui.nix.
  home-manager.users.stablefly.xdg.desktopEntries = {
    brave-private =
      privateWindow "Brave (Private)" "brave --incognito"
        "${pkgs.brave}/share/icons/hicolor/256x256/apps/brave-browser.png";
    vivaldi-private =
      privateWindow "Vivaldi (Private)" "vivaldi --incognito"
        "${pkgs.vivaldi}/share/icons/hicolor/256x256/apps/vivaldi.png";
    browseros-neo-private =
      privateWindow "BrowserOS neo (Private)" "browserclaw --incognito"
        "${browseros-neo}/share/icons/hicolor/256x256/apps/browserclaw.png";
    # 128px is the largest Firefox ships.
    firefox-private =
      privateWindow "Firefox (Private)" "firefox --private-window"
        "${pkgs.firefox-unwrapped}/lib/firefox/browser/chrome/icons/default/default128.png";
  };
}
