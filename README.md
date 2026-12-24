# home-media-player

![The launcher](docs/launcher.png)

Turns an **ODROID-HC4** into a TV box that boots straight into a launcher on
HDMI and is driven with the **TV's own remote** over HDMI-CEC:

- **YouTube** – YouTube TV (youtube.com/tv) in Chromium.
- **Media** – browse SATA/USB disks, play videos and music (mpv, with its
  hotkeys and your own `input.conf`), view photos with a slideshow.
- **Internet TV** – live channels from M3U playlists, by list and category;
  by default 37 Mongolian and 942 English-language channels from
  [iptv/](iptv/README.md), downloaded
  from this repository so dead channels can be fixed without updating the box.
- **Network** – play what other devices share over DLNA (Ubuntu's Media
  Sharing, a NAS, Jellyfin/Plex), including their subtitles.
- **Cast from your phone** – the box is a DLNA "Play to" target, and the
  YouTube app's cast button finds it and starts YouTube on it; either one
  turns the TV on and switches it to the box.
- **Power** – standby (the TV remote wakes it), restart or shut down.
- **Follows the TV** – pauses when the TV switches to a channel or another
  input and continues when it switches back; goes to standby when the TV
  turns off and wakes when it comes back on this input.
- **5.1 sound** – multichannel PCM to your TV or AV receiver.
- **Hardware video decoding** (optional, needs a custom kernel) – H.264 and
  HEVC (also 10-bit) on the Amlogic decoder, see
  [Hardware video decoding](#hardware-video-decoding).

It is the successor of [cec2media](https://github.com/hurelhuyag/cec2media)
(Raspberry Pi).

## What you need

- ODROID-HC4 with a microSD card (16 GB+), optionally SATA disks
- A TV with HDMI-CEC enabled (Sony: Bravia Sync, LG: SimpLink, Samsung:
  Anynet+, …); 1080p or 4K. On a 4K TV the menus run at 1080p (the TV
  upscales them) and videos play in the TV's native resolution
- A USB keyboard for the one-time setup, and another computer for SSH

## Setup

### 1. Flash Armbian

Download **Armbian Debian 13 (trixie) Minimal** for the ODROID-HC4 from
<https://www.armbian.com/odroid-hc4/> and write it to the microSD card with
[Armbian Imager](https://imager.armbian.com/), balenaEtcher or `dd`.

The Hardkernel Ubuntu image doesn't work: its 4.9 kernel has no DRM/KMS
graphics and no standard CEC device.

### 2. First boot (hold the button)

The HC4 ships Petitboot in its SPI flash, which can't boot Armbian. For the
first boot:

1. Insert the card, keep the power unplugged.
2. **Hold the small black button on the underside of the board** and plug in
   the power. Release it after ~5 seconds, when the blue LED blinks.
3. Wait 1–3 minutes. The screen shows boot messages, then a login prompt.

### 3. Remove Petitboot (once)

So the box boots by itself after every power cut, without the button:

1. Plug in a USB keyboard and power-cycle **without** the button. The
   Petitboot menu appears.
2. Choose **Exit to shell** and run:

   ```
   cat /proc/mtd
   flash_eraseall /dev/mtd0     # and the same for every other mtdN listed
   reboot
   ```

### 4. First login

From your computer: `ssh root@<ip of the box>` with password `1234`. Armbian
asks for a new root password and to create a user.

### 5. Install

```sh
curl -fsSL https://github.com/hurelhuyag/home-media-player/releases/latest/download/install.sh | sudo bash
```

The installer:

- sets kernel options in `/boot/armbianEnv.txt`: 1080p HDMI, and
  `pcie_aspm=off` so the SATA controller works
- keeps the CPU at its stock 1.908 GHz (`MAX_SPEED` in `/etc/default/cpufrequtils`);
  the 2.0/2.1 GHz overclock steps Armbian allows were unstable on our board
- installs the packages from the latest release and their dependencies
  (Chromium, cage, mpv, …)
- builds the 5.1 HDMI audio modules for the running kernel (DKMS)
- adds a device tree overlay so HDMI recovers when the TV is switched on
  ([kernel/hdmi-ddc-unwedge](kernel/hdmi-ddc-unwedge/README.md))
- asks to reboot

After the reboot the launcher appears on the TV and the box shows up as
**YoutubeTV** in the TV's input / CEC device list.

Options: `--version v0.1.0`, `--no-surround`, `--reboot`, `--local DIR`; pass
them as `... | sudo bash -s -- --reboot`.

## Using it

| Remote         | Launcher / lists | Video / music                     | Photos        |
|----------------|------------------|-----------------------------------|---------------|
| Arrows         | move             | ↑ info bar, ←/→ 10 s, ↓ playlist  | previous/next |
| OK             | open             | pause                             | slideshow     |
| Back / Exit    | back             | close                             | close         |
| Home           | launcher         | launcher                          | launcher      |
| ⏯ / ⏹          |                  | pause / close                     | slideshow     |
| ⏪ ⏩ / ⏮ ⏭      |                  | 30 s / previous, next file        | previous/next |
| Blue / Red     |                  | audio track / subtitles           |               |
| Green / Yellow |                  | stats / subtitles on-off          |               |
| Menu           | next sort order  | track list                        |               |

In YouTube the remote works as in YouTube's own TV app. **Home** always comes
back to the launcher.

In **Internet TV**, OK on a channel starts it; **Channel up/down** (or
⏮ ⏭) switches channels, Back returns to the list. A channel that can't be
played shows its error.

In file lists, **Left** opens the menu on the left (sort by name or date
modified, shuffle, folders first or mixed with files) from anywhere in the
list, and **Right** goes back to the row you were on.

**Following the TV**: when the TV switches to a channel or another input, a
playing video (local or YouTube) pauses, and continues when you select the
box's input again; a video you paused yourself stays paused. When the TV
turns off the box goes to standby: the HDMI output is switched off and the
box keeps running quietly. Turning the TV on (on this input), selecting the
input or pressing any remote key brings it back. **Power → Standby** does the
same from the launcher. **Shut down** really powers off; the remote can't
start the box again, only replugging the power does.

Videos and music resume where you stopped (mpv's `save-position-on-quit`,
saved every 30 s while playing, so also after a crash or power cut).

**How videos play**: videos (local files and Internet TV) play in a
separate mpv that takes over the HDMI output (`home-media-player-mpv.service`,
on virtual console 8). Its decoded frames go straight to the SoC's video
plane, with no GPU work, so even 4K HEVC 10-bit plays smoothly; inside the
app, where Flutter composes every frame on the GPU, the same file managed a
few frames per second. The app keeps running behind it, reads the remote and
passes the keys to mpv over its control socket; the TV may blank briefly when
playback starts and ends. Music plays inside the app, which shows what's
playing. `HMP_DIRECT_PLAYER=no` in `/etc/default/home-media-player` plays
videos inside the app again; the app also falls back to that when the direct
player can't start.

**Network media**: Media → Network lists the DLNA media servers on the
network (on Ubuntu: Settings → Sharing → Media Sharing). Videos, music and
photos open like local files; subtitles the server offers (an `.srt` next to
the video) load with the video.

**Casting from a phone**: the box shows up as *YoutubeTV* (`HMP_CAST_NAME`)
in two ways:

- *Play to* (DLNA renderer): in a DLNA app on the phone (on Android e.g.
  BubbleUPnP, Web Video Caster; some galleries) pick YoutubeTV. The video
  plays in the box's player; the phone can pause, seek and stop it and shows
  the position, and the remote keeps working.
- *YouTube*: the YouTube app's cast button lists YoutubeTV like a smart TV
  (DIAL) even when YouTube isn't open on the box; tapping it starts YouTube
  TV on the box, already linked to the phone.

Either one turns the TV on and switches it to the box first (CEC one touch
play, through cec2uinput's control socket). `HMP_CAST=no` turns both off.
Chromecast (the Cast button of other apps) needs Google's certification and
can't be offered.

Disks: internal SATA disks and USB drives are listed under Media and mounted
when opened. To mount a disk at boot instead, add it to `/etc/fstab` (use
`nofail`) and it shows up there as well.

## Hardware video decoding

By default videos decode in software: 1080p H.264 takes about 1.3 CPU cores
and 1080p HEVC 10-bit barely keeps up (~27 fps). The stock kernel's
decoder driver isn't usable (it hangs inside the kernel).

LibreELEC's Amlogic decoder driver works. It needs three things, none of them
installed by `install.sh` yet:

- Armbian's edge kernel (Linux 7.3) built with LibreELEC's patches:
  [kernel/hwdec-kernel](kernel/hwdec-kernel/README.md), which also has the
  install and rollback steps
- `hmp-hwdec-firmware`: the decoder microcode
- `hmp-hwdec-libs`: FFmpeg and libmpv with the V4L2 request API, see
  [hwdec-libs](hwdec-libs/README.md)

With them the player uses the hardware decoder (`hwdec=v4l2request`) for
H.264, HEVC (8- and 10-bit), VP9 and MPEG-2 (the last two not tested yet),
and software for everything else. A 10 s 1080p H.264 clip then takes 1.75 s
of CPU instead of 26.8 s. Starting, seeking and reaching the end of files all
work reliably. The same kernel carries LibreELEC's HDMI audio patches, which
replace `hmp-hdmi-multichannel-dkms` and may make Dolby/DTS passthrough
possible; audio on this kernel isn't tested yet.

## Configuration

| File | What |
|------|------|
| `/etc/default/home-media-player` | HDMI mode, text size, folder bookmarks, Internet TV playlists, YouTube options |
| `/etc/home-media-player/mpv/mpv.conf` | player options (subtitle/audio language, …) |
| `/etc/home-media-player/mpv/input.conf` | player keys, mpv syntax, on top of mpv's defaults |
| `/etc/home-media-player/mpv/scripts/` | mpv Lua/JS scripts |
| `/etc/default/cec2uinput` | name shown on the TV, CEC device type |

Apply changes with `systemctl restart home-media-player` (or
`cec2uinput`). The player reads its mpv files each time a video starts.
mpv also gets the options from `HMP_MPV_OPTIONS` and `HMP_HWDEC`.

## Troubleshooting

- **"Unsupported signal" or no remote after the TV was turned on**: the
  HDMI link lost the TV's EDID. Check `user_overlays=hdmi-ddc-unwedge` in
  `/boot/armbianEnv.txt`, see [kernel/hdmi-ddc-unwedge](kernel/hdmi-ddc-unwedge/README.md);
  a reboot also clears it.
- **No picture**: the menus run at 1080p (`HMP_OUTPUT_MODE=auto`), videos at
  the TV's preferred mode, 4K on a 4K TV (`HMP_VIDEO_MODE=auto`). Try another
  HDMI port or cable; for 4K check that the port isn't limited by an "HDMI
  2.0 / enhanced" setting, or set `HMP_VIDEO_MODE=ui` to keep videos at 1080p
  too. Logs: `journalctl -u home-media-player`.
- **Remote does nothing**: enable CEC on the TV and look for "YoutubeTV" in its
  device list. `journalctl -u cec2uinput` shows the CEC state; add `-v` to
  `CEC2UINPUT_ARGS` in `/etc/default/cec2uinput` to log every key. Some TVs
  forward more keys with `-t playback`.
- **Only stereo**: check `dkms status` lists `hmp-hdmi-multichannel` as
  installed for your kernel (`uname -r`) and reboot. After a kernel update,
  install the matching `linux-headers-current-meson64` and run
  `dkms autoinstall`. `hdmi-channel-test` (in `tools/`) plays noise on chosen
  channels to check speaker wiring.
- **Dolby/DTS passthrough** isn't possible with Armbian's kernel; mpv
  decodes those formats to multichannel PCM instead. See
  [kernel/passthrough-research](kernel/passthrough-research/README.md). The
  [hwdec kernel](kernel/hwdec-kernel/README.md) has the patches it needs
  (not tested yet).
- **Video plays but the picture is blue or green** (hwdec kernel): set
  `HMP_HWDEC=v4l2request-copy` or `no` in `/etc/default/home-media-player`,
  and report the file's codec (`ffprobe FILE`). 10-bit HEVC did this before
  `hwdec-libs/ffmpeg-no-amlogic-fbc.patch`.
- **SATA disk missing**: `pcie_aspm=off` must be on the kernel command line
  (`cat /proc/cmdline`).

## Uninstall

```sh
sudo apt purge home-media-player cec2uinput hmp-hdmi-multichannel-dkms \
    hmp-hwdec-libs hmp-hwdec-firmware     # the last two only if installed
sudo cp /boot/armbianEnv.txt.before-home-media-player /boot/armbianEnv.txt
sudo systemctl set-default multi-user.target
```

## Development

| Directory | What |
|-----------|------|
| `kiosk/` | Flutter app, run full screen by [cage](https://github.com/cage-kiosk/cage) on tty1 |
| `cec2uinput/` | C daemon: registers on the CEC bus and turns remote presses into keys of a virtual keyboard (uinput); uses `/dev/cec0` directly, no libcec. TV events become keys too: switched away `KEY_PAUSECD`, switched back `KEY_PLAYCD`, TV off `KEY_SCREENSAVER` (not `KEY_SLEEP`/`KEY_POWER`, which logind would act on). A `wake` line on `/run/cec2uinput/control` does one touch play |
| `kernel/hdmi-multichannel/` | DKMS package with the patched sound modules for 5.1 over HDMI |
| `kernel/passthrough-research/` | notes and code from the passthrough attempt |
| `kernel/hwdec-kernel/` | Armbian edge kernel with LibreELEC's decoder and HDMI audio patches |
| `kernel/hdmi-ddc-unwedge/` | device tree overlay: HDMI EDID bus recovery after the TV powers up |
| `kernel/sm1-vdec-experiment/` | notes from the hardware decoders that didn't work |
| `hwdec-libs/` | FFmpeg and libmpv with the V4L2 request API (`hmp-hwdec-libs`) |
| `build/` | packaging and local build scripts |
| `iptv/` | Internet TV channel list the box downloads, and a stream checker |
| `tools/` | `hdmi-channel-test` |

**Releases** are built by GitHub Actions on arm64 runners: push a tag and the
workflow publishes the packages and `install.sh` as a release. The kernel and
`hmp-hwdec-libs` aren't built there yet, only locally.

```sh
git tag v0.1.1 && git push origin v0.1.1
```

**Local builds**: Flutter can't cross-compile Linux apps to arm64, so the kiosk
is compiled over SSH on an arm64 Debian 13 machine (the HC4 works) and packaged
in a Docker image:

```sh
ssh root@HC4 bash -s < build/setup-build-host.sh   # once
BUILD_HOST=root@HC4 build/build.sh                 # -> dist/*.deb
build/deploy.sh root@HC4                           # install them on the box
```

`build/make-surround-test.sh` creates speaker-identification test files in
AC-3, E-AC-3, DTS and 6-channel FLAC.

## License

Apache License 2.0, like cec2media. The patched kernel module sources in
`kernel/` are GPL-2.0, as marked in each file.
