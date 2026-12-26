# One VM running services.autocraft offline, with a throwaway GitHub App (a fresh key; no
# such App exists). It checks what works without GitHub:
#   - the secrets JSON is assembled from one file per field, private to the service user
#   - autocraft-setup applies the identity, home owner, operator and pipeline switch, and
#     applies them again unchanged (it runs on every switch)
#   - the dashboard, runner and periodic processes start and stay up
#   - the dashboard needs sign-in, sends sign-in to GitHub with the App's client id, serves
#     the Task Runner helper, and takes only webhooks signed with the App's secret
#   - `jev` is on the processes' PATH, with the TypeSafe key private to the service user; a
#     missing key keeps nothing down (checks.jev has the command itself)
#   - autocraft-repos, which needs GitHub, fails and retries without stopping anything
#   - the daily snapshot writes a backup
{
  pkgs,
  checks,
  self,
}:

let
  app = import ./lib/test-app.nix { inherit pkgs; };
  inherit (app) webhookSecret;
in
checks.nixosTest "server" {
  nodes.machine = {
    imports = [ self.nixosModules.default ];
    virtualisation.memorySize = 3072;
    virtualisation.cores = 2;

    services.autocraft = {
      enable = true;
      baseUrl = "https://autocraft.example.test";
      inherit (app) secretFiles;
      homeOwner = "Avunu";
      operators = [ "alice" ];
      pipeline = "on";
      jev.apiKeyFile = "/etc/typesafe-api-key";
      # Cannot be tracked offline: autocraft-repos must fail without consequences.
      trackedRepos = [ "Avunu/example" ];
    };

    environment.etc."typesafe-api-key".text = "ts-test-key";

    environment.systemPackages = [
      pkgs.curl
      pkgs.openssl
    ];
  };

  testScript = ''
    import hashlib, hmac, json

    base = "http://127.0.0.1:3005"

    def http(args):
        return machine.succeed(f"curl -s -o /dev/null -w '%{{http_code}} %{{redirect_url}}' {args}").split(" ", 1)

    machine.wait_for_unit("autocraft-dashboard.service")
    machine.wait_for_unit("autocraft-runner.service")
    machine.wait_for_unit("autocraft-periodic.service")
    machine.wait_for_open_port(3005)

    with subtest("secrets are assembled and private"):
        st = machine.succeed("stat -c '%a %U' /run/autocraft/secrets.json").strip()
        assert st == "600 autocraft", st
        s = json.loads(machine.succeed("cat /run/autocraft/secrets.json"))
        assert s["github_app_id"] == "1", s["github_app_id"]
        assert s["github_app_webhook_secret"] == "${webhookSecret}"
        assert s["github_app_private_key"].startswith("-----BEGIN"), "private key"

    with subtest("the settings are applied, and applied again unchanged"):
        for _ in range(2):
            machine.succeed("systemctl restart autocraft-setup.service")
            assert machine.succeed("autocraft-server identity").strip() == "app"
            assert machine.succeed("autocraft-server repos home-owner").strip() == "Avunu"
            machine.succeed("autocraft-server access list | grep -E '^alice +operator'")
            machine.succeed("autocraft-server pipeline status | grep -q 'pipeline ON'")

    with subtest("the dashboard"):
        code, _ = http(f"{base}/")
        assert code == "401", f"/ without a session: {code}"
        code, loc = http(f"{base}/auth/signin")
        assert code == "303", f"/auth/signin: {code}"
        assert loc.startswith("https://github.com/login/oauth/authorize"), loc
        assert "client_id=Iv1.testclient" in loc, loc
        assert "redirect_uri=https%3A%2F%2Fautocraft.example.test%2Fauth%2Fcallback" in loc, loc
        code, _ = http(f"{base}/mcp/autocraft.mjs")
        assert code == "200", f"Task Runner helper: {code}"

    with subtest("jev and its key"):
        key = "/run/autocraft/jev-api-key"
        assert machine.succeed(f"stat -c '%a %U' {key}").strip() == "600 autocraft"
        for unit in ["autocraft-dashboard", "autocraft-runner", "autocraft-periodic"]:
            pid = machine.succeed(f"systemctl show -p MainPID --value {unit}.service").strip()
            env = dict(
                e.split("=", 1) for e in machine.succeed(f"cat /proc/{pid}/environ").split("\0") if "=" in e
            )
            assert env["TYPESAFE_API_KEY_FILE"] == key, unit
            # As the service user: the key is read, and only the network is missing.
            status, out = machine.execute(
                f"echo '{{}}' | runuser -u autocraft -- env -i PATH={env['PATH']} TYPESAFE_API_KEY_FILE={key} jev --compact ask 2>&1"
            )
            assert status == 1 and out.startswith("jev: request failed: "), f"{unit}: {out}"
        assert "Jev in use" in machine.succeed("autocraft-server inference jev")

    with subtest("webhooks need the App's signature"):
        body = '{"zen":"test","hook_id":1}'
        machine.succeed(f"echo '{body}' | head -c -1 > /tmp/body.json")
        sig = hmac.new(b"${webhookSecret}", body.encode(), hashlib.sha256).hexdigest()
        hook = f"-X POST -H 'X-GitHub-Event: ping' -H 'X-GitHub-Delivery: 1' -H 'Content-Type: application/json' --data-binary @/tmp/body.json {base}/webhooks/github"
        code, _ = http(hook)
        assert code == "401", f"unsigned delivery: {code}"
        code, _ = http(f"-H 'X-Hub-Signature-256: sha256={sig}' {hook}")
        assert code == "200", f"signed delivery: {code}"
        bad = hmac.new(b"wrong", body.encode(), hashlib.sha256).hexdigest()
        code, _ = http(f"-H 'X-Hub-Signature-256: sha256={bad}' {hook}")
        assert code == "401", f"wrongly signed delivery: {code}"

    with subtest("tracking without GitHub fails and keeps nothing down"):
        machine.wait_until_succeeds(
            "journalctl -u autocraft-repos.service | grep -q 'could not track Avunu/example'"
        )
        machine.fail("systemctl is-active autocraft-repos.service")
        for unit in ["autocraft-dashboard", "autocraft-runner", "autocraft-periodic"]:
            machine.succeed(f"systemctl is-active {unit}.service")

    with subtest("the processes stay up"):
        machine.sleep(15)
        for unit in ["autocraft-dashboard", "autocraft-runner", "autocraft-periodic"]:
            machine.succeed(f"systemctl is-active {unit}.service")
            n = machine.succeed(f"systemctl show -p NRestarts --value {unit}.service").strip()
            assert n == "0", f"{unit} restarted {n} times"

    with subtest("the daily snapshot"):
        machine.succeed("systemctl start autocraft-backup.service")
        machine.succeed("ls /var/lib/autocraft/backups/daily-*.db.*")

    with subtest("a missing Jev key keeps nothing down"):
        machine.succeed("rm /etc/typesafe-api-key && systemctl restart autocraft-secrets.service")
        machine.fail("test -e /run/autocraft/jev-api-key")
        for unit in ["autocraft-dashboard", "autocraft-runner", "autocraft-periodic"]:
            machine.wait_for_unit(f"{unit}.service")
  '';
}
