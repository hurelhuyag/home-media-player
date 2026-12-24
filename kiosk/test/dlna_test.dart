import 'package:flutter_test/flutter_test.dart';
import 'package:home_media_player/dlna.dart';
import 'package:home_media_player/media.dart';

void main() {
  test('parses a Rygel listing: folders by class, original file first', () {
    const didl = '<DIDL-Lite xmlns:dc="http://purl.org/dc/elements/1.1/" '
        'xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/" '
        'xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/">'
        '<container id="Filesystem" parentID="0" childCount="3"><dc:title>Files &amp; Folders</dc:title>'
        '<upnp:class>object.container</upnp:class>'
        '<res protocolInfo="http-get:*:text/xml:DLNA.ORG_PN=DIDL_S">http://h/MediaExport/i/list</res></container>'
        '<item id="v1" parentID="Filesystem"><dc:title>Holiday</dc:title>'
        '<upnp:class>object.item.videoItem</upnp:class>'
        '<res protocolInfo="http-get:*:image/png:DLNA.ORG_PN=PNG_TN" size="62199">http://h/thumb</res>'
        '<res protocolInfo="http-get:*:video/mp4:DLNA.ORG_OP=01" size="16785716" duration="0:01:02.000" '
        'xmlns:pv="http://www.pv.com/pvns/" pv:subtitleFileUri="http://h/sub/0.srt">http://h/orig</res>'
        '<sec:CaptionInfoEx xmlns:sec="http://www.sec.co.kr/" sec:type="srt">http://h/caption.srt</sec:CaptionInfoEx>'
        '<res protocolInfo="http-get:*:video/mpeg:DLNA.ORG_PN=MPEG_TS_HD_NA_ISO">http://h/transcoded</res></item>'
        '<item id="a1"><dc:title>Song</dc:title><upnp:class>object.item.audioItem.musicTrack</upnp:class>'
        '<res protocolInfo="http-get:*:audio/mpeg:*" size="100">http://h/song.mp3</res></item>'
        '</DIDL-Lite>';
    final entries = parseDidl(didl);
    expect(entries.map((e) => e.kind), [MediaKind.directory, MediaKind.video, MediaKind.audio]);
    expect(entries[0].title, 'Files & Folders');
    expect(entries[0].url, isNull);
    expect(entries[0].childCount, 3);
    expect(entries[1].url, 'http://h/orig');
    expect(entries[1].size, 16785716);
    expect(entries[1].duration, '0:01:02.000');
    expect(entries[1].subtitles, ['http://h/sub/0.srt', 'http://h/caption.srt']);
    expect(entries[2].url, 'http://h/song.mp3');
  });
}
