{ config, pkgs, ... }:
# FIDO2 / smartcard security keys: PAM unlock, OpenPGP, PIV. SSH needs nothing
# here — nixpkgs' openssh is built --with-security-key-builtin, so ed25519-sk
# keys work with the existing ssh-agent (home/cli.nix).
#
# Dormant without a key: pam_u2f finds no enrolment (or no device) and fails,
# which `sufficient` ignores, so every stack falls straight through to the
# password. pcscd is socket-activated and scdaemon only starts on a card
# command, so neither runs until something asks for a card.
#
# Enrolment is state, not config — the mapping file stays in $HOME, out of this
# public repo:
#   fido2-token -S /dev/hidrawN       # set the FIDO2 PIN (see pinverification)
#   mkdir -p ~/.config/Yubico
#   pamu2fcfg -o pam://stablefly -i pam://stablefly > ~/.config/Yubico/u2f_keys
#   (add a backup key: same again with -n, appended with >>)
{
  environment.systemPackages = with pkgs; [
    libfido2 # fido2-token: set/change PIN, list/delete resident creds, reset
    pam_u2f # pamu2fcfg
    opensc # PIV over PKCS#11, for keys that carry the applet
  ];

  # OpenPGP and PIV are CCID applets. pcscd owns the reader so gpg, opensc and
  # anything else share it. FIDO2 itself is hidraw and needs no rule:
  # systemd's 60-fido-id.rules already tags FIDO tokens for uaccess.
  services.pcscd.enable = true;

  security.pam.u2f = {
    enable = true;
    control = "sufficient";
    settings = {
      # ⚠️ On the lockscreen, with a key plugged in, the password field is the
      # PIN field.
      pinverification = 1;
      # sudo/polkit print it; noctalia drops PAM_TEXT_INFO, so on the
      # lockscreen the key's blink is the only cue.
      cue = true;
      # Default is pam://$HOSTNAME, which orphans every enrolment if the
      # hostname changes. Must match what pamu2fcfg was given.
      origin = "pam://stablefly";
      appid = "pam://stablefly";
    };
  };

  # Keep the key out of the SDDM login. A key-only login stops the auth stack
  # before pam_kwallet/pam_gnome_keyring ever see a password, so the keyrings
  # stay locked. `sddm.u2fAuth = false` would do nothing: sddm has no auth
  # stack of its own, only `auth substack login`, and `login` can't simply
  # drop u2f because it is also the service noctalia's lockscreen hardcodes.
  # PAM_SERVICE stays "sddm" inside that substack, so this rule jumps over
  # the u2f line (the one directly after it) for sddm alone.
  security.pam.services.login.rules.auth.u2f-skip-sddm = {
    order = config.security.pam.services.login.rules.auth.u2f.order - 1;
    control = "[success=1 default=ignore]";
    modulePath = "${pkgs.linux-pam}/lib/security/pam_succeed_if.so";
    args = [
      "quiet"
      "service"
      "="
      "sddm"
    ];
  };

  # Lives here, not in home/, so the whole feature is one file to read or
  # delete — same reasoning as modules/sdbackup.nix.
  home-manager.users.stablefly = {
    programs.gpg = {
      enable = true;
      # scdaemon's built-in CCID driver grabs the reader exclusively and then
      # pcscd can't; go through pcscd instead.
      scdaemonSettings = {
        disable-ccid = true;
        pcsc-shared = true;
      };
    };
    services.gpg-agent = {
      enable = true;
      pinentry.package = pkgs.pinentry-qt;
      # enableSshSupport stays off: ssh goes through sk keys and the agent
      # home/cli.nix already starts.
    };

    # A verify-required sk key held in the agent — which every forwarded key
    # is — has its PIN asked by ssh-agent itself, through SSH_ASKPASS; with
    # none set the signature just fails. Scoped to the agent by shadowing the
    # command fish-ssh-agent (home/cli.nix) runs, rather than
    # programs.ssh.enableAskPassword: a session-wide SSH_ASKPASS is also read
    # by git, which then prefers a GUI popup over the terminal for every
    # credential prompt. lxqt's askpass rather than Plasma's ksshaskpass,
    # which offers to save what's typed in KWallet — here, the PIN.
    #
    # The agent keeps the environment of the shell that started it, so this
    # only takes once a fresh agent starts from a graphical terminal; one
    # started from a TTY has no WAYLAND_DISPLAY and never prompts.
    programs.fish.functions.ssh-agent = ''
      SSH_ASKPASS=${pkgs.lxqt.lxqt-openssh-askpass}/bin/lxqt-openssh-askpass command ssh-agent $argv
    '';
  };
}
