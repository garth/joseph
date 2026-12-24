# Checks for services.joseph.speech and the joseph-speech service. The
# options: the unit and the server's settings are there only when speech is
# turned on, with or without dictation, and the default voice stays when
# another is added. The service: with the real voice it answers a WAV file
# for a piece of text, refuses text that is too long and a voice it does
# not have, and writes nothing of a request.
# Run with `nix build .#checks.<system>.speech`.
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
  on = evaluate { services.joseph.speech.enable = true; };
  changed = evaluate {
    services.joseph.dictation.enable = true;
    services.joseph.dictation.gpu = true;
    services.joseph.speech = {
      enable = true;
      port = 9999;
      voice = "other";
      voices.other = {
        model = ./speech.nix;
        config = ./speech.nix;
      };
    };
  };
  unknown = evaluate {
    services.joseph.speech = {
      enable = true;
      voice = "nobody";
    };
  };
  misnamed = evaluate {
    services.joseph.speech = {
      enable = true;
      voices."a,b" = {
        model = ./speech.nix;
        config = ./speech.nix;
      };
    };
  };

  environment = config: config.systemd.services.joseph.environment;
  unitOf = config: config.systemd.services.joseph-speech.serviceConfig;
  failed = config: map (a: a.message) (nixpkgs.lib.filter (a: !a.assertion) config.assertions);
  shutIn =
    unit:
    unit.DynamicUser
    && unit.PrivateDevices
    && unit.DeviceAllow == [ ]
    && unit.IPAddressDeny == "any"
    && unit.IPAddressAllow == [ "localhost" ]
    && unit.ProtectSystem == "strict"
    && unit.ProtectHome
    && unit.CapabilityBoundingSet == ""
    && unit.SupplementaryGroups == [ ];

  failures = nixpkgs.lib.filter (c: !c.ok) [
    {
      name = "off by default: no unit and no settings";
      ok =
        !(off.systemd.services ? joseph-speech)
        && !(environment off ? JOSEPH_SPEECH_URL)
        && !(environment off ? JOSEPH_SPEECH_VOICES);
    }
    {
      name = "turned on without dictation, the server is given the voice";
      ok =
        (environment on).JOSEPH_SPEECH_URL == "http://127.0.0.1:8785"
        && (environment on).JOSEPH_SPEECH_VOICES == "northern_english_male"
        && (environment on).JOSEPH_SPEECH_VOICE == "northern_english_male"
        && !(on.systemd.services ? joseph-whisper)
        && failed on == [ ];
    }
    {
      name = "a voice is added beside the default one and can be the first choice";
      ok =
        (environment changed).JOSEPH_SPEECH_URL == "http://127.0.0.1:9999"
        && (environment changed).JOSEPH_SPEECH_VOICES == "northern_english_male,other"
        && (environment changed).JOSEPH_SPEECH_VOICE == "other"
        && failed changed == [ ];
    }
    {
      name = "a voice that is not installed is refused, and so is a name with a comma";
      ok = nixpkgs.lib.length (failed unknown) == 1 && nixpkgs.lib.length (failed misnamed) == 1;
    }
    {
      name = "the unit is shut in, and dictation's use of the GPU does not open it";
      ok = shutIn (unitOf on) && shutIn (unitOf changed);
    }
  ];

  python = import ../speech/python.nix { inherit pkgs; };
  voice = on.services.joseph.speech.voices.northern_english_male;
in
pkgs.runCommand "joseph-speech-check"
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
    python3 -I ${../speech/joseph_speech.py} --self-test

    ln -s ${voice.model} voice.onnx
    ln -s ${voice.config} voice.onnx.json
    python3 -I ${../speech/joseph_speech.py} --voice northern_english_male=$PWD/voice.onnx --port 18785 2> log &
    server=$!
    trap 'kill $server' EXIT
    curl -sf --retry 60 --retry-connrefused --retry-delay 1 http://127.0.0.1:18785/health | grep -q '"ok": true'
    speak=http://127.0.0.1:18785/speak?voice=northern_english_male

    # A sentence is a second or more of sound that is not silence, and what
    # would be raw phonemes to Piper is read as text.
    for text in 'The build passed, and nothing needs doing.' '[[ a ]] list[[0]] is empty.'; do
      curl -sf --data-binary "$text" "$speak" > spoken.wav
      python3 -I -c '
    import array, wave
    with wave.open("spoken.wav") as sound:
        assert (sound.getnchannels(), sound.getsampwidth(), sound.getframerate()) == (1, 2, 22050)
        samples = array.array("h", sound.readframes(sound.getnframes()))
    assert len(samples) > 22050, len(samples)
    assert max(samples) > 5000, max(samples)
    '
    done

    status() { curl -s -o /dev/null -w '%{http_code}' "$@"; }
    head -c 1001 /dev/zero | tr '\0' a > long.txt
    head -c 4001 /dev/zero | tr '\0' a > longer.txt
    test "$(status --data-binary @long.txt "$speak")" = 413
    test "$(status --data-binary @longer.txt "$speak")" = 413
    test "$(status --data-binary "" "$speak")" = 400
    printf '\xff\xfe' > bytes
    test "$(status --data-binary @bytes "$speak")" = 400
    test "$(status --data-binary hello 'http://127.0.0.1:18785/speak?voice=../../etc/passwd')" = 404
    test "$(status --data-binary hello http://127.0.0.1:18785/speak)" = 404
    test "$(status http://127.0.0.1:18785/info)" = 404
    test "$(status --data-binary hello http://127.0.0.1:18785/other)" = 404

    # Sixteen connections at once, each held by a request that never ends.
    # The seventeenth is closed, and there is room again once they are gone.
    python3 -I -c '
    import socket, time
    def connect():
        s = socket.create_connection(("127.0.0.1", 18785), timeout=5)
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
    grep -q 'joseph-speech listening on 127.0.0.1:18785' log
    touch $out
  ''
