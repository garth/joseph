# The environment of the isolated development server that the screenshots
# are taken from. Sourced by run.sh with SCREENSHOTS_RUN_DIR set to a fresh
# temporary folder: the database, every Joseph folder, the MCP socket and
# the tmux server all live there, so nothing touches an installed service or
# your own development server.

# A worker's shell inherits the installed service's settings. Drop them all.
for v in $(env | grep -oE '^(JOSEPH_[A-Z_]*|PORT|PHX_[A-Z_]*|DATABASE_PATH)='); do
  unset "${v%=}"
done

R=$SCREENSHOTS_RUN_DIR

export PORT=${SCREENSHOTS_PORT:-4555}
# JOSEPH_USAGE=0: the usage panel shows the seeded figures, and nothing is
# read from this machine's Claude Code, Codex or Copilot.
export JOSEPH_COORDINATOR=0 JOSEPH_CODEX=0 JOSEPH_COPILOT=0 JOSEPH_USAGE=0
export JOSEPH_DEV_DATABASE=$R/joseph.db
export JOSEPH_MCP_SOCKET=$R/mcp.sock
export JOSEPH_RUNTIME_DIR=$R/run/sessions
export JOSEPH_SCRATCH_DIR=$R/data/scratch
export JOSEPH_WORKSPACES_DIR=$R/data/workspaces
export JOSEPH_FILES_DIR=$R/data/files
export JOSEPH_UPLOADS_DIR=$R/data/uploads
export JOSEPH_CONFIG_DIR=$R/config
export JOSEPH_VAULT_DIR=$R/data/vault

# The repositories only have to exist: nothing is cloned from them.
export JOSEPH_REPOS=website=$R/repos/website:notes=$R/repos/notes:training=$R/repos/training
export JOSEPH_REPO_MODES=notes=direct
export JOSEPH_DEFAULT_TIME_ZONE=Europe/London

# tmux and Chromium keep their files here too. The development config names
# the tmux server joseph-dev; TMUX_TMPDIR keeps it apart from any other.
export TMUX_TMPDIR=$R/tmux
export XDG_RUNTIME_DIR=$R/xdg-runtime XDG_DATA_HOME=$R/xdg-data XDG_CONFIG_HOME=$R/xdg-config

mkdir -p "$R"/run/sessions "$R"/data "$R"/config "$R"/tmux "$R"/xdg-runtime \
  "$R"/repos/website "$R"/repos/notes "$R"/repos/training
chmod 700 "$R"/xdg-runtime "$R"/tmux
