# Runs a hook the way the agent does: sources it in a wrapper that records what
# it exports, then passes that on to the hooks after it (runWrappedShellScriptHook
# in buildkite/agent's internal/job/executor.go). As under the agent, a hook
# that exits early passes nothing on. Only the plugin's DOCKER_RUN_PLUGIN_*
# variables are carried over, and only added or changed ones: unlike the agent,
# an unset is not. They are listed with `compgen -e` rather than parsed out of
# `env`, and written back with `%q`, so a multi-line value can't forge one.
run_hook() {
  local env_file="${BATS_TEST_TMPDIR}/hook.env"
  rm -f "$env_file"
  # shellcheck disable=SC2016
  run bash -c '
    . "$1"
    status=$?
    for name in $(compgen -e); do
      if [[ "$name" == DOCKER_RUN_PLUGIN_* ]]; then
        printf "export %s=%q\n" "$name" "${!name}"
      fi
    done > "$2"
    exit "$status"
  ' _ "$1" "$env_file"
  if [[ -f "$env_file" ]]; then
    # shellcheck disable=SC1090
    source "$env_file"
  fi
}
