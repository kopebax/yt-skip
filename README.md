# yt-skip

<p align="center"><img src="assets/logo.png" alt="yt-skip logo" width="220"></p>

[![CI](https://github.com/kopebax/yt-skip/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/kopebax/yt-skip/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/github/license/kopebax/yt-skip?color=blue)](LICENSE)
[![Haskell](https://img.shields.io/badge/Haskell-GHC%209.6-5e5086?logo=haskell&logoColor=white)](#development)
[![Platform: Linux](https://img.shields.io/badge/platform-Linux-555?logo=linux&logoColor=white)](#installation)
[![Android TV over ADB](https://img.shields.io/badge/Android%20TV-ADB-3ddc84?logo=android&logoColor=white)](#how-it-works)

Presses **Skip** for you when the YouTube app on Android TV shows an ad.

yt-skip runs on a Linux machine in the same network and talks to the TV over ADB. When the "Skip" or "Next" button appears, it presses OK on the remote. It turns the volume down while an ad lasts and records viewing time and ad counts in a local SQLite database. Nothing is installed on the TV.

It does not block ads: ads that cannot be skipped still play, only quieter.

## Compatibility

Buttons are recognised by their position, shape and colour on the screen, not by their text. The positions were measured on one setup:

- a Sharp Android TV with a 1920×1080 screen
- the YouTube app in **Polish** ("Pomiń" = Skip, "Dalej" = Next)

Labels in other languages have different widths, so the buttons may sit elsewhere. Other languages and TV models are untested. Start with a [dry run](#usage), and see [Calibration](#calibration) if buttons are missed.

## Requirements

- Linux with systemd, x86_64 for the ready-made program (other machines can [build it](#development))
- `adb` (Arch: `android-tools`, Debian/Ubuntu: `adb`)
- a TV with ADB debugging over the network enabled

## Installation

Run this as the regular user that will own the ADB key, with your TV's address in place of `192.0.2.10`:

```bash
git clone https://github.com/kopebax/yt-skip.git
cd yt-skip
adb connect 192.0.2.10:5555     # choose "Always allow" on the TV
./install.sh 192.0.2.10
```

`install.sh` downloads the latest release into `bin/` (unless `bin/yt-skip` is already there) and uses `sudo` to write `/etc/systemd/system/yt-skip.service` and `/etc/default/yt-skip`, then starts the service. The service runs from the cloned directory, so keep it in place.

To change the TV address, edit `TV=` in `/etc/default/yt-skip` and restart the service.

To uninstall:

```bash
sudo systemctl disable --now yt-skip
sudo rm -r /etc/systemd/system/yt-skip.service /etc/default/yt-skip /var/lib/yt-skip
sudo systemctl daemon-reload
```

## Usage

```bash
./yt-skip start | stop | restart | status | log
```

A dry run only logs what it recognises. It never presses a button or changes the volume. Stop the service first:

```bash
./yt-skip stop
bin/yt-skip --tv 192.0.2.10 --dry
```

## How it works

```
logcat (new player session) ──► up to 3 screenshots ──► ad? ─ yes ─► screenshot every ~2 s ──► OK
                                                         └─── no ──► back to listening
```

Continuous screen capture makes the TV drop video frames, so yt-skip mostly just listens. YouTube creates a new media session whenever it switches between a video and an ad, and that shows up in logcat. Only then does yt-skip take a few screenshots, cropped on the TV to the strip that holds the controls.

**Recognising an ad**

- The countdown is a yellow ring. A button is a white pill with dark text.
- An ad is confirmed by two screenshots with the countdown, or by one with the countdown and one with a button.
- Within 4 s of the previous ad, one countdown or two sightings of a button are enough.
- Otherwise a button alone is not enough, because pressing OK during a video pauses it.
- Some ads open a side panel that shifts the controls to the left. Both positions are checked, and once an ad is confirmed the whole strip is searched.

**Pressing OK**

- Only while YouTube is in the foreground and playing, at most 3 times per ad.
- If OK pauses playback, yt-skip resumes it and leaves that session alone.

**Volume**

- During a confirmed ad the volume drops to 4 on the TV's 0–100 scale, and it returns to the previous level when the video resumes.
- A mute or level you set with the remote during an ad is kept.
- The previous level is saved to disk, so it is also restored after a crash or restart.
- An ad is given up after 25 s without visible controls, and after 90 s in any case.

## Calibration

Positions and colour thresholds are constants in [`src/YtSkip/Vision.hs`](src/YtSkip/Vision.hs), timings in [`src/YtSkip/Skipper.hs`](src/YtSkip/Skipper.hs) and the ad volume in [`src/YtSkip/Sound.hs`](src/YtSkip/Sound.hs). Rebuild after a change. The most useful ones:

| Constant | Meaning |
| --- | --- |
| `buttons` | horizontal range of each button, at half resolution |
| `ring` | bounds of the countdown ring, at half resolution |
| `shifts` | horizontal offsets of the controls to check |
| `adVolume` | volume during ads |
| `maxPresses` | OK presses per ad |
| `maxBlind`, `maxAd` | time limits for giving up on an ad |

Captures of suspected ads help to find the right values. The service keeps them in `/var/lib/yt-skip/frames`: the last 60 strips (`.ppm`) and the last 10 full screens (`.png`) of ads whose controls were not found. A dry run started by hand uses `~/.local/state/yt-skip` instead.

A change to the button design in the YouTube app may require new values.

## Statistics and privacy

Everything stays on your machine. The service stores its data in `/var/lib/yt-skip/stats.db`:

| Table | Contents |
| --- | --- |
| `usage` | seconds in the foreground and seconds playing, per hour and app (all apps, not only YouTube) |
| `ads` | start time, duration, result (`skipped` or `played`) and whether the ad was turned down |

Video titles are not recorded, but the screenshots in `frames` show what was on the screen.

ADB gives full control over the TV. Enable network debugging only on a network you trust.

## Troubleshooting

- **The volume does not change.** yt-skip sends volume keys, because the tested TV ignores `cmd audio adj-mute` and `cmd media_session volume --set` even though they report success. The volume must be controlled by the TV itself.
- **The picture stutters briefly at the start of a video.** Each screenshot costs about 30 video frames on the tested TV.
- **Why not `uiautomator`?** YouTube draws its own interface, so the accessibility tree is empty.

## Development

yt-skip is written in Haskell. Build it with GHC 9.6 and cabal 3.10 (for example from [GHCup](https://www.haskell.org/ghcup/)):

```bash
cabal build
cabal install --installdir=bin --install-method=copy --overwrite-policy=always   # into bin/, where the service looks
```

The tests need neither a TV nor `adb`:

```bash
cabal test
```

`scripts/build-release.sh` builds the release archive in Docker.

## Disclaimer

This is an independent project, not affiliated with or endorsed by Google or YouTube. YouTube and Android TV are trademarks of Google LLC. Check that your use complies with the YouTube Terms of Service.

## License

[MIT](LICENSE)
