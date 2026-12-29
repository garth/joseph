# The environment of a development server that shares nothing with an
# installed Joseph service. Source it, in bash, before `mix setup`,
# `mix phx.server`, `bin/joseph` or a trial run of a built release:
#
#   . dev/isolated-env.sh
#
# A shell on the service's machine can hold what the installed service runs
# with: its folders, database, port, sockets, listed repositories, public
# address, the dictation engines and their restart files, the editor's
# socket and restart files, the release's settings and its secrets. The
# server keeps all of that from the agents it starts (Joseph.ServerEnv),
# but an agent started before it did still has them, and so may a shell
# opened another way. A development server reads nearly all of them, so
# repointing a few is not enough. This script drops every one and then
# sets its own, all inside one folder.
#
# Settings, read before anything is dropped:
#
#   ISOLATED_ROOT   the folder everything lives in. By default a new one
#                   under ${TMPDIR:-/tmp}. Keep it short: a Unix socket's
#                   path is limited to about 100 bytes.
#   ISOLATED_PORT   the port to listen on (4000 by default).
#
# What it leaves for you to choose: JOSEPH_REPOS and JOSEPH_REPO_MODES (no
# repository is listed), JOSEPH_CODEX and JOSEPH_COPILOT (the harnesses
# found on the PATH are registered), and anything else in the table of
# environment variables in docs/configuration.md.
#
# It also drops JOSEPH_FILES_DIR and JOSEPH_FILES_URL, a task's own files
# folder, so copy what the user should see there from another shell.

for v in $(env | grep -oE '^(JOSEPH_[A-Za-z0-9_]*|PHX_[A-Za-z0-9_]*|RELEASE_[A-Za-z0-9_]*|PORT|DATABASE_PATH|SECRET_KEY_BASE)='); do
  unset "${v%=}"
done
unset v

R=${ISOLATED_ROOT:-$(mktemp -d "${TMPDIR:-/tmp}/joseph-dev.XXXXXX")}

export PORT=${ISOLATED_PORT:-4000}
# No agent of Joseph's own is started, and nothing asks Claude Code, Codex
# or Copilot for this machine's plan usage.
export JOSEPH_COORDINATOR=0 JOSEPH_USAGE=0
# config/dev.exs reads JOSEPH_DEV_DATABASE, so the checkout's own
# joseph_dev.db is left alone.
export JOSEPH_DEV_DATABASE=$R/joseph_dev.db
export JOSEPH_MCP_SOCKET=$R/mcp.sock
export JOSEPH_RUNTIME_DIR=$R/run/sessions
export JOSEPH_SCRATCH_DIR=$R/data/scratch
export JOSEPH_WORKSPACES_DIR=$R/data/workspaces
export JOSEPH_FILES_DIR=$R/data/files
export JOSEPH_UPLOADS_DIR=$R/data/uploads
export JOSEPH_VAULT_DIR=$R/data/vault
export JOSEPH_SANDBOXES_DIR=$R/data/sandboxes
export JOSEPH_CONFIG_DIR=$R/config
# The development config names the tmux server joseph-dev. TMUX_TMPDIR
# keeps it apart from any other development server's.
export TMUX_TMPDIR=$R/tmux

mkdir -p "$R"/run/sessions "$R"/data "$R"/config "$R"/tmux
chmod 700 "$R"/tmux

if [ "${#JOSEPH_MCP_SOCKET}" -gt 100 ]; then
  echo "dev/isolated-env.sh: $JOSEPH_MCP_SOCKET is too long for a Unix socket. Set ISOLATED_ROOT to a shorter folder." >&2
fi

echo "Isolated development environment in $R, port $PORT"
unset R
