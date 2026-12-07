source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/shared.bash"

# Matches a plugin the way the agent names it (Plugin.Name in buildkite/agent's
# agent/plugin/plugin.go), which is also how it picks the
# BUILDKITE_PLUGIN_DOCKER_RUN_ prefix. So an entry whose config reaches this
# plugin counts whatever its form: a shorthand, a full URL, any ref, or a
# vendored path. Unlike the agent, it does not decode a percent-encoded path.
_PLUGIN_COUNT_COMMAND_ENTRIES='
def plugin_name:
  sub("#.*$"; "") | sub("\\?.*$"; "") | sub("^[A-Za-z][A-Za-z0-9+.-]*://"; "")
  | gsub("\\\\"; "/") | sub("/+$"; "") | split("/") | last
  | sub("^\\.+"; "") | ascii_downcase | gsub("\\s+"; " ") | gsub("[^a-z0-9]"; "-")
  | gsub("-buildkite-plugin-git"; "") | gsub("-buildkite-plugin"; "");
[ .[]
  | if type == "string" then {(.): null} else . end
  | to_entries[]
  | select(.key | plugin_name == "docker-run")
  # The value hooks/command routes on: the agent upper-cases config keys into
  # env names, so `Hook` counts too; it exports strings, numbers and booleans
  # as text, and nothing at all for a list, a map or null. Unset or empty means
  # `command`.
  | (if (.value | type) == "object"
     then .value | to_entries | map(select(.key | ascii_downcase == "hook")) | first | .value
     else null end)
  | if . == null or . == "" or type == "array" or type == "object" then "command" else tostring end
  | select(. == "command")
] | length
'

# Succeeds when a docker-run entry on the step has `hook: command`, explicitly
# or by default. BUILDKITE_PLUGINS lists every plugin on the step with its
# config.
plugin_has_command_entry() {
  local plugins="${BUILDKITE_PLUGINS:-}"
  local mentions count

  [[ -n "$plugins" ]] || return 1

  if ! command -v jq >/dev/null 2>&1; then
    # Every docker-run entry's location says docker, whatever its case, and
    # this entry is one of them. So a single mention means there is no other
    # entry, and the common case, one entry, works without jq. Telling more
    # apart needs jq: matching JSON with patterns is how a second entry slips
    # through and the command runs twice.
    mentions="$(tr '\n' ' ' <<<"$plugins" | grep -o -i 'docker' | grep -c . || true)"
    [[ "$mentions" -gt 1 ]] || return 1
    echo "+++ Error: The docker-run plugin needs jq on the agent to tell which of a step's docker-run entries runs the step's command."
    exit 1
  fi
  if ! count="$(jq -r "$_PLUGIN_COUNT_COMMAND_ENTRIES" <<<"$plugins")"; then
    echo "+++ Error: The docker-run plugin could not read BUILDKITE_PLUGINS to tell which of a step's docker-run entries runs the step's command."
    exit 1
  fi
  [[ "$count" -gt 0 ]]
}

# Runs the step's own command on the agent, as the agent's default command
# phase would have, because this plugin's command hook has replaced it. Follows
# defaultCommandPhase in buildkite/agent's internal/job/executor.go: the command
# is handed whole to BUILDKITE_SHELL (`/bin/bash -e -c` by default), unless it
# names a script in the checkout, which is run as `./<script>`. Returns the
# command's exit status. A repository or agent `command` hook, which the agent
# would have preferred to its default phase, is not run.
plugin_step_command() {
  # The default phase trims the command before deciding there is none. It then
  # fails the job, but a step with no command of its own is how this plugin's
  # pre-command and post-command entries sit alongside another plugin's command
  # hook, so there is nothing to do.
  local has_step_command=true
  [[ -n "${BUILDKITE_COMMAND:-}" && -n "${BUILDKITE_COMMAND//[[:space:]]/}" ]] || has_step_command=false
  local strict="${BUILDKITE_STRICT_SINGLE_HOOKS:-false}"

  [[ "$has_step_command" == "true" || "$strict" == "true" ]] || return 0

  if plugin_has_command_entry; then
    # Strict single hooks runs only the first plugin's command hook. This one
    # is running, so the `hook: command` entry never will, even when the step
    # has no command and that entry would have run the plugin's own.
    if [[ "$strict" == "true" ]]; then
      echo "+++ Error: The agent runs only the first plugin's command hook (strict-single-hooks), so the docker-run entry with hook: command would never run. List it before any docker-run entry with hook: pre-command or hook: post-command."
      exit 1
    fi
    echo "The docker-run entry with hook: command runs the step's command."
    return 0
  fi

  [[ "$has_step_command" == "true" ]] || return 0

  local marker
  marker="$(plugin_step_command_marker)"
  if [[ -e "$marker" ]]; then
    echo "An earlier docker-run entry ran the step's command."
    return 0
  fi
  touch "$marker"

  # The agent splits this with shellwords, which also honours quotes. A shell
  # whose path needs quoting is not supported here.
  local -a interpreter
  read -r -a interpreter <<<"${BUILDKITE_SHELL:-/bin/bash -e -c}"
  if [[ ${#interpreter[@]} -eq 0 ]]; then
    echo "+++ Error: no shell set for job"
    return 1
  fi

  local command_eval="${BUILDKITE_COMMAND_EVAL:-true}"
  local script="${BUILDKITE_COMMAND//$'\n'/}"
  local header="Running commands"
  local command_to_run="$BUILDKITE_COMMAND"

  # The agent cleans `..` out of the path lexically first. Here the filesystem
  # resolves it, so a `..` step through a missing directory differs.
  if [[ -e "${PWD}/${script}" ]]; then
    local relative="$script"
    while [[ "$relative" == /* || "$relative" == ./* ]]; do
      relative="${relative#/}"
      relative="${relative#./}"
    done
    # Without command eval the agent runs only scripts inside the checkout.
    if [[ "$command_eval" == "false" && "/${relative}/" == */../* ]]; then
      echo "No such file: \"${script}\""
      echo "+++ Error: this agent is only allowed to run scripts within your repository; to allow this, re-run the agent without the \`--no-command-eval\` option or specify a script within your repository to run instead (such as scripts/test.sh)"
      return 1
    fi
    [[ "$command_eval" == "false" ]] || chmod +x "${PWD}/${script}"
    header="Running script"
    command_to_run="./${relative}"
  elif [[ "$command_eval" == "false" ]]; then
    echo "No such file: \"${script}\""
    echo "+++ Error: this agent is not allowed to evaluate console commands; to allow this, re-run the agent without the \`--no-command-eval\` option or specify a script within your repository to run instead (such as scripts/test.sh)"
    return 1
  fi

  echo "~~~ ${header}"
  printf '$ %s\n' "$command_to_run"

  local status=0
  (
    # The default phase runs without any plugin's configuration in its
    # environment.
    while read -r name; do
      case "$name" in
        BUILDKITE_PLUGIN_DOCKER_RUN_* | BUILDKITE_PLUGIN_NAME | BUILDKITE_PLUGIN_CONFIGURATION) unset "$name" ;;
      esac
    done < <(compgen -e)
    exec "${interpreter[@]}" "$command_to_run"
  ) || status=$?
  return "$status"
}
