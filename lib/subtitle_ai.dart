part of 'main.dart';

// ============================================================
// 字幕搜索聚合（Assrt / 迅雷 / 字幕猫）+ AI 实时翻译
// Assrt 需用户自填 Token（assrt.net 用户面板），无 Token 跳过该源；
// 迅雷/字幕猫免登录。AI 翻译走用户自填 OpenAI 兼容 Key
// （DeepSeek 等），Key 只存本机 cfg，备份导出时剔除，绝不写死。
// ============================================================

class SubtitleHit {
  SubtitleHit({
    required this.source,
    required this.name,
    required this.detail,
    this.url = '',
    this.pageUrl = '',
    this.assrtId = '',
  });
  final String source; // Assrt / 迅雷 / 字幕猫
  final String name;
  final String detail;
  final String url; // 直链（迅雷/Assrt filelist）
  final String pageUrl; // 详情页（字幕猫/Assrt 待取详情）
  final String assrtId;
}

class SubtitleCue {
  SubtitleCue(this.start, this.end, this.text);
  final Duration start;
  final Duration end;
  final String text;
}

const _subUa =
    'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) '
    'AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1';

Future<List<int>> _subGetBytes(String url, {String referer = ''}) async {
  final client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 12)
    ..findProxy = (_) => 'DIRECT';
  client.badCertificateCallback = (c, h, p) {
    return cfgBool('ignoreSsl', false);
  };
  try {
    final req = await client.getUrl(Uri.parse(url));
    req.headers.set('User-Agent', _subUa);
    req.headers.set('Accept', '*/*');
    if (referer.isNotEmpty) req.headers.set('Referer', referer);
    final resp = await req.close().timeout(const Duration(seconds: 20));
    if (resp.statusCode != 200) {
      await resp.drain<void>().catchError((_) {});
      throw HttpException('HTTP ${resp.statusCode}');
    }
    final chunks = <int>[];
    await for (final c in resp.timeout(const Duration(seconds: 30))) {
      chunks.addAll(c);
      if (chunks.length > 32 * 1024 * 1024) {
        throw const HttpException('文件过大');
      }
    }
    return chunks;
  } finally {
    client.close(force: false);
  }
}

Future<String> _subGetText(String url, {String referer = ''}) async {
  final bytes = await _subGetBytes(url, referer: referer);
  return utf8.decode(bytes, allowMalformed: true);
}

String _stripHtml(String s) => s
    .replaceAll(RegExp(r'<[^>]+>'), ' ')
    .replaceAll('&amp;', '&')
    .replaceAll('&nbsp;', ' ')
    .replaceAll('&quot;', '"')
    .replaceAll('&#39;', "'")
    .replaceAll(RegExp(r'\s+'), ' ')
    .trim();

// ---------- 三源搜索（单源失败不阻断其他源） ----------

Future<List<SubtitleHit>> searchXunlei(String keyword) async {
  final url =
      'https://api-shoulei-ssl.xunlei.com/oracle/subtitle'
      '?name=${Uri.encodeQueryComponent(keyword)}';
  final data = jsonDecode(await _subGetText(url));
  final list = (data is Map ? data['data'] : null) as List? ?? const [];
  return [
    for (final e in list.whereType<Map>())
      if ('${e['url'] ?? ''}'.isNotEmpty)
        SubtitleHit(
          source: '迅雷',
          name: '${e['name'] ?? '字幕'}',
          detail:
              '${e['ext'] ?? ''} · ${e['languages'] ?? ''} · 评分 ${e['rate'] ?? '-'}',
          url: '${e['url']}',
        ),
  ];
}

Future<List<SubtitleHit>> searchSubtitleCat(String keyword) async {
  final url =
      'https://www.subtitlecat.com/index.php'
      '?search=${Uri.encodeQueryComponent(keyword)}';
  final html = await _subGetText(url);
  final hits = <SubtitleHit>[];
  final seen = <String>{};
  // 搜索结果行：<a href="/subs/xx/yy.html">标题</a>，附近有下载数/语言
  for (final m in RegExp(
    r'href="/?(subs/[^"]+\.html)"[^>]*>(.*?)</a>',
    dotAll: true,
  ).allMatches(html)) {
    final path = m.group(1)!;
    if (!seen.add(path)) continue;
    final name = _stripHtml(m.group(2)!);
    if (name.isEmpty) continue;
    // 行尾片段里找下载数
    final tail = html.substring(m.end, (m.end + 600).clamp(0, html.length));
    final dl = RegExp(r'(\d[\d,]*)\s*downloads?').firstMatch(tail);
    hits.add(
      SubtitleHit(
        source: '字幕猫',
        name: name,
        detail: dl != null ? '下载 ${dl.group(1)}' : '字幕猫',
        pageUrl: 'https://www.subtitlecat.com/$path',
      ),
    );
    if (hits.length >= 30) break;
  }
  return hits;
}

Future<List<SubtitleHit>> searchAssrt(String keyword) async {
  final token = cfgStr('assrtToken', '').trim();
  if (token.isEmpty) return const [];
  final url =
      'https://api.assrt.net/v1/sub/search'
      '?token=${Uri.encodeQueryComponent(token)}'
      '&q=${Uri.encodeQueryComponent(keyword)}&cnt=15';
  final data = jsonDecode(await _subGetText(url));
  if (data is! Map || data['status'] != 0) {
    throw HttpException(
      'Assrt: ${data is Map ? data['errmsg'] ?? data['status'] : '响应异常'}',
    );
  }
  final subs = ((data['sub'] as Map?)?['subs'] as List?) ?? const [];
  return [
    for (final e in subs.whereType<Map>())
      SubtitleHit(
        source: 'Assrt',
        name: '${e['native_name'] ?? e['videoname'] ?? '字幕'}',
        detail:
            '${e['subtype'] ?? ''} · ${((e['lang'] as Map?)?['desc'] ?? '')} · ${e['upload_time'] ?? ''}',
        assrtId: '${e['id'] ?? ''}',
      ),
  ];
}

/// 聚合搜索：三源并发，返回 (结果, 各源状态说明)。
Future<(List<SubtitleHit>, Map<String, String>)> searchSubtitlesAll(
  String keyword,
) async {
  final status = <String, String>{};
  Future<List<SubtitleHit>> run(
    String name,
    Future<List<SubtitleHit>> Function() f,
  ) async {
    try {
      final r = await f().timeout(const Duration(seconds: 20));
      status[name] = name == 'Assrt' && cfgStr('assrtToken', '').isEmpty
          ? '未填 Token 跳过'
          : '${r.length} 条';
      return r;
    } catch (e) {
      status[name] = '失败';
      AppLog.warn('字幕', '$name 搜索失败: $e');
      return const [];
    }
  }

  final results = await Future.wait([
    run('迅雷', () => searchXunlei(keyword)),
    run('字幕猫', () => searchSubtitleCat(keyword)),
    run('Assrt', () => searchAssrt(keyword)),
  ]);
  final all = results.expand((e) => e).toList();
  // 中文字幕优先
  int rank(SubtitleHit h) {
    final s = '${h.name} ${h.detail}'.toLowerCase();
    if (s.contains('简') ||
        s.contains('chs') ||
        s.contains('chi') ||
        s.contains('中文')) {
      return 0;
    }
    if (s.contains('繁') || s.contains('cht')) return 1;
    if (s.contains('英') || s.contains('eng')) return 3;
    return 2;
  }

  all.sort((a, b) => rank(a).compareTo(rank(b)));
  return (all, status);
}

// ---------- 下载：直链 / 字幕猫详情页 / Assrt 详情，zip 解包 ----------

Future<String> _resolveDownloadUrl(SubtitleHit hit) async {
  if (hit.url.isNotEmpty) return hit.url;
  if (hit.source == '字幕猫' && hit.pageUrl.isNotEmpty) {
    final html = await _subGetText(
      hit.pageUrl,
      referer: 'https://www.subtitlecat.com/',
    );
    // 详情页下载按钮：href="/subs/.../xxx.srt" 或 download 链接，
    // 优先中文（zh/chi/chs）文件
    final links = RegExp(
      r'href="([^"]+\.(?:srt|ass|ssa|vtt|zip|rar)(?:\?[^"]*)?)"',
      caseSensitive: false,
    ).allMatches(html).map((m) => m.group(1)!).toList();
    if (links.isEmpty) throw const HttpException('详情页没找到下载链接');
    links.sort((a, b) {
      int r(String s) {
        final l = s.toLowerCase();
        if (l.contains('zh') || l.contains('chi') || l.contains('chs')) {
          return 0;
        }
        if (l.contains('en')) return 2;
        return 1;
      }

      return r(a).compareTo(r(b));
    });
    final link = links.first;
    return link.startsWith('http')
        ? link
        : 'https://www.subtitlecat.com${link.startsWith('/') ? '' : '/'}$link';
  }
  if (hit.source == 'Assrt' && hit.assrtId.isNotEmpty) {
    final token = cfgStr('assrtToken', '').trim();
    final url =
        'https://api.assrt.net/v1/sub/detail'
        '?token=${Uri.encodeQueryComponent(token)}&id=${hit.assrtId}';
    final data = jsonDecode(await _subGetText(url));
    final subs = ((data as Map)['sub'] as Map?)?['subs'] as List? ?? const [];
    if (subs.isEmpty) throw const HttpException('Assrt 详情为空');
    final sub = subs.first as Map;
    final files = (sub['filelist'] as List?) ?? const [];
    final direct = files
        .whereType<Map>()
        .where(
          (f) => RegExp(
            r'\.(srt|ass|ssa|vtt)$',
            caseSensitive: false,
          ).hasMatch('${f['f'] ?? ''}'),
        )
        .toList();
    if (direct.isNotEmpty) {
      direct.sort((a, b) {
        int r(Map f) {
          final l = '${f['f']}'.toLowerCase();
          if (l.contains('chs') || l.contains('简') || l.contains('chi')) {
            return 0;
          }
          if (l.contains('cht') || l.contains('繁')) return 1;
          return 2;
        }

        return r(a).compareTo(r(b));
      });
      return '${direct.first['url']}';
    }
    if ('${sub['url'] ?? ''}'.isNotEmpty) return '${sub['url']}';
    throw const HttpException('Assrt 无可下载文件');
  }
  throw const HttpException('无下载地址');
}

/// 最小 zip 解析：取第一个字幕文件（store/deflate）。
(String, List<int>)? _unzipFirstSubtitle(List<int> bytes) {
  var off = 0;
  (String, List<int>)? best;
  int rank(String name) {
    final l = name.toLowerCase();
    if (l.contains('chs') || l.contains('简') || l.contains('chi')) return 0;
    if (l.contains('cht') || l.contains('繁')) return 1;
    return 2;
  }

  while (off + 30 <= bytes.length) {
    // local file header PK\x03\x04
    if (!(bytes[off] == 0x50 &&
        bytes[off + 1] == 0x4B &&
        bytes[off + 2] == 0x03 &&
        bytes[off + 3] == 0x04)) {
      break;
    }
    int u16(int i) => bytes[i] | (bytes[i + 1] << 8);
    int u32(int i) =>
        bytes[i] |
        (bytes[i + 1] << 8) |
        (bytes[i + 2] << 16) |
        (bytes[i + 3] << 24);
    final method = u16(off + 8);
    final compSize = u32(off + 18);
    final nameLen = u16(off + 26);
    final extraLen = u16(off + 28);
    final nameStart = off + 30;
    final dataStart = nameStart + nameLen + extraLen;
    if (dataStart + compSize > bytes.length) break;
    final name = utf8.decode(
      bytes.sublist(nameStart, nameStart + nameLen),
      allowMalformed: true,
    );
    final comp = bytes.sublist(dataStart, dataStart + compSize);
    if (RegExp(r'\.(srt|ass|ssa|vtt)$', caseSensitive: false).hasMatch(name)) {
      try {
        final data = method == 0 ? comp : ZLibDecoder(raw: true).convert(comp);
        if (best == null || rank(name) < rank(best.$1)) {
          best = (name, data);
        }
      } catch (_) {}
    }
    off = dataStart + compSize;
  }
  return best;
}

/// 下载字幕并落盘，返回 (本地路径, 解析出的 cues)。
Future<(String, List<SubtitleCue>)> downloadSubtitle(SubtitleHit hit) async {
  final url = await _resolveDownloadUrl(hit);
  var bytes = await _subGetBytes(
    url,
    referer: hit.source == '字幕猫' ? hit.pageUrl : '',
  );
  var ext = RegExp(
    r'\.(srt|ass|ssa|vtt|zip|rar)(?:\?|$)',
    caseSensitive: false,
  ).firstMatch(url)?.group(1)?.toLowerCase();
  // 按魔数判断压缩包
  final isZip =
      bytes.length > 4 &&
      bytes[0] == 0x50 &&
      bytes[1] == 0x4B &&
      bytes[2] == 0x03 &&
      bytes[3] == 0x04;
  final isRar =
      bytes.length > 4 &&
      bytes[0] == 0x52 &&
      bytes[1] == 0x61 &&
      bytes[2] == 0x72 &&
      bytes[3] == 0x21;
  if (isRar) throw const HttpException('该字幕是 RAR 包，暂不支持，换一条试试');
  if (isZip || ext == 'zip') {
    final inner = _unzipFirstSubtitle(bytes);
    if (inner == null) throw const HttpException('压缩包里没找到字幕文件');
    ext = inner.$1.split('.').last.toLowerCase();
    bytes = inner.$2;
  }
  ext ??= 'srt';
  if (ext == 'rar') throw const HttpException('该字幕是 RAR 包，暂不支持，换一条试试');
  // GBK 字幕转 UTF-8 尽力而为：utf8 解码出现大量替换符时保留原字节
  // 交给 MPV（sub-codepage 自动探测），cues 解析可能乱码但不阻断播放。
  final dir = await getApplicationDocumentsDirectory();
  final subDir = Directory('${dir.path}/subtitles');
  await subDir.create(recursive: true);
  final safe = hit.name.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
  final file = File(
    '${subDir.path}/${DateTime.now().millisecondsSinceEpoch}-$safe.$ext',
  );
  await file.writeAsBytes(bytes, flush: true);
  final text = utf8.decode(bytes, allowMalformed: true);
  final cues = parseSubtitleCues(text, ext);
  AppLog.info('字幕', '已下载 ${hit.source}「${hit.name}」$ext cues=${cues.length}');
  return (file.path, cues);
}

// ---------- 字幕解析（srt/vtt/ass）供 AI 预译与同步显示 ----------

Duration _parseSubTime(String s) {
  final m = RegExp(r'(\d+):(\d{2}):(\d{2})[.,](\d{1,3})').firstMatch(s.trim());
  if (m == null) return Duration.zero;
  return Duration(
    hours: int.parse(m.group(1)!),
    minutes: int.parse(m.group(2)!),
    seconds: int.parse(m.group(3)!),
    milliseconds: int.parse(m.group(4)!.padRight(3, '0')),
  );
}

String _cleanCueText(String s) => s
    .replaceAll(RegExp(r'\{[^}]*\}'), '')
    .replaceAll(RegExp(r'<[^>]+>'), '')
    .replaceAll(r'\N', '\n')
    .replaceAll(r'\n', '\n')
    .trim();

List<SubtitleCue> parseSubtitleCues(String text, String ext) {
  final cues = <SubtitleCue>[];
  final normalized = text.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
  if (ext == 'ass' || ext == 'ssa' || normalized.contains('[Events]')) {
    for (final line in normalized.split('\n')) {
      if (!line.startsWith('Dialogue:')) continue;
      final parts = line.substring(9).split(',');
      if (parts.length < 10) continue;
      final start = _parseSubTime('0:${parts[1].trim()}');
      final end = _parseSubTime('0:${parts[2].trim()}');
      final body = _cleanCueText(parts.sublist(9).join(','));
      if (body.isNotEmpty) cues.add(SubtitleCue(start, end, body));
    }
  } else {
    final blocks = normalized.split(RegExp(r'\n\s*\n'));
    for (final block in blocks) {
      final lines = block.trim().split('\n');
      final idx = lines.indexWhere((l) => l.contains('-->'));
      if (idx < 0) continue;
      final times = lines[idx].split('-->');
      if (times.length < 2) continue;
      final body = _cleanCueText(lines.sublist(idx + 1).join('\n'));
      if (body.isEmpty) continue;
      cues.add(
        SubtitleCue(_parseSubTime(times[0]), _parseSubTime(times[1]), body),
      );
    }
  }
  cues.sort((a, b) => a.start.compareTo(b.start));
  return cues;
}

// ---------- AI 实时翻译（OpenAI 兼容，用户自填 Key） ----------

class AiTranslator {
  static final Map<String, String> _cache = {};
  static final Map<String, Future<String?>> _inflight = {};

  static bool get configured => cfgStr('aiKey', '').trim().isNotEmpty;
  static String get _base {
    var b = cfgStr('aiBaseUrl', 'https://api.deepseek.com/v1').trim();
    if (b.endsWith('/')) b = b.substring(0, b.length - 1);
    return b;
  }

  static String get _model => cfgStr('aiModel', 'deepseek-chat').trim();
  static String get target => cfgStr('aiTargetLang', '简体中文').trim();

  /// 目标中文且原文已是中文时跳过，省 Key 额度。
  static bool needsTranslate(String text) {
    final t = text.trim();
    if (t.isEmpty) return false;
    if (target.contains('中文')) {
      final han = RegExp(r'[\u4e00-\u9fff]').allMatches(t).length;
      if (han >= t.length * 0.3) return false;
    }
    return true;
  }

  static Future<String?> _chat(String system, String user) async {
    final key = cfgStr('aiKey', '').trim();
    if (key.isEmpty) return null;
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 10)
      ..findProxy = (_) => 'DIRECT';
    client.badCertificateCallback = (c, h, p) {
      return cfgBool('ignoreSsl', false);
    };
    try {
      final req = await client.postUrl(Uri.parse('$_base/chat/completions'));
      req.headers.set('Content-Type', 'application/json');
      req.headers.set('Authorization', 'Bearer $key');
      req.add(
        utf8.encode(
          jsonEncode({
            'model': _model,
            'temperature': 0.2,
            'messages': [
              {'role': 'system', 'content': system},
              {'role': 'user', 'content': user},
            ],
          }),
        ),
      );
      final resp = await req.close().timeout(const Duration(seconds: 25));
      final body = await utf8.decodeStream(
        resp.timeout(const Duration(seconds: 25)),
      );
      if (resp.statusCode != 200) {
        AppLog.warn('AI翻译', 'HTTP ${resp.statusCode}');
        return null;
      }
      final data = jsonDecode(body);
      final content =
          (((data as Map)['choices'] as List?)?.first as Map?)?['message']
              as Map?;
      return '${content?['content'] ?? ''}'.trim();
    } catch (e) {
      AppLog.warn('AI翻译', '请求失败: $e');
      return null;
    } finally {
      client.close(force: false);
    }
  }

  /// 单句实时翻译（内嵌字幕轨用），带缓存与在途去重。
  static Future<String?> translateLine(String text) {
    final t = text.trim();
    if (!needsTranslate(t)) return Future.value(null);
    final hit = _cache[t];
    if (hit != null) return Future.value(hit);
    return _inflight.putIfAbsent(t, () async {
      try {
        final r = await _chat(
          '你是字幕翻译。把用户给的字幕翻成$target，只输出译文，'
          '保留换行，不要解释，不要加引号。',
          t,
        );
        if (r != null && r.isNotEmpty) {
          if (_cache.length > 500) _cache.clear();
          _cache[t] = r;
        }
        return r;
      } finally {
        _inflight.remove(t);
      }
    });
  }

  /// 批量预译（外挂字幕 cues 用）：一次请求翻多句，JSON 数组对齐。
  static Future<Map<String, String>> translateBatch(List<String> lines) async {
    final todo = lines
        .map((e) => e.trim())
        .where((e) => needsTranslate(e) && !_cache.containsKey(e))
        .toSet()
        .toList();
    if (todo.isEmpty) {
      return {
        for (final l in lines)
          if (_cache[l.trim()] != null) l.trim(): _cache[l.trim()]!,
      };
    }
    final r = await _chat(
      '你是字幕翻译。用户给 JSON 字符串数组，逐句翻成$target，'
      '只输出等长 JSON 字符串数组，不要解释、不要代码块标记。',
      jsonEncode(todo),
    );
    if (r != null) {
      try {
        final cleaned = r
            .replaceAll(RegExp(r'^```(?:json)?\s*'), '')
            .replaceAll(RegExp(r'\s*```$'), '');
        final arr = jsonDecode(cleaned) as List;
        for (var i = 0; i < todo.length && i < arr.length; i++) {
          final v = '${arr[i]}'.trim();
          if (v.isNotEmpty) _cache[todo[i]] = v;
        }
      } catch (e) {
        AppLog.warn('AI翻译', '批量结果解析失败: $e');
      }
    }
    return {
      for (final l in lines)
        if (_cache[l.trim()] != null) l.trim(): _cache[l.trim()]!,
    };
  }

  static String? cached(String text) => _cache[text.trim()];
}
