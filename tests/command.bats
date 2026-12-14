#!/usr/bin/env bats

source "${BATS_TEST_DIRNAME}/../lib/shared.bash"

setup() {
  load "${BATS_LIB_PATH}/bats-support/load.bash"
  load "${BATS_LIB_PATH}/bats-assert/load.bash"
  load "${BATS_LIB_PATH}/bats-mock/stub.bash"

  export PLUGIN_DIR="${PLUGIN_DIR:-.}"
  export BUILDKITE_JOB_ID="test-job-id"
  export BUILDKITE_PLUGIN_DOCKER_RUN_IMAGE="ubuntu:24.04"
  # Disable mount-checkout by default so tests that don't cover that feature
  # can use simple exact-match stubs without the --workdir/-v args.
  export BUILDKITE_PLUGIN_DOCKER_RUN_MOUNT_CHECKOUT="false"
}

teardown() {
  unstub docker 2>/dev/null || true
  unstub mktemp 2>/dev/null || true
  unstub cp 2>/dev/null || true
  unstub chmod 2>/dev/null || true
}

@test "plugin_read_list_into_result with scalar value" {
  export MY_VAR="single-value"
  plugin_read_list_into_result "MY_VAR"
  [[ "${#result[@]}" -eq 1 ]]
  [[ "${result[0]}" == "single-value" ]]
}

@test "plugin_read_list_into_result with indexed array" {
  export MY_VAR_0="first"
  export MY_VAR_1="second"
  export MY_VAR_2="third"
  plugin_read_list_into_result "MY_VAR"
  [[ "${#result[@]}" -eq 3 ]]
  [[ "${result[0]}" == "first" ]]
  [[ "${result[1]}" == "second" ]]
  [[ "${result[2]}" == "third" ]]
}

@test "plugin_read_list_into_result with indexed array reads all items under set -e" {
  # Regression: (( i++ )) returns exit code 1 when i=0, which set -e would turn
  # into an early return, silently dropping all items after index 0.
  export MY_VAR_0="first"
  export MY_VAR_1="second"
  export MY_VAR_2="third"
  run bash -c "set -e; source $PLUGIN_DIR/lib/shared.bash; plugin_read_list_into_result 'MY_VAR'; printf '%s\n' \"\${#result[@]}\""
  assert_success
  assert_output "3"
}

@test "plugin_read_list_into_result keeps a multi-line item as one entry" {
  # Regression: the list used to be printed newline-delimited and re-read with
  # mapfile -t, which split a multi-line item into one entry per line.
  export MY_VAR_0="/bin/sh"
  export MY_VAR_1="-ec"
  export MY_VAR_2=$'cd terraform\nterraform init'
  plugin_read_list_into_result "MY_VAR"
  [[ "${#result[@]}" -eq 3 ]]
  [[ "${result[2]}" == $'cd terraform\nterraform init' ]]
}

@test "plugin_read_list_into_result with empty result" {
  unset MY_VAR
  unset MY_VAR_0
  run plugin_read_list_into_result "MY_VAR"
  assert_failure
  plugin_read_list_into_result "MY_VAR" || true
  [[ "${#result[@]}" == "0" ]]
}

@test "Runs with image only" {
  export BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND=""

  stub docker \
    "pull ubuntu:24.04 : true" \
    "create --name docker-run-buildkite-plugin-test-job-id --tty ubuntu:24.04 : true" \
    "start --attach docker-run-buildkite-plugin-test-job-id : true"

  run "$PLUGIN_DIR/hooks/command"

  assert_success
}

@test "xtrace prefix never collides with Buildkite log-group markers" {
  export BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND=""

  stub docker \
    "pull ubuntu:24.04 : true" \
    "create --name docker-run-buildkite-plugin-test-job-id --tty ubuntu:24.04 : true" \
    "start --attach docker-run-buildkite-plugin-test-job-id : true"

  # The agent sources the hook (which sources run.bash), so set -x runs deep
  # enough that the default PS4='+ ' would trace as '+++ docker ...' — a group
  # header. Source the hook here to reproduce that depth and assert no traced
  # docker command begins with a ---/+++/~~~ marker.
  run bash -c 'source "'"${PLUGIN_DIR}"'/hooks/command" 2>&1'

  assert_success
  # Legit group headers (e.g. "+++ :docker: running") are fine; only flag a
  # marker immediately followed by a traced "docker <verb>" command.
  refute_line --regexp '^[-+~]+ docker (pull|create|start)'
  # Empty PS4 means traced commands start at column 0 with no prefix at all —
  # lock that in so we don't regress to an indented prefix.
  assert_line --regexp '^docker (pull|create|start)'
}

@test "Runs step command in shell" {
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_0
  export BUILDKITE_COMMAND="make test"

  stub docker \
    "pull ubuntu:24.04 : true" \
    "create --name docker-run-buildkite-plugin-test-job-id --tty ubuntu:24.04 /bin/sh -e -c \"make test\" : true" \
    "start --attach docker-run-buildkite-plugin-test-job-id : true"

  run "$PLUGIN_DIR/hooks/command"

  assert_success
  unset BUILDKITE_COMMAND
}

@test "Errors when both step and plugin commands are specified" {
  export BUILDKITE_COMMAND="make test"
  export BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND="echo plugin"

  stub docker \
    "pull ubuntu:24.04 : true"

  run "$PLUGIN_DIR/hooks/command"

  assert_failure
  assert_output --partial "Error:"
  unset BUILDKITE_COMMAND
}

@test "Plugin command as string errors" {
  unset BUILDKITE_COMMAND
  export BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND="node server.js"

  stub docker \
    "pull ubuntu:24.04 : true"

  run "$PLUGIN_DIR/hooks/command"

  assert_failure
  assert_output --partial "Error:"
}

@test "Plugin command array items passed as direct docker args" {
  unset BUILDKITE_COMMAND
  export BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_0="node"
  export BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_1="server.js"

  stub docker \
    "pull ubuntu:24.04 : true" \
    "create --name docker-run-buildkite-plugin-test-job-id --tty ubuntu:24.04 node server.js : true" \
    "start --attach docker-run-buildkite-plugin-test-job-id : true"

  run "$PLUGIN_DIR/hooks/command"

  assert_success
}

@test "Multi-line plugin command item stays a single docker arg" {
  # Regression: a `command:` item holding a whole shell script used to be split
  # into one argv entry per line, so `sh -c` ran only the first line (typically
  # a `cd`) and bound the rest to $0, $1, … — silently, and with exit status 0.
  unset BUILDKITE_COMMAND
  export BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_0="/bin/sh"
  export BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_1="-ec"
  export BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_2=$'cd terraform\nterraform init'

  stub docker \
    "pull ubuntu:24.04 : true" \
    "create --name docker-run-buildkite-plugin-test-job-id --tty ubuntu:24.04 /bin/sh -ec \$'cd terraform\nterraform init' : true" \
    "start --attach docker-run-buildkite-plugin-test-job-id : true"

  run "$PLUGIN_DIR/hooks/command"

  assert_success
}

@test "Step command with shell false passed directly" {
  export BUILDKITE_PLUGIN_DOCKER_RUN_SHELL="false"
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_0
  export BUILDKITE_COMMAND="make test"

  stub docker \
    "pull ubuntu:24.04 : true" \
    "create --name docker-run-buildkite-plugin-test-job-id --tty ubuntu:24.04 \"make test\" : true" \
    "start --attach docker-run-buildkite-plugin-test-job-id : true"

  run "$PLUGIN_DIR/hooks/command"

  assert_success
  unset BUILDKITE_COMMAND
}

@test "Custom shell array wraps step command" {
  export BUILDKITE_PLUGIN_DOCKER_RUN_SHELL_0="/bin/bash"
  export BUILDKITE_PLUGIN_DOCKER_RUN_SHELL_1="-e"
  export BUILDKITE_PLUGIN_DOCKER_RUN_SHELL_2="-c"
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_0
  export BUILDKITE_COMMAND="make test"

  stub docker \
    "pull ubuntu:24.04 : true" \
    "create --name docker-run-buildkite-plugin-test-job-id --tty ubuntu:24.04 /bin/bash -e -c \"make test\" : true" \
    "start --attach docker-run-buildkite-plugin-test-job-id : true"

  run "$PLUGIN_DIR/hooks/command"

  assert_success
  unset BUILDKITE_COMMAND
}

@test "Empty entrypoint clears image ENTRYPOINT and suppresses shell" {
  export BUILDKITE_PLUGIN_DOCKER_RUN_ENTRYPOINT=""
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_0
  export BUILDKITE_COMMAND="make test"

  stub docker \
    "pull ubuntu:24.04 : true" \
    ":: true" \
    "start --attach docker-run-buildkite-plugin-test-job-id : true"

  run bash -c "${PLUGIN_DIR}/hooks/command 2>&1"

  assert_success
  # --entrypoint '' clears the image's ENTRYPOINT (matches official buildkite docker plugin)
  assert_output --partial "--entrypoint"
  # shell is suppressed — any entrypoint (even "") disables shell wrapping
  refute_output --partial "/bin/sh -e -c"
  unset BUILDKITE_COMMAND
}

@test "Entrypoint suppresses shell for step commands" {
  export BUILDKITE_PLUGIN_DOCKER_RUN_ENTRYPOINT="/bin/sh"
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_0
  export BUILDKITE_COMMAND="make test"

  stub docker \
    "pull ubuntu:24.04 : true" \
    "create --name docker-run-buildkite-plugin-test-job-id --tty --entrypoint /bin/sh ubuntu:24.04 \"make test\" : true" \
    "start --attach docker-run-buildkite-plugin-test-job-id : true"

  run "$PLUGIN_DIR/hooks/command"

  assert_success
  unset BUILDKITE_COMMAND
}

@test "Explicit shell array applies alongside a cleared entrypoint" {
  # An entrypoint suppresses the *default* shell, but naming one explicitly turns
  # wrapping back on — the official docker plugin resolves the two in that order.
  # Clearing the image's ENTRYPOINT and then asking for a shell is the common
  # reason to set both.
  export BUILDKITE_PLUGIN_DOCKER_RUN_ENTRYPOINT=""
  export BUILDKITE_PLUGIN_DOCKER_RUN_SHELL_0="/bin/bash"
  export BUILDKITE_PLUGIN_DOCKER_RUN_SHELL_1="-e"
  export BUILDKITE_PLUGIN_DOCKER_RUN_SHELL_2="-c"
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_0
  export BUILDKITE_COMMAND="make test"

  stub docker \
    "pull ubuntu:24.04 : true" \
    "create --name docker-run-buildkite-plugin-test-job-id --tty --entrypoint \"\" ubuntu:24.04 /bin/bash -e -c \"make test\" : true" \
    "start --attach docker-run-buildkite-plugin-test-job-id : true"

  run "$PLUGIN_DIR/hooks/command"

  assert_success
  unset BUILDKITE_COMMAND
}

@test "Explicit shell array applies alongside a wrapper entrypoint" {
  # Docker concatenates ENTRYPOINT and CMD, so a wrapper entrypoint that execs
  # its arguments (tini, dumb-init, env, gosu) composes with a shell. This
  # combination used to fail the step outright.
  export BUILDKITE_PLUGIN_DOCKER_RUN_ENTRYPOINT="/usr/bin/env"
  export BUILDKITE_PLUGIN_DOCKER_RUN_SHELL_0="/bin/bash"
  export BUILDKITE_PLUGIN_DOCKER_RUN_SHELL_1="-e"
  export BUILDKITE_PLUGIN_DOCKER_RUN_SHELL_2="-c"
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_0
  export BUILDKITE_COMMAND="make test"

  stub docker \
    "pull ubuntu:24.04 : true" \
    "create --name docker-run-buildkite-plugin-test-job-id --tty --entrypoint /usr/bin/env ubuntu:24.04 /bin/bash -e -c \"make test\" : true" \
    "start --attach docker-run-buildkite-plugin-test-job-id : true"

  run "$PLUGIN_DIR/hooks/command"

  assert_success
  unset BUILDKITE_COMMAND
}

@test "Explicit shell array wraps the plugin command" {
  unset BUILDKITE_COMMAND
  export BUILDKITE_PLUGIN_DOCKER_RUN_SHELL_0="/bin/sh"
  export BUILDKITE_PLUGIN_DOCKER_RUN_SHELL_1="-e"
  export BUILDKITE_PLUGIN_DOCKER_RUN_SHELL_2="-c"
  export BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_0=$'cd terraform\nterraform init'

  stub docker \
    "pull ubuntu:24.04 : true" \
    "create --name docker-run-buildkite-plugin-test-job-id --tty ubuntu:24.04 /bin/sh -e -c \$'cd terraform\nterraform init' : true" \
    "start --attach docker-run-buildkite-plugin-test-job-id : true"

  run "$PLUGIN_DIR/hooks/command"

  assert_success
}

@test "Plugin command without a shell stays bare argv" {
  unset BUILDKITE_COMMAND
  export BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_0="npx"
  export BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_1="prisma"

  stub docker \
    "pull ubuntu:24.04 : true" \
    "create --name docker-run-buildkite-plugin-test-job-id --tty ubuntu:24.04 npx prisma : true" \
    "start --attach docker-run-buildkite-plugin-test-job-id : true"

  run "$PLUGIN_DIR/hooks/command"

  assert_success
}

@test "Explicit shell is not added when there is no command to run" {
  # A shell with no script operand exits with "-c requires an argument", so the
  # shell must never be prepended with nothing to wrap — the image's own CMD is
  # what should run. The official plugin emits the bare shell here.
  unset BUILDKITE_COMMAND
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_0
  export BUILDKITE_PLUGIN_DOCKER_RUN_SHELL_0="/bin/sh"
  export BUILDKITE_PLUGIN_DOCKER_RUN_SHELL_1="-e"
  export BUILDKITE_PLUGIN_DOCKER_RUN_SHELL_2="-c"

  stub docker \
    "pull ubuntu:24.04 : true" \
    "create --name docker-run-buildkite-plugin-test-job-id --tty ubuntu:24.04 : true" \
    "start --attach docker-run-buildkite-plugin-test-job-id : true"

  run "$PLUGIN_DIR/hooks/command"

  assert_success
}

@test "Shell as string errors" {
  export BUILDKITE_PLUGIN_DOCKER_RUN_SHELL="/bin/bash -e -c"
  export BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND="echo hello"

  stub docker \
    "pull ubuntu:24.04 : true"

  run "$PLUGIN_DIR/hooks/command"

  assert_failure
  assert_output --partial "Error:"
}

@test "Passes environment variables" {
  export BUILDKITE_PLUGIN_DOCKER_RUN_ENVIRONMENT_0="DATABASE_URL=postgres://localhost"
  export BUILDKITE_PLUGIN_DOCKER_RUN_ENVIRONMENT_1="NODE_ENV=test"

  run bash -c "source $PLUGIN_DIR/lib/shared.bash; plugin_read_list_into_result 'BUILDKITE_PLUGIN_DOCKER_RUN_ENVIRONMENT'; printf '%s\n' \"\${result[@]}\""

  [[ $status -eq 0 ]]
  [[ "$output" == *"DATABASE_URL=postgres://localhost"* ]]
  [[ "$output" == *"NODE_ENV=test"* ]]
}

@test "Passes volume mounts" {
  export BUILDKITE_PLUGIN_DOCKER_RUN_VOLUMES_0="/host:/container"
  export BUILDKITE_PLUGIN_DOCKER_RUN_VOLUMES_1="/src:/app/src"

  run bash -c "source $PLUGIN_DIR/lib/shared.bash; plugin_read_list_into_result 'BUILDKITE_PLUGIN_DOCKER_RUN_VOLUMES'; printf '%s\n' \"\${result[@]}\""

  [[ $status -eq 0 ]]
  [[ "$output" == *"/host:/container"* ]]
  [[ "$output" == *"/src:/app/src"* ]]
}

@test "script has valid bash syntax" {
  bash -n "$PLUGIN_DIR/hooks/command"
}

@test "Passes workdir option" {
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_0
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_1
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_2
  export BUILDKITE_PLUGIN_DOCKER_RUN_WORKDIR="/app"

  stub docker \
    "pull ubuntu:24.04 : true" \
    "create --name docker-run-buildkite-plugin-test-job-id --tty --workdir /app ubuntu:24.04 : true" \
    "start --attach docker-run-buildkite-plugin-test-job-id : true"

  run "$PLUGIN_DIR/hooks/command"

  assert_success
}

@test "Passes entrypoint option" {
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_0
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_1
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_2
  export BUILDKITE_PLUGIN_DOCKER_RUN_ENTRYPOINT="/bin/bash"

  stub docker \
    "pull ubuntu:24.04 : true" \
    "create --name docker-run-buildkite-plugin-test-job-id --tty --entrypoint /bin/bash ubuntu:24.04 : true" \
    "start --attach docker-run-buildkite-plugin-test-job-id : true"

  run "$PLUGIN_DIR/hooks/command"

  assert_success
}

@test "Fails when docker pull fails" {
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_0
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_1
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_2
  export BUILDKITE_PLUGIN_DOCKER_RUN_IMAGE="invalid/image:nonexistent"

  stub docker "pull invalid/image:nonexistent : exit 1"

  run "$PLUGIN_DIR/hooks/command"

  assert_failure
}

@test "Integration: plugin command and entrypoint passed directly" {
  export BUILDKITE_PLUGIN_DOCKER_RUN_WORKDIR="/workspace"
  export BUILDKITE_PLUGIN_DOCKER_RUN_ENTRYPOINT="/bin/sh"
  export BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_0="node"
  export BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_1="server.js"
  unset BUILDKITE_COMMAND

  stub docker \
    "pull ubuntu:24.04 : true" \
    "create --name docker-run-buildkite-plugin-test-job-id --tty --workdir /workspace --entrypoint /bin/sh ubuntu:24.04 node server.js : true" \
    "start --attach docker-run-buildkite-plugin-test-job-id : true"

  run "$PLUGIN_DIR/hooks/command"

  assert_success
}

@test "mount-checkout mounts checkout at /workdir by default" {
  unset BUILDKITE_PLUGIN_DOCKER_RUN_MOUNT_CHECKOUT
  unset BUILDKITE_PLUGIN_DOCKER_RUN_WORKDIR
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_0

  stub docker \
    "pull ubuntu:24.04 : true" \
    "create --name docker-run-buildkite-plugin-test-job-id --tty --workdir /workdir -v $(pwd):/workdir ubuntu:24.04 : true" \
    "start --attach docker-run-buildkite-plugin-test-job-id : true"

  run "$PLUGIN_DIR/hooks/command"

  assert_success
}

@test "mount-checkout false does not mount checkout" {
  export BUILDKITE_PLUGIN_DOCKER_RUN_MOUNT_CHECKOUT="false"
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_0

  stub docker \
    "pull ubuntu:24.04 : true" \
    "create --name docker-run-buildkite-plugin-test-job-id --tty ubuntu:24.04 : true" \
    "start --attach docker-run-buildkite-plugin-test-job-id : true"

  run "$PLUGIN_DIR/hooks/command"

  assert_success
}

@test "mount-checkout uses explicit workdir" {
  unset BUILDKITE_PLUGIN_DOCKER_RUN_MOUNT_CHECKOUT
  export BUILDKITE_PLUGIN_DOCKER_RUN_WORKDIR="/app"
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_0

  stub docker \
    "pull ubuntu:24.04 : true" \
    "create --name docker-run-buildkite-plugin-test-job-id --tty --workdir /app -v $(pwd):/app ubuntu:24.04 : true" \
    "start --attach docker-run-buildkite-plugin-test-job-id : true"

  run "$PLUGIN_DIR/hooks/command"

  assert_success
}

@test "propagate-buildkite-environment adds CI and BUILDKITE_* vars" {
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_0
  export BUILDKITE_PLUGIN_DOCKER_RUN_PROPAGATE_BUILDKITE_ENVIRONMENT="true"
  export CI="true"
  export BUILDKITE="true"
  export BUILDKITE_BRANCH="main"

  # The full set of propagated vars depends on the environment; use :: true
  # and verify key vars appear in the xtrace output.
  stub docker \
    "pull ubuntu:24.04 : true" \
    ":: true" \
    "start --attach docker-run-buildkite-plugin-test-job-id : true"

  run bash -c "${PLUGIN_DIR}/hooks/command 2>&1"

  assert_success
  assert_output --partial "-e CI"
  assert_output --partial "-e BUILDKITE "
  assert_output --partial "-e BUILDKITE_BRANCH"
}

@test "propagate-buildkite-environment ignores lines inside a multi-line value" {
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_0
  export BUILDKITE_PLUGIN_DOCKER_RUN_PROPAGATE_BUILDKITE_ENVIRONMENT="true"
  # A real commit message spans lines; reading `env` line-by-line would take the
  # second line for another NAME=VALUE record and forward BUILDKITE_NOT_A_VAR.
  export BUILDKITE_MESSAGE=$'fix: something\nBUILDKITE_NOT_A_VAR=surprise'

  stub docker \
    "pull ubuntu:24.04 : true" \
    ":: true" \
    "start --attach docker-run-buildkite-plugin-test-job-id : true"

  run bash -c "${PLUGIN_DIR}/hooks/command 2>&1"

  assert_success
  assert_output --partial "-e BUILDKITE_MESSAGE"
  refute_output --partial "BUILDKITE_NOT_A_VAR"
}

@test "propagate-docker-daemon mounts default socket when DOCKER_HOST is unset" {
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_0
  unset DOCKER_HOST
  export BUILDKITE_PLUGIN_DOCKER_RUN_PROPAGATE_DOCKER_DAEMON="true"

  stub docker \
    "pull ubuntu:24.04 : true" \
    "create --name docker-run-buildkite-plugin-test-job-id --tty -v /var/run/docker.sock:/var/run/docker.sock ubuntu:24.04 : true" \
    "start --attach docker-run-buildkite-plugin-test-job-id : true"

  run "$PLUGIN_DIR/hooks/command"

  assert_success
}

@test "propagate-docker-daemon uses custom unix socket from DOCKER_HOST" {
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_0
  export BUILDKITE_PLUGIN_DOCKER_RUN_PROPAGATE_DOCKER_DAEMON="true"
  export DOCKER_HOST="unix:///run/user/1000/docker.sock"

  stub docker \
    "pull ubuntu:24.04 : true" \
    "create --name docker-run-buildkite-plugin-test-job-id --tty -v /run/user/1000/docker.sock:/var/run/docker.sock ubuntu:24.04 : true" \
    "start --attach docker-run-buildkite-plugin-test-job-id : true"

  run "$PLUGIN_DIR/hooks/command"

  assert_success
}

@test "propagate-docker-daemon passes DOCKER_HOST env var for TCP connections" {
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_0
  export BUILDKITE_PLUGIN_DOCKER_RUN_PROPAGATE_DOCKER_DAEMON="true"
  export DOCKER_HOST="tcp://localhost:2375"

  stub docker \
    "pull ubuntu:24.04 : true" \
    "create --name docker-run-buildkite-plugin-test-job-id --tty -e DOCKER_HOST=tcp://localhost:2375 ubuntu:24.04 : true" \
    "start --attach docker-run-buildkite-plugin-test-job-id : true"

  run "$PLUGIN_DIR/hooks/command"

  assert_success
}

@test "propagate-docker-daemon mounts no docker config and leaves nothing for pre-exit to clean up" {
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_0
  unset DOCKER_HOST
  export BUILDKITE_PLUGIN_DOCKER_RUN_PROPAGATE_DOCKER_DAEMON="true"
  # A config the daemon half must ignore — it is the config half's to mount.
  real_docker_config=$(mktemp -d)
  echo '{}' > "${real_docker_config}/config.json"
  export DOCKER_CONFIG="$real_docker_config"
  rm -f "/tmp/docker-run-buildkite-plugin-${BUILDKITE_JOB_ID}.tmpdir"

  stub docker \
    "pull ubuntu:24.04 : true" \
    ":: true" \
    "start --attach docker-run-buildkite-plugin-test-job-id : true"

  run bash -c "${PLUGIN_DIR}/hooks/command 2>&1"

  assert_success
  assert_output --partial "-v /var/run/docker.sock:/var/run/docker.sock"
  refute_output --partial "/run/docker-config"
  rm -rf "$real_docker_config"
  [[ ! -f "/tmp/docker-run-buildkite-plugin-${BUILDKITE_JOB_ID}.tmpdir" ]]
}

# The copy is mounted outside /root and DOCKER_CONFIG names its directory, which is
# what lets a container that does not run as root read it — /root is 0700. The exact
# create line below is what pins both halves of that.
@test "propagate-docker-config mounts the config outside /root and exports DOCKER_CONFIG" {
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_0
  unset DOCKER_HOST
  export BUILDKITE_PLUGIN_DOCKER_RUN_PROPAGATE_DOCKER_CONFIG="true"
  # Create a real config file before the mktemp stub so the -f guard passes
  real_docker_config=$(mktemp -d)
  echo '{}' > "${real_docker_config}/config.json"
  export DOCKER_CONFIG="$real_docker_config"

  stub mktemp \
    "-d : echo /tmp/docker-run-test-tmpdir"

  stub cp \
    "${real_docker_config}/config.json /tmp/docker-run-test-tmpdir/config.json : true"

  stub chmod \
    "0644 /tmp/docker-run-test-tmpdir/config.json : true"

  stub docker \
    "pull ubuntu:24.04 : true" \
    "create --name docker-run-buildkite-plugin-test-job-id --tty -v /tmp/docker-run-test-tmpdir/config.json:/run/docker-config/config.json -e DOCKER_CONFIG=/run/docker-config ubuntu:24.04 : true" \
    "start --attach docker-run-buildkite-plugin-test-job-id : true"

  run "$PLUGIN_DIR/hooks/command"

  assert_success
  rm -rf "$real_docker_config"
  rm -f "/tmp/docker-run-buildkite-plugin-${BUILDKITE_JOB_ID}.tmpdir"
}

@test "propagate-docker-config exports DOCKER_CONFIG after the step's own environment" {
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_0
  unset DOCKER_HOST
  export BUILDKITE_PLUGIN_DOCKER_RUN_ENVIRONMENT_0="DOCKER_CONFIG=/somewhere/else"
  export BUILDKITE_PLUGIN_DOCKER_RUN_PROPAGATE_DOCKER_CONFIG="true"
  real_docker_config=$(mktemp -d)
  echo '{}' > "${real_docker_config}/config.json"
  export DOCKER_CONFIG="$real_docker_config"

  stub mktemp \
    "-d : echo /tmp/docker-run-test-tmpdir"

  stub cp \
    "${real_docker_config}/config.json /tmp/docker-run-test-tmpdir/config.json : true"

  stub chmod \
    "0644 /tmp/docker-run-test-tmpdir/config.json : true"

  stub docker \
    "pull ubuntu:24.04 : true" \
    ":: true" \
    "start --attach docker-run-buildkite-plugin-test-job-id : true"

  run bash -c "${PLUGIN_DIR}/hooks/command 2>&1"

  assert_success
  rm -rf "$real_docker_config"
  rm -f "/tmp/docker-run-buildkite-plugin-${BUILDKITE_JOB_ID}.tmpdir"
  # Docker applies the last -e it is given for a name, so emitting the plugin's
  # value after the step's is what makes the README's precedence claim true. The
  # order is ours to control; the resolution is docker's, so pin the order.
  [[ "$output" == *"-e DOCKER_CONFIG=/somewhere/else"*"-e DOCKER_CONFIG=/run/docker-config"* ]]
}

@test "propagate-docker-config creates nothing when config.json does not exist" {
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_0
  unset DOCKER_HOST
  export BUILDKITE_PLUGIN_DOCKER_RUN_PROPAGATE_DOCKER_CONFIG="true"
  export DOCKER_CONFIG="/nonexistent/docker-config"
  rm -f "/tmp/docker-run-buildkite-plugin-${BUILDKITE_JOB_ID}.tmpdir"

  stub docker \
    "pull ubuntu:24.04 : true" \
    "create --name docker-run-buildkite-plugin-test-job-id --tty ubuntu:24.04 : true" \
    "start --attach docker-run-buildkite-plugin-test-job-id : true"

  run "$PLUGIN_DIR/hooks/command"

  assert_success
  [[ ! -f "/tmp/docker-run-buildkite-plugin-${BUILDKITE_JOB_ID}.tmpdir" ]]
}

@test "propagate-docker-daemon and propagate-docker-config together mount both" {
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_0
  unset DOCKER_HOST
  export BUILDKITE_PLUGIN_DOCKER_RUN_PROPAGATE_DOCKER_DAEMON="true"
  export BUILDKITE_PLUGIN_DOCKER_RUN_PROPAGATE_DOCKER_CONFIG="true"
  real_docker_config=$(mktemp -d)
  echo '{}' > "${real_docker_config}/config.json"
  export DOCKER_CONFIG="$real_docker_config"

  stub mktemp \
    "-d : echo /tmp/docker-run-test-tmpdir"

  stub cp \
    "${real_docker_config}/config.json /tmp/docker-run-test-tmpdir/config.json : true"

  stub chmod \
    "0644 /tmp/docker-run-test-tmpdir/config.json : true"

  stub docker \
    "pull ubuntu:24.04 : true" \
    "create --name docker-run-buildkite-plugin-test-job-id --tty -v /var/run/docker.sock:/var/run/docker.sock -v /tmp/docker-run-test-tmpdir/config.json:/run/docker-config/config.json -e DOCKER_CONFIG=/run/docker-config ubuntu:24.04 : true" \
    "start --attach docker-run-buildkite-plugin-test-job-id : true"

  run "$PLUGIN_DIR/hooks/command"

  assert_success
  rm -rf "$real_docker_config"
  rm -f "/tmp/docker-run-buildkite-plugin-${BUILDKITE_JOB_ID}.tmpdir"
}

@test "Deprecated propagate-docker still mounts both halves and warns" {
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_0
  unset DOCKER_HOST
  export BUILDKITE_PLUGIN_DOCKER_RUN_PROPAGATE_DOCKER="true"
  real_docker_config=$(mktemp -d)
  echo '{}' > "${real_docker_config}/config.json"
  export DOCKER_CONFIG="$real_docker_config"

  stub mktemp \
    "-d : echo /tmp/docker-run-test-tmpdir"

  stub cp \
    "${real_docker_config}/config.json /tmp/docker-run-test-tmpdir/config.json : true"

  stub chmod \
    "0644 /tmp/docker-run-test-tmpdir/config.json : true"

  stub docker \
    "pull ubuntu:24.04 : true" \
    "create --name docker-run-buildkite-plugin-test-job-id --tty -v /var/run/docker.sock:/var/run/docker.sock -v /tmp/docker-run-test-tmpdir/config.json:/run/docker-config/config.json -e DOCKER_CONFIG=/run/docker-config ubuntu:24.04 : true" \
    "start --attach docker-run-buildkite-plugin-test-job-id : true"

  run bash -c "${PLUGIN_DIR}/hooks/command 2>&1"

  assert_success
  assert_output --partial "propagate-docker option is deprecated"
  rm -rf "$real_docker_config"
  rm -f "/tmp/docker-run-buildkite-plugin-${BUILDKITE_JOB_ID}.tmpdir"
}

@test "Deprecated propagate-docker false enables neither half" {
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_0
  unset DOCKER_HOST
  export BUILDKITE_PLUGIN_DOCKER_RUN_PROPAGATE_DOCKER="false"

  stub docker \
    "pull ubuntu:24.04 : true" \
    "create --name docker-run-buildkite-plugin-test-job-id --tty ubuntu:24.04 : true" \
    "start --attach docker-run-buildkite-plugin-test-job-id : true"

  run "$PLUGIN_DIR/hooks/command"

  assert_success
}

@test "propagate-docker alongside propagate-docker-daemon errors" {
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_0
  export BUILDKITE_PLUGIN_DOCKER_RUN_PROPAGATE_DOCKER="true"
  export BUILDKITE_PLUGIN_DOCKER_RUN_PROPAGATE_DOCKER_DAEMON="true"

  run "$PLUGIN_DIR/hooks/command"

  assert_failure
  assert_output --partial "Cannot specify propagate-docker alongside"
}

@test "propagate-docker alongside propagate-docker-config errors" {
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_0
  export BUILDKITE_PLUGIN_DOCKER_RUN_PROPAGATE_DOCKER="true"
  export BUILDKITE_PLUGIN_DOCKER_RUN_PROPAGATE_DOCKER_CONFIG="true"

  run "$PLUGIN_DIR/hooks/command"

  assert_failure
  assert_output --partial "Cannot specify propagate-docker alongside"
}

@test "propagate-docker false alongside a half is an opt-out, not an error" {
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_0
  unset DOCKER_HOST
  export BUILDKITE_PLUGIN_DOCKER_RUN_PROPAGATE_DOCKER="false"
  export BUILDKITE_PLUGIN_DOCKER_RUN_PROPAGATE_DOCKER_DAEMON="true"

  stub docker \
    "pull ubuntu:24.04 : true" \
    "create --name docker-run-buildkite-plugin-test-job-id --tty -v /var/run/docker.sock:/var/run/docker.sock ubuntu:24.04 : true" \
    "start --attach docker-run-buildkite-plugin-test-job-id : true"

  run bash -c "${PLUGIN_DIR}/hooks/command 2>&1"

  assert_success
  assert_output --partial "propagate-docker option is deprecated"
}

@test "Relative volume . is resolved to pwd" {
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_0
  export BUILDKITE_PLUGIN_DOCKER_RUN_VOLUMES_0=".:/workdir"

  stub docker \
    "pull ubuntu:24.04 : true" \
    "create --name docker-run-buildkite-plugin-test-job-id --tty -v $(pwd):/workdir ubuntu:24.04 : true" \
    "start --attach docker-run-buildkite-plugin-test-job-id : true"

  run "$PLUGIN_DIR/hooks/command"

  assert_success
}

@test "Relative volume ./packages/foo is resolved to pwd" {
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_0
  export BUILDKITE_PLUGIN_DOCKER_RUN_VOLUMES_0="./packages/foo:/workdir"

  stub docker \
    "pull ubuntu:24.04 : true" \
    "create --name docker-run-buildkite-plugin-test-job-id --tty -v $(pwd)/packages/foo:/workdir ubuntu:24.04 : true" \
    "start --attach docker-run-buildkite-plugin-test-job-id : true"

  run "$PLUGIN_DIR/hooks/command"

  assert_success
}

@test "Dotfile volume host path is unchanged" {
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_0
  export BUILDKITE_PLUGIN_DOCKER_RUN_VOLUMES_0=".env:/app/.env"

  stub docker \
    "pull ubuntu:24.04 : true" \
    "create --name docker-run-buildkite-plugin-test-job-id --tty -v .env:/app/.env ubuntu:24.04 : true" \
    "start --attach docker-run-buildkite-plugin-test-job-id : true"

  run "$PLUGIN_DIR/hooks/command"

  assert_success
}

@test "Named volume host path is unchanged" {
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_0
  export BUILDKITE_PLUGIN_DOCKER_RUN_VOLUMES_0="node-modules-cache:/workdir/node_modules"

  stub docker \
    "pull ubuntu:24.04 : true" \
    "create --name docker-run-buildkite-plugin-test-job-id --tty -v node-modules-cache:/workdir/node_modules ubuntu:24.04 : true" \
    "start --attach docker-run-buildkite-plugin-test-job-id : true"

  run "$PLUGIN_DIR/hooks/command"

  assert_success
}

@test "Absolute volume path is unchanged" {
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_0
  export BUILDKITE_PLUGIN_DOCKER_RUN_VOLUMES_0="/abs:/workdir"

  stub docker \
    "pull ubuntu:24.04 : true" \
    "create --name docker-run-buildkite-plugin-test-job-id --tty -v /abs:/workdir ubuntu:24.04 : true" \
    "start --attach docker-run-buildkite-plugin-test-job-id : true"

  run "$PLUGIN_DIR/hooks/command"

  assert_success
}

@test "Container-only volume with no colon is unchanged" {
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_0
  export BUILDKITE_PLUGIN_DOCKER_RUN_VOLUMES_0="/workdir/node_modules"

  stub docker \
    "pull ubuntu:24.04 : true" \
    "create --name docker-run-buildkite-plugin-test-job-id --tty -v /workdir/node_modules ubuntu:24.04 : true" \
    "start --attach docker-run-buildkite-plugin-test-job-id : true"

  run "$PLUGIN_DIR/hooks/command"

  assert_success
}

@test "propagate-ssh-agent mounts SSH auth socket and sets SSH_AUTH_SOCK" {
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_0
  export BUILDKITE_PLUGIN_DOCKER_RUN_PROPAGATE_SSH_AGENT="true"
  export SSH_AUTH_SOCK="/run/ssh-agent.sock"
  # Point HOME at an empty dir so the known_hosts mount stays out of this case.
  export HOME="$BATS_TEST_TMPDIR"

  stub docker \
    "pull ubuntu:24.04 : true" \
    "create --name docker-run-buildkite-plugin-test-job-id --tty -v /run/ssh-agent.sock:/run/ssh-agent -e SSH_AUTH_SOCK=/run/ssh-agent ubuntu:24.04 : true" \
    "start --attach docker-run-buildkite-plugin-test-job-id : true"

  run "$PLUGIN_DIR/hooks/command"

  assert_success
}

@test "propagate-ssh-agent also mounts known_hosts as the global known_hosts when present" {
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_0
  export BUILDKITE_PLUGIN_DOCKER_RUN_PROPAGATE_SSH_AGENT="true"
  export SSH_AUTH_SOCK="/run/ssh-agent.sock"
  export HOME="$BATS_TEST_TMPDIR"
  mkdir -p "${HOME}/.ssh"
  touch "${HOME}/.ssh/known_hosts"

  stub docker \
    "pull ubuntu:24.04 : true" \
    "create --name docker-run-buildkite-plugin-test-job-id --tty -v /run/ssh-agent.sock:/run/ssh-agent -e SSH_AUTH_SOCK=/run/ssh-agent -v ${HOME}/.ssh/known_hosts:/etc/ssh/ssh_known_hosts:ro ubuntu:24.04 : true" \
    "start --attach docker-run-buildkite-plugin-test-job-id : true"

  run "$PLUGIN_DIR/hooks/command"

  assert_success
}

@test "propagate-ssh-agent is skipped when SSH_AUTH_SOCK is unset" {
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_0
  unset SSH_AUTH_SOCK
  export BUILDKITE_PLUGIN_DOCKER_RUN_PROPAGATE_SSH_AGENT="true"

  stub docker \
    "pull ubuntu:24.04 : true" \
    "create --name docker-run-buildkite-plugin-test-job-id --tty ubuntu:24.04 : true" \
    "start --attach docker-run-buildkite-plugin-test-job-id : true"

  run "$PLUGIN_DIR/hooks/command"

  assert_success
}

@test "propagate-aws passes AWS credential and region env vars" {
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND
  unset BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_0
  export BUILDKITE_PLUGIN_DOCKER_RUN_PROPAGATE_AWS="true"

  stub docker \
    "pull ubuntu:24.04 : true" \
    "create --name docker-run-buildkite-plugin-test-job-id --tty -e AWS_REGION -e AWS_DEFAULT_REGION -e AWS_ACCESS_KEY_ID -e AWS_SECRET_ACCESS_KEY -e AWS_SESSION_TOKEN ubuntu:24.04 : true" \
    "start --attach docker-run-buildkite-plugin-test-job-id : true"

  run "$PLUGIN_DIR/hooks/command"

  assert_success
}

# Stubs the docker calls, where `create` must take the given arguments between
# `--tty` and the image.
expect_run_args() {
  stub docker \
    "pull ubuntu:24.04 : true" \
    "create --name docker-run-buildkite-plugin-test-job-id --tty $* ubuntu:24.04 : true" \
    "start --attach docker-run-buildkite-plugin-test-job-id : true"
}

expect_any_run_args() {
  stub docker \
    "pull ubuntu:24.04 : true" \
    ":: true" \
    "start --attach docker-run-buildkite-plugin-test-job-id : true"
}

# The Buildkite agent sets these on real jobs; clear them so a test run under
# Buildkite sees only what each test sets.
unset_agent_environment() {
  unset BUILDKITE_COMMAND BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_0
  unset BUILDKITE_AGENT_BINARY_PATH BUILDKITE_AGENT_ENDPOINT
  unset BUILDKITE_AGENT_JOB_API_SOCKET BUILDKITE_AGENT_JOB_API_TOKEN
  local key
  while read -r key; do
    if [[ "$key" == BUILDKITE_REQUEST_HEADER_* ]]; then
      unset "$key"
    fi
  done < <(compgen -e)
}

# Writes a stand-in agent binary to $1.
make_fake_agent() {
  mkdir -p "$(dirname "$1")"
  printf '#!/bin/sh\n' > "$1"
  chmod +x "$1"
}

# Docker only mounts the Job API socket when it is one, and bash can't make one.
make_socket() {
  perl -MIO::Socket::UNIX -e 'IO::Socket::UNIX->new(Type => SOCK_STREAM(), Local => $ARGV[0], Listen => 1) or die "$!\n"' "$1"
}

AGENT_ENV="-e BUILDKITE_JOB_ID -e BUILDKITE_BUILD_ID -e BUILDKITE_AGENT_ACCESS_TOKEN"

@test "propagate-buildkite-agent mounts the binary from BUILDKITE_AGENT_BINARY_PATH and passes the ids and token" {
  unset_agent_environment
  export BUILDKITE_PLUGIN_DOCKER_RUN_PROPAGATE_BUILDKITE_AGENT="true"
  make_fake_agent "${BATS_TEST_TMPDIR}/agent/buildkite-agent"
  export BUILDKITE_AGENT_BINARY_PATH="${BATS_TEST_TMPDIR}/agent/buildkite-agent"

  expect_run_args "-v ${BATS_TEST_TMPDIR}/agent/buildkite-agent:/usr/bin/buildkite-agent:ro ${AGENT_ENV}"

  run "$PLUGIN_DIR/hooks/command"

  assert_success
}

@test "propagate-buildkite-agent resolves a relative BUILDKITE_AGENT_BINARY_PATH against the working directory" {
  unset_agent_environment
  export BUILDKITE_PLUGIN_DOCKER_RUN_PROPAGATE_BUILDKITE_AGENT="true"
  local hook
  hook="$(cd "$(dirname "$PLUGIN_DIR/hooks/command")" && pwd)/$(basename "$PLUGIN_DIR/hooks/command")"
  make_fake_agent "${BATS_TEST_TMPDIR}/agent/buildkite-agent"
  cd "${BATS_TEST_TMPDIR}"
  export BUILDKITE_AGENT_BINARY_PATH="./agent/buildkite-agent"

  expect_run_args "-v ${BATS_TEST_TMPDIR}/agent/buildkite-agent:/usr/bin/buildkite-agent:ro ${AGENT_ENV}"

  run "$hook"

  assert_success
}

@test "propagate-buildkite-agent finds the binary on PATH" {
  unset_agent_environment
  export BUILDKITE_PLUGIN_DOCKER_RUN_PROPAGATE_BUILDKITE_AGENT="true"
  make_fake_agent "${BATS_TEST_TMPDIR}/agent-bin/buildkite-agent"
  export PATH="${BATS_TEST_TMPDIR}/agent-bin:${PATH}"

  expect_run_args "-v ${BATS_TEST_TMPDIR}/agent-bin/buildkite-agent:/usr/bin/buildkite-agent:ro ${AGENT_ENV}"

  run "$PLUGIN_DIR/hooks/command"

  assert_success
}

@test "propagate-buildkite-agent warns, and still passes the ids and token, when the binary isn't on PATH" {
  unset_agent_environment
  export BUILDKITE_PLUGIN_DOCKER_RUN_PROPAGATE_BUILDKITE_AGENT="true"
  # Drop any PATH entry that holds a real buildkite-agent, keeping the rest
  # (the docker stub, and the bash the hook runs under).
  if [[ -x "$(dirname "$(command -v bash)")/buildkite-agent" ]]; then
    skip "buildkite-agent shares a directory with bash, which the hook needs"
  fi
  local dir path=""
  while read -r -d ':' dir; do
    [[ -x "${dir}/buildkite-agent" ]] || path+="${dir}:"
  done <<< "${PATH}:"
  export PATH="${path%:}"

  expect_run_args "${AGENT_ENV}"

  run "$PLUGIN_DIR/hooks/command"

  assert_success
  assert_output --partial "Failed to find a buildkite-agent binary to mount into the container"
}

@test "propagate-buildkite-agent doesn't mount a BUILDKITE_AGENT_BINARY_PATH that doesn't exist" {
  unset_agent_environment
  export BUILDKITE_PLUGIN_DOCKER_RUN_PROPAGATE_BUILDKITE_AGENT="true"
  export BUILDKITE_AGENT_BINARY_PATH="${BATS_TEST_TMPDIR}/missing/buildkite-agent"

  expect_run_args "${AGENT_ENV}"

  run "$PLUGIN_DIR/hooks/command"

  assert_success
  assert_output --partial "Failed to find a buildkite-agent binary to mount into the container at ${BATS_TEST_TMPDIR}/missing/buildkite-agent"
}

@test "propagate-buildkite-agent forwards the Agent API endpoint and request headers" {
  unset_agent_environment
  export BUILDKITE_PLUGIN_DOCKER_RUN_PROPAGATE_BUILDKITE_AGENT="true"
  export BUILDKITE_AGENT_ENDPOINT="https://agent.example.com/v3"
  export BUILDKITE_REQUEST_HEADER_X_SHARD="shard-1"

  expect_any_run_args

  run bash -c "$PLUGIN_DIR/hooks/command 2>&1"

  assert_success
  assert_output --partial "BUILDKITE_AGENT_ACCESS_TOKEN -e BUILDKITE_AGENT_ENDPOINT"
  assert_output --partial "BUILDKITE_REQUEST_HEADER_X_SHARD"
}

@test "propagate-buildkite-agent mounts the Job API socket and passes its token" {
  unset_agent_environment
  export BUILDKITE_PLUGIN_DOCKER_RUN_PROPAGATE_BUILDKITE_AGENT="true"
  make_fake_agent "${BATS_TEST_TMPDIR}/agent/buildkite-agent"
  export BUILDKITE_AGENT_BINARY_PATH="${BATS_TEST_TMPDIR}/agent/buildkite-agent"
  make_socket "${BATS_TEST_TMPDIR}/job-api.sock"
  export BUILDKITE_AGENT_JOB_API_SOCKET="${BATS_TEST_TMPDIR}/job-api.sock"
  export BUILDKITE_AGENT_JOB_API_TOKEN="job-api-token"

  expect_run_args "-v ${BATS_TEST_TMPDIR}/agent/buildkite-agent:/usr/bin/buildkite-agent:ro ${AGENT_ENV} -e BUILDKITE_AGENT_JOB_API_SOCKET -e BUILDKITE_AGENT_JOB_API_TOKEN -v ${BATS_TEST_TMPDIR}/job-api.sock:${BATS_TEST_TMPDIR}/job-api.sock"

  run "$PLUGIN_DIR/hooks/command"

  assert_success
}

@test "propagate-buildkite-agent doesn't mount a Job API socket that isn't there" {
  unset_agent_environment
  export BUILDKITE_PLUGIN_DOCKER_RUN_PROPAGATE_BUILDKITE_AGENT="true"
  make_fake_agent "${BATS_TEST_TMPDIR}/agent/buildkite-agent"
  export BUILDKITE_AGENT_BINARY_PATH="${BATS_TEST_TMPDIR}/agent/buildkite-agent"
  export BUILDKITE_AGENT_JOB_API_SOCKET="${BATS_TEST_TMPDIR}/missing.sock"
  export BUILDKITE_AGENT_JOB_API_TOKEN="job-api-token"

  expect_run_args "-v ${BATS_TEST_TMPDIR}/agent/buildkite-agent:/usr/bin/buildkite-agent:ro ${AGENT_ENV}"

  run "$PLUGIN_DIR/hooks/command"

  assert_success
}

@test "the agent and Job API socket stay out of the container without propagate-buildkite-agent" {
  unset_agent_environment
  make_fake_agent "${BATS_TEST_TMPDIR}/agent/buildkite-agent"
  export BUILDKITE_AGENT_BINARY_PATH="${BATS_TEST_TMPDIR}/agent/buildkite-agent"
  make_socket "${BATS_TEST_TMPDIR}/job-api.sock"
  export BUILDKITE_AGENT_JOB_API_SOCKET="${BATS_TEST_TMPDIR}/job-api.sock"
  export BUILDKITE_AGENT_JOB_API_TOKEN="job-api-token"

  expect_run_args ""

  run "$PLUGIN_DIR/hooks/command"

  assert_success
}
