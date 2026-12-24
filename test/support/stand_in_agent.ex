defmodule Joseph.StandInAgent do
  @moduledoc """
  A program for tests that runs in a real tmux and has an input box like
  Claude Code's: it takes a bracketed paste, `C-u`, Backspace and Enter.

  In its folder it writes a line to `heard` for each message it gets, with
  its line breaks as `|`, and one to `starts` each time it is started. The
  message on its command line, the argument after `--`, counts as one. While
  there is a file `dialog` it shows a dialog in place of the box, and an
  Enter then writes `APPROVED` to `heard`. A file `fold` makes it draw what
  is in the box as Claude Code draws a long paste, with the text of the
  file. While there is a file `frozen` it neither reads nor draws. (A process
  that is stopped with a signal is woken by tmux.) What the box holds is in
  the file `box`.
  """

  @doc "Writes the program, a bash script, in `dir` and returns its path."
  def write!(dir) do
    path = Path.join(dir, "stand-in")

    File.write!(path, """
    #!#{System.find_executable("bash")}
    dir=${0%/*}
    echo start >> "$dir/starts"
    before= last=
    for arg; do before=$last; last=$arg; done
    [ "$before" = -- ] && printf '%s\\n' "${last//$'\\n'/|}" >> "$dir/heard"
    stty raw -echo
    printf '\e[?2004h'
    rule=$(printf '─%.0s' {1..60})
    text= shown= paste=
    draw() {
      if [ -e "$dir/dialog" ]; then
        body="Do you want to create x?\\r\\n ❯ 1. Yes\\r\\n   2. No\\r\\n"
      else
        inside=${text//$'\\n'/\\\\r\\\\n  }
        [ -n "$text" ] && [ -e "$dir/fold" ] && inside=$(cat "$dir/fold")
        [ -z "$text" ] && inside='\\e[2mTry "write a test"\\e[0m'
        body="$rule\\r\\n❯\\u00a0$inside\\r\\n$rule\\r\\n  ? for shortcuts\\r\\n"
      fi
      if [ "$body" != "$shown" ]; then
        shown=$body
        printf '%s' "$text" > "$dir/box"
        printf "\\e[H\\e[2J${body//%/%%}"
      fi
    }
    draw
    while :; do
      while [ -e "$dir/frozen" ]; do sleep 0.05; done
      if IFS= read -r -t 0.05 -N 1 key; then
        case $key in
          $'\\e')
            IFS= read -r -N 5 rest
            case $rest in '[200~') paste=1 ;; '[201~') paste= ;; esac ;;
          $'\\r'|$'\\n')
            if [ -n "$paste" ]; then text+=$'\\n'
            elif [ -e "$dir/dialog" ]; then echo APPROVED >> "$dir/heard"; rm "$dir/dialog"
            elif [ -n "$text" ]; then
              printf '%s\\n' "${text//$'\\n'/|}" >> "$dir/heard"; text=
            fi ;;
          $'\\x15') case $text in *$'\\n'*) text=${text%$'\\n'*}$'\\n' ;; *) text= ;; esac ;;
          $'\\x7f') text=${text%?} ;;
          *) [ -e "$dir/dialog" ] || text+=$key ;;
        esac
        # Draws once there is nothing more to read.
        IFS= read -r -t 0 || draw
      else
        code=$?; [ $code -gt 128 ] || { echo "$code" > "$dir/exited"; exit; }
        draw
      fi
    done
    """)

    File.chmod!(path, 0o755)
    path
  end

  @doc "The messages it has got, in order."
  def heard(dir), do: lines(dir, "heard")

  @doc "How often it has been started."
  def starts(dir), do: length(lines(dir, "starts"))

  @doc "What its input box holds."
  def box(dir) do
    case File.read(Path.join(dir, "box")) do
      {:ok, text} -> text
      _ -> ""
    end
  end

  defp lines(dir, name) do
    case File.read(Path.join(dir, name)) do
      {:ok, text} -> String.split(text, "\n", trim: true)
      _ -> []
    end
  end
end
