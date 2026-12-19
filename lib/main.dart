import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video_player/video_player.dart';
import 'package:webview_flutter/webview_flutter.dart';

const String kDefaultSourceUrl =
    'https://raw.githubusercontent.com/mmj900520/catpaw-uzn/refs/heads/main/dist/index.js.md5';
const int kNodePort = 9978;
const String kBase = 'http://127.0.0.1:$kNodePort';

void main() => runApp(const ShellApp());

class ShellApp extends StatelessWidget {
  const ShellApp({super.key});
  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'CatPaw 壳',
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark(useMaterial3: true),
      home: const HomePage(),
    );
  }
}

/// Talks to the embedded NodeMobile runtime through the iOS side.
class NodeEngine {
  static const _channel = MethodChannel('catpaw/node');
  static bool _started = false;

  static Future<String> start(String dataDir, String bundleDir) async {
    if (_started) return 'already-running';
    final result = await _channel.invokeMethod<String>('start', {
      'dataDir': dataDir,
      'bundleDir': bundleDir,
      'port': kNodePort,
    });
    _started = true;
    return result ?? 'started';
  }
}

class Http {
  static final HttpClient _client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 15);

  static Future<List<int>> getBytes(String url,
      {Duration timeout = const Duration(seconds: 30)}) async {
    final req = await _client.getUrl(Uri.parse(url));
    req.headers.set('User-Agent', 'CatPawShell/0.1');
    final resp = await req.close().timeout(timeout);
    if (resp.statusCode != 200) {
      throw HttpException('HTTP ${resp.statusCode} for $url');
    }
    final chunks = <int>[];
    await for (final c in resp.timeout(timeout)) {
      chunks.addAll(c);
    }
    return chunks;
  }

  static Future<dynamic> getJson(String url,
      {Duration timeout = const Duration(seconds: 30)}) async {
    final bytes = await getBytes(url, timeout: timeout);
    return jsonDecode(utf8.decode(bytes, allowMalformed: true));
  }

  static Future<dynamic> postJson(String url, Map<String, dynamic> body,
      {Duration timeout = const Duration(seconds: 60)}) async {
    final req = await _client.postUrl(Uri.parse(url));
    req.headers.contentType = ContentType.json;
    req.headers.set('User-Agent', 'CatPawShell/0.1');
    req.add(utf8.encode(jsonEncode(body)));
    final resp = await req.close().timeout(timeout);
    final text = await resp.transform(utf8.decoder).join().timeout(timeout);
    if (resp.statusCode != 200) {
      throw HttpException('HTTP ${resp.statusCode}: $text');
    }
    if (text.trim().isEmpty) return <String, dynamic>{};
    return jsonDecode(text);
  }
}

class Site {
  final String key;
  final String name;
  final int type;
  final String api;
  Site(this.key, this.name, this.type, this.api);
  factory Site.fromJson(Map<String, dynamic> j) => Site(
        '${j['key'] ?? ''}',
        '${j['name'] ?? j['key'] ?? ''}',
        (j['type'] as num?)?.toInt() ?? 3,
        '${j['api'] ?? ''}',
      );
  String get apiBase => api.startsWith('http') ? api : '$kBase$api';
}

class Vod {
  final String id;
  final String name;
  final String pic;
  final String remarks;
  Vod(this.id, this.name, this.pic, this.remarks);
  factory Vod.fromJson(Map<String, dynamic> j) => Vod(
        '${j['vod_id'] ?? ''}',
        '${j['vod_name'] ?? ''}',
        '${j['vod_pic'] ?? ''}',
        '${j['vod_remarks'] ?? ''}',
      );
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});
  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final _urlCtrl = TextEditingController(text: kDefaultSourceUrl);
  String _status = '未启动';
  bool _busy = false;
  List<Site> _sites = [];
  String _homePageUrl = '';

  @override
  void initState() {
    super.initState();
    _boot();
  }

  Future<void> _boot() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getString('sourceUrl');
    if (saved != null && saved.isNotEmpty) _urlCtrl.text = saved;
    await _loadSource();
  }

  void _setStatus(String s) {
    if (mounted) setState(() => _status = s);
  }

  /// Download (or reuse cached) bundle, start Node, fetch /config.
  Future<void> _loadSource() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final sourceUrl = _urlCtrl.text.trim();
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('sourceUrl', sourceUrl);
      final docs = await getApplicationDocumentsDirectory();
      final bundleDir = Directory('${docs.path}/catpaw/bundle');
      final dataDir = Directory('${docs.path}/catpaw/data');
      await bundleDir.create(recursive: true);
      await dataDir.create(recursive: true);
      final indexFile = File('${bundleDir.path}/index.js');
      final configFile = File('${bundleDir.path}/index.config.js');

      _setStatus('检查源更新…');
      try {
        final md5Text =
            utf8.decode(await Http.getBytes(sourceUrl)).trim().toLowerCase();
        final remoteMd5 =
            RegExp(r'[0-9a-f]{32}').firstMatch(md5Text)?.group(0);
        var needDownload = true;
        if (remoteMd5 != null && await indexFile.exists()) {
          final localMd5 =
              md5.convert(await indexFile.readAsBytes()).toString();
          needDownload = localMd5 != remoteMd5;
        }
        if (needDownload) {
          _setStatus('下载源包…');
          final base = sourceUrl.endsWith('.md5')
              ? sourceUrl.substring(0, sourceUrl.length - 4)
              : sourceUrl;
          final jsBytes = await Http.getBytes(base,
              timeout: const Duration(seconds: 120));
          if (remoteMd5 != null &&
              md5.convert(jsBytes).toString() != remoteMd5) {
            throw const HttpException('源包 MD5 校验失败');
          }
          await indexFile.writeAsBytes(jsBytes, flush: true);
          final cfgBase = base.replaceAll(
              RegExp(r'index\.js$'), 'index.config.js');
          try {
            final cfgBytes = await Http.getBytes(cfgBase);
            await configFile.writeAsBytes(cfgBytes, flush: true);
          } catch (_) {
            if (!await configFile.exists()) {
              await configFile.writeAsString('exports.default = {};');
            }
          }
        } else {
          _setStatus('源包已是最新');
        }
      } catch (e) {
        if (!await indexFile.exists()) rethrow;
        _setStatus('更新失败，用本地缓存：$e');
      }

      _setStatus('启动 Node 引擎…');
      await NodeEngine.start(dataDir.path, bundleDir.path);

      _setStatus('等待源服务就绪…');
      Map<String, dynamic>? config;
      for (var i = 0; i < 60; i++) {
        try {
          final c = await Http.getJson('$kBase/config',
              timeout: const Duration(seconds: 10));
          if (c is Map<String, dynamic>) {
            config = c;
            break;
          }
        } catch (_) {
          await Future<void>.delayed(const Duration(seconds: 1));
        }
      }
      if (config == null) throw const HttpException('源服务启动超时');
      final video = (config['video'] as Map?) ?? {};
      final rawSites = (video['sites'] as List?) ?? [];
      final sites = rawSites
          .whereType<Map>()
          .map((e) => Site.fromJson(e.cast<String, dynamic>()))
          .toList();
      setState(() {
        _sites = sites;
        _homePageUrl = '${config!['homePageUrl'] ?? ''}';
      });
      _setStatus('就绪：${sites.length} 个站源');
    } catch (e) {
      _setStatus('失败：$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _openWeb(String title, String path) {
    Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => WebPage(title: title, url: '$kBase$path'),
    ));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('CatPaw 壳（验证包）'),
        actions: [
          IconButton(
            icon: const Icon(Icons.home),
            tooltip: '首页',
            onPressed: _sites.isEmpty
                ? null
                : () => _openWeb(
                    '首页', _homePageUrl.isEmpty ? '/homepage' : _homePageUrl),
          ),
          IconButton(
            icon: const Icon(Icons.settings),
            tooltip: '通用配置',
            onPressed:
                _sites.isEmpty ? null : () => _openWeb('通用配置', '/website'),
          ),
          IconButton(
            icon: const Icon(Icons.auto_awesome),
            tooltip: 'AI助手',
            onPressed: _sites.isEmpty
                ? null
                : () => _openWeb('AI助手', '/merged/ai-settings'),
          ),
          IconButton(
            icon: const Icon(Icons.lock),
            tooltip: 'Cookie备份',
            onPressed: _sites.isEmpty
                ? null
                : () => _openWeb('Cookie备份', '/merged/cookie-backup'),
          ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.all(12),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _urlCtrl,
                    decoration: const InputDecoration(
                      labelText: '源地址（index.js.md5）',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                FilledButton(
                  onPressed: _busy ? null : _loadSource,
                  child: const Text('加载'),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Row(
              children: [
                if (_busy)
                  const Padding(
                    padding: EdgeInsets.only(right: 8),
                    child: SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2)),
                  ),
                Expanded(child: Text(_status)),
              ],
            ),
          ),
          const Divider(),
          Expanded(
            child: _sites.isEmpty
                ? const Center(child: Text('暂无站源'))
                : ListView.builder(
                    itemCount: _sites.length,
                    itemBuilder: (_, i) {
                      final s = _sites[i];
                      return ListTile(
                        leading: Text('${i + 1}'),
                        title: Text(s.name),
                        subtitle: Text(s.key),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => Navigator.of(context).push(
                          MaterialPageRoute(builder: (_) => SitePage(site: s)),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}

class SitePage extends StatefulWidget {
  final Site site;
  const SitePage({super.key, required this.site});
  @override
  State<SitePage> createState() => _SitePageState();
}

class _SitePageState extends State<SitePage> {
  List<Map<String, String>> _classes = [];
  List<Vod> _list = [];
  String _status = '加载中…';
  String? _classId;
  int _page = 1;
  final _searchCtrl = TextEditingController();

  @override
  void initState() {
    super.initState();
    _init();
  }

  Future<void> _init() async {
    try {
      await Http.postJson('${widget.site.apiBase}/init', {});
    } catch (_) {}
    try {
      final home = await Http.postJson('${widget.site.apiBase}/home', {});
      final classes = <Map<String, String>>[];
      if (home is Map && home['class'] is List) {
        for (final c in home['class'] as List) {
          if (c is Map) {
            classes.add({
              'id': '${c['type_id'] ?? ''}',
              'name': '${c['type_name'] ?? ''}',
            });
          }
        }
      }
      final list = _parseVods(home);
      setState(() {
        _classes = classes;
        _list = list;
        _status = list.isEmpty && classes.isNotEmpty
            ? '选分类'
            : '共 ${list.length} 条';
      });
      if (list.isEmpty && classes.isNotEmpty) {
        await _category(classes.first['id']!);
      }
    } catch (e) {
      setState(() => _status = '失败：$e');
    }
  }

  List<Vod> _parseVods(dynamic data) {
    if (data is Map && data['list'] is List) {
      return (data['list'] as List)
          .whereType<Map>()
          .map((e) => Vod.fromJson(e.cast<String, dynamic>()))
          .toList();
    }
    return [];
  }

  Future<void> _category(String id, {bool more = false}) async {
    setState(() => _status = '加载分类…');
    try {
      _page = more ? _page + 1 : 1;
      _classId = id;
      final data = await Http.postJson('${widget.site.apiBase}/category',
          {'id': id, 'page': _page, 'filter': false, 'extend': {}});
      final list = _parseVods(data);
      setState(() {
        _list = more ? [..._list, ...list] : list;
        _status = '共 ${_list.length} 条';
      });
    } catch (e) {
      setState(() => _status = '失败：$e');
    }
  }

  Future<void> _search() async {
    final wd = _searchCtrl.text.trim();
    if (wd.isEmpty) return;
    setState(() => _status = '搜索中…');
    try {
      final data = await Http.postJson('${widget.site.apiBase}/search',
          {'wd': wd, 'page': 1, 'quick': false});
      final list = _parseVods(data);
      setState(() {
        _list = list;
        _classId = null;
        _status = '搜索到 ${list.length} 条';
      });
    } catch (e) {
      setState(() => _status = '失败：$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(widget.site.name)),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.all(12),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _searchCtrl,
                    decoration: const InputDecoration(
                      hintText: '搜索',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                    onSubmitted: (_) => _search(),
                  ),
                ),
                IconButton(icon: const Icon(Icons.search), onPressed: _search),
              ],
            ),
          ),
          if (_classes.isNotEmpty)
            SizedBox(
              height: 44,
              child: ListView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 12),
                children: [
                  for (final c in _classes)
                    Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: ChoiceChip(
                        label: Text(c['name']!),
                        selected: _classId == c['id'],
                        onSelected: (_) => _category(c['id']!),
                      ),
                    ),
                ],
              ),
            ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
            child: Align(alignment: Alignment.centerLeft, child: Text(_status)),
          ),
          Expanded(
            child: GridView.builder(
              padding: const EdgeInsets.all(12),
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 3,
                childAspectRatio: 0.55,
                crossAxisSpacing: 10,
                mainAxisSpacing: 10,
              ),
              itemCount: _list.length,
              itemBuilder: (_, i) {
                final v = _list[i];
                return InkWell(
                  onTap: () => Navigator.of(context).push(MaterialPageRoute(
                    builder: (_) => DetailPage(site: widget.site, vod: v),
                  )),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(8),
                          child: v.pic.isEmpty
                              ? Container(
                                  color: Colors.grey.shade800,
                                  child: const Center(
                                      child: Icon(Icons.movie, size: 40)),
                                )
                              : Image.network(
                                  v.pic,
                                  fit: BoxFit.cover,
                                  width: double.infinity,
                                  errorBuilder: (_, _, _) => Container(
                                    color: Colors.grey.shade800,
                                    child: const Center(
                                        child: Icon(Icons.broken_image)),
                                  ),
                                ),
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(v.name,
                          maxLines: 1, overflow: TextOverflow.ellipsis),
                      if (v.remarks.isNotEmpty)
                        Text(v.remarks,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                                fontSize: 12, color: Colors.grey)),
                    ],
                  ),
                );
              },
            ),
          ),
          if (_classId != null)
            TextButton(
              onPressed: () => _category(_classId!, more: true),
              child: const Text('加载更多'),
            ),
        ],
      ),
    );
  }
}

class Episode {
  final String flag;
  final String name;
  final String id;
  Episode(this.flag, this.name, this.id);
}

class DetailPage extends StatefulWidget {
  final Site site;
  final Vod vod;
  const DetailPage({super.key, required this.site, required this.vod});
  @override
  State<DetailPage> createState() => _DetailPageState();
}

class _DetailPageState extends State<DetailPage> {
  String _status = '加载详情…';
  String _name = '';
  String _pic = '';
  String _content = '';
  List<Episode> _episodes = [];

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final data = await Http.postJson(
          '${widget.site.apiBase}/detail', {'id': [widget.vod.id]});
      Map<String, dynamic>? vod;
      if (data is Map && data['list'] is List && (data['list'] as List).isNotEmpty) {
        vod = ((data['list'] as List).first as Map).cast<String, dynamic>();
      }
      if (vod == null) throw const HttpException('详情为空');
      final from = '${vod['vod_play_from'] ?? ''}';
      final url = '${vod['vod_play_url'] ?? ''}';
      final flags = from.split(r'$$$');
      final groups = url.split(r'$$$');
      final eps = <Episode>[];
      for (var g = 0; g < groups.length; g++) {
        final flag = g < flags.length ? flags[g] : '';
        for (final part in groups[g].split('#')) {
          if (part.trim().isEmpty) continue;
          final sep = part.indexOf(r'$');
          if (sep < 0) {
            eps.add(Episode(flag, part, part));
          } else {
            eps.add(Episode(
                flag, part.substring(0, sep), part.substring(sep + 1)));
          }
        }
      }
      setState(() {
        _name = '${vod!['vod_name'] ?? widget.vod.name}';
        _pic = '${vod['vod_pic'] ?? widget.vod.pic}';
        _content = '${vod['vod_content'] ?? ''}';
        _episodes = eps;
        _status = eps.isEmpty ? '无播放线路' : '共 ${eps.length} 集';
      });
    } catch (e) {
      setState(() => _status = '失败：$e');
    }
  }

  Future<void> _play(Episode ep) async {
    setState(() => _status = '解析播放地址…');
    try {
      final data = await Http.postJson('${widget.site.apiBase}/play',
          {'flag': ep.flag, 'id': ep.id});
      if (data is! Map) throw const HttpException('播放接口返回异常');
      final url = '${data['url'] ?? ''}';
      final parse = (data['parse'] as num?)?.toInt() ?? 0;
      final headers = <String, String>{};
      if (data['header'] is Map) {
        (data['header'] as Map).forEach((k, v) => headers['$k'] = '$v');
      }
      if (url.isEmpty) throw const HttpException('未返回播放地址');
      if (!mounted) return;
      if (parse == 1 || !(url.contains('.m3u8') || url.contains('.mp4'))) {
        Navigator.of(context).push(MaterialPageRoute(
          builder: (_) => WebPage(title: ep.name, url: url),
        ));
        setState(() => _status = '网页解析地址，已用 WebView 打开');
      } else {
        Navigator.of(context).push(MaterialPageRoute(
          builder: (_) =>
              PlayerPage(title: '$_name ${ep.name}', url: url, headers: headers),
        ));
        setState(() => _status = '共 ${_episodes.length} 集');
      }
    } catch (e) {
      setState(() => _status = '失败：$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(_name.isEmpty ? widget.vod.name : _name)),
      body: ListView(
        padding: const EdgeInsets.all(12),
        children: [
          if (_pic.isNotEmpty)
            ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: Image.network(_pic,
                  height: 220,
                  fit: BoxFit.cover,
                  errorBuilder: (_, _, _) => const SizedBox.shrink()),
            ),
          const SizedBox(height: 8),
          Text(_status),
          if (_content.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(_content, style: const TextStyle(color: Colors.grey)),
          ],
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final ep in _episodes)
                OutlinedButton(
                  onPressed: () => _play(ep),
                  child: Text(ep.flag.isEmpty ? ep.name : '${ep.flag} ${ep.name}'),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class PlayerPage extends StatefulWidget {
  final String title;
  final String url;
  final Map<String, String> headers;
  const PlayerPage(
      {super.key, required this.title, required this.url, required this.headers});
  @override
  State<PlayerPage> createState() => _PlayerPageState();
}

class _PlayerPageState extends State<PlayerPage> {
  VideoPlayerController? _ctrl;
  String _status = '加载中…';

  @override
  void initState() {
    super.initState();
    _init();
  }

  Future<void> _init() async {
    try {
      final c = VideoPlayerController.networkUrl(Uri.parse(widget.url),
          httpHeaders: widget.headers);
      _ctrl = c;
      await c.initialize();
      await c.play();
      if (mounted) setState(() => _status = '');
    } catch (e) {
      if (mounted) setState(() => _status = '播放失败：$e\n${widget.url}');
    }
  }

  @override
  void dispose() {
    _ctrl?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = _ctrl;
    return Scaffold(
      appBar: AppBar(title: Text(widget.title)),
      body: Column(
        children: [
          AspectRatio(
            aspectRatio:
                (c != null && c.value.isInitialized) ? c.value.aspectRatio : 16 / 9,
            child: (c != null && c.value.isInitialized)
                ? VideoPlayer(c)
                : const Center(child: CircularProgressIndicator()),
          ),
          if (_status.isNotEmpty)
            Padding(padding: const EdgeInsets.all(12), child: Text(_status)),
          if (c != null && c.value.isInitialized) ...[
            VideoProgressIndicator(c, allowScrubbing: true),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                IconButton(
                  icon: Icon(c.value.isPlaying ? Icons.pause : Icons.play_arrow),
                  onPressed: () => setState(
                      () => c.value.isPlaying ? c.pause() : c.play()),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class WebPage extends StatefulWidget {
  final String title;
  final String url;
  const WebPage({super.key, required this.title, required this.url});
  @override
  State<WebPage> createState() => _WebPageState();
}

class _WebPageState extends State<WebPage> {
  late final WebViewController _ctrl;

  @override
  void initState() {
    super.initState();
    _ctrl = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..loadRequest(Uri.parse(widget.url));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(widget.title)),
      body: WebViewWidget(controller: _ctrl),
    );
  }
}
