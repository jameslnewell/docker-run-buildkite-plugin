source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/shared.bash"

# Runs the step's own command on the agent, as the agent's default command
# phase would have, because this plugin's command hook has replaced it. Follows
# defaultCommandPhase in buildkite/agent's internal/job/executor.go: the command
# is handed whole to BUILDKITE_SHELL (`/bin/bash -e -c` by default), unless it
# names a script in the checkout, which is run as `./<script>`. Returns the
# command's exit status. A repository or agent `command` hook, which the agent
# would have preferred to its default phase, is not run.
#
# Only one of a step's docker-run entries runs the step's command. The agent
# passes what a hook exports on to the hooks after it, and runs every entry's
# pre-command hook before any command hook. So a `hook: command` entry
# announces itself from its pre-command hook (see hooks/pre-command), and the
# entry that runs the command here tells the entries after it that it has.
# Both hold the job ID, so a value inherited from outside the job is ignored.
plugin_step_command() {
  # The default phase trims the command before deciding there is none. It then
  # fails the job, but a step with no command of its own is how this plugin's
  # pre-command and post-command entries sit alongside another plugin's command
  # hook, so there is nothing to do.
  local has_step_command=true
  [[ -n "${BUILDKITE_COMMAND:-}" && -n "${BUILDKITE_COMMAND//[[:space:]]/}" ]] || has_step_command=false

  # An empty job ID would match an unset marker below.
  if [[ -z "${BUILDKITE_JOB_ID:-}" ]]; then
    echo "+++ Error: The docker-run plugin needs BUILDKITE_JOB_ID, which the agent sets for every job."
    exit 1
  fi

  if [[ "${DOCKER_RUN_PLUGIN_COMMAND_ENTRY:-}" == "$BUILDKITE_JOB_ID" ]]; then
    # Strict single hooks runs only the first plugin's command hook. This one
    # is running, so the `hook: command` entry never will, even when the step
    # has no command and that entry would have run the plugin's own.
    if [[ "${BUILDKITE_STRICT_SINGLE_HOOKS:-false}" == "true" ]]; then
      echo "+++ Error: The agent runs only the first plugin's command hook (strict-single-hooks), so the docker-run entry with hook: command would never run. List it before any docker-run entry with hook: pre-command or hook: post-command."
      exit 1
    fi
    if [[ "$has_step_command" == "true" ]]; then
      echo "The docker-run entry with hook: command runs the step's command."
    fi
    return 0
  fi

  [[ "$has_step_command" == "true" ]] || return 0

  if [[ "${DOCKER_RUN_PLUGIN_RAN_STEP_COMMAND:-}" == "$BUILDKITE_JOB_ID" ]]; then
    echo "An earlier docker-run entry ran the step's command."
    return 0
  fi

  # The agent splits this with shellwords, which also honours quotes. A shell
  # whose path needs quoting is not supported here. An empty shell fails, as
  # in the agent.
  local -a interpreter
  read -r -a interpreter <<<"${BUILDKITE_SHELL-/bin/bash -e -c}"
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
    # environment. The markers are this plugin's too, and one inherited from
    # outside the job and ignored would otherwise reach the command.
    while read -r name; do
      case "$name" in
        BUILDKITE_PLUGIN_DOCKER_RUN_* | BUILDKITE_PLUGIN_NAME | BUILDKITE_PLUGIN_CONFIGURATION | DOCKER_RUN_PLUGIN_*) unset "$name" ;;
      esac
    done < <(compgen -e)
    exec "${interpreter[@]}" "$command_to_run"
  ) || status=$?
  # Reaches later entries only if this hook passes: the agent stops running
  # command hooks at the first that fails.
  export DOCKER_RUN_PLUGIN_RAN_STEP_COMMAND="$BUILDKITE_JOB_ID"
  return "$status"
}
