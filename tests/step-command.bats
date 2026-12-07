#!/usr/bin/env bats

# Under hook: pre-command or post-command, hooks/command stands in for the
# agent's default command phase and runs the step's own command on the agent.

setup() {
  load "${BATS_LIB_PATH}/bats-support/load.bash"
  load "${BATS_LIB_PATH}/bats-assert/load.bash"
  load "${BATS_LIB_PATH}/bats-mock/stub.bash"
  load helpers

  # Absolute, because the tests below run from a scratch checkout.
  PLUGIN_DIR="$(cd "${PLUGIN_DIR:-.}" && pwd)"
  export PLUGIN_DIR
  export BUILDKITE_JOB_ID="test-job-id"
  export BUILDKITE_PLUGIN_DOCKER_RUN_IMAGE="ubuntu:24.04"
  export BUILDKITE_PLUGIN_DOCKER_RUN_MOUNT_CHECKOUT="false"
  # The agent's settings for running the step's command, and what earlier
  # docker-run entries export, in case the suite runs inside a job.
  unset BUILDKITE_COMMAND BUILDKITE_SHELL BUILDKITE_COMMAND_EVAL BUILDKITE_STRICT_SINGLE_HOOKS
  unset DOCKER_RUN_PLUGIN_COMMAND_ENTRY DOCKER_RUN_PLUGIN_RAN_STEP_COMMAND

  RAN="${BATS_TEST_TMPDIR}/ran"
  cd "$BATS_TEST_TMPDIR"
}

teardown() {
  unstub docker 2>/dev/null || true
}

# --- the run_hook test helper ---

@test "run_hook doesn't carry over a line of a multi-line value that looks like an export" {
  # A multi-line value that holds a line looking like one of the variables.
  export BUILDKITE_COMMAND=$'echo hi\nDOCKER_RUN_PLUGIN_RAN_STEP_COMMAND=test-job-id'

  BUILDKITE_PLUGIN_DOCKER_RUN_HOOK="post-command" run_hook "$PLUGIN_DIR/hooks/pre-command"

  assert_success
  [[ -z "${DOCKER_RUN_PLUGIN_RAN_STEP_COMMAND:-}" ]]
}

# --- runs the step's command on the agent ---

@test "pre-command runs the step's command on the agent" {
  export BUILDKITE_PLUGIN_DOCKER_RUN_HOOK="pre-command"
  export BUILDKITE_COMMAND="echo ran on the agent"

  run "$PLUGIN_DIR/hooks/command"

  assert_success
  assert_output --partial "\$ echo ran on the agent"
  assert_line "ran on the agent"
}

@test "pre-command exits with the step command's status" {
  export BUILDKITE_PLUGIN_DOCKER_RUN_HOOK="pre-command"
  export BUILDKITE_COMMAND="exit 3"

  run "$PLUGIN_DIR/hooks/command"

  assert_failure 3
}

@test "post-command runs the step's command on the agent" {
  export BUILDKITE_PLUGIN_DOCKER_RUN_HOOK="post-command"
  export BUILDKITE_COMMAND="echo ran on the agent"

  run "$PLUGIN_DIR/hooks/command"

  assert_success
  assert_line "ran on the agent"
}

@test "post-command exits with the step command's status" {
  export BUILDKITE_PLUGIN_DOCKER_RUN_HOOK="post-command"
  export BUILDKITE_COMMAND="exit 4"

  run "$PLUGIN_DIR/hooks/command"

  assert_failure 4
}

@test "a multi-line step command stops at its first failing line, as under bash -e -c" {
  export BUILDKITE_PLUGIN_DOCKER_RUN_HOOK="pre-command"
  export BUILDKITE_COMMAND=$'echo first\nfalse\necho never'

  run "$PLUGIN_DIR/hooks/command"

  assert_failure 1
  assert_line "first"
  refute_line "never"
}

@test "the step's command runs in the agent's BUILDKITE_SHELL" {
  export BUILDKITE_PLUGIN_DOCKER_RUN_HOOK="pre-command"
  # No -e, so a failing line does not stop the script.
  export BUILDKITE_SHELL="/bin/bash -c"
  export BUILDKITE_COMMAND=$'false\necho kept going'

  run "$PLUGIN_DIR/hooks/command"

  assert_success
  assert_line "kept going"
}

@test "the step's command does not see the plugin's configuration" {
  export BUILDKITE_PLUGIN_DOCKER_RUN_HOOK="pre-command"
  export BUILDKITE_PLUGIN_NAME="DOCKER_RUN"
  export BUILDKITE_COMMAND='echo "hook=${BUILDKITE_PLUGIN_DOCKER_RUN_HOOK:-unset} name=${BUILDKITE_PLUGIN_NAME:-unset}"'

  run "$PLUGIN_DIR/hooks/command"

  assert_success
  assert_output --partial "hook=unset name=unset"
}

@test "an empty BUILDKITE_SHELL fails, as in the agent" {
  export BUILDKITE_PLUGIN_DOCKER_RUN_HOOK="pre-command"
  export BUILDKITE_SHELL=""
  export BUILDKITE_COMMAND="touch ${RAN}"

  run "$PLUGIN_DIR/hooks/command"

  assert_failure
  assert_output --partial "no shell set for job"
  [[ ! -e "$RAN" ]]
}

@test "a step command naming a script in the checkout runs it as ./<script>, made executable" {
  export BUILDKITE_PLUGIN_DOCKER_RUN_HOOK="pre-command"
  mkdir scripts
  printf '#!/bin/sh\necho script ran\n' > scripts/test.sh
  export BUILDKITE_COMMAND="scripts/test.sh"

  run "$PLUGIN_DIR/hooks/command"

  assert_success
  assert_output --partial "\$ ./scripts/test.sh"
  assert_output --partial "script ran"
}

@test "without command eval an inline step command is refused" {
  export BUILDKITE_PLUGIN_DOCKER_RUN_HOOK="pre-command"
  export BUILDKITE_COMMAND_EVAL="false"
  export BUILDKITE_COMMAND="touch ${RAN}"

  run "$PLUGIN_DIR/hooks/command"

  assert_failure
  assert_output --partial "not allowed to evaluate console commands"
  [[ ! -e "$RAN" ]]
}

@test "without command eval a script in the checkout still runs" {
  export BUILDKITE_PLUGIN_DOCKER_RUN_HOOK="pre-command"
  export BUILDKITE_COMMAND_EVAL="false"
  printf '#!/bin/sh\necho script ran\n' > test.sh
  chmod +x test.sh
  export BUILDKITE_COMMAND="test.sh"

  run "$PLUGIN_DIR/hooks/command"

  assert_success
  assert_output --partial "script ran"
}

# --- nothing to run ---

@test "an empty step command is a no-op" {
  export BUILDKITE_PLUGIN_DOCKER_RUN_HOOK="pre-command"
  export BUILDKITE_COMMAND=$' \n '

  run "$PLUGIN_DIR/hooks/command"

  assert_success
  assert_output ""
}

@test "command mode runs the step's command in the container, not on the agent" {
  unset BUILDKITE_PLUGIN_DOCKER_RUN_HOOK
  export BUILDKITE_COMMAND="touch ${RAN}"

  stub docker \
    "pull ubuntu:24.04 : true" \
    "create --name docker-run-buildkite-plugin-${BUILDKITE_JOB_ID} --tty ubuntu:24.04 /bin/sh -e -c \"touch ${RAN}\" : true" \
    "start --attach docker-run-buildkite-plugin-${BUILDKITE_JOB_ID} : true"

  run "$PLUGIN_DIR/hooks/command"

  assert_success
  [[ ! -e "$RAN" ]]
}

@test "an unknown hook value fails rather than skip the entry" {
  export BUILDKITE_PLUGIN_DOCKER_RUN_HOOK="precommand"
  export BUILDKITE_COMMAND="touch ${RAN}"

  run "$PLUGIN_DIR/hooks/command"

  assert_failure
  assert_output --partial "must be command, pre-command or post-command"
  [[ ! -e "$RAN" ]]
}

# --- more than one docker-run entry ---
#
# The agent runs every entry's pre-command hook, then every entry's command
# hook, each with that entry's config, passing on what each hook exports.

@test "a command entry's pre-command hook tells later hooks it runs the step's command" {
  for hook in "" "command"; do
    unset DOCKER_RUN_PLUGIN_COMMAND_ENTRY
    BUILDKITE_PLUGIN_DOCKER_RUN_HOOK="$hook" run_hook "$PLUGIN_DIR/hooks/pre-command"
    assert_success
    assert_output ""
    [[ "${DOCKER_RUN_PLUGIN_COMMAND_ENTRY:-}" == "$BUILDKITE_JOB_ID" ]]
  done
}

@test "pre-command and post-command entries' pre-command hooks don't claim the step's command" {
  BUILDKITE_PLUGIN_DOCKER_RUN_HOOK="post-command" run_hook "$PLUGIN_DIR/hooks/pre-command"
  assert_success

  stub docker \
    "pull ubuntu:24.04 : true" \
    ":: true" \
    "start --attach docker-run-buildkite-plugin-${BUILDKITE_JOB_ID}-pre-command : true"
  BUILDKITE_PLUGIN_DOCKER_RUN_HOOK="pre-command" run_hook "$PLUGIN_DIR/hooks/pre-command"
  assert_success

  [[ -z "${DOCKER_RUN_PLUGIN_COMMAND_ENTRY:-}" ]]
}

@test "pre-command and post-command entries run the step's command once" {
  export BUILDKITE_COMMAND="echo ran >> ${RAN}"

  BUILDKITE_PLUGIN_DOCKER_RUN_HOOK="pre-command" run_hook "$PLUGIN_DIR/hooks/command"
  assert_success
  [[ "${DOCKER_RUN_PLUGIN_RAN_STEP_COMMAND:-}" == "$BUILDKITE_JOB_ID" ]]

  BUILDKITE_PLUGIN_DOCKER_RUN_HOOK="post-command" run_hook "$PLUGIN_DIR/hooks/command"
  assert_success
  assert_output "An earlier docker-run entry ran the step's command."

  [[ "$(wc -l < "$RAN")" -eq 1 ]]
}

@test "a pre-command entry listed before a command entry leaves the step's command to the container" {
  export BUILDKITE_COMMAND="touch ${RAN}"

  # The pre-command phase, in order.
  stub docker \
    "pull ubuntu:24.04 : true" \
    ":: true" \
    "start --attach docker-run-buildkite-plugin-${BUILDKITE_JOB_ID}-pre-command : true"
  BUILDKITE_PLUGIN_DOCKER_RUN_HOOK="pre-command" run_hook "$PLUGIN_DIR/hooks/pre-command"
  assert_success
  unstub docker
  BUILDKITE_PLUGIN_DOCKER_RUN_HOOK="command" run_hook "$PLUGIN_DIR/hooks/pre-command"
  assert_success

  # The command phase, in order.
  BUILDKITE_PLUGIN_DOCKER_RUN_HOOK="pre-command" run_hook "$PLUGIN_DIR/hooks/command"
  assert_success
  assert_output "The docker-run entry with hook: command runs the step's command."
  [[ ! -e "$RAN" ]]

  stub docker \
    "pull ubuntu:24.04 : true" \
    "create --name docker-run-buildkite-plugin-${BUILDKITE_JOB_ID} --tty ubuntu:24.04 /bin/sh -e -c \"touch ${RAN}\" : true" \
    "start --attach docker-run-buildkite-plugin-${BUILDKITE_JOB_ID} : true"
  BUILDKITE_PLUGIN_DOCKER_RUN_HOOK="command" run_hook "$PLUGIN_DIR/hooks/command"
  assert_success
  [[ ! -e "$RAN" ]]
}

@test "a post-command entry listed after a command entry leaves the step's command to the container" {
  export BUILDKITE_COMMAND="touch ${RAN}"

  BUILDKITE_PLUGIN_DOCKER_RUN_HOOK="command" run_hook "$PLUGIN_DIR/hooks/pre-command"
  assert_success
  BUILDKITE_PLUGIN_DOCKER_RUN_HOOK="post-command" run_hook "$PLUGIN_DIR/hooks/pre-command"
  assert_success

  stub docker \
    "pull ubuntu:24.04 : true" \
    "create --name docker-run-buildkite-plugin-${BUILDKITE_JOB_ID} --tty ubuntu:24.04 /bin/sh -e -c \"touch ${RAN}\" : true" \
    "start --attach docker-run-buildkite-plugin-${BUILDKITE_JOB_ID} : true"
  BUILDKITE_PLUGIN_DOCKER_RUN_HOOK="command" run_hook "$PLUGIN_DIR/hooks/command"
  assert_success

  BUILDKITE_PLUGIN_DOCKER_RUN_HOOK="post-command" run_hook "$PLUGIN_DIR/hooks/command"
  assert_success
  assert_output "The docker-run entry with hook: command runs the step's command."
  [[ ! -e "$RAN" ]]
}

@test "values inherited from another job don't stop the step's command running, and don't reach it" {
  export DOCKER_RUN_PLUGIN_COMMAND_ENTRY="another-job-id"
  export DOCKER_RUN_PLUGIN_RAN_STEP_COMMAND="another-job-id"
  export BUILDKITE_COMMAND='echo "entry=${DOCKER_RUN_PLUGIN_COMMAND_ENTRY:-unset} ran=${DOCKER_RUN_PLUGIN_RAN_STEP_COMMAND:-unset}"'

  BUILDKITE_PLUGIN_DOCKER_RUN_HOOK="pre-command" run_hook "$PLUGIN_DIR/hooks/command"

  assert_success
  assert_line "entry=unset ran=unset"
}

@test "an empty job ID fails rather than match an unset marker" {
  export BUILDKITE_JOB_ID=""
  export BUILDKITE_COMMAND="touch ${RAN}"

  for hook in pre-command command post-command; do
    BUILDKITE_PLUGIN_DOCKER_RUN_HOOK="pre-command" run "$PLUGIN_DIR/hooks/${hook}"
    assert_failure
    assert_output --partial "needs BUILDKITE_JOB_ID"
    BUILDKITE_PLUGIN_DOCKER_RUN_HOOK="command" run "$PLUGIN_DIR/hooks/${hook}"
    assert_failure
    assert_output --partial "needs BUILDKITE_JOB_ID"
  done
  [[ ! -e "$RAN" ]]
}

@test "alongside a command entry, a step with no command runs nothing on the agent" {
  export DOCKER_RUN_PLUGIN_COMMAND_ENTRY="$BUILDKITE_JOB_ID"

  BUILDKITE_PLUGIN_DOCKER_RUN_HOOK="pre-command" run_hook "$PLUGIN_DIR/hooks/command"

  assert_success
  assert_output ""
}

@test "strict single hooks fails a pre-command entry listed before a command entry" {
  export BUILDKITE_STRICT_SINGLE_HOOKS="true"
  export DOCKER_RUN_PLUGIN_COMMAND_ENTRY="$BUILDKITE_JOB_ID"

  # Even when the step has no command: the command entry runs the plugin's own.
  for command in "make" ""; do
    BUILDKITE_COMMAND="$command" BUILDKITE_PLUGIN_DOCKER_RUN_HOOK="pre-command" run_hook "$PLUGIN_DIR/hooks/command"
    assert_failure
    assert_output --partial "strict-single-hooks"
  done
}

@test "strict single hooks runs the step's command from a lone pre-command entry" {
  export BUILDKITE_STRICT_SINGLE_HOOKS="true"
  export BUILDKITE_COMMAND="touch ${RAN}"

  BUILDKITE_PLUGIN_DOCKER_RUN_HOOK="pre-command" run_hook "$PLUGIN_DIR/hooks/command"

  assert_success
  [[ -e "$RAN" ]]
}

@test "hooks/command has valid bash syntax" {
  bash -n "$PLUGIN_DIR/hooks/command"
  bash -n "$PLUGIN_DIR/lib/step-command.bash"
}
