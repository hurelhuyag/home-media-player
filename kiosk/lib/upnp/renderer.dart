import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../cec.dart';
import '../direct_player.dart';
import '../display.dart';
import '../dlna.dart';
import '../screens/player_screen.dart';
import '../standby.dart';
import '../youtube.dart';
import 'upnp.dart';

const _avt = 'urn:schemas-upnp-org:service:AVTransport:1';
const _rcs = 'urn:schemas-upnp-org:service:RenderingControl:1';
const _cm = 'urn:schemas-upnp-org:service:ConnectionManager:1';

/// What we accept, for senders that check (all of it, mpv plays nearly
/// anything)
const _sinkProtocols = 'http-get:*:video/mp4:*,http-get:*:video/x-matroska:*,http-get:*:video/x-msvideo:*,'
    'http-get:*:video/mpeg:*,http-get:*:video/mp2t:*,http-get:*:video/webm:*,http-get:*:video/quicktime:*,'
    'http-get:*:video/x-flv:*,http-get:*:video/3gpp:*,http-get:*:application/vnd.apple.mpegurl:*,'
    'http-get:*:application/x-mpegurl:*,http-get:*:audio/mpeg:*,http-get:*:audio/mp4:*,http-get:*:audio/aac:*,'
    'http-get:*:audio/flac:*,http-get:*:audio/x-flac:*,http-get:*:audio/wav:*,http-get:*:audio/ogg:*,'
    'http-get:*:image/jpeg:*,http-get:*:image/png:*,http-get:*:*:*';

/// The box as a DLNA "Play to" target (MediaRenderer): a phone or PC sends a
/// video's address, and it plays in the [DirectPlayer] like everything else.
/// The TV is woken and switched to the box first (CEC one touch play).
class MediaRenderer extends UpnpDevice {
  MediaRenderer(this.name) {
    _avtEvents = EventSubscriptions(() => lastChangePropertySet(_avtLastChange()));
    _rcsEvents = EventSubscriptions(() => lastChangePropertySet(_rcsLastChange()));
    _cmEvents = EventSubscriptions(() => '<?xml version="1.0" encoding="utf-8"?>'
        '<e:propertyset xmlns:e="urn:schemas-upnp-org:event-1-0">'
        '<e:property><SourceProtocolInfo></SourceProtocolInfo></e:property>'
        '<e:property><SinkProtocolInfo>$_sinkProtocols</SinkProtocolInfo></e:property>'
        '<e:property><CurrentConnectionIDs>0</CurrentConnectionIDs></e:property></e:propertyset>');
    DirectPlayer.instance.changes.addListener(_onPlayerChange);
  }

  final String name;

  late final EventSubscriptions _avtEvents;
  late final EventSubscriptions _rcsEvents;
  late final EventSubscriptions _cmEvents;

  /// What the sender set (SetAVTransportURI)
  String? _uri;
  String _metadata = '';
  PlayItem? _item;

  /// Between Play and the player having started the file
  bool _starting = false;
  int _volume = 100;
  bool _mute = false;
  String _lastState = '';

  @override
  String get uuid => deviceUuid(1);

  @override
  String get deviceType => 'urn:schemas-upnp-org:device:MediaRenderer:1';

  @override
  List<String> get serviceTypes => [_avt, _rcs, _cm];

  @override
  String get path => '/dlna';

  static final _services = {
    'avt': _avTransport,
    'rcs': _renderingControl,
    'cm': _connectionManager,
  };

  @override
  String description(UpnpServer server) => '<?xml version="1.0" encoding="utf-8"?>'
      '<root xmlns="urn:schemas-upnp-org:device-1-0" xmlns:dlna="urn:schemas-dlna-org:device-1-0">'
      '<specVersion><major>1</major><minor>0</minor></specVersion><device>'
      '<deviceType>$deviceType</deviceType><friendlyName>${xmlEscape(name)}</friendlyName>'
      '<manufacturer>Home Media Player</manufacturer><manufacturerURL>https://github.com/hurelhuyag/home-media-player</manufacturerURL>'
      '<modelName>Home Media Player</modelName><modelNumber>1</modelNumber><UDN>uuid:$uuid</UDN>'
      '<dlna:X_DLNADOC>DMR-1.50</dlna:X_DLNADOC>'
      '<serviceList>${_services.values.map((s) => s.serviceEntry(path)).join()}</serviceList>'
      '</device></root>';

  @override
  Future<void> handle(HttpRequest request, UpnpServer server) async {
    // "$path/<service>/<scpd.xml|control|event>"
    final parts = request.uri.path.substring(path.length + 1).split('/');
    final service = parts.length == 2 ? _services[parts[0]] : null;
    if (service == null) {
      request.response.statusCode = HttpStatus.notFound;
      await request.response.close();
      return;
    }
    switch (parts[1]) {
      case 'scpd.xml':
        await reply(request, service.scpd());
      case 'event':
        await {'avt': _avtEvents, 'rcs': _rcsEvents, 'cm': _cmEvents}[parts[0]]!.handle(request);
      case 'control':
        final action = await SoapAction.read(request);
        debugPrint('renderer: ${action.name}${action.name.startsWith('Get') ? '' : ' ${action.args}'}');
        await _control(request, service.type, action);
      default:
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
    }
  }

  Future<void> _control(HttpRequest request, String type, SoapAction action) async {
    final player = DirectPlayer.instance;
    final out = <String, Object?>{};
    switch (action.name) {
      // ---- AVTransport
      case 'SetAVTransportURI':
        _uri = action.args['CurrentURI'];
        _metadata = action.args['CurrentURIMetaData'] ?? '';
        _item = _itemFor(_uri!, _metadata);
        // Already playing something of ours: switch right away, like a TV
        if (player.isActive && _isOurs) await player.replace(_item!);
        _avtEvents.notify();
      case 'SetNextAVTransportURI':
        break; // no gapless queue
      case 'Play':
        // Answered right away: waking the TV can take a while, the sender
        // sees TRANSITIONING meanwhile
        unawaited(_play());
      case 'Pause':
        await player.setPaused(true);
      case 'Stop':
        if (_isOurs || _starting) await player.quit();
      case 'Seek':
        final seconds = _parseTime(action.args['Target'] ?? '');
        if (seconds == null) return soapError(request, 710, 'Seek mode not supported');
        await player.seek(seconds);
      case 'Next' || 'Previous':
        return soapError(request, 701, 'Transition not available');
      case 'GetTransportInfo':
        out.addAll({'CurrentTransportState': _state(), 'CurrentTransportStatus': 'OK', 'CurrentSpeed': '1'});
      case 'GetPositionInfo':
        final (pos, dur) = _isOurs ? await player.position() : (null, null);
        out.addAll({
          'Track': _uri == null ? 0 : 1,
          'TrackDuration': _formatTime(dur),
          'TrackMetaData': _metadata,
          'TrackURI': _uri ?? '',
          'RelTime': _formatTime(pos),
          'AbsTime': _formatTime(pos),
          'RelCount': 2147483647,
          'AbsCount': 2147483647,
        });
      case 'GetMediaInfo':
        final (_, dur) = _isOurs ? await player.position() : (null, null);
        out.addAll({
          'NrTracks': _uri == null ? 0 : 1,
          'MediaDuration': _formatTime(dur),
          'CurrentURI': _uri ?? '',
          'CurrentURIMetaData': _metadata,
          'NextURI': '',
          'NextURIMetaData': '',
          'PlayMedium': 'NETWORK',
          'RecordMedium': 'NOT_IMPLEMENTED',
          'WriteStatus': 'NOT_IMPLEMENTED',
        });
      case 'GetDeviceCapabilities':
        out.addAll({'PlayMedia': 'NETWORK', 'RecMedia': 'NOT_IMPLEMENTED', 'RecQualityModes': 'NOT_IMPLEMENTED'});
      case 'GetTransportSettings':
        out.addAll({'PlayMode': 'NORMAL', 'RecQualityMode': 'NOT_IMPLEMENTED'});
      case 'GetCurrentTransportActions':
        out['Actions'] = _actions();
      // ---- RenderingControl
      case 'GetVolume':
        out['CurrentVolume'] = _volume;
      case 'SetVolume':
        _volume = (int.tryParse(action.args['DesiredVolume'] ?? '') ?? _volume).clamp(0, 100);
        await player.setVolume(_volume);
        _rcsEvents.notify();
      case 'GetMute':
        out['CurrentMute'] = _mute ? 1 : 0;
      case 'SetMute':
        _mute = const ['1', 'true'].contains(action.args['DesiredMute']);
        await player.setMute(_mute);
        _rcsEvents.notify();
      case 'ListPresets':
        out['CurrentPresetNameList'] = 'FactoryDefaults';
      case 'SelectPreset':
        break;
      // ---- ConnectionManager
      case 'GetProtocolInfo':
        out.addAll({'Source': '', 'Sink': _sinkProtocols});
      case 'GetCurrentConnectionIDs':
        out['ConnectionIDs'] = '0';
      case 'GetCurrentConnectionInfo':
        out.addAll({
          'RcsID': 0,
          'AVTransportID': 0,
          'ProtocolInfo': '',
          'PeerConnectionManager': '',
          'PeerConnectionID': -1,
          'Direction': 'Input',
          'Status': 'OK',
        });
      default:
        return soapError(request, 401, 'Invalid Action');
    }
    await soapReply(request, type, action.name, out);
  }

  Future<void> _play() async {
    final player = DirectPlayer.instance;
    final item = _item;
    if (item == null) return;
    if (player.isActive && _isOurs) {
      await player.setPaused(false);
      return;
    }
    // Turn the TV on and to us, out of standby, away from YouTube
    _starting = true;
    _avtEvents.notify();
    await YouTube.instance.close();
    if (!player.isActive && await wakeTv()) await waitForHdmiSettled();
    await Standby.instance.exit();
    try {
      if (player.isActive) {
        await player.replace(item);
      } else {
        await player.start([item], 0);
      }
    } catch (e) {
      debugPrint('renderer: play: $e');
    } finally {
      _starting = false;
      _avtEvents.notify();
    }
  }

  /// Whether the player plays what the sender set
  bool get _isOurs => _uri != null && DirectPlayer.instance.currentUri == _uri;

  String _state() {
    if (_starting) return 'TRANSITIONING';
    if (_uri == null) return 'NO_MEDIA_PRESENT';
    if (!_isOurs) return 'STOPPED';
    return DirectPlayer.instance.isPaused ? 'PAUSED_PLAYBACK' : 'PLAYING';
  }

  String _actions() => switch (_state()) {
        'PLAYING' => 'Pause,Stop,Seek',
        'PAUSED_PLAYBACK' => 'Play,Stop,Seek',
        'STOPPED' => 'Play',
        _ => '',
      };

  void _onPlayerChange() {
    final state = _state();
    if (state == _lastState) return;
    _lastState = state;
    _avtEvents.notify();
  }

  String _avtLastChange() => '<Event xmlns="urn:schemas-upnp-org:metadata-1-0/AVT/"><InstanceID val="0">'
      '<TransportState val="${_state()}"/>'
      '<TransportStatus val="OK"/>'
      '<CurrentTransportActions val="${_actions()}"/>'
      '<NumberOfTracks val="${_uri == null ? 0 : 1}"/>'
      '<AVTransportURI val="${xmlEscape(_uri ?? '')}"/>'
      '<CurrentTrackURI val="${xmlEscape(_uri ?? '')}"/>'
      '<AVTransportURIMetaData val="${xmlEscape(_metadata)}"/>'
      '<CurrentTrackMetaData val="${xmlEscape(_metadata)}"/>'
      '</InstanceID></Event>';

  String _rcsLastChange() => '<Event xmlns="urn:schemas-upnp-org:metadata-1-0/RCS/"><InstanceID val="0">'
      '<Volume channel="Master" val="$_volume"/><Mute channel="Master" val="${_mute ? 1 : 0}"/>'
      '</InstanceID></Event>';

  /// The title and subtitles from the sender's DIDL-Lite metadata
  static PlayItem _itemFor(String uri, String metadata) {
    var title = Uri.tryParse(uri)?.pathSegments.lastOrNull ?? uri;
    var subtitles = const <String>[];
    if (metadata.isNotEmpty) {
      try {
        final entry = parseDidl(metadata).firstOrNull;
        if (entry != null) {
          title = entry.title;
          subtitles = entry.subtitles;
        }
      } catch (e) {
        debugPrint('renderer: metadata: $e');
      }
    }
    return PlayItem(uri: uri, title: title, subtitles: subtitles, resume: false);
  }

  /// "H:MM:SS" (also with fractions); null for others like "NOT_IMPLEMENTED"
  static double? _parseTime(String t) {
    final m = RegExp(r'^(\d+):(\d\d):(\d\d(?:\.\d+)?)$').firstMatch(t.trim());
    if (m == null) return null;
    return int.parse(m[1]!) * 3600 + int.parse(m[2]!) * 60 + double.parse(m[3]!);
  }

  static String _formatTime(double? seconds) {
    if (seconds == null || seconds.isNaN) return '0:00:00';
    final s = seconds.floor();
    return '${s ~/ 3600}:${(s ~/ 60 % 60).toString().padLeft(2, '0')}:${(s % 60).toString().padLeft(2, '0')}';
  }
}

const _avTransport = UpnpService(
  type: _avt,
  id: 'urn:upnp-org:serviceId:AVTransport',
  name: 'avt',
  actions: {
    'SetAVTransportURI': [
      ('InstanceID', true, 'A_ARG_TYPE_InstanceID'),
      ('CurrentURI', true, 'AVTransportURI'),
      ('CurrentURIMetaData', true, 'AVTransportURIMetaData'),
    ],
    'SetNextAVTransportURI': [
      ('InstanceID', true, 'A_ARG_TYPE_InstanceID'),
      ('NextURI', true, 'NextAVTransportURI'),
      ('NextURIMetaData', true, 'NextAVTransportURIMetaData'),
    ],
    'GetMediaInfo': [
      ('InstanceID', true, 'A_ARG_TYPE_InstanceID'),
      ('NrTracks', false, 'NumberOfTracks'),
      ('MediaDuration', false, 'CurrentMediaDuration'),
      ('CurrentURI', false, 'AVTransportURI'),
      ('CurrentURIMetaData', false, 'AVTransportURIMetaData'),
      ('NextURI', false, 'NextAVTransportURI'),
      ('NextURIMetaData', false, 'NextAVTransportURIMetaData'),
      ('PlayMedium', false, 'PlaybackStorageMedium'),
      ('RecordMedium', false, 'RecordStorageMedium'),
      ('WriteStatus', false, 'RecordMediumWriteStatus'),
    ],
    'GetTransportInfo': [
      ('InstanceID', true, 'A_ARG_TYPE_InstanceID'),
      ('CurrentTransportState', false, 'TransportState'),
      ('CurrentTransportStatus', false, 'TransportStatus'),
      ('CurrentSpeed', false, 'TransportPlaySpeed'),
    ],
    'GetPositionInfo': [
      ('InstanceID', true, 'A_ARG_TYPE_InstanceID'),
      ('Track', false, 'CurrentTrack'),
      ('TrackDuration', false, 'CurrentTrackDuration'),
      ('TrackMetaData', false, 'CurrentTrackMetaData'),
      ('TrackURI', false, 'CurrentTrackURI'),
      ('RelTime', false, 'RelativeTimePosition'),
      ('AbsTime', false, 'AbsoluteTimePosition'),
      ('RelCount', false, 'RelativeCounterPosition'),
      ('AbsCount', false, 'AbsoluteCounterPosition'),
    ],
    'GetDeviceCapabilities': [
      ('InstanceID', true, 'A_ARG_TYPE_InstanceID'),
      ('PlayMedia', false, 'PossiblePlaybackStorageMedia'),
      ('RecMedia', false, 'PossibleRecordStorageMedia'),
      ('RecQualityModes', false, 'PossibleRecordQualityModes'),
    ],
    'GetTransportSettings': [
      ('InstanceID', true, 'A_ARG_TYPE_InstanceID'),
      ('PlayMode', false, 'CurrentPlayMode'),
      ('RecQualityMode', false, 'CurrentRecordQualityMode'),
    ],
    'Stop': [('InstanceID', true, 'A_ARG_TYPE_InstanceID')],
    'Play': [('InstanceID', true, 'A_ARG_TYPE_InstanceID'), ('Speed', true, 'TransportPlaySpeed')],
    'Pause': [('InstanceID', true, 'A_ARG_TYPE_InstanceID')],
    'Seek': [
      ('InstanceID', true, 'A_ARG_TYPE_InstanceID'),
      ('Unit', true, 'A_ARG_TYPE_SeekMode'),
      ('Target', true, 'A_ARG_TYPE_SeekTarget'),
    ],
    'Next': [('InstanceID', true, 'A_ARG_TYPE_InstanceID')],
    'Previous': [('InstanceID', true, 'A_ARG_TYPE_InstanceID')],
    'GetCurrentTransportActions': [
      ('InstanceID', true, 'A_ARG_TYPE_InstanceID'),
      ('Actions', false, 'CurrentTransportActions'),
    ],
  },
  variables: {
    'TransportState': ('string', false),
    'TransportStatus': ('string', false),
    'PlaybackStorageMedium': ('string', false),
    'RecordStorageMedium': ('string', false),
    'PossiblePlaybackStorageMedia': ('string', false),
    'PossibleRecordStorageMedia': ('string', false),
    'CurrentPlayMode': ('string', false),
    'TransportPlaySpeed': ('string', false),
    'RecordMediumWriteStatus': ('string', false),
    'CurrentRecordQualityMode': ('string', false),
    'PossibleRecordQualityModes': ('string', false),
    'NumberOfTracks': ('ui4', false),
    'CurrentTrack': ('ui4', false),
    'CurrentTrackDuration': ('string', false),
    'CurrentMediaDuration': ('string', false),
    'CurrentTrackMetaData': ('string', false),
    'CurrentTrackURI': ('string', false),
    'AVTransportURI': ('string', false),
    'AVTransportURIMetaData': ('string', false),
    'NextAVTransportURI': ('string', false),
    'NextAVTransportURIMetaData': ('string', false),
    'RelativeTimePosition': ('string', false),
    'AbsoluteTimePosition': ('string', false),
    'RelativeCounterPosition': ('i4', false),
    'AbsoluteCounterPosition': ('i4', false),
    'CurrentTransportActions': ('string', false),
    'LastChange': ('string', true),
    'A_ARG_TYPE_SeekMode': ('string', false),
    'A_ARG_TYPE_SeekTarget': ('string', false),
    'A_ARG_TYPE_InstanceID': ('ui4', false),
  },
);

const _renderingControl = UpnpService(
  type: _rcs,
  id: 'urn:upnp-org:serviceId:RenderingControl',
  name: 'rcs',
  actions: {
    'ListPresets': [('InstanceID', true, 'A_ARG_TYPE_InstanceID'), ('CurrentPresetNameList', false, 'PresetNameList')],
    'SelectPreset': [('InstanceID', true, 'A_ARG_TYPE_InstanceID'), ('PresetName', true, 'A_ARG_TYPE_PresetName')],
    'GetMute': [
      ('InstanceID', true, 'A_ARG_TYPE_InstanceID'),
      ('Channel', true, 'A_ARG_TYPE_Channel'),
      ('CurrentMute', false, 'Mute'),
    ],
    'SetMute': [
      ('InstanceID', true, 'A_ARG_TYPE_InstanceID'),
      ('Channel', true, 'A_ARG_TYPE_Channel'),
      ('DesiredMute', true, 'Mute'),
    ],
    'GetVolume': [
      ('InstanceID', true, 'A_ARG_TYPE_InstanceID'),
      ('Channel', true, 'A_ARG_TYPE_Channel'),
      ('CurrentVolume', false, 'Volume'),
    ],
    'SetVolume': [
      ('InstanceID', true, 'A_ARG_TYPE_InstanceID'),
      ('Channel', true, 'A_ARG_TYPE_Channel'),
      ('DesiredVolume', true, 'Volume'),
    ],
  },
  variables: {
    'PresetNameList': ('string', false),
    'Mute': ('boolean', false),
    'Volume': ('ui2', false),
    'LastChange': ('string', true),
    'A_ARG_TYPE_Channel': ('string', false),
    'A_ARG_TYPE_InstanceID': ('ui4', false),
    'A_ARG_TYPE_PresetName': ('string', false),
  },
);

const _connectionManager = UpnpService(
  type: _cm,
  id: 'urn:upnp-org:serviceId:ConnectionManager',
  name: 'cm',
  actions: {
    'GetProtocolInfo': [('Source', false, 'SourceProtocolInfo'), ('Sink', false, 'SinkProtocolInfo')],
    'GetCurrentConnectionIDs': [('ConnectionIDs', false, 'CurrentConnectionIDs')],
    'GetCurrentConnectionInfo': [
      ('ConnectionID', true, 'A_ARG_TYPE_ConnectionID'),
      ('RcsID', false, 'A_ARG_TYPE_RcsID'),
      ('AVTransportID', false, 'A_ARG_TYPE_AVTransportID'),
      ('ProtocolInfo', false, 'A_ARG_TYPE_ProtocolInfo'),
      ('PeerConnectionManager', false, 'A_ARG_TYPE_ConnectionManager'),
      ('PeerConnectionID', false, 'A_ARG_TYPE_ConnectionID'),
      ('Direction', false, 'A_ARG_TYPE_Direction'),
      ('Status', false, 'A_ARG_TYPE_ConnectionStatus'),
    ],
  },
  variables: {
    'SourceProtocolInfo': ('string', true),
    'SinkProtocolInfo': ('string', true),
    'CurrentConnectionIDs': ('string', true),
    'A_ARG_TYPE_ConnectionStatus': ('string', false),
    'A_ARG_TYPE_ConnectionManager': ('string', false),
    'A_ARG_TYPE_Direction': ('string', false),
    'A_ARG_TYPE_ProtocolInfo': ('string', false),
    'A_ARG_TYPE_ConnectionID': ('i4', false),
    'A_ARG_TYPE_AVTransportID': ('i4', false),
    'A_ARG_TYPE_RcsID': ('i4', false),
  },
);
