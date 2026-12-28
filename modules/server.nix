# services.autocraft: the AutoCraft server on NixOS. Upstream's systemd layout
# (deploy/systemd) with its settings as options: the dashboard (web UI, API, MCP and the
# GitHub webhook receiver), the pipeline runner, the periodic sync process and the daily
# database snapshot, all as one system user over one SQLite database.
#
# What upstream sets with its CLI is declared here and applied by two oneshots:
#   autocraft-setup  identity, home owner, operators, mention name and the pipeline switch.
#                    Local to the database, so it runs before the services and a failure
#                    stops them.
#   autocraft-repos  the tracked repos and their switches. Tracking asks GitHub whether the
#                    App covers the repo, so it runs after the dashboard and retries; a
#                    repo the App is not installed on does not keep the dashboard down.
# Both only add: an operator or a repo removed from the options stays until it is removed
# with the CLI (`autocraft-server access remove`, `repos untrack`).
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.autocraft;
  inherit (lib)
    mkOption
    mkEnableOption
    mkIf
    types
    ;

  stateDir = "/var/lib/autocraft";
  cacheDir = "/var/cache/autocraft";
  runtimeSecrets = "/run/autocraft/secrets.json";
  jevKey = "/run/autocraft/jev-api-key";
  useJev = cfg.jev.apiKeyFile != null;
  # What autocraft-secrets makes; without either there is no such unit.
  makesSecrets = cfg.secretFiles != { } || useJev;
  secretsPath = if cfg.secretsFile != null then cfg.secretsFile else runtimeSecrets;

  # The settings every process and the admin CLI read (upstream's autocraft.env).
  environment = {
    AUTOCRAFT_BASE_URL = cfg.baseUrl;
    AUTOCRAFT_LISTEN = cfg.listen;
    AUTOCRAFT_WORKER_LISTEN = cfg.workerListen;
    AUTOCRAFT_TRUST_PROXY = toString cfg.trustProxy;
    AUTOCRAFT_SECRETS_FILE = secretsPath;
    AUTOCRAFT_DB = "${stateDir}/mirror.db";
    AUTOCRAFT_BACKUP_DIR = "${stateDir}/backups";
    AUTOCRAFT_ARTIFACT_DIR = "${stateDir}/artifacts";
    XDG_CACHE_HOME = cacheDir;
    AUTOCRAFT_LOCK_DIR = "${cacheDir}/autocraft/locks";
    AUTOCRAFT_RUNNER_LOGS = "${cacheDir}/autocraft/jobs";
    AUTOCRAFT_DIFF_CACHE = "${cacheDir}/autocraft/diffs";
    AUTOCRAFT_CHECKOUT_DIR = "${cacheDir}/autocraft/checkouts";
    AUTOCRAFT_FIXUP_DIR = "${cacheDir}/autocraft/fixups";
    HOME = stateDir;
    DISABLE_AUTOUPDATER = "1";
  }
  // lib.optionalAttrs useJev { TYPESAFE_API_KEY_FILE = jevKey; }
  // cfg.environment;

  envFile = pkgs.writeText "autocraft.env" (
    lib.concatStrings (lib.mapAttrsToList (k: v: "${k}=${v}\n") environment)
  );

  exe = lib.getExe cfg.package;

  # `autocraft-server` for an admin: the same settings, as the service user.
  adminCli = pkgs.writeShellScriptBin "autocraft-server" ''
    set -a
    . ${envFile}
    set +a
    ${lib.optionalString useJev "export PATH=${lib.makeBinPath [ cfg.jev.package ]}:$PATH"}
    if [ "$(id -un)" = ${lib.escapeShellArg cfg.user} ]; then
      exec ${exe} "$@"
    fi
    exec ${pkgs.util-linux}/bin/runuser -u ${lib.escapeShellArg cfg.user} -- ${exe} "$@"
  '';

  secretFields = [
    "session_key"
    "github_app_id"
    "github_app_slug"
    "github_app_private_key"
    "github_app_client_id"
    "github_app_client_secret"
    "github_app_webhook_secret"
  ];

  # The secrets JSON from one file per field, for secret managers that hand out files
  # (agenix, the cluster's /run/secrets). Every field is a string, as upstream requires.
  assembleSecrets = pkgs.writeShellScript "autocraft-secrets" ''
    set -euo pipefail
    umask 077
    ${lib.optionalString useJev ''
      # Jev is optional, so a key that is not there does not keep the server down: `jev`
      # then reports it, and Haiku does Jev's work.
      rm -f ${jevKey}
      install -m 0600 -o ${cfg.user} -g ${cfg.group} ${lib.escapeShellArg (toString cfg.jev.apiKeyFile)} ${jevKey} \
        || echo "no Jev API key at ${toString cfg.jev.apiKeyFile}; Haiku does Jev's work" >&2
    ''}
    ${lib.optionalString (cfg.secretFiles != { }) ''
      tmp=$(mktemp ${runtimeSecrets}.XXXXXX)
      ${lib.getExe pkgs.jq} -n \
        ${
          lib.concatStringsSep " \\\n      " (
            lib.mapAttrsToList (k: v: "--rawfile ${k} ${lib.escapeShellArg (toString v)}") cfg.secretFiles
          )
        } \
        '$ARGS.named | with_entries(if .key == "github_app_private_key" then . else .value |= rtrimstr("\n") end)' \
        > "$tmp"
      chown ${cfg.user}:${cfg.group} "$tmp"
      mv "$tmp" ${runtimeSecrets}
    ''}
  '';

  setupScript = pkgs.writeShellScript "autocraft-setup" ''
    set -euo pipefail
    ac() { ${exe} "$@"; }

    ${lib.optionalString (cfg.identity != null) ''
      [ "$(ac identity)" = ${cfg.identity} ] || ac identity ${cfg.identity}
    ''}
    ${lib.optionalString (cfg.homeOwner != null) ''
      [ "$(ac repos home-owner)" = ${lib.escapeShellArg cfg.homeOwner} ] \
        || ac repos home-owner ${lib.escapeShellArg cfg.homeOwner}
    ''}
    listed=$(ac access list | ${pkgs.gawk}/bin/awk '{ print $1 }')
    ${lib.concatMapStrings (login: ''
      if grep -qxF ${lib.escapeShellArg login} <<<"$listed"; then
        ac access role ${lib.escapeShellArg login} operator >/dev/null
      else
        ac access add ${lib.escapeShellArg login} --operator
      fi
    '') cfg.operators}
    ${lib.optionalString (cfg.mention != null) ''
      ac github mention ${lib.escapeShellArg cfg.mention}
    ''}
    ${lib.optionalString (cfg.pipeline != null) ''
      ac pipeline ${cfg.pipeline} >/dev/null
    ''}
    ${cfg.extraSetup}
  '';

  switchNames = [
    "review"
    "fix"
    "merge"
    "mainfix"
  ];

  reposScript = pkgs.writeShellScript "autocraft-repos" ''
    set -uo pipefail
    ac() { ${exe} "$@"; }
    failed=0
    tracked=$(ac repos list | ${pkgs.gawk}/bin/awk 'NR > 1 && $2 == "yes" { print $1 }')
    ${lib.concatMapStrings (
      repo:
      let
        name = lib.last (lib.splitString "/" repo);
        switches = cfg.repoSwitches.${repo} or cfg.defaultSwitches;
      in
      ''
        # The list names a repo without its owner; track takes owner/name.
        # Its switches only once it is tracked: a repo the App does not cover yet waits
        # for the next try.
        if grep -qxF ${lib.escapeShellArg name} <<<"$tracked" || ac repos track ${lib.escapeShellArg repo}; then
        ${lib.concatMapStrings (
          s:
          lib.optionalString (switches.${s} != null) ''
            ac repos switch ${lib.escapeShellArg name} ${s} ${
              if switches.${s} then "on" else "off"
            } >/dev/null \
              || { failed=1; echo "could not set ${s} on ${repo}" >&2; }
          ''
        ) switchNames}
        else
          failed=1
          echo "could not track ${repo}" >&2
        fi
      ''
    ) cfg.trackedRepos}
    exit $failed
  '';

  switchesType = types.submodule {
    options = lib.genAttrs switchNames (
      s:
      mkOption {
        type = types.nullOr types.bool;
        default = null;
        description = "The repo's `${s}` switch; null leaves it as the database has it.";
      }
    );
  };

  serviceDefaults = {
    User = cfg.user;
    Group = cfg.group;
    WorkingDirectory = "${cfg.package}/lib/autocraft";
    EnvironmentFile = envFile;
    StateDirectory = "autocraft";
    StateDirectoryMode = "0750";
    CacheDirectory = "autocraft";
    CacheDirectoryMode = "0750";
    PrivateTmp = true;
    UMask = "0027";
  };

  # After the secrets exist and the setup has run.
  ordering = rec {
    after = [
      "network-online.target"
      "autocraft-setup.service"
    ]
    ++ lib.optional makesSecrets "autocraft-secrets.service";
    # `jev`, which these start by name.
    path = lib.optional useJev cfg.jev.package;
    wants = [ "network-online.target" ];
    requires = [ "autocraft-setup.service" ];
    wantedBy = [ "multi-user.target" ];
    partOf = [ "autocraft.target" ];
  };
in
{
  imports = [ ./pods.nix ];

  options.services.autocraft = {
    enable = mkEnableOption "the AutoCraft server";

    package = mkOption {
      type = types.package;
      description = "The AutoCraft package (autocraft-nix's `packages.autocraft`).";
    };

    user = mkOption {
      type = types.str;
      default = "autocraft";
    };
    group = mkOption {
      type = types.str;
      default = "autocraft";
    };

    baseUrl = mkOption {
      type = types.str;
      example = "https://autocraft.avunu.net";
      description = ''
        The public origin (https, no path). Sign-in returns to `<baseUrl>/auth/callback`
        and GitHub delivers webhooks to `<baseUrl>/webhooks/github`.
      '';
    };

    listen = mkOption {
      type = types.str;
      default = "127.0.0.1:3005";
      description = "host:port the dashboard listens on (TCP only).";
    };

    workerListen = mkOption {
      type = types.str;
      default = "127.0.0.1:8981";
      description = "host:port of the runner's worker API.";
    };

    trustProxy = mkOption {
      type = types.ints.unsigned;
      default = 1;
      description = "Proxies in front of the dashboard that append to X-Forwarded-For; 0 uses the socket address.";
    };

    secretsFile = mkOption {
      type = types.nullOr types.path;
      default = null;
      description = ''
        A mode-0600 JSON file readable by the service user, with string fields
        ${lib.concatStringsSep ", " secretFields}. Exclusive with `secretFiles`.
        `session_key` must not change after the first start: it seals the GitHub App keys
        that start imports into the database.
      '';
    };

    secretFiles = mkOption {
      type = types.attrsOf types.path;
      default = { };
      example = lib.literalExpression ''{ session_key = "/run/secrets/session-key"; github_app_id = "/run/secrets/app-id"; }'';
      description = ''
        One file per field of the secrets JSON (keys as in `secretsFile`), assembled into
        ${runtimeSecrets} at boot. A trailing newline is dropped except from the private key.
      '';
    };

    identity = mkOption {
      type = types.nullOr (
        types.enum [
          "app"
          "box"
        ]
      );
      default = "app";
      description = ''
        Whose GitHub access reads, writes and dashboard sign-in use: the GitHub App's, or
        the service user's own `gh` login. Null leaves it as the database has it.
      '';
    };

    homeOwner = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "Avunu";
      description = "The GitHub owner whose repos AutoCraft is for (`repos home-owner`).";
    };

    operators = mkOption {
      type = types.listOf types.str;
      default = [ ];
      description = "GitHub logins with the operator role on the dashboard. Only added, never removed.";
    };

    mention = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "The name people type after @ to address the app in comments (default: the app's slug).";
    };

    pipeline = mkOption {
      type = types.nullOr (
        types.enum [
          "on"
          "off"
        ]
      );
      default = null;
      description = "The instance-wide pipeline switch. Null leaves it as the database has it.";
    };

    trackedRepos = mkOption {
      type = types.listOf types.str;
      default = [ ];
      example = [ "Avunu/nixos-cluster-orchestration" ];
      description = "owner/name of each repo to track. Only added, never untracked.";
    };

    defaultSwitches = mkOption {
      type = switchesType;
      default = {
        review = true;
        fix = false;
        merge = false;
        mainfix = false;
      };
      description = ''
        The switches of a tracked repo without an entry in `repoSwitches`. The default is
        triage and review only: nothing pushes, merges or fixes the default branch.
      '';
    };

    repoSwitches = mkOption {
      type = types.attrsOf switchesType;
      default = { };
      description = "Switches per repo (owner/name), instead of `defaultSwitches`.";
    };

    jev = {
      apiKeyFile = mkOption {
        type = types.nullOr types.path;
        default = null;
        example = "/run/secrets/typesafe-api-key";
        description = ''
          A file with a TypeSafe API key. With it, TypeSafe's Jev model does the first pass
          of classify, priority and duplicates, and the text of the issues and pull requests
          is sent to TypeSafe. Without it, or while Jev is unavailable, Claude Haiku does
          that work through the Task Runners. Root reads the file at boot, into ${jevKey}.
        '';
      };
      package = mkOption {
        type = types.package;
        description = "The `jev` command (autocraft-nix's `packages.autocraft-jev`).";
      };
    };

    environment = mkOption {
      type = types.attrsOf types.str;
      default = { };
      example = {
        AUTOCRAFT_REVIEW_MODEL = "haiku";
      };
      description = ''
        More environment for every process (upstream docs/operations.md lists them, and
        patches/README.md what this flake adds). No secrets: it is in the store.
      '';
    };

    extraSetup = mkOption {
      type = types.lines;
      default = "";
      internal = true;
      description = "More of autocraft-setup, for this flake's other modules.";
    };

    backup = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = "The daily snapshot of the database (deploy/backup.sh), into ${stateDir}/backups.";
      };
      keep = mkOption {
        type = types.ints.positive;
        default = 7;
      };
      calendar = mkOption {
        type = types.str;
        default = "*-*-* 03:20:00 UTC";
      };
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion = (cfg.secretsFile == null) != (cfg.secretFiles == { });
        message = "services.autocraft: set exactly one of secretsFile and secretFiles.";
      }
      {
        assertion = lib.all (k: lib.elem k secretFields) (lib.attrNames cfg.secretFiles);
        message = "services.autocraft.secretFiles: the fields are ${lib.concatStringsSep ", " secretFields}.";
      }
      {
        # Upstream uses Workers AI for every call when it is configured.
        assertion = !(useJev && cfg.environment ? AUTOCRAFT_JEV_CLOUDFLARE_ACCOUNT);
        message = "services.autocraft: set jev.apiKeyFile or AUTOCRAFT_JEV_CLOUDFLARE_ACCOUNT, not both; with both the TypeSafe key is never used.";
      }
      {
        # The server takes any other value as Opus.
        assertion = lib.elem (cfg.environment.AUTOCRAFT_REVIEW_MODEL or "opus") [
          "opus"
          "sonnet"
          "haiku"
        ];
        message = "services.autocraft: AUTOCRAFT_REVIEW_MODEL is opus, sonnet or haiku.";
      }
      {
        # Upstream: Fix red main merges its PRs as approved by whoever switched it on, so
        # a person switches it on (repo page or MCP); the CLI only switches it off.
        assertion = lib.all (s: s.mainfix != true) (
          [ cfg.defaultSwitches ] ++ lib.attrValues cfg.repoSwitches
        );
        message = "services.autocraft: mainfix can only be switched on by a person on the dashboard; use false or null.";
      }
      {
        assertion = lib.all (r: lib.elem r cfg.trackedRepos) (lib.attrNames cfg.repoSwitches);
        message = "services.autocraft.repoSwitches: every repo must also be in trackedRepos.";
      }
    ];

    users.users = mkIf (cfg.user == "autocraft") {
      autocraft = {
        isSystemUser = true;
        inherit (cfg) group;
        home = stateDir;
      };
    };
    users.groups = mkIf (cfg.group == "autocraft") { autocraft = { }; };

    environment.systemPackages = [ adminCli ];

    systemd.targets.autocraft = {
      description = "AutoCraft";
      wantedBy = [ "multi-user.target" ];
    };

    systemd.services = {
      autocraft-secrets = mkIf makesSecrets {
        description = "AutoCraft secrets file";
        before = [ "autocraft-setup.service" ];
        requiredBy = [ "autocraft-setup.service" ];
        partOf = [ "autocraft.target" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          RuntimeDirectory = "autocraft";
          RuntimeDirectoryMode = "0750";
          RuntimeDirectoryPreserve = true;
          Group = cfg.group;
          ExecStart = assembleSecrets;
        };
      };

      autocraft-setup = {
        description = "AutoCraft settings from the NixOS configuration";
        after = lib.optional makesSecrets "autocraft-secrets.service";
        partOf = [ "autocraft.target" ];
        # Runs again on every switch: its script names every setting.
        restartTriggers = [ setupScript ];
        serviceConfig = serviceDefaults // {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = setupScript;
        };
      };

      autocraft-dashboard = ordering // {
        description = "AutoCraft dashboard";
        serviceConfig = serviceDefaults // {
          ExecStart = "${exe} dash serve";
          Restart = "on-failure";
          RestartSec = 5;
          # The process that faces the network writes only its state and cache.
          NoNewPrivileges = true;
          ProtectSystem = "strict";
          ProtectHome = true;
          PrivateDevices = true;
          ProtectKernelTunables = true;
          ProtectKernelModules = true;
          ProtectControlGroups = true;
          RestrictSUIDSGID = true;
          LockPersonality = true;
        };
      };

      autocraft-runner = ordering // {
        description = "AutoCraft pipeline runner (also serves the worker API)";
        serviceConfig = serviceDefaults // {
          ExecStart = "${exe} runner serve";
          Restart = "on-failure";
          RestartSec = 10;
          # SIGTERM stops the jobs (10 s each to end); the rest is killed after the timeout.
          KillMode = "mixed";
          TimeoutStopSec = 30;
          # No NoNewPrivileges or ProtectSystem=strict: jobs run git, gh and bubblewrap,
          # which needs user namespaces.
          ProtectSystem = "full";
        };
      };

      autocraft-periodic = ordering // {
        description = "AutoCraft periodic process (sync lanes of the GitHub mirror)";
        serviceConfig = serviceDefaults // {
          # The daily snapshot is autocraft-backup's.
          ExecStart = "${exe} periodic --no-backup";
          Restart = "always";
          RestartSec = 10;
          KillMode = "mixed";
          TimeoutStopSec = 30;
          NoNewPrivileges = true;
          ProtectSystem = "full";
        };
      };

      autocraft-repos = mkIf (cfg.trackedRepos != [ ]) {
        description = "AutoCraft tracked repos from the NixOS configuration";
        after = [ "autocraft-dashboard.service" ];
        requires = [ "autocraft-setup.service" ];
        wants = [ "network-online.target" ];
        wantedBy = [ "autocraft.target" ];
        partOf = [ "autocraft.target" ];
        restartTriggers = [ reposScript ];
        # Tracking asks GitHub, which may not answer yet or may not have the App installed.
        startLimitIntervalSec = 0;
        serviceConfig = serviceDefaults // {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = reposScript;
          Restart = "on-failure";
          RestartSec = "5min";
        };
      };

      autocraft-backup = mkIf cfg.backup.enable {
        description = "AutoCraft database snapshot";
        after = [ "autocraft-setup.service" ];
        serviceConfig = serviceDefaults // {
          Type = "oneshot";
          ExecStart = "${pkgs.bash}/bin/bash ${cfg.package}/lib/autocraft/deploy/backup.sh daily ${toString cfg.backup.keep}";
          Nice = 10;
          IOSchedulingClass = "idle";
        };
        path = with pkgs; [
          sqlite
          zstd
          gzip
          coreutils
          findutils
          gnugrep
          gnused
        ];
      };
    };

    systemd.timers.autocraft-backup = mkIf cfg.backup.enable {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = cfg.backup.calendar;
        RandomizedDelaySec = "10m";
        Persistent = true;
      };
    };
  };
}
