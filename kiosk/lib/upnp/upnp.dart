import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:xml/xml.dart';

/// A UPnP root device served by [UpnpServer]: the DLNA renderer, DIAL.
abstract class UpnpDevice {
  /// Without the "uuid:" prefix
  String get uuid;

  String get deviceType;

  List<String> get serviceTypes;

  /// Prefix of all its URLs, e.g. "/dlna"; the description is
  /// "$path/description.xml"
  String get path;

  /// The device description document
  String description(UpnpServer server);

  /// Extra headers on the description (DIAL's Application-URL)
  Map<String, String> descriptionHeaders(UpnpServer server) => const {};

  /// Requests below [path], except the description
  Future<void> handle(HttpRequest request, UpnpServer server);
}

const _ssdpAddress = '239.255.255.250';
const _ssdpPort = 1900;
const serverHeader = 'Linux UPnP/1.0 HomeMediaPlayer/1.0';

/// SSDP discovery (answers M-SEARCH, sends NOTIFY alive) and the HTTP server
/// for the devices' descriptions, control and events.
class UpnpServer {
  UpnpServer({required this.devices, this.port = 49595});

  final List<UpnpDevice> devices;
  final int port;

  /// This box's address on the LAN, for the URLs we hand out
  String host = '127.0.0.1';

  String get baseUrl => 'http://$host:$port';

  HttpServer? _http;
  RawDatagramSocket? _ssdp;
  Timer? _alive;
  final _random = Random();

  Future<void> start() async {
    host = await _lanAddress() ?? host;
    final http = _http = await HttpServer.bind(InternetAddress.anyIPv4, port);
    http.listen(_onRequest);
    final ssdp = _ssdp = await RawDatagramSocket.bind(InternetAddress.anyIPv4, _ssdpPort, reuseAddress: true, reusePort: true);
    ssdp.joinMulticast(InternetAddress(_ssdpAddress));
    ssdp.listen(_onSsdp);
    _advertise();
    // Announcements expire (max-age); the address can change (DHCP)
    _alive = Timer.periodic(const Duration(minutes: 10), (_) async {
      host = await _lanAddress() ?? host;
      _advertise();
    });
    debugPrint('upnp: $baseUrl, ${devices.map((d) => d.deviceType).join(', ')}');
  }

  Future<void> stop() async {
    _alive?.cancel();
    _ssdp?.close();
    await _http?.close(force: true);
  }

  static Future<String?> _lanAddress() async {
    final interfaces = await NetworkInterface.list(type: InternetAddressType.IPv4);
    for (final i in interfaces) {
      for (final a in i.addresses) {
        if (!a.isLoopback && !a.isLinkLocal) return a.address;
      }
    }
    return null;
  }

  String location(UpnpDevice d) => '$baseUrl${d.path}/description.xml';

  /// (NT/ST, USN) pairs a device announces
  static List<(String, String)> _targets(UpnpDevice d) => [
        ('upnp:rootdevice', 'uuid:${d.uuid}::upnp:rootdevice'),
        ('uuid:${d.uuid}', 'uuid:${d.uuid}'),
        (d.deviceType, 'uuid:${d.uuid}::${d.deviceType}'),
        for (final s in d.serviceTypes) (s, 'uuid:${d.uuid}::$s'),
      ];

  void _advertise() {
    for (final d in devices) {
      for (final (nt, usn) in _targets(d)) {
        _send('NOTIFY * HTTP/1.1\r\n'
            'HOST: $_ssdpAddress:$_ssdpPort\r\n'
            'CACHE-CONTROL: max-age=1800\r\n'
            'LOCATION: ${location(d)}\r\n'
            'NT: $nt\r\n'
            'NTS: ssdp:alive\r\n'
            'SERVER: $serverHeader\r\n'
            'USN: $usn\r\n\r\n', InternetAddress(_ssdpAddress), _ssdpPort);
      }
    }
  }

  void _onSsdp(RawSocketEvent event) {
    if (event != RawSocketEvent.read) return;
    final datagram = _ssdp?.receive();
    if (datagram == null) return;
    final text = latin1.decode(datagram.data, allowInvalid: true);
    if (!text.startsWith('M-SEARCH')) return;
    final headers = <String, String>{};
    for (final line in text.split('\r\n').skip(1)) {
      final i = line.indexOf(':');
      if (i > 0) headers[line.substring(0, i).trim().toLowerCase()] = line.substring(i + 1).trim();
    }
    final st = headers['st'];
    if (st == null) return;
    // Answer within MX seconds, spread out so devices don't all reply at once
    final mx = (int.tryParse(headers['mx'] ?? '') ?? 1).clamp(1, 3);
    for (final d in devices) {
      for (final (nt, usn) in _targets(d)) {
        if (st != 'ssdp:all' && st != nt) continue;
        Timer(Duration(milliseconds: _random.nextInt(mx * 500)), () {
          _send('HTTP/1.1 200 OK\r\n'
              'CACHE-CONTROL: max-age=1800\r\n'
              'DATE: ${HttpDate.format(DateTime.now())}\r\n'
              'EXT:\r\n'
              'LOCATION: ${location(d)}\r\n'
              'SERVER: $serverHeader\r\n'
              'ST: $nt\r\n'
              'USN: $usn\r\n\r\n', datagram.address, datagram.port);
        });
      }
    }
  }

  void _send(String message, InternetAddress address, int port) {
    try {
      _ssdp?.send(latin1.encode(message), address, port);
    } catch (e) {
      debugPrint('upnp: ssdp send: $e');
    }
  }

  Future<void> _onRequest(HttpRequest request) async {
    try {
      final path = request.uri.path;
      for (final d in devices) {
        if (path == '${d.path}/description.xml') {
          await reply(request, d.description(this), headers: d.descriptionHeaders(this));
          return;
        }
        if (path.startsWith('${d.path}/')) {
          await d.handle(request, this);
          return;
        }
      }
      request.response.statusCode = HttpStatus.notFound;
      await request.response.close();
    } catch (e) {
      debugPrint('upnp: ${request.method} ${request.uri}: $e');
      try {
        request.response.statusCode = HttpStatus.internalServerError;
        await request.response.close();
      } catch (_) {}
    }
  }
}

Future<void> reply(HttpRequest request, String body,
    {int status = HttpStatus.ok, String contentType = 'text/xml; charset="utf-8"', Map<String, String> headers = const {}}) async {
  final response = request.response
    ..statusCode = status
    ..headers.set('Content-Type', contentType)
    ..headers.set('Server', serverHeader);
  headers.forEach(response.headers.set);
  response.add(utf8.encode(body));
  await response.close();
}

String xmlEscape(String s) =>
    s.replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;').replaceAll('"', '&quot;');

/// A UPnP service: its description (SCPD) is generated from [actions] and
/// [variables].
class UpnpService {
  const UpnpService({required this.type, required this.id, required this.name, required this.actions, required this.variables});

  final String type;
  final String id;

  /// In its URLs: "$path/$name/control" etc.
  final String name;

  /// action → its arguments: (name, in?, related state variable)
  final Map<String, List<(String, bool, String)>> actions;

  /// state variable → (data type, sends events)
  final Map<String, (String, bool)> variables;

  String scpd() {
    final b = StringBuffer('<?xml version="1.0" encoding="utf-8"?>'
        '<scpd xmlns="urn:schemas-upnp-org:service-1-0"><specVersion><major>1</major><minor>0</minor></specVersion>'
        '<actionList>');
    actions.forEach((name, args) {
      b.write('<action><name>$name</name><argumentList>');
      for (final (arg, input, variable) in args) {
        b.write('<argument><name>$arg</name><direction>${input ? 'in' : 'out'}</direction>'
            '<relatedStateVariable>$variable</relatedStateVariable></argument>');
      }
      b.write('</argumentList></action>');
    });
    b.write('</actionList><serviceStateTable>');
    variables.forEach((name, v) {
      b.write('<stateVariable sendEvents="${v.$2 ? 'yes' : 'no'}"><name>$name</name><dataType>${v.$1}</dataType></stateVariable>');
    });
    b.write('</serviceStateTable></scpd>');
    return b.toString();
  }

  /// Its `<service>` entry in a device description
  String serviceEntry(String devicePath) => '<service><serviceType>$type</serviceType><serviceId>$id</serviceId>'
      '<SCPDURL>$devicePath/$name/scpd.xml</SCPDURL>'
      '<controlURL>$devicePath/$name/control</controlURL>'
      '<eventSubURL>$devicePath/$name/event</eventSubURL></service>';
}

/// A SOAP action request
class SoapAction {
  const SoapAction(this.name, this.args);

  final String name;
  final Map<String, String> args;

  static Future<SoapAction> read(HttpRequest request) async {
    final doc = XmlDocument.parse(await utf8.decoder.bind(request).join());
    final body = doc.rootElement.childElements.firstWhere((e) => e.name.local == 'Body');
    final action = body.childElements.first;
    return SoapAction(action.name.local, {for (final a in action.childElements) a.name.local: a.innerText});
  }
}

Future<void> soapReply(HttpRequest request, String serviceType, String action, Map<String, Object?> out) => reply(
    request,
    '<?xml version="1.0" encoding="utf-8"?>'
    '<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">'
    '<s:Body><u:${action}Response xmlns:u="$serviceType">'
    '${out.entries.map((e) => '<${e.key}>${xmlEscape('${e.value ?? ''}')}</${e.key}>').join()}'
    '</u:${action}Response></s:Body></s:Envelope>');

Future<void> soapError(HttpRequest request, int code, String description) => reply(
    request,
    '<?xml version="1.0" encoding="utf-8"?>'
    '<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">'
    '<s:Body><s:Fault><faultcode>s:Client</faultcode><faultstring>UPnPError</faultstring><detail>'
    '<UPnPError xmlns="urn:schemas-upnp-org:control-1-0"><errorCode>$code</errorCode>'
    '<errorDescription>${xmlEscape(description)}</errorDescription></UPnPError>'
    '</detail></s:Fault></s:Body></s:Envelope>',
    status: HttpStatus.internalServerError);

/// GENA event subscriptions of one service: SUBSCRIBE / UNSUBSCRIBE, and
/// NOTIFY to every subscriber when [notify] is called
class EventSubscriptions {
  EventSubscriptions(this.propertySet);

  /// The current state as an `<e:propertyset>` document, sent to new
  /// subscribers and on every change
  final String Function() propertySet;

  final _subs = <String, _Subscription>{};
  final _random = Random();

  Future<void> handle(HttpRequest request) async {
    final sid = request.headers.value('sid');
    if (request.method == 'UNSUBSCRIBE') {
      _subs.remove(sid);
      await reply(request, '');
      return;
    }
    if (request.method != 'SUBSCRIBE') {
      request.response.statusCode = HttpStatus.methodNotAllowed;
      await request.response.close();
      return;
    }
    final timeout = Duration(seconds: int.tryParse(request.headers.value('timeout')?.replaceFirst('Second-', '') ?? '') ?? 1800);
    if (sid != null) {
      // A renewal
      final sub = _subs[sid];
      if (sub == null) {
        request.response.statusCode = HttpStatus.preconditionFailed;
        await request.response.close();
        return;
      }
      sub.expires = DateTime.now().add(timeout);
      await reply(request, '', headers: {'SID': sid, 'TIMEOUT': 'Second-${timeout.inSeconds}'});
      return;
    }
    final callback = RegExp(r'<([^>]+)>').firstMatch(request.headers.value('callback') ?? '')?.group(1);
    if (callback == null) {
      request.response.statusCode = HttpStatus.preconditionFailed;
      await request.response.close();
      return;
    }
    final newSid = 'uuid:${_uuid()}';
    final sub = _subs[newSid] = _Subscription(Uri.parse(callback), DateTime.now().add(timeout));
    await reply(request, '', headers: {'SID': newSid, 'TIMEOUT': 'Second-${timeout.inSeconds}'});
    // The initial event, after the SUBSCRIBE response
    unawaited(_send(newSid, sub, propertySet()));
  }

  void notify() {
    final body = propertySet();
    _subs.removeWhere((_, s) => s.expires.isBefore(DateTime.now()));
    _subs.forEach((sid, sub) => unawaited(_send(sid, sub, body)));
  }

  Future<void> _send(String sid, _Subscription sub, String body) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 3);
    try {
      final request = await client.openUrl('NOTIFY', sub.callback);
      request.headers
        ..set('Content-Type', 'text/xml; charset="utf-8"')
        ..set('NT', 'upnp:event')
        ..set('NTS', 'upnp:propchange')
        ..set('SID', sid)
        ..set('SEQ', '${sub.seq++}');
      request.add(utf8.encode(body));
      await (await request.close().timeout(const Duration(seconds: 5))).drain<void>();
    } catch (e) {
      debugPrint('upnp: notify ${sub.callback}: $e');
    } finally {
      client.close();
    }
  }

  String _uuid() {
    final b = List<int>.generate(16, (_) => _random.nextInt(256));
    final h = b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
    return '${h.substring(0, 8)}-${h.substring(8, 12)}-${h.substring(12, 16)}-${h.substring(16, 20)}-${h.substring(20)}';
  }
}

class _Subscription {
  _Subscription(this.callback, this.expires);

  final Uri callback;
  DateTime expires;
  int seq = 0;
}

/// A property set with one LastChange variable (AVTransport,
/// RenderingControl events)
String lastChangePropertySet(String event) => '<?xml version="1.0" encoding="utf-8"?>'
    '<e:propertyset xmlns:e="urn:schemas-upnp-org:event-1-0"><e:property><LastChange>${xmlEscape(event)}</LastChange>'
    '</e:property></e:propertyset>';

/// A stable UUID for one of this box's devices, from /etc/machine-id
String deviceUuid(int device) {
  var id = 'a3c1e0d2b4f6a8c0e2d4f6a8b0c2e4f6';
  try {
    final m = File('/etc/machine-id').readAsStringSync().trim();
    if (RegExp(r'^[0-9a-f]{32}$').hasMatch(m)) id = m;
  } on FileSystemException {
    // a fixed id is good enough off the box
  }
  id = '${id.substring(0, 30)}${device.toRadixString(16).padLeft(2, '0')}';
  return '${id.substring(0, 8)}-${id.substring(8, 12)}-${id.substring(12, 16)}-${id.substring(16, 20)}-${id.substring(20)}';
}
