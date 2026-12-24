defmodule Joseph.Auth.QRTest do
  use ExUnit.Case, async: true

  alias Joseph.Auth.QR

  # assets/test/login_scan_dom.test.mjs shows this code to the login page's
  # scanner in browsers, so it must stay the one `joseph login` would draw.
  # The link in it is made up.
  @fixture Path.expand("../../assets/test/fixtures/login_qr.txt", __DIR__)
  @link "https://joseph.test/login/link/MadeUpTokenForTheTests-0123456789_abcdefghi"

  test "the code the scanner is tested with is drawn as joseph login draws it" do
    assert File.read!(@fixture) == Enum.map_join(QR.lines(@link), &(&1 <> "\n"))
  end
end
