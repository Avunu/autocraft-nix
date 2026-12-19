# One VM running services.autocraft (offline, with the throwaway App) and a Task Runner of
# the operator alice, under services.autocraft-task-runner. The harness is upstream's
# scripts/fake-claude.mjs, built as a Nix `claude`: it answers like claude and reports what
# the sandbox let it see. It checks:
#   - the user service waits for the runner's login (no credential, no start)
#   - a credential the server's CLI makes logs the runner in, without the Connect page
#   - `autocraft doctor` passes on NixOS: bubblewrap found, a sandbox starts, the Nix-built
#     harness runs inside it
#   - a call the server queues is claimed, run in the sandbox and answered; inside, the
#     harness has /work and an empty home, and the token in its environment
#   - a shell in the runner's sandbox reads the store, git and the CA bundle, cannot write
#     /usr or the store, and cannot read alice's home, ~/.ssh or the runner's credential
# Before it claims, the runner reads the Claude login's plan usage from api.anthropic.com
# and holds while it cannot. The VM answers that host itself (/etc/hosts, a self-signed
# certificate the runner is told to trust): low usage, so the runner claims.
{
  pkgs,
  self,
  system,
}:

let
  app = import ./lib/test-app.nix { inherit pkgs; };

  # upstream's stand-in for `claude` in sandbox tests, run by a Nix-built Node. Its reply (a
  # report of what it saw) is cut to one short line, so `remote test-call`, which prints 80
  # characters of a reply, shows all of it.
  fakeClaude = pkgs.writeShellScriptBin "claude" ''
    fake=${self.inputs.autocraft}/scripts/fake-claude.mjs
    if [ "''${1-}" = --version ]; then exec ${pkgs.nodejs_26}/bin/node "$fake" "$@"; fi
    set -o pipefail
    ${pkgs.nodejs_26}/bin/node "$fake" "$@" | ${pkgs.jq}/bin/jq -c --unbuffered '
      if .type == "result" then .result |= (fromjson | "cwd=\(.cwd) home=\(.home) token=\(.token)") else . end'
  '';

  # The runner's own sandbox, with a shell in it: what may it read? Run as the runner's user.
  sandboxProbe = pkgs.writeText "sandbox-probe.mjs" ''
    import { spawnSync } from "node:child_process";
    const h = await import(process.argv[2]);
    const c = h.claudeSandbox({ claudeBin: "${pkgs.bashNonInteractive}/bin/bash", claudeArgs: ["-c", process.argv[3]], mounts: [] });
    const r = spawnSync(c.cmd, c.args, { env: c.env, encoding: "utf8" });
    process.stdout.write(r.stdout + r.stderr);
    process.exitCode = r.status ?? 1;
  '';

  usageHost = "api.anthropic.com";
  usageCert = pkgs.runCommand "fake-usage-cert" { nativeBuildInputs = [ pkgs.openssl ]; } ''
    mkdir $out
    openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj /CN=${usageHost} \
      -addext subjectAltName=DNS:${usageHost} -keyout $out/key.pem -out $out/cert.pem
  '';
  # GET /api/oauth/usage: 1 % of both windows used, resetting in an hour.
  fakeUsage = pkgs.writers.writePython3 "fake-usage" { flakeIgnore = [ "E501" ]; } ''
    import datetime
    import http.server
    import json
    import ssl


    class Usage(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            at = datetime.datetime.now(datetime.timezone.utc)
            later = (at + datetime.timedelta(hours=1)).isoformat()
            w = {"utilization": 1, "resets_at": later}
            body = json.dumps({"five_hour": w, "seven_day": w}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)


    httpd = http.server.HTTPServer(("127.0.0.1", 443), Usage)
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(
        "${usageCert}/cert.pem",
        "${usageCert}/key.pem",
    )
    httpd.socket = ctx.wrap_socket(httpd.socket, server_side=True)
    httpd.serve_forever()
  '';
in
pkgs.testers.runNixOSTest {
  name = "autocraft-task-runner";

  nodes.machine = {
    imports = [
      self.nixosModules.server
      self.nixosModules.task-runner
    ];
    virtualisation.memorySize = 3072;
    virtualisation.cores = 2;

    services.autocraft = {
      enable = true;
      baseUrl = "http://127.0.0.1:3005";
      inherit (app) secretFiles;
      homeOwner = "Avunu";
      operators = [ "alice" ];
    };

    users.users.alice = {
      isNormalUser = true;
      uid = 1000;
    };

    services.autocraft-task-runner = {
      enable = true;
      user = "alice";
      claudePackage = fakeClaude;
    };

    environment.systemPackages = [ pkgs.sqlite ];

    networking.hosts."127.0.0.1" = [ usageHost ];
    systemd.services.fake-usage = {
      wantedBy = [ "multi-user.target" ];
      serviceConfig.ExecStart = fakeUsage;
    };
    systemd.user.services.autocraft-task-runner.environment.NODE_EXTRA_CA_CERTS =
      "${usageCert}/cert.pem";
  };

  testScript = ''
    import json

    url = "http://127.0.0.1:3005"

    def alice(cmd):
        return machine.succeed(f"su - alice -c {json.dumps(cmd)}")

    def user_systemctl(args):
        return f"systemctl --user --machine=alice@.host {args}"

    machine.wait_for_unit("autocraft-dashboard.service")
    machine.wait_for_unit("autocraft-runner.service")
    machine.wait_for_open_port(3005)
    machine.wait_for_unit("user@1000.service")
    machine.wait_for_open_port(443)

    with subtest("the runner waits for its login"):
        machine.succeed("test -x /run/current-system/sw/bin/autocraft")
        machine.fail(user_systemctl("is-active autocraft-task-runner.service"))
        cond = machine.succeed(user_systemctl("show -p ConditionResult --value autocraft-task-runner.service")).strip()
        assert cond == "no", f"ConditionResult={cond}"

    with subtest("a credential from the server's CLI logs the runner in"):
        machine.succeed(f"autocraft-server remote token alice --label vm | su - alice -c 'autocraft login {url} --stdin'")
        st = alice("stat -c %a ~/.config/autocraft-runner/credentials.json").strip()
        assert st == "600", st
        machine.succeed("echo sk-ant-oat01-fake | su - alice -c 'autocraft harness claude'")

    with subtest("doctor passes on NixOS"):
        out = machine.succeed("su - alice -c 'autocraft doctor' 2>&1 || true")
        print(out)
        for want in ["ok   platform linux, bubblewrap at /nix/store/", "ok   a sandbox starts", "ok   claude 0.0.0", "ok   claude runs inside the sandbox", "ok   git found", "ok   tar found", "ok   server reachable"]:
            assert want in out, f"doctor lacks {want!r}"

    with subtest("a queued call is run in the sandbox and answered"):
        machine.succeed(user_systemctl("start autocraft-task-runner.service"))
        machine.wait_until_succeeds(user_systemctl("is-active autocraft-task-runner.service"))
        # A call queued before the runner reports itself ready fails at once ("none of their
        # Task Runners is connected and ready"); the first one after is claimed.
        out = machine.wait_until_succeeds("autocraft-server remote test-call alice 2>&1", timeout=300)
        print(out)
        assert "done" in out and "reply:" in out, out
        assert "reply: cwd=/work home=/home/sandbox token=set" in out, out

    with subtest("the sandbox reads the store, and not the user's files"):
        machine.succeed("install -d -m 700 -o alice /home/alice/.ssh && echo secret > /home/alice/.ssh/id_test && chown alice /home/alice/.ssh/id_test")
        def sandboxed(cmd):
            return machine.execute(
                "su - alice -c " + json.dumps(
                    "eval \"$(grep ^export $(command -v autocraft))\"; "
                    + "${pkgs.nodejs_26}/bin/node ${sandboxProbe} "
                    + "$(dirname $(readlink -f $(command -v autocraft)))/../lib/autocraft-task-runner/autocraft.mjs "
                    + json.dumps(cmd)
                )
            )
        rc, out = sandboxed("ls ${pkgs.bashNonInteractive}/bin && git --version && test -s /etc/ssl/certs/ca-certificates.crt && echo store-ok")
        assert rc == 0 and "store-ok" in out, out
        for path in ["/home/alice/.ssh/id_test", "/home/alice", "/home/alice/.config/autocraft-runner/credentials.json"]:
            # The shell runs (it echoes), and the path is not there for it.
            rc, out = sandboxed(f"echo ran; ls -d {path} 2>&1; cat {path}")
            print(path, rc, out)
            assert "ran" in out and "No such file or directory" in out, f"{path}: {out}"
            assert "secret" not in out and "acrun_" not in out, f"{path}: {out}"
        for path in ["/usr/x", "/nix/store/x"]:
            rc, out = sandboxed(f"echo ran; touch {path}")
            print(path, rc, out)
            assert "ran" in out and "Read-only file system" in out, f"{path} is writable: {out}"
  '';
}
