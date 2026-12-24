import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

/// Asks cec2uinput to wake the TV and switch it to the box (CEC one touch
/// play), over its control socket; it repeats that while waking the TV
/// restarts the HDMI link. False when it couldn't.
Future<bool> wakeTv() async {
  try {
    final socket = await Socket.connect(InternetAddress('/run/cec2uinput/control', type: InternetAddressType.unix), 0)
        .timeout(const Duration(seconds: 2));
    socket.write('wake\n');
    await socket.flush();
    final reply = await socket.cast<List<int>>().transform(utf8.decoder).join().timeout(const Duration(seconds: 2));
    socket.destroy();
    // "pending": no CEC address right now, it wakes the TV once it has one
    final accepted = const ['ok', 'pending'].contains(reply.trim());
    if (!accepted) debugPrint('cec: wake: ${reply.trim()}');
    return accepted;
  } catch (e) {
    debugPrint('cec: wake: $e');
    return false;
  }
}
