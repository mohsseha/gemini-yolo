#!/bin/bash
set -e

# 1. Resolve Script Directory
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
USER_NAME=$(whoami)
USER_UID=$(id -u)
USER_GID=$(id -g)
IMAGE_NAME="gemini-yolo:$USER_NAME"

# 2. Load API keys from ~/.env if present (makes script standalone regardless of caller)
# shellcheck disable=SC1090
[[ -f ~/.env ]] && set -a && source ~/.env && set +a

# 4. Check Prerequisites
if ! command -v docker &>/dev/null; then
  echo "Error: Docker not installed" >&2
  exit 1
fi

# 3. Prune dead agent containers older than 3 days (background, silent)
docker ps -a --filter "status=exited" --filter "status=created" \
  --format '{{.ID}} {{.Names}} {{.CreatedAt}}' 2>/dev/null \
  | awk -v cutoff="$(date -d '3 days ago' +%s)" '
      /^[0-9a-f]+ (gemini|qwen|claude)-/ {
        cmd = "date -d \"" $3 " " $4 "\" +%s 2>/dev/null"; cmd | getline ts; close(cmd)
        if (ts != "" && ts+0 < cutoff+0) print $1
      }' \
  | xargs -r docker rm -f &>/dev/null & disown

# 5. Build Image Management (weekly age check + content-hash rebuild on Dockerfile/entrypoint changes)
MAX_AGE_DAYS=7
IMAGE_ID=$(docker images -q "$IMAGE_NAME" 2>/dev/null)
BUILD_NEEDED=0
NO_CACHE=""

if [ -z "$IMAGE_ID" ]; then
  echo "Image not found. Initial build..."
  BUILD_NEEDED=1
else
  CREATED_STR=$(docker inspect --format='{{.Created}}' "$IMAGE_NAME")
  CREATED_SEC=$(date -d "$CREATED_STR" +%s 2>/dev/null || echo "0")
  NOW_SEC=$(date +%s)
  AGE_SEC=$((NOW_SEC - CREATED_SEC))
  MAX_AGE_SEC=$((MAX_AGE_DAYS * 86400))
  if [ $AGE_SEC -gt $MAX_AGE_SEC ]; then
    echo "Image is older than $MAX_AGE_DAYS days. Rebuilding with --no-cache..."
    BUILD_NEEDED=1
    NO_CACHE="--no-cache"
  fi
fi

HASH_FILE="$SCRIPT_DIR/.image-hash"
# Include UID/GID in hash to ensure rebuild if user context changes
CURRENT_HASH=$(echo "$USER_UID:$USER_GID" && sha256sum "$SCRIPT_DIR/Dockerfile" "$SCRIPT_DIR/entrypoint.sh" 2>/dev/null | sha256sum | cut -d' ' -f1)
STORED_HASH=$(cat "$HASH_FILE" 2>/dev/null || echo "")
if [ "$CURRENT_HASH" != "$STORED_HASH" ]; then
  echo "Dockerfile, entrypoint, or user context changed. Rebuilding..."
  BUILD_NEEDED=1
fi

if [ $BUILD_NEEDED -eq 1 ]; then
  echo "Building image $IMAGE_NAME..."
  docker build $NO_CACHE \
    --build-arg HOST_UID="$USER_UID" \
    --build-arg HOST_GID="$USER_GID" \
    --build-arg HOST_USER="$USER_NAME" \
    -t "$IMAGE_NAME" "$SCRIPT_DIR"
  echo "$CURRENT_HASH" > "$HASH_FILE"
fi

# 4. Ensure host directories exist
mkdir -p "$HOME/.cache/uv"

# 4. Host-side kernel overlay — unique per invocation (parallel-safe)
#    lower=$HOME (ro), upper/work on host filesystem → no overlay-on-overlay
OVERLAY_DIR=$(mktemp -d /tmp/gemini-overlay-XXXXXX)
UPPER="$OVERLAY_DIR/upper"
WORK="$OVERLAY_DIR/work"
MERGED="$OVERLAY_DIR/merged"
mkdir -p "$UPPER" "$WORK" "$MERGED"

cleanup() {
  echo "Cleaning up overlay..."
  # Try lazy unmount if normal unmount fails to ensure it detaches
  if sudo umount "$MERGED" 2>/dev/null || sudo umount -l "$MERGED" 2>/dev/null; then
    sudo rm -rf "$OVERLAY_DIR" 2>/dev/null || true
  else
    echo "Warning: Failed to unmount $MERGED. Keeping $OVERLAY_DIR for safety." >&2
  fi
}
trap cleanup EXIT

sudo mount -t overlay overlay \
  -o "lowerdir=$HOME,upperdir=$UPPER,workdir=$WORK" \
  "$MERGED"

# 5. Prepare Environment Variables
ENV_FLAGS=()
# Forward AI-related keys and standard proxy/debug variables
ALLOWED_ENV_PATTERN='^(GEMINI_|GOOGLE_|ANTHROPIC_|OPENAI_|DEEPSEEK_|HTTP_PROXY|HTTPS_PROXY|NO_PROXY|DEBUG|GEMINI_DEBUG|DOCKER_HOST)'
for var in $(env | grep -E "$ALLOWED_ENV_PATTERN" | cut -d= -f1); do
  ENV_FLAGS+=("--env" "$var")
done

# 6. Run Container
#    $MERGED → full copy-on-write home (writes go to upper, not host)
#    $HOME/.gemini punch-through (ro): agent reads config and memory, but won't persist across runs
#    $PWD punch-through: output lands on host
CONTAINER_NAME="gemini-$(date +%Y%m%d-%H%M%S)-$$"
echo "Running gemini-cli in container ($CONTAINER_NAME)..."

INTERACTIVE_MODE=0
DOCKER_IT_FLAG="-i"
GEMINI_FORMAT_ARGS=("--output-format" "stream-json")
if [ "$1" = "-it" ] || [ "$1" = "--it" ]; then
  INTERACTIVE_MODE=1
  DOCKER_IT_FLAG="-it"
  GEMINI_FORMAT_ARGS=()
  shift
fi

# Automatically add -p if the user passed a plain text prompt instead of a flag
CMD_ARGS=()
if [ $# -eq 0 ]; then
  CMD_ARGS=()
elif [[ "$1" != -* ]]; then
  CMD_ARGS=("-p" "$*")
else
  CMD_ARGS=("$@")
fi

# Fix Docker sandbox permission hang
DOCKER_GID=$(getent group docker | cut -d: -f3 2>/dev/null || echo "")
GROUP_ADD_ARG=""
if [ -n "$DOCKER_GID" ]; then
  GROUP_ADD_ARG="--group-add $DOCKER_GID"
fi

# Timeout configuration
TIMEOUT_CMD=""
if [ -n "$GEMINI_TIMEOUT" ] && [ "$GEMINI_TIMEOUT" -gt 0 ] 2>/dev/null; then
  echo "⏱️ Timeout enabled: ${GEMINI_TIMEOUT}s"
  TIMEOUT_CMD="timeout --signal=KILL ${GEMINI_TIMEOUT}"
fi

set +e  # Disable exit on error to handle timeout exit code

# JQ filter for streaming JSON output
# Shows text, tool usage, tool results, and errors.
JQ_FILTER='
  if .type == "assistant" then
    (.message.content[]? |
      if .type == "text" and (.text != null) then .text
      elif .type == "tool_use" then "\n[tool: \(.name) \(.input | tostring)]\n"
      else empty
      end)
  elif .type == "user" then
    (.message.content[]? |
      if .type == "tool_result" then
        "\n[result: \(.content)]\n"
      else empty
      end)
  elif .type == "error" then
    "\n❌ ERROR: \(.error.message // .message // tostring)\n"
  elif .type == "result" then
    "=== Done in \(((.duration_ms // 0) / 1000) | floor)s ==="
  else empty
  end
'

run_docker() {
  local timeout_prefix=()
  [ -n "$TIMEOUT_CMD" ] && timeout_prefix=($TIMEOUT_CMD)

  "${timeout_prefix[@]}" docker run "$DOCKER_IT_FLAG" \
    --rm \
    --network host \
    --add-host "$(hostname):127.0.0.1" \
    --name "$CONTAINER_NAME" \
    "${ENV_FLAGS[@]}" \
    --user "$USER_UID:$USER_GID" \
    $GROUP_ADD_ARG \
    --volume "$MERGED:/home/$USER_NAME:rw" \
    --volume "$HOME/.gemini:/home/$USER_NAME/.gemini:rw" \
    --volume "$HOME/.agents:/home/$USER_NAME/.agents:ro" \
    --volume "$HOME/.cache/uv:/home/$USER_NAME/.cache/uv:rw" \
    --tmpfs "/home/$USER_NAME/.gemini/policies:exec,mode=1777,uid=$(id -u),gid=$(id -g)" \
    --tmpfs "/home/$USER_NAME/.gemini/tmp:exec,mode=1777,uid=$(id -u),gid=$(id -g)" \
    --tmpfs /tmp:exec,mode=1777 \
    --volume "$(dirname "$PWD"):$(dirname "$PWD"):rw" \
    --workdir "$PWD" \
    --env HOME="/home/$USER_NAME" \
    --env UV_CACHE_DIR="/home/$USER_NAME/.cache/uv" \
    --volume /var/run/docker.sock:/var/run/docker.sock \
    --volume /var/run/dbus:/var/run/dbus:ro \
    --volume "/var/run/avahi-daemon/socket:/var/run/avahi-daemon/socket:ro" \
    "$IMAGE_NAME" gemini "${GEMINI_FORMAT_ARGS[@]}" --approval-mode yolo --include-directories "/home/$USER_NAME" "${CMD_ARGS[@]}"
}

if [ "$INTERACTIVE_MODE" -eq 1 ]; then
  run_docker
  EXIT_CODE=$?
else
  run_docker \
    | tee >(jq -c 'select(.type == "result")' > "$PWD/token_usage.json" 2>/dev/null) \
    | jq -r --unbuffered "$JQ_FILTER" 2>/dev/null
  EXIT_CODE=${PIPESTATUS[0]}
fi

set -e  # Re-enable exit on error

# Handle timeout
if [ -n "$TIMEOUT_CMD" ] && [ $EXIT_CODE -eq 137 ]; then
  echo "⏱️ Agent timed out after ${GEMINI_TIMEOUT}s" >&2
  # Try to get some logs before removing
  LOGS=$(docker logs "$CONTAINER_NAME" 2>&1 | tail -50 || echo "Could not retrieve logs")
  echo "--- AGENT TIMEOUT ERROR ---" >&2
  echo "$LOGS" >&2
  echo "--- END AGENT TIMEOUT ERROR ---" >&2
  exit 137
fi

exit $EXIT_CODE
