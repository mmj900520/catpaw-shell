import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show ScrollDirection;
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_hdr/media_kit_hdr.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:webview_flutter/webview_flutter.dart';

part 'settings_pages.dart';
part 'subtitle_ai.dart';

// ============================================================
// 运行实时日志（查 BUG 用）：结构化条目 + 环形上限，防爆内存。
// 分类：服务/请求/Node/播放/Dart。写入前脱敏：URL 去 query、
// token/cookie/key 类参数打码、单条截断，签名直链不进日志。
// ============================================================
enum LogLevel { debug, info, warn, error }

class _SkipUpdateCheck implements Exception {
  const _SkipUpdateCheck();
}

class LogEntry {
  LogEntry(this.time, this.level, this.cat, this.msg);
  DateTime time;
  final LogLevel level;
  final String cat;
  final String msg;
  int repeat = 1;
  String get levelName => switch (level) {
    LogLevel.debug => 'DEBUG',
    LogLevel.info => 'INFO',
    LogLevel.warn => 'WARN',
    LogLevel.error => 'ERROR',
  };
  String get clock {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${two(time.hour)}:${two(time.minute)}:${two(time.second)}';
  }

  String get line =>
      '$clock [$levelName][$cat] $msg${repeat > 1 ? ' (x$repeat)' : ''}';
}

class AppLog {
  static const int maxEntries = 1000;
  static final List<LogEntry> entries = [];
  static final ValueNotifier<int> revision = ValueNotifier<int>(0);

  static String sanitize(String s) {
    // fastify 错误栈会把整份蜘蛛源码编码进 data: URI，日志里只留标记
    var out = s.replaceAll(RegExp('data:[^\\s"\')\\]]+'), 'data:…(已省略)');
    out = out.replaceAllMapped(
      RegExp(
        r'https?://[^\s"'
        "'"
        r')\]]+',
      ),
      (m) {
        final u = m.group(0)!;
        final q = u.indexOf('?');
        return q > 0 ? '${u.substring(0, q)}?…(已脱敏)' : u;
      },
    );
    out = out.replaceAllMapped(
      RegExp(
        r'(token|cookie|password|passwd|api[_-]?key|authorization|secret)\s*[:=]\s*[^\s,;]+',
        caseSensitive: false,
      ),
      (m) => '${m.group(1)}=***(已脱敏)',
    );
    if (out.length > 2000) out = '${out.substring(0, 2000)}…(截断)';
    return out;
  }

  static void add(LogLevel level, String cat, String msg) {
    if (appState.cfg['logEnabled'] == false) return;
    final clean = sanitize(msg.trim());
    if (clean.isEmpty) return;
    final now = DateTime.now();
    // 60 秒内同分类同内容合并计数（Node 警告与 INFO 交错出现，
    // 只比最后一条合并不了，会刷屏）
    for (var i = entries.length - 1; i >= 0 && i >= entries.length - 200; i--) {
      final e = entries[i];
      if (now.difference(e.time) > const Duration(seconds: 60)) break;
      if (e.cat == cat && e.msg == clean && e.level == level) {
        e.repeat++;
        e.time = now;
        revision.value++;
        return;
      }
    }
    entries.add(LogEntry(now, level, cat, clean));
    if (entries.length > maxEntries) {
      entries.removeRange(0, entries.length - maxEntries);
    }
    revision.value++;
  }

  static void debug(String cat, String msg) => add(LogLevel.debug, cat, msg);
  static void info(String cat, String msg) => add(LogLevel.info, cat, msg);
  static void warn(String cat, String msg) => add(LogLevel.warn, cat, msg);
  static void error(String cat, String msg) => add(LogLevel.error, cat, msg);

  static void clear() {
    entries.clear();
    revision.value++;
  }

  static String dump([Iterable<LogEntry>? list]) =>
      (list ?? entries).map((e) => e.line).join('\n');

  // ---- Node 日志回读：bootstrap 把 console 输出追加到 node.log ----
  static int _nodeOffset = 0;
  static String _nodePartial = '';
  static bool _ingesting = false;

  static Future<void> ingestNode() async {
    if (_ingesting || NodeEngine.dataDir.isEmpty) return;
    _ingesting = true;
    try {
      final f = File('${NodeEngine.dataDir}/node.log');
      if (!await f.exists()) return;
      final len = await f.length();
      if (len < _nodeOffset) {
        _nodeOffset = 0;
        _nodePartial = '';
      }
      if (len == _nodeOffset) return;
      // 只读最近一段，防日志文件过大卡 UI；首次回读只取尾部 64KB
      final cap = _nodeOffset == 0 ? 64 * 1024 : 256 * 1024;
      final start = len - _nodeOffset > cap ? len - cap : _nodeOffset;
      final raf = await f.open();
      try {
        await raf.setPosition(start);
        final bytes = await raf.read(len - start);
        _nodeOffset = len;
        final text = _nodePartial + utf8.decode(bytes, allowMalformed: true);
        final lines = text.split('\n');
        _nodePartial = lines.removeLast();
        for (final raw in lines) {
          final line = raw.trim();
          if (line.isEmpty) continue;
          // 格式：[HH:mm:ss][LEVEL] 内容（bootstrap 写入）
          final m = RegExp(
            r'^\[(\d{2}:\d{2}:\d{2})\]\[(DEBUG|INFO|WARN|ERROR)\]\s?(.*)$',
          ).firstMatch(line);
          var level = switch (m?.group(2)) {
            'ERROR' => LogLevel.error,
            'WARN' => LogLevel.warn,
            'DEBUG' => LogLevel.debug,
            _ => LogLevel.info,
          };
          final body = m?.group(3) ?? line;
          // Node 自身 Warning（ES module 提示等）不是错误，降为 WARN
          if (body.contains('Warning:') || body.startsWith('(node:')) {
            level = LogLevel.warn;
          }
          add(level, 'Node', body);
        }
      } finally {
        await raf.close();
      }
    } catch (_) {
      // 日志回读失败不能影响 App 本身
    } finally {
      _ingesting = false;
    }
  }
}

// ============================================================
// 主题：多配色预设（深/浅各一套底色）+ 外观模式跟随系统可选。
// 播放器/海报徽章恒深色，不随主题变。
// ============================================================
class ThemePreset {
  const ThemePreset(
    this.id,
    this.name,
    this.accent,
    this.darkScaffold,
    this.darkSurface,
    this.lightScaffold,
    this.lightSurface,
  );
  final String id;
  final String name;
  final int accent;
  final int darkScaffold;
  final int darkSurface;
  final int lightScaffold;
  final int lightSurface;
}

const kThemePresets = <ThemePreset>[
  ThemePreset(
    'midnight',
    '深空黑',
    0xFF2F7CF6,
    0xFF000000,
    0xFF1A1A1E,
    0xFFF4F4F6,
    0xFFFFFFFF,
  ),
  ThemePreset(
    'ocean',
    '深海蓝',
    0xFF0EA5E9,
    0xFF06121F,
    0xFF0E2233,
    0xFFEFF6FC,
    0xFFFFFFFF,
  ),
  ThemePreset(
    'violet',
    '紫夜',
    0xFF8B5CF6,
    0xFF120A24,
    0xFF20153D,
    0xFFF5F1FD,
    0xFFFFFFFF,
  ),
  ThemePreset(
    'forest',
    '墨绿',
    0xFF22C55E,
    0xFF06150D,
    0xFF10241A,
    0xFFEFF7F1,
    0xFFFFFFFF,
  ),
  ThemePreset(
    'amber',
    '暖橙',
    0xFFF97316,
    0xFF1A0F06,
    0xFF2A1B0E,
    0xFFFBF4EC,
    0xFFFFFFFF,
  ),
  ThemePreset(
    'sakura',
    '樱粉',
    0xFFEC4899,
    0xFF1C0A14,
    0xFF2D1424,
    0xFFFDF1F6,
    0xFFFFFFFF,
  ),
];

ThemePreset currentPreset() {
  final id = appState.cfg['themePreset'];
  return kThemePresets.firstWhere(
    (p) => p.id == id,
    orElse: () => kThemePresets.first,
  );
}

/// 外观模式：dark（默认，保持原观感）/ light / system 跟随系统
ThemeMode currentThemeMode() => switch (appState.cfg['themeMode']) {
  'light' => ThemeMode.light,
  'system' => ThemeMode.system,
  _ => ThemeMode.dark,
};

bool shellIsDark() => switch (currentThemeMode()) {
  ThemeMode.dark => true,
  ThemeMode.light => false,
  ThemeMode.system =>
    ui.PlatformDispatcher.instance.platformBrightness == Brightness.dark,
};

Color shellScaffold() {
  final p = currentPreset();
  return Color(shellIsDark() ? p.darkScaffold : p.lightScaffold);
}

Color shellSurface() {
  final p = currentPreset();
  return Color(shellIsDark() ? p.darkSurface : p.lightSurface);
}

/// 真实清透玻璃：单一极薄 tint + 细高光边，无多层渐变/彩色叠影。
/// dark=null 跟随主题；详情/播放器恒深色传 true。tint 给选中/主按钮染色。
BoxDecoration glassDeco({
  double radius = 20,
  bool? dark,
  Color? tint,
  Color? borderColor,
  bool clear = false,
}) {
  final d = dark ?? shellIsDark();
  return BoxDecoration(
    color: clear
        ? Colors.white.withValues(alpha: 0.08)
        : tint != null
        ? tint.withValues(alpha: 0.85)
        : Colors.white.withValues(alpha: d ? 0.10 : 0.45),
    borderRadius: BorderRadius.circular(radius),
    border: Border.all(
      color: borderColor ?? Colors.white.withValues(alpha: d ? 0.35 : 0.65),
      width: 0.8,
    ),
    boxShadow: [
      BoxShadow(
        color: Colors.black.withValues(alpha: d ? 0.18 : 0.08),
        blurRadius: 12,
        offset: const Offset(0, 4),
      ),
    ],
  );
}

/// 真毛玻璃：单一 BackdropFilter 模糊 + 轻微饱和，极薄白 tint。
/// 用于底栏/详情返回四图标/顶栏等浮层；列表卡片只用 glassDeco 防卡顿。
class Glass extends StatelessWidget {
  final Widget child;
  final double radius;
  final bool? dark;
  final Color? tint;
  final bool clear;
  const Glass({
    super.key,
    required this.child,
    this.radius = 20,
    this.dark,
    this.tint,
    this.clear = false,
  });
  @override
  Widget build(BuildContext context) {
    const sat = 1.15;
    const lumR = 0.2126, lumG = 0.7152, lumB = 0.0722;
    final filter = ui.ImageFilter.compose(
      outer: ui.ImageFilter.blur(sigmaX: 20, sigmaY: 20),
      inner: const ui.ColorFilter.matrix(<double>[
        lumR + (1 - lumR) * sat,
        lumG - lumG * sat,
        lumB - lumB * sat,
        0,
        0,
        lumR - lumR * sat,
        lumG + (1 - lumG) * sat,
        lumB - lumB * sat,
        0,
        0,
        lumR - lumR * sat,
        lumG - lumG * sat,
        lumB + (1 - lumB) * sat,
        0,
        0,
        0,
        0,
        0,
        1,
        0,
      ]),
    );
    return ClipRRect(
      borderRadius: BorderRadius.circular(radius),
      child: BackdropFilter(
        filter: filter,
        child: Container(
          decoration: glassDeco(
            radius: radius,
            dark: dark,
            tint: tint,
            clear: clear,
          ),
          child: child,
        ),
      ),
    );
  }
}

/// 纯色背景（已去掉彩色光晕叠影，玻璃只模糊真实内容）。
class AmbientGlassBackground extends StatelessWidget {
  final Widget child;
  const AmbientGlassBackground({super.key, required this.child});
  @override
  Widget build(BuildContext context) {
    return ColoredBox(color: shellScaffold(), child: child);
  }
}

ThemeData shellTheme(Brightness brightness) {
  final p = currentPreset();
  final dark = brightness == Brightness.dark;
  final surface = Color(dark ? p.darkSurface : p.lightSurface);
  final accent = Color(cfgInt('accent', p.accent));
  final base = dark
      ? ThemeData.dark(useMaterial3: true)
      : ThemeData.light(useMaterial3: true);
  return base.copyWith(
    scaffoldBackgroundColor: Colors.transparent,
    colorScheme: (dark ? const ColorScheme.dark() : const ColorScheme.light())
        .copyWith(primary: accent, surface: surface),
    // 全框架液态玻璃：顶栏/卡片/按钮/弹窗/菜单统一半透明+高光边，
    // 透出环境光晕背景；浮层真模糊由 Glass 组件负责。
    appBarTheme: AppBarTheme(
      backgroundColor: (dark ? Colors.white : Colors.white).withValues(
        alpha: dark ? 0.07 : 0.42,
      ),
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      centerTitle: true,
      shape: Border(
        bottom: BorderSide(
          color: Colors.white.withValues(alpha: dark ? 0.28 : 0.75),
          width: 0.9,
        ),
      ),
      titleTextStyle: TextStyle(
        fontSize: 16,
        fontWeight: FontWeight.w600,
        color: dark ? Colors.white : Colors.black87,
      ),
      iconTheme: IconThemeData(color: dark ? Colors.white : Colors.black87),
    ),
    cardColor: surface.withValues(alpha: dark ? 0.55 : 0.62),
    cardTheme: CardThemeData(
      color: surface.withValues(alpha: dark ? 0.55 : 0.62),
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(18),
        side: BorderSide(
          color: Colors.white.withValues(alpha: dark ? 0.30 : 0.80),
          width: 0.9,
        ),
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        backgroundColor: accent.withValues(alpha: 0.78),
        foregroundColor: Colors.white,
        side: BorderSide(
          color: Colors.white.withValues(alpha: 0.55),
          width: 0.9,
        ),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
      ),
    ),
    elevatedButtonTheme: ElevatedButtonThemeData(
      style: ElevatedButton.styleFrom(
        backgroundColor: (dark ? Colors.white : Colors.white).withValues(
          alpha: dark ? 0.16 : 0.55,
        ),
        foregroundColor: dark ? Colors.white : Colors.black87,
        elevation: 0,
        side: BorderSide(
          color: Colors.white.withValues(alpha: dark ? 0.38 : 0.85),
          width: 0.9,
        ),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        backgroundColor: Colors.white.withValues(alpha: dark ? 0.08 : 0.35),
        side: BorderSide(
          color: Colors.white.withValues(alpha: dark ? 0.40 : 0.85),
          width: 0.9,
        ),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
      ),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: surface.withValues(alpha: dark ? 0.88 : 0.92),
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(24),
        side: BorderSide(
          color: Colors.white.withValues(alpha: dark ? 0.35 : 0.85),
          width: 1,
        ),
      ),
    ),
    bottomSheetTheme: BottomSheetThemeData(
      backgroundColor: surface.withValues(alpha: dark ? 0.90 : 0.94),
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
        side: BorderSide(
          color: Colors.white.withValues(alpha: dark ? 0.32 : 0.85),
          width: 1,
        ),
      ),
    ),
    popupMenuTheme: PopupMenuThemeData(
      color: surface.withValues(alpha: dark ? 0.92 : 0.95),
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(18),
        side: BorderSide(
          color: Colors.white.withValues(alpha: dark ? 0.30 : 0.80),
          width: 0.9,
        ),
      ),
    ),
    chipTheme: ChipThemeData(
      backgroundColor: Colors.white.withValues(alpha: dark ? 0.12 : 0.45),
      selectedColor: accent.withValues(alpha: 0.78),
      side: BorderSide(
        color: Colors.white.withValues(alpha: dark ? 0.32 : 0.80),
        width: 0.9,
      ),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: Colors.white.withValues(alpha: dark ? 0.10 : 0.45),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(16),
        borderSide: BorderSide(
          color: Colors.white.withValues(alpha: dark ? 0.32 : 0.80),
        ),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(16),
        borderSide: BorderSide(
          color: Colors.white.withValues(alpha: dark ? 0.32 : 0.80),
        ),
      ),
    ),
    // 每个功能按键都包玻璃：图标钮/文字钮/分段钮/悬浮钮统一
    iconButtonTheme: IconButtonThemeData(
      style: IconButton.styleFrom(
        backgroundColor: Colors.white.withValues(alpha: dark ? 0.13 : 0.50),
        foregroundColor: dark ? Colors.white : Colors.black87,
        side: BorderSide(
          color: Colors.white.withValues(alpha: dark ? 0.36 : 0.85),
          width: 0.9,
        ),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        backgroundColor: Colors.white.withValues(alpha: dark ? 0.09 : 0.38),
        side: BorderSide(
          color: Colors.white.withValues(alpha: dark ? 0.30 : 0.80),
          width: 0.8,
        ),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      ),
    ),
    segmentedButtonTheme: SegmentedButtonThemeData(
      style: SegmentedButton.styleFrom(
        backgroundColor: Colors.white.withValues(alpha: dark ? 0.10 : 0.42),
        selectedBackgroundColor: accent.withValues(alpha: 0.78),
        side: BorderSide(
          color: Colors.white.withValues(alpha: dark ? 0.34 : 0.82),
          width: 0.9,
        ),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      ),
    ),
    floatingActionButtonTheme: FloatingActionButtonThemeData(
      backgroundColor: accent.withValues(alpha: 0.82),
      foregroundColor: Colors.white,
      elevation: 6,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(20),
        side: BorderSide(
          color: Colors.white.withValues(alpha: 0.55),
          width: 0.9,
        ),
      ),
    ),
    switchTheme: SwitchThemeData(
      thumbColor: WidgetStatePropertyAll(Colors.white.withValues(alpha: 0.95)),
      trackColor: WidgetStateProperty.resolveWith(
        (st) => st.contains(WidgetState.selected)
            ? accent.withValues(alpha: 0.80)
            : Colors.white.withValues(alpha: dark ? 0.16 : 0.45),
      ),
      trackOutlineColor: WidgetStatePropertyAll(
        Colors.white.withValues(alpha: dark ? 0.36 : 0.85),
      ),
    ),
    dividerColor: dark
        ? Colors.white.withValues(alpha: 0.08)
        : Colors.black.withValues(alpha: 0.08),
    dividerTheme: DividerThemeData(
      color: dark
          ? Colors.white.withValues(alpha: 0.08)
          : Colors.black.withValues(alpha: 0.08),
      thickness: 0.5,
      space: 1,
    ),
  );
}

const String kDefaultSourceUrl =
    'https://raw.githubusercontent.com/mmj900520/catpaw-uzn/refs/heads/main/dist/index.js.md5';
const String kDefaultSourceName = '小蛋源';
const int kNodePort = 9978;

/// 本地 Node 服务地址。端口是动态的：服务重启后可能换端口，
/// 以 NodeEngine.currentPort 为准（bootstrap 写 port.txt，健康检查时同步）。
String get kBase => NodeEngine.base;

/// 播放地址解析：站源 play 接口的 url 可能是
/// - 字符串：单个地址
/// - 数组：[画质名, 地址, 画质名, 地址, ...]（TVBox 画质格式，如夸克/UC 原画）
/// - 数组：[地址, 地址, ...] 或 [{name/url}, ...]
/// 返回 (画质名, 地址) 列表，优先原画排前面。
List<(String, String)> parsePlayUrls(dynamic raw) {
  final out = <(String, String)>[];
  bool isUrl(String s) => s.startsWith('http://') || s.startsWith('https://');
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
      final parts = inner.split(
        RegExp(r',\s*(?=https?://)|,\s*(?=[^\s,]+,\s*https?://)'),
      );
      // 简单切分失败时退回正则提取所有 URL
      final urls = RegExp(r'https?://[^\s,\]]+').allMatches(s).toList();
      if (urls.isNotEmpty) {
        for (final m in urls) {
          final before = s.substring(0, m.start);
          final labelMatch = RegExp(r'([^\s,\[\]]+),\s*$').firstMatch(before);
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
        add(
          '${item['name'] ?? item['label'] ?? '默认'}',
          '${item['url'] ?? item['value'] ?? ''}',
        );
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
  // Dart 错误全量进运行日志，查 BUG 时不用连电脑看控制台。
  final origDebugPrint = debugPrint;
  debugPrint = (String? message, {int? wrapWidth}) {
    if (message != null && message.isNotEmpty) {
      AppLog.debug('Dart', message);
    }
    origDebugPrint(message, wrapWidth: wrapWidth);
  };
  FlutterError.onError = (details) {
    AppLog.error(
      'Dart',
      'FlutterError: ${details.exceptionAsString()}\n${details.stack ?? ''}',
    );
    FlutterError.presentError(details);
  };
  ui.PlatformDispatcher.instance.onError = (error, stack) {
    AppLog.error('Dart', '未捕获异常: $error\n$stack');
    return true;
  };
  MediaKit.ensureInitialized();
  AppLog.info('服务', 'App 启动');
  runZonedGuarded(
    () => runApp(const ShellApp()),
    (error, stack) => AppLog.error('Dart', 'Zone 异常: $error\n$stack'),
  );
}

class ShellApp extends StatelessWidget {
  const ShellApp({super.key});
  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: appState,
      builder: (context, _) => MaterialApp(
        title: '小蛋',
        debugShowCheckedModeBanner: false,
        builder: (context, child) {
          final mq = MediaQuery.of(context);
          return MediaQuery(
            data: mq.copyWith(
              textScaler: TextScaler.linear(cfgNum('fontScale', 1.0)),
            ),
            child: AmbientGlassBackground(child: child ?? const SizedBox()),
          );
        },
        theme: shellTheme(Brightness.light),
        darkTheme: shellTheme(Brightness.dark),
        themeMode: currentThemeMode(),
        home: const ShellPage(),
      ),
    );
  }
}

class NodeEngine {
  static const _channel = MethodChannel('catpaw/node');
  static bool _started = false;

  /// 当前本地服务端口。服务重启/换端口后由健康检查更新，
  /// 所有本地请求都经 [normalize] 改写到这个端口，避免旧端口失效。
  static int currentPort = kNodePort;
  static String dataDir = '';
  static String bundleDir = '';

  /// 服务失效时的恢复回调（AppState 注册）：重启源服务并刷新站源。
  static Future<bool> Function()? recoverHook;

  static String get base => 'http://127.0.0.1:$currentPort';

  static bool isLocalUrl(String url) {
    final u = Uri.tryParse(url);
    if (u == null) return false;
    if (u.host == '127.0.0.1' || u.host == 'localhost' || u.host == '::1') {
      return true;
    }
    // 源包网页（通用配置/弹幕/AI助手等）常把地址写成局域网 IP，
    // 在壳子 WebView 里直连会失败空白，统一视为本地服务改写。
    final m = RegExp(r'^(\d+)\.(\d+)\.\d+\.\d+$').firstMatch(u.host);
    if (m == null) return false;
    final a = int.parse(m.group(1)!);
    final b = int.parse(m.group(2)!);
    return a == 10 ||
        (a == 172 && b >= 16 && b <= 31) ||
        (a == 192 && b == 168);
  }

  /// 把本地地址统一改写到当前端口；相对路径补上 base。
  /// 站源 config 里写死的绝对地址（旧端口）靠这个兜底。
  static String normalize(String url) {
    if (url.isEmpty) return url;
    if (!url.startsWith('http://') && !url.startsWith('https://')) {
      return url.startsWith('/') ? '$base$url' : '$base/$url';
    }
    if (isLocalUrl(url)) {
      final u = Uri.parse(url);
      return u
          .replace(scheme: 'http', host: '127.0.0.1', port: currentPort)
          .toString();
    }
    return url;
  }

  static bool get started => _started;

  static Future<String> start(String data, String bundle) async {
    dataDir = data;
    bundleDir = bundle;
    if (_started) return 'already-running';
    final result = await _channel.invokeMethod<String>('start', {
      'dataDir': data,
      'bundleDir': bundle,
      'port': currentPort,
    });
    _started = true;
    return result ?? 'started';
  }

  /// Node 线程是否还活着（原生侧记录）。线程退出后 NodeMobile
  /// 不能在同一进程重入，只能提示重启 App。
  static Future<bool> isThreadAlive() async {
    try {
      return await _channel.invokeMethod<bool>('status') ?? true;
    } catch (_) {
      return true;
    }
  }

  /// 从 bootstrap 写的 port.txt 同步实际监听端口。
  static Future<int?> readPortFile() async {
    if (dataDir.isEmpty) return null;
    try {
      final f = File('$dataDir/port.txt');
      if (!await f.exists()) return null;
      final p = int.tryParse((await f.readAsString()).trim());
      return (p != null && p > 0 && p < 65536) ? p : null;
    } catch (_) {
      return null;
    }
  }

  /// 写重启标记，bootstrap 轮询到后重启源服务（bundle.start）。
  static Future<void> requestRestart() async {
    if (dataDir.isEmpty) return;
    try {
      await File(
        '$dataDir/restart.request',
      ).writeAsString('${DateTime.now().millisecondsSinceEpoch}', flush: true);
    } catch (_) {}
  }
}

class Http {
  static HttpClient _newClient() => HttpClient()
    ..connectionTimeout = Duration(
      seconds: (appState.cfg['serviceTimeoutSec'] as num?)?.toInt() ?? 15,
    )
    ..badCertificateCallback = (cert, host, port) {
      return appState.cfg['ignoreSsl'] == true;
    }
    ..idleTimeout = const Duration(seconds: 5)
    // 本地服务和源包下载都不走系统代理（Surge TUN 仍生效）；
    // 否则 127.0.0.1 请求可能被转到代理端口报 Connection refused。
    ..findProxy = (_) => 'DIRECT';

  static HttpClient _client = _newClient();

  /// 回前台/恢复服务时丢弃旧连接池（切后台后连接多半已失效）。
  static void resetClient() {
    try {
      // 不能 force 关：会取消在途外部请求（Connection attempt
      // cancelled / Connection closed before full header）。
      // 旧连接池等在途请求结束自己关，新请求走新池。
      _client.close(force: false);
    } catch (_) {}
    _client = _newClient();
    _lastHealthOk = null;
  }

  static DateTime? _lastHealthOk;

  /// 本地请求前健康检查：10 秒内通过过就跳过；不通则触发恢复。
  static Future<void> _ensureLocal(String url) async {
    if (!NodeEngine.isLocalUrl(url)) return;
    final last = _lastHealthOk;
    if (last != null &&
        DateTime.now().difference(last) < const Duration(seconds: 10)) {
      return;
    }
    if (await ping()) {
      _lastHealthOk = DateTime.now();
      return;
    }
    final hook = NodeEngine.recoverHook;
    if (hook != null && await hook()) {
      _lastHealthOk = DateTime.now();
    }
  }

  /// 健康检查（不触发恢复逻辑，供恢复流程本身调用）。
  static Future<bool> ping() async {
    try {
      final req = await _client
          .getUrl(Uri.parse('${NodeEngine.base}/check'))
          .timeout(const Duration(seconds: 3));
      final resp = await req.close().timeout(const Duration(seconds: 3));
      await resp.drain<void>().timeout(const Duration(seconds: 3));
      return resp.statusCode >= 200 && resp.statusCode < 500;
    } catch (_) {
      return false;
    }
  }

  // HTTP 状态码错误（如蜘蛛 500）是业务错误，不是连接失败，
  // 不能触发源服务恢复/重试，否则同一错误请求两遍还误报恢复。
  static bool _isConnFailure(Object e) =>
      e is SocketException ||
      e is TimeoutException ||
      (e is HttpException && !e.message.startsWith('HTTP '));

  /// 本地请求失败（连接拒绝/超时）时恢复服务后自动重试一次，
  /// 重试地址按新端口重新 normalize。
  static Future<T> _withLocalRetry<T>(
    String url,
    Future<T> Function(String url) run, {
    bool retryExternal = false,
  }) async {
    final target = NodeEngine.normalize(url);
    await _ensureLocal(target);
    // 外部 GET 遇 DNS/连接失败自动重试：刚开 App 时 Surge/网络
    // 可能还没就绪，Failed host lookup 过几秒就恢复（日志实证）。
    for (var attempt = 0; ; attempt++) {
      try {
        return await run(NodeEngine.normalize(url));
      } catch (e) {
        if (retryExternal &&
            !NodeEngine.isLocalUrl(target) &&
            (e is SocketException ||
                (e is HttpException &&
                    (e.message.contains('Connection closed') ||
                        e.message.contains('Connection attempt cancelled')))) &&
            attempt < 2) {
          final wait = attempt == 0 ? 2 : 4;
          AppLog.warn(
            '请求',
            '网络未就绪，$wait 秒后重试(${attempt + 1}/2): '
                '${Uri.tryParse(target)?.host ?? target}',
          );
          resetClient();
          await Future<void>.delayed(Duration(seconds: wait));
          continue;
        }
        return await _localRetryOrThrow(url, target, run, e);
      }
    }
  }

  static Future<T> _localRetryOrThrow<T>(
    String url,
    String target,
    Future<T> Function(String url) run,
    Object e,
  ) async {
    try {
      throw e;
    } catch (e) {
      if (!NodeEngine.isLocalUrl(target) || !_isConnFailure(e)) {
        // 401 网盘登录失效是用户要重新扫码，不是程序 BUG，降警告
        if ('$e'.contains('HTTP 401')) {
          AppLog.warn('请求', '登录失效 $target');
        } else {
          AppLog.error('请求', '失败 $target -> $e');
        }
        rethrow;
      }
      AppLog.warn('请求', '本地服务连接失败，尝试恢复后重试: $target -> $e');
      _lastHealthOk = null;
      resetClient();
      final hook = NodeEngine.recoverHook;
      if (hook == null || !await hook()) {
        AppLog.error('请求', '恢复失败，请求放弃: $target');
        rethrow;
      }
      _lastHealthOk = DateTime.now();
      try {
        return await run(NodeEngine.normalize(url));
      } catch (e2) {
        AppLog.error('请求', '重试仍失败 $target -> $e2');
        rethrow;
      }
    }
  }

  static Future<List<int>> getBytes(
    String url, {
    Duration timeout = const Duration(seconds: 30),
  }) {
    return _withLocalRetry(url, (target) async {
      final req = await _client.getUrl(Uri.parse(target));
      req.headers.set('User-Agent', 'CatPawShell/0.2');
      final resp = await req.close().timeout(timeout);
      if (resp.statusCode != 200) {
        throw HttpException('HTTP ${resp.statusCode} for $target');
      }
      final chunks = <int>[];
      await for (final c in resp.timeout(timeout)) {
        chunks.addAll(c);
      }
      return chunks;
    }, retryExternal: true);
  }

  static Future<dynamic> getJson(
    String url, {
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final bytes = await getBytes(url, timeout: timeout);
    return jsonDecode(utf8.decode(bytes, allowMalformed: true));
  }

  /// 直连请求，不做健康检查/重试（恢复流程与启动轮询用，避免递归）。
  static Future<dynamic> getJsonRaw(
    String url, {
    Duration timeout = const Duration(seconds: 10),
  }) async {
    final target = NodeEngine.normalize(url);
    try {
      final req = await _client.getUrl(Uri.parse(target));
      req.headers.set('User-Agent', 'CatPawShell/0.2');
      final resp = await req.close().timeout(timeout);
      final text = await resp.transform(utf8.decoder).join().timeout(timeout);
      if (resp.statusCode != 200) {
        throw HttpException('HTTP ${resp.statusCode} for $target');
      }
      return jsonDecode(text);
    } catch (e) {
      AppLog.warn('请求', '直连失败 $target -> $e');
      rethrow;
    }
  }

  static Future<dynamic> postJson(
    String url,
    Map<String, dynamic> body, {
    Duration timeout = const Duration(seconds: 60),
  }) {
    return _withLocalRetry(url, (target) async {
      final req = await _client.postUrl(Uri.parse(target));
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
    });
  }
}

class Site {
  final String key;
  final String name;
  final int type;
  final String api;
  final String ext;
  Site(this.key, this.name, this.type, this.api, [this.ext = '']);
  factory Site.fromJson(Map<String, dynamic> j) => Site(
    '${j['key'] ?? ''}',
    '${j['name'] ?? j['key'] ?? ''}',
    (j['type'] as num?)?.toInt() ?? 3,
    '${j['api'] ?? ''}',
    '${j['ext'] ?? ''}',
  );
  String get apiBase => NodeEngine.normalize(api);
}

class Vod {
  final String id;
  final String name;
  final String pic;
  final String remarks;
  final String year;
  Vod(this.id, this.name, this.pic, this.remarks, [this.year = '']);
  factory Vod.fromJson(Map<String, dynamic> j) => Vod(
    '${j['vod_id'] ?? j['id'] ?? ''}',
    '${j['vod_name'] ?? j['name'] ?? j['title'] ?? ''}',
    // 不同蜘蛛海报字段不一，逐个兜底，免得只有文字没海报
    '${j['vod_pic'] ?? j['pic'] ?? j['img'] ?? j['cover'] ?? j['vod_img'] ?? j['thumb'] ?? j['poster'] ?? ''}',
    '${j['vod_remarks'] ?? j['remarks'] ?? ''}',
    '${j['vod_year'] ?? j['year'] ?? ''}',
  );
}

/// webpage/配置中心类站：点站/卡片直接 WebView 打开，不进详情页。
bool isWebpageSite(Site s) {
  final n = s.name;
  return s.type == 7 ||
      s.api.contains('webpage') ||
      n.contains('配置中心') ||
      n.contains('通用配置') ||
      n.contains('AI助手') ||
      n.contains('Cookie备份');
}

bool isWebpageCard(Site s, Vod v) {
  if (isWebpageSite(s)) return true;
  final n = v.name;
  return n.contains('配置中心') ||
      n.contains('通用配置') ||
      n.contains('AI助手') ||
      n.contains('Cookie备份') ||
      n.contains('弹幕服务') ||
      v.id.contains('/website') ||
      v.id.contains('homepage');
}

String webpageUrlFor(Site s, [Vod? v]) {
  final name = v?.name ?? s.name;
  if (name.contains('AI助手')) return '$kBase/merged/ai-settings';
  if (name.contains('Cookie备份')) return '$kBase/merged/cookie-backup';
  if (v != null && v.id.startsWith('http')) return NodeEngine.normalize(v.id);
  if (s.ext.startsWith('http')) return NodeEngine.normalize(s.ext);
  if (s.api.startsWith('http') && s.type == 7) {
    return NodeEngine.normalize(s.api);
  }
  // 配置中心/通用配置/弹幕服务等默认打开源包配置页
  return '$kBase/website';
}

/// 分类名/备注里混入的本地地址行不显示。
String cleanLabel(String t) {
  if (t.contains('127.0.0.1') || t.contains('localhost')) return '配置';
  if (RegExp(r'^https?://\d+\.\d+\.\d+\.\d+').hasMatch(t.trim())) return '配置';
  return t;
}

/// 把蜘蛛原始错误翻成人话：网盘登录失效最常见，别甩 HTTP 401 JSON。
String friendlyError(Object e) {
  final s = '$e';
  if (s.contains('HTTP 401') ||
      s.contains('登录状态失效') ||
      s.contains('重新配置 Cookie') ||
      s.contains('请先登录')) {
    return '网盘登录失效，去首页小地球 → 通用配置重新扫码登录后再播';
  }
  if (s.contains('HTTP 500') || s.contains('HTTP 502')) {
    return '源站错误，换个分类/线路或稍后重试';
  }
  return s;
}

class WebpagePage extends StatefulWidget {
  final String title;
  final String url;
  const WebpagePage({super.key, required this.title, required this.url});
  @override
  State<WebpagePage> createState() => _WebpagePageState();
}

class _WebpagePageState extends State<WebpagePage> {
  late final WebViewController _web = WebViewController()
    ..setJavaScriptMode(JavaScriptMode.unrestricted)
    ..loadRequest(Uri.parse(NodeEngine.normalize(widget.url)));

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.title),
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh),
            onPressed: () => _web.reload(),
          ),
        ],
      ),
      body: WebViewWidget(controller: _web),
    );
  }
}

void openWebpage(BuildContext context, Site s, [Vod? v]) {
  Navigator.of(context).push(
    MaterialPageRoute(
      builder: (_) =>
          WebpagePage(title: v?.name ?? s.name, url: webpageUrlFor(s, v)),
    ),
  );
}

/// Global app state shared across tabs.
class AppState extends ChangeNotifier {
  List<Site> sites = [];
  String status = '未启动';
  bool busy = false;
  String homePageUrl = '';
  String sourceUrl = kDefaultSourceUrl;
  String tmdbKey = kDefaultTmdbKey;
  TmdbConfig tmdbConfig = TmdbConfig();
  String playerPref = 'mpv'; // 只留 MPV 内核
  List<Map<String, dynamic>> history = [];
  List<Map<String, dynamic>> favorites = [];
  List<Map<String, dynamic>> tracking = [];
  Map<String, dynamic> tmdbBindings = {};
  // 原生设置（不内嵌订阅源网页设置，避免乱码/串版）
  Map<String, dynamic> cfg = {};
  List<Map<String, dynamic>> subscriptions = [];
  List<Map<String, dynamic>> liveSources = [];
  List<Map<String, dynamic>> mediaServers = [];
  void touch() => notifyListeners();
  void log(String msg) => AppLog.info('服务', msg);

  Future<void> saveCfg() async {
    await savePref('nativeSettings', jsonEncode(cfg));
    notifyListeners();
  }

  Future<void> saveNamedList(
    String key,
    List<Map<String, dynamic>> list,
  ) async {
    await savePref(key, jsonEncode(list));
    notifyListeners();
  }

  /// 服务恢复成功后递增，首页据此重新加载当前站源。
  int serviceGeneration = 0;
  bool _serviceReadyOnce = false;
  bool _bgUpdating = false; // 订阅后台更新单飞
  Future<bool>? _recovering;

  AppState() {
    NodeEngine.recoverHook = ensureService;
  }

  /// 健康检查 + 自动恢复：先同步 port.txt 的实际端口再 ping；
  /// 不通则写重启标记让 bootstrap 重启源服务，等新端口就绪后
  /// 刷新站源列表。单飞，重复调用共享同一次恢复。
  Future<bool> ensureService() {
    if (!_serviceReadyOnce || busy) return Future.value(false);
    return _recovering ??= _ensureService().whenComplete(() {
      _recovering = null;
    });
  }

  Future<bool> _ensureService() async {
    final filePort = await NodeEngine.readPortFile();
    if (filePort != null) NodeEngine.currentPort = filePort;
    if (await Http.ping()) return true;

    AppLog.warn('服务', '健康检查不通，开始恢复本地服务');
    setStatus('本地服务失效，正在恢复…');
    Http.resetClient();
    if (!await NodeEngine.isThreadAlive()) {
      setStatus('Node 引擎已退出，请完全关闭后重新打开 App');
      return false;
    }
    await NodeEngine.requestRestart();
    // 等 bootstrap 重启完成：轮询 port.txt + /check，最多约 45 秒
    for (var i = 0; i < 45; i++) {
      await Future<void>.delayed(const Duration(seconds: 1));
      final p = await NodeEngine.readPortFile();
      if (p != null) NodeEngine.currentPort = p;
      if (await Http.ping()) {
        await _refreshConfig();
        serviceGeneration++;
        AppLog.info('服务', '本地服务恢复成功，端口 ${NodeEngine.currentPort}');
        setStatus('就绪：${sites.length} 个站源');
        notifyListeners();
        return true;
      }
    }
    setStatus('本地服务恢复失败，请完全关闭后重新打开 App');
    return false;
  }

  Future<void> _refreshConfig() async {
    try {
      final c = await Http.getJsonRaw(
        '$kBase/config',
        timeout: const Duration(seconds: 15),
      );
      if (c is Map<String, dynamic>) {
        final video = (c['video'] as Map?) ?? {};
        final list = ((video['sites'] as List?) ?? [])
            .whereType<Map>()
            .map((e) => Site.fromJson(e.cast<String, dynamic>()))
            .toList();
        if (list.isNotEmpty) sites = list;
        homePageUrl = NodeEngine.normalize('${c['homePageUrl'] ?? ''}');
      }
    } catch (_) {}
  }

  Future<void> loadPrefs() async {
    final p = await SharedPreferences.getInstance();
    sourceUrl = p.getString('sourceUrl') ?? kDefaultSourceUrl;
    // 未保存过时用预置公共 Key；用户清空保存后尊重空值。
    tmdbKey = p.getString('tmdbKey') ?? kDefaultTmdbKey;
    final tc = p.getString('tmdbConfig');
    if (tc != null && tc.isNotEmpty) {
      try {
        tmdbConfig = TmdbConfig.fromJson(
          (jsonDecode(tc) as Map).cast<String, dynamic>(),
        );
      } catch (_) {}
    }
    playerPref = 'mpv'; // WebView 内核已去除，旧偏好一律迁移 MPV
    history = _decodeList(p.getString('history'));
    favorites = _decodeList(p.getString('favorites'));
    tracking = _decodeList(p.getString('tracking'));
    final tb = p.getString('tmdbBindings');
    if (tb != null && tb.isNotEmpty) {
      try {
        tmdbBindings = (jsonDecode(tb) as Map).cast<String, dynamic>();
      } catch (_) {}
    }
    final ns = p.getString('nativeSettings');
    if (ns != null && ns.isNotEmpty) {
      try {
        cfg = (jsonDecode(ns) as Map).cast<String, dynamic>();
      } catch (_) {}
    }
    subscriptions = _decodeList(p.getString('subscriptions'));
    final savedSourceUrl = p.getString('sourceUrl');
    if (subscriptions.isEmpty && savedSourceUrl == null) {
      // 真首次打开（无任何订阅数据）：预置默认订阅并激活，直接加载。
      subscriptions = [
        {
          'name': kDefaultSourceName,
          'url': kDefaultSourceUrl,
          'updated': 0,
          'active': true,
        },
      ];
      sourceUrl = kDefaultSourceUrl;
      await savePref('subscriptions', jsonEncode(subscriptions));
      await savePref('sourceUrl', sourceUrl);
    } else if (subscriptions.isEmpty) {
      // 旧版只有单个地址：原样包成一条订阅激活，不改地址。
      subscriptions = [
        {
          'name': savedSourceUrl == kDefaultSourceUrl
              ? kDefaultSourceName
              : '我的订阅',
          'url': savedSourceUrl,
          'updated': 0,
          'active': true,
        },
      ];
      await savePref('subscriptions', jsonEncode(subscriptions));
    } else {
      // 已有订阅列表：升级覆盖安装不得覆盖/清空/改名/改激活项。
      var changed = false;
      // 设置重做时自动生成的单条默认订阅，恢复为小蛋源 raw 激活。
      // 用户自己改过名称/地址的不动（升级不覆盖已有数据）。
      if (subscriptions.length == 1 && subscriptions.first['name'] == '我的配置') {
        final only = subscriptions.first;
        if (only['name'] != kDefaultSourceName ||
            only['url'] != kDefaultSourceUrl ||
            only['active'] != true) {
          only['name'] = kDefaultSourceName;
          only['url'] = kDefaultSourceUrl;
          only['active'] = true;
          changed = true;
        }
      }
      // 不自动追加默认源：用户删掉的订阅升级后不复活。
      // 没有激活项时才补激活（优先与已存地址一致的那条）。
      if (!subscriptions.any((e) => e['active'] == true)) {
        final pick = subscriptions.firstWhere(
          (e) => e['url'] == sourceUrl,
          orElse: () => subscriptions.first,
        );
        pick['active'] = true;
        changed = true;
      }
      // 加载地址跟随现有激活项（内存同步，不改写列表本身）。
      final activeUrl =
          '${subscriptions.firstWhere((e) => e['active'] == true)['url']}';
      if (activeUrl.isNotEmpty && activeUrl != sourceUrl) {
        sourceUrl = activeUrl;
        await savePref('sourceUrl', sourceUrl);
      }
      if (changed) {
        await savePref('subscriptions', jsonEncode(subscriptions));
      }
    }
    liveSources = _decodeList(p.getString('liveSources'));
    mediaServers = _decodeList(p.getString('mediaServers'));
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

  Future<void> saveTmdbConfig() async {
    await savePref('tmdbConfig', jsonEncode(tmdbConfig.toJson()));
    notifyListeners();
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

  bool isTracking(String siteKey, String vodId) =>
      tracking.any((e) => e['siteKey'] == siteKey && e['vodId'] == vodId);

  Future<void> toggleTracking(Map<String, dynamic> item) async {
    if (isTracking('${item['siteKey']}', '${item['vodId']}')) {
      tracking.removeWhere(
        (e) => e['siteKey'] == item['siteKey'] && e['vodId'] == item['vodId'],
      );
    } else {
      tracking.insert(0, item);
    }
    await savePref('tracking', jsonEncode(tracking));
    notifyListeners();
  }

  Future<void> saveTracking() async {
    await savePref('tracking', jsonEncode(tracking));
    notifyListeners();
  }

  Future<void> setTmdbBinding(String key, Map<String, dynamic>? v) async {
    if (v == null) {
      tmdbBindings.remove(key);
    } else {
      tmdbBindings[key] = v;
    }
    await savePref('tmdbBindings', jsonEncode(tmdbBindings));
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

  static String _normTitle(String t) => t
      .toLowerCase()
      .replaceAll(RegExp(r'[\s·・:：,，.。!！?？\-—_《》<>\[\]【】()]'), '');

  /// 跨源找回（借鉴 CatClawVideo/UZN）：原站源失效或被删时，
  /// 并发搜其他站源同名片，精确同名优先；找到后把历史/收藏/追剧
  /// 里的旧条目迁移到新站源，保留集名与播放进度。
  Future<(Site, Vod)?> recoverAcrossSources(
    Map<String, dynamic> item,
  ) async {
    final name = '${item['name'] ?? ''}'.trim();
    if (name.isEmpty) return null;
    final target = _normTitle(name);
    final candidates = sites
        .where(
          (x) =>
              x.api.isNotEmpty &&
              x.key != '${item['siteKey']}' &&
              !isWebpageSite(x),
        )
        .toList();
    (Site, Vod)? exact;
    (Site, Vod)? fuzzy;
    var index = 0;
    Future<void> worker() async {
      while (exact == null) {
        final i = index++;
        if (i >= candidates.length) return;
        final site = candidates[i];
        try {
          final data = await Http.postJson('${site.apiBase}/search', {
            'wd': name,
            'page': 1,
            'quick': true,
          }, timeout: const Duration(seconds: 12));
          final list = (data is Map && data['list'] is List)
              ? (data['list'] as List)
                    .whereType<Map>()
                    .map((e) => Vod.fromJson(e.cast<String, dynamic>()))
                    .where((v) => v.name.isNotEmpty && v.id.isNotEmpty)
                    .toList()
              : <Vod>[];
          for (final v in list) {
            final n = _normTitle(v.name);
            if (n == target) {
              exact ??= (site, v);
              return;
            }
            if (fuzzy == null && (n.contains(target) || target.contains(n))) {
              fuzzy = (site, v);
            }
          }
        } catch (_) {
          // 失效源/超时自动跳过
        }
      }
    }

    await Future.wait([for (var i = 0; i < 12; i++) worker()]);
    final found = exact ?? fuzzy;
    if (found == null) return null;
    final (site, vod) = found;
    AppLog.info('跨源找回', '「$name」已迁移到「${site.name}」');
    for (final list in [history, favorites, tracking]) {
      for (final e in list) {
        if (e['siteKey'] == item['siteKey'] && e['vodId'] == item['vodId']) {
          e['siteKey'] = site.key;
          e['siteName'] = site.name;
          e['vodId'] = vod.id;
          if (vod.pic.isNotEmpty) e['pic'] = vod.pic;
          // epName/position/duration/progress 原样保留，续播不断
        }
      }
    }
    await savePref('history', jsonEncode(history));
    await savePref('favorites', jsonEncode(favorites));
    await savePref('tracking', jsonEncode(tracking));
    notifyListeners();
    return found;
  }

  void setStatus(String s) {
    status = s;
    log(s);
    notifyListeners();
  }

  Future<void> loadSource({bool forceUpdate = false}) async {
    if (busy) return;
    busy = true;
    notifyListeners();
    try {
      await savePref('sourceUrl', sourceUrl);
      final docs = await getApplicationDocumentsDirectory();
      // 每个订阅一个包目录，切换订阅互不覆盖、切回不用重下。
      final subKey = md5.convert(utf8.encode(sourceUrl)).toString();
      final bundleDir = Directory('${docs.path}/catpaw/bundles/$subKey');
      final legacyDir = Directory('${docs.path}/catpaw/bundle');
      final dataDir = Directory('${docs.path}/catpaw/data');
      // Cookie/token 随订阅同步：每个订阅独立数据目录，
      // 切换订阅同步切换数据，切回恢复各自登录态。
      final subDataDir = Directory('${docs.path}/catpaw/data/$subKey');
      await bundleDir.create(recursive: true);
      await dataDir.create(recursive: true);
      await subDataDir.create(recursive: true);
      // 旧版共享数据迁移到默认源目录（只复制不删，免丢登录态）。
      if (sourceUrl == kDefaultSourceUrl) {
        await for (final e in dataDir.list()) {
          if (e is File) {
            final name = e.path.split('/').last;
            if ([
              'port.txt',
              'restart.request',
              'bundle-path.txt',
              'data-path.txt',
              'node-error.txt',
            ].contains(name)) {
              continue;
            }
            final dst = File('${subDataDir.path}/$name');
            if (!await dst.exists()) {
              try {
                await e.copy(dst.path);
              } catch (_) {}
            }
          }
        }
      }
      // 旧版单包目录迁移：默认源直接搬过来，免重下。
      if (sourceUrl == kDefaultSourceUrl &&
          !await File('${bundleDir.path}/index.js').exists() &&
          await File('${legacyDir.path}/index.js').exists()) {
        for (final name in ['index.js', 'index.config.js']) {
          final src = File('${legacyDir.path}/$name');
          if (await src.exists()) await src.copy('${bundleDir.path}/$name');
        }
      }
      final bundleChanged = NodeEngine.bundleDir != bundleDir.path;
      final indexFile = File('${bundleDir.path}/index.js');
      final configFile = File('${bundleDir.path}/index.config.js');
      // 订阅后台更新（借鉴 UZN）：上次后台下载的新源包暂存为
      // .pending，本次启动先应用再起服务，不阻塞打开。
      final pendingFile = File('${bundleDir.path}/index.js.pending');
      final pendingCfgFile =
          File('${bundleDir.path}/index.config.js.pending');
      var appliedPending = false;
      if (await pendingFile.exists()) {
        try {
          await pendingFile.rename(indexFile.path);
          if (await pendingCfgFile.exists()) {
            await pendingCfgFile.rename(configFile.path);
          }
          appliedPending = true;
          AppLog.info('服务', '已应用后台下载的新源包');
        } catch (e) {
          AppLog.warn('服务', '应用暂存源包失败，继续用本地包: $e');
        }
      }

      // 启动订阅更新时机：每次启动 / 每天一次 / 仅手动（已有包时跳过检查）
      final timing = '${cfg['updateTiming'] ?? 'startup'}';
      final lastCheck = (cfg['lastUpdateCheck'] as num?)?.toInt() ?? 0;
      final skipCheck =
          !forceUpdate &&
          await indexFile.exists() &&
          (timing == 'manual' ||
              cfg['autoCheckUpdate'] == false ||
              (timing == 'daily' &&
                  DateTime.now().millisecondsSinceEpoch - lastCheck <
                      24 * 3600 * 1000));
      final hasLocal = await indexFile.exists();
      // 已有本地包且非手动强制：先用本地包启动，更新检查放
      // 后台异步做、下载暂存，下次启动生效（不阻塞打开）。
      final deferCheck = hasLocal && !forceUpdate && !skipCheck;
      setStatus(
        skipCheck || deferCheck ? '使用本地源包…' : '检查源更新…',
      );
      var downloaded = appliedPending;
      try {
        if (skipCheck || deferCheck) throw const _SkipUpdateCheck();
        cfg['lastUpdateCheck'] = DateTime.now().millisecondsSinceEpoch;
        await saveCfg();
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
          downloaded = true;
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
      } on _SkipUpdateCheck {
        AppLog.info('服务', '按更新时机设置跳过检查，使用本地源包');
      } catch (e) {
        if (!await indexFile.exists()) rethrow;
        AppLog.warn('服务', '源包更新失败，用本地缓存: $e');
        setStatus('更新失败，用本地缓存');
      }

      setStatus('启动 Node 引擎…');
      // 告诉 bootstrap 当前激活订阅的包目录（切换订阅靠它换包）。
      await File('${dataDir.path}/bundle-path.txt')
          .writeAsString(bundleDir.path, flush: true);
      await File('${dataDir.path}/data-path.txt')
          .writeAsString(subDataDir.path, flush: true);
      final wasRunning = NodeEngine.started;
      await NodeEngine.start(dataDir.path, bundleDir.path);
      if (wasRunning && (bundleChanged || downloaded)) {
        // Node 已在跑旧包：写重启标记，bootstrap 清缓存换新包。
        setStatus('切换源包…');
        Http.resetClient();
        await NodeEngine.requestRestart();
        await Future<void>.delayed(const Duration(seconds: 4));
      }
      setStatus('等待源服务就绪…');
      Map<String, dynamic>? config;
      for (var i = 0; i < 60; i++) {
        // 同步 bootstrap 实际监听端口（可能不是默认 9978）
        final p = await NodeEngine.readPortFile();
        if (p != null) NodeEngine.currentPort = p;
        try {
          final c = await Http.getJsonRaw(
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
      homePageUrl = NodeEngine.normalize('${config['homePageUrl'] ?? ''}');
      _serviceReadyOnce = true;
      for (final sub in subscriptions) {
        if (sub['url'] == sourceUrl) {
          sub['updated'] = DateTime.now().millisecondsSinceEpoch;
          sub['active'] = true;
        } else if (sub['active'] == true) {
          sub['active'] = false;
        }
      }
      await saveNamedList('subscriptions', subscriptions);
      setStatus('就绪：${sites.length} 个站源');
      if (deferCheck) {
        unawaited(_backgroundUpdateCheck(sourceUrl, bundleDir.path));
      }
      unawaited(AppLog.ingestNode());
    } catch (e) {
      AppLog.error('服务', '加载订阅失败: $e');
      unawaited(AppLog.ingestNode());
      setStatus('失败：$e');
    } finally {
      busy = false;
      notifyListeners();
    }
  }
  /// 后台检查订阅更新：下载新源包暂存为 .pending，
  /// 不打断当前会话，下次启动 loadSource 时应用。
  Future<void> _backgroundUpdateCheck(String url, String dir) async {
    if (_bgUpdating) return;
    _bgUpdating = true;
    try {
      cfg['lastUpdateCheck'] = DateTime.now().millisecondsSinceEpoch;
      await saveCfg();
      final md5Text = utf8.decode(await Http.getBytes(url)).trim().toLowerCase();
      final remoteMd5 = RegExp(r'[0-9a-f]{32}').firstMatch(md5Text)?.group(0);
      if (remoteMd5 == null) return;
      final indexFile = File('$dir/index.js');
      if (await indexFile.exists() &&
          md5.convert(await indexFile.readAsBytes()).toString() ==
              remoteMd5) {
        return; // 已是最新
      }
      final pendingFile = File('$dir/index.js.pending');
      if (await pendingFile.exists() &&
          md5.convert(await pendingFile.readAsBytes()).toString() ==
              remoteMd5) {
        return; // 已暂存同一版
      }
      final base = url.endsWith('.md5') ? url.substring(0, url.length - 4) : url;
      final jsBytes = await Http.getBytes(
        base,
        timeout: const Duration(seconds: 120),
      );
      if (md5.convert(jsBytes).toString() != remoteMd5) {
        AppLog.warn('服务', '后台源包 MD5 校验失败，已丢弃');
        return;
      }
      await pendingFile.writeAsBytes(jsBytes, flush: true);
      final cfgBase = base.replaceAll(
        RegExp(r'index\.js$'),
        'index.config.js',
      );
      try {
        final cfgBytes = await Http.getBytes(cfgBase);
        await File('$dir/index.config.js.pending')
            .writeAsBytes(cfgBytes, flush: true);
      } catch (_) {
        // 配置下载失败只换主包，旧配置保留
        final stale = File('$dir/index.config.js.pending');
        if (await stale.exists()) await stale.delete();
      }
      cfg['pendingUpdateAt'] = DateTime.now().millisecondsSinceEpoch;
      await saveCfg();
      AppLog.info('服务', '新源包已后台下载暂存，下次启动生效');
      if (url == sourceUrl) {
        setStatus('就绪：${sites.length} 个站源 · 新源包下次启动生效');
      }
    } catch (e) {
      AppLog.warn('服务', '后台检查源更新失败: $e');
    } finally {
      _bgUpdating = false;
    }
  }
}

final appState = AppState();

class ShellPage extends StatefulWidget {
  const ShellPage({super.key});
  @override
  State<ShellPage> createState() => _ShellPageState();
}

class _ShellPageState extends State<ShellPage> with WidgetsBindingObserver {
  int _tab = 0;
  // 页签懒加载：IndexedStack 会一次构建全部页签，TMDB 页在启动时
  // 就并发发十几个请求抢网络/DNS。没打开过的页签先占位。
  final Set<String> _visitedTabs = {};
  bool _unlocked = false;
  // 底部导航：下滑浏览时隐藏，上滑/停下恢复
  bool _navVisible = true;
  Timer? _navShowTimer;

  void _setNavVisible(bool v) {
    if (_navVisible != v && mounted) setState(() => _navVisible = v);
  }

  bool _onScrollNotification(ScrollNotification n) {
    if (n.metrics.axis != Axis.vertical) return false;
    if (n is UserScrollNotification) {
      _navShowTimer?.cancel();
      if (n.direction == ScrollDirection.reverse && n.metrics.pixels > 40) {
        _setNavVisible(false);
      } else if (n.direction == ScrollDirection.forward) {
        _setNavVisible(true);
      }
    } else if (n is ScrollEndNotification) {
      // 停下后恢复
      _navShowTimer?.cancel();
      _navShowTimer = Timer(const Duration(milliseconds: 600), () {
        _setNavVisible(true);
      });
    }
    return false;
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    () async {
      await appState.loadPrefs();
      await appState.loadSource();
    }();
  }

  @override
  void dispose() {
    _navShowTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      // 回前台：旧连接池丢弃，健康检查本地服务，失效自动恢复
      Http.resetClient();
      appState.ensureService();
    }
  }

  @override
  Widget build(BuildContext context) {
    // 页签顺序/显隐由「设置 → 主页页面」配置，设置页签始终保留
    final order = tabOrderIds();
    final hidden = (appState.cfg['tabHidden'] as List? ?? [])
        .map((e) => '$e')
        .toSet();
    final ids = order
        .where((id) => id == 'settings' || !hidden.contains(id))
        .toList();
    Widget pageOf(String id) => switch (id) {
      'tmdb' => const TmdbTab(),
      'calendar' => const TrackingTab(),
      'library' => const LibraryTab(),
      'live' => const LiveTab(),
      'settings' => const SettingsTab(),
      _ => const HomeTab(),
    };
    // 底栏图标按用户截图：房子/场记板/日历/叠层播放/电视/齿轮，
    // 选中实心、未选中描边
    IconData iconOf(String id, bool selected) => switch (id) {
      'tmdb' => selected ? Icons.movie_creation : Icons.movie_creation_outlined,
      'calendar' =>
        selected ? Icons.calendar_month : Icons.calendar_month_outlined,
      'library' =>
        selected ? Icons.video_library : Icons.video_library_outlined,
      'live' => selected ? Icons.live_tv : Icons.live_tv_outlined,
      'settings' => selected ? Icons.settings : Icons.settings_outlined,
      _ => selected ? Icons.home : Icons.home_outlined,
    };
    if (_tab < ids.length) _visitedTabs.add(ids[_tab]);
    final pages = [
      for (final id in ids)
        _visitedTabs.contains(id) ? pageOf(id) : const SizedBox.expand(),
    ];
    final icons = [
      for (var i = 0; i < ids.length; i++) iconOf(ids[i], _tab == i),
    ];
    if (_tab >= pages.length) _tab = pages.length - 1;
    final lockHash = '${appState.cfg['lockHash'] ?? ''}';
    return Scaffold(
      extendBody: true,
      body: Stack(
        children: [
          NotificationListener<ScrollNotification>(
            onNotification: _onScrollNotification,
            child: IndexedStack(index: _tab, children: pages),
          ),
          Positioned(
            left: 8,
            right: 8,
            bottom: 8,
            child: SafeArea(
              top: false,
              child: AnimatedSlide(
                offset: _navVisible ? Offset.zero : const Offset(0, 1.8),
                duration: const Duration(milliseconds: 220),
                curve: Curves.easeOut,
                child: AnimatedOpacity(
                  opacity: _navVisible ? 1 : 0,
                  duration: const Duration(milliseconds: 180),
                  child: IgnorePointer(
                    ignoring: !_navVisible,
                    child: Glass(
                      radius: 29,
                      clear: true,
                      child: SizedBox(
                        height: 58,
                        child: Row(
                          children: [
                            for (var i = 0; i < icons.length; i++)
                              Expanded(
                                child: InkWell(
                                  onTap: () => setState(() {
                                    _tab = i;
                                    _navVisible = true;
                                  }),
                                  borderRadius: BorderRadius.circular(29),
                                  child: Container(
                                    margin: const EdgeInsets.symmetric(
                                      horizontal: 4,
                                      vertical: 6,
                                    ),
                                    decoration: _tab == i
                                        ? BoxDecoration(
                                            color: Colors.white.withValues(
                                              alpha: 0.35,
                                            ),
                                            borderRadius: BorderRadius.circular(
                                              29,
                                            ),
                                            border: Border.all(
                                              color: Colors.white.withValues(
                                                alpha: 0.7,
                                              ),
                                              width: 0.8,
                                            ),
                                          )
                                        : const BoxDecoration(
                                            borderRadius: BorderRadius.all(
                                              Radius.circular(20),
                                            ),
                                          ),
                                    child: Icon(
                                      icons[i],
                                      size: 26,
                                      color: _tab == i
                                          ? const Color(0xFF2F7CF6)
                                          : Colors.black87,
                                      shadows: const [
                                        Shadow(
                                          color: Colors.white54,
                                          blurRadius: 6,
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
          if (lockHash.isNotEmpty && !_unlocked)
            Positioned.fill(
              child: LockScreen(
                onUnlock: () => setState(() => _unlocked = true),
              ),
            ),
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
  // 蜘蛛筛选：classId -> [{key,init,value:[{n,v}]}]，完整显示每组一行
  Map<String, List<Map<String, dynamic>>> _filters = {};
  Map<String, String> _extend = {};
  List<Vod> _list = [];
  String _status = '';
  String? _classId;
  int _page = 1;
  String _sort = '人气';
  String _year = '全部';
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
    _scroll.dispose();
    super.dispose();
  }

  int _seenGeneration = 0;
  int _reqSeq = 0; // 防串页：旧请求回来时序号对不上就丢弃

  void _onState() {
    if (!mounted) return;
    if (_site == null && appState.sites.isNotEmpty) {
      _selectSite(appState.sites.first);
    } else if (appState.serviceGeneration != _seenGeneration &&
        _site != null &&
        !_loading) {
      // 服务刚恢复（端口可能已换）：用新站源对象重新加载当前站
      _seenGeneration = appState.serviceGeneration;
      final key = _site!.key;
      final fresh = appState.sites.where((s) => s.key == key).firstOrNull;
      if (fresh != null) _selectSite(fresh);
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
    final seq = ++_reqSeq;
    setState(() {
      _site = s;
      _classes = [];
      _filters = {};
      _extend = {};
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
              'name': cleanLabel('${c['type_name'] ?? ''}'),
            });
          }
        }
      }
      final list = _parseVods(home);
      final filters = <String, List<Map<String, dynamic>>>{};
      if (home is Map && home['filters'] is Map) {
        (home['filters'] as Map).forEach((k, v) {
          if (v is List) {
            filters['$k'] = v
                .whereType<Map>()
                .map((e) => e.cast<String, dynamic>())
                .where((e) => (e['value'] as List?)?.isNotEmpty ?? false)
                .toList();
          }
        });
      }
      if (!mounted || seq != _reqSeq) return;
      setState(() {
        _classes = classes;
        _filters = filters;
        // 默认选中第一分类，筛选行完整显示（不然整行消失）
        if (classes.isNotEmpty) {
          _classId = classes.first['id'];
          _extend = _initExtend(_classId!);
        }
        _list = list;
        _status = '';
        _loading = false;
      });
      if (list.isEmpty && classes.isNotEmpty) {
        await _category(classes.first['id']!);
      }
    } catch (e) {
      if (mounted && seq == _reqSeq) {
        setState(() {
          _status = '失败：$e';
          _loading = false;
        });
      }
    }
  }

  Map<String, String> _initExtend(String id) => {
    for (final g in _filters[id] ?? const <Map<String, dynamic>>[])
      '${g['key']}': '${g['init'] ?? ''}',
  };

  Future<void> _category(
    String id, {
    bool more = false,
    bool keepExtend = false,
  }) async {
    final s = _site;
    if (s == null || _loading && more) return;
    final seq = more ? _reqSeq : ++_reqSeq;
    if (!more && !keepExtend) _extend = _initExtend(id);
    setState(() {
      _loading = true;
      if (!more) _status = '加载分类…';
    });
    try {
      _page = more ? _page + 1 : 1;
      _classId = id;
      // 蜘蛛读的是 filters 字段（本地实测：只传 extend 豆瓣必
      // 500 reading 'u'，传 filters 才进源站请求）；extend 一并
      // 带上兼容读 extend 的蜘蛛。
      final data = await Http.postJson('${s.apiBase}/category', {
        'id': id,
        'page': _page,
        'filter': true,
        'filters': _extend,
        'extend': _extend,
      });
      final list = _parseVods(data);
      if (!mounted || seq != _reqSeq) return;
      setState(() {
        _list = more ? [..._list, ...list] : list;
        _status = '';
        _loading = false;
      });
    } catch (e) {
      if (mounted && seq == _reqSeq) {
        setState(() {
          _status = '$e'.contains('HTTP 500') || '$e'.contains('HTTP 502')
              ? '该站分类加载失败（源站错误），换个分类或稍后重试'
              : '失败：$e';
          _loading = false;
        });
      }
    }
  }

  Future<void> _search(String wd) async {
    final s = _site;
    if (s == null || wd.trim().isEmpty) return;
    final seq = ++_reqSeq;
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
      if (!mounted || seq != _reqSeq) return;
      setState(() {
        _list = _parseVods(data);
        _classId = null;
        _status = '搜索到 ${_list.length} 条';
        _loading = false;
      });
    } catch (e) {
      if (mounted && seq == _reqSeq) {
        setState(() {
          _status = '失败：$e';
          _loading = false;
        });
      }
    }
  }

  List<Vod> get _sorted {
    var list = [..._list];
    if (_year != '全部') list = list.where((v) => v.year == _year).toList();
    if (_sort == '名称') list.sort((a, b) => a.name.compareTo(b.name));
    if (_sort == '时间') list.sort((a, b) => b.year.compareTo(a.year));
    return list;
  }

  List<String> get _years {
    final ys =
        _list.map((v) => v.year).where((y) => y.length == 4).toSet().toList()
          ..sort((a, b) => b.compareTo(a));
    return ['全部', ...ys.take(12)];
  }

  Widget _pill(String label, bool selected, VoidCallback onTap) {
    final dark = shellIsDark();
    return Padding(
      padding: const EdgeInsets.only(right: 4),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(13),
        child: Container(
          height: 26,
          alignment: Alignment.center,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          decoration: selected
              ? glassDeco(radius: 13, tint: const Color(0xFF1D4ED8))
              : glassDeco(radius: 13),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 12,
              color: selected
                  ? Colors.white
                  : (dark ? Colors.white70 : Colors.black87),
            ),
          ),
        ),
      ),
    );
  }

  // 蜘蛛筛选里是否已有排序组（时间/人气/名称等），有则本地排序行重复，不再显示
  bool get _hasSpiderSort {
    final groups = _filters[_classId] ?? const <Map<String, dynamic>>[];
    for (final g in groups) {
      final key = '${g['key'] ?? ''}'.toLowerCase();
      if (key.contains('sort') || key.contains('order')) return true;
      final names = [
        for (final v in (g['value'] as List? ?? const []))
          if (v is Map) '${v['n'] ?? ''}',
      ];
      final hit = names
          .where(
            (n) => n.contains('时间') || n.contains('人气') || n.contains('名称'),
          )
          .length;
      if (hit >= 2) return true;
    }
    return false;
  }

  // 蜘蛛筛选行：每组一行横滑，完整显示，点选带 extend 重载分类
  // 相同组（key+选项一致）只显示一行，避免重复行
  List<Widget> _filterRows() {
    final seen = <String>{};
    final groups = <Map<String, dynamic>>[];
    for (final g in _filters[_classId] ?? const <Map<String, dynamic>>[]) {
      final sig =
          '${g['key']}|${[for (final v in (g['value'] as List? ?? const []))
            if (v is Map) '${v['n']}=${v['v']}'].join(',')}';
      if (seen.add(sig)) groups.add(g);
    }
    return [
      for (final g in groups)
        SizedBox(
          height: 30,
          child: ListView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 1),
            children: [
              for (final v in (g['value'] as List? ?? const []))
                if (v is Map)
                  _pill(
                    '${v['n'] ?? ''}',
                    (_extend['${g['key']}'] ?? '${g['init'] ?? ''}') ==
                        '${v['v'] ?? ''}',
                    () {
                      setState(
                        () => _extend['${g['key']}'] = '${v['v'] ?? ''}',
                      );
                      if (_classId != null) {
                        _category(_classId!, keepExtend: true);
                      }
                    },
                  ),
            ],
          ),
        ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final sites = appState.sites;
    final site = _site != null && sites.contains(_site)
        ? _site
        : (sites.isEmpty ? null : sites.first);
    return Scaffold(
      body: SafeArea(
        bottom: false,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // 顶栏：站源胶囊（左）+ 搜索圆钮（右），对齐 UZN
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 6, 12, 2),
              child: Row(
                children: [
                  if (site == null)
                    Expanded(
                      child: Text(
                        appState.status,
                        style: const TextStyle(
                          fontSize: 14,
                          color: Colors.grey,
                        ),
                        overflow: TextOverflow.ellipsis,
                      ),
                    )
                  else
                    PopupMenuButton<Site>(
                      color: const Color(0xFF1C1C22),
                      offset: const Offset(0, 38),
                      onSelected: (st) {
                        if (isWebpageSite(st)) {
                          openWebpage(context, st);
                        } else {
                          _selectSite(st);
                        }
                      },
                      itemBuilder: (_) => [
                        for (final st in sites)
                          PopupMenuItem(
                            value: st,
                            child: Text(
                              st.name,
                              style: TextStyle(
                                fontSize: 14,
                                color: st == site
                                    ? const Color(0xFF5EA2FF)
                                    : Colors.white,
                              ),
                            ),
                          ),
                      ],
                      child: Glass(
                        radius: 22,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 12,
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Icon(
                                Icons.play_circle_fill,
                                size: 15,
                                color: Color(0xFF2F7CF6),
                              ),
                              const SizedBox(width: 6),
                              ConstrainedBox(
                                constraints: const BoxConstraints(
                                  maxWidth: 180,
                                ),
                                child: Text(
                                  site.name,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(fontSize: 14),
                                ),
                              ),
                              const Icon(
                                Icons.expand_more,
                                size: 17,
                                color: Colors.grey,
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  const Spacer(),
                  // 小地球：当前订阅包首页按钮页（通用配置/弹幕/AI助手/Cookie备份）
                  InkWell(
                    onTap: () async {
                      await appState.ensureService();
                      if (!context.mounted) return;
                      final url = appState.homePageUrl.isNotEmpty
                          ? appState.homePageUrl
                          : NodeEngine.normalize('$kBase/homepage');
                      Navigator.of(context).push(
                        MaterialPageRoute(
                          builder: (_) =>
                              WebPage(title: 'CatPawPlay', url: url),
                        ),
                      );
                    },
                    borderRadius: BorderRadius.circular(20),
                    child: Glass(
                      radius: 22,
                      child: SizedBox(
                        width: 44,
                        height: 44,
                        child: Icon(Icons.public, size: 20),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  InkWell(
                    onTap: () => Navigator.of(context).push(
                      MaterialPageRoute(
                        builder: (_) => const AggregateSearchPage(),
                      ),
                    ),
                    borderRadius: BorderRadius.circular(20),
                    child: Glass(
                      radius: 22,
                      child: SizedBox(
                        width: 44,
                        height: 44,
                        child: Icon(Icons.search, size: 19),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            if (appState.busy)
              const LinearProgressIndicator(
                minHeight: 2,
                backgroundColor: Colors.transparent,
              ),
            // 分类文字页签：选中蓝色+下划线
            if (_classes.isNotEmpty)
              SizedBox(
                height: 34,
                child: ListView(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  children: [
                    for (final c in _classes)
                      InkWell(
                        onTap: () => _category(c['id']!),
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 7),
                          alignment: Alignment.center,
                          decoration: BoxDecoration(
                            border: Border(
                              bottom: BorderSide(
                                color: _classId == c['id']
                                    ? const Color(0xFF2F7CF6)
                                    : Colors.transparent,
                                width: 2,
                              ),
                            ),
                          ),
                          child: Text(
                            c['name']!,
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: _classId == c['id']
                                  ? FontWeight.w600
                                  : FontWeight.normal,
                              color: _classId == c['id']
                                  ? const Color(0xFF2F7CF6)
                                  : (shellIsDark()
                                        ? Colors.white70
                                        : Colors.black87),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            // 筛选行：蜘蛛 filters 每组一行完整显示；没有的站用本地年份
            if (_classes.isNotEmpty) ..._filterRows(),
            if (_list.isNotEmpty) ...[
              if ((_filters[_classId] ?? const []).isEmpty)
                SizedBox(
                  height: 30,
                  child: ListView(
                    scrollDirection: Axis.horizontal,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 1,
                    ),
                    children: [
                      for (final y in _years)
                        _pill(y, _year == y, () => setState(() => _year = y)),
                    ],
                  ),
                ),
              if (!_hasSpiderSort)
                SizedBox(
                  height: 30,
                  child: ListView(
                    scrollDirection: Axis.horizontal,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 1,
                    ),
                    children: [
                      for (final t in ['时间', '人气', '名称'])
                        _pill(t, _sort == t, () => setState(() => _sort = t)),
                      if (_status.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(left: 6, top: 5),
                          child: Text(
                            _status,
                            style: const TextStyle(
                              fontSize: 12,
                              color: Colors.grey,
                            ),
                          ),
                        ),
                    ],
                  ),
                )
              else if (_status.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.fromLTRB(14, 2, 14, 2),
                  child: Text(
                    _status,
                    style: const TextStyle(fontSize: 12, color: Colors.grey),
                  ),
                ),
            ] else if (_status.isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 4, 14, 0),
                child: Text(
                  _status,
                  style: const TextStyle(fontSize: 12, color: Colors.grey),
                ),
              ),
            Expanded(
              child: _list.isEmpty
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (_loading)
                              const CircularProgressIndicator()
                            else
                              const Icon(
                                Icons.cloud_off,
                                size: 44,
                                color: Colors.grey,
                              ),
                            const SizedBox(height: 14),
                            Text(
                              _loading
                                  ? '加载中…'
                                  : (_status.isNotEmpty
                                        ? _status
                                        : (sites.isEmpty
                                              ? appState.status
                                              : '暂无内容')),
                              textAlign: TextAlign.center,
                              style: const TextStyle(color: Colors.grey),
                            ),
                            if (!_loading && site != null) ...[
                              const SizedBox(height: 16),
                              FilledButton.icon(
                                onPressed: () => _classId != null
                                    ? _category(_classId!)
                                    : _selectSite(site),
                                icon: const Icon(Icons.refresh),
                                label: const Text('重试'),
                              ),
                            ],
                          ],
                        ),
                      ),
                    )
                  : GridView.builder(
                      controller: _scroll,
                      padding: const EdgeInsets.fromLTRB(12, 8, 12, 110),
                      gridDelegate:
                          const SliverGridDelegateWithFixedCrossAxisCount(
                            crossAxisCount: 4,
                            childAspectRatio: 0.52,
                            crossAxisSpacing: 8,
                            mainAxisSpacing: 14,
                          ),
                      itemCount: _sorted.length,
                      itemBuilder: (_, i) => PosterCard(
                        vod: _sorted[i],
                        onTap: () {
                          if (_site == null) return;
                          if (isWebpageCard(_site!, _sorted[i])) {
                            openWebpage(context, _site!, _sorted[i]);
                            return;
                          }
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

/// 海报图：规范化地址（// 开头、@Referer= 拼接格式）+ 带 UA/Referer
/// 请求，木偶等站海报防盗链时不带头会 403 只剩文字。
class PosterImage extends StatelessWidget {
  final String pic;
  final double cacheWidth;
  const PosterImage({super.key, required this.pic, this.cacheWidth = 360});

  (String, Map<String, String>) get _parsed {
    var url = pic.trim();
    final headers = <String, String>{
      'User-Agent': 'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15',
    };
    // TVBox 格式：url@Referer=xxx@User-Agent=yyy
    final at = url.indexOf('@');
    if (at > 0 && url.substring(at).contains('=')) {
      for (final part in url.substring(at + 1).split('@')) {
        final eq = part.indexOf('=');
        if (eq > 0) headers[part.substring(0, eq)] = part.substring(eq + 1);
      }
      url = url.substring(0, at);
    }
    if (url.startsWith('//')) url = 'https:$url';
    final uri = Uri.tryParse(url);
    if (uri != null && uri.host.isNotEmpty && !headers.containsKey('Referer')) {
      headers['Referer'] = '${uri.scheme}://${uri.host}/';
    }
    return (url, headers);
  }

  @override
  Widget build(BuildContext context) {
    final (url, headers) = _parsed;
    Widget placeholder(IconData icon) => Container(
      color: shellIsDark() ? Colors.grey.shade800 : Colors.grey.shade300,
      child: Center(child: Icon(icon, size: 36, color: Colors.grey)),
    );
    if (url.isEmpty || !url.startsWith('http')) {
      return placeholder(Icons.movie);
    }
    return Image.network(
      url,
      fit: BoxFit.cover,
      cacheWidth: cacheWidth.round(),
      headers: headers,
      loadingBuilder: (_, child, progress) =>
          progress == null ? child : placeholder(Icons.image_outlined),
      errorBuilder: (_, _, _) {
        // http 海报被 ATS/防盗链拦时换 https 再试一次
        if (url.startsWith('http://')) {
          return Image.network(
            'https://${url.substring(7)}',
            fit: BoxFit.cover,
            cacheWidth: cacheWidth.round(),
            headers: headers,
            errorBuilder: (_, _, _) => placeholder(Icons.broken_image),
          );
        }
        return placeholder(Icons.broken_image);
      },
    );
  }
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

  Widget _badge(String text, {Color color = Colors.white}) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.38),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(
          color: Colors.white.withValues(alpha: 0.45),
          width: 0.7,
        ),
      ),
      child: Text(
        text,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(fontSize: 9, color: color, height: 1.1),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final remarks = cleanLabel(vod.remarks) == '配置' ? '' : vod.remarks;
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
                  child: PosterImage(pic: vod.pic),
                ),
                if (remarks.isNotEmpty)
                  Positioned(
                    left: 4,
                    bottom: 4,
                    right: _quality.isEmpty ? 4 : 38,
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: _badge(remarks),
                    ),
                  ),
                if (_quality.isNotEmpty)
                  Positioned(
                    right: 4,
                    bottom: 4,
                    child: _badge(_quality, color: Colors.amber),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 4),
          Text(
            vod.name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 12),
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

class _DetailPageState extends State<DetailPage>
    with WidgetsBindingObserver {
  String _status = '加载详情…';
  // 详情小窗预览（借鉴 UZN）：进详情自动静音播续播集，
  // 点全屏带当前进度进播放页，不重新解析。
  Player? _previewPlayer;
  VideoController? _previewController;
  PlaySource? _previewSrc;
  Episode? _previewEp;
  String _previewFlag = '';
  int _previewIndex = 0;
  bool _previewMuted = true;
  bool _previewFailed = false;
  bool _previewPausedByUser = false;
  StreamSubscription<String>? _previewErrSub;
  final ScrollController _detailScroll = ScrollController();
  Map<String, dynamic> _vod = {};
  Map<String, List<Episode>> _lines = {};
  String _flag = '';
  Map<String, dynamic>? _tmdb;
  List<Map<String, dynamic>> _cast = [];
  int _epRange = 0; // 选集分段：0=1-20,1=21-40...

  String get _name => '${_vod['vod_name'] ?? widget.vod.name}';
  String get _pic =>
      '${_vod['vod_pic'] ?? _vod['pic'] ?? _vod['img'] ?? _vod['cover'] ?? widget.vod.pic}';
  List<Episode> get _eps => _lines[_flag] ?? [];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // 预览滚出画面自动暂停，滚回顶部恢复
    _detailScroll.addListener(() {
      final player = _previewPlayer;
      if (player == null || _previewFailed) return;
      if (_detailScroll.offset > 320 && player.state.playing) {
        player.pause();
      } else if (_detailScroll.offset < 80 &&
          !player.state.playing &&
          !_previewPausedByUser) {
        player.play();
      }
    });
    _load();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _previewErrSub?.cancel();
    _detailScroll.dispose();
    _previewPlayer?.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused) {
      _previewPlayer?.pause();
    } else if (state == AppLifecycleState.resumed &&
        !_previewPausedByUser &&
        !_previewFailed) {
      _previewPlayer?.play();
    }
  }

  Future<void> _startPreview() async {
    if (!cfgBool('detailPreview', true) || _previewPlayer != null) return;
    final target = _continueTarget;
    if (target == null) return;
    try {
      final src = await _resolve(target.$3);
      if (src == null || src.webOnly || !mounted) return;
      final h = _historyItem;
      final resume = (h != null && '${h['epName']}' == target.$3.name)
          ? (h['position'] as num?)?.toInt() ?? 0
          : 0;
      final dur = (h?['duration'] as num?)?.toInt() ?? 0;
      final player = Player(
        configuration: const PlayerConfiguration(
          title: 'CatPaw Preview',
          bufferSize: 32 * 1024 * 1024,
        ),
      );
      _previewPlayer = player;
      _previewController = VideoController(player);
      _previewSrc = src;
      _previewEp = target.$3;
      _previewFlag = target.$1;
      _previewIndex = target.$2;
      _previewErrSub = player.stream.error.listen((e) {
        if (e.isNotEmpty && mounted) {
          AppLog.warn('播放', '详情预览失败，回退海报: $e');
          setState(() => _previewFailed = true);
        }
      });
      await player.setVolume(0);
      await player.open(
        Media(
          src.url,
          httpHeaders: {
            'User-Agent':
                'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15',
            ...src.headers,
          },
          start: (dur > 0 && resume / dur > 0.95)
              ? Duration.zero
              : Duration(seconds: resume),
        ),
      );
      if (mounted) setState(() {});
    } catch (e) {
      AppLog.warn('播放', '详情预览解析失败，回退海报: $e');
      if (mounted) setState(() => _previewFailed = true);
    }
  }

  Future<void> _expandPreview() async {
    final player = _previewPlayer;
    final src = _previewSrc;
    final ep = _previewEp;
    if (player == null || src == null || ep == null) return;
    final pos = player.state.position;
    await player.pause();
    await _recordHistory(
      ep,
      position: pos.inSeconds,
      duration: player.state.duration.inSeconds,
    );
    if (!mounted) return;
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => PlayerPage(
          title: _name,
          epName: ep.name,
          url: src.url,
          headers: src.headers,
          qualities: src.qualities,
          backdrop: _backdrop,
          lines: _lines,
          flag: _previewFlag,
          epIndex: _previewIndex,
          resolveEpisode: _resolve,
          startPosition: pos,
          onProgress: (p, total, cur) => _recordHistory(
            cur ?? ep,
            position: p.inSeconds,
            duration: total.inSeconds,
          ),
        ),
      ),
    );
    if (!mounted) return;
    // 回详情后预览从播放页进度继续静音播
    final h = _historyItem;
    final back = (h?['position'] as num?)?.toInt() ?? 0;
    if (back > 0) await player.seek(Duration(seconds: back));
    if (!_previewPausedByUser && !_previewFailed) await player.play();
    setState(() {});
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
      unawaited(_startPreview());
      _loadTmdb();
    } catch (e) {
      AppLog.error('请求', '详情加载失败「$_name」: $e');
      if (mounted) setState(() => _status = '失败：$e');
    }
  }

  String get _bindKey => '${widget.site.key}|${widget.vod.id}';

  Future<void> _loadTmdbById(String type, Object id) async {
    final detail = await TmdbApi.get('$type/$id', {
      'append_to_response': 'credits',
    });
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
  }

  Future<void> _loadTmdb() async {
    if (appState.tmdbKey.isEmpty || !appState.tmdbConfig.enabled) return;
    try {
      final bound = appState.tmdbBindings[_bindKey];
      if (bound is Map && bound['id'] != null) {
        await _loadTmdbById('${bound['type'] ?? 'tv'}', bound['id']);
        return;
      }
      final wait = Duration(
        milliseconds: (appState.tmdbConfig.matchWaitSec * 1000).round(),
      );
      final search = await TmdbApi.get('search/multi', {
        'query': _name,
      }).timeout(wait > Duration.zero ? wait : const Duration(seconds: 10));
      if (search is! Map ||
          search['results'] is! List ||
          (search['results'] as List).isEmpty) {
        return;
      }
      final first = ((search['results'] as List).first as Map)
          .cast<String, dynamic>();
      final type = '${first['media_type'] ?? 'movie'}';
      if (type != 'movie' && type != 'tv') return;
      final detail = await TmdbApi.get('$type/${first['id']}', {
        'append_to_response': 'credits',
      }).timeout(wait > Duration.zero ? wait : const Duration(seconds: 10));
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
      return TmdbApi.image('$b', 'w780');
    }
    return _pic;
  }

  Map<String, dynamic>? get _historyItem {
    for (final e in appState.history) {
      if (e['siteKey'] == widget.site.key && e['vodId'] == widget.vod.id) {
        return e;
      }
    }
    return null;
  }

  (String, int, Episode)? get _continueTarget {
    final h = _historyItem;
    final epName = '${h?['epName'] ?? ''}';
    if (epName.isNotEmpty) {
      for (final entry in _lines.entries) {
        for (var i = 0; i < entry.value.length; i++) {
          if (entry.value[i].name == epName) {
            return (entry.key, i, entry.value[i]);
          }
        }
      }
    }
    if (_eps.isNotEmpty) return (_flag, 0, _eps.first);
    return null;
  }

  String get _statusTag {
    final t = '${_tmdb?['status'] ?? ''}'.trim();
    if (t.isNotEmpty) return t;
    final r = '${_vod['vod_remarks'] ?? widget.vod.remarks}'.trim();
    return r.length <= 12 ? r : '';
  }

  String get _seasonLabel {
    final m = RegExp(r'第\s*(\d+)\s*季').firstMatch(_name);
    return m == null ? '' : 'S${m.group(1)}';
  }

  Future<PlaySource?> _resolve(Episode ep) async {
    final data = await Http.postJson('${widget.site.apiBase}/play', {
      'flag': ep.flag,
      'id': ep.id,
    });
    if (data is! Map) throw const HttpException('播放接口返回异常');
    final qualities = parsePlayUrls(data['url']);
    if (qualities.isEmpty) throw const HttpException('未返回播放地址');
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
    final parse = (data['parse'] as num?)?.toInt() ?? 0;
    final url = qualities.first.$2;
    final direct =
        url.contains('.m3u8') ||
        url.contains('.mp4') ||
        url.contains('.mkv') ||
        parse == 0;
    if (parse == 1 && !direct) {
      return PlaySource(
        url: url,
        qualities: qualities,
        headers: headers,
        webOnly: true,
      );
    }
    return PlaySource(url: url, qualities: qualities, headers: headers);
  }

  Future<void> _recordHistory(
    Episode ep, {
    int? position,
    int? duration,
  }) async {
    final prev = _historyItem;
    final sameEp = prev != null && '${prev['epName']}' == ep.name;
    final pos =
        position ?? (sameEp ? (prev['position'] as num?)?.toInt() ?? 0 : 0);
    final dur =
        duration ?? (sameEp ? (prev['duration'] as num?)?.toInt() ?? 0 : 0);
    await appState.addHistory({
      'siteKey': widget.site.key,
      'siteName': widget.site.name,
      'vodId': widget.vod.id,
      'name': _name,
      'pic': _pic,
      'epName': ep.name,
      'position': pos,
      'duration': dur,
      'progress': dur > 0 ? (pos / dur).clamp(0, 1) : 0,
      'time': DateTime.now().millisecondsSinceEpoch,
    });
  }

  Future<void> _play(Episode ep, {String? flag, int? index}) async {
    await _previewPlayer?.pause();
    setState(() => _status = '解析播放地址…');
    try {
      final src = await _resolve(ep);
      if (src == null) throw const HttpException('未返回播放地址');
      await _recordHistory(ep);
      if (!mounted) return;
      if (src.webOnly) {
        Navigator.of(context).push(
          MaterialPageRoute(
            builder: (_) => WebPage(title: '$_name ${ep.name}', url: src.url),
          ),
        );
      } else {
        final h = _historyItem;
        final resume = (h != null && '${h['epName']}' == ep.name)
            ? (h['position'] as num?)?.toInt() ?? 0
            : 0;
        final dur = (h?['duration'] as num?)?.toInt() ?? 0;
        await Navigator.of(context).push(
          MaterialPageRoute(
            builder: (_) => PlayerPage(
              title: _name,
              epName: ep.name,
              url: src.url,
              headers: src.headers,
              qualities: src.qualities,
              backdrop: _backdrop,
              lines: _lines,
              flag: flag ?? ep.flag,
              epIndex: index ?? _eps.indexOf(ep),
              resolveEpisode: _resolve,
              startPosition: (dur > 0 && resume / dur > 0.95)
                  ? Duration.zero
                  : Duration(seconds: resume),
              onProgress: (pos, total, cur) => _recordHistory(
                cur ?? ep,
                position: pos.inSeconds,
                duration: total.inSeconds,
              ),
            ),
          ),
        );
        if (mounted) {
          if (!_previewPausedByUser && !_previewFailed) {
            unawaited(_previewPlayer?.play() ?? Future.value());
          }
          setState(() {});
        }
      }
      if (mounted) setState(() => _status = '');
    } catch (e) {
      AppLog.error('播放', '解析播放地址失败「$_name ${ep.name}」: $e');
      if (mounted) setState(() => _status = friendlyError(e));
    }
  }

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(msg), duration: const Duration(seconds: 2)),
    );
  }

  // 剪刀：去片头片尾设置（按剧名保存，播放自动生效）
  Future<void> _showSkipSettings() async {
    final p = await SharedPreferences.getInstance();
    var intro = p.getInt('skipIntro:$_name') ?? 0;
    var outro = p.getInt('skipOutro:$_name') ?? 0;
    if (!mounted) return;
    await showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xE617171E),
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => Padding(
          padding: EdgeInsets.fromLTRB(
            20,
            18,
            20,
            24 + MediaQuery.of(ctx).viewInsets.bottom,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                '去片头片尾',
                style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 4),
              Text(
                '「$_name」每集自动跳过，0 为关闭',
                style: const TextStyle(fontSize: 12, color: Colors.grey),
              ),
              const SizedBox(height: 16),
              Row(
                children: [
                  const Text('片头跳过'),
                  const Spacer(),
                  Text(
                    '$intro 秒',
                    style: const TextStyle(color: Color(0xFF2F7CF6)),
                  ),
                ],
              ),
              Slider(
                value: intro.toDouble().clamp(0, 300),
                max: 300,
                divisions: 60,
                label: '$intro 秒',
                onChanged: (v) => setLocal(() => intro = v.round()),
              ),
              Row(
                children: [
                  const Text('片尾跳过'),
                  const Spacer(),
                  Text(
                    '$outro 秒',
                    style: const TextStyle(color: Color(0xFF2F7CF6)),
                  ),
                ],
              ),
              Slider(
                value: outro.toDouble().clamp(0, 300),
                max: 300,
                divisions: 60,
                label: '$outro 秒',
                onChanged: (v) => setLocal(() => outro = v.round()),
              ),
              const Text(
                '片尾到达设定位置自动切下一集（无下一集时停在片尾前）。',
                style: TextStyle(fontSize: 12, color: Colors.grey),
              ),
              const SizedBox(height: 16),
              Row(
                children: [
                  TextButton(
                    onPressed: () => setLocal(() {
                      intro = 0;
                      outro = 0;
                    }),
                    child: const Text('清除'),
                  ),
                  const Spacer(),
                  FilledButton(
                    onPressed: () async {
                      await p.setInt('skipIntro:$_name', intro);
                      await p.setInt('skipOutro:$_name', outro);
                      if (ctx.mounted) Navigator.pop(ctx);
                      _toast('已保存：片头跳 $intro 秒 · 片尾跳 $outro 秒');
                    },
                    child: const Text('保存'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  // 第二个：手动匹配 TMDB（搜索选择并绑定）
  Future<void> _showTmdbMatch() async {
    if (appState.tmdbKey.isEmpty) {
      _toast('先到设置 → TMDB 配置填 Key');
      return;
    }
    final ctrl = TextEditingController(text: _name);
    var results = <Map<String, dynamic>>[];
    var searching = false;
    Future<void> search(StateSetter setLocal) async {
      setLocal(() => searching = true);
      try {
        final data = await TmdbApi.get('search/multi', {
          'query': ctrl.text.trim(),
        });
        if (data is Map && data['results'] is List) {
          results = (data['results'] as List)
              .whereType<Map>()
              .map((e) => e.cast<String, dynamic>())
              .where(
                (e) => e['media_type'] == 'movie' || e['media_type'] == 'tv',
              )
              .toList();
        }
      } catch (_) {}
      setLocal(() => searching = false);
    }

    if (!mounted) return;
    await showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xE617171E),
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) {
          if (results.isEmpty && !searching) {
            WidgetsBinding.instance.addPostFrameCallback(
              (_) => search(setLocal),
            );
          }
          return DraggableScrollableSheet(
            expand: false,
            initialChildSize: 0.75,
            builder: (_, scrollCtrl) => Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
                  child: Row(
                    children: [
                      const Text(
                        '匹配 TMDB',
                        style: TextStyle(
                          fontSize: 17,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      const Spacer(),
                      if (appState.tmdbBindings.containsKey(_bindKey))
                        TextButton(
                          onPressed: () async {
                            await appState.setTmdbBinding(_bindKey, null);
                            setState(() {
                              _tmdb = null;
                              _cast = [];
                            });
                            if (ctx.mounted) Navigator.pop(ctx);
                            _toast('已解除 TMDB 绑定');
                            _loadTmdb();
                          },
                          child: const Text('解除绑定'),
                        ),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: ctrl,
                          decoration: const InputDecoration(
                            hintText: '搜索片名',
                            isDense: true,
                          ),
                          onSubmitted: (_) => search(setLocal),
                        ),
                      ),
                      IconButton(
                        icon: const Icon(Icons.search),
                        onPressed: () => search(setLocal),
                      ),
                    ],
                  ),
                ),
                if (searching) const LinearProgressIndicator(minHeight: 2),
                Expanded(
                  child: results.isEmpty
                      ? const Center(
                          child: Text(
                            '无结果，改个片名再搜',
                            style: TextStyle(color: Colors.grey),
                          ),
                        )
                      : ListView.builder(
                          controller: scrollCtrl,
                          itemCount: results.length,
                          itemBuilder: (_, i) {
                            final r = results[i];
                            final title = '${r['title'] ?? r['name'] ?? ''}';
                            final date =
                                '${r['release_date'] ?? r['first_air_date'] ?? ''}';
                            final poster = r['poster_path'];
                            return ListTile(
                              leading: poster == null
                                  ? const SizedBox(
                                      width: 40,
                                      child: Icon(Icons.movie_outlined),
                                    )
                                  : Image.network(
                                      TmdbApi.image('$poster', 'w185'),
                                      width: 40,
                                      height: 56,
                                      fit: BoxFit.cover,
                                      errorBuilder: (_, _, _) =>
                                          const SizedBox(width: 40),
                                    ),
                              title: Text(title),
                              subtitle: Text(
                                '${r['media_type'] == 'tv' ? '剧集' : '电影'} · ${date.length >= 4 ? date.substring(0, 4) : date} · ★ ${r['vote_average'] ?? '-'}',
                              ),
                              trailing: const Icon(Icons.link),
                              onTap: () async {
                                await appState.setTmdbBinding(_bindKey, {
                                  'type': '${r['media_type']}',
                                  'id': r['id'],
                                  'title': title,
                                });
                                if (ctx.mounted) Navigator.pop(ctx);
                                await _loadTmdbById(
                                  '${r['media_type']}',
                                  r['id'],
                                );
                                _toast('已绑定 TMDB「$title」');
                              },
                            );
                          },
                        ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }

  // 日历：一键添加追剧（加入追剧日历并检查更新）
  Future<void> _toggleTracking() async {
    final on = appState.isTracking(widget.site.key, widget.vod.id);
    await appState.toggleTracking({
      'siteKey': widget.site.key,
      'siteName': widget.site.name,
      'vodId': widget.vod.id,
      'name': _name,
      'pic': _pic,
      'epCount': _eps.length,
      'remarks': _statusTag,
      'tmdbType': '${_tmdb?['media_type'] ?? ''}',
      'added': DateTime.now().millisecondsSinceEpoch,
      'lastCheck': DateTime.now().millisecondsSinceEpoch,
    });
    setState(() {});
    _toast(on ? '已移出追剧' : '已加入追剧日历，有更新会在日历里标出');
  }

  Future<void> _toggleFavorite() async {
    await appState.toggleFavorite({
      'siteKey': widget.site.key,
      'siteName': widget.site.name,
      'vodId': widget.vod.id,
      'name': _name,
      'pic': _pic,
    });
    setState(() {});
    _toast(
      appState.isFavorite(widget.site.key, widget.vod.id) ? '已收藏' : '已取消收藏',
    );
  }

  void _showEpisodeDrawer() {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xE617171E),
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
                      _play(ep, flag: _flag, index: i);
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
      backgroundColor: Colors.black,
      body: Stack(
        children: [
          // TMDB 背景铺满整页（固定不随滚动），内容浮在渐变层上
          Positioned.fill(
            child: _backdrop.isNotEmpty
                ? Image.network(
                    _backdrop,
                    fit: BoxFit.cover,
                    cacheWidth: 1080,
                    errorBuilder: (_, _, _) =>
                        Container(color: Colors.grey.shade900),
                  )
                : Container(color: Colors.grey.shade900),
          ),
          const Positioned.fill(
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [
                    Color(0x73000000),
                    Color(0x26000000),
                    Color(0xB8000000),
                    Color(0xF2000000),
                  ],
                  stops: [0, 0.32, 0.62, 1],
                ),
              ),
            ),
          ),
          CustomScrollView(
            controller: _detailScroll,
            slivers: [
              SliverAppBar(
                expandedHeight: (MediaQuery.sizeOf(context).height * 0.6).clamp(
                  460.0,
                  580.0,
                ),
                pinned: true,
                backgroundColor: Colors.transparent,
                surfaceTintColor: Colors.transparent,
                elevation: 0,
                foregroundColor: Colors.white,
                iconTheme: const IconThemeData(color: Colors.white),
                actionsIconTheme: const IconThemeData(color: Colors.white),
                leading: Padding(
                  padding: const EdgeInsets.only(left: 10),
                  child: Glass(
                    radius: 19,
                    dark: true,
                    child: SizedBox(
                      width: 38,
                      height: 38,
                      child: IconButton(
                        padding: EdgeInsets.zero,
                        style: IconButton.styleFrom(
                          backgroundColor: Colors.transparent,
                          side: BorderSide.none,
                        ),
                        icon: const Icon(
                          Icons.arrow_back,
                          size: 20,
                          color: Colors.white,
                        ),
                        onPressed: () => Navigator.pop(context),
                      ),
                    ),
                  ),
                ),
                actions: [
                  Padding(
                    padding: const EdgeInsets.only(right: 12),
                    child: Glass(
                      radius: 22,
                      dark: true,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 4),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            IconButton(
                              tooltip: '去片头片尾',
                              style: IconButton.styleFrom(
                                backgroundColor: Colors.transparent,
                                side: BorderSide.none,
                              ),
                              icon: const Icon(Icons.content_cut, size: 20),
                              onPressed: _showSkipSettings,
                            ),
                            IconButton(
                              tooltip: '匹配 TMDB',
                              style: IconButton.styleFrom(
                                backgroundColor: Colors.transparent,
                                side: BorderSide.none,
                              ),
                              icon: Icon(
                                Icons.movie_creation_outlined,
                                size: 20,
                                color:
                                    appState.tmdbBindings.containsKey(_bindKey)
                                    ? const Color(0xFF2F7CF6)
                                    : null,
                              ),
                              onPressed: _showTmdbMatch,
                            ),
                            IconButton(
                              tooltip: '追剧',
                              style: IconButton.styleFrom(
                                backgroundColor: Colors.transparent,
                                side: BorderSide.none,
                              ),
                              icon: Icon(
                                appState.isTracking(
                                      widget.site.key,
                                      widget.vod.id,
                                    )
                                    ? Icons.calendar_month
                                    : Icons.calendar_month_outlined,
                                size: 20,
                                color:
                                    appState.isTracking(
                                      widget.site.key,
                                      widget.vod.id,
                                    )
                                    ? const Color(0xFF2F7CF6)
                                    : null,
                              ),
                              onPressed: _toggleTracking,
                            ),
                            IconButton(
                              tooltip: '收藏',
                              style: IconButton.styleFrom(
                                backgroundColor: Colors.transparent,
                                side: BorderSide.none,
                              ),
                              icon: Icon(
                                fav ? Icons.favorite : Icons.favorite_border,
                                size: 20,
                                color: fav ? Colors.red : null,
                              ),
                              onPressed: _toggleFavorite,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ],
                flexibleSpace: FlexibleSpaceBar(
                  background: Stack(
                    fit: StackFit.expand,
                    children: [
                      if (_previewPlayer != null &&
                          _previewController != null &&
                          !_previewFailed)
                        Video(
                          controller: _previewController!,
                          fit: BoxFit.cover,
                          controls: (_) => const SizedBox.shrink(),
                        ),
                      if (_previewPlayer != null && !_previewFailed)
                        Positioned(
                          right: 12,
                          bottom: 104,
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Glass(
                                radius: 18,
                                dark: true,
                                child: IconButton(
                                  padding: EdgeInsets.zero,
                                  constraints: const BoxConstraints(
                                    minWidth: 36,
                                    minHeight: 36,
                                  ),
                                  icon: Icon(
                                    _previewMuted
                                        ? Icons.volume_off
                                        : Icons.volume_up,
                                    size: 18,
                                    color: Colors.white,
                                  ),
                                  onPressed: () {
                                    setState(
                                      () => _previewMuted = !_previewMuted,
                                    );
                                    _previewPlayer?.setVolume(
                                      _previewMuted ? 0 : 100,
                                    );
                                  },
                                ),
                              ),
                              const SizedBox(width: 8),
                              Glass(
                                radius: 18,
                                dark: true,
                                child: IconButton(
                                  padding: EdgeInsets.zero,
                                  constraints: const BoxConstraints(
                                    minWidth: 36,
                                    minHeight: 36,
                                  ),
                                  icon: const Icon(
                                    Icons.fullscreen,
                                    size: 18,
                                    color: Colors.white,
                                  ),
                                  onPressed: _expandPreview,
                                ),
                              ),
                            ],
                          ),
                        ),
                      Positioned(
                        left: 16,
                        right: 16,
                        bottom: 16,
                        child: Column(
                          children: [
                            Text(
                              _name,
                              textAlign: TextAlign.center,
                              style: const TextStyle(
                                fontSize: 28,
                                fontWeight: FontWeight.bold,
                                color: Colors.white,
                                shadows: [
                                  Shadow(color: Colors.black87, blurRadius: 12),
                                ],
                              ),
                            ),
                            const SizedBox(height: 10),
                            Wrap(
                              spacing: 8,
                              alignment: WrapAlignment.center,
                              children: [
                                if (year.isNotEmpty) _tag(year),
                                if (score.isNotEmpty && score != '0.0')
                                  _tag('★ $score'),
                                if (_eps.isNotEmpty) _tag('${_eps.length} ep'),
                                if (_statusTag.isNotEmpty) _tag(_statusTag),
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
                      Builder(
                        builder: (_) {
                          final target = _continueTarget;
                          final h = _historyItem;
                          final pos = (h?['position'] as num?)?.toInt() ?? 0;
                          final dur = (h?['duration'] as num?)?.toInt() ?? 0;
                          final pct = dur > 0 ? pos / dur : 0.0;
                          String fmt(int sec) =>
                              '${(sec ~/ 60).toString().padLeft(2, '0')}:${(sec % 60).toString().padLeft(2, '0')}';
                          return Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Expanded(
                                child: Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    FilledButton(
                                      style: FilledButton.styleFrom(
                                        backgroundColor: const Color(0xFF1F6F4A)
                                            .withValues(alpha: 0.62),
                                        foregroundColor: Colors.white,
                                        side: const BorderSide(
                                          color: Colors.white38,
                                          width: 0.8,
                                        ),
                                        shape: RoundedRectangleBorder(
                                          borderRadius: BorderRadius.circular(
                                            28,
                                          ),
                                        ),
                                        padding: const EdgeInsets.symmetric(
                                          vertical: 10,
                                        ),
                                      ),
                                      onPressed: target == null
                                          ? null
                                          : () => _play(
                                              target.$3,
                                              flag: target.$1,
                                              index: target.$2,
                                            ),
                                      child: Column(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          Row(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              const Icon(
                                                Icons.play_arrow,
                                                size: 18,
                                              ),
                                              const SizedBox(width: 4),
                                              Text(
                                                target == null
                                                    ? '继续播放'
                                                    : '继续播放 · 第 ${target.$2 + 1} 集',
                                                style: const TextStyle(
                                                  fontWeight: FontWeight.w600,
                                                ),
                                              ),
                                            ],
                                          ),
                                          if (pos > 0 && dur > 0)
                                            Text(
                                              '已播至 ${fmt(pos)} · ${(pct * 100).round()}%',
                                              style: const TextStyle(
                                                fontSize: 11,
                                                color: Colors.white70,
                                              ),
                                            ),
                                        ],
                                      ),
                                    ),
                                    if (pos > 0 && dur > 0) ...[
                                      const SizedBox(height: 6),
                                      ClipRRect(
                                        borderRadius: BorderRadius.circular(3),
                                        child: LinearProgressIndicator(
                                          value: pct.clamp(0, 1),
                                          minHeight: 4,
                                          backgroundColor: Colors.white12,
                                          color: const Color(0xFF2F7CF6),
                                        ),
                                      ),
                                    ],
                                  ],
                                ),
                              ),
                              const SizedBox(width: 10),
                              if (_lines.isNotEmpty)
                                PopupMenuButton<String>(
                                  color: const Color(0xFF1C1C22),
                                  initialValue: _flag,
                                  onSelected: (v) => setState(() => _flag = v),
                                  itemBuilder: (_) => [
                                    for (final f in _lines.keys)
                                      PopupMenuItem(
                                        value: f,
                                        child: Text(
                                          '$f (${_lines[f]!.length})',
                                          style: const TextStyle(
                                            color: Colors.white,
                                          ),
                                        ),
                                      ),
                                  ],
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 14,
                                      vertical: 12,
                                    ),
                                    decoration: glassDeco(
                                      radius: 24,
                                      dark: true,
                                    ),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Text(
                                          '$_flag (${_eps.length})',
                                          style: const TextStyle(
                                            fontSize: 13,
                                            color: Colors.white,
                                          ),
                                        ),
                                        const Icon(
                                          Icons.expand_more,
                                          size: 16,
                                          color: Colors.white,
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                            ],
                          );
                        },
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
                                color: Colors.white,
                              ),
                            ),
                            const Spacer(),
                            TextButton(
                              onPressed: _showEpisodeDrawer,
                              style: TextButton.styleFrom(
                                foregroundColor: Colors.white70,
                              ),
                              child: const Text('全部 ›'),
                            ),
                          ],
                        ),
                        if (_eps.length > 20) ...[
                          const SizedBox(height: 8),
                          SizedBox(
                            height: 36,
                            child: ListView(
                              scrollDirection: Axis.horizontal,
                              children: [
                                for (var r = 0; r * 20 < _eps.length; r++)
                                  Padding(
                                    padding: const EdgeInsets.only(right: 8),
                                    child: InkWell(
                                      onTap: () => setState(() => _epRange = r),
                                      borderRadius: BorderRadius.circular(16),
                                      child: Container(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 14,
                                          vertical: 8,
                                        ),
                                        decoration: glassDeco(
                                          radius: 16,
                                          dark: true,
                                          tint: _epRange == r
                                              ? const Color(0xFF2F7CF6)
                                              : null,
                                        ),
                                        child: Text(
                                          '${r * 20 + 1}-${(r * 20 + 20).clamp(0, _eps.length)}',
                                          style: const TextStyle(
                                            fontSize: 12,
                                            color: Colors.white,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ],
                        const SizedBox(height: 10),
                        SizedBox(
                          height: 124,
                          child: ListView.builder(
                            scrollDirection: Axis.horizontal,
                            itemCount: (_eps.length - _epRange * 20).clamp(
                              0,
                              20,
                            ),
                            itemBuilder: (_, j) {
                              final i = _epRange * 20 + j;
                              final ep = _eps[i];
                              final isCurrent =
                                  '${_historyItem?['epName'] ?? ''}' == ep.name;
                              return InkWell(
                                onTap: () => _play(ep, flag: _flag, index: i),
                                child: Container(
                                  width: 156,
                                  margin: const EdgeInsets.only(right: 10),
                                  decoration: glassDeco(
                                    radius: 14,
                                    dark: true,
                                    borderColor: isCurrent
                                        ? const Color(0xFF2F7CF6)
                                        : null,
                                  ),
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      ClipRRect(
                                        borderRadius:
                                            const BorderRadius.vertical(
                                              top: Radius.circular(10),
                                            ),
                                        child: Stack(
                                          children: [
                                            _backdrop.isEmpty
                                                ? Container(
                                                    height: 86,
                                                    width: 156,
                                                    color: Colors.grey.shade800,
                                                  )
                                                : Image.network(
                                                    _backdrop,
                                                    height: 86,
                                                    width: 156,
                                                    fit: BoxFit.cover,
                                                    cacheWidth: 720,
                                                    errorBuilder: (_, _, _) =>
                                                        Container(
                                                          height: 94,
                                                          width: 168,
                                                          color: Colors
                                                              .grey
                                                              .shade800,
                                                        ),
                                                  ),
                                            if (_seasonLabel.isNotEmpty)
                                              Positioned(
                                                left: 6,
                                                top: 6,
                                                child: _miniBadge(
                                                  '$_seasonLabel E${i + 1}',
                                                  const Color(0xFF2F7CF6),
                                                ),
                                              ),
                                            if (ep.size.isNotEmpty)
                                              Positioned(
                                                right: 6,
                                                top: 6,
                                                child: _miniBadge(
                                                  ep.size.replaceAll(' ', ''),
                                                  Colors.black54,
                                                ),
                                              ),
                                            if (isCurrent)
                                              const Positioned(
                                                right: 6,
                                                bottom: 6,
                                                child: CircleAvatar(
                                                  radius: 11,
                                                  backgroundColor: Color(
                                                    0xFF2F7CF6,
                                                  ),
                                                  child: Icon(
                                                    Icons.play_arrow,
                                                    size: 14,
                                                    color: Colors.white,
                                                  ),
                                                ),
                                              ),
                                          ],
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
                                                color: Colors.white,
                                              ),
                                            ),
                                            Text(
                                              ep.name,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: const TextStyle(
                                                fontSize: 11,
                                                color: Colors.white60,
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
                            color: Colors.white,
                          ),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          overview,
                          style: const TextStyle(
                            color: Colors.white70,
                            height: 1.5,
                          ),
                        ),
                      ],
                      if (_cast.isNotEmpty) ...[
                        const SizedBox(height: 18),
                        const Text(
                          '演职员',
                          style: TextStyle(
                            fontSize: 17,
                            fontWeight: FontWeight.bold,
                            color: Colors.white,
                          ),
                        ),
                        const SizedBox(height: 10),
                        SizedBox(
                          height: 112,
                          child: ListView.builder(
                            scrollDirection: Axis.horizontal,
                            itemCount: _cast.length,
                            itemBuilder: (_, i) {
                              final c = _cast[i];
                              final p = c['profile_path'];
                              return Container(
                                width: 76,
                                margin: const EdgeInsets.only(right: 10),
                                padding: const EdgeInsets.symmetric(
                                  vertical: 8,
                                  horizontal: 4,
                                ),
                                decoration: glassDeco(radius: 16, dark: true),
                                child: Column(
                                  children: [
                                    CircleAvatar(
                                      radius: 30,
                                      backgroundImage: p == null
                                          ? null
                                          : NetworkImage(
                                              TmdbApi.image('$p', 'w185'),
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
                                      style: const TextStyle(
                                        fontSize: 11,
                                        color: Colors.white,
                                      ),
                                    ),
                                    Text(
                                      '${c['character'] ?? ''}',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        fontSize: 10,
                                        color: Colors.white60,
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
                            color: Colors.white,
                          ),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          actors,
                          style: const TextStyle(color: Colors.white70),
                        ),
                      ],
                      const SizedBox(height: 40),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _miniBadge(String t, Color bg) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
    decoration: BoxDecoration(
      color: bg,
      borderRadius: BorderRadius.circular(4),
    ),
    child: Text(
      t,
      style: const TextStyle(
        fontSize: 10,
        fontWeight: FontWeight.w600,
        color: Colors.white,
      ),
    ),
  );

  Widget _tag(String t) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
    decoration: glassDeco(radius: 12, dark: true),
    child: Text(t, style: const TextStyle(fontSize: 12, color: Colors.white)),
  );
}

// ---------------- MPV 播放器（UZ 形态） ----------------
class PlaySource {
  final String url;
  final List<(String, String)> qualities;
  final Map<String, String> headers;
  final bool webOnly;
  const PlaySource({
    required this.url,
    required this.qualities,
    required this.headers,
    this.webOnly = false,
  });
}

typedef EpisodeResolver = Future<PlaySource?> Function(Episode ep);

class PlayerPage extends StatefulWidget {
  final String title;
  final String epName;
  final String url;
  final Map<String, String> headers;
  final List<(String, String)> qualities;
  final String backdrop;
  final Map<String, List<Episode>> lines;
  final String flag;
  final int epIndex;
  final EpisodeResolver? resolveEpisode;
  final Duration startPosition;
  final void Function(Duration pos, Duration dur, Episode? ep)? onProgress;
  const PlayerPage({
    super.key,
    required this.title,
    this.epName = '',
    required this.url,
    required this.headers,
    this.qualities = const [],
    this.backdrop = '',
    this.lines = const {},
    this.flag = '',
    this.epIndex = 0,
    this.resolveEpisode,
    this.startPosition = Duration.zero,
    this.onProgress,
  });
  @override
  State<PlayerPage> createState() => _PlayerPageState();
}

class _PlayerPageState extends State<PlayerPage> {
  late final Player _player;
  // 标准纹理与 HDR 表面互斥（spike-62 重触发构建）：
  // VideoController 一创建就会异步把
  // vo 写成 libmpv，若与 HDR attach 并存会竞态改写输出，
  // 表现为有声音没画面。只在真正回退标准输出时才创建它。
  VideoController? _controller;
  HdrVideoController? _hdrController;
  bool _useHdr = false;
  bool _hdrDecided = false;
  bool _hdrVerified = false;
  int _openSession = 0;
  DateTime? _openedAt;
  int _videoStage = 0;
  bool _videoFallbackBusy = false;
  bool _videoLogged = false;
  int _lastFrameNum = -1;
  Duration _lastFramePos = Duration.zero;
  DateTime _lastFrameAdvance = DateTime.now();
  String _error = '';
  late String _currentUrl;
  late String _currentLabel;
  late Map<String, String> _headers;
  late List<(String, String)> _qualities;
  late String _flag;
  late int _epIndex;
  String _epName = '';
  bool _show = true;
  bool _locked = false;
  bool _danmaku = false;
  bool _hwdec = true;
  int _fitMode = 0; // 0 适配 1 裁剪 2 拉伸
  double _rate = 1.0;
  Timer? _hideTimer;
  Timer? _badgeTimer;
  Timer? _subTimer;
  int _qualityProfile = 1;
  double _subDelay = 0;
  bool _subUserPicked = false;
  String _tracksSig = '';
  List<SubtitleCue> _extCues = const [];
  String _aiOriginal = '';
  String _aiTranslated = '';
  bool _aiBusy = false;
  int _aiPrefetchAt = -1;
  Timer? _clockTimer;
  Timer? _sleepTimer;
  int _sleepMinutes = 0; // 0 关，-1 播完本集
  final Map<String, PlaySource> _preloaded = {}; // 下一集预解析缓存
  bool _preloading = false;
  StreamSubscription<String>? _errSub;
  final Map<String, String> _props = {};
  int? _battery;
  DateTime _now = DateTime.now();
  Duration _seekTarget = Duration.zero;
  bool _seeking = false;
  // 进度条缩略图（借鉴 UZN）：第二路静音播放器 seek 到目标
  // 位置截帧，按 10 秒分桶缓存，拖动时显示。
  Player? _thumbPlayer;
  VideoController? _thumbController;
  String _thumbUrl = '';
  Uint8List? _thumbBytes;
  Timer? _thumbTimer;
  bool _thumbBusy = false;
  Duration? _thumbPending;
  final Map<int, Uint8List> _thumbCache = {};
  int _skipIntro = 0;
  int _skipOutro = 0;
  bool _outroTriggered = false;
  DateTime _lastProgressSave = DateTime.fromMillisecondsSinceEpoch(0);
  // 卡顿自动换线
  bool _autoSwitch = true;
  bool _autoSwitching = false;
  final Set<String> _triedFlags = {};
  DateTime? _bufferingSince;
  Duration _lastPos = Duration.zero;
  DateTime _lastPosAdvance = DateTime.now();
  StreamSubscription<bool>? _bufSub;
  StreamSubscription<Duration>? _posSub;
  // 手势：左滑亮度 / 右滑倍速 / 横滑进度
  double _brightness = 0.7;
  double? _origBrightness;
  String _hud = '';
  IconData _hudIcon = Icons.info_outline;
  double? _hudValue;
  Timer? _hudTimer;
  double _dragStartX = 0;
  double _dragTotalDy = 0;
  double _dragStartBrightness = 0.7;
  double _dragStartRate = 1.0;
  double _volume = 100;
  double _dragStartVolume = 100;
  double _rateBeforeLongPress = 1.0;
  double _longPressStartY = 0;
  Duration _dragStartPos = Duration.zero;
  double _dragTotalDx = 0;

  void _showHud(String text, IconData icon, [double? value]) {
    _hudTimer?.cancel();
    setState(() {
      _hud = text;
      _hudIcon = icon;
      _hudValue = value;
    });
    _hudTimer = Timer(const Duration(milliseconds: 900), () {
      if (mounted) setState(() => _hud = '');
    });
  }

  List<Episode> get _eps => widget.lines[_flag] ?? const [];
  Episode? get _curEp =>
      (_epIndex >= 0 && _epIndex < _eps.length) ? _eps[_epIndex] : null;
  NativePlayer? get _native => _player.platform is NativePlayer
      ? _player.platform as NativePlayer
      : null;

  Future<String> _prop(String name) async {
    try {
      return await _native?.getProperty(name) ?? '';
    } catch (_) {
      return '';
    }
  }

  Future<void> _setProp(String name, String value) async {
    try {
      await _native?.setProperty(name, value);
    } catch (_) {}
  }

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(msg), duration: const Duration(seconds: 2)),
    );
  }

  void _armHide() {
    _hideTimer?.cancel();
    if (_locked) return;
    _hideTimer = Timer(const Duration(seconds: 5), () {
      if (mounted && _error.isEmpty) setState(() => _show = false);
    });
  }

  void _open(
    String label,
    String url, {
    Duration? start,
    bool keepStage = false,
  }) {
    if (!keepStage) _videoStage = 0;
    final session = ++_openSession;
    _openedAt = DateTime.now();
    _videoLogged = false;
    _aiOriginal = '';
    _aiTranslated = '';
    _aiPrefetchAt = -1;
    _thumbCache.clear();
    _thumbBytes = null;
    _thumbUrl = '';
    _lastFrameNum = -1;
    _lastFramePos = Duration.zero;
    _lastFrameAdvance = DateTime.now();
    setState(() {
      _currentLabel = label;
      _currentUrl = url;
      _error = '';
      _props.clear();
    });
    final headers = <String, String>{
      'User-Agent': 'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15',
      ..._headers,
    };
    AppLog.info(
      '播放',
      '打开片源 session=$session output=${_useHdr ? 'HDR' : '标准'} '
          'label=$label start=${start?.inSeconds ?? 0}s',
    );
    _player.open(Media(url, httpHeaders: headers, start: start));
    _player.setRate(_rate);
    // HDR 尚未验证时，等视频轨真正出现再查输出；慢源加载中
    // 不拆表面、不重开，避免把正在下载的代理流打断。
    if (_useHdr && !_hdrVerified) {
      unawaited(_verifyHdrOutput(session));
    }
  }

  void _ensureStandardController() {
    _controller ??= VideoController(
      _player,
      configuration: VideoControllerConfiguration(
        hwdec: _hwdec ? 'auto' : 'no',
      ),
    );
  }

  Future<void> _fallbackToStandard(
    String reason, {
    Duration? start,
    bool reopen = true,
  }) async {
    if (_videoFallbackBusy) return;
    _videoFallbackBusy = true;
    final pos = start ?? _player.state.position;
    try {
      AppLog.warn('播放', '回退标准输出: $reason pos=${pos.inSeconds}s');
      final hdr = _hdrController;
      _hdrController = null;
      _hdrVerified = false;
      await hdr?.detach();
      if (!mounted) return;
      // detach 完成后再创建标准纹理控制器，二者永不同时写 vo。
      _ensureStandardController();
      setState(() {
        _useHdr = false;
        _hdrDecided = true;
      });
      if (reopen) {
        _open(
          _currentLabel,
          _currentUrl,
          start: pos > Duration.zero ? pos : _initialStart(),
          keepStage: true,
        );
      }
    } finally {
      _videoFallbackBusy = false;
    }
  }

  Future<void> _verifyHdrOutput(int session) async {
    // 最长等 2 分钟视频轨出现；期间只观察，不拆、不重开。
    for (var i = 0; i < 240; i++) {
      if (!mounted || session != _openSession || !_useHdr) return;
      final vp = _player.state.videoParams;
      if ((vp.w ?? 0) > 0 && (vp.h ?? 0) > 0) break;
      if (_error.isNotEmpty) return;
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    if (!mounted || session != _openSession || !_useHdr) return;
    final vp = _player.state.videoParams;
    if ((vp.w ?? 0) <= 0 || (vp.h ?? 0) <= 0) {
      AppLog.warn('播放', 'HDR 输出检查跳过: 视频轨仍未出现，不拆表面不重开');
      return;
    }
    final hdr = _hdrController;
    if (hdr == null) return;
    final start = await hdr.awaitVideoOutput();
    AppLog.info(
      '播放',
      'HDR 输出检查: $start, useHdr=$_useHdr, video=${vp.w}x${vp.h}',
    );
    if (!mounted || session != _openSession || !_useHdr) return;
    if (start == HdrOutputStart.started) {
      _hdrVerified = true;
      setState(() => _hdrDecided = true);
      return;
    }
    _videoStage = 1;
    _toast('画面异常，已切换标准输出');
    await _fallbackToStandard('HDR 输出未启动($start)');
  }

  Future<void> _startPlayback() async {
    final eligibility = await hdrSurfaceEligibility();
    if (!mounted) return;
    if (!eligibility.eligible) {
      _ensureStandardController();
      setState(() => _hdrDecided = true);
      _open(_currentLabel, _currentUrl, start: _initialStart());
      return;
    }
    final hdr = HdrVideoController(_player);
    _hdrController = hdr;
    setState(() => _useHdr = true);
    final attach = await hdr.attach();
    if (!mounted) return;
    if (attach != HdrAttachResult.attached) {
      AppLog.warn('播放', 'HDR attach 失败: $attach，回退标准输出');
      await _fallbackToStandard(
        'HDR attach $attach',
        start: _initialStart(),
        reopen: false,
      );
      if (mounted) {
        _open(_currentLabel, _currentUrl, start: _initialStart());
      }
      return;
    }
    _open(_currentLabel, _currentUrl, start: _initialStart());
  }

  Duration? _initialStart() {
    if (widget.startPosition > const Duration(seconds: 5)) {
      return widget.startPosition;
    }
    if (_skipIntro > 0) return Duration(seconds: _skipIntro);
    return null;
  }

  Future<void> _loadPrefs() async {
    final p = await SharedPreferences.getInstance();
    _skipIntro = p.getInt('skipIntro:${widget.title}') ?? 0;
    _skipOutro = p.getInt('skipOutro:${widget.title}') ?? 0;
    _autoSwitch = p.getBool('playerAutoSwitch') ?? true;
    try {
      final b = await const MethodChannel('catpaw/node')
          .invokeMethod<double>('brightness');
      if (b != null) {
        _brightness = b;
        _origBrightness = b;
      }
    } catch (_) {}
    _hwdec = cfgBool('playerHwdec', p.getBool('playerHwdec') ?? true);
    _fitMode = cfgInt('playerFit', p.getInt('playerFit') ?? 0);
    _rate = cfgNum('defaultRate', 1.0);
    if (mounted) setState(() {});
    // 字幕大小/透明度落到 MPV 属性
    await _setProp('sub-scale', cfgNum('subtitleScale', 1.0).toString());
    await _setProp('sub-opacity', cfgNum('subtitleOpacity', 1.0).toString());
    _qualityProfile = cfgInt('qualityProfile', 1).clamp(0, 2);
    _subDelay = cfgNum('subtitleDelay', 0);
    await _applyQualityProfile();
    await _setProp('sub-delay', _subDelay.toString());
  }

  // 有声无画看门狗：播放推进但无视频尺寸/无视频输出/标准纹理
  // 尺寸为 0 时，先拆 HDR 切标准输出，再关硬解重开，续播进度。
  Future<void> _videoWatchdog() async {
    if (_videoFallbackBusy || _error.isNotEmpty) return;
    final st = _player.state;
    final opened = _openedAt;
    if (opened == null || !st.playing || st.buffering) return;
    if (DateTime.now().difference(opened) < const Duration(seconds: 8)) return;
    if (st.position < const Duration(seconds: 3)) return;
    final w = int.tryParse(_props['width'] ?? '') ?? st.videoParams.w ?? 0;
    final h = int.tryParse(_props['height'] ?? '') ?? st.videoParams.h ?? 0;
    final vo = (_props['current-vo'] ?? '').trim();
    final rect = _controller?.rect.value;
    final textureZero =
        !_useHdr &&
        _controller != null &&
        (rect == null || rect.width <= 0 || rect.height <= 0);
    final frameNum = int.tryParse(_props['estimated-frame-number'] ?? '') ?? -1;
    if (frameNum > _lastFrameNum) {
      _lastFrameNum = frameNum;
      _lastFramePos = st.position;
      _lastFrameAdvance = DateTime.now();
    }
    final frameStalled =
        frameNum >= 0 &&
        w > 0 &&
        h > 0 &&
        st.position - _lastFramePos >= const Duration(seconds: 3) &&
        DateTime.now().difference(_lastFrameAdvance) >=
            const Duration(seconds: 5);
    if (w > 0 &&
        h > 0 &&
        vo.isNotEmpty &&
        vo != 'null' &&
        !textureZero &&
        !frameStalled) {
      if (!_videoLogged) {
        _videoLogged = true;
        AppLog.info(
          '播放',
          '视频输出正常: ${w}x$h vo=$vo rect=${rect?.width}x${rect?.height} '
              'codec=${_props['video-format']} hwdec=${_props['hwdec-current']} hdr=$_useHdr frame=$frameNum',
        );
      }
      return;
    }
    if (_videoStage >= 2) return;
    final pos = st.position;
    if (_videoStage == 0 && _useHdr) {
      _videoStage = 1;
      _toast('画面异常，已切换标准输出');
      await _fallbackToStandard(
        '有声无画 w=$w h=$h vo=$vo frame=$frameNum stalled=$frameStalled',
        start: pos,
      );
      return;
    }
    _videoStage = 2;
    _videoFallbackBusy = true;
    try {
      AppLog.warn(
        '播放',
        '仍无画面(w=$w h=$h vo=$vo rect=${rect?.width}x${rect?.height})，'
            '标准输出+软件解码续播',
      );
      if (_useHdr) {
        // _fallbackToStandard 会占用 _videoFallbackBusy，先释放再调用。
        _videoFallbackBusy = false;
        await _fallbackToStandard('有声无画二次回退', start: pos, reopen: false);
        _videoFallbackBusy = true;
      } else {
        _ensureStandardController();
      }
      await _setProp('vo', 'libmpv');
      await _setProp('hwdec', 'no');
      await _setProp('vid', 'auto');
      if (!mounted) return;
      _toast('画面异常，已切换软件解码');
      _open(_currentLabel, _currentUrl, start: pos, keepStage: true);
    } finally {
      _videoFallbackBusy = false;
    }
  }

  // ---------- 画质档位 ----------
  /// 画质档位：0 流畅 1 均衡 2 画质（缩放/去色带/缓存）。
  Future<void> _applyQualityProfile() async {
    final props = switch (_qualityProfile) {
      0 => {
        'scale': 'bilinear',
        'cscale': 'bilinear',
        'dscale': 'bilinear',
        'deband': 'no',
        'interpolation': 'no',
        'demuxer-max-bytes': '64MiB',
        'demuxer-max-back-bytes': '32MiB',
      },
      2 => {
        'scale': 'ewa_lanczossharp',
        'cscale': 'ewa_lanczossoft',
        'dscale': 'mitchell',
        'deband': 'yes',
        'deband-iterations': '2',
        'interpolation': 'yes',
        'tscale': 'oversample',
        'demuxer-max-bytes': '256MiB',
        'demuxer-max-back-bytes': '128MiB',
      },
      _ => {
        'scale': 'spline36',
        'cscale': 'mitchell',
        'dscale': 'mitchell',
        'deband': 'yes',
        'deband-iterations': '1',
        'interpolation': 'no',
        'demuxer-max-bytes': '128MiB',
        'demuxer-max-back-bytes': '64MiB',
      },
    };
    for (final e in props.entries) {
      await _setProp(e.key, e.value);
    }
  }

  // ---------- 智能选字幕轨（简中优先，用户手选后不覆盖） ----------
  void _maybeSmartSubtitle() {
    if (!cfgBool('smartSubtitle', true) || _subUserPicked) return;
    final subs = _player.state.tracks.subtitle
        .where((t) => t.id != 'no' && t.id != 'auto')
        .toList();
    if (subs.isEmpty) return;
    final sig = subs.map((t) => t.id).join(',');
    if (sig == _tracksSig) return;
    _tracksSig = sig;
    int score(SubtitleTrack t) {
      final s = '${t.title ?? ''} ${t.language ?? ''}'.toLowerCase();
      if (s.contains('简') ||
          s.contains('chs') ||
          s.contains('zh-hans') ||
          s.contains('hans') ||
          s.contains('gb'))
        return 0;
      if (s.contains('繁') ||
          s.contains('cht') ||
          s.contains('zh-hant') ||
          s.contains('hant') ||
          s.contains('big5'))
        return 2;
      if (s.contains('中文') ||
          s.contains('chi') ||
          s.contains('zho') ||
          s.contains('zh'))
        return 1;
      if (s.contains('双语')) return 1;
      if (s.contains('eng') || s.contains('english') || s.contains('英'))
        return 3;
      return 4;
    }

    subs.sort((a, b) => score(a).compareTo(score(b)));
    final best = subs.first;
    if (score(best) <= 3 && _player.state.track.subtitle.id != best.id) {
      _player.setSubtitleTrack(best);
      AppLog.info('字幕', '智能选轨: ${best.title ?? best.language ?? best.id}');
    }
  }

  // ---------- AI 实时翻译 ----------
  bool get _aiOn => cfgBool('aiTranslateEnabled', false);

  Future<void> _aiTick() async {
    if (!_aiOn || !mounted) return;
    if (!AiTranslator.configured) return;
    final pos =
        _player.state.position +
        Duration(milliseconds: (_subDelay * 1000).round());
    String current = '';
    if (_extCues.isNotEmpty) {
      for (final c in _extCues) {
        if (pos >= c.start && pos <= c.end) {
          current = c.text;
          break;
        }
        if (c.start > pos) break;
      }
      // 预译接下来 24 句，一次批量请求，后续零延迟
      final idx = _extCues.indexWhere((c) => c.end >= pos);
      if (idx >= 0 && idx != _aiPrefetchAt) {
        _aiPrefetchAt = idx;
        final upcoming = _extCues
            .skip(idx)
            .take(24)
            .map((c) => c.text)
            .toList();
        unawaited(
          AiTranslator.translateBatch(upcoming).then((_) {
            if (mounted) setState(() {});
          }),
        );
      }
    } else {
      current = (_props['sub-text'] ?? '').trim();
    }
    if (current.isEmpty) {
      if (_aiOriginal.isNotEmpty && mounted) {
        setState(() {
          _aiOriginal = '';
          _aiTranslated = '';
        });
      }
      return;
    }
    if (current == _aiOriginal) return;
    final cached = AiTranslator.cached(current);
    setState(() {
      _aiOriginal = current;
      _aiTranslated = cached ?? '';
    });
    if (cached == null && AiTranslator.needsTranslate(current) && !_aiBusy) {
      _aiBusy = true;
      try {
        final r = await AiTranslator.translateLine(current);
        if (mounted && r != null && _aiOriginal == current) {
          setState(() => _aiTranslated = r);
        }
      } finally {
        _aiBusy = false;
      }
    }
  }

  // ---------- 字幕搜索 ----------
  void _showSubtitleSearch() {
    _hideTimer?.cancel();
    final ctrl = TextEditingController(
      text: _epName.isEmpty ? widget.title : '${widget.title} $_epName',
    );
    var loading = false;
    var searched = false;
    var autoStarted = false;
    List<SubtitleHit> hits = const [];
    Map<String, String> status = const {};
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (sheetCtx) => StatefulBuilder(
        builder: (sheetCtx, setSheet) {
          Future<void> doSearch() async {
            final kw = ctrl.text.trim();
            if (kw.isEmpty || loading) return;
            setSheet(() => loading = true);
            final (r, st) = await searchSubtitlesAll(kw);
            if (!sheetCtx.mounted) return;
            setSheet(() {
              hits = r;
              status = st;
              loading = false;
              searched = true;
            });
          }

          if (!autoStarted) {
            autoStarted = true;
            WidgetsBinding.instance.addPostFrameCallback((_) => doSearch());
          }
          return _sheetShell(
            '字幕搜索 · Assrt/迅雷/字幕猫',
            SizedBox(
              height: MediaQuery.of(sheetCtx).size.height * 0.62,
              child: Column(
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: ctrl,
                          decoration: const InputDecoration(
                            hintText: '片名 / 集名',
                            isDense: true,
                          ),
                          onSubmitted: (_) => doSearch(),
                        ),
                      ),
                      const SizedBox(width: 8),
                      FilledButton(
                        onPressed: loading ? null : doSearch,
                        child: Text(loading ? '搜索中…' : '搜索'),
                      ),
                    ],
                  ),
                  if (status.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: Text(
                          status.entries
                              .map((e) => '${e.key} ${e.value}')
                              .join(' · '),
                          style: const TextStyle(
                            fontSize: 11,
                            color: Colors.grey,
                          ),
                        ),
                      ),
                    ),
                  const SizedBox(height: 8),
                  Expanded(
                    child: loading
                        ? const Center(child: CircularProgressIndicator())
                        : hits.isEmpty
                        ? Center(
                            child: Text(
                              searched ? '没搜到，改关键词试试' : '点搜索聚合三源字幕',
                              style: const TextStyle(color: Colors.grey),
                            ),
                          )
                        : ListView.builder(
                            itemCount: hits.length,
                            itemBuilder: (_, i) {
                              final h = hits[i];
                              return ListTile(
                                dense: true,
                                leading: Chip(
                                  label: Text(
                                    h.source,
                                    style: const TextStyle(fontSize: 11),
                                  ),
                                  visualDensity: VisualDensity.compact,
                                ),
                                title: Text(
                                  h.name,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(fontSize: 13),
                                ),
                                subtitle: Text(
                                  h.detail,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(fontSize: 11),
                                ),
                                trailing: const Icon(Icons.download, size: 18),
                                onTap: () async {
                                  _toast('下载字幕「${h.name}」…');
                                  try {
                                    final (path, cues) = await downloadSubtitle(
                                      h,
                                    );
                                    if (!mounted) return;
                                    _extCues = cues;
                                    _aiPrefetchAt = -1;
                                    _subUserPicked = true;
                                    await _player.setSubtitleTrack(
                                      SubtitleTrack.uri(
                                        path,
                                        title: h.name,
                                        language: 'chi',
                                      ),
                                    );
                                    await _setProp(
                                      'sub-visibility',
                                      _aiOn ? 'no' : 'yes',
                                    );
                                    if (sheetCtx.mounted) {
                                      Navigator.pop(sheetCtx);
                                    }
                                    _toast(_aiOn ? '字幕已加载，AI 实时翻译中' : '字幕已加载');
                                  } catch (e) {
                                    AppLog.warn('字幕', '下载失败: $e');
                                    _toast('字幕下载失败：$e');
                                  }
                                },
                              );
                            },
                          ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    ).whenComplete(() {
      ctrl.dispose();
      _armHide();
    });
  }

  Future<void> _pollBadges() async {
    const names = [
      'width',
      'height',
      'video-codec',
      'audio-codec',
      'estimated-vf-fps',
      'container-fps',
      'video-bitrate',
      'audio-bitrate',
      'cache-speed',
      'video-params/pixelformat',
      'video-params/primaries',
      'video-params/gamma',
      'video-params/sig-peak',
      'hwdec-current',
      'current-vo',
      'vo-configured',
      'estimated-frame-number',
      'vid',
      'video-format',
      'audio-params/channel-count',
      'audio-params/format',
      'video-params/colormatrix',
      'video-params/colorlevels',
      'sub-text',
    ];
    final values = await Future.wait(names.map(_prop));
    if (!mounted) return;
    var changed = false;
    for (var i = 0; i < names.length; i++) {
      if (_props[names[i]] != values[i]) {
        _props[names[i]] = values[i];
        changed = true;
      }
    }
    // 电量
    try {
      final b = await const MethodChannel('catpaw/node')
          .invokeMethod<int>('battery');
      if (b != _battery) {
        _battery = b;
        changed = true;
      }
    } catch (_) {}
    if (changed) setState(() {});
    _maybeSmartSubtitle();
    _videoWatchdog();
    // 卡顿检测：缓冲中且进度 12 秒没推进 -> 自动换线
    final since = _bufferingSince;
    if (_autoSwitch &&
        since != null &&
        _player.state.playing &&
        DateTime.now().difference(since) > const Duration(seconds: 12) &&
        DateTime.now().difference(_lastPosAdvance) >
            const Duration(seconds: 12)) {
      _maybeAutoSwitch('缓冲卡顿');
    }
    // 进度落盘（5 秒节流）
    final now = DateTime.now();
    if (widget.onProgress != null &&
        now.difference(_lastProgressSave) > const Duration(seconds: 5)) {
      _lastProgressSave = now;
      widget.onProgress!(
        _player.state.position,
        _player.state.duration,
        _curEp,
      );
    }
  }

  @override
  void initState() {
    super.initState();
    SystemChrome.setPreferredOrientations([
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    _player = Player(
      configuration: const PlayerConfiguration(
        title: 'CatPaw',
        bufferSize: 64 * 1024 * 1024,
      ),
    );
    // 控制器由 _startPlayback 按输出模式互斥创建，禁止同时创建。
    _errSub = _player.stream.error.listen((e) {
      if (mounted) {
        setState(() {
          _error = e;
          if (e.isNotEmpty) _show = true;
        });
      }
      if (e.isNotEmpty) {
        AppLog.error('播放', 'MPV 错误「${widget.title} ${widget.epName}」: $e');
        _maybeAutoSwitch('播放出错');
      }
    });
    _bufSub = _player.stream.buffering.listen((b) {
      _bufferingSince = b ? (_bufferingSince ?? DateTime.now()) : null;
    });
    _posSub = _player.stream.position.listen((pos) {
      // 片尾跳过：到设定位置自动切下一集
      final dur = _player.state.duration;
      if (_skipOutro > 0 &&
          !_outroTriggered &&
          dur > Duration(seconds: _skipOutro + 10) &&
          pos >= dur - Duration(seconds: _skipOutro)) {
        _outroTriggered = true;
        if (_epIndex + 1 < _eps.length) {
          _toast('跳过片尾，播放下一集');
          _switchEpisode(_flag, _epIndex + 1);
        } else {
          _toast('已到片尾');
        }
      }
      // 定时关闭「播完本集」：剩 2 秒内暂停退出，不自动连播
      if (_sleepMinutes == -1 &&
          dur > const Duration(seconds: 30) &&
          pos >= dur - const Duration(seconds: 2)) {
        _sleepMinutes = 0;
        _player.pause();
        _toast('播完本集，定时关闭');
        if (mounted) Navigator.of(context).maybePop();
      }
      // 下一集预缓冲：到设定进度后台预解析下一集地址，切集免等待
      if (cfgBool('preloadNext', true) &&
          !_preloading &&
          dur > const Duration(seconds: 60) &&
          pos.inSeconds * 100 >=
              dur.inSeconds * cfgInt('preloadAt', 80) &&
          _epIndex + 1 < _eps.length &&
          widget.resolveEpisode != null) {
        final next = _eps[_epIndex + 1];
        if (!_preloaded.containsKey(next.id)) {
          _preloading = true;
          widget.resolveEpisode!(next).then((src) {
            if (src != null && !src.webOnly) _preloaded[next.id] = src;
          }).catchError((_) {}).whenComplete(() => _preloading = false);
        }
      }
      if (pos > _lastPos + const Duration(milliseconds: 500)) {
        _lastPos = pos;
        _lastPosAdvance = DateTime.now();
      } else if (pos < _lastPos - const Duration(seconds: 2)) {
        _lastPos = pos;
      }
    });
    _currentUrl = widget.url;
    _headers = widget.headers;
    _qualities = widget.qualities;
    _flag = widget.flag.isNotEmpty
        ? widget.flag
        : (widget.lines.keys.isEmpty ? '' : widget.lines.keys.first);
    _epIndex = widget.epIndex;
    _epName = widget.epName;
    _currentLabel = _qualities.isNotEmpty ? _qualities.first.$1 : '原画';
    _loadPrefs().then((_) => _startPlayback());
    _badgeTimer = Timer.periodic(
      const Duration(seconds: 1),
      (_) => _pollBadges(),
    );
    _subTimer = Timer.periodic(
      const Duration(milliseconds: 400),
      (_) => _aiTick(),
    );
    _clockTimer = Timer.periodic(const Duration(seconds: 20), (_) {
      if (mounted) setState(() => _now = DateTime.now());
    });
    _armHide();
  }

  @override
  void dispose() {
    _thumbTimer?.cancel();
    _thumbPlayer?.dispose();
    _sleepTimer?.cancel();
    widget.onProgress?.call(
      _player.state.position,
      _player.state.duration,
      _curEp,
    );
    _hideTimer?.cancel();
    _badgeTimer?.cancel();
    _subTimer?.cancel();
    _clockTimer?.cancel();
    _errSub?.cancel();
    _bufSub?.cancel();
    _posSub?.cancel();
    _hudTimer?.cancel();
    if (_origBrightness != null) {
      const MethodChannel('catpaw/node')
          .invokeMethod('setBrightness', _origBrightness);
    }
    SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    _openSession++;
    final hdr = _hdrController;
    _hdrController = null;
    if (hdr != null) {
      hdr.detach().whenComplete(() => _player.dispose());
    } else {
      _player.dispose();
    }
    super.dispose();
  }

  // ---------- 片源徽章 ----------
  List<String> get _badges {
    final out = <String>[];
    final st = _player.state;
    final w = int.tryParse(_props['width'] ?? '') ?? st.videoParams.w ?? 0;
    final h = int.tryParse(_props['height'] ?? '') ?? st.videoParams.h ?? 0;
    final px = w > h ? h : w;
    if (px >= 2000) {
      out.add('4K');
    } else if (px >= 1300) {
      out.add('2K');
    } else if (px >= 1000) {
      out.add('1080P');
    } else if (px >= 700) {
      out.add('720P');
    } else if (px >= 400) {
      out.add('480P');
    } else if (px > 0) {
      out.add('${px}P');
    }
    final prim = (_props['video-params/primaries'] ?? '').toLowerCase();
    final gamma = (_props['video-params/gamma'] ?? '').toLowerCase();
    final sig = double.tryParse(_props['video-params/sig-peak'] ?? '') ?? 0;
    if (prim.contains('2020') ||
        gamma == 'pq' ||
        gamma == 'hlg' ||
        sig > 1.01) {
      out.add('HDR');
    } else if (prim.isNotEmpty) {
      out.add('SDR');
    }
    final vc = (_props['video-codec'] ?? '').toLowerCase();
    if (vc.contains('hevc') || vc.contains('h265')) {
      out.add('HEVC');
    } else if (vc.contains('h264') || vc.contains('avc')) {
      out.add('H264');
    } else if (vc.contains('av1')) {
      out.add('AV1');
    } else if (vc.contains('vp9')) {
      out.add('VP9');
    }
    final pf = (_props['video-params/pixelformat'] ?? '').toLowerCase();
    if (pf.contains('12')) {
      out.add('12BIT');
    } else if (pf.contains('10')) {
      out.add('10BIT');
    } else if (pf.isNotEmpty) {
      out.add('8BIT');
    }
    final ac = (_props['audio-codec'] ?? '').toLowerCase();
    if (ac.contains('eac3') || ac.contains('ac3') || ac.contains('truehd')) {
      out.add('DOLBY');
    } else if (ac.contains('dts')) {
      out.add('DTS');
    }
    final fps =
        double.tryParse(_props['estimated-vf-fps'] ?? '') ??
        double.tryParse(_props['container-fps'] ?? '') ??
        0;
    if (fps > 0) out.add('${fps.round()} FPS');
    final vb = double.tryParse(_props['video-bitrate'] ?? '') ?? 0;
    final ab = double.tryParse(_props['audio-bitrate'] ?? '') ?? 0;
    if (vb + ab > 0) {
      out.add('${((vb + ab) / 1000000).toStringAsFixed(1)} Mbps');
    }
    final speed = double.tryParse(_props['cache-speed'] ?? '') ?? 0;
    if (speed > 0) {
      out.add(
        speed >= 1048576
            ? '${(speed / 1048576).toStringAsFixed(1)} MB/s'
            : '${(speed / 1024).toStringAsFixed(1)} KB/s',
      );
    }
    return out;
  }

  String _fmt(Duration d) {
    final h = d.inHours;
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return h > 0 ? '$h:$m:$s' : '$m:$s';
  }

  // ---------- 切集 / 线路 ----------
  Future<void> _switchEpisode(
    String flag,
    int index, {
    Duration? start,
    bool auto = false,
  }) async {
    final eps = widget.lines[flag] ?? const <Episode>[];
    if (index < 0 || index >= eps.length) return;
    final ep = eps[index];
    if (widget.resolveEpisode == null) {
      _toast('当前源不支持切集');
      return;
    }
    if (!_preloaded.containsKey(ep.id)) _toast('解析 ${ep.name}…');
    try {
      final src = _preloaded.remove(ep.id) ??
          await widget.resolveEpisode!(ep);
      if (!mounted) return;
      if (src == null || src.webOnly) {
        _toast('该集需网页解析，返回详情页播放');
        return;
      }
      _outroTriggered = false;
      setState(() {
        _flag = flag;
        _epIndex = index;
        _epName = ep.name;
        _headers = src.headers;
        _qualities = src.qualities;
      });
      _bufferingSince = null;
      _lastPosAdvance = DateTime.now();
      _open(
        src.qualities.isNotEmpty ? src.qualities.first.$1 : '原画',
        src.url,
        start: start ?? (_skipIntro > 0 ? Duration(seconds: _skipIntro) : null),
      );
      if (!auto) {
        _triedFlags.clear();
        widget.onProgress?.call(Duration.zero, Duration.zero, ep);
      }
    } catch (e) {
      AppLog.error('播放', '切集失败: $e');
      _toast('切集失败：$e');
    }
  }

  /// 卡顿/出错自动切下一条未试过的线路，续播同集同进度。
  Future<void> _maybeAutoSwitch(String reason) async {
    if (!_autoSwitch || _autoSwitching || !mounted) return;
    if (widget.lines.length <= 1 || widget.resolveEpisode == null) return;
    _triedFlags.add(_flag);
    final candidates = widget.lines.keys
        .where((f) => !_triedFlags.contains(f))
        .toList();
    if (candidates.isEmpty) {
      _toast('所有线路都试过了，仍卡顿可手动选集/换画质');
      return;
    }
    final next = candidates.first;
    final eps = widget.lines[next] ?? const <Episode>[];
    if (eps.isEmpty) return;
    // 同集匹配：先按集名，再按序号
    var idx = eps.indexWhere((e) => e.name == _epName);
    if (idx < 0) idx = _epIndex.clamp(0, eps.length - 1);
    final pos = _player.state.position;
    _autoSwitching = true;
    AppLog.warn('播放', '$reason，自动切换线路「$_flag」->「$next」');
    _toast('$reason，自动切换到「$next」线路…');
    try {
      await _switchEpisode(next, idx, start: pos, auto: true);
    } finally {
      _autoSwitching = false;
      _bufferingSince = null;
      _lastPosAdvance = DateTime.now();
    }
  }

  // ---------- 弹层 ----------
  Widget _sheetShell(String title, Widget child) {
    return Container(
      decoration: const BoxDecoration(
        color: Color(0xE61A1A20),
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                title,
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.bold,
                ),
              ),
              const Spacer(),
              IconButton(
                icon: const Icon(Icons.close, size: 20),
                onPressed: () => Navigator.pop(context),
              ),
            ],
          ),
          Flexible(child: child),
        ],
      ),
    );
  }

  void _showEpisodes() {
    _hideTimer?.cancel();
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (sheetCtx) => StatefulBuilder(
        builder: (sheetCtx, setSheet) => _sheetShell(
          '选集',
          Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (widget.lines.length > 1)
                Wrap(
                  spacing: 8,
                  children: [
                    for (final f in widget.lines.keys)
                      ChoiceChip(
                        label: Text('$f (${widget.lines[f]!.length})'),
                        selected: f == _flag,
                        onSelected: (_) => setSheet(() => _flag = f),
                      ),
                  ],
                ),
              const SizedBox(height: 12),
              SizedBox(
                height: 150,
                child: ListView.builder(
                  scrollDirection: Axis.horizontal,
                  itemCount: _eps.length,
                  itemBuilder: (_, i) {
                    final ep = _eps[i];
                    final current = i == _epIndex && ep.flag == _curEp?.flag;
                    return InkWell(
                      onTap: () {
                        Navigator.pop(sheetCtx);
                        _switchEpisode(_flag, i);
                      },
                      child: Container(
                        width: 176,
                        margin: const EdgeInsets.only(right: 10),
                        decoration: BoxDecoration(
                          color: const Color(0xFF23232B),
                          borderRadius: BorderRadius.circular(10),
                          border: current
                              ? Border.all(
                                  color: const Color(0xFF2F7CF6),
                                  width: 1.5,
                                )
                              : null,
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            ClipRRect(
                              borderRadius: const BorderRadius.vertical(
                                top: Radius.circular(10),
                              ),
                              child: Stack(
                                children: [
                                  widget.backdrop.isEmpty
                                      ? Container(
                                          height: 92,
                                          width: 176,
                                          color: Colors.grey.shade800,
                                        )
                                      : Image.network(
                                          widget.backdrop,
                                          height: 92,
                                          width: 176,
                                          fit: BoxFit.cover,
                                          cacheWidth: 720,
                                          errorBuilder: (_, _, _) => Container(
                                            height: 92,
                                            width: 176,
                                            color: Colors.grey.shade800,
                                          ),
                                        ),
                                  if (ep.size.isNotEmpty)
                                    Positioned(
                                      right: 6,
                                      top: 6,
                                      child: Container(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 5,
                                          vertical: 2,
                                        ),
                                        decoration: BoxDecoration(
                                          color: Colors.black54,
                                          borderRadius: BorderRadius.circular(
                                            4,
                                          ),
                                        ),
                                        child: Text(
                                          ep.size.replaceAll(' ', ''),
                                          style: const TextStyle(fontSize: 10),
                                        ),
                                      ),
                                    ),
                                  if (current)
                                    const Positioned(
                                      right: 6,
                                      bottom: 6,
                                      child: CircleAvatar(
                                        radius: 11,
                                        backgroundColor: Color(0xFF2F7CF6),
                                        child: Icon(
                                          Icons.equalizer,
                                          size: 14,
                                          color: Colors.white,
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                            Padding(
                              padding: const EdgeInsets.all(7),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    '第 ${i + 1} 集${current ? ' · 播放中' : ''}',
                                    style: const TextStyle(
                                      fontWeight: FontWeight.bold,
                                      fontSize: 13,
                                    ),
                                  ),
                                  Text(
                                    ep.name,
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
          ),
        ),
      ),
    ).whenComplete(_armHide);
  }

  /// 定时关闭（借鉴 UZN）：到时暂停并退出播放页；-1 为播完本集。
  void _setSleepTimer(int minutes) {
    _sleepTimer?.cancel();
    _sleepMinutes = minutes;
    if (minutes > 0) {
      _sleepTimer = Timer(Duration(minutes: minutes), () {
        if (!mounted) return;
        _player.pause();
        _toast('定时关闭：已暂停退出');
        Navigator.of(context).maybePop();
      });
      _toast('$minutes 分钟后自动关闭');
    } else if (minutes == -1) {
      _toast('播完本集自动关闭');
    } else {
      _toast('定时关闭已取消');
    }
  }

  void _showSettings() {
    _hideTimer?.cancel();
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (sheetCtx) => StatefulBuilder(
        builder: (sheetCtx, setSheet) {
          final subs = _player.state.tracks.subtitle;
          return _sheetShell(
            '播放设置',
            SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  ListTile(
                    dense: true,
                    leading: const Icon(Icons.memory),
                    title: const Text('播放内核'),
                    trailing: Text(
                      _useHdr ? 'MPV 0.42 · HDR' : 'MPV 0.42 · 标准',
                    ),
                  ),
                  SwitchListTile(
                    dense: true,
                    secondary: const Icon(Icons.speed),
                    title: const Text('硬件加速'),
                    subtitle: Text(
                      (_props['hwdec-current'] ?? '').isEmpty
                          ? 'VideoToolbox'
                          : '当前：${_props['hwdec-current']}',
                    ),
                    value: _hwdec,
                    onChanged: (v) async {
                      setSheet(() => _hwdec = v);
                      setState(() => _hwdec = v);
                      final p = await SharedPreferences.getInstance();
                      await p.setBool('playerHwdec', v);
                      await _setProp('hwdec', v ? 'videotoolbox' : 'no');
                      _open(
                        _currentLabel,
                        _currentUrl,
                        start: _player.state.position,
                      );
                    },
                  ),
                  SwitchListTile(
                    dense: true,
                    secondary: const Icon(Icons.swap_horiz),
                    title: const Text('卡顿自动换线'),
                    subtitle: const Text('缓冲超时自动切下一条线路续播'),
                    value: _autoSwitch,
                    onChanged: (v) async {
                      setSheet(() => _autoSwitch = v);
                      setState(() => _autoSwitch = v);
                      final p = await SharedPreferences.getInstance();
                      await p.setBool('playerAutoSwitch', v);
                    },
                  ),
                  const Padding(
                    padding: EdgeInsets.fromLTRB(16, 8, 16, 4),
                    child: Text('定时关闭', style: TextStyle(color: Colors.grey)),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: Wrap(
                      spacing: 8,
                      children: [
                        for (final (v, label) in [
                          (0, '关'),
                          (15, '15分钟'),
                          (30, '30分钟'),
                          (60, '60分钟'),
                          (-1, '播完本集'),
                        ])
                          ChoiceChip(
                            label: Text(label),
                            selected: _sleepMinutes == v,
                            onSelected: (_) {
                              setSheet(() => _setSleepTimer(v));
                              setState(() {});
                            },
                          ),
                      ],
                    ),
                  ),
                  const Padding(
                    padding: EdgeInsets.fromLTRB(16, 8, 16, 4),
                    child: Text('画面', style: TextStyle(color: Colors.grey)),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: Wrap(
                      spacing: 8,
                      children: [
                        for (final (i, label) in [
                          (0, '适配'),
                          (1, '裁剪'),
                          (2, '拉伸'),
                        ])
                          ChoiceChip(
                            label: Text(label),
                            selected: _fitMode == i,
                            onSelected: (_) async {
                              setSheet(() => _fitMode = i);
                              setState(() => _fitMode = i);
                              await _setProp(
                                'keepaspect',
                                i == 2 ? 'no' : 'yes',
                              );
                              final p = await SharedPreferences.getInstance();
                              await p.setInt('playerFit', i);
                            },
                          ),
                      ],
                    ),
                  ),
                  const Padding(
                    padding: EdgeInsets.fromLTRB(16, 12, 16, 4),
                    child: Text('倍速', style: TextStyle(color: Colors.grey)),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: Wrap(
                      spacing: 8,
                      children: [
                        for (final r in [0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 3.0])
                          ChoiceChip(
                            label: Text('${r}x'),
                            selected: _rate == r,
                            onSelected: (_) {
                              setSheet(() => _rate = r);
                              setState(() => _rate = r);
                              _player.setRate(r);
                            },
                          ),
                      ],
                    ),
                  ),
                  const Padding(
                    padding: EdgeInsets.fromLTRB(16, 12, 16, 4),
                    child: Text('字幕', style: TextStyle(color: Colors.grey)),
                  ),
                  if (subs.isEmpty)
                    const Padding(
                      padding: EdgeInsets.symmetric(horizontal: 16),
                      child: Text('无字幕轨', style: TextStyle(color: Colors.grey)),
                    )
                  else
                    Wrap(
                      spacing: 8,
                      children: [
                        ChoiceChip(
                          label: const Text('关闭字幕'),
                          selected: _player.state.track.subtitle.id == 'no',
                          onSelected: (_) {
                            _subUserPicked = true;
                            _extCues = const [];
                            _player.setSubtitleTrack(SubtitleTrack.no());
                            setSheet(() {});
                          },
                        ),
                        for (final t in subs)
                          ChoiceChip(
                            label: Text(t.title ?? t.language ?? '字幕 ${t.id}'),
                            selected: _player.state.track.subtitle.id == t.id,
                            onSelected: (_) {
                              _subUserPicked = true;
                              _extCues = const [];
                              _player.setSubtitleTrack(t);
                              setSheet(() {});
                            },
                          ),
                      ],
                    ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    children: [
                      ActionChip(
                        avatar: const Icon(Icons.search, size: 16),
                        label: const Text('搜索字幕 Assrt/迅雷/字幕猫'),
                        onPressed: () {
                          Navigator.pop(sheetCtx);
                          _showSubtitleSearch();
                        },
                      ),
                      ActionChip(
                        avatar: const Icon(Icons.translate, size: 16),
                        label: Text(_aiOn ? 'AI翻译 开' : 'AI翻译 关'),
                        onPressed: () async {
                          if (!_aiOn && !AiTranslator.configured) {
                            _toast('先去 设置→AI 实时翻译 填 DeepSeek/OpenAI Key');
                            return;
                          }
                          final v = !_aiOn;
                          await setCfg('aiTranslateEnabled', v);
                          await _setProp('sub-visibility', v ? 'no' : 'yes');
                          setSheet(() {});
                          setState(() {});
                          _toast(v ? 'AI 实时翻译已开' : 'AI 翻译已关');
                        },
                      ),
                    ],
                  ),
                  const Padding(
                    padding: EdgeInsets.fromLTRB(16, 12, 16, 4),
                    child: Text('字幕时间偏移', style: TextStyle(color: Colors.grey)),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: Row(
                      children: [
                        IconButton(
                          icon: const Icon(Icons.remove_circle_outline),
                          onPressed: () async {
                            _subDelay = (_subDelay - 0.5).clamp(-30, 30);
                            await setCfg('subtitleDelay', _subDelay);
                            await _setProp('sub-delay', _subDelay.toString());
                            setSheet(() {});
                          },
                        ),
                        Text('${_subDelay.toStringAsFixed(1)} 秒'),
                        IconButton(
                          icon: const Icon(Icons.add_circle_outline),
                          onPressed: () async {
                            _subDelay = (_subDelay + 0.5).clamp(-30, 30);
                            await setCfg('subtitleDelay', _subDelay);
                            await _setProp('sub-delay', _subDelay.toString());
                            setSheet(() {});
                          },
                        ),
                        TextButton(
                          onPressed: () async {
                            _subDelay = 0;
                            await setCfg('subtitleDelay', 0.0);
                            await _setProp('sub-delay', '0');
                            setSheet(() {});
                          },
                          child: const Text('归零'),
                        ),
                      ],
                    ),
                  ),
                  const Padding(
                    padding: EdgeInsets.fromLTRB(16, 12, 16, 4),
                    child: Text('画质档位', style: TextStyle(color: Colors.grey)),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: Wrap(
                      spacing: 8,
                      children: [
                        for (final (i, label) in [
                          (0, '流畅'),
                          (1, '均衡'),
                          (2, '画质'),
                        ])
                          ChoiceChip(
                            label: Text(label),
                            selected: _qualityProfile == i,
                            onSelected: (_) async {
                              _qualityProfile = i;
                              await setCfg('qualityProfile', i);
                              await _applyQualityProfile();
                              setSheet(() {});
                            },
                          ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 8),
                ],
              ),
            ),
          );
        },
      ),
    ).whenComplete(_armHide);
  }

  void _showQualities() {
    if (_qualities.length <= 1) {
      _toast('只有一种画质：$_currentLabel');
      return;
    }
    _hideTimer?.cancel();
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (sheetCtx) => _sheetShell(
        '画质',
        Wrap(
          spacing: 8,
          children: [
            for (final q in _qualities)
              ChoiceChip(
                label: Text(q.$1),
                selected: q.$2 == _currentUrl,
                onSelected: (_) {
                  Navigator.pop(sheetCtx);
                  _open(q.$1, q.$2, start: _player.state.position);
                },
              ),
          ],
        ),
      ),
    ).whenComplete(_armHide);
  }

  void _requestThumb(Duration target) {
    if (!cfgBool('seekThumbnail', true)) return;
    final bucket = target.inSeconds ~/ 10;
    final cached = _thumbCache[bucket];
    if (cached != null) {
      if (_thumbBytes != cached && mounted) {
        setState(() => _thumbBytes = cached);
      }
      return;
    }
    _thumbTimer?.cancel();
    _thumbTimer = Timer(const Duration(milliseconds: 250), () {
      unawaited(_captureThumb(target));
    });
  }

  Future<void> _captureThumb(Duration target) async {
    if (_thumbBusy) {
      _thumbPending = target;
      return;
    }
    _thumbBusy = true;
    try {
      var player = _thumbPlayer;
      if (player == null) {
        player = Player(
          configuration: const PlayerConfiguration(
            title: 'CatPaw Thumb',
            bufferSize: 16 * 1024 * 1024,
          ),
        );
        _thumbPlayer = player;
        _thumbController = VideoController(player);
        await player.setVolume(0);
        if (mounted) setState(() {}); // 挂上隐藏纹理，截帧才有画面
      }
      final headers = <String, String>{
        'User-Agent':
            'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15',
        ..._headers,
      };
      if (_thumbUrl != _currentUrl) {
        _thumbUrl = _currentUrl;
        await player.open(
          Media(_currentUrl, httpHeaders: headers, start: target),
          play: false,
        );
      } else {
        await player.seek(target);
      }
      // 等目标帧就绪：位置接近且不在缓冲，最多约 4 秒
      for (var i = 0; i < 16; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 250));
        if (!mounted) return;
        final st = player.state;
        if (!st.buffering &&
            (st.position - target).abs() < const Duration(seconds: 3)) {
          break;
        }
      }
      final bytes = await player.screenshot();
      if (bytes != null && mounted) {
        _thumbCache[target.inSeconds ~/ 10] = bytes;
        if (_seeking) setState(() => _thumbBytes = bytes);
      }
    } catch (e) {
      AppLog.warn('播放', '进度缩略图截帧失败: $e');
    } finally {
      _thumbBusy = false;
      final pending = _thumbPending;
      _thumbPending = null;
      if (pending != null &&
          mounted &&
          (pending - target).abs() > const Duration(seconds: 10)) {
        unawaited(_captureThumb(pending));
      }
    }
  }

  Future<void> _screenshot() async {
    try {
      final bytes = await _player.screenshot();
      if (bytes == null) {
        _toast('截图失败');
        return;
      }
      final dir = await getApplicationDocumentsDirectory();
      final file = File(
        '${dir.path}/shot-${DateTime.now().millisecondsSinceEpoch}.jpg',
      );
      await file.writeAsBytes(bytes);
      if (!mounted) return;
      showDialog(
        context: context,
        builder: (_) => AlertDialog(
          title: const Text('截图'),
          content: Image.memory(bytes),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('关闭'),
            ),
          ],
        ),
      );
      _toast('已保存到 App 文档目录');
    } catch (e) {
      _toast('截图失败：$e');
    }
  }

  // ---------- 控件 ----------
  Widget _iconBtn(IconData icon, String tip, VoidCallback onTap) {
    return Glass(
      radius: 20,
      dark: true,
      child: IconButton(
        tooltip: tip,
        iconSize: 21,
        visualDensity: VisualDensity.compact,
        style: IconButton.styleFrom(
          foregroundColor: Colors.white,
          backgroundColor: Colors.transparent,
          side: BorderSide.none,
        ),
        icon: Icon(icon),
        onPressed: () {
          onTap();
          _armHide();
        },
      ),
    );
  }

  Widget _pill(String label, VoidCallback onTap, {bool active = false}) {
    return InkWell(
      onTap: () {
        onTap();
        _armHide();
      },
      borderRadius: BorderRadius.circular(16),
      child: Glass(
        radius: 18,
        dark: true,
        tint: active ? const Color(0xFF2F7CF6) : null,
        child: Container(
          constraints: const BoxConstraints(minHeight: 36),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
          alignment: Alignment.center,
          child: Text(
            label,
            style: const TextStyle(fontSize: 12, color: Colors.white),
          ),
        ),
      ),
    );
  }

  Widget _badgeChip(String b) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
    decoration: glassDeco(radius: 6, dark: true),
    child: Text(
      b,
      style: const TextStyle(
        fontSize: 10,
        fontWeight: FontWeight.w600,
        letterSpacing: 0.4,
        color: Colors.white,
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final fit = switch (_fitMode) {
      1 => BoxFit.cover,
      2 => BoxFit.fill,
      _ => BoxFit.contain,
    };
    // 播放器恒深色：浅色/跟随系统主题下文字图标会变黑，
    // 在黑底视频上等于界面全没了（包括返回键）。
    return Theme(
      data: ThemeData.dark(useMaterial3: true).copyWith(
        scaffoldBackgroundColor: Colors.black,
        iconTheme: const IconThemeData(color: Colors.white),
        textTheme: ThemeData.dark(useMaterial3: true).textTheme
            .apply(bodyColor: Colors.white, displayColor: Colors.white),
      ),
      child: Scaffold(
        backgroundColor: Colors.black,
        body: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () {
            if (_locked) return;
            setState(() => _show = !_show);
            if (_show) _armHide();
          },
          onVerticalDragStart: (d) {
            if (_locked) return;
            _dragStartX = d.globalPosition.dx;
            _dragTotalDy = 0;
            _dragStartBrightness = _brightness;
            _dragStartRate = _rate;
            _dragStartVolume = _volume;
          },
          onVerticalDragUpdate: (d) {
            if (_locked) return;
            _dragTotalDy += d.delta.dy;
            final w = MediaQuery.of(context).size.width;
            if (_dragStartX < w / 2) {
              // 左侧上下滑：亮度（上滑变亮）
              _brightness = (_dragStartBrightness - _dragTotalDy / 280).clamp(
                0.05,
                1.0,
              );
              const MethodChannel('catpaw/node')
                  .invokeMethod('setBrightness', _brightness);
              _showHud(
                '亮度 ${(_brightness * 100).round()}%',
                Icons.brightness_6_outlined,
                _brightness,
              );
            } else {
              // 右侧上下滑：音量（上滑变大）
              _volume = (_dragStartVolume - _dragTotalDy / 2.8).clamp(0, 100);
              _player.setVolume(_volume);
              _showHud(
                '音量 ${_volume.round()}%',
                _volume == 0 ? Icons.volume_off : Icons.volume_up,
                _volume / 100,
              );
            }
          },
          onHorizontalDragStart: (d) {
            if (_locked) return;
            _dragTotalDx = 0;
            _dragStartPos = _player.state.position;
          },
          onHorizontalDragUpdate: (d) {
            if (_locked) return;
            _dragTotalDx += d.delta.dx;
            final dur = _player.state.duration;
            if (dur <= Duration.zero) return;
            final w = MediaQuery.of(context).size.width;
            final deltaSec = _dragTotalDx / w * dur.inSeconds * 0.5;
            var target = _dragStartPos + Duration(seconds: deltaSec.round());
            if (target < Duration.zero) target = Duration.zero;
            if (target > dur) target = dur;
            _seekTarget = target;
            _seeking = true;
            _requestThumb(target);
            _showHud(
              '${deltaSec >= 0 ? '+' : ''}${deltaSec.round()}s  ${_fmt(target)} / ${_fmt(dur)}',
              deltaSec >= 0 ? Icons.fast_forward : Icons.fast_rewind,
              dur.inMilliseconds > 0
                  ? target.inMilliseconds / dur.inMilliseconds
                  : null,
            );
          },
          onHorizontalDragEnd: (d) {
            if (_locked) return;
            if (_dragTotalDx.abs() > 12) _player.seek(_seekTarget);
            setState(() => _seeking = false);
          },
          onDoubleTapDown: (d) {
            if (_locked) return;
            final w = MediaQuery.of(context).size.width;
            final sec = cfgInt('seekSec', 10);
            final delta = Duration(
              seconds: d.globalPosition.dx < w / 2 ? -sec : sec,
            );
            _player.seek(_player.state.position + delta);
            _toast(delta.isNegative ? '后退 $sec 秒' : '前进 $sec 秒');
          },
          onLongPressStart: (d) {
            if (_locked) return;
            // 右边长按才进入倍速调节
            if (d.globalPosition.dx < MediaQuery.of(context).size.width / 2) {
              return;
            }
            _rateBeforeLongPress = _rate;
            _longPressStartY = d.globalPosition.dy;
            setState(() => _rate = 3.0);
            _player.setRate(3.0);
            _showHud('倍速 3.0x · 上下滑调节', Icons.speed, 0.75);
          },
          onLongPressMoveUpdate: (d) {
            if (_locked) return;
            final dy = d.globalPosition.dy - _longPressStartY;
            final raw = (3.0 - dy / 120).clamp(0.5, 4.0);
            final snapped = (raw * 4).round() / 4;
            if (snapped != _rate) {
              setState(() => _rate = snapped);
              _player.setRate(snapped);
            }
            _showHud('倍速 ${_rate}x', Icons.speed, (_rate - 0.5) / 3.5);
          },
          onLongPressEnd: (d) {
            if (_locked) return;
            if (!cfgBool('longPressKeepRate', false)) {
              setState(() => _rate = _rateBeforeLongPress);
              _player.setRate(_rateBeforeLongPress);
            }
            _showHud('倍速 ${_rate}x', Icons.speed, (_rate - 0.5) / 3.5);
          },
          child: Stack(
            fit: StackFit.expand,
            children: [
              _useHdr && _hdrController != null
                  ? HdrVideo(
                      controller: _hdrController!,
                      fit: _fitMode == 0
                          ? HdrVideoFit.contain
                          : HdrVideoFit.cover,
                    )
                  : _controller == null
                  ? const SizedBox.expand()
                  : Video(
                      controller: _controller!,
                      fit: fit,
                      controls: (_) => const SizedBox.shrink(),
                    ),
              // 缩略图播放器的隐藏纹理（2x2 透明，只为截帧）
              if (_thumbController != null)
                Positioned(
                  left: 0,
                  bottom: 0,
                  width: 2,
                  height: 2,
                  child: Opacity(
                    opacity: 0,
                    child: Video(
                      controller: _thumbController!,
                      controls: (_) => const SizedBox.shrink(),
                    ),
                  ),
                ),
              // 拖动进度时的缩略图预览
              if (_seeking && _thumbBytes != null)
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 132,
                  child: Center(
                    child: Container(
                      width: 168,
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: Colors.white38),
                        boxShadow: const [
                          BoxShadow(color: Colors.black54, blurRadius: 10),
                        ],
                      ),
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(10),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Image.memory(
                              _thumbBytes!,
                              width: 168,
                              height: 94,
                              fit: BoxFit.cover,
                              gaplessPlayback: true,
                            ),
                            Container(
                              width: 168,
                              color: Colors.black87,
                              padding: const EdgeInsets.symmetric(
                                vertical: 3,
                              ),
                              child: Text(
                                _fmt(_seekTarget),
                                textAlign: TextAlign.center,
                                style: const TextStyle(
                                  fontSize: 11,
                                  color: Colors.white,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              // 手势层盖在原生视频层之上：平台视图可能吞掉点按，
              // 控件自动隐藏后点不回来。translucent 不挡外层
              // 拖动/双击/长按手势竞争。
              Positioned.fill(
                child: GestureDetector(
                  behavior: HitTestBehavior.translucent,
                  onTap: () {
                    if (_locked) return;
                    setState(() => _show = !_show);
                    if (_show) _armHide();
                  },
                ),
              ),
              if (_hud.isNotEmpty)
                Center(
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 20,
                      vertical: 14,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.black54,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(_hudIcon, size: 26, color: Colors.white),
                        const SizedBox(height: 6),
                        Text(
                          _hud,
                          style: const TextStyle(
                            fontSize: 13,
                            color: Colors.white,
                          ),
                        ),
                        if (_hudValue != null) ...[
                          const SizedBox(height: 8),
                          SizedBox(
                            width: 130,
                            child: LinearProgressIndicator(
                              value: _hudValue!.clamp(0.0, 1.0),
                              minHeight: 3,
                              color: const Color(0xFF2F7CF6),
                              backgroundColor: Colors.white24,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              // AI 实时翻译字幕（译文大字，原文可选小字）
              if (_aiOn && _aiTranslated.isNotEmpty)
                Positioned(
                  left: 40,
                  right: 40,
                  bottom: _show ? 118 : 36,
                  child: IgnorePointer(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (cfgBool('aiShowOriginal', false) &&
                            _aiOriginal.isNotEmpty)
                          Text(
                            _aiOriginal,
                            textAlign: TextAlign.center,
                            style: const TextStyle(
                              fontSize: 13,
                              color: Colors.white70,
                              shadows: [
                                Shadow(color: Colors.black, blurRadius: 6),
                              ],
                            ),
                          ),
                        Text(
                          _aiTranslated,
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 19 * cfgNum('subtitleScale', 1.0),
                            fontWeight: FontWeight.w600,
                            color: Colors.white,
                            shadows: const [
                              Shadow(color: Colors.black, blurRadius: 8),
                              Shadow(color: Colors.black, blurRadius: 3),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              // 缓冲指示 + 网速
              StreamBuilder<bool>(
                stream: _player.stream.buffering,
                initialData: _player.state.buffering,
                builder: (_, snap) {
                  if (snap.data != true || _error.isNotEmpty) {
                    return const SizedBox.shrink();
                  }
                  final speed =
                      double.tryParse(_props['cache-speed'] ?? '') ?? 0;
                  return Center(
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 18,
                        vertical: 14,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.black54,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const CircularProgressIndicator(strokeWidth: 2.5),
                          const SizedBox(height: 8),
                          Text(
                            speed > 0
                                ? '${(speed / 1024).toStringAsFixed(1)} KB/s'
                                : '加载中…',
                            style: const TextStyle(
                              fontSize: 12,
                              color: Colors.white,
                            ),
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),
              if (_locked)
                Positioned(
                  left: 18,
                  bottom: 26,
                  child: _iconBtn(Icons.lock, '解锁', () {
                    setState(() {
                      _locked = false;
                      _show = true;
                    });
                  }),
                ),
              if (!_show && !_locked)
                Positioned(
                  top: 8,
                  left: 8,
                  child: IconButton(
                    icon: const Icon(Icons.arrow_back_ios_new, size: 20),
                    color: Colors.white,
                    style: IconButton.styleFrom(
                      backgroundColor: Colors.black38,
                    ),
                    onPressed: () => Navigator.pop(context),
                  ),
                ),
              if (_show && !_locked) ...[
                // 顶栏
                Positioned(
                  top: 0,
                  left: 0,
                  right: 0,
                  child: Container(
                    padding: const EdgeInsets.fromLTRB(8, 8, 16, 18),
                    decoration: const BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [Colors.black54, Colors.transparent],
                      ),
                    ),
                    child: Row(
                      children: [
                        IconButton(
                          icon: const Icon(Icons.arrow_back_ios_new, size: 20),
                          color: Colors.white,
                          onPressed: () => Navigator.pop(context),
                        ),
                        Flexible(
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 7,
                            ),
                            decoration: BoxDecoration(
                              color: Colors.black45,
                              borderRadius: BorderRadius.circular(16),
                            ),
                            child: Text(
                              _epName.isEmpty
                                  ? widget.title
                                  : '${widget.title} · $_epName',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 13,
                                color: Colors.white,
                              ),
                            ),
                          ),
                        ),
                        const Spacer(),
                        _iconBtn(
                          Icons.photo_camera_outlined,
                          '截图',
                          _screenshot,
                        ),
                        const SizedBox(width: 6),
                        _iconBtn(Icons.refresh, '刷新', () {
                          _open(
                            _currentLabel,
                            _currentUrl,
                            start: _player.state.position,
                          );
                        }),
                        const SizedBox(width: 6),
                        _iconBtn(Icons.picture_in_picture_alt, '画中画', () async {
                          final ok = await const MethodChannel('catpaw/node')
                              .invokeMethod<bool>('startPiP', {
                                'url': _currentUrl,
                                'headers': _headers,
                                'position':
                                    _player.state.position.inMilliseconds,
                              })
                              .catchError((_) => false);
                          if (ok == true) {
                            _player.pause();
                          } else {
                            _toast('画中画启动失败（该片源可能不支持系统播放器）');
                          }
                        }),
                        const SizedBox(width: 6),
                        _iconBtn(Icons.cast_outlined, '投屏', () {
                          _toast('投屏：请用系统 AirPlay 镜像，或画中画播放');
                        }),
                        const SizedBox(width: 6),
                        _iconBtn(
                          Icons.audiotrack_outlined,
                          '音频',
                          _showSettings,
                        ),
                        const SizedBox(width: 6),
                        _iconBtn(Icons.subtitles_outlined, '弹幕', () {
                          setState(() => _danmaku = !_danmaku);
                          _toast(_danmaku ? '暂无弹幕源' : '弹幕已关');
                        }),
                        const SizedBox(width: 6),
                        _iconBtn(Icons.settings_outlined, '设置', _showSettings),
                        const SizedBox(width: 12),
                        Text(
                          '${_now.hour.toString().padLeft(2, '0')}:${_now.minute.toString().padLeft(2, '0')}'
                          '${_battery != null && _battery! >= 0 ? '  电量 $_battery%' : ''}',
                          style: const TextStyle(
                            fontSize: 12,
                            color: Colors.white70,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                Positioned(
                  left: 14,
                  top: MediaQuery.of(context).size.height / 2 - 22,
                  child: _iconBtn(Icons.lock_open, '锁屏', () {
                    setState(() => _locked = true);
                    _hideTimer?.cancel();
                  }),
                ),
                Positioned(
                  right: 14,
                  top: MediaQuery.of(context).size.height / 2 - 22,
                  child: _iconBtn(Icons.lock_open, '锁屏', () {
                    setState(() => _locked = true);
                    _hideTimer?.cancel();
                  }),
                ),
                // 底部区：徽章 + 进度 + 控件
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 0,
                  child: Container(
                    padding: const EdgeInsets.fromLTRB(14, 16, 14, 8),
                    decoration: const BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.bottomCenter,
                        end: Alignment.topCenter,
                        colors: [Colors.black54, Colors.transparent],
                      ),
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.end,
                          children: [
                            // 左下角只显示片名
                            Flexible(
                              child: Text(
                                widget.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 16,
                                  fontWeight: FontWeight.w600,
                                  color: Colors.white,
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            // 右下角片源徽章
                            if (_badges.isNotEmpty)
                              ConstrainedBox(
                                constraints: BoxConstraints(
                                  maxWidth:
                                      MediaQuery.of(context).size.width / 2,
                                ),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.end,
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Wrap(
                                      alignment: WrapAlignment.end,
                                      spacing: 4,
                                      runSpacing: 3,
                                      children: [
                                        for (final b in _badges.where(
                                          (b) =>
                                              b.contains('KB/s') ||
                                              b.contains('MB/s') ||
                                              b.contains('FPS'),
                                        ))
                                          _badgeChip(b),
                                      ],
                                    ),
                                    const SizedBox(height: 3),
                                    Wrap(
                                      alignment: WrapAlignment.end,
                                      spacing: 4,
                                      runSpacing: 3,
                                      children: [
                                        for (final b in _badges.where(
                                          (b) =>
                                              !b.contains('KB/s') &&
                                              !b.contains('MB/s') &&
                                              !b.contains('FPS'),
                                        ))
                                          _badgeChip(b),
                                      ],
                                    ),
                                  ],
                                ),
                              ),
                          ],
                        ),
                        StreamBuilder<Duration>(
                          stream: _player.stream.position,
                          initialData: _player.state.position,
                          builder: (_, snap) {
                            final pos = _seeking
                                ? _seekTarget
                                : (snap.data ?? Duration.zero);
                            final dur = _player.state.duration;
                            final max = dur.inMilliseconds.toDouble();
                            return Row(
                              children: [
                                Text(
                                  _fmt(pos),
                                  style: const TextStyle(
                                    fontSize: 11,
                                    color: Colors.white,
                                  ),
                                ),
                                Expanded(
                                  child: SliderTheme(
                                    data: SliderTheme.of(context).copyWith(
                                      trackHeight: 3,
                                      thumbShape: const RoundSliderThumbShape(
                                        enabledThumbRadius: 7,
                                      ),
                                      activeTrackColor: const Color(0xFF2F7CF6),
                                      inactiveTrackColor: Colors.white24,
                                    ),
                                    child: Slider(
                                      value: max > 0
                                          ? pos.inMilliseconds.toDouble().clamp(
                                              0,
                                              max,
                                            )
                                          : 0,
                                      max: max > 0 ? max : 1,
                                      onChanged: max > 0
                                          ? (v) {
                                              setState(() {
                                                _seeking = true;
                                                _seekTarget = Duration(
                                                  milliseconds: v.round(),
                                                );
                                              });
                                              _requestThumb(_seekTarget);
                                            }
                                          : null,
                                      onChangeEnd: (v) {
                                        _player.seek(
                                          Duration(milliseconds: v.round()),
                                        );
                                        setState(() => _seeking = false);
                                        _armHide();
                                      },
                                    ),
                                  ),
                                ),
                                Text(
                                  dur > pos ? '-${_fmt(dur - pos)}' : _fmt(dur),
                                  style: const TextStyle(
                                    fontSize: 11,
                                    color: Colors.white,
                                  ),
                                ),
                              ],
                            );
                          },
                        ),
                        Row(
                          children: [
                            StreamBuilder<bool>(
                              stream: _player.stream.playing,
                              initialData: _player.state.playing,
                              builder: (_, snap) => IconButton(
                                color: Colors.white,
                                iconSize: 30,
                                icon: Icon(
                                  snap.data == true
                                      ? Icons.pause_circle_filled
                                      : Icons.play_circle_filled,
                                ),
                                onPressed: () {
                                  _player.playOrPause();
                                  _armHide();
                                },
                              ),
                            ),
                            IconButton(
                              color: Colors.white,
                              tooltip: '上一集',
                              icon: const Icon(Icons.skip_previous),
                              onPressed: _epIndex > 0
                                  ? () => _switchEpisode(_flag, _epIndex - 1)
                                  : null,
                            ),
                            IconButton(
                              color: Colors.white,
                              tooltip: '下一集',
                              icon: const Icon(Icons.skip_next),
                              onPressed: _epIndex + 1 < _eps.length
                                  ? () => _switchEpisode(_flag, _epIndex + 1)
                                  : null,
                            ),
                            _pill(
                              _skipIntro > 0
                                  ? '片头 ${_fmt(Duration(seconds: _skipIntro))}'
                                  : '记片头',
                              () async {
                                final sec = _player.state.position.inSeconds;
                                final p = await SharedPreferences.getInstance();
                                if (_skipIntro > 0 && sec < 3) {
                                  await p.remove('skipIntro:${widget.title}');
                                  setState(() => _skipIntro = 0);
                                  _toast('已清除片头标记');
                                } else {
                                  await p.setInt(
                                    'skipIntro:${widget.title}',
                                    sec,
                                  );
                                  setState(() => _skipIntro = sec);
                                  _toast(
                                    '已记片头 ${_fmt(Duration(seconds: sec))}，下次自动跳过',
                                  );
                                }
                              },
                            ),
                            const Spacer(),
                            _pill('字幕', _showSubtitleSearch),
                            const SizedBox(width: 8),
                            _pill('弹', () {
                              setState(() => _danmaku = !_danmaku);
                              _toast(_danmaku ? '暂无弹幕源' : '弹幕已关');
                            }, active: _danmaku),
                            const SizedBox(width: 8),
                            if (_eps.isNotEmpty) ...[
                              _pill('选集', _showEpisodes),
                              const SizedBox(width: 8),
                            ],
                            _pill(_currentLabel, _showQualities),
                            const SizedBox(width: 8),
                            _pill('${_rate}x', _showSettings),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              ],
              if (_error.isNotEmpty)
                Center(
                  child: Container(
                    margin: const EdgeInsets.all(24),
                    padding: const EdgeInsets.all(18),
                    decoration: BoxDecoration(
                      color: Colors.black87,
                      borderRadius: BorderRadius.circular(14),
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(
                          Icons.error_outline,
                          color: Colors.redAccent,
                          size: 36,
                        ),
                        const SizedBox(height: 10),
                        Text(
                          '播放出错：$_error',
                          textAlign: TextAlign.center,
                          style: const TextStyle(color: Colors.redAccent),
                        ),
                        const SizedBox(height: 14),
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            FilledButton.icon(
                              onPressed: () =>
                                  _open(_currentLabel, _currentUrl),
                              icon: const Icon(Icons.refresh),
                              label: const Text('重试播放'),
                            ),
                            const SizedBox(width: 10),
                            OutlinedButton(
                              onPressed: () => Navigator.of(context)
                                  .pushReplacement(
                                    MaterialPageRoute(
                                      builder: (_) => WebPage(
                                        title: widget.title,
                                        url: _currentUrl,
                                      ),
                                    ),
                                  ),
                              child: const Text('用 WebView 打开'),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ),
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
  bool _loading = true;
  String _error = '';

  String get _url => NodeEngine.normalize(widget.url);

  @override
  void initState() {
    super.initState();
    _ctrl = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(const Color(0xFF101014))
      ..setNavigationDelegate(
        NavigationDelegate(
          onNavigationRequest: (req) {
            // 页内跳转到局域网/旧端口地址时改写到当前本地服务，
            // 否则弹幕/通用配置等按钮点开空白。
            final fixed = NodeEngine.normalize(req.url);
            if (fixed != req.url) {
              _ctrl.loadRequest(Uri.parse(fixed));
              return NavigationDecision.prevent;
            }
            return NavigationDecision.navigate;
          },
          onPageStarted: (_) {
            if (mounted) {
              setState(() {
                _loading = true;
                _error = '';
              });
            }
          },
          onPageFinished: (_) {
            if (mounted) setState(() => _loading = false);
          },
          onWebResourceError: (e) {
            if (e.isForMainFrame != true) return;
            if (mounted) {
              setState(() {
                _loading = false;
                _error = e.description;
              });
            }
          },
        ),
      )
      ..loadRequest(Uri.parse(_url));
  }

  Future<void> _reload() async {
    await appState.ensureService();
    if (!mounted) return;
    setState(() {
      _loading = true;
      _error = '';
    });
    await _ctrl.loadRequest(Uri.parse(_url));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.title),
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh),
            tooltip: '刷新',
            onPressed: _reload,
          ),
        ],
      ),
      body: Stack(
        children: [
          WebViewWidget(controller: _ctrl),
          if (_loading) const Center(child: CircularProgressIndicator()),
          if (_error.isNotEmpty && !_loading)
            Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(
                      Icons.cloud_off_outlined,
                      size: 44,
                      color: Colors.grey,
                    ),
                    const SizedBox(height: 12),
                    const Text('页面加载失败'),
                    const SizedBox(height: 6),
                    Text(
                      _error,
                      textAlign: TextAlign.center,
                      style: const TextStyle(color: Colors.grey, fontSize: 12),
                    ),
                    const SizedBox(height: 16),
                    FilledButton(
                      onPressed: _reload,
                      child: const Text('恢复服务并重试'),
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}

// ---------------- TMDB ----------------
// ---------------- TMDB 配置 ----------------
class TmdbCategoryDef {
  final String id;
  final String name;
  final String path;
  final Map<String, String> params;
  const TmdbCategoryDef(
    this.id,
    this.name,
    this.path, [
    this.params = const {},
  ]);
}

const List<TmdbCategoryDef> kTmdbCategories = [
  TmdbCategoryDef('today_hot', '今日热门', 'trending/all/day'),
  TmdbCategoryDef('cn_anime', '国产动漫', 'discover/tv', {
    'with_genres': '16',
    'with_origin_country': 'CN',
    'sort_by': 'popularity.desc',
  }),
  TmdbCategoryDef('zh_tv_airing', '华语在播热剧', 'discover/tv', {
    'with_original_language': 'zh',
    'sort_by': 'popularity.desc',
    'first_air_date.lte': '2099-12-31',
  }),
  TmdbCategoryDef('zh_movie_new', '华语新片热榜', 'discover/movie', {
    'with_original_language': 'zh',
    'sort_by': 'primary_release_date.desc',
    'vote_count.gte': '10',
  }),
  TmdbCategoryDef('zh_great', '华语精彩', 'discover/movie', {
    'with_original_language': 'zh',
    'sort_by': 'popularity.desc',
  }),
  TmdbCategoryDef('zh_movie', '华语电影', 'discover/movie', {
    'with_original_language': 'zh',
    'sort_by': 'vote_average.desc',
    'vote_count.gte': '100',
  }),
  TmdbCategoryDef('zh_tv_acclaim', '华语口碑剧', 'discover/tv', {
    'with_original_language': 'zh',
    'sort_by': 'vote_average.desc',
    'vote_count.gte': '50',
  }),
  TmdbCategoryDef('zh_movie_top', '华语高分片', 'discover/movie', {
    'with_original_language': 'zh',
    'sort_by': 'vote_average.desc',
    'vote_count.gte': '500',
  }),
  TmdbCategoryDef('now_playing', '院线热映', 'movie/now_playing'),
  TmdbCategoryDef('anime_tv', '动画番剧', 'discover/tv', {
    'with_genres': '16',
    'sort_by': 'popularity.desc',
  }),
  TmdbCategoryDef('week_hot', '本週热门', 'trending/all/week'),
  TmdbCategoryDef('upcoming', '即将上映', 'movie/upcoming'),
  TmdbCategoryDef('movie_popular', '热门电影', 'movie/popular'),
  TmdbCategoryDef('tv_popular', '热播剧集', 'tv/popular'),
  TmdbCategoryDef('tv_on_air', '连载追剧', 'tv/on_the_air'),
  TmdbCategoryDef('tv_today', '今日播出', 'tv/airing_today'),
  TmdbCategoryDef('classic_top', '高分经典', 'discover/movie', {
    'sort_by': 'vote_average.desc',
    'vote_count.gte': '1000',
    'primary_release_date.lte': '2000-12-31',
  }),
  TmdbCategoryDef('tv_acclaim', '口碑神剧', 'discover/tv', {
    'sort_by': 'vote_average.desc',
    'vote_count.gte': '500',
  }),
  TmdbCategoryDef('zh_variety', '华语综艺', 'discover/tv', {
    'with_genres': '10764',
    'with_original_language': 'zh',
    'sort_by': 'popularity.desc',
  }),
  TmdbCategoryDef('anime_movie', '动画电影', 'discover/movie', {
    'with_genres': '16',
    'sort_by': 'popularity.desc',
  }),
  TmdbCategoryDef('kr_tv', '热门韩剧', 'discover/tv', {
    'with_origin_country': 'KR',
    'sort_by': 'popularity.desc',
  }),
  TmdbCategoryDef('jp_tv', '热门日剧', 'discover/tv', {
    'with_origin_country': 'JP',
    'sort_by': 'popularity.desc',
  }),
  TmdbCategoryDef('action_adv', '动作冒险', 'discover/movie', {
    'with_genres': '28|12',
    'sort_by': 'popularity.desc',
  }),
  TmdbCategoryDef('scifi_fantasy', '科幻奇幻', 'discover/movie', {
    'with_genres': '878|14',
    'sort_by': 'popularity.desc',
  }),
  TmdbCategoryDef('mystery_thriller', '悬疑惊悚', 'discover/movie', {
    'with_genres': '9648|53',
    'sort_by': 'popularity.desc',
  }),
  TmdbCategoryDef('doc_top', '高分纪录', 'discover/movie', {
    'with_genres': '99',
    'sort_by': 'vote_average.desc',
    'vote_count.gte': '50',
  }),
];

const List<String> kTmdbStyles = ['排行榜', '经典海报', '剧照宽卡', '双排信息', '首推聚焦'];

// TMDB 预置（公共 Key 来自落叶分享，多人共用可能限流/失效，可在设置里改自己的）
const String kDefaultTmdbKey = '009f8b725390d8bfb777e3f32223a217';
const String kDefaultTmdbApiProxy = 'https://api.tmdb.org/3';
const String kDefaultTmdbImageProxy = 'https://images.tmdb.org/t/p';

class TmdbConfig {
  bool enabled = true;
  String carouselSource = 'today_hot';
  // 有序分类：id -> (enabled, style)
  List<Map<String, dynamic>> categories = defaultCategories();
  List<String> preferredSites = [];
  String posterStyle = '轮播'; // 固定 | 随机 | 轮播
  double matchWaitSec = 3;
  int maxCache = 200;
  String apiProxy = kDefaultTmdbApiProxy;
  String imageProxy = kDefaultTmdbImageProxy;

  static List<Map<String, dynamic>> defaultCategories() {
    const on = {
      'today_hot': '首推聚焦',
      'zh_tv_airing': '剧照宽卡',
      'zh_movie_new': '排行榜',
      'cn_anime': '经典海报',
      'now_playing': '经典海报',
      'kr_tv': '双排信息',
      'classic_top': '排行榜',
      'anime_tv': '经典海报',
    };
    return [
      for (final c in kTmdbCategories)
        {
          'id': c.id,
          'enabled': on.containsKey(c.id),
          'style': on[c.id] ?? '经典海报',
        },
    ];
  }

  Map<String, dynamic> toJson() => {
    'enabled': enabled,
    'carouselSource': carouselSource,
    'categories': categories,
    'preferredSites': preferredSites,
    'posterStyle': posterStyle,
    'matchWaitSec': matchWaitSec,
    'maxCache': maxCache,
    'apiProxy': apiProxy,
    'imageProxy': imageProxy,
  };

  static TmdbConfig fromJson(Map<String, dynamic> j) {
    final c = TmdbConfig();
    c.enabled = j['enabled'] != false;
    c.carouselSource = '${j['carouselSource'] ?? 'today_hot'}';
    if (j['categories'] is List) {
      final saved = (j['categories'] as List)
          .whereType<Map>()
          .map((e) => e.cast<String, dynamic>())
          .where((e) => kTmdbCategories.any((d) => d.id == e['id']))
          .toList();
      final ids = saved.map((e) => '${e['id']}').toSet();
      for (final d in kTmdbCategories) {
        if (!ids.contains(d.id)) {
          saved.add({'id': d.id, 'enabled': false, 'style': '经典海报'});
        }
      }
      if (saved.isNotEmpty) c.categories = saved;
    }
    if (j['preferredSites'] is List) {
      c.preferredSites = (j['preferredSites'] as List)
          .map((e) => '$e')
          .take(3)
          .toList();
    }
    c.posterStyle = '${j['posterStyle'] ?? '轮播'}';
    c.matchWaitSec = (j['matchWaitSec'] as num?)?.toDouble() ?? 3;
    c.maxCache = (j['maxCache'] as num?)?.toInt() ?? 200;
    // 旧版保存的空值升级为预置代理地址
    c.apiProxy = '${j['apiProxy'] ?? ''}'.trim().isEmpty
        ? kDefaultTmdbApiProxy
        : '${j['apiProxy']}';
    c.imageProxy = '${j['imageProxy'] ?? ''}'.trim().isEmpty
        ? kDefaultTmdbImageProxy
        : '${j['imageProxy']}';
    return c;
  }
}

class TmdbApi {
  static final Map<String, dynamic> _cache = {};
  // 在途请求去重：轮播与分类行常请求同一接口，状态通知重建时
  // 也不能重复发。失败冷却 20 秒，防 DNS 故障时刷屏重试。
  static final Map<String, Future<dynamic>> _inflight = {};
  static final Map<String, DateTime> _failAt = {};
  static final Map<String, Object> _failErr = {};
  static int get cacheCount => _cache.length;
  static void clearCache() {
    _cache.clear();
    _failAt.clear();
    _failErr.clear();
  }

  static String get apiBase {
    var p = appState.tmdbConfig.apiProxy.trim();
    if (p.isEmpty) p = kDefaultTmdbApiProxy;
    if (p.endsWith('/')) p = p.substring(0, p.length - 1);
    // 只填域名（如 https://api.tmdb.org）时自动补 /3
    if (p == 'https://api.tmdb.org' || p == 'https://api.themoviedb.org') {
      p = '$p/3';
    }
    return p;
  }

  static String image(String? path, [String size = 'w342']) {
    if (path == null || path.isEmpty) return '';
    final p = appState.tmdbConfig.imageProxy.trim();
    final base = p.isEmpty
        ? kDefaultTmdbImageProxy
        : (p.endsWith('/') ? p.substring(0, p.length - 1) : p);
    return '$base/$size$path';
  }

  static Future<dynamic> get(
    String path, [
    Map<String, String> params = const {},
  ]) async {
    final query = {'api_key': appState.tmdbKey, 'language': 'zh-CN', ...params};
    final url = Uri.parse('$apiBase/$path')
        .replace(queryParameters: query)
        .toString();
    final cacheKey = '$path?${Uri(queryParameters: params).query}';
    if (_cache.containsKey(cacheKey)) return _cache[cacheKey];
    final flying = _inflight[cacheKey];
    if (flying != null) return flying;
    final failedAt = _failAt[cacheKey];
    if (failedAt != null &&
        DateTime.now().difference(failedAt) < const Duration(seconds: 20)) {
      throw _failErr[cacheKey] ?? const HttpException('TMDB 请求失败');
    }
    final future = () async {
      try {
        final data = await Http.getJson(url);
        _cache[cacheKey] = data;
        _failAt.remove(cacheKey);
        _failErr.remove(cacheKey);
        final max = appState.tmdbConfig.maxCache;
        while (_cache.length > max && _cache.isNotEmpty) {
          _cache.remove(_cache.keys.first);
        }
        return data;
      } catch (e) {
        _failAt[cacheKey] = DateTime.now();
        _failErr[cacheKey] = e;
        rethrow;
      } finally {
        _inflight.remove(cacheKey);
      }
    }();
    _inflight[cacheKey] = future;
    return future;
  }

  static Future<List<Map<String, dynamic>>> categoryItems(
    TmdbCategoryDef def,
  ) async {
    final data = await get(def.path, {...def.params, 'page': '1'});
    if (data is Map && data['results'] is List) {
      return (data['results'] as List)
          .whereType<Map>()
          .map((e) => e.cast<String, dynamic>())
          .where((e) => '${e['title'] ?? e['name'] ?? ''}'.isNotEmpty)
          .toList();
    }
    return [];
  }
}

TmdbCategoryDef tmdbDefOf(String id) => kTmdbCategories.firstWhere(
  (c) => c.id == id,
  orElse: () => kTmdbCategories.first,
);

class TmdbTab extends StatefulWidget {
  const TmdbTab({super.key});
  @override
  State<TmdbTab> createState() => _TmdbTabState();
}

class _TmdbTabState extends State<TmdbTab> {
  final _pageCtrl = PageController(viewportFraction: 0.92);
  Timer? _timer;
  int _carousel = 0;
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    appState.addListener(_onState);
    _timer = Timer.periodic(const Duration(seconds: 4), (_) {
      if (!mounted || !_pageCtrl.hasClients) return;
      if (appState.tmdbConfig.posterStyle != '轮播') return;
      _carousel = (_carousel + 1) % 5;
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
    _pageCtrl.dispose();
    super.dispose();
  }

  void _onState() {
    // 只重建界面，不换 FutureBuilder 的 key：状态通知（源加载进度等）
    // 频繁触发，换 key 会把全部 TMDB 分类重新请求一遍。
    if (mounted) setState(() {});
  }

  String _title(Map<String, dynamic> m) => '${m['title'] ?? m['name'] ?? ''}';
  String _score(Map<String, dynamic> m) =>
      '★ ${(m['vote_average'] as num? ?? 0).toStringAsFixed(1)}';
  String _year(Map<String, dynamic> m) =>
      '${m['release_date'] ?? m['first_air_date'] ?? ''}'.split('-').first;

  void _openTmdb(Map<String, dynamic> m) {
    Navigator.of(context)
        .push(MaterialPageRoute(builder: (_) => TmdbDetailPage(item: m)));
  }

  Widget _posterCard(Map<String, dynamic> m, {double width = 92}) {
    return InkWell(
      onTap: () => _openTmdb(m),
      child: SizedBox(
        width: width,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: Image.network(
                TmdbApi.image('${m['poster_path'] ?? ''}'),
                width: width,
                height: width * 1.45,
                fit: BoxFit.cover,
                cacheWidth: 360,
                errorBuilder: (_, _, _) => Container(
                  width: width,
                  height: width * 1.45,
                  color: Colors.grey.shade900,
                  child: const Icon(Icons.movie, color: Colors.grey),
                ),
              ),
            ),
            const SizedBox(height: 5),
            Text(
              _title(m),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 12),
            ),
            Text(
              '${_score(m)}  ${_year(m)}',
              style: const TextStyle(fontSize: 11, color: Colors.grey),
            ),
          ],
        ),
      ),
    );
  }

  Widget _wideCard(Map<String, dynamic> m, {double width = 220}) {
    return InkWell(
      onTap: () => _openTmdb(m),
      child: SizedBox(
        width: width,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: Stack(
                children: [
                  Image.network(
                    TmdbApi.image(
                      '${m['backdrop_path'] ?? m['poster_path'] ?? ''}',
                      'w780',
                    ),
                    width: width,
                    height: width * 0.56,
                    fit: BoxFit.cover,
                    cacheWidth: 720,
                    errorBuilder: (_, _, _) => Container(
                      width: width,
                      height: width * 0.56,
                      color: Colors.grey.shade900,
                    ),
                  ),
                  Positioned(
                    left: 6,
                    bottom: 6,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 5,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.black54,
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: Text(
                        _score(m),
                        style: const TextStyle(
                          fontSize: 10,
                          color: Colors.amber,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 5),
            Text(
              _title(m),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 12),
            ),
          ],
        ),
      ),
    );
  }

  Widget _categoryRow(Map<String, dynamic> cfg) {
    final def = tmdbDefOf('${cfg['id']}');
    final style = '${cfg['style'] ?? '经典海报'}';
    return FutureBuilder<List<Map<String, dynamic>>>(
      key: ValueKey('tmdb-${def.id}-$_generation'),
      future: TmdbApi.categoryItems(def),
      builder: (_, snap) {
        final items = snap.data ?? [];
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 18, 14, 8),
              child: Row(
                children: [
                  Text(
                    def.name,
                    style: const TextStyle(
                      fontSize: 17,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    style,
                    style: const TextStyle(fontSize: 11, color: Colors.grey),
                  ),
                  if (snap.connectionState == ConnectionState.waiting) ...[
                    const SizedBox(width: 8),
                    const SizedBox(
                      width: 12,
                      height: 12,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                  ],
                ],
              ),
            ),
            if (snap.hasError)
              const Padding(
                padding: EdgeInsets.symmetric(horizontal: 14),
                child: Text(
                  '加载失败，检查 Key / 代理',
                  style: TextStyle(color: Colors.grey, fontSize: 12),
                ),
              )
            else if (items.isNotEmpty)
              _styleRow(style, items),
          ],
        );
      },
    );
  }

  Widget _styleRow(String style, List<Map<String, dynamic>> items) {
    switch (style) {
      case '排行榜':
        return SizedBox(
          height: 196,
          child: ListView.builder(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            itemCount: items.length,
            itemBuilder: (_, i) => Padding(
              padding: const EdgeInsets.only(right: 12),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Text(
                    '${i + 1}',
                    style: TextStyle(
                      fontSize: 52,
                      fontWeight: FontWeight.w900,
                      fontStyle: FontStyle.italic,
                      color: i < 3 ? const Color(0xFFF5C518) : Colors.white24,
                    ),
                  ),
                  const SizedBox(width: 2),
                  _posterCard(items[i], width: 86),
                ],
              ),
            ),
          ),
        );
      case '剧照宽卡':
        return SizedBox(
          height: 164,
          child: ListView.builder(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            itemCount: items.length,
            itemBuilder: (_, i) => Padding(
              padding: const EdgeInsets.only(right: 10),
              child: _wideCard(items[i]),
            ),
          ),
        );
      case '双排信息':
        final cols = (items.length / 2).ceil();
        return SizedBox(
          height: 168,
          child: ListView.builder(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            itemCount: cols,
            itemBuilder: (_, c) => SizedBox(
              width: 250,
              child: Column(
                children: [
                  for (var r = 0; r < 2; r++)
                    if (c * 2 + r < items.length)
                      Expanded(child: _infoRow(items[c * 2 + r])),
                ],
              ),
            ),
          ),
        );
      case '首推聚焦':
        return SizedBox(
          height: 230,
          child: ListView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            children: [
              _wideCard(items.first, width: 330),
              const SizedBox(width: 10),
              for (final m in items.skip(1).take(12)) ...[
                _posterCard(m, width: 86),
                const SizedBox(width: 10),
              ],
            ],
          ),
        );
      default: // 经典海报
        return SizedBox(
          height: 196,
          child: ListView.builder(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            itemCount: items.length,
            itemBuilder: (_, i) => Padding(
              padding: const EdgeInsets.only(right: 10),
              child: _posterCard(items[i]),
            ),
          ),
        );
    }
  }

  Widget _infoRow(Map<String, dynamic> m) {
    return InkWell(
      onTap: () => _openTmdb(m),
      child: Padding(
        padding: const EdgeInsets.only(right: 12, bottom: 8),
        child: Row(
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(6),
              child: Image.network(
                TmdbApi.image('${m['poster_path'] ?? ''}'),
                width: 48,
                height: 70,
                fit: BoxFit.cover,
                cacheWidth: 180,
                errorBuilder: (_, _, _) => Container(
                  width: 48,
                  height: 70,
                  color: Colors.grey.shade900,
                ),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Text(
                    _title(m),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    '${_score(m)} · ${_year(m)}',
                    style: const TextStyle(fontSize: 11, color: Colors.grey),
                  ),
                  Text(
                    '${m['overview'] ?? ''}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 11, color: Colors.grey),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _carouselWidget() {
    final def = tmdbDefOf(appState.tmdbConfig.carouselSource);
    return FutureBuilder<List<Map<String, dynamic>>>(
      key: ValueKey('tmdb-carousel-${def.id}-$_generation'),
      future: TmdbApi.categoryItems(def),
      builder: (_, snap) {
        var items = (snap.data ?? [])
            .where((m) => m['backdrop_path'] != null)
            .toList();
        if (items.isEmpty) return const SizedBox(height: 8);
        if (appState.tmdbConfig.posterStyle == '随机') {
          items = [...items]..shuffle();
        }
        final top = items.take(5).toList();
        return SizedBox(
          height: 430,
          child: PageView.builder(
            controller: _pageCtrl,
            itemCount: top.length,
            onPageChanged: (i) => _carousel = i,
            itemBuilder: (_, i) {
              final m = top[i];
              return InkWell(
                onTap: () => _openTmdb(m),
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    Image.network(
                      TmdbApi.image('${m['backdrop_path']}', 'w780'),
                      fit: BoxFit.cover,
                      cacheWidth: 720,
                      errorBuilder: (_, _, _) =>
                          Container(color: Colors.grey.shade900),
                    ),
                    const DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: [Colors.transparent, Colors.black87],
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
                            '${_score(m)}  ${_year(m)} · ${def.name}',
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
              );
            },
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final cfg = appState.tmdbConfig;
    if (!cfg.enabled) {
      return const Scaffold(
        body: Center(
          child: Text(
            'TMDB 已关闭\n到「设置 → TMDB 配置」开启',
            textAlign: TextAlign.center,
            style: TextStyle(color: Colors.grey, height: 1.6),
          ),
        ),
      );
    }
    if (appState.tmdbKey.isEmpty) {
      return Scaffold(
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(28),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.movie, size: 64, color: Colors.grey),
                const SizedBox(height: 14),
                const Text(
                  '还没填 TMDB API Key\n到「设置 → TMDB 配置」填写后，这里显示轮播和分类，详情页也会自动填充评分和演职员。\nKey 免费申请：themoviedb.org → 设置 → API',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: Colors.grey, height: 1.6),
                ),
                const SizedBox(height: 16),
                FilledButton(
                  onPressed: () => Navigator.of(context).push(
                    MaterialPageRoute(builder: (_) => const TmdbSettingsPage()),
                  ),
                  child: const Text('去填写'),
                ),
              ],
            ),
          ),
        ),
      );
    }
    final enabled = cfg.categories.where((c) => c['enabled'] == true).toList();
    return Scaffold(
      body: RefreshIndicator(
        onRefresh: () async {
          TmdbApi.clearCache();
          setState(() => _generation++);
        },
        child: ListView(
          padding: const EdgeInsets.only(bottom: 110),
          children: [
            _carouselWidget(),
            for (final c in enabled) _categoryRow(c),
            if (enabled.isEmpty)
              const Padding(
                padding: EdgeInsets.all(24),
                child: Text(
                  '没有启用分类，到「设置 → TMDB 配置」开启',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: Colors.grey),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

// ---------------- TMDB 设置页 ----------------
class TmdbSettingsPage extends StatefulWidget {
  const TmdbSettingsPage({super.key});
  @override
  State<TmdbSettingsPage> createState() => _TmdbSettingsPageState();
}

class _TmdbSettingsPageState extends State<TmdbSettingsPage> {
  final _keyCtrl = TextEditingController();
  final _apiProxyCtrl = TextEditingController();
  final _imgProxyCtrl = TextEditingController();
  String _testResult = '';
  bool _testing = false;

  TmdbConfig get cfg => appState.tmdbConfig;

  @override
  void initState() {
    super.initState();
    _keyCtrl.text = appState.tmdbKey;
    _apiProxyCtrl.text = cfg.apiProxy;
    _imgProxyCtrl.text = cfg.imageProxy;
  }

  @override
  void dispose() {
    _keyCtrl.dispose();
    _apiProxyCtrl.dispose();
    _imgProxyCtrl.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    await appState.saveTmdbConfig();
    if (mounted) setState(() {});
  }

  Widget _card(List<Widget> children) => Container(
    margin: const EdgeInsets.fromLTRB(12, 0, 12, 14),
    decoration: glassDeco(radius: 16),
    child: Column(children: children),
  );

  Widget _label(String t) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 6, 16, 8),
    child: Align(
      alignment: Alignment.centerLeft,
      child: Text(t, style: const TextStyle(fontSize: 12, color: Colors.grey)),
    ),
  );

  Future<void> _testProxy() async {
    setState(() {
      _testing = true;
      _testResult = '测试中…';
    });
    appState.tmdbKey = _keyCtrl.text.trim();
    cfg.apiProxy = _apiProxyCtrl.text.trim();
    cfg.imageProxy = _imgProxyCtrl.text.trim();
    await appState.savePref('tmdbKey', appState.tmdbKey);
    await _save();
    final sw = Stopwatch()..start();
    try {
      final data = await Http.getJson(
        '${TmdbApi.apiBase}/configuration?api_key=${appState.tmdbKey}',
      );
      final ok = data is Map && data['images'] != null;
      setState(
        () => _testResult = ok
            ? '代理可用 · ${sw.elapsedMilliseconds}ms'
            : '返回异常，检查地址/Key',
      );
    } catch (e) {
      setState(() => _testResult = '测试失败：$e');
    } finally {
      if (mounted) setState(() => _testing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final enabled = cfg.categories.where((c) => c['enabled'] == true).toList();
    final disabled = cfg.categories.where((c) => c['enabled'] != true).toList();
    return Scaffold(
      appBar: AppBar(title: const Text('TMDB 配置')),
      body: ListView(
        padding: const EdgeInsets.only(top: 8, bottom: 40),
        children: [
          _label('TMDB'),
          _card([
            SwitchListTile(
              title: const Text('启用 TMDB'),
              subtitle: const Text('关闭后 TMDB 页与详情匹配停用'),
              value: cfg.enabled,
              onChanged: (v) {
                cfg.enabled = v;
                _save();
              },
            ),
          ]),
          _label('主页分类配置'),
          _card([
            ListTile(
              title: const Text('顶部轮播数据源'),
              trailing: DropdownButton<String>(
                value: cfg.carouselSource,
                underline: const SizedBox.shrink(),
                items: [
                  for (final d in kTmdbCategories)
                    DropdownMenuItem(value: d.id, child: Text(d.name)),
                ],
                onChanged: (v) {
                  if (v == null) return;
                  cfg.carouselSource = v;
                  _save();
                },
              ),
            ),
            const Divider(height: 1, thickness: 0.5),
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 10, 16, 4),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  '已启用分类（长按拖拽排序）',
                  style: TextStyle(fontSize: 12, color: Colors.grey),
                ),
              ),
            ),
            ReorderableListView.builder(
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              buildDefaultDragHandles: false,
              itemCount: enabled.length,
              onReorder: (oldIndex, newIndex) {
                if (newIndex > oldIndex) newIndex--;
                final item = enabled.removeAt(oldIndex);
                enabled.insert(newIndex, item);
                cfg.categories = [...enabled, ...disabled];
                _save();
              },
              itemBuilder: (_, i) {
                final c = enabled[i];
                final def = tmdbDefOf('${c['id']}');
                return ListTile(
                  key: ValueKey('en-${c['id']}'),
                  dense: true,
                  leading: ReorderableDragStartListener(
                    index: i,
                    child: const Icon(Icons.drag_handle, color: Colors.grey),
                  ),
                  title: Text(def.name),
                  subtitle: Wrap(
                    spacing: 4,
                    children: [
                      for (final s in kTmdbStyles)
                        ChoiceChip(
                          label: Text(s, style: const TextStyle(fontSize: 10)),
                          visualDensity: VisualDensity.compact,
                          selected: c['style'] == s,
                          onSelected: (_) {
                            c['style'] = s;
                            _save();
                          },
                        ),
                    ],
                  ),
                  trailing: Switch(
                    value: true,
                    onChanged: (_) {
                      c['enabled'] = false;
                      cfg.categories = [
                        ...enabled.where((e) => e != c),
                        c,
                        ...disabled,
                      ];
                      _save();
                    },
                  ),
                );
              },
            ),
            const Divider(height: 1, thickness: 0.5),
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 10, 16, 4),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  '未启用分类',
                  style: TextStyle(fontSize: 12, color: Colors.grey),
                ),
              ),
            ),
            for (final c in disabled)
              ListTile(
                dense: true,
                title: Text(
                  tmdbDefOf('${c['id']}').name,
                  style: const TextStyle(color: Colors.grey),
                ),
                trailing: Switch(
                  value: false,
                  onChanged: (_) {
                    c['enabled'] = true;
                    cfg.categories = [
                      ...enabled,
                      c,
                      ...disabled.where((e) => e != c),
                    ];
                    _save();
                  },
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 14),
              child: OutlinedButton(
                onPressed: () {
                  cfg.categories = TmdbConfig.defaultCategories();
                  cfg.carouselSource = 'today_hot';
                  _save();
                },
                child: const Text('恢复默认分类'),
              ),
            ),
          ]),
          _label('优选搜索站点（最多 3 个，优先搜索）'),
          _card([
            if (appState.sites.isEmpty)
              const ListTile(
                title: Text('站源未就绪', style: TextStyle(color: Colors.grey)),
              )
            else
              for (final s in appState.sites)
                CheckboxListTile(
                  dense: true,
                  secondary: cfg.preferredSites.contains(s.key)
                      ? CircleAvatar(
                          radius: 11,
                          backgroundColor: const Color(0xFF2F7CF6),
                          child: Text(
                            '${cfg.preferredSites.indexOf(s.key) + 1}',
                            style: const TextStyle(
                              fontSize: 11,
                              color: Colors.white,
                            ),
                          ),
                        )
                      : null,
                  title: Text(s.name),
                  value: cfg.preferredSites.contains(s.key),
                  onChanged: (v) {
                    if (v == true) {
                      if (cfg.preferredSites.length >= 3) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(content: Text('最多选 3 个')),
                        );
                        return;
                      }
                      cfg.preferredSites.add(s.key);
                    } else {
                      cfg.preferredSites.remove(s.key);
                    }
                    _save();
                  },
                ),
          ]),
          _label('展示与匹配'),
          _card([
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('海报展示样式', style: TextStyle(fontSize: 15)),
                  const SizedBox(height: 8),
                  SizedBox(
                    width: double.infinity,
                    child: SegmentedButton<String>(
                      segments: const [
                        ButtonSegment(value: '固定', label: Text('固定')),
                        ButtonSegment(value: '随机', label: Text('随机')),
                        ButtonSegment(value: '轮播', label: Text('轮播')),
                      ],
                      selected: {cfg.posterStyle},
                      onSelectionChanged: (v) {
                        cfg.posterStyle = v.first;
                        _save();
                      },
                    ),
                  ),
                ],
              ),
            ),
            ListTile(
              title: const Text('详情匹配等待时长'),
              subtitle: Slider(
                value: cfg.matchWaitSec,
                min: 0,
                max: 10,
                divisions: 20,
                label: '${cfg.matchWaitSec.toStringAsFixed(1)} 秒',
                onChanged: (v) => setState(() => cfg.matchWaitSec = v),
                onChangeEnd: (_) => _save(),
              ),
              trailing: Text('${cfg.matchWaitSec.toStringAsFixed(1)}s'),
            ),
            ListTile(
              title: const Text('最大缓存条数'),
              subtitle: Slider(
                value: cfg.maxCache.toDouble(),
                min: 20,
                max: 500,
                divisions: 24,
                label: '${cfg.maxCache}',
                onChanged: (v) => setState(() => cfg.maxCache = v.round()),
                onChangeEnd: (_) => _save(),
              ),
              trailing: Text('${cfg.maxCache}'),
            ),
            ListTile(
              title: const Text('缓存管理'),
              subtitle: Text('当前缓存 ${TmdbApi.cacheCount} 条'),
              trailing: OutlinedButton(
                onPressed: () {
                  TmdbApi.clearCache();
                  setState(() {});
                  ScaffoldMessenger.of(context)
                      .showSnackBar(const SnackBar(content: Text('缓存已清理')));
                },
                child: const Text('清理'),
              ),
            ),
          ]),
          _label('API 与代理'),
          _card([
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
              child: TextField(
                controller: _keyCtrl,
                obscureText: true,
                style: const TextStyle(fontSize: 13),
                decoration: const InputDecoration(
                  labelText: 'TMDB API Key',
                  hintText: '已预置公共 Key，可改自己的',
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
              ),
            ),
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 0, 16, 6),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  '预置公共 Key（落叶分享），多人共用可能限流或失效；不稳定时换自己的 Key。',
                  style: TextStyle(fontSize: 12, color: Colors.grey),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 6, 16, 6),
              child: TextField(
                controller: _apiProxyCtrl,
                style: const TextStyle(fontSize: 13),
                decoration: const InputDecoration(
                  labelText: 'API 代理地址',
                  hintText: 'https://api.tmdb.org/3',
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 6, 16, 6),
              child: TextField(
                controller: _imgProxyCtrl,
                style: const TextStyle(fontSize: 13),
                decoration: const InputDecoration(
                  labelText: '图片代理地址',
                  hintText: 'https://images.tmdb.org/t/p',
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 6),
              child: Row(
                children: [
                  Expanded(
                    child: FilledButton(
                      onPressed: () async {
                        appState.tmdbKey = _keyCtrl.text.trim();
                        cfg.apiProxy = _apiProxyCtrl.text.trim();
                        cfg.imageProxy = _imgProxyCtrl.text.trim();
                        await appState.savePref('tmdbKey', appState.tmdbKey);
                        TmdbApi.clearCache();
                        await _save();
                        if (context.mounted) {
                          ScaffoldMessenger.of(
                            context,
                          ).showSnackBar(const SnackBar(content: Text('已保存')));
                        }
                      },
                      child: const Text('保存'),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: OutlinedButton(
                      onPressed: _testing ? null : _testProxy,
                      child: const Text('测试代理'),
                    ),
                  ),
                ],
              ),
            ),
            if (_testResult.isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
                child: Text(
                  _testResult,
                  style: const TextStyle(fontSize: 12, color: Colors.grey),
                ),
              ),
          ]),
        ],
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
      backgroundColor: Colors.black,
      extendBodyBehindAppBar: true,
      appBar: AppBar(
        title: Text(title, style: const TextStyle(color: Colors.white)),
        backgroundColor: Colors.transparent,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        foregroundColor: Colors.white,
        iconTheme: const IconThemeData(color: Colors.white),
      ),
      body: Stack(
        children: [
          Positioned.fill(
            child: b != null
                ? Image.network(
                    TmdbApi.image('$b', 'w1280'),
                    fit: BoxFit.cover,
                    cacheWidth: 1080,
                    errorBuilder: (_, _, _) =>
                        Container(color: Colors.grey.shade900),
                  )
                : Container(color: Colors.grey.shade900),
          ),
          const Positioned.fill(
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [
                    Color(0x73000000),
                    Color(0x26000000),
                    Color(0xB8000000),
                    Color(0xF2000000),
                  ],
                  stops: [0, 0.32, 0.62, 1],
                ),
              ),
            ),
          ),
          ListView(
            children: [
              SizedBox(height: MediaQuery.sizeOf(context).height * 0.42),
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
                        color: Colors.white,
                        shadows: [
                          Shadow(color: Colors.black87, blurRadius: 12),
                        ],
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
                      style: const TextStyle(
                        color: Colors.white70,
                        height: 1.5,
                      ),
                    ),
                    const SizedBox(height: 20),
                    const Text(
                      '在站源中搜索播放',
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.bold,
                        color: Colors.white,
                      ),
                    ),
                    const SizedBox(height: 8),
                    if (appState.sites.isEmpty)
                      const Text(
                        '站源未就绪',
                        style: TextStyle(color: Colors.white60),
                      )
                    else
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          for (final s in [
                            ...appState.sites.where(
                              (x) => appState.tmdbConfig.preferredSites
                                  .contains(x.key),
                            ),
                            ...appState.sites.where(
                              (x) => !appState.tmdbConfig.preferredSites
                                  .contains(x.key),
                            ),
                          ].take(12))
                            OutlinedButton(
                              onPressed: () => Navigator.of(context).push(
                                MaterialPageRoute(
                                  builder: (_) =>
                                      SiteSearchPage(site: s, keyword: title),
                                ),
                              ),
                              style: OutlinedButton.styleFrom(
                                foregroundColor: Colors.white,
                                side: const BorderSide(color: Colors.white38),
                                backgroundColor: Colors.black.withValues(
                                  alpha: 0.35,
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
        ],
      ),
    );
  }
}

// ---------------- 聚合搜索 ----------------
class AggregateSearchPage extends StatefulWidget {
  final String initialKeyword;
  const AggregateSearchPage({super.key, this.initialKeyword = ''});
  @override
  State<AggregateSearchPage> createState() => _AggregateSearchPageState();
}

class _AggregateSearchPageState extends State<AggregateSearchPage> {
  final _ctrl = TextEditingController();
  List<String> _history = [];
  // 站名 -> 结果（按到达顺序）
  final Map<String, List<(Site, Vod)>> _groups = {};
  bool _searching = false;
  bool _merged = false;
  int _done = 0;
  int _total = 0;
  int _skipped = 0;
  int _seq = 0;
  String _keyword = '';

  @override
  void initState() {
    super.initState();
    _ctrl.text = widget.initialKeyword;
    _loadHistory();
    if (widget.initialKeyword.trim().isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => _run(widget.initialKeyword),
      );
    }
  }

  @override
  void dispose() {
    _seq++;
    _ctrl.dispose();
    super.dispose();
  }

  Future<void> _loadHistory() async {
    final p = await SharedPreferences.getInstance();
    if (!mounted) return;
    setState(() => _history = p.getStringList('searchHistory') ?? []);
  }

  Future<void> _saveHistory(String wd) async {
    final list = [wd, ..._history.where((e) => e != wd)].take(20).toList();
    if (mounted) setState(() => _history = list);
    final p = await SharedPreferences.getInstance();
    await p.setStringList('searchHistory', list);
  }

  Future<void> _clearHistory() async {
    setState(() => _history = []);
    final p = await SharedPreferences.getInstance();
    await p.remove('searchHistory');
  }

  Future<void> _run(String raw) async {
    final wd = raw.trim();
    if (wd.isEmpty) return;
    _ctrl.text = wd;
    _saveHistory(wd);
    final seq = ++_seq;
    // 优选站点排前面，其余按站源顺序；无 api 的跳过
    final preferred = appState.tmdbConfig.preferredSites;
    final sites = appState.sites.where((x) => x.api.isNotEmpty).toList()
      ..sort((a, b) {
        final pa = preferred.indexOf(a.key);
        final pb = preferred.indexOf(b.key);
        if (pa >= 0 || pb >= 0) {
          return (pa < 0 ? 99 : pa).compareTo(pb < 0 ? 99 : pb);
        }
        return 0;
      });
    setState(() {
      _keyword = wd;
      _groups.clear();
      _searching = true;
      _done = 0;
      _skipped = 0;
      _total = sites.length;
    });
    var index = 0;
    Future<void> worker() async {
      while (true) {
        if (seq != _seq) return;
        final i = index++;
        if (i >= sites.length) return;
        final site = sites[i];
        try {
          final data = await Http.postJson('${site.apiBase}/search', {
            'wd': wd,
            'page': 1,
            'quick': true,
          }, timeout: const Duration(seconds: 12));
          if (seq != _seq) return;
          final list = (data is Map && data['list'] is List)
              ? (data['list'] as List)
                    .whereType<Map>()
                    .map((e) => Vod.fromJson(e.cast<String, dynamic>()))
                    .where((v) => v.name.isNotEmpty)
                    .take(30)
                    .toList()
              : <Vod>[];
          if (mounted && seq == _seq) {
            setState(() {
              _done++;
              if (list.isNotEmpty) {
                _groups[site.name] = [for (final v in list) (site, v)];
              }
            });
          }
        } catch (_) {
          // 失效源/超时自动跳过
          if (mounted && seq == _seq) {
            setState(() {
              _done++;
              _skipped++;
            });
          }
        }
      }
    }

    await Future.wait([for (var i = 0; i < 12; i++) worker()]);
    if (mounted && seq == _seq) setState(() => _searching = false);
  }

  int get _resultCount => _groups.values.fold(0, (a, g) => a + g.length);

  // 合并视图：同名+年份去重，保留多站来源
  List<(Vod, List<(Site, Vod)>)> get _mergedList {
    final map = <String, List<(Site, Vod)>>{};
    for (final g in _groups.values) {
      for (final item in g) {
        final key =
            '${item.$2.name.replaceAll(RegExp(r'\s+'), '')}|${item.$2.year}';
        map.putIfAbsent(key, () => []).add(item);
      }
    }
    final out = [for (final items in map.values) (items.first.$2, items)]
      ..sort((a, b) => b.$2.length.compareTo(a.$2.length));
    return out;
  }

  void _open(Site site, Vod vod) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => DetailPage(site: site, vod: vod),
      ),
    );
  }

  void _openMerged(List<(Site, Vod)> items) {
    if (items.length == 1) {
      _open(items.first.$1, items.first.$2);
      return;
    }
    showModalBottomSheet(
      context: context,
      builder: (ctx) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            const ListTile(title: Text('选择站源')),
            for (final item in items)
              ListTile(
                leading: const Icon(Icons.movie_outlined),
                title: Text(item.$1.name),
                subtitle: Text(
                  item.$2.remarks.isEmpty ? item.$2.name : item.$2.remarks,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                onTap: () {
                  Navigator.pop(ctx);
                  _open(item.$1, item.$2);
                },
              ),
          ],
        ),
      ),
    );
  }

  Widget _grid(List<Widget> children) => GridView.count(
    crossAxisCount: 4,
    childAspectRatio: 0.52,
    crossAxisSpacing: 8,
    mainAxisSpacing: 14,
    shrinkWrap: true,
    physics: const NeverScrollableScrollPhysics(),
    padding: const EdgeInsets.symmetric(horizontal: 12),
    children: children,
  );

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: TextField(
          controller: _ctrl,
          autofocus: widget.initialKeyword.isEmpty,
          textInputAction: TextInputAction.search,
          decoration: const InputDecoration(
            hintText: '聚合搜索全部站源',
            border: InputBorder.none,
          ),
          onSubmitted: _run,
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.search),
            onPressed: () => _run(_ctrl.text),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.only(bottom: 110),
        children: [
          if (_history.isNotEmpty && !_searching && _groups.isEmpty) ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 8, 4),
              child: Row(
                children: [
                  const Text(
                    '搜索历史',
                    style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold),
                  ),
                  const Spacer(),
                  TextButton(onPressed: _clearHistory, child: const Text('清空')),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Wrap(
                spacing: 8,
                runSpacing: 4,
                children: [
                  for (final h in _history)
                    ActionChip(label: Text(h), onPressed: () => _run(h)),
                ],
              ),
            ),
          ],
          if (_total > 0)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      _searching
                          ? '搜索「$_keyword」 $_done/$_total 站…'
                          : '「$_keyword」共 $_resultCount 条 · ${_groups.length} 个站'
                                '${_skipped > 0 ? ' · 跳过失效 $_skipped 站' : ''}',
                      style: const TextStyle(fontSize: 13, color: Colors.grey),
                    ),
                  ),
                  ChoiceChip(
                    label: const Text('按站'),
                    selected: !_merged,
                    onSelected: (_) => setState(() => _merged = false),
                  ),
                  const SizedBox(width: 6),
                  ChoiceChip(
                    label: const Text('合并'),
                    selected: _merged,
                    onSelected: (_) => setState(() => _merged = true),
                  ),
                ],
              ),
            ),
          if (_searching)
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 16, vertical: 4),
              child: LinearProgressIndicator(minHeight: 2),
            ),
          if (!_searching && _total > 0 && _groups.isEmpty)
            const Padding(
              padding: EdgeInsets.all(32),
              child: Center(child: Text('全部站源都没搜到，换个关键词试试')),
            ),
          if (_merged)
            _grid([
              for (final (vod, items) in _mergedList)
                PosterCard(
                  vod: Vod(
                    vod.id,
                    vod.name,
                    vod.pic,
                    items.length > 1
                        ? '${items.length} 个站 · ${vod.remarks}'
                        : vod.remarks,
                    vod.year,
                  ),
                  onTap: () => _openMerged(items),
                ),
            ])
          else
            for (final entry in _groups.entries) ...[
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 14, 16, 8),
                child: Text(
                  '${entry.key}（${entry.value.length}）',
                  style: const TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
              _grid([
                for (final (site, vod) in entry.value)
                  PosterCard(vod: vod, onTap: () => _open(site, vod)),
              ]),
            ],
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
              padding: const EdgeInsets.fromLTRB(12, 4, 12, 110),
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 4,
                childAspectRatio: 0.52,
                crossAxisSpacing: 8,
                mainAxisSpacing: 14,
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

// ---------------- 追剧日历 ----------------
class TrackingTab extends StatefulWidget {
  const TrackingTab({super.key});
  @override
  State<TrackingTab> createState() => _TrackingTabState();
}

class _TrackingTabState extends State<TrackingTab> {
  bool _checking = false;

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

  /// 检查更新：逐个拉详情比集数，TMDB 绑定的带下集播出日。
  Future<void> _checkUpdates() async {
    if (_checking) return;
    setState(() => _checking = true);
    var updated = 0;
    for (final item in appState.tracking) {
      try {
        final site = appState.sites
            .where((e) => e.key == item['siteKey'])
            .firstOrNull;
        if (site != null) {
          final data = await Http.postJson('${site.apiBase}/detail', {
            'id': [item['vodId']],
          });
          if (data is Map &&
              data['list'] is List &&
              (data['list'] as List).isNotEmpty) {
            final vod = ((data['list'] as List).first as Map)
                .cast<String, dynamic>();
            final groups = '${vod['vod_play_url'] ?? ''}'.split(r'$$$');
            var count = 0;
            for (final g in groups) {
              final n = g.split('#').where((e) => e.trim().isNotEmpty).length;
              if (n > count) count = n;
            }
            final old = (item['epCount'] as num?)?.toInt() ?? 0;
            if (count > old) {
              item['newEps'] = count - old;
              updated++;
            }
            item['epCount'] = count;
            item['remarks'] = '${vod['vod_remarks'] ?? item['remarks'] ?? ''}';
          }
        }
        final bound =
            appState.tmdbBindings['${item['siteKey']}|${item['vodId']}'];
        if (bound is Map &&
            bound['id'] != null &&
            appState.tmdbKey.isNotEmpty) {
          final detail = await TmdbApi.get('${bound['type']}/${bound['id']}');
          if (detail is Map) {
            final next = detail['next_episode_to_air'];
            if (next is Map) {
              item['nextAir'] = '${next['air_date'] ?? ''}';
              item['nextEp'] =
                  'S${next['season_number']}E${next['episode_number']}';
            } else {
              item['nextAir'] = '';
              item['nextEp'] = '';
            }
          }
        }
      } catch (_) {}
      item['lastCheck'] = DateTime.now().millisecondsSinceEpoch;
    }
    await appState.saveTracking();
    if (mounted) {
      setState(() => _checking = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(updated > 0 ? '$updated 部有新集更新' : '检查完成，暂无新集'),
          duration: const Duration(seconds: 2),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final items = appState.tracking;
    return Scaffold(
      appBar: AppBar(
        title: const Text('追剧日历'),
        actions: [
          IconButton(
            tooltip: '检查更新',
            icon: _checking
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.refresh),
            onPressed: items.isEmpty ? null : _checkUpdates,
          ),
        ],
      ),
      body: items.isEmpty
          ? const Center(
              child: Padding(
                padding: EdgeInsets.all(32),
                child: Text(
                  '还没追剧\n详情页点右上角日历图标一键添加',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: Colors.grey, height: 1.6),
                ),
              ),
            )
          : ListView.builder(
              padding: const EdgeInsets.fromLTRB(12, 12, 12, 110),
              itemCount: items.length,
              itemBuilder: (_, i) {
                final it = items[i];
                final newEps = (it['newEps'] as num?)?.toInt() ?? 0;
                return Container(
                  margin: const EdgeInsets.only(bottom: 10),
                  decoration: glassDeco(radius: 16),
                  child: ListTile(
                    leading: ClipRRect(
                      borderRadius: BorderRadius.circular(8),
                      child: Image.network(
                        '${it['pic'] ?? ''}',
                        width: 46,
                        height: 64,
                        fit: BoxFit.cover,
                        cacheWidth: 185,
                        errorBuilder: (_, _, _) => const SizedBox(
                          width: 46,
                          height: 64,
                          child: Icon(Icons.movie_outlined),
                        ),
                      ),
                    ),
                    title: Text(
                      '${it['name'] ?? ''}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: Text(
                      [
                        '${it['siteName'] ?? ''}',
                        '共 ${it['epCount'] ?? 0} 集',
                        if ('${it['remarks'] ?? ''}'.isNotEmpty)
                          '${it['remarks']}',
                        if ('${it['nextAir'] ?? ''}'.isNotEmpty)
                          '下集 ${it['nextEp']} · ${it['nextAir']}',
                      ].join(' · '),
                      style: const TextStyle(fontSize: 12),
                    ),
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (newEps > 0)
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 7,
                              vertical: 3,
                            ),
                            decoration: BoxDecoration(
                              color: Colors.red,
                              borderRadius: BorderRadius.circular(10),
                            ),
                            child: Text(
                              '+$newEps 新集',
                              style: const TextStyle(
                                fontSize: 11,
                                color: Colors.white,
                              ),
                            ),
                          ),
                        IconButton(
                          icon: const Icon(Icons.delete_outline, size: 20),
                          onPressed: () async {
                            await appState.toggleTracking(it);
                          },
                        ),
                      ],
                    ),
                    onTap: () async {
                      final site = appState.sites
                          .where((e) => e.key == it['siteKey'])
                          .firstOrNull;
                      if (site == null) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(content: Text('当前订阅里没有这个站源，切换订阅后再打开')),
                        );
                        return;
                      }
                      it['newEps'] = 0;
                      await appState.saveTracking();
                      if (!context.mounted) return;
                      Navigator.of(context).push(
                        MaterialPageRoute(
                          builder: (_) => DetailPage(
                            site: site,
                            vod: Vod(
                              '${it['vodId']}',
                              '${it['name'] ?? ''}',
                              '${it['pic'] ?? ''}',
                              '${it['remarks'] ?? ''}',
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                );
              },
            ),
    );
  }
}

class LibraryTab extends StatefulWidget {
  const LibraryTab({super.key});
  @override
  State<LibraryTab> createState() => _LibraryTabState();
}

class _LibraryTabState extends State<LibraryTab> {
  int _tab = 0; // 0 历史 1 收藏 2 下载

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

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(msg), duration: const Duration(seconds: 2)),
    );
  }

  Future<void> _recover(Map<String, dynamic> it) async {
    _toast('原站源已失效，正在其他站源找回「${it['name']}」…');
    final found = await appState.recoverAcrossSources(it);
    if (!mounted) return;
    if (found == null) {
      _toast('其他站源也没找到「${it['name']}」');
      return;
    }
    _toast('已找回，迁移到「${found.$1.name}」，进度保留');
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => DetailPage(site: found.$1, vod: found.$2),
      ),
    );
  }

  void _open(Map<String, dynamic> it) {
    final site = appState.sites
        .where((x) => x.key == it['siteKey'])
        .firstOrNull;
    if (site == null) {
      // 站源被删/订阅切换后条目失效：自动跨源找回
      _recover(it);
      return;
    }
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => DetailPage(
          site: site,
          vod: Vod('${it['vodId']}', '${it['name']}', '${it['pic']}', ''),
        ),
      ),
    );
  }

  Widget _historyRow(Map<String, dynamic> it) {
    return InkWell(
      onTap: () => _open(it),
      onLongPress: () => _recover(it),
      borderRadius: BorderRadius.circular(12),
      child: Container(
        margin: const EdgeInsets.fromLTRB(12, 0, 12, 10),
        padding: const EdgeInsets.all(10),
        decoration: glassDeco(radius: 16),
        child: Row(
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: '${it['pic']}'.isEmpty
                  ? Container(
                      width: 54,
                      height: 76,
                      color: Colors.grey.shade800,
                      child: const Icon(Icons.movie),
                    )
                  : Image.network(
                      '${it['pic']}',
                      width: 54,
                      height: 76,
                      fit: BoxFit.cover,
                      cacheWidth: 720,
                      errorBuilder: (_, _, _) => Container(
                        width: 54,
                        height: 76,
                        color: Colors.grey.shade800,
                      ),
                    ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '${it['name']}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '${it['epName'] ?? ''}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 12, color: Colors.grey),
                  ),
                  const SizedBox(height: 8),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(3),
                    child: LinearProgressIndicator(
                      value: ((it['progress'] as num?)?.toDouble() ?? 0).clamp(
                        0,
                        1,
                      ),
                      minHeight: 3,
                      backgroundColor: Colors.white12,
                      color: const Color(0xFF2F7CF6),
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    '${it['siteName'] ?? ''}',
                    style: const TextStyle(
                      fontSize: 11,
                      color: Color(0xFF5EA2FF),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    const tabs = ['播放历史', '我的收藏', '下载'];
    return Scaffold(
      body: SafeArea(
        bottom: false,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 8, 14, 10),
              child: Row(
                children: [
                  for (var i = 0; i < tabs.length; i++)
                    InkWell(
                      onTap: () => setState(() => _tab = i),
                      child: Container(
                        margin: const EdgeInsets.only(right: 22),
                        padding: const EdgeInsets.only(bottom: 6),
                        decoration: BoxDecoration(
                          border: Border(
                            bottom: BorderSide(
                              color: _tab == i
                                  ? const Color(0xFF2F7CF6)
                                  : Colors.transparent,
                              width: 2,
                            ),
                          ),
                        ),
                        child: Text(
                          tabs[i],
                          style: TextStyle(
                            fontSize: 15,
                            fontWeight: _tab == i
                                ? FontWeight.w600
                                : FontWeight.normal,
                            color: _tab == i
                                ? const Color(0xFF5EA2FF)
                                : Colors.white70,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
            Expanded(
              child: _tab == 2
                  ? const Center(
                      child: Text(
                        '下载功能第二阶段',
                        style: TextStyle(color: Colors.grey),
                      ),
                    )
                  : _tab == 0
                  ? appState.history.isEmpty
                        ? const Center(
                            child: Text(
                              '暂无播放历史',
                              style: TextStyle(color: Colors.grey),
                            ),
                          )
                        : ListView(
                            padding: const EdgeInsets.only(top: 4, bottom: 110),
                            children: [
                              for (final it in appState.history)
                                _historyRow(it),
                            ],
                          )
                  : appState.favorites.isEmpty
                  ? const Center(
                      child: Text('暂无收藏', style: TextStyle(color: Colors.grey)),
                    )
                  : GridView.builder(
                      padding: const EdgeInsets.fromLTRB(12, 4, 12, 110),
                      gridDelegate:
                          const SliverGridDelegateWithFixedCrossAxisCount(
                            crossAxisCount: 4,
                            childAspectRatio: 0.52,
                            crossAxisSpacing: 8,
                            mainAxisSpacing: 14,
                          ),
                      itemCount: appState.favorites.length,
                      itemBuilder: (_, i) {
                        final it = appState.favorites[i];
                        return PosterCard(
                          vod: Vod(
                            '${it['vodId']}',
                            '${it['name']}',
                            '${it['pic']}',
                            '${it['siteName'] ?? ''}',
                          ),
                          onTap: () => _open(it),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

// ---------------- 设置 ----------------
// ---------------- 网盘推送 ----------------
/// 从分享文本里提取链接和提取码，识别平台。
(String, String) extractShareLink(String text) {
  final m = RegExp(r'https?://[^\s<>"）)]+').firstMatch(text);
  var link = (m?.group(0) ?? text.trim()).replaceAll(RegExp(r'[，。；]+$'), '');
  final pwd = RegExp(r'(?:提取码|密码|pwd)[：:\s]*([A-Za-z0-9]{4})')
      .firstMatch(text)
      ?.group(1);
  if (pwd != null && !link.contains('pwd=')) {
    link += '${link.contains('?') ? '&' : '?'}pwd=$pwd';
  }
  String platform = '链接';
  const rules = {
    'pan.quark.cn': '夸克网盘',
    'drive.uc.cn': 'UC网盘',
    'pan.baidu.com': '百度网盘',
    '115.com': '115网盘',
    'alipan.com': '阿里云盘',
    'aliyundrive.com': '阿里云盘',
    'cloud.189.cn': '天翼云盘',
    '123pan': '123云盘',
    'xunlei.com': '迅雷云盘',
    'guangyapan': '光鸭云盘',
    'drive.google.com': 'Google Drive',
  };
  for (final e in rules.entries) {
    if (link.contains(e.key)) platform = e.value;
  }
  if (RegExp(r'\.(m3u8|mp4|mkv|mov|flv|ts)(\?|$)').hasMatch(link)) {
    platform = '直链';
  }
  return (link, platform);
}

class PushPage extends StatefulWidget {
  const PushPage({super.key});
  @override
  State<PushPage> createState() => _PushPageState();
}

class _PushPageState extends State<PushPage> {
  final _ctrl = TextEditingController();
  String _status = '';
  bool _busy = false;
  List<Map<String, dynamic>> _recent = [];
  List<Vod> _hot = [];
  Site? _douban;

  @override
  void initState() {
    super.initState();
    _loadRecent();
    _loadHot();
  }

  /// 豆瓣形态：上方热门推荐（包里「荐」豆瓣站），点海报进详情搜盘播放。
  Future<void> _loadHot() async {
    for (final site in appState.sites) {
      if (site.key.contains('douban') || site.name.contains('豆瓣')) {
        _douban = site;
        break;
      }
    }
    final d = _douban;
    if (d == null) return;
    try {
      await Http.postJson('${d.apiBase}/init', {});
    } catch (_) {}
    try {
      var home = await Http.postJson('${d.apiBase}/home', {});
      var list = _parseHot(home);
      if (list.isEmpty &&
          home is Map &&
          home['class'] is List &&
          (home['class'] as List).isNotEmpty) {
        final first = (home['class'] as List).first;
        if (first is Map) {
          final data = await Http.postJson('${d.apiBase}/category', {
            'id': '${first['type_id'] ?? ''}',
            'page': 1,
            'filter': true,
            'filters': <String, String>{},
            'extend': <String, String>{},
          });
          list = _parseHot(data);
        }
      }
      if (mounted) setState(() => _hot = list.take(18).toList());
    } catch (_) {}
  }

  List<Vod> _parseHot(dynamic data) {
    if (data is Map && data['list'] is List) {
      return (data['list'] as List)
          .whereType<Map>()
          .map((e) => Vod.fromJson(e.cast<String, dynamic>()))
          .where((v) => v.id.isNotEmpty)
          .toList();
    }
    return [];
  }

  Future<void> _loadRecent() async {
    final p = await SharedPreferences.getInstance();
    final s = p.getString('pushRecent') ?? '[]';
    try {
      _recent = (jsonDecode(s) as List)
          .whereType<Map>()
          .map((e) => e.cast<String, dynamic>())
          .toList();
    } catch (_) {}
    if (mounted) setState(() {});
  }

  Future<void> _saveRecent(String link, String platform) async {
    _recent.removeWhere((e) => e['link'] == link);
    _recent.insert(0, {
      'link': link,
      'platform': platform,
      'time': DateTime.now().millisecondsSinceEpoch,
    });
    if (_recent.length > 30) _recent = _recent.sublist(0, 30);
    final p = await SharedPreferences.getInstance();
    await p.setString('pushRecent', jsonEncode(_recent));
    if (mounted) setState(() {});
  }

  Future<void> _paste() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    if (data?.text != null && data!.text!.isNotEmpty) {
      _ctrl.text = data.text!;
      setState(() => _status = '');
    } else {
      setState(() => _status = '剪贴板是空的');
    }
  }

  Future<void> _submit([String? preset]) async {
    final raw = (preset ?? _ctrl.text).trim();
    if (raw.isEmpty) {
      setState(() => _status = '先粘贴网盘分享链接');
      return;
    }
    final (link, platform) = extractShareLink(raw);
    if (!link.startsWith('http')) {
      setState(() => _status = '没识别到链接，检查粘贴内容');
      return;
    }
    await _saveRecent(link, platform);
    if (!mounted) return;
    // 直链直接播
    if (platform == '直链') {
      Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => PlayerPage(
            title: '直链播放',
            url: link,
            headers: const {},
            qualities: [('原画', link)],
          ),
        ),
      );
      return;
    }
    // 网盘分享走包里的「推」推送站解析
    Site? push;
    for (final s in appState.sites) {
      if (s.key.contains('push') || s.name.contains('推送')) {
        push = s;
        break;
      }
    }
    if (push == null) {
      setState(() => _status = '源包里没有推送站，先在设置里重新加载源');
      return;
    }
    setState(() {
      _busy = true;
      _status = '正在解析 $platform 链接…';
    });
    try {
      await Http.postJson('${push.apiBase}/init', {});
    } catch (_) {}
    if (!mounted) return;
    setState(() {
      _busy = false;
      _status = '';
    });
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) =>
            DetailPage(site: push!, vod: Vod(link, '$platform 推送', '', '')),
      ),
    );
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final preview = _ctrl.text.trim().isEmpty
        ? ''
        : extractShareLink(_ctrl.text).$2;
    return Scaffold(
      appBar: AppBar(title: const Text('网盘推送')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 110),
        children: [
          const Text(
            '粘贴夸克 / UC / 百度 / 115 / 阿里等网盘分享链接，'
            '或 m3u8/mp4 直链，解析后直接播放。带提取码的分享文本整段粘贴即可。',
            style: TextStyle(color: Colors.grey, fontSize: 13),
          ),
          const SizedBox(height: 14),
          TextField(
            controller: _ctrl,
            maxLines: 4,
            style: const TextStyle(fontSize: 13),
            onChanged: (_) => setState(() {}),
            decoration: InputDecoration(
              hintText: 'https://pan.quark.cn/s/xxxx 提取码：abcd',
              border: const OutlineInputBorder(),
              suffixIcon: IconButton(
                icon: const Icon(Icons.content_paste),
                tooltip: '粘贴',
                onPressed: _paste,
              ),
            ),
          ),
          if (preview.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                '识别为：$preview',
                style: const TextStyle(color: Color(0xFF5EA2FF), fontSize: 13),
              ),
            ),
          const SizedBox(height: 14),
          FilledButton.icon(
            onPressed: _busy ? null : () => _submit(),
            icon: const Icon(Icons.play_arrow),
            label: Text(_busy ? '解析中…' : '解析并播放'),
          ),
          if (_status.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: Text(
                _status,
                style: const TextStyle(color: Colors.orangeAccent),
              ),
            ),
          if (_hot.isNotEmpty) ...[
            const Padding(
              padding: EdgeInsets.fromLTRB(0, 24, 0, 8),
              child: Text(
                '豆瓣热门推荐',
                style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold),
              ),
            ),
            GridView.builder(
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 4,
                mainAxisSpacing: 14,
                crossAxisSpacing: 8,
                childAspectRatio: 0.58,
              ),
              itemCount: _hot.length,
              itemBuilder: (_, i) {
                final v = _hot[i];
                return InkWell(
                  onTap: () {
                    if (_douban == null) return;
                    Navigator.of(context).push(
                      MaterialPageRoute(
                        builder: (_) => DetailPage(site: _douban!, vod: v),
                      ),
                    );
                  },
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(8),
                          child: v.pic.isEmpty
                              ? Container(color: const Color(0xFF22222A))
                              : Image.network(
                                  v.pic,
                                  fit: BoxFit.cover,
                                  cacheWidth: 720,
                                  width: double.infinity,
                                  errorBuilder: (_, __, ___) =>
                                      Container(color: const Color(0xFF22222A)),
                                ),
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        v.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 12),
                      ),
                      if (v.remarks.isNotEmpty)
                        Text(
                          v.remarks,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 11,
                            color: Colors.grey,
                          ),
                        ),
                    ],
                  ),
                );
              },
            ),
          ],
          if (_recent.isNotEmpty) ...[
            const Padding(
              padding: EdgeInsets.fromLTRB(0, 24, 0, 8),
              child: Text(
                '最近推送',
                style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold),
              ),
            ),
            for (final r in _recent)
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(
                  Icons.cloud_outlined,
                  color: Color(0xFF5EA2FF),
                ),
                title: Text(
                  '${r['platform']}',
                  style: const TextStyle(fontSize: 14),
                ),
                subtitle: Text(
                  '${r['link']}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 12, color: Colors.grey),
                ),
                onTap: () => _submit('${r['link']}'),
              ),
          ],
        ],
      ),
    );
  }
}
