# The Python that runs nix/speech/joseph_speech.py: Piper
# (https://github.com/OHF-Voice/piper1-gpl, GPL-3.0-or-later) without the
# parts the service has no use for. The package as nixpkgs has it brings the tools
# for training a voice, and PyTorch with them, over 4 GB.
{ pkgs }:
let
  piper =
    (pkgs.piper-tts.override {
      withAlignment = false;
      withHTTP = false;
      withJapanese = false;
      withTrain = false;
    }).overridePythonAttrs
      (_: {
        # Its tests cover the training too.
        doCheck = false;
        pythonImportsCheck = [ "piper" ];
      });
in
pkgs.python3.withPackages (_: [ (pkgs.python3Packages.toPythonModule piper) ])
