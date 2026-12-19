import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:webview_flutter/webview_flutter.dart';

const String kDefaultSourceUrl =
    'https://raw.githubusercontent.com/mmj900520/catpaw-uzn/refs/heads/main/dist/index.js.md5';
const int kNodePort = 9978;
const String kBase = 'http://127.0.0.1:$kNodePort';

/// 播放地址解析：站源 play 接口的 url 可能是
/// - 字符串：单个地址
/// - 数组：[画质名, 地址, 画质名, 地址, ...]（TVBox 画质格式，如夸克/UC 原画）
/// - 数组：[地址, 地址, ...] 或 [{name/url}, ...]
/// 返回 (画质名, 地址) 列表，优先原画排前面。
List<(String, String)> parsePlayUrls(dynamic raw) {
  final out = <(String, String)>[];
  bool isUrl(String s) =>
      s.startsWith('http://') || s.startsWith('https://');
  void add(String label, String url) {
    url = url.trim();
    if (isUrl(url) && !out.any((e) => e.$2 == url)) {
      out.add((label.trim().isEmpty ? '默认' : label.trim(), url));
    }
  }

  if (raw is String) {
    final s = raw.trim();
    // 形如 [原画, https://..., 高清, https://...] 的字符串兜底
    if (s.startsWith('[') && s.contains('http')) {
      final inner = s.substring(1, s.endsWith(']') ? s.length - 1 : s.length);
      final parts = inner.split(RegExp(r',\s*(?=https?://)|,\s*(?=[^\s,]+,\s*https?://)'));
      // 简单切分失败时退回正则提取所有 URL
      final urls = RegExp(r'https?://[^\s,\]]+').allMatches(s).toList();
      if (urls.isNotEmpty) {
        for (final m in urls) {
          final before = s.substring(0, m.start);
          final labelMatch =
              RegExp(r'([^\s,\[\]]+),\s*$').firstMatch(before);
          add(labelMatch?.group(1) ?? '默认', m.group(0)!);
        }
        // parts 仅作占位，避免未使用警告
        if (parts.isEmpty) return out;
      }
    } else {
      add('默认', s);
    }
  } else if (raw is List) {
    for (var i = 0; i < raw.length; i++) {
      final item = raw[i];
      if (item is Map) {
        add('${item['name'] ?? item['label'] ?? '默认'}',
            '${item['url'] ?? item['value'] ?? ''}');
      } else if (item is String && isUrl(item.trim())) {
        add('默认', item);
      } else if (item is String &&
          i + 1 < raw.length &&
          raw[i + 1] is String &&
          isUrl((raw[i + 1] as String).trim())) {
        add(item, raw[i + 1] as String);
        i++;
      }
    }
  } else if (raw is Map) {
    add('${raw['name'] ?? '默认'}', '${raw['url'] ?? ''}');
  }
  // 原画优先，其余保持原顺序
  out.sort((a, b) {
    int rank(String l) => l.contains('原画')
        ? 0
        : l.contains('超清') || l.contains('4K')
            ? 1
            : l.contains('高清')
                ? 2
                : 3;
    return rank(a.$1).compareTo(rank(b.$1));
  });
  return out;
}

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  MediaKit.ensureInitialized();
  runApp(const ShellApp());
}

class ShellApp extends StatelessWidget {
  const ShellApp({super.key});
  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'CatPaw 壳',
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark(useMaterial3: true).copyWith(
        scaffoldBackgroundColor: const Color(0xFF0E0E12),
        colorScheme: const ColorScheme.dark(
          primary: Color(0xFF4FC3F7),
          surface: Color(0xFF17171E),
        ),
      ),
      home: const ShellPage(),
    );
  }
}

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

  static Future<List<int>> getBytes(
    String url, {
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final req = await _client.getUrl(Uri.parse(url));
    req.headers.set('User-Agent', 'CatPawShell/0.2');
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

  static Future<dynamic> getJson(
    String url, {
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final bytes = await getBytes(url, timeout: timeout);
    return jsonDecode(utf8.decode(bytes, allowMalformed: true));
  }

  static Future<dynamic> postJson(
    String url,
    Map<String, dynamic> body, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    final req = await _client.postUrl(Uri.parse(url));
    req.headers.contentType = ContentType.json;
    req.headers.set('User-Agent', 'CatPawShell/0.2');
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
  final String year;
  Vod(this.id, this.name, this.pic, this.remarks, [this.year = '']);
  factory Vod.fromJson(Map<String, dynamic> j) => Vod(
    '${j['vod_id'] ?? ''}',
    '${j['vod_name'] ?? ''}',
    '${j['vod_pic'] ?? ''}',
    '${j['vod_remarks'] ?? ''}',
    '${j['vod_year'] ?? ''}',
  );
}

/// Global app state shared across tabs.
class AppState extends ChangeNotifier {
  List<Site> sites = [];
  String status = '未启动';
  bool busy = false;
  String homePageUrl = '';
  String sourceUrl = kDefaultSourceUrl;
  String tmdbKey = '';
  String playerPref = 'mpv'; // mpv | webview
  List<Map<String, dynamic>> history = [];
  List<Map<String, dynamic>> favorites = [];

  Future<void> loadPrefs() async {
    final p = await SharedPreferences.getInstance();
    sourceUrl = p.getString('sourceUrl') ?? kDefaultSourceUrl;
    tmdbKey = p.getString('tmdbKey') ?? '';
    playerPref = p.getString('playerPref') ?? 'mpv';
    history = _decodeList(p.getString('history'));
    favorites = _decodeList(p.getString('favorites'));
    notifyListeners();
  }

  List<Map<String, dynamic>> _decodeList(String? s) {
    if (s == null || s.isEmpty) return [];
    try {
      return (jsonDecode(s) as List)
          .whereType<Map>()
          .map((e) => e.cast<String, dynamic>())
          .toList();
    } catch (_) {
      return [];
    }
  }

  Future<void> savePref(String k, String v) async {
    final p = await SharedPreferences.getInstance();
    await p.setString(k, v);
  }

  Future<void> addHistory(Map<String, dynamic> item) async {
    history.removeWhere(
      (e) => e['siteKey'] == item['siteKey'] && e['vodId'] == item['vodId'],
    );
    history.insert(0, item);
    if (history.length > 100) history = history.sublist(0, 100);
    await savePref('history', jsonEncode(history));
    notifyListeners();
  }

  bool isFavorite(String siteKey, String vodId) =>
      favorites.any((e) => e['siteKey'] == siteKey && e['vodId'] == vodId);

  Future<void> toggleFavorite(Map<String, dynamic> item) async {
    if (isFavorite('${item['siteKey']}', '${item['vodId']}')) {
      favorites.removeWhere(
        (e) => e['siteKey'] == item['siteKey'] && e['vodId'] == item['vodId'],
      );
    } else {
      favorites.insert(0, item);
    }
    await savePref('favorites', jsonEncode(favorites));
    notifyListeners();
  }

  void setStatus(String s) {
    status = s;
    notifyListeners();
  }

  Future<void> loadSource() async {
    if (busy) return;
    busy = true;
    notifyListeners();
    try {
      await savePref('sourceUrl', sourceUrl);
      final docs = await getApplicationDocumentsDirectory();
      final bundleDir = Directory('${docs.path}/catpaw/bundle');
      final dataDir = Directory('${docs.path}/catpaw/data');
      await bundleDir.create(recursive: true);
      await dataDir.create(recursive: true);
      final indexFile = File('${bundleDir.path}/index.js');
      final configFile = File('${bundleDir.path}/index.config.js');

      setStatus('检查源更新…');
      try {
        final md5Text = utf8
            .decode(await Http.getBytes(sourceUrl))
            .trim()
            .toLowerCase();
        final remoteMd5 = RegExp(r'[0-9a-f]{32}').firstMatch(md5Text)?.group(0);
        var needDownload = true;
        if (remoteMd5 != null && await indexFile.exists()) {
          final localMd5 = md5
              .convert(await indexFile.readAsBytes())
              .toString();
          needDownload = localMd5 != remoteMd5;
        }
        if (needDownload) {
          setStatus('下载源包…');
          final base = sourceUrl.endsWith('.md5')
              ? sourceUrl.substring(0, sourceUrl.length - 4)
              : sourceUrl;
          final jsBytes = await Http.getBytes(
            base,
            timeout: const Duration(seconds: 120),
          );
          if (remoteMd5 != null &&
              md5.convert(jsBytes).toString() != remoteMd5) {
            throw const HttpException('源包 MD5 校验失败');
          }
          await indexFile.writeAsBytes(jsBytes, flush: true);
          final cfgBase = base.replaceAll(
            RegExp(r'index\.js$'),
            'index.config.js',
          );
          try {
            final cfgBytes = await Http.getBytes(cfgBase);
            await configFile.writeAsBytes(cfgBytes, flush: true);
          } catch (_) {
            if (!await configFile.exists()) {
              await configFile.writeAsString('exports.default = {};');
            }
          }
        }
      } catch (e) {
        if (!await indexFile.exists()) rethrow;
        setStatus('更新失败，用本地缓存');
      }

      setStatus('启动 Node 引擎…');
      await NodeEngine.start(dataDir.path, bundleDir.path);
      setStatus('等待源服务就绪…');
      Map<String, dynamic>? config;
      for (var i = 0; i < 60; i++) {
        try {
          final c = await Http.getJson(
            '$kBase/config',
            timeout: const Duration(seconds: 10),
          );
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
      sites = ((video['sites'] as List?) ?? [])
          .whereType<Map>()
          .map((e) => Site.fromJson(e.cast<String, dynamic>()))
          .toList();
      homePageUrl = '${config['homePageUrl'] ?? ''}';
      setStatus('就绪：${sites.length} 个站源');
    } catch (e) {
      setStatus('失败：$e');
    } finally {
      busy = false;
      notifyListeners();
    }
  }
}

final appState = AppState();

class ShellPage extends StatefulWidget {
  const ShellPage({super.key});
  @override
  State<ShellPage> createState() => _ShellPageState();
}

class _ShellPageState extends State<ShellPage> {
  int _tab = 0;

  @override
  void initState() {
    super.initState();
    () async {
      await appState.loadPrefs();
      await appState.loadSource();
    }();
  }

  @override
  Widget build(BuildContext context) {
    final pages = [
      const HomeTab(),
      const TmdbTab(),
      const PlaceholderTab(
        icon: Icons.calendar_month,
        title: '追剧日历',
        desc: '第二阶段：TMDB 播出日历 + 追剧提醒',
      ),
      const LibraryTab(),
      const PlaceholderTab(
        icon: Icons.live_tv,
        title: '直播',
        desc: '第二阶段：m3u 直播源播放',
      ),
      const SettingsTab(),
    ];
    return Scaffold(
      body: IndexedStack(index: _tab, children: pages),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _tab,
        onDestinationSelected: (i) => setState(() => _tab = i),
        destinations: const [
          NavigationDestination(icon: Icon(Icons.home), label: '首页'),
          NavigationDestination(icon: Icon(Icons.movie), label: 'TMDB'),
          NavigationDestination(
            icon: Icon(Icons.calendar_month),
            label: '追剧日历',
          ),
          NavigationDestination(icon: Icon(Icons.video_library), label: '媒体库'),
          NavigationDestination(icon: Icon(Icons.live_tv), label: '直播'),
          NavigationDestination(icon: Icon(Icons.settings), label: '设置'),
        ],
      ),
    );
  }
}

class PlaceholderTab extends StatelessWidget {
  final IconData icon;
  final String title;
  final String desc;
  const PlaceholderTab({
    super.key,
    required this.icon,
    required this.title,
    required this.desc,
  });
  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(title)),
      body: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 64, color: Colors.grey),
            const SizedBox(height: 12),
            Text(desc, style: const TextStyle(color: Colors.grey)),
          ],
        ),
      ),
    );
  }
}

// ---------------- 首页 ----------------
class HomeTab extends StatefulWidget {
  const HomeTab({super.key});
  @override
  State<HomeTab> createState() => _HomeTabState();
}

class _HomeTabState extends State<HomeTab> {
  Site? _site;
  List<Map<String, String>> _classes = [];
  List<Vod> _list = [];
  String _status = '';
  String? _classId;
  int _page = 1;
  String _sort = '默认';
  bool _loading = false;
  final _scroll = ScrollController();

  @override
  void initState() {
    super.initState();
    appState.addListener(_onState);
    _scroll.addListener(() {
      if (_scroll.position.pixels > _scroll.position.maxScrollExtent - 600 &&
          !_loading &&
          _classId != null) {
        _category(_classId!, more: true);
      }
    });
  }

  @override
  void dispose() {
    appState.removeListener(_onState);
    super.dispose();
  }

  void _onState() {
    if (!mounted) return;
    if (_site == null && appState.sites.isNotEmpty) {
      _selectSite(appState.sites.first);
    }
    setState(() {});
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

  Future<void> _selectSite(Site s) async {
    setState(() {
      _site = s;
      _classes = [];
      _list = [];
      _classId = null;
      _status = '加载 ${s.name}…';
      _loading = true;
    });
    try {
      await Http.postJson('${s.apiBase}/init', {});
    } catch (_) {}
    try {
      final home = await Http.postJson('${s.apiBase}/home', {});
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
      if (!mounted) return;
      setState(() {
        _classes = classes;
        _list = list;
        _status = '';
        _loading = false;
      });
      if (list.isEmpty && classes.isNotEmpty) {
        await _category(classes.first['id']!);
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _status = '失败：$e';
          _loading = false;
        });
      }
    }
  }

  Future<void> _category(String id, {bool more = false}) async {
    final s = _site;
    if (s == null || _loading && more) return;
    setState(() {
      _loading = true;
      if (!more) _status = '加载分类…';
    });
    try {
      _page = more ? _page + 1 : 1;
      _classId = id;
      final data = await Http.postJson('${s.apiBase}/category', {
        'id': id,
        'page': _page,
        'filter': false,
        'extend': {},
      });
      final list = _parseVods(data);
      if (!mounted) return;
      setState(() {
        _list = more ? [..._list, ...list] : list;
        _status = '';
        _loading = false;
      });
    } catch (e) {
      if (mounted) {
        setState(() {
          _status = '失败：$e';
          _loading = false;
        });
      }
    }
  }

  Future<void> _search(String wd) async {
    final s = _site;
    if (s == null || wd.trim().isEmpty) return;
    setState(() {
      _loading = true;
      _status = '搜索中…';
    });
    try {
      final data = await Http.postJson('${s.apiBase}/search', {
        'wd': wd.trim(),
        'page': 1,
        'quick': false,
      });
      if (!mounted) return;
      setState(() {
        _list = _parseVods(data);
        _classId = null;
        _status = '搜索到 ${_list.length} 条';
        _loading = false;
      });
    } catch (e) {
      if (mounted) {
        setState(() {
          _status = '失败：$e';
          _loading = false;
        });
      }
    }
  }

  List<Vod> get _sorted {
    final list = [..._list];
    if (_sort == '名称') list.sort((a, b) => a.name.compareTo(b.name));
    if (_sort == '年份') list.sort((a, b) => b.year.compareTo(a.year));
    return list;
  }

  @override
  Widget build(BuildContext context) {
    final sites = appState.sites;
    return Scaffold(
      appBar: AppBar(
        titleSpacing: 12,
        title: sites.isEmpty
            ? Text(appState.status, style: const TextStyle(fontSize: 15))
            : DropdownButtonHideUnderline(
                child: DropdownButton<Site>(
                  value: _site != null && sites.contains(_site)
                      ? _site
                      : sites.first,
                  isExpanded: true,
                  dropdownColor: const Color(0xFF1C1C24),
                  items: [
                    for (final s in sites)
                      DropdownMenuItem(
                        value: s,
                        child: Text(
                          s.name,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 16),
                        ),
                      ),
                  ],
                  onChanged: (s) {
                    if (s != null) _selectSite(s);
                  },
                ),
              ),
        actions: [
          IconButton(
            icon: const Icon(Icons.search),
            onPressed: _site == null
                ? null
                : () async {
                    final wd = await showSearch<String?>(
                      context: context,
                      delegate: _SimpleSearchDelegate(),
                    );
                    if (wd != null) _search(wd);
                  },
          ),
        ],
      ),
      body: Column(
        children: [
          if (appState.busy)
            LinearProgressIndicator(
              minHeight: 2,
              backgroundColor: Colors.grey.shade900,
            ),
          if (_classes.isNotEmpty)
            SizedBox(
              height: 42,
              child: ListView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                children: [
                  for (final c in _classes)
                    Padding(
                      padding: const EdgeInsets.only(right: 8, top: 6),
                      child: ChoiceChip(
                        label: Text(c['name']!),
                        selected: _classId == c['id'],
                        onSelected: (_) => _category(c['id']!),
                      ),
                    ),
                ],
              ),
            ),
          // 筛选行：类型/地区/年份占位 + 排序
          SizedBox(
            height: 38,
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 10),
              children: [
                for (final f in ['全部类型', '全部地区', '全部年份'])
                  Padding(
                    padding: const EdgeInsets.only(right: 8, top: 4),
                    child: Chip(
                      label: Text(f, style: const TextStyle(fontSize: 12)),
                      visualDensity: VisualDensity.compact,
                    ),
                  ),
                for (final s in ['默认', '名称', '年份'])
                  Padding(
                    padding: const EdgeInsets.only(right: 8, top: 4),
                    child: ChoiceChip(
                      label: Text(s, style: const TextStyle(fontSize: 12)),
                      selected: _sort == s,
                      visualDensity: VisualDensity.compact,
                      onSelected: (_) => setState(() => _sort = s),
                    ),
                  ),
              ],
            ),
          ),
          if (_status.isNotEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  _status,
                  style: const TextStyle(fontSize: 12, color: Colors.grey),
                ),
              ),
            ),
          Expanded(
            child: _list.isEmpty
                ? Center(
                    child: Text(
                      _loading ? '加载中…' : appState.status,
                      style: const TextStyle(color: Colors.grey),
                    ),
                  )
                : GridView.builder(
                    controller: _scroll,
                    padding: const EdgeInsets.all(10),
                    gridDelegate:
                        const SliverGridDelegateWithFixedCrossAxisCount(
                          crossAxisCount: 3,
                          childAspectRatio: 0.52,
                          crossAxisSpacing: 10,
                          mainAxisSpacing: 12,
                        ),
                    itemCount: _sorted.length,
                    itemBuilder: (_, i) => PosterCard(
                      vod: _sorted[i],
                      onTap: () {
                        if (_site == null) return;
                        Navigator.of(context).push(
                          MaterialPageRoute(
                            builder: (_) =>
                                DetailPage(site: _site!, vod: _sorted[i]),
                          ),
                        );
                      },
                    ),
                  ),
          ),
        ],
      ),
    );
  }
}

class _SimpleSearchDelegate extends SearchDelegate<String?> {
  @override
  String get searchFieldLabel => '搜索影片';
  @override
  List<Widget> buildActions(BuildContext context) => [
    IconButton(icon: const Icon(Icons.clear), onPressed: () => query = ''),
  ];
  @override
  Widget buildLeading(BuildContext context) => IconButton(
    icon: const Icon(Icons.arrow_back),
    onPressed: () => close(context, null),
  );
  @override
  Widget buildResults(BuildContext context) {
    WidgetsBinding.instance.addPostFrameCallback((_) => close(context, query));
    return const SizedBox.shrink();
  }

  @override
  Widget buildSuggestions(BuildContext context) => const SizedBox.shrink();
}

class PosterCard extends StatelessWidget {
  final Vod vod;
  final VoidCallback onTap;
  const PosterCard({super.key, required this.vod, required this.onTap});

  String get _quality {
    final r = vod.remarks;
    for (final q in ['4K', '1080P', '1080p', '720P', '720p', 'HDR', '杜比']) {
      if (r.contains(q)) return q.toUpperCase();
    }
    return '';
  }

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Stack(
              fit: StackFit.expand,
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(10),
                  child: vod.pic.isEmpty
                      ? Container(
                          color: Colors.grey.shade800,
                          child: const Center(
                            child: Icon(Icons.movie, size: 40),
                          ),
                        )
                      : Image.network(
                          vod.pic,
                          fit: BoxFit.cover,
                          errorBuilder: (_, _, _) => Container(
                            color: Colors.grey.shade800,
                            child: const Center(
                              child: Icon(Icons.broken_image),
                            ),
                          ),
                        ),
                ),
                if (_quality.isNotEmpty)
                  Positioned(
                    top: 6,
                    left: 6,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 5,
                        vertical: 1,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.65),
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: Text(
                        _quality,
                        style: const TextStyle(
                          fontSize: 10,
                          color: Colors.amber,
                        ),
                      ),
                    ),
                  ),
                if (vod.remarks.isNotEmpty)
                  Positioned(
                    left: 0,
                    right: 0,
                    bottom: 0,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 3,
                      ),
                      decoration: const BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.bottomCenter,
                          end: Alignment.topCenter,
                          colors: [Colors.black87, Colors.transparent],
                        ),
                        borderRadius: BorderRadius.vertical(
                          bottom: Radius.circular(10),
                        ),
                      ),
                      child: Text(
                        vod.remarks,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 11),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 5),
          Text(vod.name, maxLines: 1, overflow: TextOverflow.ellipsis),
          if (vod.year.isNotEmpty)
            Text(
              vod.year,
              style: const TextStyle(fontSize: 11, color: Colors.grey),
            ),
        ],
      ),
    );
  }
}

// ---------------- 详情页 ----------------
class Episode {
  final String flag;
  final String name;
  final String id;
  Episode(this.flag, this.name, this.id);
  String get size {
    final m = RegExp(
      r'([\d.]+\s*(?:GB|MB|G|M))\b',
      caseSensitive: false,
    ).firstMatch(name);
    return m?.group(1) ?? '';
  }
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
  Map<String, dynamic> _vod = {};
  Map<String, List<Episode>> _lines = {};
  String _flag = '';
  Map<String, dynamic>? _tmdb;
  List<Map<String, dynamic>> _cast = [];

  String get _name => '${_vod['vod_name'] ?? widget.vod.name}';
  String get _pic => '${_vod['vod_pic'] ?? widget.vod.pic}';
  List<Episode> get _eps => _lines[_flag] ?? [];

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final data = await Http.postJson('${widget.site.apiBase}/detail', {
        'id': [widget.vod.id],
      });
      Map<String, dynamic>? vod;
      if (data is Map &&
          data['list'] is List &&
          (data['list'] as List).isNotEmpty) {
        vod = ((data['list'] as List).first as Map).cast<String, dynamic>();
      }
      if (vod == null) throw const HttpException('详情为空');
      final flags = '${vod['vod_play_from'] ?? ''}'.split(r'$$$');
      final groups = '${vod['vod_play_url'] ?? ''}'.split(r'$$$');
      final lines = <String, List<Episode>>{};
      for (var g = 0; g < groups.length; g++) {
        final flag = g < flags.length && flags[g].isNotEmpty
            ? flags[g]
            : '线路${g + 1}';
        final eps = <Episode>[];
        for (final part in groups[g].split('#')) {
          if (part.trim().isEmpty) continue;
          final sep = part.indexOf(r'$');
          eps.add(
            sep < 0
                ? Episode(flag, part, part)
                : Episode(
                    flag,
                    part.substring(0, sep),
                    part.substring(sep + 1),
                  ),
          );
        }
        if (eps.isNotEmpty) lines[flag] = eps;
      }
      if (!mounted) return;
      setState(() {
        _vod = vod!;
        _lines = lines;
        _flag = lines.keys.isEmpty ? '' : lines.keys.first;
        _status = lines.isEmpty ? '无播放线路' : '';
      });
      _loadTmdb();
    } catch (e) {
      if (mounted) setState(() => _status = '失败：$e');
    }
  }

  Future<void> _loadTmdb() async {
    if (appState.tmdbKey.isEmpty) return;
    try {
      final q = Uri.encodeQueryComponent(_name);
      final search = await Http.getJson(
        'https://api.themoviedb.org/3/search/multi?api_key=${appState.tmdbKey}&language=zh-CN&query=$q',
      );
      if (search is! Map ||
          search['results'] is! List ||
          (search['results'] as List).isEmpty)
        return;
      final first = ((search['results'] as List).first as Map)
          .cast<String, dynamic>();
      final type = '${first['media_type'] ?? 'movie'}';
      if (type != 'movie' && type != 'tv') return;
      final detail = await Http.getJson(
        'https://api.themoviedb.org/3/$type/${first['id']}?api_key=${appState.tmdbKey}&language=zh-CN&append_to_response=credits',
      );
      if (detail is Map && mounted) {
        setState(() {
          _tmdb = detail.cast<String, dynamic>();
          final credits = detail['credits'];
          if (credits is Map && credits['cast'] is List) {
            _cast = (credits['cast'] as List)
                .whereType<Map>()
                .take(15)
                .map((e) => e.cast<String, dynamic>())
                .toList();
          }
        });
      }
    } catch (_) {}
  }

  String get _backdrop {
    final b = _tmdb?['backdrop_path'];
    if (b != null && '$b'.isNotEmpty) {
      return 'https://image.tmdb.org/t/p/w780$b';
    }
    return _pic;
  }

  Future<void> _play(Episode ep) async {
    setState(() => _status = '解析播放地址…');
    try {
      final data = await Http.postJson('${widget.site.apiBase}/play', {
        'flag': ep.flag,
        'id': ep.id,
      });
      if (data is! Map) throw const HttpException('播放接口返回异常');
      final qualities = parsePlayUrls(data['url']);
      if (qualities.isEmpty) throw const HttpException('未返回播放地址');
      final url = qualities.first.$2;
      final parse = (data['parse'] as num?)?.toInt() ?? 0;
      final headers = <String, String>{};
      dynamic headerRaw = data['header'];
      if (headerRaw is String && headerRaw.trim().startsWith('{')) {
        try {
          headerRaw = jsonDecode(headerRaw);
        } catch (_) {}
      }
      if (headerRaw is Map) {
        headerRaw.forEach((k, v) => headers['$k'] = '$v');
      }
      await appState.addHistory({
        'siteKey': widget.site.key,
        'siteName': widget.site.name,
        'vodId': widget.vod.id,
        'name': _name,
        'pic': _pic,
        'epName': ep.name,
        'time': DateTime.now().millisecondsSinceEpoch,
      });
      if (!mounted) return;
      final direct =
          url.contains('.m3u8') ||
          url.contains('.mp4') ||
          url.contains('.mkv') ||
          parse == 0;
      if (appState.playerPref == 'webview' || parse == 1 && !direct) {
        Navigator.of(context).push(
          MaterialPageRoute(
            builder: (_) => WebPage(title: '$_name ${ep.name}', url: url),
          ),
        );
      } else {
        Navigator.of(context).push(
          MaterialPageRoute(
            builder: (_) => PlayerPage(
              title: '$_name ${ep.name}',
              url: url,
              headers: headers,
              qualities: qualities,
            ),
          ),
        );
      }
      setState(() => _status = '');
    } catch (e) {
      if (mounted) setState(() => _status = '失败：$e');
    }
  }

  void _showEpisodeDrawer() {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF17171E),
      builder: (_) => DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.7,
        builder: (_, ctrl) => Column(
          children: [
            Padding(
              padding: const EdgeInsets.all(14),
              child: Row(
                children: [
                  Text(
                    '选集 · $_flag（${_eps.length}）',
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  const Spacer(),
                  IconButton(
                    icon: const Icon(Icons.close),
                    onPressed: () => Navigator.pop(context),
                  ),
                ],
              ),
            ),
            Expanded(
              child: ListView.builder(
                controller: ctrl,
                itemCount: _eps.length,
                itemBuilder: (_, i) {
                  final ep = _eps[i];
                  return ListTile(
                    leading: CircleAvatar(child: Text('${i + 1}')),
                    title: Text(
                      ep.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    trailing: ep.size.isEmpty ? null : Text(ep.size),
                    onTap: () {
                      Navigator.pop(context);
                      _play(ep);
                    },
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final year = '${_vod['vod_year'] ?? widget.vod.year}';
    final score = _tmdb?['vote_average'] != null
        ? (_tmdb!['vote_average'] as num).toStringAsFixed(1)
        : '${_vod['vod_score'] ?? ''}';
    final overview = '${_tmdb?['overview'] ?? _vod['vod_content'] ?? ''}'
        .trim();
    final actors = '${_vod['vod_actor'] ?? ''}';
    final fav = appState.isFavorite(widget.site.key, widget.vod.id);
    return Scaffold(
      body: CustomScrollView(
        slivers: [
          SliverAppBar(
            expandedHeight: 300,
            pinned: true,
            actions: [
              IconButton(
                icon: Icon(
                  fav ? Icons.favorite : Icons.favorite_border,
                  color: fav ? Colors.red : null,
                ),
                onPressed: () async {
                  await appState.toggleFavorite({
                    'siteKey': widget.site.key,
                    'siteName': widget.site.name,
                    'vodId': widget.vod.id,
                    'name': _name,
                    'pic': _pic,
                  });
                  setState(() {});
                },
              ),
            ],
            flexibleSpace: FlexibleSpaceBar(
              background: Stack(
                fit: StackFit.expand,
                children: [
                  if (_backdrop.isNotEmpty)
                    Image.network(
                      _backdrop,
                      fit: BoxFit.cover,
                      errorBuilder: (_, _, _) =>
                          Container(color: Colors.grey.shade900),
                    ),
                  const DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [Colors.black26, Color(0xFF0E0E12)],
                        stops: [0.4, 1],
                      ),
                    ),
                  ),
                  Positioned(
                    left: 16,
                    right: 16,
                    bottom: 14,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          _name,
                          style: const TextStyle(
                            fontSize: 26,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        const SizedBox(height: 8),
                        Wrap(
                          spacing: 8,
                          children: [
                            if (year.isNotEmpty) _tag(year),
                            if (score.isNotEmpty && score != '0.0')
                              _tag('★ $score'),
                            if (_eps.isNotEmpty) _tag('共 ${_eps.length} 集'),
                            if ('${_vod['type_name'] ?? ''}'.isNotEmpty)
                              _tag('${_vod['type_name']}'),
                            if ('${_vod['vod_area'] ?? ''}'.isNotEmpty)
                              _tag('${_vod['vod_area']}'),
                          ],
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (_status.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: Text(
                        _status,
                        style: const TextStyle(color: Colors.amber),
                      ),
                    ),
                  Row(
                    children: [
                      Expanded(
                        child: FilledButton.icon(
                          onPressed: _eps.isEmpty
                              ? null
                              : () => _play(_eps.first),
                          icon: const Icon(Icons.play_arrow),
                          label: const Text('继续播放'),
                        ),
                      ),
                      const SizedBox(width: 10),
                      if (_lines.length > 1)
                        DropdownButton<String>(
                          value: _flag,
                          dropdownColor: const Color(0xFF1C1C24),
                          items: [
                            for (final f in _lines.keys)
                              DropdownMenuItem(value: f, child: Text(f)),
                          ],
                          onChanged: (v) => setState(() => _flag = v ?? _flag),
                        )
                      else if (_flag.isNotEmpty)
                        Chip(label: Text(_flag)),
                    ],
                  ),
                  if (_eps.isNotEmpty) ...[
                    const SizedBox(height: 18),
                    Row(
                      children: [
                        const Text(
                          '选集',
                          style: TextStyle(
                            fontSize: 17,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        const Spacer(),
                        TextButton(
                          onPressed: _showEpisodeDrawer,
                          child: const Text('全部 ›'),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    SizedBox(
                      height: 118,
                      child: ListView.builder(
                        scrollDirection: Axis.horizontal,
                        itemCount: _eps.length,
                        itemBuilder: (_, i) {
                          final ep = _eps[i];
                          return InkWell(
                            onTap: () => _play(ep),
                            child: Container(
                              width: 150,
                              margin: const EdgeInsets.only(right: 10),
                              decoration: BoxDecoration(
                                color: const Color(0xFF1C1C24),
                                borderRadius: BorderRadius.circular(10),
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  ClipRRect(
                                    borderRadius: const BorderRadius.vertical(
                                      top: Radius.circular(10),
                                    ),
                                    child: _backdrop.isEmpty
                                        ? Container(
                                            height: 64,
                                            color: Colors.grey.shade800,
                                          )
                                        : Image.network(
                                            _backdrop,
                                            height: 64,
                                            width: 150,
                                            fit: BoxFit.cover,
                                            errorBuilder: (_, _, _) =>
                                                Container(
                                                  height: 64,
                                                  color: Colors.grey.shade800,
                                                ),
                                          ),
                                  ),
                                  Padding(
                                    padding: const EdgeInsets.all(7),
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          '第 ${i + 1} 集',
                                          style: const TextStyle(
                                            fontWeight: FontWeight.bold,
                                          ),
                                        ),
                                        Text(
                                          ep.size.isEmpty ? ep.name : ep.size,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(
                                            fontSize: 11,
                                            color: Colors.grey,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                  ],
                  if (overview.isNotEmpty) ...[
                    const SizedBox(height: 18),
                    const Text(
                      '简介',
                      style: TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      overview,
                      style: const TextStyle(color: Colors.grey, height: 1.5),
                    ),
                  ],
                  if (_cast.isNotEmpty) ...[
                    const SizedBox(height: 18),
                    const Text(
                      '演职员',
                      style: TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    const SizedBox(height: 10),
                    SizedBox(
                      height: 96,
                      child: ListView.builder(
                        scrollDirection: Axis.horizontal,
                        itemCount: _cast.length,
                        itemBuilder: (_, i) {
                          final c = _cast[i];
                          final p = c['profile_path'];
                          return Container(
                            width: 72,
                            margin: const EdgeInsets.only(right: 10),
                            child: Column(
                              children: [
                                CircleAvatar(
                                  radius: 30,
                                  backgroundImage: p == null
                                      ? null
                                      : NetworkImage(
                                          'https://image.tmdb.org/t/p/w185$p',
                                        ),
                                  child: p == null
                                      ? const Icon(Icons.person)
                                      : null,
                                ),
                                const SizedBox(height: 5),
                                Text(
                                  '${c['name'] ?? ''}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(fontSize: 11),
                                ),
                                Text(
                                  '${c['character'] ?? ''}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: 10,
                                    color: Colors.grey,
                                  ),
                                ),
                              ],
                            ),
                          );
                        },
                      ),
                    ),
                  ] else if (actors.isNotEmpty) ...[
                    const SizedBox(height: 18),
                    const Text(
                      '演职员',
                      style: TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(actors, style: const TextStyle(color: Colors.grey)),
                  ],
                  const SizedBox(height: 30),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _tag(String t) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
    decoration: BoxDecoration(
      color: Colors.white.withValues(alpha: 0.14),
      borderRadius: BorderRadius.circular(6),
    ),
    child: Text(t, style: const TextStyle(fontSize: 12)),
  );
}

// ---------------- MPV 播放器 ----------------
class PlayerPage extends StatefulWidget {
  final String title;
  final String url;
  final Map<String, String> headers;
  final List<(String, String)> qualities;
  const PlayerPage({
    super.key,
    required this.title,
    required this.url,
    required this.headers,
    this.qualities = const [],
  });
  @override
  State<PlayerPage> createState() => _PlayerPageState();
}

class _PlayerPageState extends State<PlayerPage> {
  late final Player _player;
  late final VideoController _controller;
  String _error = '';
  late String _currentUrl;
  late String _currentLabel;

  void _open(String label, String url) {
    setState(() {
      _currentLabel = label;
      _currentUrl = url;
      _error = '';
    });
    final headers = <String, String>{
      'User-Agent':
          'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15',
      ...widget.headers,
    };
    _player.open(Media(url, httpHeaders: headers));
  }

  @override
  void initState() {
    super.initState();
    _player = Player(
      configuration: const PlayerConfiguration(
        title: 'CatPaw',
        bufferSize: 64 * 1024 * 1024,
      ),
    );
    _controller = VideoController(_player);
    _player.stream.error.listen((e) {
      if (mounted) setState(() => _error = e);
    });
    _currentUrl = widget.url;
    _currentLabel = widget.qualities.isNotEmpty
        ? widget.qualities.first.$1
        : '默认';
    _open(_currentLabel, _currentUrl);
  }

  @override
  void dispose() {
    _player.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        title: Text(widget.title, overflow: TextOverflow.ellipsis),
        backgroundColor: Colors.black,
      ),
      body: Column(
        children: [
          AspectRatio(
            aspectRatio: 16 / 9,
            child: Video(controller: _controller),
          ),
          if (widget.qualities.length > 1)
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 12, 14, 0),
              child: Wrap(
                spacing: 8,
                children: [
                  for (final q in widget.qualities)
                    ChoiceChip(
                      label: Text(q.$1),
                      selected: q.$2 == _currentUrl,
                      onSelected: (_) => _open(q.$1, q.$2),
                    ),
                ],
              ),
            ),
          if (_error.isNotEmpty)
            Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '播放出错：$_error',
                    style: const TextStyle(color: Colors.redAccent),
                  ),
                  const SizedBox(height: 8),
                  SelectableText(
                    _currentUrl,
                    style: const TextStyle(fontSize: 11, color: Colors.grey),
                  ),
                  const SizedBox(height: 10),
                  OutlinedButton(
                    onPressed: () => Navigator.of(context).pushReplacement(
                      MaterialPageRoute(
                        builder: (_) =>
                            WebPage(title: widget.title, url: _currentUrl),
                      ),
                    ),
                    child: const Text('用 WebView 打开'),
                  ),
                ],
              ),
            ),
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

// ---------------- TMDB ----------------
class TmdbTab extends StatefulWidget {
  const TmdbTab({super.key});
  @override
  State<TmdbTab> createState() => _TmdbTabState();
}

class _TmdbTabState extends State<TmdbTab> {
  List<Map<String, dynamic>> _items = [];
  String _status = '';
  bool _loading = false;
  String _kind = 'all'; // all | movie | tv
  final _pageCtrl = PageController(viewportFraction: 0.92);
  Timer? _timer;
  int _carousel = 0;

  @override
  void initState() {
    super.initState();
    appState.addListener(_onState);
    _load();
    _timer = Timer.periodic(const Duration(seconds: 4), (_) {
      if (!mounted || _items.isEmpty || !_pageCtrl.hasClients) return;
      _carousel = (_carousel + 1) % (_items.length > 5 ? 5 : _items.length);
      _pageCtrl.animateToPage(
        _carousel,
        duration: const Duration(milliseconds: 450),
        curve: Curves.easeOut,
      );
    });
  }

  @override
  void dispose() {
    appState.removeListener(_onState);
    _timer?.cancel();
    super.dispose();
  }

  void _onState() {
    if (mounted) setState(() {});
  }

  Future<void> _load() async {
    if (appState.tmdbKey.isEmpty) {
      setState(() => _status = 'no-key');
      return;
    }
    setState(() {
      _loading = true;
      _status = '';
    });
    try {
      final path = _kind == 'all'
          ? 'trending/all/day'
          : _kind == 'movie'
          ? 'movie/popular'
          : 'tv/popular';
      final data = await Http.getJson(
        'https://api.themoviedb.org/3/$path?api_key=${appState.tmdbKey}&language=zh-CN&page=1',
      );
      if (!mounted) return;
      setState(() {
        _items = (data is Map && data['results'] is List)
            ? (data['results'] as List)
                  .whereType<Map>()
                  .map((e) => e.cast<String, dynamic>())
                  .toList()
            : [];
        _loading = false;
        _status = _items.isEmpty ? '无数据' : '';
      });
    } catch (e) {
      if (mounted) {
        setState(() {
          _loading = false;
          _status = '失败：$e';
        });
      }
    }
  }

  String _title(Map<String, dynamic> m) => '${m['title'] ?? m['name'] ?? ''}';

  void _openTmdb(Map<String, dynamic> m) {
    Navigator.of(
      context,
    ).push(MaterialPageRoute(builder: (_) => TmdbDetailPage(item: m)));
  }

  @override
  Widget build(BuildContext context) {
    if (appState.tmdbKey.isEmpty) {
      return Scaffold(
        appBar: AppBar(title: const Text('TMDB')),
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(28),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.movie, size: 64, color: Colors.grey),
                const SizedBox(height: 14),
                const Text(
                  '还没填 TMDB API Key\n到「设置」页填写后，这里显示海报轮播和今日热门，详情页也会自动填充评分和演职员。\nKey 免费申请：themoviedb.org → 设置 → API',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: Colors.grey, height: 1.6),
                ),
              ],
            ),
          ),
        ),
      );
    }
    final carousel = _items.take(5).toList();
    return Scaffold(
      appBar: AppBar(
        title: const Text('TMDB'),
        actions: [
          IconButton(icon: const Icon(Icons.refresh), onPressed: _load),
        ],
      ),
      body: RefreshIndicator(
        onRefresh: _load,
        child: ListView(
          children: [
            SizedBox(
              height: 42,
              child: ListView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                children: [
                  for (final (k, label) in [
                    ('all', '今日热门'),
                    ('movie', '电影'),
                    ('tv', '剧集'),
                  ])
                    Padding(
                      padding: const EdgeInsets.only(right: 8, top: 6),
                      child: ChoiceChip(
                        label: Text(label),
                        selected: _kind == k,
                        onSelected: (_) {
                          setState(() => _kind = k);
                          _load();
                        },
                      ),
                    ),
                ],
              ),
            ),
            if (_loading) const LinearProgressIndicator(minHeight: 2),
            if (_status.isNotEmpty && _status != 'no-key')
              Padding(
                padding: const EdgeInsets.all(14),
                child: Text(
                  _status,
                  style: const TextStyle(color: Colors.amber),
                ),
              ),
            if (carousel.isNotEmpty)
              SizedBox(
                height: 210,
                child: PageView.builder(
                  controller: _pageCtrl,
                  itemCount: carousel.length,
                  onPageChanged: (i) => _carousel = i,
                  itemBuilder: (_, i) {
                    final m = carousel[i];
                    final b = m['backdrop_path'];
                    return InkWell(
                      onTap: () => _openTmdb(m),
                      child: Container(
                        margin: const EdgeInsets.symmetric(horizontal: 5),
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(14),
                          child: Stack(
                            fit: StackFit.expand,
                            children: [
                              if (b != null)
                                Image.network(
                                  'https://image.tmdb.org/t/p/w780$b',
                                  fit: BoxFit.cover,
                                  errorBuilder: (_, _, _) =>
                                      Container(color: Colors.grey.shade900),
                                ),
                              const DecoratedBox(
                                decoration: BoxDecoration(
                                  gradient: LinearGradient(
                                    begin: Alignment.topCenter,
                                    end: Alignment.bottomCenter,
                                    colors: [
                                      Colors.transparent,
                                      Colors.black87,
                                    ],
                                    stops: [0.45, 1],
                                  ),
                                ),
                              ),
                              Positioned(
                                left: 14,
                                right: 14,
                                bottom: 12,
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      _title(m),
                                      style: const TextStyle(
                                        fontSize: 20,
                                        fontWeight: FontWeight.bold,
                                      ),
                                    ),
                                    Text(
                                      '★ ${(m['vote_average'] as num? ?? 0).toStringAsFixed(1)}  ${m['release_date'] ?? m['first_air_date'] ?? ''}',
                                      style: const TextStyle(
                                        color: Colors.amber,
                                        fontSize: 12,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    );
                  },
                ),
              ),
            const Padding(
              padding: EdgeInsets.fromLTRB(14, 16, 14, 8),
              child: Text(
                '热门',
                style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold),
              ),
            ),
            GridView.builder(
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              padding: const EdgeInsets.all(10),
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 3,
                childAspectRatio: 0.52,
                crossAxisSpacing: 10,
                mainAxisSpacing: 12,
              ),
              itemCount: _items.length,
              itemBuilder: (_, i) {
                final m = _items[i];
                final p = m['poster_path'];
                return PosterCard(
                  vod: Vod(
                    '${m['id']}',
                    _title(m),
                    p == null ? '' : 'https://image.tmdb.org/t/p/w342$p',
                    '★ ${(m['vote_average'] as num? ?? 0).toStringAsFixed(1)}',
                    '${m['release_date'] ?? m['first_air_date'] ?? ''}'
                        .split('-')
                        .first,
                  ),
                  onTap: () => _openTmdb(m),
                );
              },
            ),
          ],
        ),
      ),
    );
  }
}

class TmdbDetailPage extends StatelessWidget {
  final Map<String, dynamic> item;
  const TmdbDetailPage({super.key, required this.item});

  @override
  Widget build(BuildContext context) {
    final title = '${item['title'] ?? item['name'] ?? ''}';
    final b = item['backdrop_path'];
    return Scaffold(
      appBar: AppBar(title: Text(title)),
      body: ListView(
        children: [
          if (b != null)
            Image.network(
              'https://image.tmdb.org/t/p/w780$b',
              height: 220,
              fit: BoxFit.cover,
              errorBuilder: (_, _, _) => const SizedBox.shrink(),
            ),
          Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: const TextStyle(
                    fontSize: 24,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  '★ ${(item['vote_average'] as num? ?? 0).toStringAsFixed(1)}  ${item['release_date'] ?? item['first_air_date'] ?? ''}',
                  style: const TextStyle(color: Colors.amber),
                ),
                const SizedBox(height: 12),
                Text(
                  '${item['overview'] ?? ''}',
                  style: const TextStyle(color: Colors.grey, height: 1.5),
                ),
                const SizedBox(height: 20),
                const Text(
                  '在站源中搜索播放',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 8),
                if (appState.sites.isEmpty)
                  const Text('站源未就绪', style: TextStyle(color: Colors.grey))
                else
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (final s in appState.sites.take(12))
                        OutlinedButton(
                          onPressed: () => Navigator.of(context).push(
                            MaterialPageRoute(
                              builder: (_) =>
                                  SiteSearchPage(site: s, keyword: title),
                            ),
                          ),
                          child: Text(s.name),
                        ),
                    ],
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class SiteSearchPage extends StatefulWidget {
  final Site site;
  final String keyword;
  const SiteSearchPage({super.key, required this.site, required this.keyword});
  @override
  State<SiteSearchPage> createState() => _SiteSearchPageState();
}

class _SiteSearchPageState extends State<SiteSearchPage> {
  List<Vod> _list = [];
  String _status = '搜索中…';

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      await Http.postJson('${widget.site.apiBase}/init', {});
    } catch (_) {}
    try {
      final data = await Http.postJson('${widget.site.apiBase}/search', {
        'wd': widget.keyword,
        'page': 1,
        'quick': false,
      });
      if (!mounted) return;
      setState(() {
        _list = (data is Map && data['list'] is List)
            ? (data['list'] as List)
                  .whereType<Map>()
                  .map((e) => Vod.fromJson(e.cast<String, dynamic>()))
                  .toList()
            : [];
        _status = _list.isEmpty ? '该站未搜到' : '';
      });
    } catch (e) {
      if (mounted) setState(() => _status = '失败：$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text('${widget.site.name} · ${widget.keyword}')),
      body: _list.isEmpty
          ? Center(child: Text(_status))
          : GridView.builder(
              padding: const EdgeInsets.all(10),
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 3,
                childAspectRatio: 0.52,
                crossAxisSpacing: 10,
                mainAxisSpacing: 12,
              ),
              itemCount: _list.length,
              itemBuilder: (_, i) => PosterCard(
                vod: _list[i],
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute(
                    builder: (_) =>
                        DetailPage(site: widget.site, vod: _list[i]),
                  ),
                ),
              ),
            ),
    );
  }
}

// ---------------- 媒体库 ----------------
class LibraryTab extends StatefulWidget {
  const LibraryTab({super.key});
  @override
  State<LibraryTab> createState() => _LibraryTabState();
}

class _LibraryTabState extends State<LibraryTab> {
  @override
  void initState() {
    super.initState();
    appState.addListener(_onState);
  }

  @override
  void dispose() {
    appState.removeListener(_onState);
    super.dispose();
  }

  void _onState() {
    if (mounted) setState(() {});
  }

  Widget _section(String title, List<Map<String, dynamic>> items) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 16, 14, 8),
          child: Text(
            title,
            style: const TextStyle(fontSize: 17, fontWeight: FontWeight.bold),
          ),
        ),
        if (items.isEmpty)
          const Padding(
            padding: EdgeInsets.symmetric(horizontal: 14),
            child: Text('暂无', style: TextStyle(color: Colors.grey)),
          )
        else
          GridView.builder(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            padding: const EdgeInsets.all(10),
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 3,
              childAspectRatio: 0.52,
              crossAxisSpacing: 10,
              mainAxisSpacing: 12,
            ),
            itemCount: items.length,
            itemBuilder: (_, i) {
              final it = items[i];
              return PosterCard(
                vod: Vod(
                  '${it['vodId']}',
                  '${it['name']}',
                  '${it['pic']}',
                  '${it['epName'] ?? it['siteName'] ?? ''}',
                ),
                onTap: () {
                  final site = appState.sites
                      .where((s) => s.key == it['siteKey'])
                      .firstOrNull;
                  if (site == null) return;
                  Navigator.of(context).push(
                    MaterialPageRoute(
                      builder: (_) => DetailPage(
                        site: site,
                        vod: Vod(
                          '${it['vodId']}',
                          '${it['name']}',
                          '${it['pic']}',
                          '',
                        ),
                      ),
                    ),
                  );
                },
              );
            },
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('媒体库')),
      body: ListView(
        children: [
          _section('继续观看', appState.history),
          _section('我的收藏', appState.favorites),
          const SizedBox(height: 24),
        ],
      ),
    );
  }
}

// ---------------- 设置 ----------------
class SettingsTab extends StatefulWidget {
  const SettingsTab({super.key});
  @override
  State<SettingsTab> createState() => _SettingsTabState();
}

class _SettingsTabState extends State<SettingsTab> {
  final _urlCtrl = TextEditingController();
  final _tmdbCtrl = TextEditingController();

  @override
  void initState() {
    super.initState();
    _urlCtrl.text = appState.sourceUrl;
    _tmdbCtrl.text = appState.tmdbKey;
    appState.addListener(_onState);
  }

  @override
  void dispose() {
    appState.removeListener(_onState);
    super.dispose();
  }

  void _onState() {
    if (mounted) setState(() {});
  }

  void _openWeb(String title, String path) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => WebPage(title: title, url: '$kBase$path'),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('设置')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text(appState.status, style: const TextStyle(color: Colors.grey)),
          const SizedBox(height: 16),
          const Text(
            '订阅管理',
            style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _urlCtrl,
            decoration: const InputDecoration(
              labelText: '源地址（index.js.md5）',
              border: OutlineInputBorder(),
              isDense: true,
            ),
          ),
          const SizedBox(height: 8),
          FilledButton(
            onPressed: appState.busy
                ? null
                : () {
                    appState.sourceUrl = _urlCtrl.text.trim();
                    appState.loadSource();
                  },
            child: const Text('重新加载源'),
          ),
          const SizedBox(height: 24),
          const Text(
            'TMDB 配置',
            style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _tmdbCtrl,
            obscureText: true,
            decoration: const InputDecoration(
              labelText: 'TMDB API Key',
              hintText: 'themoviedb.org 免费申请',
              border: OutlineInputBorder(),
              isDense: true,
            ),
          ),
          const SizedBox(height: 8),
          FilledButton(
            onPressed: () async {
              appState.tmdbKey = _tmdbCtrl.text.trim();
              await appState.savePref('tmdbKey', appState.tmdbKey);
              appState.setStatus(
                appState.tmdbKey.isEmpty ? 'TMDB Key 已清除' : 'TMDB Key 已保存',
              );
            },
            child: const Text('保存 TMDB Key'),
          ),
          const SizedBox(height: 24),
          const Text(
            '播放器',
            style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
          ),
          RadioListTile<String>(
            title: const Text('MPV（media_kit，推荐）'),
            value: 'mpv',
            groupValue: appState.playerPref,
            onChanged: (v) async {
              appState.playerPref = v!;
              await appState.savePref('playerPref', v);
              setState(() {});
            },
          ),
          RadioListTile<String>(
            title: const Text('WebView 嗅探'),
            value: 'webview',
            groupValue: appState.playerPref,
            onChanged: (v) async {
              appState.playerPref = v!;
              await appState.savePref('playerPref', v);
              setState(() {});
            },
          ),
          const SizedBox(height: 16),
          const Text(
            '源包工具',
            style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
          ),
          ListTile(
            leading: const Icon(Icons.home),
            title: const Text('源包首页'),
            onTap: () => _openWeb(
              '首页',
              appState.homePageUrl.isEmpty ? '/homepage' : appState.homePageUrl,
            ),
          ),
          ListTile(
            leading: const Icon(Icons.tune),
            title: const Text('通用配置（扫码登录/站源管理）'),
            onTap: () => _openWeb('通用配置', '/website'),
          ),
          ListTile(
            leading: const Icon(Icons.auto_awesome),
            title: const Text('AI助手'),
            onTap: () => _openWeb('AI助手', '/merged/ai-settings'),
          ),
          ListTile(
            leading: const Icon(Icons.lock),
            title: const Text('Cookie备份'),
            onTap: () => _openWeb('Cookie备份', '/merged/cookie-backup'),
          ),
          const SizedBox(height: 24),
          const Text(
            'CatPaw 壳 v0.2 · 第一阶段',
            style: TextStyle(color: Colors.grey, fontSize: 12),
          ),
        ],
      ),
    );
  }
}
