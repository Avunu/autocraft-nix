# services.craft-repo-status: Craft Repo Status as a read-only web page, fetched on a timer.
#
# Upstream is a desktop tray app. Here its two fetchers run headless and its UI is static
# files (pkgs/craft-repo-status):
#
#   craft-repo-status-fetch.service (oneshot, every `intervalMinutes`)
#     craft-fetch --snapshot   releases, downloads, activity and urgent issues of every repo
#     pr-fetch --all --dump    every first-party repo's open PRs, graded
#     Each result is published into the state directory's www/ whole (written beside it,
#     then renamed), so the page never reads half a file. A repo that fails is logged and
#     the rest are still published; the run then fails, so the failure shows in systemd.
#   nginx on `listen`
#     the UI from the package, www/'s two JSON files, and meta.json (first-party owners)
#     from the Nix config.
#
# Anyone who reaches the page sees the titles of private repos' issues and PRs: put it
# behind an access proxy (Cloudflare Access) or a loopback/VPN address.
#
# The GitHub token is read from `tokenFile` through LoadCredential. A fine-grained token
# with read-only Contents, Issues, Pull requests and Metadata on the repos is enough. Each
# run costs about 7 GraphQL points per repo for the Downloads tab, plus about 4 per
# first-party repo for the PR tab, from the token owner's 5000 an hour.
#
# Claude's summaries are not run (no Claude login here): the page says Claude is off.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (lib) mkOption types;
  cfg = config.services.craft-repo-status;

  stateDir = "/var/lib/craft-repo-status";
  www = "${stateDir}/www";

  categoryType = types.enum [
    "app"
    "library"
    "assets"
    "ci"
    "tooling"
  ];

  owners =
    if cfg.firstPartyOwners != null then
      cfg.firstPartyOwners
    else
      lib.unique (map (r: lib.toLower (lib.head (lib.splitString "/" r))) cfg.repos);

  configFile = (pkgs.formats.toml { }).generate "craft_status_config.toml" (
    lib.recursiveUpdate {
      inherit (cfg) repos categories;
      poll_minutes = cfg.intervalMinutes;
      stale_minutes = cfg.staleMinutes;
      pr_review = {
        first_party_owners = owners;
        poll_minutes = cfg.intervalMinutes;
        stale_minutes = cfg.staleMinutes;
        claude.enabled = false;
      };
    } cfg.settings
  );

  # What the page's get_meta adds in a browser (patches/craft-repo-status/0002).
  metaFile = pkgs.writeText "craft-repo-status-meta.json" (
    builtins.toJSON { first_party_owners = map lib.toLower owners; }
  );

  # The PR tab footer's status, which only the tray app knows: no budget, Claude off.
  prStatus = builtins.toJSON {
    poll_secs = cfg.intervalMinutes * 60;
    stale_after_secs = cfg.staleMinutes * 60;
    claude = {
      enabled = false;
      available = false;
      model = "";
      spent_today = 0;
      max_usd_per_day = 0;
      runs_last_hour = 0;
      max_runs_per_hour = 0;
    };
  };

  fetchScript = pkgs.writeShellApplication {
    name = "craft-repo-status-fetch";
    runtimeInputs = [
      cfg.package
      pkgs.coreutils
      pkgs.jq
    ];
    text = ''
      GITHUB_TOKEN=$(< "$CREDENTIALS_DIRECTORY/github-token")
      export GITHUB_TOKEN
      ln -sfn ${configFile} "$HOME/.craft_status_config.toml"
      mkdir -p "$XDG_CACHE_HOME/craft-status" ${www}
      failed=0

      # The Downloads tab. Its snapshot is also the cache pr-fetch reads for each repo's
      # urgent issues and icon, as in the tray app.
      snap="$XDG_CACHE_HOME/craft-status/snapshot.json"
      if craft-fetch --snapshot "$snap.new" && [ -s "$snap.new" ]; then
        mv "$snap.new" "$snap"
        install -m 0640 "$snap" ${www}/.dev-snapshot.json
        mv ${www}/.dev-snapshot.json ${www}/dev-snapshot.json
      else
        echo "craft-fetch failed" >&2
        failed=1
      fi

      # The PR tab.
      rm -f ${www}/.dev-data.json
      pr-fetch --all --details ${toString cfg.prDetails} --dump ${www}/.dev-data.json || failed=1
      if [ -s ${www}/.dev-data.json ]; then
        jq --argjson status ${lib.escapeShellArg prStatus} '.status = $status' \
          ${www}/.dev-data.json > ${www}/.dev-data.json.new
        chmod 0640 ${www}/.dev-data.json.new
        mv ${www}/.dev-data.json.new ${www}/dev-data.json
        rm -f ${www}/.dev-data.json
      fi

      exit "$failed"
    '';
  };
in
{
  options.services.craft-repo-status = {
    enable = lib.mkEnableOption "Craft Repo Status, a read-only web page of GitHub repos' releases, issues and pull requests";

    package = mkOption {
      type = types.package;
      description = "Craft Repo Status's fetchers and UI (autocraft-nix's packages.craft-repo-status).";
    };

    repos = mkOption {
      type = types.listOf types.str;
      example = [ "Avunu/nixos-cluster-orchestration" ];
      description = "The repos to show, as owner/name.";
    };

    firstPartyOwners = mkOption {
      type = types.nullOr (types.listOf types.str);
      default = null;
      example = [ "Avunu" ];
      description = ''
        Owners whose repos are your own: their PRs are graded on the PR tab, and anyone
        else's repos are tagged third party. null = every owner in `repos`.
      '';
    };

    categories = mkOption {
      type = types.attrsOf categoryType;
      default = { };
      example = {
        "Avunu/nixos-cluster-orchestration" = "library";
      };
      description = "What each repo is, for the Type column and the kind chips. Any repo not named shows as —.";
    };

    tokenFile = mkOption {
      type = types.str;
      example = "/run/secrets/github-token";
      description = "A file holding the GitHub token the fetchers use, read through LoadCredential.";
    };

    intervalMinutes = mkOption {
      type = types.ints.positive;
      default = 60;
      description = "Minutes from the end of one fetch to the start of the next.";
    };

    staleMinutes = mkOption {
      type = types.ints.positive;
      default = 3 * cfg.intervalMinutes;
      defaultText = lib.literalExpression "3 * intervalMinutes";
      description = "How old the data gets before the page flags it STALE.";
    };

    prDetails = mkOption {
      type = types.ints.unsigned;
      default = 25;
      description = "How many of each repo's open PRs to inspect closely (checks, reviews, CodeRabbit) per fetch, most promising first.";
    };

    settings = mkOption {
      inherit (pkgs.formats.toml { }) type;
      default = { };
      example = {
        pr_review.exclude_repos = [ "Avunu/archive" ];
      };
      description = "More of upstream's config file (craft_status_config.template.toml), merged over what the options above set.";
    };

    listen = {
      address = mkOption {
        type = types.str;
        default = "127.0.0.1";
        description = "Where nginx serves the page.";
      };
      port = mkOption {
        type = types.port;
        default = 3006;
        description = "The page's port.";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    users.users.craft-repo-status = {
      isSystemUser = true;
      group = "craft-repo-status";
      home = stateDir;
    };
    users.groups.craft-repo-status = { };
    # nginx reads www/ through the group; nobody else can.
    users.users.${config.services.nginx.user}.extraGroups = [ "craft-repo-status" ];

    systemd.services.craft-repo-status-fetch = {
      description = "Craft Repo Status: fetch from GitHub";
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];
      environment = {
        HOME = stateDir;
        XDG_CACHE_HOME = "${stateDir}/cache";
      };
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe fetchScript;
        User = "craft-repo-status";
        Group = "craft-repo-status";
        StateDirectory = "craft-repo-status";
        StateDirectoryMode = "0750";
        UMask = "0027";
        LoadCredential = [ "github-token:${cfg.tokenFile}" ];
        # A fetch of many repos takes minutes; give up on a hung one.
        TimeoutStartSec = "45min";
        NoNewPrivileges = true;
        PrivateTmp = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateDevices = true;
        ProtectKernelTunables = true;
        ProtectControlGroups = true;
        RestrictSUIDSGID = true;
        LockPersonality = true;
      };
    };

    systemd.timers.craft-repo-status-fetch = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "1min";
        OnUnitInactiveSec = "${toString cfg.intervalMinutes}min";
      };
    };

    services.nginx = {
      enable = true;
      virtualHosts.craft-repo-status = {
        listen = [
          {
            addr = cfg.listen.address;
            inherit (cfg.listen) port;
          }
        ];
        root = "${cfg.package}/share/craft-repo-status/ui";
        extraConfig = ''
          add_header Content-Security-Policy "default-src 'self'; img-src 'self' data: https:; style-src 'self' 'unsafe-inline'; frame-ancestors 'none'" always;
          add_header X-Content-Type-Options nosniff always;
          add_header Referrer-Policy no-referrer always;
        '';
        locations =
          lib.genAttrs [ "= /dev-snapshot.json" "= /dev-data.json" ] (loc: {
            alias = "${www}/${lib.removePrefix "= /" loc}";
            # Cache-Control: no-cache. Not add_header, which would drop the server's.
            extraConfig = "expires -1;";
          })
          // {
            "= /meta.json".alias = metaFile;
          };
      };
    };
  };
}
