defmodule Joseph.Auth.QR do
  @moduledoc """
  Draws a QR code in a terminal.

  Two rows of the code share one line of text, using half-block
  characters. The colours are set outright, black on white, so the code
  reads the same on a dark terminal as on a light one.
  """

  @quiet 2

  @doc "The lines of text that draw `text` as a QR code."
  def lines(text) do
    rows =
      text
      |> EQRCode.encode()
      |> Map.fetch!(:matrix)
      |> Tuple.to_list()
      |> Enum.map(&Tuple.to_list/1)

    width = length(hd(rows)) + 2 * @quiet
    blank = List.duplicate(0, width)
    side = List.duplicate(0, @quiet)

    padded =
      List.duplicate(blank, @quiet) ++
        Enum.map(rows, &(side ++ &1 ++ side)) ++ List.duplicate(blank, @quiet)

    padded
    |> Enum.chunk_every(2, 2, [blank])
    |> Enum.map(fn [upper, lower] ->
      cells = upper |> Enum.zip(lower) |> Enum.map_join(&cell/1)
      "\e[30;47m" <> cells <> "\e[0m"
    end)
  end

  # Black is the foreground, so a block is a dark module.
  defp cell({1, 1}), do: "█"
  defp cell({1, _}), do: "▀"
  defp cell({_, 1}), do: "▄"
  defp cell({_, _}), do: " "
end
