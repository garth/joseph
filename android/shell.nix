# The tools that build the Android app: a JDK, Gradle and the Android SDK.
# Enter it with `nix-shell` in this folder, then run `gradle assembleDebug`.
#
# nixpkgs is the revision the flake is locked to, read from ../flake.lock,
# so the server and the app are built from the same package set. The app
# itself is not a flake output: it is built here, with Gradle.
#
# Entering the shell accepts the Android SDK licence on your behalf
# (https://developer.android.com/studio/terms).
#
# `nix-shell --arg emulator true` adds the emulator and a system image, about
# 5 GB more, to try the app without a phone.
{
  emulator ? false,
}:
let
  locked = (builtins.fromJSON (builtins.readFile ../flake.lock)).nodes.nixpkgs.locked;

  pkgs =
    import
      (fetchTarball {
        url = "https://github.com/NixOS/nixpkgs/archive/${locked.rev}.tar.gz";
        sha256 = locked.narHash;
      })
      {
        config = {
          allowUnfree = true;
          android_sdk.accept_license = true;
        };
      };

  # Keep these two in step with compileSdk and buildToolsVersion in
  # app/build.gradle.kts.
  platform = "37.0";
  buildTools = "37.0.0";

  sdk =
    (pkgs.androidenv.composeAndroidPackages {
      platformVersions = [ platform ];
      buildToolsVersions = [ buildTools ];
      includeEmulator = emulator;
      includeNDK = false;
      includeSystemImages = emulator;
      systemImageTypes = [ "google_apis" ];
      abiVersions = [ "x86_64" ];
    }).androidsdk;

  root = "${sdk}/libexec/android-sdk";
in
pkgs.mkShell {
  packages = [
    pkgs.jdk21
    pkgs.gradle_9
    sdk
  ];

  ANDROID_HOME = root;
  ANDROID_SDK_ROOT = root;
  JAVA_HOME = pkgs.jdk21.home;

  # Gradle would otherwise download an aapt2 built for an ordinary Linux,
  # which does not run on NixOS. This is the SDK's own.
  GRADLE_OPTS = "-Dorg.gradle.project.android.aapt2FromMavenOverride=${root}/build-tools/${buildTools}/aapt2";
}
