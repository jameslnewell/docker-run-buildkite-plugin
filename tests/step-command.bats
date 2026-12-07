#!/usr/bin/env bats

# Under hook: pre-command or post-command, hooks/command stands in for the
# agent's default command phase and runs the step's own command on the agent.

setup() {
  load "${BATS_LIB_PATH}/bats-support/load.bash"
  load "${BATS_LIB_PATH}/bats-assert/load.bash"
  load "${BATS_LIB_PATH}/bats-mock/stub.bash"

  # Absolute, because the tests below run from a scratch checkout.
  PLUGIN_DIR="$(cd "${PLUGIN_DIR:-.}" && pwd)"
  export PLUGIN_DIR
  # The marker that stops a second entry running the command is keyed on the
  # job, so each test gets a job of its own.
  export BUILDKITE_JOB_ID="test-job-id-${BATS_TEST_NUMBER}-$$"
  export BUILDKITE_PLUGIN_DOCKER_RUN_IMAGE="ubuntu:24.04"
  export BUILDKITE_PLUGIN_DOCKER_RUN_MOUNT_CHECKOUT="false"
  unset BUILDKITE_COMMAND BUILDKITE_PLUGINS BUILDKITE_SHELL BUILDKITE_COMMAND_EVAL BUILDKITE_STRICT_SINGLE_HOOKS

  RAN="${BATS_TEST_TMPDIR}/ran"
  cd "$BATS_TEST_TMPDIR"
}

teardown() {
  unstub docker 2>/dev/null || true
  rm -f "/tmp/docker-run-buildkite-plugin-${BUILDKITE_JOB_ID}.step-command"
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

# --- more than one docker-run entry ---

@test "pre-command and post-command entries run the step's command once" {
  export BUILDKITE_PLUGINS='[{"github.com/jameslnewell/docker-run-buildkite-plugin#v0.20.0":{"image":"ubuntu:24.04","hook":"pre-command"}},{"github.com/jameslnewell/docker-run-buildkite-plugin#v0.20.0":{"image":"ubuntu:24.04","hook":"post-command"}}]'
  export BUILDKITE_COMMAND="echo ran >> ${RAN}"

  BUILDKITE_PLUGIN_DOCKER_RUN_HOOK="pre-command" run "$PLUGIN_DIR/hooks/command"
  assert_success

  BUILDKITE_PLUGIN_DOCKER_RUN_HOOK="post-command" run "$PLUGIN_DIR/hooks/command"
  assert_success
  assert_output --partial "An earlier docker-run entry ran the step's command."

  [[ "$(wc -l < "$RAN")" -eq 1 ]]
}

@test "pre-command alongside a command entry leaves the step's command to the container" {
  export BUILDKITE_PLUGINS='[{"github.com/jameslnewell/docker-run-buildkite-plugin#v0.20.0":{"image":"ubuntu:24.04","hook":"pre-command"}},{"github.com/jameslnewell/docker-run-buildkite-plugin#v0.20.0":{"image":"ubuntu:24.04"}}]'
  export BUILDKITE_COMMAND="touch ${RAN}"

  BUILDKITE_PLUGIN_DOCKER_RUN_HOOK="pre-command" run "$PLUGIN_DIR/hooks/command"
  assert_success
  assert_output "The docker-run entry with hook: command runs the step's command."
  [[ ! -e "$RAN" ]]

  stub docker \
    "pull ubuntu:24.04 : true" \
    "create --name docker-run-buildkite-plugin-${BUILDKITE_JOB_ID} --tty ubuntu:24.04 /bin/sh -e -c \"touch ${RAN}\" : true" \
    "start --attach docker-run-buildkite-plugin-${BUILDKITE_JOB_ID} : true"

  BUILDKITE_PLUGIN_DOCKER_RUN_HOOK="command" run "$PLUGIN_DIR/hooks/command"
  assert_success
  [[ ! -e "$RAN" ]]
}

@test "post-command alongside a command entry leaves the step's command to the container" {
  export BUILDKITE_PLUGINS='[{"github.com/jameslnewell/docker-run-buildkite-plugin#v0.20.0":{"image":"ubuntu:24.04","hook":"command"}},{"github.com/jameslnewell/docker-run-buildkite-plugin#v0.20.0":{"image":"ubuntu:24.04","hook":"post-command"}}]'
  export BUILDKITE_COMMAND="touch ${RAN}"

  stub docker \
    "pull ubuntu:24.04 : true" \
    "create --name docker-run-buildkite-plugin-${BUILDKITE_JOB_ID} --tty ubuntu:24.04 /bin/sh -e -c \"touch ${RAN}\" : true" \
    "start --attach docker-run-buildkite-plugin-${BUILDKITE_JOB_ID} : true"

  BUILDKITE_PLUGIN_DOCKER_RUN_HOOK="command" run "$PLUGIN_DIR/hooks/command"
  assert_success

  BUILDKITE_PLUGIN_DOCKER_RUN_HOOK="post-command" run "$PLUGIN_DIR/hooks/command"
  assert_success
  assert_output "The docker-run entry with hook: command runs the step's command."
  [[ ! -e "$RAN" ]]
}

@test "a command entry is recognised whatever form the plugin is given in" {
  export BUILDKITE_PLUGIN_DOCKER_RUN_HOOK="pre-command"
  export BUILDKITE_COMMAND="touch ${RAN}"
  local pre='{"image":"ubuntu:24.04","hook":"pre-command"}'
  local forms=(
    "[{\"jameslnewell/docker-run#v0.20.0\":${pre}},{\"jameslnewell/docker-run#v0.20.0\":{\"image\":\"ubuntu:24.04\"}}]"
    "[{\"github.com/jameslnewell/docker-run-buildkite-plugin#v0.20.0\":${pre}},\"https://github.com/jameslnewell/docker-run-buildkite-plugin.git#main\"]"
    "[{\"./.buildkite/plugins/docker_run\":${pre}},{\"./.buildkite/plugins/Docker.Run/\":{}}]"
    "[{\"ssh://git@github.com/jameslnewell/docker-run-buildkite-plugin.git#abc123\":${pre}},{\"./.buildkite/plugins/docker-run\":null}]"
    "[{\"jameslnewell/docker-run#v0.20.0\":${pre}},{\"./plugins/docker  run\":{}}]"
    # An empty hook routes to command, as an unset one does.
    "[{\"jameslnewell/docker-run#v0.20.0\":${pre}},{\"jameslnewell/docker-run#v0.20.0\":{\"hook\":\"\"}}]"
  )

  for form in "${forms[@]}"; do
    BUILDKITE_PLUGINS="$form" run "$PLUGIN_DIR/hooks/command"
    assert_success
    assert_output "The docker-run entry with hook: command runs the step's command."
  done
  [[ ! -e "$RAN" ]]
}

@test "a hook key in any case is read, as the agent reads it" {
  export BUILDKITE_PLUGIN_DOCKER_RUN_HOOK="pre-command"
  export BUILDKITE_PLUGINS='[{"jameslnewell/docker-run#v0.20.0":{"image":"a","Hook":"pre-command"}},{"jameslnewell/docker-run#v0.20.0":{"image":"b","HOOK":"post-command"}}]'
  export BUILDKITE_COMMAND="touch ${RAN}"

  run "$PLUGIN_DIR/hooks/command"

  assert_success
  [[ -e "$RAN" ]]
}

@test "an unknown hook value fails rather than skip the entry" {
  export BUILDKITE_PLUGIN_DOCKER_RUN_HOOK="precommand"
  export BUILDKITE_COMMAND="touch ${RAN}"

  run "$PLUGIN_DIR/hooks/command"

  assert_failure
  assert_output --partial "must be command, pre-command or post-command"
  [[ ! -e "$RAN" ]]
}

@test "another plugin's entry is not mistaken for a docker-run command entry" {
  export BUILDKITE_PLUGIN_DOCKER_RUN_HOOK="pre-command"
  # Mentions docker-run more than once, so the entries have to be read.
  export BUILDKITE_PLUGINS='[{"github.com/jameslnewell/docker-run-buildkite-plugin#v0.20.0":{"image":"ubuntu:24.04","hook":"pre-command"}},{"github.com/jameslnewell/docker-compose-run-buildkite-plugin#v0.14.1":{"service":"docker-run-tests"}}]'
  export BUILDKITE_COMMAND="touch ${RAN}"

  run "$PLUGIN_DIR/hooks/command"

  assert_success
  [[ -e "$RAN" ]]
}

@test "strict single hooks fails a pre-command entry listed before a command entry" {
  export BUILDKITE_PLUGIN_DOCKER_RUN_HOOK="pre-command"
  export BUILDKITE_STRICT_SINGLE_HOOKS="true"
  export BUILDKITE_PLUGINS='[{"github.com/jameslnewell/docker-run-buildkite-plugin#v0.20.0":{"image":"ubuntu:24.04","hook":"pre-command"}},{"github.com/jameslnewell/docker-run-buildkite-plugin#v0.20.0":{"image":"ubuntu:24.04","command":["make"]}}]'

  run "$PLUGIN_DIR/hooks/command"

  assert_failure
  assert_output --partial "strict-single-hooks"
}

# --- agents without jq ---

# A PATH holding only what the hook needs, so jq is not on it.
path_without_jq() {
  local bin="${BATS_TEST_TMPDIR}/bin-without-jq"
  mkdir -p "$bin"
  for tool in bash dirname grep touch chmod tr; do
    ln -sf "$(command -v "$tool")" "${bin}/${tool}"
  done
  printf '%s\n' "$bin"
}

@test "without jq, a single entry runs the step's command" {
  export BUILDKITE_PLUGIN_DOCKER_RUN_HOOK="pre-command"
  export BUILDKITE_PLUGINS='[{"jameslnewell/docker-run#v0.20.0":{"image":"ubuntu:24.04","hook":"pre-command"}}]'
  export BUILDKITE_COMMAND="touch ${RAN}"

  PATH="$(path_without_jq)" run "$PLUGIN_DIR/hooks/command"

  assert_success
  [[ -e "$RAN" ]]
}

@test "without jq, a step that lists the plugin more than once fails rather than guess" {
  export BUILDKITE_PLUGIN_DOCKER_RUN_HOOK="pre-command"
  export BUILDKITE_COMMAND="touch ${RAN}"
  local path
  path="$(path_without_jq)"
  local entries=(
    '[{"jameslnewell/docker-run#v0.20.0":{"image":"ubuntu:24.04","hook":"pre-command"}},{"jameslnewell/docker-run#v0.20.0":{"image":"ubuntu:24.04"}}]'
    '[{"jameslnewell/docker-run#v0.20.0":{"image":"ubuntu:24.04","hook":"pre-command"}},{"jameslnewell/docker-run#v0.20.0":{"image":"ubuntu:24.04","hook":"post-command"}}]'
    $'[{"jameslnewell/docker-run#v0.20.0":{"hook":"pre-command"}},\n"./.buildkite/plugins/Docker_Run"]'
  )

  for entry in "${entries[@]}"; do
    BUILDKITE_PLUGINS="$entry" PATH="$path" run "$PLUGIN_DIR/hooks/command"
    assert_failure
    assert_output --partial "needs jq"
  done
  [[ ! -e "$RAN" ]]
}

@test "without jq, strict single hooks fails a step with no command that lists the plugin twice" {
  export BUILDKITE_PLUGIN_DOCKER_RUN_HOOK="pre-command"
  export BUILDKITE_STRICT_SINGLE_HOOKS="true"
  export BUILDKITE_PLUGINS='[{"jameslnewell/docker-run#v0.20.0":{"image":"a","hook":"pre-command"}},{"jameslnewell/docker-run#v0.20.0":{"image":"b","command":["make"]}}]'

  PATH="$(path_without_jq)" run "$PLUGIN_DIR/hooks/command"

  assert_failure
  assert_output --partial "needs jq"
}

@test "without jq, a single entry with no step command passes under strict single hooks" {
  export BUILDKITE_PLUGIN_DOCKER_RUN_HOOK="pre-command"
  export BUILDKITE_STRICT_SINGLE_HOOKS="true"
  export BUILDKITE_PLUGINS='[{"jameslnewell/docker-run#v0.20.0":{"image":"a","hook":"pre-command"}}]'

  PATH="$(path_without_jq)" run "$PLUGIN_DIR/hooks/command"

  assert_success
  assert_output ""
}

@test "hooks/command has valid bash syntax" {
  bash -n "$PLUGIN_DIR/hooks/command"
  bash -n "$PLUGIN_DIR/lib/step-command.bash"
}
