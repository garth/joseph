#!@shell@
# The `joseph` command. `joseph mcp`, `joseph signal` and `joseph permission`
# are what agents and their hooks run, `joseph login` makes a login link and
# `joseph phone` is for the Android app's adb address. Anything else goes to
# the release's own script (start, remote, eval and so on).
case "${1-}" in
  mcp | signal | permission | login | phone)
    export JOSEPH_CLI_COMMAND="$1" JOSEPH_CLI_ARG="${2-}"
    # These run as an agent's user, beside every other local user. The
    # Erlang runtime they start is not to listen: flags for it in the
    # environment could turn distribution on whatever RELEASE_DISTRIBUTION
    # says, so they go. The release's script puts the cookie on the
    # command line, so it is a new random one each time and never a word
    # anyone could guess.
    for name in "${!ERL_@}"; do
      case "$name" in
        ERL_*FLAGS) unset "$name" ;;
      esac
    done
    unset ELIXIR_ERL_OPTIONS RELEASE_VM_ARGS
    RELEASE_COOKIE="$(@coreutils@/bin/head -c 32 /dev/urandom | @coreutils@/bin/od -An -tx1 | @coreutils@/bin/tr -d ' \n')"
    export RELEASE_DISTRIBUTION=none RELEASE_COOKIE
    export RELEASE_TMP="${TMPDIR:-/tmp}"
    exec @release@ eval 'Joseph.CLI.main()'
    ;;
  *)
    exec @release@ "$@"
    ;;
esac
