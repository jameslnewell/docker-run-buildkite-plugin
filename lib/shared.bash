#!/usr/bin/env bash

# Names the container (and the propagate-docker temp marker) for this run.
#
# A step can use the plugin more than once — as pre-command setup, as the
# command itself, as post-command teardown — and each of those runs creates its
# own container that lives until pre-exit. Keying the name on the job alone
# would make the second `docker create` fail with "container name already in
# use", so the pre/post hooks get the hook phase appended. The command hook
# keeps the bare job-id name it has always had.
plugin_run_name() {
  local hook="${BUILDKITE_PLUGIN_DOCKER_RUN_HOOK:-command}"
  if [[ "$hook" == "command" ]]; then
    printf '%s\n' "docker-run-buildkite-plugin-${BUILDKITE_JOB_ID}"
  else
    printf '%s\n' "docker-run-buildkite-plugin-${BUILDKITE_JOB_ID}-${hook}"
  fi
}

# Fails on a `hook` value no router handles. Every hook would otherwise skip
# the entry, and the step would pass without it. Also fails without a job ID,
# which names the containers and keys the markers that hooks/pre-command and
# lib/step-command.bash export, where an empty one would match an unset marker.
plugin_check_hook() {
  if [[ -z "${BUILDKITE_JOB_ID:-}" ]]; then
    echo "+++ Error: The docker-run plugin needs BUILDKITE_JOB_ID, which the agent sets for every job."
    exit 1
  fi
  case "${BUILDKITE_PLUGIN_DOCKER_RUN_HOOK:-command}" in
    command | pre-command | post-command) ;;
    *)
      echo "+++ Error: The docker-run plugin's hook option must be command, pre-command or post-command, not \"${BUILDKITE_PLUGIN_DOCKER_RUN_HOOK}\"."
      exit 1
      ;;
  esac
}

# Reads a plugin array option into the global `result` array, returning non-zero
# when the option is unset so callers can branch on it. Named after (and behaving
# like) plugin_read_list_into_result in the official buildkite docker plugin.
#
# Items are appended to the array rather than printed and re-read line by line.
# A list item may legitimately contain newlines — `command: ["/bin/sh", "-ec", <script>]`
# passes an entire shell script as a single item — and any newline-delimited
# round-trip (`printf '%s\n'` piped into `mapfile -t`) turns such an item into one
# argv entry per line. That failure is silent and green: `sh -c` runs the first
# line as the script and binds the remaining lines to $0, $1, … so a step whose
# script is `cd <dir>` followed by real work only ever runs the `cd`, which
# succeeds.
plugin_read_list_into_result() {
  local prefix="$1"
  local i=0
  result=()
  while true; do
    local var="${prefix}_${i}"
    local value="${!var:-}"
    [[ -z "$value" ]] && break
    result+=("$value")
    # i=$((...)) rather than (( i++ )): the latter evaluates to 0 when i=0, which
    # set -e reads as a failure and would drop every item after index 0.
    i=$((i + 1))
  done
  # The agent exports the unindexed variable when the option was given as a
  # scalar rather than a YAML array.
  if [[ ${#result[@]} -eq 0 && -n "${!prefix:-}" ]]; then
    result+=("${!prefix}")
  fi
  [[ ${#result[@]} -gt 0 ]]
}

# Copies one path out of a stopped container to `to` on the agent, a directory
# as its contents. A `from` the container does not have is logged and skipped;
# any other failure returns non-zero.
plugin_copy_out() {
  local container="$1"
  local from="$2"
  local to="$3"
  local source="$from"
  local copy_status=0

  # `docker cp` puts a directory inside a `to` that already exists. Its contents
  # are asked for instead (`/.`), which only a directory has. `docker cp` can't
  # be asked what a path is, or whether it is there, and how it words a missing
  # one varies between Docker versions. Asking for the path as a tar stream
  # answers both: a byte only arrives when the path is there. None arrives when
  # the container has gone or its filesystem can't be read either, so the path
  # is only called missing if / does answer; otherwise the copy below fails with
  # docker's own error.
  #
  # `--follow-link` here and on the copy: without it a `from` that is a symlink
  # is copied as the link, which points nowhere useful on the agent.
  if [[ -n "$(docker cp --follow-link "${container}:${from%/}/." - 2>/dev/null | head -c 1)" ]]; then
    source="${from%/}/."
  elif [[ -z "$(docker cp --follow-link "${container}:${from}" - 2>/dev/null | head -c 1)" \
    && -n "$(docker cp "${container}:/" - 2>/dev/null | head -c 1)" ]]; then
    echo "Skipped ${from}: not found in the container"
    return 0
  fi

  # `docker cp` creates `to` but not the directory it is in.
  mkdir -p "$(dirname "$to")" || copy_status=$?
  if [[ "$copy_status" -eq 0 ]]; then
    set -x
    docker cp --follow-link "${container}:${source}" "$to" || { copy_status=$?; } 2>/dev/null
    { set +x; } 2>/dev/null
  fi

  if [[ "$copy_status" -ne 0 ]]; then
    echo "^^^ +++"
    echo "Error: could not copy ${from} out of the container to ${to}"
    return 1
  fi
  echo "Copied ${from} to ${to}"
}
