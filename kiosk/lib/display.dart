import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'config.dart';
import 'direct_player.dart';
import 'standby.dart';

/// Whether the TV's EDID has been read (on any HDMI connector). Without it
/// the kernel offers fallback modes the TV can't show.
bool hdmiEdidPresent() {
  try {
    for (final e in Directory('/sys/class/drm').listSync()) {
      if (!e.path.contains('-HDMI-A-')) continue;
      final edid = File('${e.path}/edid');
      if (edid.existsSync() && edid.readAsBytesSync().isNotEmpty) return true;
    }
  } on FileSystemException {
    // not on the box
  }
  return false;
}

/// The kiosk's mode from HMP_OUTPUT_MODE: "auto" is 1920x1080 when the TV
/// offers it, else its preferred mode (listed first); empty for none. Same
/// rule as the session script.
String uiMode() {
  final mode = Config.instance.outputMode;
  if (mode != 'auto') return mode;
  try {
    for (final e in Directory('/sys/class/drm').listSync()) {
      if (!e.path.contains('-HDMI-A-')) continue;
      final modes = File('${e.path}/modes').readAsLinesSync();
      if (modes.isEmpty) continue;
      return modes.contains('1920x1080') ? '1920x1080' : modes.first;
    }
  } on FileSystemException {
    // not on the box
  }
  return '';
}

/// Whether the HDMI link is up: connected, with the TV's EDID read
bool hdmiLinkUp() {
  try {
    for (final e in Directory('/sys/class/drm').listSync()) {
      if (!e.path.contains('-HDMI-A-')) continue;
      final status = File('${e.path}/status');
      if (!status.existsSync() || status.readAsStringSync().trim() != 'connected') continue;
      if (File('${e.path}/edid').readAsBytesSync().isNotEmpty) return true;
    }
  } on FileSystemException {
    return true; // not on the box
  }
  return false;
}

/// After waking the TV for a cast: when it was off, the TV and receiver
/// powering up restart the HDMI link 1-2 s later, and a player started just
/// before loses its output (mpv quit, Chromium crashed). Waits up to [drop]
/// for that to happen, then for the link to be back and steady.
Future<void> waitForHdmiSettled({
  Duration drop = const Duration(milliseconds: 2500),
  Duration steady = const Duration(milliseconds: 1500),
  Duration max = const Duration(seconds: 20),
}) async {
  final start = DateTime.now();
  var dropped = false;
  DateTime? upSince;
  while (DateTime.now().difference(start) < max) {
    final now = DateTime.now();
    if (hdmiLinkUp()) {
      upSince ??= now;
      if (dropped ? now.difference(upSince) >= steady : now.difference(start) >= drop) return;
    } else {
      dropped = true;
      upSince = null;
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
  debugPrint('display: HDMI link not back after ${max.inSeconds} s');
}

/// Keeps the kiosk's output at HMP_OUTPUT_MODE. The session script sets it
/// once, but when the TV and receiver restart the HDMI link, cage picks the
/// mode again from whatever was read at that moment: the kiosk came back at
/// 1280x720 that way (the receiver's own modes, while the TV is off).
///
/// Only checked when someone uses the box (a remote key, the player
/// returning): a mode change is a new HDMI signal, and a receiver in standby
/// turns itself on for it.
class DisplayGuard {
  DisplayGuard._();

  static bool _busy = false;

  /// Sets HMP_OUTPUT_MODE again if the output runs another mode
  static Future<void> check() async {
    if (Config.instance.outputMode.isEmpty) return;
    // Not while another program has the display, nor before the TV's modes
    // are known (that could pick a fallback mode by the same name)
    if (_busy || Standby.instance.isActive || DirectPlayer.instance.isActive || !hdmiEdidPresent()) return;
    _busy = true;
    try {
      final mode = uiMode();
      if (mode.isEmpty) return;
      final list = await Process.run('wlr-randr', []);
      String? output;
      for (final line in (list.stdout as String).split('\n')) {
        if (line.isNotEmpty && !line.startsWith(' ')) output = line.split(' ').first;
        if (output == null || !line.contains('current')) continue;
        if (!line.trim().startsWith('$mode ')) {
          debugPrint('display: $output at ${line.trim()}, setting $mode');
          await Process.run('wlr-randr', ['--output', output, '--mode', mode]);
        }
      }
    } on ProcessException catch (e) {
      debugPrint('display: $e');
    } finally {
      _busy = false;
    }
  }
}
