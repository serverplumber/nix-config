{ config, pkgs, ... }:
let
  projectEnv = import ./project-env.nix {
    inherit pkgs;
    direnv = config.programs.direnv.package;
  };
  golangci = import ./golangci.nix { inherit pkgs; };

  # Runs a Go tool in the project's own environment: `claude-go DIR CMD...`.
  # Both gopls below and claude-go-hook go through this, so the language
  # server, the formatter and the linter always resolve the same Go.
  #
  # The project wins. Its direnv environment is loaded first, so a devShell
  # that provides `go` and `gopls` puts both on PATH. nixpkgs' copies are then
  # appended, not prepended: a fallback for a project whose shell has no gopls
  # or golangci-lint (or no Go at all, like a scratch file), never a
  # replacement for one that does.
  #
  # The append happens in a second stage that runs *inside* the loaded
  # environment, not before it. Appending first does not survive: when the
  # caller already carries a DIRENV_DIFF (Claude Code started from a shell in
  # some other direnv project), `direnv exec` reverts it by restoring PATH to
  # its saved value, which drops anything added since. Found by testing — the
  # one-stage version left a project whose shell failed to evaluate with no
  # go and no gopls at all.
  #
  # The fallback is safe in one direction only. gopls breaks when it was
  # compiled with an older Go than the project's — nixpkgs' own comment on
  # the package says so, and builds it with buildGoLatestModule for that
  # reason (Go 1.27.1 at time of writing, ahead of every project in ~/code).
  # golangci-lint has the same limit, refuses outright past it, and is built
  # the same way.
  # A project that moves past the pin's newest Go needs gopls in its own
  # devShell; pkgs.gopls from that project's nixpkgs is built with the same
  # pin's latest Go, which is the sync.
  #
  # No Go on the user's PATH comes from this: the fallback exists only inside
  # these processes, so per-project toolchains stay the rule.
  #
  # direnv's "loading ..." lines go to stderr, as does an .envrc's own stdout,
  # so gopls' JSON-RPC stream on stdout stays clean. They cannot be silenced
  # here: direnv 2.37 ignores DIRENV_LOG_FORMAT under `direnv exec`, empty or
  # "-" (tested), so claude-go-hook strips them from its messages instead.
  claude-go-fallback = pkgs.writeShellApplication {
    name = "claude-go-fallback";
    text = ''
      export PATH="$PATH:${pkgs.gopls}/bin:${pkgs.golangci-lint}/bin:${pkgs.go}/bin"
      exec "$@"
    '';
  };
  claude-go = pkgs.writeShellApplication {
    name = "claude-go";
    runtimeInputs = [ projectEnv ];
    text = ''
      dir=''${1:?usage: claude-go <dir> <command> [args...]}
      shift
      exec project-env "$dir" ${claude-go-fallback}/bin/claude-go-fallback "$@"
    '';
  };

  # github-mcp-server needs a GitHub token in GITHUB_PERSONAL_ACCESS_TOKEN.
  # This repo holds no secrets and is not encrypted, so the token cannot be
  # written into the MCP config — and putting it in the shell environment
  # instead would only move it somewhere every process can read.
  #
  # `gh` is already logged in to github.com and keeps its token in the
  # secret service (kwallet, via org.freedesktop.secrets), so the token
  # already exists on this machine, managed, outside the store. This wrapper
  # fetches it at spawn time and hands it to the server over its own
  # environment. Nothing is persisted and nothing lands in /nix/store.
  #
  # Consequence worth knowing: the server inherits `gh`'s scopes, not a
  # PAT's. Today that login is `repo`, `read:org`, `gist` — enough for the
  # default toolsets (context, copilot, issues, pull_requests, repos,
  # users), but toolsets like `actions`, `code_security` or `dependabot`
  # would need `gh auth refresh -s ...` first, not a change here.
  #
  # Also: this only works while the secret service is unlocked. Claude Code
  # spawns the server as a child of itself, so a terminal inside the desktop
  # session is fine; a bare TTY login with no kwallet is not, and the server
  # will fail to start with the message below rather than hang.
  github-mcp-server-gh-auth = pkgs.writeShellApplication {
    name = "github-mcp-server-gh-auth";
    runtimeInputs = [
      pkgs.gh
      pkgs.github-mcp-server
    ];
    text = ''
      if ! token=$(gh auth token 2>&1); then
        echo "github-mcp-server: could not get a token from gh: $token" >&2
        echo "Run 'gh auth login', or unlock the secret service." >&2
        exit 1
      fi
      export GITHUB_PERSONAL_ACCESS_TOKEN="$token"
      exec github-mcp-server stdio "$@"
    '';
  };

  # PostToolUse hook: reformat a .nix file right after it is written, so
  # `just verify`'s fmt-check never fails on whitespace Claude produced.
  #
  # Packaged rather than written inline in settings.json for two reasons.
  # First, PATH: hooks inherit the session's environment, and `jq` is not
  # something this config guarantees globally — runtimeInputs pins both jq
  # and the exact nixfmt this flake formats with (`nix fmt` is pkgs.nixfmt,
  # see flake.nix), so the hook can never disagree with `just fmt` about
  # what correct formatting is. Second, quoting: a shell pipeline inside a
  # JSON string inside a Nix string is three layers of escaping to get
  # wrong.
  #
  # Claude Code passes the hook a JSON object on stdin; `.tool_response
  # .filePath` is the authoritative path after the write, with
  # `.tool_input.file_path` as the fallback for tools that do not echo it
  # back. Non-.nix writes fall through and do nothing.
  #
  # A nixfmt failure (normal while a file is mid-edit and not yet valid) is
  # reported as a systemMessage and the hook still exits 0: a formatter
  # should never be what blocks a turn.
  claude-nixfmt-hook = pkgs.writeShellApplication {
    name = "claude-nixfmt-hook";
    runtimeInputs = [
      pkgs.jq
      pkgs.nixfmt
    ];
    text = ''
      file=$(jq -r '.tool_response.filePath // .tool_input.file_path // empty')
      case "$file" in
        *.nix) ;;
        *) exit 0 ;;
      esac
      [ -f "$file" ] || exit 0
      if ! err=$(nixfmt "$file" 2>&1); then
        jq -nc --arg m "nixfmt failed on $file: $err" '{systemMessage: $m}'
      fi
    '';
  };

  # The same for markdown. No -c: rumdl reads the same user config Helix
  # formats with (./dev.nix), so a file Claude wrote does not reflow the
  # next time it is saved in the editor. Lint findings rumdl cannot fix
  # still exit 0 and are dropped; only a real failure is reported.
  claude-rumdl-hook = pkgs.writeShellApplication {
    name = "claude-rumdl-hook";
    runtimeInputs = [
      pkgs.jq
      pkgs.rumdl
    ];
    text = ''
      file=$(jq -r '.tool_response.filePath // .tool_input.file_path // empty')
      case "$file" in
        *.md) ;;
        *) exit 0 ;;
      esac
      [ -f "$file" ] || exit 0
      if ! err=$(rumdl fmt "$file" 2>&1); then
        jq -nc --arg m "rumdl failed on $file: $err" '{systemMessage: $m}'
      fi
    '';
  };

  # And for Python: ruff's safe fixes, then its formatter, on ruff's defaults.
  # No -c here, so a project's own pyproject.toml / ruff.toml still governs.
  #
  # Unlike the two above, this one also reports: the Python language-server
  # slot belongs to ty (below), and Claude Code allows one server per
  # extension, so ruff's lint findings have no other way back. Whatever
  # survives --fix goes to the model as additionalContext, the way a
  # diagnostic would. Exit 1 from `ruff check` means exactly that; exit 2,
  # or a formatter failure (a syntax error mid-edit), is a real failure and
  # goes to the user as a systemMessage, as nixfmt's does.
  claude-ruff-hook = pkgs.writeShellApplication {
    name = "claude-ruff-hook";
    runtimeInputs = [
      pkgs.jq
      pkgs.ruff
    ];
    text = ''
      file=$(jq -r '.tool_response.filePath // .tool_input.file_path // empty')
      case "$file" in
        *.py | *.pyi) ;;
        *) exit 0 ;;
      esac
      [ -f "$file" ] || exit 0

      findings="" failure=""
      rc=0
      out=$(ruff check --fix --quiet --output-format concise "$file" 2>&1) || rc=$?
      case $rc in
        0) ;;
        1) findings=$out ;;
        *) failure=$out ;;
      esac
      if ! out=$(ruff format --quiet "$file" 2>&1); then
        failure="''${failure:+$failure$'\n'}$out"
      fi

      [ -n "$findings$failure" ] || exit 0
      jq -nc --arg f "$file" --arg findings "$findings" --arg failure "$failure" '
        {}
        + (if $findings != "" then {hookSpecificOutput: {
             hookEventName: "PostToolUse",
             additionalContext: "ruff findings left after --fix:\n\($findings)"}}
           else {} end)
        + (if $failure != "" then {systemMessage: "ruff failed on \($f): \($failure)"}
           else {} end)'
    '';
  };
  # And for Go: `gopls imports` (add missing, drop unused) and `gopls format`
  # (gofmt), then golangci-lint's own formatters and linters. gopls rather
  # than goimports or a bare gofmt so the baseline formatter is the same
  # binary, against the same Go, as the language server — resolved per
  # project through claude-go above, from the file's own directory, since a
  # hook runs in the session's cwd and not the file's. The cd is for
  # golangci-lint: it finds the module from its cwd, not from its arguments.
  #
  # golangci-lint is what applies a line length, and only to a repo that
  # asked for one. The config is the repo's own .golangci.* if it has one;
  # failing that, ./golangci.nix's default if the module path is the user's
  # own; failing both, golangci-lint does not run and the file gets gofmt
  # alone — which is what a Go repo with no config is saying it wants.
  #
  # The hook finds the repo's config itself and always passes -c, because
  # golangci-lint's own search walks up to / and would cross out of a nested
  # checkout: charpy keeps clones of other people's modules under its tree,
  # and from inside one of those it would find charpy's config. The search
  # here stops at the first directory holding a .git.
  #
  # Lint findings go back as additionalContext, as claude-ruff-hook's do,
  # because gopls in the .go slot knows nothing of lll or the project's
  # linter set. `run` covers the whole package; only the edited file's
  # findings are kept, and typecheck ones are dropped as gopls' to report.
  # Exit 1 means findings; anything else is a failure for the user.
  #
  # Skipped outside a module: gci's localmodule section reads go.mod and
  # fails without one, so a scratch file gets only the gopls steps.
  claude-go-hook = pkgs.writeShellApplication {
    name = "claude-go-hook";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gnugrep
      pkgs.gnused
      pkgs.jq
      claude-go
    ];
    text = ''
      file=$(jq -r '.tool_response.filePath // .tool_input.file_path // empty')
      case "$file" in
        *.go) ;;
        *) exit 0 ;;
      esac
      [ -f "$file" ] || exit 0
      file=$(realpath "$file")
      dir=$(dirname "$file")
      cd "$dir"

      findings="" failure=""
      if ! out=$(claude-go . gopls imports -w "$file" 2>&1 &&
        claude-go . gopls format -w "$file" 2>&1); then
        failure=$out
      fi

      mod=$dir
      while [ "$mod" != / ] && [ ! -e "$mod/go.mod" ]; do
        mod=$(dirname "$mod")
      done

      cfg="" d=$dir
      while [ -z "$cfg" ]; do
        for f in "$d"/.golangci.{yml,yaml,toml,json}; do
          if [ -e "$f" ]; then
            cfg=$f
            break
          fi
        done
        if [ -e "$d/.git" ] || [ "$d" = / ]; then break; fi
        d=$(dirname "$d")
      done
      if [ -z "$cfg" ] && [ -e "$mod/go.mod" ]; then
        modpath=$(sed -n 's/^module[[:space:]]*"\{0,1\}\([^"[:space:]]*\).*/\1/p' \
          "$mod/go.mod" | head -n 1)
        case $modpath in
          ${golangci.owner}*) cfg=${golangci.config} ;;
        esac
      fi

      if [ -z "$failure" ] && [ -n "$cfg" ] && [ -e "$mod/go.mod" ]; then
        if ! out=$(claude-go . golangci-lint fmt -c "$cfg" "$file" 2>&1); then
          failure=$out
        else
          rc=0
          out=$(claude-go . golangci-lint run -c "$cfg" --path-mode=abs \
            --show-stats=false --output.text.colors=false \
            --output.text.print-issued-lines=false \
            --max-issues-per-linter=0 --max-same-issues=0 . 2>&1) || rc=$?
          case $rc in
            0) ;;
            1) findings=$(grep -F "$file:" <<<"$out" | grep -v '(typecheck)$') || true ;;
            *) failure=$out ;;
          esac
        fi
      fi

      failure=$(sed '/direnv: /d' <<<"$failure")
      [ -n "$findings$failure" ] || exit 0
      jq -nc --arg f "$file" --arg findings "$findings" --arg failure "$failure" '
        {}
        + (if $findings != "" then {hookSpecificOutput: {
             hookEventName: "PostToolUse",
             additionalContext: "golangci-lint findings:\n\($findings)"}}
           else {} end)
        + (if $failure != "" then {systemMessage: "Go tooling failed on \($f): \($failure)"}
           else {} end)'
    '';
  };
in
{
  # Claude Code itself was a plain entry in ./cli.nix until this file existed.
  # It moved here because `programs.claude-code` installs the package *and*
  # owns its config, and having the package come from one file and its MCP
  # servers from another is the kind of split that goes stale.
  programs.claude-code = {
    enable = true;

    # Pinned to the Claude Code that Claude Desktop (pkgs/claude-desktop.nix)
    # downloads for itself, since both read this same ~/.claude config. The
    # app keeps it at ~/.config/Claude/claude-code/<version>/<checksum
    # prefix>/; take the full checksum for linux-x64 from
    #   https://downloads.claude.ai/claude-code-releases/<version>/manifest.zst.json
    # nixpkgs' package reads only these fields of that manifest.
    package = pkgs.claude-code.override {
      manifest = {
        version = "2.1.334";
        platforms.linux-x64 = {
          binary = "claude.zst";
          checksum = "6e9a33ea03db155d11eeb65ce30ae18067247dc47115499cbc1c3fd769759b35";
        };
      };
    };

    # MCP servers written declaratively. The module does NOT write
    # ~/.claude.json — that file is Claude Code's own mutable state (project
    # history, onboarding flags) and home-manager owning it would fight the
    # CLI on every write. Instead it synthesises a plugin at
    # ~/.claude/skills/claude-code-home-manager carrying a .mcp.json, which
    # is read-only config the CLI only consumes. `claude mcp add` therefore
    # still works normally for one-off servers; the two do not collide.
    #
    # The flip side of the plugin route: tools land under the plugin's
    # namespace, so they are named `mcp__plugin_hm_github__<tool>` rather
    # than `mcp__github__<tool>`. That is the prefix used in `permissions`
    # below, and the one to use in any future allowlist entry.
    #
    # Requires Claude Code >= 2.1.157 for persistent personal plugins;
    # below that the module falls back to wrapping the binary with
    # --plugin-dir. The version pinned above is well past it.
    mcpServers.github = {
      type = "stdio";
      command = "${github-mcp-server-gh-auth}/bin/github-mcp-server-gh-auth";
    };

    # Live lookups against search.nixos.org and the home-manager/nix-darwin
    # option docs, so package names and option paths get checked rather than
    # recalled. No credentials and no local state. As of 3.0 it exposes just
    # two tools, `nix` and `nix_versions`, both read-only.
    mcpServers.nixos = {
      type = "stdio";
      command = "${pkgs.mcp-nixos}/bin/mcp-nixos";
    };

    # Language server diagnostics after each edit, instead of waiting minutes
    # for `just build` to find an undefined name or a parse error. It does not
    # replace the build: a misspelled NixOS option is only caught by
    # evaluating the configuration. Lands in the same synthesised plugin as
    # the MCP servers above, as its .lsp.json.
    lspServers.nix = {
      command = "${pkgs.nixd}/bin/nixd";
      extensionToLanguage.".nix" = "nix";
    };

    # ty, Astral's type checker, for what ruff cannot see: wrong types,
    # missing attributes, bad call signatures. Chosen over basedpyright for
    # speed, which is what matters in a server consulted after every edit.
    # Claude Code routes each extension to a single server and logs a
    # conflict for a second claimant, so ruff cannot also sit here; its lint
    # findings come back through claude-ruff-hook instead.
    #
    # Imports resolve against the project's .venv. A project with no
    # environment built yet will show unresolved-import errors until it has.
    lspServers.python = {
      command = "${pkgs.ty}/bin/ty";
      args = [ "server" ];
      extensionToLanguage = {
        ".py" = "python";
        ".pyi" = "python";
      };
    };

    # gopls for Go, through claude-go so it runs against the project's own Go
    # and, when the devShell has one, the project's own gopls. "." is the
    # server's working directory, which Claude Code sets to the project it was
    # started in.
    lspServers.go = {
      command = "${claude-go}/bin/claude-go";
      args = [
        "."
        "gopls"
      ];
      extensionToLanguage.".go" = "go";
    };

    # ~/.claude/CLAUDE.md — standing instructions for every session on this
    # machine, regardless of repo. Kept as a real markdown file rather than
    # a Nix string so it reads and diffs like prose.
    context = ./claude-code.md;

    # Skills land at ~/.claude/skills/<name>/, so they are available in every
    # project rather than only this one — which is the point. The memory
    # directories consolidate-memory drains live under
    # ~/.claude/projects/<slug>/, one per repo, and the repo least likely to
    # need draining is the one holding this config. Source stays here for the
    # same reason the standing instructions do: version-controlled, reviewable
    # in a diff, applied at rebuild.
    #
    # Passed as a directory rather than a single file so the discovery script
    # ships next to SKILL.md. That script is deliberately NOT a
    # writeShellApplication like claude-nixfmt-hook above: the hook needs one
    # because it calls jq and a pinned nixfmt, whereas this reaches for
    # nothing beyond coreutils and findutils. A plain file in the skill
    # directory stays readable and diffs like the prose it sits beside.
    skills.consolidate-memory = ./skills/consolidate-memory;

    # The update ritual for this repo: triage what a rebuild printed, predict
    # what moving the pins brings in, re-test every local kludge that exists
    # only to cover an upstream defect. Machine-wide like the one above rather
    # than a project skill under ./.claude, for two reasons: the messages it
    # triages are printed by `nixos-rebuild` in whatever terminal the user
    # happens to be in, and the audit it performs is against *this* machine's
    # running system — neither is reachable from the repo it edits.
    #
    # Same plain-file treatment as discover.sh above: survey.sh reaches for
    # nix, git, grep and jq, all of which this config already guarantees on
    # PATH (jq via ./dev.nix), so wrapping it in a derivation would buy
    # nothing and cost the readable diff.
    skills.flake-update = ./skills/flake-update;

    # Setting this at all makes home-manager own ~/.claude/settings.json as
    # a read-only store symlink, which means `/config` in the TUI can no
    # longer persist a change — settings move here and get applied with a
    # rebuild instead. That is the deliberate trade for having them survive
    # a reinstall. `model` and `agentPushNotifEnabled` below are the two
    # keys carried over from the hand-written file this replaced.
    #
    # NOT set here on purpose: anything Claude Code writes to ~/.claude.json
    # instead (onboarding state, per-project history) — that file stays
    # entirely the CLI's.
    settings = {
      model = "opus";
      agentPushNotifEnabled = true;

      # Background jobs edit the checkout they were started in, like any
      # other session. The default puts a hard block on Edit/Write in the main
      # checkout until the job calls EnterWorktree. It also adds a prompt
      # telling the job to branch, and then to commit and push before it
      # finishes. Every part of that contradicts ./claude-code.md: commit
      # straight to main, commit only when asked, never push. Prose can't win,
      # because the guard rejects the edit outright. Sessions here run one at
      # a time, so the parallel-job collisions the worktree exists to prevent
      # don't happen.
      #
      # "worktree" (default) blocks edits in the main checkout until
      # EnterWorktree; "none" edits the working copy directly and drops the
      # worktree/commit/push paragraph from the prompt. This is the
      # lowest-precedence source: the env var CLAUDE_BG_ISOLATION
      # (worktree|none) overrides it, and so does a bgIsolation recorded for
      # the job or agent.
      #
      # Read from the bundled source, not the docs. Checked 2026-10-06 against
      # claude-code 2.1.280. If an update renames the key, the default comes
      # back without any error, so flake-update re-checks it on every bump.
      worktree.bgIsolation = "none";

      # Three tiers here, and the distinction matters:
      #
      #   deny  — never run, no prompt. Applying config, writing history.
      #   allow — run silently. Reads, searches, builds that touch nothing.
      #   absent — prompt. Everything else, including `git reset`,
      #            `git clean`, `git rebase` and every MCP write tool.
      #
      # `Bash(cmd:*)` is a prefix match — `Bash(git log:*)` covers
      # `git log --oneline -5` but not `git push`. Verified against this
      # Claude Code build that the prefix form matches and that an empty
      # allow list blocks, so these entries are doing real work.
      # Never run, and never prompt to run: applying a configuration, and
      # pushing, are the user's own verbs. `deny` rather than simply leaving
      # them off `allow`, because an absent rule still produces a permission
      # prompt, and being asked is the half of this that was objected to.
      # See ./claude-code.md.
      #
      # `git commit` was in this list and has been moved to `allow`. That is
      # the deliberate removal the rest of this comment describes, not an
      # erosion of it: a hard block turned an explicit "commit this" into a
      # failure, and writing the message is the single most useful thing to
      # hand over. What replaces the block is prose, not permission — never
      # commit unless asked for it in that turn.
      #
      # `git push` stays denied and is not a candidate: the user has said
      # outright that they always do the pushing themselves.
      permissions.deny = [
        "Bash(just switch)"
        "Bash(just boot)"
        "Bash(just update)"
        "Bash(nixos-rebuild:*)"
        "Bash(git push:*)"
        "Bash(git checkout:*)"
      ];

      permissions.allow = [
        # This repo's read-only and build recipes. The apply verbs
        # (switch/boot/update) are in `deny` above, not merely absent.
        "Bash(just verify)"
        "Bash(just check)"
        "Bash(just fmt)"
        "Bash(just build)"
        "Bash(just home)"
        "Bash(just diff)"
        "Bash(just needs-reboot)"
        "Bash(just show)"
        "Bash(just have:*)"
        "Bash(just --list)"

        # Read-only git, plus `git add` and `git commit`. Staging is
        # reversible and never loses work. Committing is allowed because
        # writing the message is the whole value of delegating it, and
        # neither a block nor a prompt is wanted in front of an explicit
        # "commit this". The limit lives in ./claude-code.md instead: only
        # ever when asked for in that turn, never volunteered.
        #
        # push/checkout stay denied above. `git reset`, `git clean` and
        # `git rebase` are absent and so keep prompting, since those can
        # destroy uncommitted work outright.
        "Bash(git status:*)"
        "Bash(git diff:*)"
        "Bash(git log:*)"
        "Bash(git show:*)"
        "Bash(git blame:*)"
        "Bash(git branch:*)"
        "Bash(git remote:*)"
        "Bash(git stash list:*)"
        "Bash(git add:*)"
        "Bash(git commit:*)"

        # Nix introspection. `nix build` is absent: it is not dangerous but
        # it is slow and worth an explicit yes.
        "Bash(nix eval:*)"
        "Bash(nix search:*)"
        "Bash(nix flake show:*)"
        "Bash(nix flake metadata:*)"
        "Bash(nix path-info:*)"
        "Bash(nix why-depends:*)"
        "Bash(nix store diff-closures:*)"
        "Bash(nvd diff:*)"

        # Reading and searching the filesystem.
        "Bash(rg:*)"
        "Bash(fd:*)"
        "Bash(grep:*)"
        "Bash(find:*)"
        "Bash(ls:*)"
        "Bash(eza:*)"
        "Bash(cat:*)"
        "Bash(bat:*)"
        "Bash(head:*)"
        "Bash(tail:*)"
        "Bash(wc:*)"
        "Bash(stat:*)"
        "Bash(file:*)"
        "Bash(readlink:*)"
        "Bash(sed -n:*)" # -n only: no in-place editing

        # System state, read-only.
        "Bash(systemctl status:*)"
        "Bash(systemctl --user status:*)"
        "Bash(systemctl list-units:*)"
        "Bash(systemctl --user list-units:*)"
        "Bash(journalctl:*)"

        # /nix/store is immutable and world-readable, and gets read
        # constantly when working on this config. Reads elsewhere outside
        # the working directory still prompt.
        "Read(//nix/store/**)"

        # github-mcp-server, read side only. Names carry the plugin
        # namespace described above. Every write tool (issue_write,
        # pull_request_review_write, push_files, create_*, delete_file,
        # merge_pull_request, update_*) is deliberately omitted.
        "mcp__plugin_hm_github__get_me"
        "mcp__plugin_hm_github__get_commit"
        "mcp__plugin_hm_github__get_file_contents"
        "mcp__plugin_hm_github__get_label"
        "mcp__plugin_hm_github__get_latest_release"
        "mcp__plugin_hm_github__get_release_by_tag"
        "mcp__plugin_hm_github__get_tag"
        "mcp__plugin_hm_github__get_team_members"
        "mcp__plugin_hm_github__get_teams"
        "mcp__plugin_hm_github__issue_read"
        "mcp__plugin_hm_github__pull_request_read"
        "mcp__plugin_hm_github__list_branches"
        "mcp__plugin_hm_github__list_commits"
        "mcp__plugin_hm_github__list_issues"
        "mcp__plugin_hm_github__list_issue_fields"
        "mcp__plugin_hm_github__list_issue_types"
        "mcp__plugin_hm_github__list_pull_requests"
        "mcp__plugin_hm_github__list_releases"
        "mcp__plugin_hm_github__list_repository_collaborators"
        "mcp__plugin_hm_github__list_tags"
        "mcp__plugin_hm_github__search_code"
        "mcp__plugin_hm_github__search_commits"
        "mcp__plugin_hm_github__search_issues"
        "mcp__plugin_hm_github__search_pull_requests"
        "mcp__plugin_hm_github__search_repositories"
        "mcp__plugin_hm_github__search_users"

        # mcp-nixos has no write side at all.
        "mcp__plugin_hm_nixos__nix"
        "mcp__plugin_hm_nixos__nix_versions"
      ];

      hooks.PostToolUse = [
        {
          matcher = "Write|Edit";
          hooks = [
            {
              type = "command";
              command = "${claude-nixfmt-hook}/bin/claude-nixfmt-hook";
              statusMessage = "nixfmt";
              timeout = 30;
            }
            {
              type = "command";
              command = "${claude-rumdl-hook}/bin/claude-rumdl-hook";
              statusMessage = "rumdl";
              timeout = 30;
            }
            {
              type = "command";
              command = "${claude-ruff-hook}/bin/claude-ruff-hook";
              statusMessage = "ruff";
              timeout = 30;
            }
            {
              type = "command";
              command = "${claude-go-hook}/bin/claude-go-hook";
              statusMessage = "golangci-lint";
              # Longer than the others: the first gopls run in a module loads
              # its packages, and a cold direnv may build the devShell.
              timeout = 120;
            }
          ];
        }
      ];
    };
  };
}
