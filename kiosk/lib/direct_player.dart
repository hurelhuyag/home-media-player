import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

import 'config.dart';
import 'display.dart';
import 'remote.dart';
import 'screens/player_screen.dart';

/// Plays videos with the [DirectPlayer], or in the app (PlayerScreen) where
/// it isn't installed or can't start.
Future<void> playVideos(BuildContext context, List<PlayItem> items, int index, {bool live = false}) async {
  if (DirectPlayer.available) {
    try {
      await DirectPlayer.instance.play(items, index, live: live);
      return;
    } catch (e) {
      debugPrint('direct player failed, playing in the app: $e');
    }
  }
  if (!context.mounted) return;
  await Navigator.of(context).push(MaterialPageRoute<void>(
    builder: (_) => PlayerScreen(playlist: items, index: index, live: live),
  ));
}

/// Plays videos with a separate mpv that owns the display
/// (home-media-player-mpv.service on VT 8), so decoded frames go straight to
/// the VPU's video plane. Inside the app, libmpv's frames pass through the
/// GPU twice (into a texture, then Flutter's window, then cage's output);
/// 4K HEVC stuttered at a few fps that way and plays smoothly here.
///
/// The app keeps running in the background: [GlobalRemoteListener] still
/// reads the remote, and its keys come here and go to mpv over its JSON IPC
/// socket, where mpv.conf/input.conf apply as before.
class DirectPlayer {
  DirectPlayer._();

  static final DirectPlayer instance = DirectPlayer._();

  static const _unit = 'home-media-player-mpv.service';
  static const _socketPath = '/run/home-media-player-mpv/mpv.sock';

  /// Whether the service is installed and not turned off (HMP_DIRECT_PLAYER)
  static bool get available =>
      Config.instance.directPlayer && File('/lib/systemd/system/$_unit').existsSync();

  Socket? _socket;
  Completer<void>? _done;
  int _requestId = 0;
  final _pending = <int, Completer<Object?>>{};
  Timer? _saveTimer;
  Timer? _displayWatch;

  List<PlayItem> _items = const [];
  bool _live = false;
  int _channel = 0;
  bool _paused = false;
  bool _pausedForTv = false;
  bool _started = false;

  /// Changes (playing, paused, another file, stopped) for whoever reports the
  /// state elsewhere: the DLNA renderer tells the phone
  final changes = ValueNotifier<int>(0);

  void _changed() => changes.value++;

  /// While a video plays: remote keys go to [handleKey]
  bool get isActive => _done != null;

  bool get isPaused => _paused;

  /// The file or stream playing now
  String? get currentUri => isActive && _started && _channel < _items.length ? _items[_channel].uri : null;

  /// Plays [items] from [index] and returns when mpv has exited. Throws when
  /// the player can't be started, so the caller can fall back to the in-app
  /// player.
  Future<void> play(List<PlayItem> items, int index, {bool live = false}) async {
    await start(items, index, live: live);
    await _done?.future;
  }

  /// Like [play], but returns once playback has started
  Future<void> start(List<PlayItem> items, int index, {bool live = false}) async {
    if (isActive) return;
    _done = Completer<void>();
    _items = items;
    _live = live;
    _channel = index;
    _paused = _pausedForTv = _started = false;
    try {
      final start = await Process.run('systemctl', ['start', _unit]);
      if (start.exitCode != 0) throw Exception('systemctl start: ${(start.stderr as String).trim()}');
      await _connect();
      await _setUp(index);
    } catch (e) {
      debugPrint('direct player: $e');
      await _stopService();
      _finish();
      rethrow;
    }
    _watchDisplay();
    _changed();
  }

  /// mpv sets the HDMI mode when it starts and never again. When the TV and
  /// receiver restart the link (waking up for a cast) the EDID can be missing
  /// at that moment: mpv then runs a fallback mode ("unsupported signal").
  /// When the EDID comes back after it was gone, mpv starts again where it
  /// was, and picks the right mode.
  void _watchDisplay() {
    var lost = !hdmiEdidPresent();
    _displayWatch?.cancel();
    _displayWatch = Timer.periodic(const Duration(seconds: 2), (_) async {
      final present = hdmiEdidPresent();
      if (!present) {
        lost = true;
        return;
      }
      if (!lost || !isActive) return;
      lost = false;
      debugPrint('direct player: HDMI link restarted, starting mpv again');
      final (items, index, live) = (_items, _channel, _live);
      await quit();
      try {
        await start(items, index, live: live);
      } catch (e) {
        debugPrint('direct player: restart: $e');
      }
    });
  }

  /// Plays [item] instead of what plays now (a phone sending another video)
  Future<void> replace(PlayItem item) async {
    if (!isActive) return start([item], 0);
    _items = [item];
    _live = false;
    _channel = 0;
    _started = false;
    await _command(['loadfile', item.uri, 'replace', -1, _fileOptions(item)]);
    await _command(['set_property', 'pause', false]);
    _changed();
  }

  Future<void> setPaused(bool paused) async {
    if (isActive) await _command(['set_property', 'pause', paused]);
  }

  /// To [seconds] from the start
  Future<void> seek(double seconds) async {
    if (isActive) await _command(['seek', seconds, 'absolute']);
  }

  Future<void> setVolume(int percent) async {
    if (isActive) await _command(['set_property', 'volume', percent]);
  }

  Future<void> setMute(bool mute) async {
    if (isActive) await _command(['set_property', 'mute', mute]);
  }

  /// Position and length in seconds, null when unknown
  Future<(double?, double?)> position() async {
    if (!isActive || !_started) return (null, null);
    Future<double?> number(String name) async {
      try {
        return (await _command(['get_property', name]) as num?)?.toDouble();
      } catch (_) {
        return null;
      }
    }

    return (await number('time-pos'), await number('duration'));
  }

  /// Ends playback; mpv writes the resume position (save-position-on-quit)
  Future<void> quit() async {
    if (!isActive) return;
    try {
      await _command(['quit']);
    } catch (_) {
      await _stopService();
    }
    await _done?.future;
  }

  /// A remote key while a video plays; [down] false for its release
  void handleKey(int code, bool down) {
    if (!isActive) return;
    switch (code) {
      case _keyEsc || _keyBack || _keyStop:
        if (down) quit();
      case GlobalRemoteListener.keyPauseCd:
        // The TV switched to another source: pause, and resume on its return
        if (down && !_paused) {
          _pausedForTv = true;
          _send(['set_property', 'pause', true]);
        }
      case GlobalRemoteListener.keyPlayCd:
        if (down && _pausedForTv) {
          _pausedForTv = false;
          _send(['set_property', 'pause', false]);
        }
      case _keyPageUp || _keyNext when _live:
        if (down) _tune(_channel + 1);
      case _keyPageDown || _keyPrevious when _live:
        if (down) _tune(_channel - 1);
      default:
        // mpv repeats a held key itself between keydown and keyup
        final name = _mpvKeys[code];
        if (name != null) _send([down ? 'keydown' : 'keyup', name]);
    }
  }

  Future<void> _connect() async {
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (true) {
      try {
        final socket = await Socket.connect(InternetAddress(_socketPath, type: InternetAddressType.unix), 0);
        _socket = socket;
        socket.cast<List<int>>().transform(utf8.decoder).transform(const LineSplitter()).listen(
              _onMessage,
              onDone: _finish,
              onError: (Object e) => _finish(),
            );
        return;
      } on SocketException {
        if (DateTime.now().isAfter(deadline)) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
  }

  Future<void> _setUp(int index) async {
    final config = Config.instance;
    await _command(['observe_property', 1, 'idle-active']);
    await _command(['observe_property', 2, 'pause']);
    await _command(['observe_property', 3, 'playlist-pos']);
    await _command(['set_property', 'hwdec', config.hwdec]);
    for (final o in config.mpvOptions.entries) {
      await _command(['set_property', o.key, o.value]);
    }
    if (_live) {
      // A live stream has no position to come back to
      await _command(['set_property', 'resume-playback', false]);
      await _command(['set_property', 'save-position-on-quit', false]);
      await _tune(index);
      return;
    }
    await _command(['set_property', 'watch-later-dir', '${config.dataDir}/watch_later']);
    await _command(['set_property', 'resume-playback', true]);
    for (final item in _items) {
      await _command(['loadfile', item.uri, 'append', -1, _fileOptions(item)]);
    }
    await _command(['playlist-play-index', index]);
    // Also after a crash or power cut, not only on quit
    _saveTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      if (!_paused) _send(['write-watch-later-config']);
    });
  }

  /// Live TV: one channel at a time, so a broken channel shows its error
  /// instead of mpv moving on to the next one in a playlist
  Future<void> _tune(int index) async {
    _channel = index % _items.length;
    final item = _items[_channel];
    final options = _options({
      'force-media-title': [item.title],
      'user-agent': [?item.httpHeaders?['User-Agent']],
      'referrer': [?item.httpHeaders?['Referer']],
    });
    await _command(['loadfile', item.uri, 'replace', -1, options]);
    _send(['show-text', item.title, 3000]);
  }

  /// A file's own options: external subtitles load with it (so the usual
  /// track selection covers them), and casts neither resume nor save a
  /// position (a per-file resume-playback=no doesn't stop resuming, an
  /// explicit start does)
  static String _fileOptions(PlayItem item) => _options({
        'sub-files-append': item.subtitles,
        if (!item.resume) 'start': ['0'],
        if (!item.resume) 'save-position-on-quit': ['no'],
      });

  /// loadfile's per-file options; a key repeats for each of its values.
  /// %length% quotes values with commas (User-Agents) or colons (URLs).
  static String _options(Map<String, List<String>> options) => [
        for (final MapEntry(:key, :value) in options.entries)
          for (final v in value) '$key=%${utf8.encode(v).length}%$v',
      ].join(',');

  void _onMessage(String line) {
    final Map<String, dynamic> msg;
    try {
      msg = jsonDecode(line) as Map<String, dynamic>;
    } on FormatException {
      return;
    }
    final id = msg['request_id'];
    if (id is int && id != 0) {
      final pending = _pending.remove(id);
      if (msg['error'] == 'success') {
        pending?.complete(msg['data']);
      } else {
        pending?.completeError(Exception('mpv: ${msg['error']}'));
      }
      return;
    }
    switch (msg['event']) {
      case 'property-change' when msg['name'] == 'pause':
        _paused = msg['data'] == true;
        _changed();
      case 'property-change' when msg['name'] == 'playlist-pos' && !_live:
        final pos = msg['data'];
        if (pos is int && pos >= 0) _channel = pos;
      case 'property-change' when msg['name'] == 'idle-active':
        if (msg['data'] == true && _started && !_live) {
          // The last file has ended: back to the list
          debugPrint('direct player: playlist ended, quitting');
          _send(['quit']);
        }
      case 'file-loaded':
        _started = true;
        _changed();
      case 'end-file':
        debugPrint('direct player: end of file: ${msg['reason']}${msg['file_error'] != null ? ' (${msg['file_error']})' : ''}');
        if (_live && msg['reason'] == 'error') _send(['show-text', "Can't play ${_items[_channel].title}", 5000]);
    }
  }

  Future<Object?> _command(List<Object> command) {
    final socket = _socket;
    if (socket == null) return Future.error(StateError('mpv is not running'));
    final id = ++_requestId;
    final completer = _pending[id] = Completer<Object?>();
    socket.writeln(jsonEncode({'command': command, 'request_id': id}));
    return completer.future.timeout(const Duration(seconds: 10), onTimeout: () {
      _pending.remove(id);
      throw TimeoutException('mpv: ${command.first}');
    });
  }

  /// A command whose answer nobody waits for
  void _send(List<Object> command) => unawaited(_command(command).catchError((Object e) {
        debugPrint('direct player: $e');
        return null;
      }));

  Future<void> _stopService() async {
    await Process.run('systemctl', ['stop', _unit]);
  }

  /// mpv has exited (or never started): the service stops and switches back
  /// to the app's VT
  void _finish() {
    _saveTimer?.cancel();
    _saveTimer = null;
    _displayWatch?.cancel();
    _displayWatch = null;
    _socket?.destroy();
    _socket = null;
    for (final p in _pending.values) {
      if (!p.isCompleted) p.completeError(StateError('mpv exited'));
    }
    _pending.clear();
    final done = _done;
    _done = null;
    _started = false;
    if (done != null && !done.isCompleted) done.complete();
    _changed();
    // The kiosk is on screen again (after the service has switched back)
    Timer(const Duration(seconds: 3), DisplayGuard.check);
  }

  // Linux key codes (input-event-codes.h) of what cec2uinput sends
  static const _keyEsc = 1, _keyBack = 158, _keyStop = 166;
  static const _keyPageUp = 104, _keyPageDown = 109, _keyNext = 163, _keyPrevious = 165;

  /// Linux key code → mpv key name, for input.conf
  static const _mpvKeys = <int, String>{
    103: 'UP',
    108: 'DOWN',
    105: 'LEFT',
    106: 'RIGHT',
    28: 'ENTER',
    96: 'KP_ENTER',
    57: 'SPACE',
    14: 'BS',
    139: 'MENU',
    164: 'PLAYPAUSE',
    168: 'REWIND',
    208: 'FORWARD',
    163: 'NEXT',
    165: 'PREV',
    104: 'PGUP',
    109: 'PGDWN',
    113: 'MUTE',
    114: 'VOLUME_DOWN',
    115: 'VOLUME_UP',
    23: 'i',
    36: 'j',
    52: '.',
    11: '0',
    2: '1',
    3: '2',
    4: '3',
    5: '4',
    6: '5',
    7: '6',
    8: '7',
    9: '8',
    10: '9',
    59: 'F1',
    60: 'F2',
    61: 'F3',
    62: 'F4',
    63: 'F5',
    64: 'F6',
    65: 'F7',
    66: 'F8',
    67: 'F9',
    68: 'F10',
    87: 'F11',
    88: 'F12',
  };
}
