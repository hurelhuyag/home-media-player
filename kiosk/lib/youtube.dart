import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'config.dart';

/// Runs Chromium with YouTube TV on top of the kiosk. It is the only child
/// process the kiosk starts; everything else is rendered in-process.
class YouTube extends ChangeNotifier {
  YouTube._();

  static final YouTube instance = YouTube._();

  static const _extensionAssets = ['manifest.json', 'background.js', 'bridge.js', 'page.js', 'hide-cursor.css'];

  static const _startupTime = Duration(seconds: 10);

  Process? _process;
  Timer? _startup;

  /// A launch from a phone (DIAL) and when it was: Chromium can crash while
  /// the TV it just woke restarts the HDMI link, and is then started again
  String? _castQuery;
  DateTime? _castLaunched;
  bool _closing = false;

  bool get isRunning => _process != null;

  /// True while Chromium is launched but probably not on screen yet.
  bool get isStarting => _startup?.isActive ?? false;

  /// Starts YouTube TV; [query] adds launch parameters to its URL (DIAL:
  /// the phone's pairing code)
  Future<void> launch({String? query, bool fromCast = false}) async {
    if (_process != null) return;
    if (fromCast) {
      _castQuery = query;
      _castLaunched = DateTime.now();
    }
    _closing = false;
    final config = Config.instance;
    final url = query == null || query.isEmpty
        ? config.youtubeUrl
        : '${config.youtubeUrl}${config.youtubeUrl.contains('?') ? '&' : '?'}$query';
    final extensionDir = await _prepareExtension(config);
    final args = [
      '--ozone-platform=wayland',
      '--kiosk',
      '--app=$url',
      '--user-agent=${config.youtubeUserAgent}',
      '--user-data-dir=${config.dataDir}/youtube-profile',
      // The HTTP and code caches are rewritten all the time while watching:
      // in RAM (tmpfs), not on the SD card; the profile (sign-in) stays
      '--disk-cache-dir=/tmp/home-media-player/chromium-cache',
      '--disk-cache-size=${100 << 20}',
      '--load-extension=$extensionDir',
      // Chromium 137+ ignores --load-extension unless this feature is off.
      // HardwareMediaKeyHandling: media keys go to the page (page.js) instead
      // of Chromium's own media session handling.
      '--disable-features=DisableLoadExtensionCommandLineSwitch,Translate,MediaRouter,HardwareMediaKeyHandling',
      '--ignore-gpu-blocklist',
      '--enable-gpu-rasterization',
      '--autoplay-policy=no-user-gesture-required',
      '--no-first-run',
      '--no-default-browser-check',
      '--noerrdialogs',
      '--disable-session-crashed-bubble',
      '--hide-crash-restore-bubble',
      '--password-store=basic',
      '--overscroll-history-navigation=0',
      '--check-for-update-interval=31536000',
      ...config.chromiumExtraFlags,
    ];
    debugPrint('youtube: ${config.chromium} ${args.join(' ')}');
    // Not the player's FFmpeg/libmpv (hmp-hwdec-libs)
    final env = Map.of(Platform.environment)..remove('LD_LIBRARY_PATH');
    final process = await Process.start(config.chromium, args, environment: env, includeParentEnvironment: false);
    _process = process;
    _startup = Timer(_startupTime, notifyListeners);
    notifyListeners();
    process.stdout.transform(utf8.decoder).transform(const LineSplitter()).listen((l) => debugPrint('chromium: $l'));
    process.stderr.transform(utf8.decoder).transform(const LineSplitter()).listen((l) => debugPrint('chromium: $l'));
    unawaited(process.exitCode.then((code) {
      debugPrint('youtube: chromium exited with $code');
      _process = null;
      _startup?.cancel();
      notifyListeners();
      final launched = _castLaunched;
      if (!_closing && code != 0 && launched != null && DateTime.now().difference(launched) < const Duration(minutes: 1)) {
        // Crashed during a cast's TV wake-up: once more, once HDMI is back
        debugPrint('youtube: restarting after a crash during the cast');
        _castLaunched = null;
        Timer(const Duration(seconds: 3), () => launch(query: _castQuery));
      }
    }));
  }

  /// Closes Chromium; the future completes once it has exited
  Future<void> close() async {
    final process = _process;
    if (process == null) return;
    _closing = true;
    _castLaunched = null;
    process.kill(ProcessSignal.sigterm);
    // Chromium sometimes hangs on shutdown while a video plays
    Timer(const Duration(seconds: 3), () {
      if (_process == process) process.kill(ProcessSignal.sigkill);
    });
    await process.exitCode;
  }

  /// Copies the bundled extension next to the profile and writes its config,
  /// since content scripts can't read our environment.
  Future<String> _prepareExtension(Config config) async {
    final dir = Directory('${config.dataDir}/youtube-extension');
    await dir.create(recursive: true);
    for (final name in _extensionAssets) {
      final data = await rootBundle.load('assets/chromium-extension/$name');
      await File('${dir.path}/$name').writeAsBytes(data.buffer.asUint8List(), flush: true);
    }
    await File('${dir.path}/config.js').writeAsString(
      'window.__hmpConfig = ${jsonEncode({'forceH264': config.youtubeForceH264})};\n',
      flush: true,
    );
    return dir.path;
  }
}
