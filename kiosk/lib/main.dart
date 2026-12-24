import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';

import 'config.dart';
import 'direct_player.dart';
import 'display.dart';
import 'remote.dart';
import 'screens/launcher_screen.dart';
import 'standby.dart';
import 'upnp/dial.dart';
import 'upnp/renderer.dart';
import 'upnp/upnp.dart';
import 'widgets.dart';
import 'youtube.dart';

final navigatorKey = GlobalKey<NavigatorState>();

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  MediaKit.ensureInitialized();

  final config = Config.instance;
  if (config.debugKeys) {
    HardwareKeyboard.instance.addHandler((event) {
      debugPrint('key: ${event.runtimeType} logical=${event.logicalKey.debugName} '
          'physical=${event.physicalKey.debugName}');
      return false;
    });
  }

  // A player left over from a crash or restart would keep the display
  if (DirectPlayer.available) Process.run('systemctl', ['stop', 'home-media-player-mpv.service']);

  GlobalRemoteListener(
    deviceName: config.remoteDeviceName,
    onKeyUp: (code) => DirectPlayer.instance.handleKey(code, false),
    onKeyDown: (code) {
      final standby = Standby.instance;
      final player = DirectPlayer.instance;
      if (player.isActive) {
        switch (code) {
          case GlobalRemoteListener.keyHome:
            player.quit().then((_) => navigatorKey.currentState?.popUntil((r) => r.isFirst));
          case GlobalRemoteListener.keyScreenSaver:
            // The TV turned off: save the position and go to standby
            player.quit().then((_) => standby.enter());
          default:
            player.handleKey(code, true);
        }
        return;
      }
      // Someone is watching: the output mode can be put right again
      if (code != GlobalRemoteListener.keyScreenSaver && code != GlobalRemoteListener.keyPauseCd) {
        unawaited(DisplayGuard.check());
      }
      switch (code) {
        case GlobalRemoteListener.keyScreenSaver:
          standby.enter();
        case GlobalRemoteListener.keyPauseCd:
          break; // the player or YouTube pauses itself
        case GlobalRemoteListener.keyHome when !standby.isActive:
          // HOME always returns to the launcher, even from YouTube
          if (YouTube.instance.isRunning) {
            YouTube.instance.close();
          } else {
            navigatorKey.currentState?.popUntil((r) => r.isFirst);
          }
        default:
          // The TV switching back to us, or any remote key, wakes it up
          standby.exit();
      }
    },
  ).start();

  if (config.cast) {
    UpnpServer(devices: [MediaRenderer(config.castName), DialDevice(config.castName)])
        .start()
        .catchError((Object e) => debugPrint('upnp: $e'));
  }

  runApp(const HomeMediaPlayerApp());
}

class _BackIntent extends Intent {
  const _BackIntent();
}

class _HomeIntent extends Intent {
  const _HomeIntent();
}

class HomeMediaPlayerApp extends StatelessWidget {
  const HomeMediaPlayerApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Home Media Player',
      debugShowCheckedModeBanner: false,
      navigatorKey: navigatorKey,
      theme: ThemeData(
        fontFamily: 'NotoSans',
        colorScheme: ColorScheme.fromSeed(seedColor: Colors.red, brightness: Brightness.dark),
        scaffoldBackgroundColor: Colors.black,
        useMaterial3: true,
      ),
      builder: (context, child) {
        final media = MediaQuery.of(context);
        return MediaQuery(
          data: media.copyWith(textScaler: TextScaler.linear(Config.instance.textScale)),
          child: Shortcuts(
            shortcuts: const {
              SingleActivator(LogicalKeyboardKey.escape): _BackIntent(),
              SingleActivator(LogicalKeyboardKey.goBack): _BackIntent(),
              SingleActivator(LogicalKeyboardKey.backspace): _BackIntent(),
              SingleActivator(LogicalKeyboardKey.home): _HomeIntent(),
            },
            child: Actions(
              actions: {
                _BackIntent: CallbackAction<_BackIntent>(
                  onInvoke: (_) => navigatorKey.currentState?.maybePop(),
                ),
                _HomeIntent: CallbackAction<_HomeIntent>(
                  onInvoke: (_) => navigatorKey.currentState?.popUntil((r) => r.isFirst),
                ),
              },
              child: AutoHidePointer(child: child!),
            ),
          ),
        );
      },
      home: const LauncherScreen(),
    );
  }
}
