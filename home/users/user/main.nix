{
  config,
  lib,
  pkgs,
  ...
}:
{
  imports = [
    ../../profiles/activity-log.nix
    ../../profiles/agent-desktop.nix
    ../../profiles/agent-guards.nix
    ../../profiles/agent-lid-guard.nix
    ../../profiles/agent-learning.nix
    ../../profiles/agent-skills.nix
    ../../profiles/agent-usage.nix
    ../../profiles/calendar.nix
    ../../profiles/fintrack-sync.nix
    ../../profiles/fleet-triage.nix
    ../../profiles/on-worker.nix
    ../../profiles/ntfy-notifications.nix
    ../../profiles/phone.nix
    ../../profiles/phone-backup.nix
    ../../profiles/python-development.nix
    ../../profiles/shell-log.nix
  ];

  # This user's phone and secrets for the presets imported above.
  fleet = {
    phoneBackup = {
      # KDE Connect's ID for the paired Galaxy S24 (`kdeconnect-cli -l`).
      deviceId = "f25cc0f05fce482c9e7b48507c116e17";
      snapshotHost = "galaxy-s24";
      sopsFile = ./secrets/phone-backup.yaml;
    };
    agentLearning.sopsFile = ./secrets/agent-learning.yaml;
    # Unattended triage of alerts and a daily sweep (docs/fleet-triage.md);
    # `fleet-triage pause` stops it without a switch.
    triage = {
      enable = true;
      sopsFile = ./secrets/agent-learning.yaml;
    };
    calendar = {
      sopsFile = ./secrets/calendar-feeds.yaml;
      privateFeeds = [
        "imperial"
        "primary"
      ];
      publicFeeds.holidays = "https://calendar.google.com/calendar/ical/pl.polish%23holiday%40group.v.calendar.google.com/public/basic.ics";
    };
    ntfy = {
      sopsFile = ./secrets/ntfy.yaml;
      investigate.enable = true;
    };
  };

  workflowPacks.latex.enable = true;

  home.packages =
    with pkgs;
    [
      # This machine's dock and panel policy, called from hyprland.lua.
      (writeShellApplication {
        name = "hypr-display-mode";
        runtimeInputs = [
          gnugrep
          hyprland
          util-linux
        ];
        text = builtins.readFile ../../files/scripts/hypr-display-mode.sh;
      })

      galaxy-buds-client

      # file, and pdftotext, pdfinfo and pdftoppm: agents reach for these to
      # read documents in any repository (hosts/main/checks.nix keeps them).
      file
      poppler-utils
    ]
    # Large GUI apps; CI's lean profile skips them.
    ++ lib.optionals (!config.fleet.skipHeavyPackages) [
      anki
      chromium
    ];

  services.easyeffects = {
    enable = true;
    preset.input = "Buds-Soft-S-Low-Cut";
    extraPresets."Buds-Soft-S-Low-Cut" = builtins.fromJSON (
      builtins.readFile ../../files/easyeffects/Buds-Soft-S-Low-Cut.json
    );
    settings = {
      # Select Easy Effects Source explicitly in calling apps; leave playback
      # and unrelated recording streams on their normal devices.
      EffectsPipelines = {
        processAllInputs = false;
        processAllOutputs = false;
      };
      StreamInputs = {
        useDefaultInputDevice = false;
        # WirePlumber's stable source can activate the Bluetooth microphone
        # from music mode; the underlying hardware source only exists in HFP.
        inputDevice = "bluez_input.78:C1:1D:64:9E:23";
        listenToMic = false;
        listenToMicVolume = 0.2;
      };
      StreamOutputs.useDefaultOutputDevice = true;
    };
  };

}
