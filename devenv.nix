{ pkgs, ... }:

{
  languages.elixir = {
    enable = true;
    package = pkgs.beam.packages.erlang_29.elixir_1_20;
    lsp.enable = false;
  };

  scripts = {
    fetch-deps.exec = ''
      set -e
      mix local.hex --force --if-missing
      mix local.rebar --force --if-missing
      mix deps.get --check-locked
    '';

    check-format.exec = "mix format --check-formatted";
    check-credo.exec = "MIX_ENV=test mix credo --strict";
    check-dialyzer.exec = "MIX_ENV=test mix dialyzer";
    check-docs.exec = "mix docs --warnings-as-errors";

    # The compiler's type checker reports violations as warnings.
    check-tests.exec = ''
      set -e
      MIX_ENV=test mix compile --warnings-as-errors
      MIX_ENV=test mix test --cover --warnings-as-errors
    '';

    # Needs a running server, see the README.
    check-integration.exec = ''
      set -e
      fetch-deps
      MIX_ENV=test mix test --only integration
    '';
  };

  # `devenv test` runs every check but the integration tests, as CI does.
  enterTest = ''
    set -e
    fetch-deps
    mix hex.audit
    check-format
    check-tests
    check-credo
    check-dialyzer
    check-docs
  '';
}
