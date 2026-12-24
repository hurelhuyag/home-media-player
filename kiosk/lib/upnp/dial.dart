import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../cec.dart';
import '../direct_player.dart';
import '../display.dart';
import '../standby.dart';
import '../youtube.dart';
import 'upnp.dart';

const _dialService = 'urn:dial-multiscreen-org:service:dial:1';

/// DIAL (DIscovery And Launch), how the YouTube app's cast button finds
/// smart TVs and starts YouTube on them: the box offers a "YouTube" app;
/// launching it starts YouTube TV with the phone's pairing code, so they
/// connect without "Link with TV code", and wakes the TV (CEC).
class DialDevice extends UpnpDevice {
  DialDevice(this.name);

  final String name;

  /// What YouTube TV posted to its additionalDataUrl (its screen id etc.),
  /// returned in the app status for the phone
  String _additionalData = '';

  @override
  String get uuid => deviceUuid(2);

  @override
  String get deviceType => 'urn:dial-multiscreen-org:device:dial:1';

  @override
  List<String> get serviceTypes => const [_dialService];

  @override
  String get path => '/dial';

  String _appsUrl(UpnpServer server) => '${server.baseUrl}$path/apps/';

  @override
  String description(UpnpServer server) => '<?xml version="1.0" encoding="utf-8"?>'
      '<root xmlns="urn:schemas-upnp-org:device-1-0"><specVersion><major>1</major><minor>0</minor></specVersion>'
      '<device><deviceType>$deviceType</deviceType><friendlyName>${xmlEscape(name)}</friendlyName>'
      '<manufacturer>Home Media Player</manufacturer><modelName>Home Media Player</modelName><UDN>uuid:$uuid</UDN>'
      '<serviceList><service><serviceType>$_dialService</serviceType>'
      '<serviceId>urn:dial-multiscreen-org:serviceId:dial</serviceId>'
      '<SCPDURL>$path/scpd.xml</SCPDURL><controlURL>$path/control</controlURL><eventSubURL>$path/event</eventSubURL>'
      '</service></serviceList></device></root>';

  @override
  Map<String, String> descriptionHeaders(UpnpServer server) =>
      {'Application-URL': _appsUrl(server), 'Access-Control-Expose-Headers': 'Application-URL'};

  @override
  Future<void> handle(HttpRequest request, UpnpServer server) async {
    final rest = request.uri.path.substring(path.length);
    debugPrint('dial: ${request.method} $rest');
    switch ((request.method, rest)) {
      case ('GET', '/scpd.xml'):
        await reply(request, '<?xml version="1.0"?><scpd xmlns="urn:schemas-upnp-org:service-1-0">'
            '<specVersion><major>1</major><minor>0</minor></specVersion></scpd>');
      case ('GET', '/apps/YouTube'):
        await _status(request);
      case ('POST', '/apps/YouTube'):
        await _launch(request, server);
      case ('DELETE', '/apps/YouTube/run'):
        await YouTube.instance.close();
        await reply(request, '');
      case ('POST', '/apps/YouTube/dial_data'):
        _additionalData = await utf8.decoder.bind(request).join();
        await reply(request, '');
      case (_, final r) when r.startsWith('/apps/'):
        // Netflix and others: not here
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
      default:
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
    }
  }

  Future<void> _status(HttpRequest request) async {
    final running = YouTube.instance.isRunning;
    final data = Uri.splitQueryString(_additionalData)
        .entries
        .map((e) => '<${e.key}>${xmlEscape(e.value)}</${e.key}>')
        .join();
    await reply(
      request,
      '<?xml version="1.0" encoding="UTF-8"?>'
      '<service xmlns="urn:dial-multiscreen-org:schemas:dial" dialVer="2.1">'
      '<name>YouTube</name><options allowStop="true"/>'
      '<state>${running ? 'running' : 'stopped'}</state>'
      '${running ? '<link rel="run" href="run"/>' : ''}'
      '<additionalData>$data</additionalData></service>',
    );
  }

  /// The phone's launch: start YouTube TV with its parameters (pairingCode,
  /// a video to play, ...), restarting it if it runs, and switch the TV to us
  Future<void> _launch(HttpRequest request, UpnpServer server) async {
    final body = (await utf8.decoder.bind(request).join()).trim();
    final additionalDataUrl = Uri.encodeQueryComponent('${_appsUrl(server)}YouTube/dial_data');
    final query = [if (body.isNotEmpty) body, 'additionalDataUrl=$additionalDataUrl'].join('&');
    final wasRunning = YouTube.instance.isRunning;
    await reply(request, '',
        status: wasRunning ? HttpStatus.ok : HttpStatus.created,
        headers: {'Location': '${_appsUrl(server)}YouTube/run'});
    await DirectPlayer.instance.quit();
    if (await wakeTv()) await waitForHdmiSettled();
    await Standby.instance.exit();
    // Only a fresh start takes the new pairing code
    if (wasRunning) await YouTube.instance.close();
    await YouTube.instance.launch(query: query, fromCast: true);
  }
}
