import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:xml/xml.dart';

import 'media.dart';

/// A DLNA (UPnP AV) media server on the network: Ubuntu's Media Sharing
/// (Rygel), minidlna, Jellyfin, Plex, a NAS, ...
class MediaServer {
  const MediaServer({required this.name, required this.host, required this.controlUrl});

  final String name;
  final String host;

  /// The ContentDirectory service's control URL, where Browse requests go
  final Uri controlUrl;
}

/// A folder (container) or a file (item) of a [MediaServer]
class DlnaEntry {
  const DlnaEntry({
    required this.id,
    required this.title,
    required this.kind,
    this.url,
    this.subtitles = const [],
    this.childCount,
    this.size,
    this.duration,
  });

  final String id;
  final String title;

  /// directory for containers; video, audio, image or other for items
  final MediaKind kind;

  /// The item's original file (items only)
  final String? url;

  /// External subtitle files the server offers for it (an .srt next to the
  /// video, usually)
  final List<String> subtitles;
  final int? childCount;
  final int? size;
  final String? duration;

  bool get isFolder => kind == MediaKind.directory;
}

const _ssdpAddress = '239.255.255.250';
const _ssdpPort = 1900;
const _contentDirectory = 'urn:schemas-upnp-org:service:ContentDirectory:1';
const _upnpNs = 'urn:schemas-upnp-org:device-1-0';
const _didlNs = 'urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/';
const _dcNs = 'http://purl.org/dc/elements/1.1/';
const _upnpMetaNs = 'urn:schemas-upnp-org:metadata-1-0/upnp/';
const _pvNs = 'http://www.pv.com/pvns/';
const _secNs = 'http://www.sec.co.kr/';
const _subtitleTypes = ['text/srt', 'text/x-srt', 'application/x-subrip', 'text/vtt', 'text/x-ass', 'application/x-ass', 'text/smi'];

/// Finds media servers with SSDP: a multicast M-SEARCH, then each answering
/// device's description for its name and ContentDirectory service.
Future<List<MediaServer>> discoverMediaServers({Duration wait = const Duration(seconds: 3)}) async {
  final locations = <String>{};
  final socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
  try {
    socket.multicastHops = 2;
    socket.listen((event) {
      if (event != RawSocketEvent.read) return;
      final packet = socket.receive();
      if (packet == null) return;
      for (final line in latin1.decode(packet.data, allowInvalid: true).split('\r\n')) {
        final i = line.indexOf(':');
        if (i > 0 && line.substring(0, i).trim().toLowerCase() == 'location') {
          locations.add(line.substring(i + 1).trim());
        }
      }
    });
    // Some servers only answer for the device type, others for the service
    for (final st in ['urn:schemas-upnp-org:device:MediaServer:1', _contentDirectory]) {
      final msg = 'M-SEARCH * HTTP/1.1\r\n'
          'HOST: $_ssdpAddress:$_ssdpPort\r\n'
          'MAN: "ssdp:discover"\r\n'
          'MX: 2\r\n'
          'ST: $st\r\n\r\n';
      // twice: UDP can get lost
      for (var n = 0; n < 2; n++) {
        socket.send(latin1.encode(msg), InternetAddress(_ssdpAddress), _ssdpPort);
      }
    }
    await Future<void>.delayed(wait);
  } finally {
    socket.close();
  }

  final servers = await Future.wait(locations.map(_describe));
  final found = <String, MediaServer>{};
  for (final s in servers) {
    if (s != null) found['${s.controlUrl}'] = s;
  }
  return found.values.toList()..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
}

/// Reads a device description; null when it has no ContentDirectory
Future<MediaServer?> _describe(String location) async {
  try {
    final uri = Uri.parse(location);
    final doc = XmlDocument.parse(await _get(uri));
    final device = doc.findAllElements('device', namespaceUri: _upnpNs).firstOrNull;
    if (device == null) return null;
    // URLBase is deprecated but still sent by some old servers
    final base = Uri.parse(doc.findAllElements('URLBase', namespaceUri: _upnpNs).firstOrNull?.innerText.trim() ?? location);
    for (final service in doc.findAllElements('service', namespaceUri: _upnpNs)) {
      if (!(service.getElement('serviceType', namespaceUri: _upnpNs)?.innerText ?? '').contains('ContentDirectory')) continue;
      final control = service.getElement('controlURL', namespaceUri: _upnpNs)?.innerText.trim();
      if (control == null || control.isEmpty) continue;
      return MediaServer(
        name: device.getElement('friendlyName', namespaceUri: _upnpNs)?.innerText.trim() ?? uri.host,
        host: uri.host,
        controlUrl: base.resolve(control),
      );
    }
  } catch (e) {
    debugPrint('dlna: $location: $e');
  }
  return null;
}

/// The children of a container ("0" is the root), all pages of them
Future<List<DlnaEntry>> browse(MediaServer server, String objectId) async {
  final entries = <DlnaEntry>[];
  const page = 200;
  for (var start = 0;; start += page) {
    final body = '<?xml version="1.0" encoding="utf-8"?>'
        '<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" '
        's:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body>'
        '<u:Browse xmlns:u="$_contentDirectory">'
        '<ObjectID>${_escape(objectId)}</ObjectID>'
        '<BrowseFlag>BrowseDirectChildren</BrowseFlag>'
        '<Filter>*</Filter>'
        '<StartingIndex>$start</StartingIndex>'
        '<RequestedCount>$page</RequestedCount>'
        '<SortCriteria></SortCriteria>'
        '</u:Browse></s:Body></s:Envelope>';
    final response = XmlDocument.parse(await _post(server.controlUrl, body, '"$_contentDirectory#Browse"'));
    // The DIDL-Lite listing comes as escaped text inside <Result>
    final result = response.findAllElements('Result').firstOrNull?.innerText ?? '';
    final returned = int.tryParse(response.findAllElements('NumberReturned').firstOrNull?.innerText ?? '') ?? 0;
    final total = int.tryParse(response.findAllElements('TotalMatches').firstOrNull?.innerText ?? '') ?? 0;
    if (result.isNotEmpty) entries.addAll(parseDidl(result));
    if (returned == 0 || start + returned >= total) break;
  }
  return entries;
}

/// The entries of a DIDL-Lite listing (Browse's Result, or a sender's
/// metadata for the renderer)
List<DlnaEntry> parseDidl(String didl) {
  final entries = <DlnaEntry>[];
  final doc = XmlDocument.parse(didl);
  for (final e in doc.rootElement.childElements) {
    final id = e.getAttribute('id');
    if (id == null) continue;
    final title = e.getElement('title', namespaceUri: _dcNs)?.innerText.trim() ?? id;
    final cls = e.getElement('class', namespaceUri: _upnpMetaNs)?.innerText.trim() ?? '';
    // Containers can carry a <res> too (Rygel: a playlist of their contents)
    if (e.name.local == 'container') {
      entries.add(DlnaEntry(
        id: id,
        title: title,
        kind: MediaKind.directory,
        childCount: int.tryParse(e.getAttribute('childCount') ?? ''),
      ));
      continue;
    }
    if (e.name.local != 'item') continue;
    final kind = cls.startsWith('object.item.videoItem')
        ? MediaKind.video
        : cls.startsWith('object.item.audioItem')
            ? MediaKind.audio
            : cls.startsWith('object.item.imageItem')
                ? MediaKind.image
                : MediaKind.other;
    // Servers list the original first, then versions they transcode and
    // thumbnails: take the first of the item's own type
    final type = switch (kind) {
      MediaKind.video => 'video/',
      MediaKind.audio => 'audio/',
      MediaKind.image => 'image/',
      _ => '',
    };
    XmlElement? res;
    for (final r in e.findElements('res', namespaceUri: _didlNs)) {
      final info = (r.getAttribute('protocolInfo') ?? '').split(':');
      if (info.isNotEmpty && info[0] != 'http-get') continue;
      if (info.length > 2 && !info[2].startsWith(type)) continue;
      res = r;
      break;
    }
    // Subtitles come three ways: Rygel's pv:subtitleFileUri on the <res>,
    // Samsung's sec:CaptionInfoEx (minidlna, Serviio, ...), or a <res> of
    // their own with a subtitle type
    final subtitles = <String>{
      ?res?.getAttribute('subtitleFileUri', namespaceUri: _pvNs),
      for (final c in e.childElements)
        if (c.name.namespaceUri == _secNs && c.name.local.startsWith('CaptionInfo')) c.innerText.trim(),
      for (final r in e.findElements('res', namespaceUri: _didlNs))
        if (_subtitleTypes.any((t) => (r.getAttribute('protocolInfo') ?? '').contains(':$t:'))) r.innerText.trim(),
    }..removeWhere((s) => s.isEmpty);
    entries.add(DlnaEntry(
      id: id,
      title: title,
      kind: kind,
      url: res?.innerText.trim(),
      subtitles: subtitles.toList(),
      size: int.tryParse(res?.getAttribute('size') ?? ''),
      duration: res?.getAttribute('duration'),
    ));
  }
  return entries;
}

Future<String> _get(Uri uri) => _request('GET', uri);

Future<String> _post(Uri uri, String body, String soapAction) =>
    _request('POST', uri, body: body, headers: {'Content-Type': 'text/xml; charset="utf-8"', 'SOAPACTION': soapAction});

Future<String> _request(String method, Uri uri, {String? body, Map<String, String> headers = const {}}) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
  try {
    final request = await client.openUrl(method, uri);
    headers.forEach(request.headers.set);
    if (body != null) request.add(utf8.encode(body));
    final response = await request.close().timeout(const Duration(seconds: 15));
    final text = await response.transform(utf8.decoder).join();
    if (response.statusCode != HttpStatus.ok) throw HttpException('HTTP ${response.statusCode}', uri: uri);
    return text;
  } finally {
    client.close();
  }
}

String _escape(String s) =>
    s.replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;').replaceAll('"', '&quot;');
