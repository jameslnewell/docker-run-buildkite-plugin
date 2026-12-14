source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/shared.bash"

IMAGE="${BUILDKITE_PLUGIN_DOCKER_RUN_IMAGE}"
HOOK="${BUILDKITE_PLUGIN_DOCKER_RUN_HOOK:-command}"
CONTAINER_NAME="$(plugin_run_name)"

# `propagate-docker` is the deprecated name for both halves at once. Resolve it
# into the two flags here so the rest of this file only reads the halves.
propagate_docker_daemon="${BUILDKITE_PLUGIN_DOCKER_RUN_PROPAGATE_DOCKER_DAEMON:-false}"
propagate_docker_config="${BUILDKITE_PLUGIN_DOCKER_RUN_PROPAGATE_DOCKER_CONFIG:-false}"

if [[ "${BUILDKITE_PLUGIN_DOCKER_RUN_PROPAGATE_DOCKER:-false}" == "true" ]]; then
  # Asking for both halves and for one of them has no single reading: does
  # `propagate-docker-daemon: false` turn that half back off, or does the
  # combined option win? Fail rather than pick, as this plugin already does for
  # an ambiguous `command` or `shell`. An explicit `propagate-docker: false`
  # alongside a half has only one reading, so it is left to the warning below.
  if [[ "${BUILDKITE_PLUGIN_DOCKER_RUN_PROPAGATE_DOCKER_DAEMON+set}" == "set" || "${BUILDKITE_PLUGIN_DOCKER_RUN_PROPAGATE_DOCKER_CONFIG+set}" == "set" ]]; then
    echo "+++ Error: Cannot specify propagate-docker alongside propagate-docker-daemon or propagate-docker-config."
    echo "propagate-docker is the deprecated name for both halves at once. Drop it and keep only the halves the step needs."
    exit 1
  fi
  propagate_docker_daemon="true"
  propagate_docker_config="true"
fi

# Its own collapsed group, so the notice is a titled row in the log rather than
# a bare line swallowed into whichever group the agent happened to have open.
if [[ "${BUILDKITE_PLUGIN_DOCKER_RUN_PROPAGATE_DOCKER+set}" == "set" ]]; then
  echo "~~~ :warning: The docker-run plugin's propagate-docker option is deprecated"
  echo "Use propagate-docker-daemon for access to the host docker daemon, propagate-docker-config for the agent's registry credentials, or both. propagate-docker will be removed in a future release."
fi

# Checked before anything is pulled or created, so a malformed entry fails in
# seconds rather than after the command has run.
COPY_OUT_FROM=()
COPY_OUT_TO=()
if plugin_read_list_into_result "BUILDKITE_PLUGIN_DOCKER_RUN_COPY_OUT"; then
  for entry in "${result[@]}"; do
    if [[ ! "$entry" =~ ^[^:]+:[^:]+$ ]]; then
      echo "+++ Error: Each copy-out entry must be \"<from>:<to>\", a path in the container and a path in the job's working directory. Got \"${entry}\"."
      exit 1
    fi
    COPY_OUT_FROM+=("${entry%%:*}")
    COPY_OUT_TO+=("${entry#*:}")
  done
fi

# Buildkite treats lines beginning with ---, +++ or ~~~ as log-group headers.
# The agent *sources* this hook (which sources this file), so `set -x` runs a
# few shell-nesting levels deep, and bash replicates PS4's first character once
# per level — the default '+ ' becomes '+++ ', which Buildkite then parses as a
# group header (each traced command becomes its own section, leaving our
# intended groups empty). An empty PS4 emits no prefix at all (bash does not
# fall back to a default), so the traced command itself starts the line — and
# every command we trace begins with `docker`, never a marker.
PS4=''

# The pre-command and post-command hooks bracket someone else's command, so
# their log groups are collapsed (~~~) to stay out of the way of it.
if [[ "$HOOK" == "command" ]]; then
  _GROUP="---"
  _RUN_GROUP="+++"
else
  _GROUP="~~~"
  _RUN_GROUP="~~~"
fi

echo "${_GROUP} :docker: pulling"
set -x
docker pull "$IMAGE"
{ set +x; } 2>/dev/null

echo "${_GROUP} :docker: creating"

CREATE_ARGS=(--tty)

if [[ "${BUILDKITE_PLUGIN_DOCKER_RUN_MOUNT_CHECKOUT:-true}" != "false" ]]; then
  effective_workdir="${BUILDKITE_PLUGIN_DOCKER_RUN_WORKDIR:-/workdir}"
  CREATE_ARGS+=(--workdir "$effective_workdir")
  CREATE_ARGS+=(-v "$(pwd):${effective_workdir}")
else
  workdir="${BUILDKITE_PLUGIN_DOCKER_RUN_WORKDIR:-}"
  [[ -n "$workdir" ]] && CREATE_ARGS+=(--workdir "$workdir")
fi

entrypoint=""
if [[ "${BUILDKITE_PLUGIN_DOCKER_RUN_ENTRYPOINT+set}" == "set" ]]; then
  entrypoint="${BUILDKITE_PLUGIN_DOCKER_RUN_ENTRYPOINT}"
  CREATE_ARGS+=(--entrypoint "$entrypoint")
fi

if plugin_read_list_into_result "BUILDKITE_PLUGIN_DOCKER_RUN_ENVIRONMENT"; then
  for e in "${result[@]}"; do
    CREATE_ARGS+=(-e "$e")
  done
fi

if plugin_read_list_into_result "BUILDKITE_PLUGIN_DOCKER_RUN_VOLUMES"; then
  for v in "${result[@]}"; do
    if [[ "$v" == *:* ]]; then
      host="${v%%:*}"
      rest="${v#*:}"
      # Only `.` and `./…` are relative paths. A bare leading dot is part of the
      # filename (`.env`, `.git`), so treating it as relative mounted `<pwd>env`.
      if [[ "$host" == "." ]]; then
        host="$(pwd)"
      elif [[ "$host" == ./* ]]; then
        host="$(pwd)/${host#./}"
      fi
      v="${host}:${rest}"
    fi
    CREATE_ARGS+=(-v "$v")
  done
fi

if [[ "${BUILDKITE_PLUGIN_DOCKER_RUN_PROPAGATE_SSH_AGENT:-false}" == "true" ]]; then
  if [[ -n "${SSH_AUTH_SOCK:-}" ]]; then
    CREATE_ARGS+=(-v "${SSH_AUTH_SOCK}:/run/ssh-agent")
    CREATE_ARGS+=(-e "SSH_AUTH_SOCK=/run/ssh-agent")
    # Carry the agent's host-key trust into the container as the global known_hosts.
    # Without it, git/ssh over SSH hits an interactive "authenticity of host ...
    # can't be established" prompt — and because the container is always allocated a
    # TTY (see --tty above), that prompt blocks forever instead of failing fast.
    # Mounting at /etc/ssh/ssh_known_hosts (rather than /root/.ssh/known_hosts) means
    # any container user trusts the host, not just root.
    KNOWN_HOSTS="${HOME:-/var/lib/buildkite-agent}/.ssh/known_hosts"
    if [[ -f "${KNOWN_HOSTS}" ]]; then
      CREATE_ARGS+=(-v "${KNOWN_HOSTS}:/etc/ssh/ssh_known_hosts:ro")
    fi
  fi
fi

if [[ "${BUILDKITE_PLUGIN_DOCKER_RUN_PROPAGATE_AWS:-false}" == "true" ]]; then
  CREATE_ARGS+=(-e "AWS_REGION")
  CREATE_ARGS+=(-e "AWS_DEFAULT_REGION")
  CREATE_ARGS+=(-e "AWS_ACCESS_KEY_ID")
  CREATE_ARGS+=(-e "AWS_SECRET_ACCESS_KEY")
  CREATE_ARGS+=(-e "AWS_SESSION_TOKEN")
fi

if [[ "${BUILDKITE_PLUGIN_DOCKER_RUN_PROPAGATE_BUILDKITE_ENVIRONMENT:-false}" == "true" ]]; then
  # `compgen -e`, not `env`: `env` prints NAME=VALUE records separated by
  # newlines, so a variable whose value contains a newline (a commit message,
  # a multi-line BUILDKITE_COMMAND) makes each of its continuation lines look
  # like another record — and a line such as `BUILDKITE_FOO=1` inside a value
  # would be forwarded as if `BUILDKITE_FOO` were a real variable. `compgen -e`
  # lists the names of exported variables only, and a name can never contain a
  # newline, so one line is always exactly one name.
  while read -r key; do
    if [[ "$key" == "CI" || "$key" == "BUILDKITE" || "$key" == BUILDKITE_* ]]; then
      CREATE_ARGS+=(-e "$key")
    fi
  done < <(compgen -e)
fi

# Mirrors the official docker plugin's `mount-buildkite-agent`
# (commands/run.sh in buildkite-plugins/docker-buildkite-plugin), so a step
# moving between the two plugins gets the same agent inside the container.
if [[ "${BUILDKITE_PLUGIN_DOCKER_RUN_PROPAGATE_BUILDKITE_AGENT:-false}" == "true" ]]; then
  agent_binary="${BUILDKITE_AGENT_BINARY_PATH:-}"
  if [[ -z "$agent_binary" ]]; then
    agent_binary="$(command -v buildkite-agent)" || agent_binary=""
  fi
  # Docker reads a bind source without a leading / as a named volume.
  if [[ -n "$agent_binary" && "$agent_binary" != /* ]]; then
    agent_binary="$(pwd)/${agent_binary#./}"
  fi
  # Checked because Docker creates a missing bind source as an empty directory,
  # which would leave the container a directory where the agent should be. It
  # only catches that when the agent and the Docker daemon share a filesystem.
  if [[ -f "$agent_binary" && -x "$agent_binary" ]]; then
    # Read-only, unlike the official plugin: the bind mount is the agent's own
    # binary, and a container running as root could otherwise overwrite it.
    CREATE_ARGS+=(-v "${agent_binary}:/usr/bin/buildkite-agent:ro")
  else
    echo "+++ :warning: Failed to find a buildkite-agent binary to mount into the container${agent_binary:+ at ${agent_binary}}"
    echo "Set BUILDKITE_AGENT_BINARY_PATH to its location, or turn off propagate-buildkite-agent. The ids and token below are still passed, for an image with its own buildkite-agent."
  fi
  CREATE_ARGS+=(-e "BUILDKITE_JOB_ID")
  CREATE_ARGS+=(-e "BUILDKITE_BUILD_ID")
  CREATE_ARGS+=(-e "BUILDKITE_AGENT_ACCESS_TOKEN")
  # The agent sets these after writing BUILDKITE_ENV_FILE. They point the
  # container's agent at the same Agent API as the host's (e.g. a shard header).
  while read -r key; do
    if [[ "$key" == "BUILDKITE_AGENT_ENDPOINT" || "$key" == BUILDKITE_REQUEST_HEADER_* ]]; then
      CREATE_ARGS+=(-e "$key")
    fi
  done < <(compgen -e)
  # The Job API backs `buildkite-agent env` and `redactor`. Checked for
  # the same reason as the binary.
  if [[ -S "${BUILDKITE_AGENT_JOB_API_SOCKET:-}" ]]; then
    CREATE_ARGS+=(-e "BUILDKITE_AGENT_JOB_API_SOCKET")
    CREATE_ARGS+=(-e "BUILDKITE_AGENT_JOB_API_TOKEN")
    CREATE_ARGS+=(-v "${BUILDKITE_AGENT_JOB_API_SOCKET}:${BUILDKITE_AGENT_JOB_API_SOCKET}")
  fi
fi

if [[ "$propagate_docker_daemon" == "true" ]]; then
  DOCKER_HOST_VALUE="${DOCKER_HOST:-unix:///var/run/docker.sock}"
  if [[ "$DOCKER_HOST_VALUE" == unix://* ]]; then
    DOCKER_SOCKET="${DOCKER_HOST_VALUE#unix://}"
    CREATE_ARGS+=(-v "${DOCKER_SOCKET}:/var/run/docker.sock")
  else
    # TCP daemon — no socket to mount; pass DOCKER_HOST so the container's docker client connects directly
    CREATE_ARGS+=(-e "DOCKER_HOST=${DOCKER_HOST_VALUE}")
  fi
fi

if [[ "$propagate_docker_config" == "true" ]]; then
  # Copy rather than directly mounting: the original file is owned by the agent user (mode 0600)
  # and may not be readable inside the container without --userns host. A 0644 copy avoids that,
  # and the container is never handed a path that leads back to the agent's live credentials.
  DOCKER_CONFIG_DIR="${DOCKER_CONFIG:-${HOME:-/var/lib/buildkite-agent}/.docker}"
  if [[ -f "${DOCKER_CONFIG_DIR}/config.json" ]]; then
    DOCKER_RUN_TMPDIR="$(mktemp -d)"
    # The marker goes down before the credentials are copied, so a failure partway
    # through still leaves pre-exit something to clean up rather than stranding a
    # copy on the host. A step that takes the daemon half alone never gets here,
    # and leaves no marker at all.
    printf '%s\n' "$DOCKER_RUN_TMPDIR" > "/tmp/${CONTAINER_NAME}.tmpdir"
    cp "${DOCKER_CONFIG_DIR}/config.json" "${DOCKER_RUN_TMPDIR}/config.json"
    chmod 0644 "${DOCKER_RUN_TMPDIR}/config.json"
    # DOCKER_CONFIG rather than /root/.docker: /root is 0700, so a container that
    # does not run as root can never read a config mounted under it — and every
    # tool that reads registry credentials (docker, crane, skopeo, regctl) honours
    # DOCKER_CONFIG. The mount's parent directory does not exist in the image, so
    # the daemon creates it root-owned 0755, which any container user can traverse.
    # `mktemp -d` stays 0700 on the agent, keeping the copy away from every other
    # uid there, and mounting the file rather than the directory keeps whatever the
    # container writes next to it (`docker buildx` makes a `buildx/`) in the
    # container's own layer rather than on the host.
    CREATE_ARGS+=(-v "${DOCKER_RUN_TMPDIR}/config.json:/run/docker-config/config.json")
    CREATE_ARGS+=(-e "DOCKER_CONFIG=/run/docker-config")
  fi
fi

if [[ -n "${BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND:-}" && -z "${BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND_0:-}" ]]; then
  echo "+++ Error: The command option must be an array, not a string. Use command: ['arg1', 'arg2']."
  exit 1
fi
CMD_ITEMS=()
if plugin_read_list_into_result "BUILDKITE_PLUGIN_DOCKER_RUN_COMMAND"; then
  CMD_ITEMS=("${result[@]}")
fi
has_plugin_commands=false
[[ ${#CMD_ITEMS[@]} -gt 0 ]] && has_plugin_commands=true

# Only the command hook runs the step's command in the container. Under
# pre-command and post-command, hooks/command runs it on the agent instead (see
# lib/step-command.bash), so it cannot conflict with the plugin's own command.
# BUILDKITE_COMMAND is already exported by the time those hooks fire, so
# treating it as a conflict would fail every step that has both a command and
# this plugin bracketing it.
has_step_commands=false
if [[ "$HOOK" == "command" ]]; then
  [[ -n "${BUILDKITE_COMMAND:-}" ]] && has_step_commands=true

  if [[ "$has_step_commands" == "true" && "$has_plugin_commands" == "true" ]]; then
    echo "+++ Error: Cannot specify both step commands and plugin commands. Move commands to the step or to the plugin 'command' option, not both."
    exit 1
  fi
fi

# Shell wrapping resolves the same way as the official buildkite docker plugin:
# off unless something turns it on. The step having a command of its own turns it
# on, because BUILDKITE_COMMAND is a script that needs a shell to interpret it.
# Naming a shell explicitly also turns it on — and that applies to the plugin's
# own `command` too, which is how a multi-line script is handed to it.
SHELL_ARGS=()
shell_disabled=true
[[ "$has_step_commands" == "true" ]] && shell_disabled=false

# Any entrypoint (even "") turns wrapping back off: the entrypoint now decides how
# the remaining arguments are interpreted. An explicitly named shell below can
# still turn it back on — the official plugin resolves the two in that order.
[[ "${BUILDKITE_PLUGIN_DOCKER_RUN_ENTRYPOINT+set}" == "set" ]] && shell_disabled=true

if [[ "${BUILDKITE_PLUGIN_DOCKER_RUN_SHELL:-}" =~ ^(false|off|0)$ ]]; then
  shell_disabled=true
elif [[ -n "${BUILDKITE_PLUGIN_DOCKER_RUN_SHELL_0:-}" ]]; then
  plugin_read_list_into_result "BUILDKITE_PLUGIN_DOCKER_RUN_SHELL"
  SHELL_ARGS=("${result[@]}")
  shell_disabled=false
elif [[ -n "${BUILDKITE_PLUGIN_DOCKER_RUN_SHELL:-}" ]]; then
  echo "+++ Error: The shell option must be an array or false, not a string."
  exit 1
fi

if [[ "$shell_disabled" == "false" && ${#SHELL_ARGS[@]} -eq 0 ]]; then
  SHELL_ARGS=("/bin/sh" "-e" "-c")
fi

declare -a DOCKER_ARGS=(create --name "$CONTAINER_NAME")
DOCKER_ARGS+=("${CREATE_ARGS[@]}")
DOCKER_ARGS+=("$IMAGE")

# Only prepend the shell when there is something for it to run. A shell with no
# script operand is worse than no shell at all — `sh -c` exits with "-c requires
# an argument" — and with neither a step command nor a plugin command the image's
# own CMD is what should run. The official plugin emits the bare shell here and
# the container fails; this is a deliberate divergence.
if [[ "$has_step_commands" == "true" || "$has_plugin_commands" == "true" ]]; then
  if [[ "$shell_disabled" == "false" ]]; then
    DOCKER_ARGS+=("${SHELL_ARGS[@]}")
  fi
fi

if [[ "$has_step_commands" == "true" ]]; then
  DOCKER_ARGS+=("$BUILDKITE_COMMAND")
elif [[ "$has_plugin_commands" == "true" ]]; then
  DOCKER_ARGS+=("${CMD_ITEMS[@]}")
fi

set -x
docker "${DOCKER_ARGS[@]}"
{ set +x; } 2>/dev/null

echo "${_RUN_GROUP} :docker: running"
# Held rather than left to `set -e`: what a failed command wrote is still copied
# out, and the hook then exits with the command's own status.
command_status=0
docker start --attach "$CONTAINER_NAME" || command_status=$?

if [[ ${#COPY_OUT_FROM[@]} -gt 0 ]]; then
  echo "${_GROUP} :docker: copying out"
  copied=true
  # `docker cp` resolves a relative container path against /, not against the
  # directory the command ran in, so a relative `from` is resolved here.
  if container_workdir="$(docker container inspect --format '{{.Config.WorkingDir}}' "$CONTAINER_NAME")"; then
    for i in "${!COPY_OUT_FROM[@]}"; do
      from="${COPY_OUT_FROM[$i]}"
      # An image with no WORKDIR reports "", and its command ran in /.
      [[ "$from" == /* ]] || from="${container_workdir%/}/${from#./}"
      plugin_copy_out "$CONTAINER_NAME" "$from" "${COPY_OUT_TO[$i]}" || copied=false
    done
  else
    echo "^^^ +++"
    echo "Error: there is no container to copy out of"
    copied=false
  fi
  # A failed copy fails the hook, but a command that failed keeps its status.
  [[ "$copied" == "true" || "$command_status" -ne 0 ]] || command_status=1
fi

[[ "$command_status" -eq 0 ]] || exit "$command_status"
