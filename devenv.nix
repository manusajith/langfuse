{ pkgs, ... }:

{
  languages.elixir = {
    enable = true;
    package = pkgs.beam.packages.erlang_29.elixir_1_20;
  };

  packages = [ pkgs.git ];

  enterShell = ''
    export MIX_OS_DEPS_COMPILE_PARTITION_COUNT="$(${pkgs.coreutils}/bin/nproc)"
  '';

  scripts.setup.exec = ''
    set -e
    mix local.hex --if-missing --force
    mix local.rebar --if-missing --force
    mix deps.get --check-locked
  '';

  enterTest = ''
    set -e
    unset LANGFUSE_HOST LANGFUSE_PUBLIC_KEY LANGFUSE_SECRET_KEY LANGFUSE_PROJECT_ID
    unset LANGFUSE_ENVIRONMENT LANGFUSE_CACERTFILE
    export MIX_ENV=dev
    setup
    mix format --check-formatted
    mix credo --strict
    mix docs --warnings-as-errors
    export MIX_ENV=test
    mix compile --warnings-as-errors
    mix test --warnings-as-errors
  '';

  scripts.test-live.exec = ''
    : "''${LANGFUSE_HOST:?Set LANGFUSE_HOST to a local Langfuse instance}"
    : "''${LANGFUSE_SECRET_KEY:?Set LANGFUSE_SECRET_KEY for a disposable project}"
    : "''${LANGFUSE_PROJECT_ID:-''${LANGFUSE_PUBLIC_KEY:?Set LANGFUSE_PROJECT_ID or LANGFUSE_PUBLIC_KEY}}"
    mix test test/langfuse/v4_integration_test.exs --include langfuse_live "$@"
  '';

  git-hooks.hooks = {
    mix-format = {
      enable = true;
      name = "mix format";
      entry = "mix format --check-formatted";
      files = "\\.exs?$";
      pass_filenames = false;
    };
  };
}
