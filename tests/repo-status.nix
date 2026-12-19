# One VM running services.craft-repo-status with no way out to GitHub (the fetchers trust
# only their built-in roots and call api.github.com, so GitHub cannot be faked here). What
# reaches GitHub was tried by hand; this checks the rest:
#   - the fetch reads its token from the credential, records each repo's failure, and still
#     publishes both files whole; the run then fails, so systemd shows it
#   - only first-party repos are fetched for the PR tab
#   - the config's categories reach the snapshot
#   - nginx serves the page with static.css, the JSON beside it, meta.json from the Nix
#     config and the page's headers
#   - the published files are the service's and nginx's alone
{ pkgs, self }:

pkgs.testers.runNixOSTest {
  name = "craft-repo-status";

  nodes.machine = {
    imports = [ self.nixosModules.repo-status ];
    environment.etc."repo-status-token".text = "test-token";
    environment.systemPackages = [
      pkgs.curl
      pkgs.jq
    ];
    services.craft-repo-status = {
      enable = true;
      repos = [
        "Avunu/one"
        "https://github.com/someone/else"
      ];
      firstPartyOwners = [ "Avunu" ];
      categories."Avunu/one" = "library";
      tokenFile = "/etc/repo-status-token";
    };
  };

  testScript = ''
    import json

    machine.wait_for_unit("nginx.service")
    machine.wait_for_unit("craft-repo-status-fetch.timer")

    with subtest("a fetch with no GitHub publishes each repo's failure, and fails"):
        machine.fail("systemctl start craft-repo-status-fetch.service")
        journal = machine.succeed("journalctl -u craft-repo-status-fetch.service")
        assert "no GitHub token" not in journal.lower(), journal
        assert "Avunu/one:" in journal, journal
        assert "1 repo(s) failed" in journal, journal
        assert "someone/else:" not in journal, "a third party was fetched for the PR tab"

    with subtest("both files are published, and only the service and nginx read them"):
        out = machine.succeed("stat -c '%U:%G %a' /var/lib/craft-repo-status/www/dev-snapshot.json /var/lib/craft-repo-status/www/dev-data.json")
        assert out.split() == ["craft-repo-status:craft-repo-status", "640"] * 2, out
        machine.succeed("test ! -e /var/lib/craft-repo-status/www/.dev-data.json")
        machine.fail("su -s /bin/sh nobody -c 'cat /var/lib/craft-repo-status/www/dev-data.json'")

    with subtest("nginx serves the page"):
        headers = machine.succeed("curl -sfI http://127.0.0.1:3006/")
        assert "Content-Security-Policy: default-src 'self'" in headers, headers
        page = machine.succeed("curl -sf http://127.0.0.1:3006/")
        assert 'href="static.css"' in page, page
        machine.succeed("curl -sf http://127.0.0.1:3006/build/main.js | grep -q meta.json")
        machine.succeed("curl -sf http://127.0.0.1:3006/static.css | grep -q '#refresh'")

    with subtest("the snapshot has every repo, with its category and its error"):
        snap = json.loads(machine.succeed("curl -sf http://127.0.0.1:3006/dev-snapshot.json"))
        repos = {r["repo"]: r for r in snap["repos"]}
        assert sorted(repos) == ["Avunu/one", "someone/else"], repos.keys()
        assert repos["Avunu/one"]["category"] == "library", repos["Avunu/one"]
        assert repos["someone/else"]["category"] == "other", repos["someone/else"]
        assert all(r.get("error") for r in repos.values()), repos

    with subtest("the PR data says Claude is off, and meta.json who is first party"):
        data = json.loads(machine.succeed("curl -sf http://127.0.0.1:3006/dev-data.json"))
        assert data["status"]["claude"]["enabled"] is False, data["status"]
        assert data["status"]["stale_after_secs"] == 3 * 3600, data["status"]
        meta = json.loads(machine.succeed("curl -sf http://127.0.0.1:3006/meta.json"))
        assert meta == {"first_party_owners": ["avunu"]}, meta
        machine.succeed("curl -sfI http://127.0.0.1:3006/dev-data.json | grep -qi 'cache-control: no-cache'")

    with subtest("the config the fetchers read is the one from Nix"):
        config = machine.succeed("cat /var/lib/craft-repo-status/.craft_status_config.toml")
        assert 'first_party_owners = ["Avunu"]' in config, config
        assert "enabled = false" in config, config
  '';
}
