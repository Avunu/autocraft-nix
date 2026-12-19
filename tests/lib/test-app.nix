# A throwaway GitHub App for the VM tests: a fresh key, made at build time; no such App
# exists. `secretFiles` is services.autocraft's, one file per field.
{ pkgs }:

let
  webhookSecret = "test-webhook-secret";
  secrets = pkgs.runCommand "autocraft-test-secrets" { nativeBuildInputs = [ pkgs.openssl ]; } ''
    mkdir $out
    openssl genrsa -out $out/github_app_private_key 2048
    echo 0123456789abcdef0123456789abcdef0123456789abcdef > $out/session_key
    echo 1 > $out/github_app_id
    echo test-app > $out/github_app_slug
    echo Iv1.testclient > $out/github_app_client_id
    echo test-client-secret > $out/github_app_client_secret
    echo ${webhookSecret} > $out/github_app_webhook_secret
  '';
in
{
  inherit webhookSecret;
  secretFiles = pkgs.lib.genAttrs [
    "session_key"
    "github_app_id"
    "github_app_slug"
    "github_app_private_key"
    "github_app_client_id"
    "github_app_client_secret"
    "github_app_webhook_secret"
  ] (f: "${secrets}/${f}");
}
