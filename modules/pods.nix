# services.autocraft.pods: AutoCraft's workspaces without Kubernetes.
#
# Upstream reviews, fixes and builds in pods it starts through the Kubernetes API, and runs none of
# that work outside a cluster. autocraft-pods answers the calls it makes, on loopback, and runs
# each pod's containers with crun on this host. AutoCraft's processes find it as they would a
# cluster: an address in the environment, and a token and CA in the service account's directory.
# No upstream code is patched for it.
#
# What a pod is here:
#   - a fixed unprivileged uid without capabilities, with no new privileges, the default seccomp
#     profile, a read-only root and limits on memory, CPU and processes
#   - no network, unless AutoCraft marks it as one that fetches (`craft.build/network`): then the
#     public internet and nothing private. Repository code never runs in those.
#   - no secret, and the store read-only
{
  config,
  lib,
  pkgs,
  ...
}:

let
  acfg = config.services.autocraft;
  cfg = acfg.pods;
  inherit (lib) mkOption mkIf types;

  images = import ../lib/pod-images.nix { inherit pkgs; };
  toolchains = lib.mapAttrs (
    name: t:
    images.toolchain {
      inherit name;
      inherit (t) nodejs packages;
    }
  ) cfg.toolchains;

  namespace = "autocraft";
  envId = "pods";
  hostAlias = "autocraft-worker-api";
  runDir = "/run/autocraft-pods";
  # Names, not digests: a pod AutoCraft makes after an upgrade gets the new image.
  appImage = "autocraft-nix/autocraft";
  toolchainImage = name: "autocraft-nix/${name}";
  workerPort = lib.last (lib.splitString ":" acfg.workerListen);

  configFile = (pkgs.formats.json { }).generate "autocraft-pods.json" {
    host = "127.0.0.1";
    inherit (cfg) port pidsLimit cpus;
    inherit namespace hostAlias;
    node = "autocraft";
    uid = 10001;
    stateDir = "/var/lib/autocraft-pods";
    runDir = "${runDir}/pods";
    tokenFile = "${runDir}/client/token";
    keyFile = "${runDir}/tls.key";
    certFile = "${runDir}/client/ca.crt";
    seccomp = "${cfg.package}/share/autocraft-pods/seccomp.json";

    memory = cfg.memoryMB * 1024 * 1024;
    minFreeBytes = cfg.minFreeGB * 1024 * 1024 * 1024;
    diskCheckSec = 30;
    images = {
      ${appImage} = images.autocraft { inherit (acfg) package; };
    }
    // lib.mapAttrs' (name: lib.nameValuePair (toolchainImage name)) toolchains;
  };

  # A key pair and a token for this start; AutoCraft reads both again for every call.
  credentials = pkgs.writeShellScript "autocraft-pods-credentials" ''
    set -euo pipefail
    umask 077
    mkdir -p ${runDir}/client
    ${lib.getExe pkgs.openssl} req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
      -keyout ${runDir}/tls.key -out ${runDir}/client/ca.crt -days 3650 \
      -subj /CN=autocraft-pods -addext subjectAltName=IP:127.0.0.1 2>/dev/null
    ${lib.getExe pkgs.openssl} rand -hex 32 > ${runDir}/client/token
    printf ${namespace} > ${runDir}/client/namespace
    chown -R root:${acfg.group} ${runDir}/client
    chmod 0750 ${runDir}/client
    chmod 0440 ${runDir}/client/*
  '';

  quantityMB = n: "${toString n}Mi";
  # The build environment as AutoCraft stores it, applied on every start.
  settings = lib.escapeShellArgs (
    lib.concatLists (
      lib.mapAttrsToList
        (name: value: [
          "--${name}"
          (toString value)
        ])
        {
          inherit namespace;
          label = "This host (autocraft-pods)";
          slots = cfg.buildSlots;
          worker-url = "http://${hostAlias}:${workerPort}";
          capacity = "cluster";
          storage-class = "autocraft-pods";
          workspace-priority = "cluster-default";
          storage = "${toString cfg.volumeGB}Gi";
          cpu-request = "1";
          cpu-limit = toString cfg.cpus;
          memory-request = quantityMB cfg.build.memoryMB;
          memory-limit = quantityMB cfg.build.memoryMB;
          max-pod-memory = quantityMB cfg.memoryMB;
          ephemeral-request = "1Gi";
          ephemeral-limit = "${toString cfg.volumeGB}Gi";
          workspace-slots = cfg.workspaceSlots;
          workspace-cpu-request = "250m";
          workspace-cpu-limit = toString cfg.cpus;
          workspace-memory-request = quantityMB cfg.workspace.memoryMB;
          workspace-memory-limit = quantityMB cfg.workspace.memoryMB;
          workspace-ephemeral-request = "1Gi";
          workspace-ephemeral-limit = "${toString cfg.volumeGB}Gi";
          workspace-storage = "${toString cfg.volumeGB}Gi";
        }
    )
  );
  ac = lib.getExe acfg.package;
  setup = ''
    if ${ac} envs list | ${pkgs.gawk}/bin/awk '{ print $1 }' | grep -qxF ${envId}; then
      ${ac} envs set ${envId} --enabled yes ${settings} >/dev/null
    else
      ${ac} envs add ${envId} --kind kubernetes ${settings} >/dev/null
    fi
    ${lib.concatMapStrings (name: ''
      ${ac} envs set ${envId} --toolchain-image ${lib.escapeShellArg "${name}=${toolchainImage name}"} >/dev/null
    '') (lib.attrNames cfg.toolchains)}
    ${lib.optionalString cfg.itemCore ''
      # One way: it moves the live items to upstream's item core, then switches that on.
      ${ac} core on
    ''}
  '';

  client = {
    after = [ "autocraft-pods.service" ];
    wants = [ "autocraft-pods.service" ];
    serviceConfig.BindReadOnlyPaths = [
      "${runDir}/client:/run/secrets/kubernetes.io/serviceaccount"
    ];
  };
in
{
  options.services.autocraft.pods = {
    enable = lib.mkEnableOption ''
      the workspaces that AutoCraft reviews, fixes and builds in, as crun containers on this host.
      Without it AutoCraft triages and does nothing else'';

    package = mkOption {
      type = types.package;
      description = "The service that runs the pods (autocraft-nix's `packages.autocraft-pods`).";
    };

    itemCore = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Whether to switch on upstream's item core (`autocraft-server core on`), which does the
        reviews and carries out commands. It cannot be undone from here: `false` only leaves it
        as the database has it.
      '';
    };

    port = mkOption {
      type = types.port;
      default = 8982;
      description = "The loopback port autocraft-pods answers on.";
    };

    cpus = mkOption {
      type = types.ints.positive;
      default = 4;
      description = "CPUs all pods may ask for together, and the most one may use.";
    };
    memoryMB = mkOption {
      type = types.ints.positive;
      default = 8192;
      description = "Memory for all pods together, in MiB. A pod that does not fit waits.";
    };
    pidsLimit = mkOption {
      type = types.ints.positive;
      default = 4096;
      description = "Processes and threads in one container.";
    };
    minFreeGB = mkOption {
      type = types.ints.unsigned;
      default = 20;
      description = "Free disk space, in GiB, below which no pod or volume is made. Below half of it the pod that uses the most is ended.";
    };
    volumeGB = mkOption {
      type = types.ints.positive;
      default = 10;
      description = "The most one workspace or build may keep on disk, in GiB. Checked every 30 seconds; a pod past it is ended.";
    };

    workspaceSlots = mkOption {
      type = types.ints.positive;
      default = 2;
      description = "Workspaces at once: one for each review, fix or question at work.";
    };
    workspace.memoryMB = mkOption {
      type = types.ints.positive;
      default = 2048;
      description = "Memory of one workspace, in MiB.";
    };
    buildSlots = mkOption {
      type = types.ints.positive;
      default = 1;
      description = "Builds at once: the checks before a push, and a session's own builds and tests.";
    };
    build.memoryMB = mkOption {
      type = types.ints.positive;
      default = 4096;
      description = "Memory of one build step, in MiB.";
    };

    toolchains = mkOption {
      type = types.attrsOf (
        types.submodule {
          options = {
            nodejs = mkOption {
              type = types.package;
              description = "The Node of the toolchain; its pnpm comes with it.";
            };
            packages = mkOption {
              type = types.listOf types.package;
              default = [ ];
              description = "More packages on its PATH, beside git, Node, Python and a C compiler.";
            };
          };
        }
      );
      description = ''
        The environments a session's commands and builds run in, by upstream's names. A repository
        with a pnpm-lock.yaml gets the nearest `node-<major>`; every other one gets `rust-stable`,
        upstream's name for the default, whatever its language.
      '';
    };
  };

  config = mkIf (acfg.enable && cfg.enable) {
    services.autocraft.pods.toolchains = {
      node-24.nodejs = lib.mkDefault pkgs.nodejs_24;
      rust-stable = {
        nodejs = lib.mkDefault pkgs.nodejs_24;
        packages = with pkgs; [
          cargo
          clippy
          deadnix
          nixfmt
          php
          rustc
          rustfmt
          statix
        ];
      };
    };

    services.autocraft.environment = {
      AUTOCRAFT_IMAGE = appImage;
      KUBERNETES_SERVICE_HOST = "127.0.0.1";
      KUBERNETES_SERVICE_PORT = toString cfg.port;
    };
    services.autocraft.extraSetup = setup;

    assertions = [
      {
        assertion = cfg.workspace.memoryMB <= cfg.memoryMB && cfg.build.memoryMB <= cfg.memoryMB;
        message = "services.autocraft.pods: a workspace and a build must each fit in memoryMB.";
      }
      {
        assertion = lib.hasPrefix "127.0.0.1:" acfg.workerListen;
        message = "services.autocraft.pods: the pods reach the worker API on this host's loopback; leave workerListen on 127.0.0.1.";
      }
    ];

    systemd.services = {
      autocraft-pods = {
        description = "AutoCraft workspaces (pods on crun)";
        wantedBy = [ "multi-user.target" ];
        after = [ "network-online.target" ];
        wants = [ "network-online.target" ];
        serviceConfig = {
          Type = "notify";
          NotifyAccess = "all";
          ExecStartPre = credentials;
          ExecStart = "${lib.getExe cfg.package} ${configFile}";
          Restart = "on-failure";
          RestartSec = 5;
          TimeoutStopSec = 30;
          RuntimeDirectory = "autocraft-pods";
          StateDirectory = "autocraft-pods";
          StateDirectoryMode = "0700";
          # The pods' control groups are below this service's, so its end is theirs.
          Delegate = "cpu memory pids";
          DelegateSubgroup = "service";
          # A pod the kernel ends for its memory is that pod's end only.
          OOMPolicy = "continue";
          TasksMax = "infinity";
          ProtectHome = true;
        };
      };
      autocraft-dashboard = client;
      autocraft-runner = client;
      autocraft-periodic = client;
    };
  };
}
