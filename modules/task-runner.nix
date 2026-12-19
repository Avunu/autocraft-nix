# services.autocraft-task-runner: an AutoCraft Task Runner on a workstation. It claims an
# AutoCraft server's queued model calls and runs each in a bubblewrap sandbox under the
# user's own Claude Code login, then hands back the reply.
#
# It is a systemd user service of one user, `autocraft work --no-auto-update`, which starts
# once the user has logged the runner in and stored a Claude login. Neither is declarative:
# both are credentials, made once on the machine by the user.
#
#   autocraft login https://autocraft.example.com --runner   # approve the code it prints
#                                                             # on the dashboard's Connect page
#   autocraft harness claude --config-dir                     # use ~/.claude's login, or pipe
#                                                             # a `claude setup-token` token in
#   autocraft doctor                                          # every line "ok"
#   systemctl --user start autocraft-task-runner
#
# Without the Connect page, an operator on the server makes the credential for an operator
# or a maintainer the operator added (`access role <login> maintainer`):
#
#   autocraft-server remote token <login> | ssh <workstation> autocraft login <url> --stdin
#
# The runner keeps its config and credential in ~/.config/autocraft-runner (0700; the
# credential 0600), and with --config-dir reads the Claude login there before each call. Upstream's
# `autocraft service install` writes a unit of its own: do not use it with this module.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.autocraft-task-runner;
  inherit (lib) mkOption mkEnableOption types;

  package = cfg.package.override { claude = cfg.claudePackage; };
in
{
  options.services.autocraft-task-runner = {
    enable = mkEnableOption "an AutoCraft Task Runner, as a systemd user service";

    package = mkOption {
      type = types.package;
      description = "The Task Runner (autocraft-nix's `packages.autocraft-task-runner`).";
    };

    claudePackage = mkOption {
      type = types.nullOr types.package;
      default = null;
      example = lib.literalExpression "pkgs.claude-code";
      description = ''
        The Claude Code the runner runs calls with. Any Nix build of it works: the sandbox
        mounts the store read-only. null = the `claude` on the user's PATH.
      '';
    };

    user = mkOption {
      type = types.str;
      example = "alice";
      description = "The user whose runner this is: their dashboard login approves it, and their Claude login runs its calls.";
    };

    linger = mkOption {
      type = types.bool;
      default = true;
      description = "Keep the user's service manager, and so the runner, running while the user is logged out.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = config.security.allowUserNamespaces;
        message = "services.autocraft-task-runner: the sandbox needs unprivileged user namespaces (security.allowUserNamespaces).";
      }
    ];

    environment.systemPackages = [ package ];

    users.users.${cfg.user}.linger = lib.mkIf cfg.linger true;

    systemd.user.services.autocraft-task-runner = {
      description = "AutoCraft Task Runner";
      wantedBy = [ "default.target" ];
      unitConfig = {
        ConditionUser = cfg.user;
        # Not before the first `autocraft login`: without a credential `work` has nothing to do.
        ConditionPathExists = "%E/autocraft-runner/credentials.json";
      };
      serviceConfig = {
        ExecStart = "${lib.getExe package} work --no-auto-update";
        Restart = "on-failure";
        RestartSec = 10;
        # SIGTERM lets running calls hand back their leases; the rest is killed after the timeout.
        KillMode = "mixed";
        TimeoutStopSec = 30;
      };
    };
  };
}
