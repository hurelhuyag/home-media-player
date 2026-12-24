import 'package:flutter/material.dart';

import '../direct_player.dart';
import '../dlna.dart';
import '../media.dart';
import '../widgets.dart';
import 'image_screen.dart';
import 'player_screen.dart';

/// Media servers on the network (DLNA): Ubuntu's Media Sharing, NAS boxes,
/// Jellyfin, Plex, ...
class NetworkScreen extends StatefulWidget {
  const NetworkScreen({super.key});

  @override
  State<NetworkScreen> createState() => _NetworkScreenState();
}

class _NetworkScreenState extends State<NetworkScreen> {
  List<MediaServer>? _servers;
  String? _error;

  @override
  void initState() {
    super.initState();
    _search();
  }

  Future<void> _search() async {
    setState(() {
      _servers = null;
      _error = null;
    });
    try {
      final servers = await discoverMediaServers();
      if (mounted) setState(() => _servers = servers);
    } catch (e) {
      if (mounted) setState(() => _error = 'Search failed: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final servers = _servers;
    return Scaffold(
      body: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 48),
        child: Column(
          children: [
            const TvHeader(title: 'Media › Network'),
            Expanded(
              child: servers == null && _error == null
                  ? const Center(child: CircularProgressIndicator())
                  : ListView(
                      children: [
                        if (_error != null) Padding(padding: const EdgeInsets.all(16), child: Text(_error!)),
                        if (servers != null && servers.isEmpty)
                          const Padding(
                            padding: EdgeInsets.all(16),
                            child: Text('No media servers found. On Ubuntu: Settings → Sharing → Media Sharing.'),
                          ),
                        for (final (i, s) in (servers ?? const <MediaServer>[]).indexed)
                          TvListItem(
                            autofocus: i == 0,
                            icon: Icons.dns,
                            title: s.name,
                            subtitle: s.host,
                            onSelect: () => Navigator.of(context).push(MaterialPageRoute(
                              builder: (_) => DlnaFolderScreen(server: s, id: '0', title: 'Network › ${s.name}'),
                            )),
                          ),
                        TvListItem(
                          autofocus: servers?.isEmpty ?? true,
                          icon: Icons.refresh,
                          title: 'Search again',
                          onSelect: _search,
                        ),
                      ],
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

/// A folder of a media server
class DlnaFolderScreen extends StatefulWidget {
  const DlnaFolderScreen({super.key, required this.server, required this.id, required this.title});

  final MediaServer server;
  final String id;
  final String title;

  @override
  State<DlnaFolderScreen> createState() => _DlnaFolderScreenState();
}

class _DlnaFolderScreenState extends State<DlnaFolderScreen> {
  List<DlnaEntry>? _entries;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final entries = await browse(widget.server, widget.id);
      if (mounted) setState(() => _entries = entries);
    } catch (e) {
      if (mounted) setState(() => _error = 'Could not open ${widget.title}: $e');
    }
  }

  void _open(DlnaEntry entry) {
    final entries = _entries!;
    List<DlnaEntry> ofKind(MediaKind kind) => entries.where((e) => e.kind == kind && e.url != null).toList();
    switch (entry.kind) {
      case MediaKind.directory:
        Navigator.of(context).push(MaterialPageRoute(
          builder: (_) => DlnaFolderScreen(server: widget.server, id: entry.id, title: '${widget.title} › ${entry.title}'),
        ));
      case MediaKind.video:
        final videos = ofKind(MediaKind.video);
        playVideos(
          context,
          [for (final v in videos) PlayItem(uri: v.url!, title: v.title, subtitles: v.subtitles)],
          videos.indexOf(entry),
        );
      case MediaKind.audio:
        final tracks = ofKind(MediaKind.audio);
        Navigator.of(context).push(MaterialPageRoute(
          builder: (_) => PlayerScreen(
            playlist: [for (final t in tracks) PlayItem(uri: t.url!, title: t.title, audio: true)],
            index: tracks.indexOf(entry),
          ),
        ));
      case MediaKind.image:
        final photos = ofKind(MediaKind.image);
        Navigator.of(context).push(MaterialPageRoute(
          builder: (_) => ImageScreen(
            images: [for (final ph in photos) ph.url!],
            titles: [for (final ph in photos) ph.title],
            index: photos.indexOf(entry),
          ),
        ));
      case MediaKind.other:
        showToast(context, "Can't open ${entry.title}");
    }
  }

  @override
  Widget build(BuildContext context) {
    final entries = _entries;
    return Scaffold(
      body: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 48),
        child: Column(
          children: [
            TvHeader(title: widget.title),
            Expanded(
              child: _error != null
                  ? Center(child: Text(_error!))
                  : entries == null
                      ? const Center(child: CircularProgressIndicator())
                      : entries.isEmpty
                          ? const Center(child: Text('This folder is empty'))
                          : ListView.builder(
                              itemCount: entries.length,
                              itemBuilder: (context, i) {
                                final e = entries[i];
                                return TvListItem(
                                  autofocus: i == 0,
                                  icon: switch (e.kind) {
                                    MediaKind.directory => Icons.folder,
                                    MediaKind.video => Icons.movie,
                                    MediaKind.audio => Icons.music_note,
                                    MediaKind.image => Icons.image,
                                    MediaKind.other => Icons.insert_drive_file,
                                  },
                                  title: e.title,
                                  subtitle: _subtitle(e),
                                  onSelect: () => _open(e),
                                );
                              },
                            ),
            ),
          ],
        ),
      ),
    );
  }

  static String? _subtitle(DlnaEntry e) {
    if (e.isFolder) return e.childCount == null ? 'Folder' : 'Folder · ${e.childCount} items';
    final parts = [
      if (e.duration != null) e.duration!.split('.').first,
      if (e.size != null) _humanSize(e.size!),
    ];
    return parts.isEmpty ? null : parts.join(' · ');
  }

  static String _humanSize(int bytes) {
    const units = ['B', 'KB', 'MB', 'GB', 'TB'];
    var size = bytes.toDouble();
    var unit = 0;
    while (size >= 1024 && unit < units.length - 1) {
      size /= 1024;
      unit++;
    }
    return '${size.toStringAsFixed(unit == 0 ? 0 : 1)} ${units[unit]}';
  }
}
