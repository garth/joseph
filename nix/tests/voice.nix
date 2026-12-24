# Checks for services.joseph.dictation.turn and the joseph-voice service.
# The options: the unit and the server's settings are there only when the
# turn model is turned on, and the mode is shadow unless set. The service:
# its features match the fixed values, and with the real model it answers
# a probability for audio, refuses a body that is too long and writes
# nothing of a request. Run with `nix build .#checks.<system>.voice`.
{ nixpkgs, pkgs }:
let
  evaluate =
    extra:
    (nixpkgs.lib.nixosSystem {
      inherit (pkgs.stdenv.hostPlatform) system;
      modules = [
        ../module.nix
        {
          services.joseph = {
            enable = true;
            package = pkgs.hello;
            dictation.enable = true;
          };
          boot.loader.grub.enable = false;
          fileSystems."/" = {
            device = "none";
            fsType = "tmpfs";
          };
          system.stateVersion = "25.05";
        }
        extra
      ];
    }).config;

  off = evaluate { };
  shadow = evaluate { services.joseph.dictation.turn.enable = true; };
  on = evaluate {
    services.joseph.dictation.turn = {
      enable = true;
      mode = "on";
      port = 9999;
    };
  };
  without = evaluate {
    services.joseph.dictation.enable = nixpkgs.lib.mkForce false;
    services.joseph.dictation.turn.enable = true;
  };

  environment = config: config.systemd.services.joseph.environment;
  unit = shadow.systemd.services.joseph-voice.serviceConfig;

  failures = nixpkgs.lib.filter (c: !c.ok) [
    {
      name = "off by default: no unit and no settings";
      ok =
        !(off.systemd.services ? joseph-voice)
        && !(environment off ? JOSEPH_VOICE_URL)
        && !(environment off ? JOSEPH_DICTATION_TURN);
    }
    {
      name = "turned on, the mode is shadow";
      ok =
        (environment shadow).JOSEPH_DICTATION_TURN == "shadow"
        && (environment shadow).JOSEPH_VOICE_URL == "http://127.0.0.1:8784";
    }
    {
      name = "the mode and the port are passed on";
      ok =
        (environment on).JOSEPH_DICTATION_TURN == "on"
        && (environment on).JOSEPH_VOICE_URL == "http://127.0.0.1:9999";
    }
    {
      name = "without dictation there is no unit";
      ok = !(without.systemd.services ? joseph-voice) && !(environment without ? JOSEPH_VOICE_URL);
    }
    {
      name = "the unit is shut in: loopback only, no devices, its own user";
      ok =
        unit.DynamicUser
        && unit.PrivateDevices
        && unit.IPAddressDeny == "any"
        && unit.IPAddressAllow == [ "localhost" ]
        && unit.ProtectSystem == "strict"
        && unit.SupplementaryGroups == [ ];
    }
  ];

  python = pkgs.python3.withPackages (ps: [
    ps.numpy
    ps.onnxruntime
  ]);
  model = shadow.services.joseph.dictation.turn.model;
in
pkgs.runCommand "joseph-voice-check"
  {
    nativeBuildInputs = [
      python
      pkgs.curl
    ];
  }
  ''
    ${
      if failures == [ ] then
        ""
      else
        "echo ${
          nixpkgs.lib.escapeShellArg (nixpkgs.lib.concatMapStringsSep ", " (c: c.name) failures)
        } >&2; exit 1"
    }
    set -eu
    python3 -I ${../voice/joseph_voice.py} --self-test

    python3 -I ${../voice/joseph_voice.py} --model ${model} --port 18784 2> log &
    server=$!
    trap 'kill $server' EXIT
    curl -sf --retry 30 --retry-connrefused --retry-delay 1 http://127.0.0.1:18784/health | grep -q '"ok": true'

    # Two seconds of a tone, then of silence: each gets a probability.
    python3 -I -c '
    import math, struct, sys
    sys.stdout.buffer.write(b"".join(struct.pack("<h", int(8000 * math.sin(i / 6))) for i in range(32000)))
    ' > tone.pcm
    head -c 64000 /dev/zero > silence.pcm
    for sound in tone silence; do
      curl -sf --data-binary @$sound.pcm -H 'content-type: application/octet-stream' \
        http://127.0.0.1:18784/turn > $sound.json
      python3 -I -c '
    import json, sys
    p = json.load(open(sys.argv[1]))["probability"]
    assert isinstance(p, float) and 0.0 <= p <= 1.0, p
    ' $sound.json
    done

    # More than eight seconds is refused, and so is no audio.
    head -c 256002 /dev/zero > long.pcm
    test "$(curl -s -o /dev/null -w '%{http_code}' --data-binary @long.pcm http://127.0.0.1:18784/turn)" = 413
    test "$(curl -s -o /dev/null -w '%{http_code}' --data-binary 'x' http://127.0.0.1:18784/turn)" = 400
    test "$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:18784/other)" = 404

    # Sixteen connections at once, each held by a request that never ends.
    # The seventeenth is closed, and there is room again once they are gone.
    python3 -I -c '
    import socket, time
    def connect():
        s = socket.create_connection(("127.0.0.1", 18784), timeout=5)
        s.sendall(b"GET /health HTTP/1.1\r\nhost: x\r\n")
        return s
    def answered(s):
        try:
            s.sendall(b"\r\n")
            return s.recv(100).startswith(b"HTTP/1.1 200")
        except (ConnectionResetError, BrokenPipeError):
            return False
    held = [connect() for _ in range(16)]
    time.sleep(0.5)
    assert not answered(connect()), "a seventeenth connection was answered"
    assert answered(held[0]), "a held connection was not answered"
    for s in held:
        s.close()
    time.sleep(0.5)
    assert answered(connect()), "no room after the connections closed"
    '

    # The journal gets the line that says it listens and nothing of a request.
    test "$(wc -l < log)" = 1
    grep -q 'joseph-voice listening on 127.0.0.1:18784' log
    touch $out
  ''
