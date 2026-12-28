# services.autocraft.pods, driven by upstream's own client and pod specs (tests/pods.mjs): what
# AutoCraft's launcher, workspaces and build steps do to a cluster, done to autocraft-pods. Two
# checks: on a machine, and (`nested`) in a NixOS container on it, as a cluster app runs.
{
  pkgs,
  checks,
  self,
  nested ? false,
}:

let
  app = import ./lib/test-app.nix { inherit pkgs; };
  autocraft = {
    imports = [ self.nixosModules.default ];
    services.autocraft = {
      enable = true;
      baseUrl = "https://autocraft.example.test";
      inherit (app) secretFiles;
      homeOwner = "Avunu";
      operators = [ "alice" ];
      pipeline = "on";
      pods = {
        enable = true;
        cpus = 2;
        memoryMB = 3072;
        minFreeGB = 1;
        volumeGB = 1;
        workspace.memoryMB = 512;
        build.memoryMB = 512;
      };
    };
    system.stateVersion = "26.11";
  };
in
checks.nixosTest (if nested then "pods-nested" else "pods") {
  nodes.machine = {
    imports = pkgs.lib.optional (!nested) autocraft;
    # The driver has a machine panic when anything runs out of memory; a pod here is meant to.
    boot.kernel.sysctl."vm.panic_on_oom" = pkgs.lib.mkForce 0;
    # What a pod that may reach the internet tries: a public address, which is another machine as
    # far as this one can tell, and a private one.
    networking.interfaces = pkgs.lib.optionalAttrs (!nested) {
      private0 = {
        virtual = true;
        ipv4.addresses = [
          {
            address = "10.99.0.1";
            prefixLength = 32;
          }
        ];
      };
    };
    networking.firewall.allowedTCPPorts = [ 8000 ];
    boot.kernel.sysctl."net.ipv4.ip_forward" = 1;
    systemd.services = {
      web = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 -m http.server 8000 --directory /etc/ssl";
      };
      public = {
        wantedBy = [ "multi-user.target" ];
        after = [ "network.target" ];
        path = [ pkgs.iproute2 ];
        script = ''
          ip netns add public
          ip link add public0 type veth peer name eth0 netns public
          ip addr add 198.51.100.1/32 dev public0
          ip link set public0 up
          ip route add 203.0.113.1/32 dev public0
          ip -n public addr add 203.0.113.1/32 dev eth0
          ip -n public link set eth0 up
          ip -n public route add 198.51.100.1/32 dev eth0
          ip -n public route add default via 198.51.100.1
          exec ip netns exec public ${pkgs.python3}/bin/python3 -m http.server 8000 --directory /etc/ssl
        '';
      };
    };
    virtualisation.memorySize = 6144;
    virtualisation.cores = 4;
    virtualisation.diskSize = 8192;
    # As an app container of nixos-cluster-orchestration: its own network, systemd's default
    # syscall filter and devices, and no user namespace.
    containers = pkgs.lib.optionalAttrs nested {
      app = {
        autoStart = true;
        # NixOS gives a container one minute. AutoCraft's setup alone can take that long on
        # a busy CI runner, and the container is then killed and started again, for ever.
        timeoutStartSec = "14min";
        privateNetwork = true;
        enableTun = true;
        hostAddress = "10.99.0.1";
        localAddress = "10.99.0.2";
        config = autocraft;
      };
    };
  };

  testScript = ''
    test = "${./pods.mjs}"
    package = "${self.packages.${pkgs.stdenv.hostPlatform.system}.autocraft}"
    run = (
        "systemd-run --pipe --wait --quiet --collect"
        " -p User=autocraft -p EnvironmentFile=$(systemctl show -p EnvironmentFiles --value autocraft-runner.service | cut -d' ' -f1)"
        " -p Environment=PATH=${pkgs.git}/bin"
        " -p BindReadOnlyPaths=/run/autocraft-pods/client:/run/secrets/kubernetes.io/serviceaccount"
        f" ${pkgs.nodejs_26}/bin/node --no-warnings {test} {package}/lib/autocraft"
    )

    def check(where, inside):
        with subtest(f"{where}: the service and its client"):
            inside("systemctl is-active autocraft-pods.service")
            # AutoCraft's own runner ends pods it did not start, as it should.
            inside("systemctl stop autocraft-runner.service autocraft-periodic.service")
            print(inside(f"{run} client"))
            inside("systemctl start autocraft-runner.service autocraft-periodic.service")
            inside("timeout 60 bash -c 'until (echo > /dev/tcp/127.0.0.1/8981) 2>/dev/null; do sleep 0.5; done'")
            print(inside(f"{run} worker {'nested' if nested else 'direct'}"))
        with subtest(f"{where}: AutoCraft takes it for its build environment, and its item core is on"):
            print(inside("autocraft-server envs list"))
            inside("autocraft-server core on | grep -q 'already on'")
            inside("timeout 240 sh -c 'until autocraft-server envs list | grep -E \"^pods .*(online|ok|ready)\"; do sleep 2; done'")
        with subtest(f"{where}: a restart leaves nothing behind"):
            inside("systemctl restart autocraft-pods.service")
            inside("test -z \"$(ls /run/autocraft-pods/pods | grep -v crun)\" && ! grep -q /run/autocraft-pods/pods/ /proc/self/mountinfo")
            inside("systemctl is-active autocraft-runner.service")

    nested = ${if nested then "True" else "False"}

    def inside(cmd, timeout=900):
        if not nested:
            return machine.succeed(cmd, timeout=timeout)
        machine.succeed(f"cat > /var/lib/nixos-containers/app/cmd.sh <<'EOF'\n{cmd}\nEOF")
        return machine.succeed("nixos-container run app -- /run/current-system/sw/bin/bash -l /cmd.sh 2>&1", timeout=timeout)

    if nested:
        machine.wait_for_unit("container@app.service")
    inside("timeout 240 sh -c 'until systemctl is-active autocraft-runner.service && systemctl is-active autocraft-pods.service; do sleep 1; done'")
    check("in a container" if nested else "on a machine", inside)
  '';
}
