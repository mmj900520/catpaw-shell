part of 'main.dart';

// ============================================================
// 原生设置（按 UZ 设置页结构重做）
// 与源包完全解耦：壳子只管订阅地址切换，源包内部配置
// 不进设置页、不改源包任何东西，避免乱码/源包不正常。
// ============================================================

// ---------- cfg 读写 ----------
bool cfgBool(String k, bool def) {
  final v = appState.cfg[k];
  return v is bool ? v : def;
}

int cfgInt(String k, int def) {
  final v = appState.cfg[k];
  return v is num ? v.toInt() : def;
}

double cfgNum(String k, double def) {
  final v = appState.cfg[k];
  return v is num ? v.toDouble() : def;
}

String cfgStr(String k, String def) {
  final v = appState.cfg[k];
  return v is String ? v : def;
}

Future<void> setCfg(String k, dynamic v) async {
  appState.cfg[k] = v;
  await appState.saveCfg();
}

List<String> tabOrderIds() {
  const all = ['home', 'tmdb', 'calendar', 'library', 'live', 'settings'];
  final saved = (appState.cfg['tabOrder'] as List? ?? [])
      .map((e) => '$e')
      .where(all.contains)
      .toList();
  for (final id in all) {
    if (!saved.contains(id)) saved.add(id);
  }
  return saved;
}

const Map<String, String> kTabNames = {
  'home': '首页',
  'tmdb': 'TMDB',
  'calendar': '追剧日历',
  'library': '媒体库',
  'live': '直播',
  'settings': '设置',
};

String fmtTime(int ms) {
  if (ms <= 0) return '未更新';
  final t = DateTime.fromMillisecondsSinceEpoch(ms);
  String two(int n) => n.toString().padLeft(2, '0');
  return '上次更新 ${t.year}-${two(t.month)}-${two(t.day)} ${two(t.hour)}:${two(t.minute)}';
}

void toast(BuildContext context, String msg) {
  ScaffoldMessenger.of(context).showSnackBar(
    SnackBar(content: Text(msg), duration: const Duration(seconds: 2)),
  );
}

// ---------- 通用组件 ----------
Widget setGroupLabel(String t) => Padding(
  padding: const EdgeInsets.fromLTRB(16, 10, 16, 5),
  child: Align(
    alignment: Alignment.centerLeft,
    child: Text(t, style: const TextStyle(fontSize: 12, color: Colors.grey)),
  ),
);

Widget setCard(List<Widget> children) => Container(
  margin: const EdgeInsets.fromLTRB(12, 0, 12, 4),
  decoration: glassDeco(radius: 16),
  child: Column(children: children),
);

Widget setDivider() => const Divider(height: 1, indent: 56);

Widget setRow(
  IconData icon,
  String title,
  String sub,
  VoidCallback? onTap, {
  Color? titleColor,
}) {
  return ListTile(
    dense: true,
    visualDensity: const VisualDensity(horizontal: 0, vertical: -2),
    contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 1),
    minLeadingWidth: 28,
    leading: Icon(icon, color: const Color(0xFF5EA2FF), size: 20),
    title: Text(title, style: TextStyle(fontSize: 15, color: titleColor)),
    subtitle: sub.isEmpty
        ? null
        : Text(sub, style: const TextStyle(fontSize: 12, color: Colors.grey)),
    trailing: const Icon(Icons.chevron_right, color: Colors.white38),
    onTap: onTap,
  );
}

Widget setSwitch(
  String title,
  String sub,
  bool value,
  ValueChanged<bool> onChanged,
) {
  return SwitchListTile(
    dense: true,
    visualDensity: const VisualDensity(horizontal: 0, vertical: -2),
    contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 1),
    title: Text(title, style: const TextStyle(fontSize: 15)),
    subtitle: sub.isEmpty
        ? null
        : Text(sub, style: const TextStyle(fontSize: 12, color: Colors.grey)),
    value: value,
    onChanged: (v) {
      if (cfgBool('haptic', true)) HapticFeedback.selectionClick();
      onChanged(v);
    },
  );
}

Widget setSlider(
  String title,
  double value,
  double min,
  double max,
  String label,
  ValueChanged<double> onChanged,
) {
  return Padding(
    padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(child: Text(title, style: const TextStyle(fontSize: 14))),
            Text(
              label,
              style: const TextStyle(fontSize: 13, color: Colors.grey),
            ),
          ],
        ),
        Slider(value: value, min: min, max: max, onChanged: onChanged),
      ],
    ),
  );
}

void pushPage(BuildContext context, Widget page) {
  Navigator.of(context).push(MaterialPageRoute(builder: (_) => page));
}

Future<String?> askText(
  BuildContext context,
  String title, {
  String initial = '',
  String hint = '',
  bool obscure = false,
}) async {
  final ctrl = TextEditingController(text: initial);
  final result = await showDialog<String>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(title),
      content: TextField(
        controller: ctrl,
        obscureText: obscure,
        autofocus: true,
        decoration: InputDecoration(hintText: hint),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
          child: const Text('确定'),
        ),
      ],
    ),
  );
  ctrl.dispose();
  return result;
}

Future<bool> askConfirm(BuildContext context, String title, String body) async {
  final r = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(title),
      content: Text(body),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx, false),
          child: const Text('取消'),
        ),
        FilledButton(
          style: FilledButton.styleFrom(backgroundColor: Colors.redAccent),
          onPressed: () => Navigator.pop(ctx, true),
          child: const Text('确定'),
        ),
      ],
    ),
  );
  return r == true;
}

// ============================================================
// 设置首页
// ============================================================
class SettingsTab extends StatefulWidget {
  const SettingsTab({super.key});
  @override
  State<SettingsTab> createState() => _SettingsTabState();
}

class _SettingsTabState extends State<SettingsTab> {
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

  @override
  Widget build(BuildContext context) {
    final activeSub = appState.subscriptions.firstWhere(
      (e) => e['active'] == true,
      orElse: () => const {},
    );
    return Scaffold(
      body: SafeArea(
        bottom: false,
        child: ListView(
          padding: const EdgeInsets.only(top: 8, bottom: 110),
          children: [
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 4, 16, 2),
              child: Text(
                '设置',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 6, 16, 4),
              child: Text(
                appState.status,
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 12, color: Colors.grey),
              ),
            ),
            setGroupLabel('数据'),
            setCard([
              setRow(
                Icons.rss_feed,
                '订阅管理',
                activeSub.isEmpty
                    ? '点开添加订阅'
                    : '当前 ${activeSub['name']} · 共 ${appState.subscriptions.length} 个，可切换',
                () => pushPage(context, const SubscriptionsPage()),
              ),
              setDivider(),
              setRow(
                Icons.live_tv_outlined,
                '直播',
                '直播源与全局 EPG、屏蔽分类 · ${appState.liveSources.length} 个源',
                () => pushPage(context, const LiveSettingsPage()),
              ),
              setDivider(),
              setRow(
                Icons.subtitles_outlined,
                '弹幕服务',
                cfgBool('danmakuEnabled', false)
                    ? '已启用 · ${cfgStr('danmakuSource', '订阅自带')}'
                    : '配置 API 地址与访问 Token',
                () => pushPage(context, const DanmakuPage()),
              ),
              setDivider(),
              setRow(
                Icons.dns_outlined,
                '媒体服务器',
                '管理 Emby、Jellyfin 账号 · ${appState.mediaServers.length} 个',
                () => pushPage(context, const MediaServersPage()),
              ),
              setDivider(),
              setRow(
                Icons.movie_outlined,
                'TMDB 配置',
                appState.tmdbConfig.enabled
                    ? '已启用 · ${appState.tmdbConfig.categories.where((c) => c['enabled'] == true).length} 个分类'
                    : '已关闭',
                () => pushPage(context, const TmdbSettingsPage()),
              ),
              setDivider(),
              setRow(
                Icons.cloud_sync_outlined,
                'WebDAV 同步',
                cfgStr('webdavServer', '').isEmpty
                    ? '多端数据同步（可选）'
                    : '已配置 · ${cfgStr('webdavServer', '')}',
                () => pushPage(context, const WebDavPage()),
              ),
              setDivider(),
              setRow(
                Icons.backup_outlined,
                '备份与恢复',
                '打包为 zip 文件，跨设备恢复',
                () => pushPage(context, const BackupPage()),
              ),
              setDivider(),
              setRow(
                Icons.cleaning_services_outlined,
                '数据清理',
                '选择性清理缓存与用户数据',
                () => showDataCleanup(context),
              ),
              setDivider(),
              setRow(Icons.restart_alt, '重置应用', '清空全部数据并恢复默认', () async {
                if (await askConfirm(
                  context,
                  '重置应用',
                  '将清空订阅、直播源、历史、收藏和全部设置，恢复默认。确定？',
                )) {
                  await resetApp();
                  if (context.mounted) toast(context, '已重置，正在重新加载源');
                }
              }, titleColor: Colors.redAccent),
            ]),
            setGroupLabel('偏好'),
            setCard([
              setRow(
                Icons.home_outlined,
                '主页页面',
                '配置主页展示的页面及顺序',
                () => pushPage(context, const TabOrderPage()),
              ),
              setDivider(),
              setRow(
                Icons.play_circle_outline,
                '播放器',
                'MPV 内核、画面与显示、字幕、倍速',
                () => pushPage(context, const PlayerPrefsPage()),
              ),
              setDivider(),
              setRow(
                Icons.translate_outlined,
                'AI 实时翻译',
                cfgBool('aiTranslateEnabled', false)
                    ? '已开启 · ${cfgStr('aiModel', 'deepseek-chat')}'
                    : (cfgStr('aiKey', '').isEmpty ? '未填写 Key' : '已填写 Key，未开启'),
                () => pushPage(context, const AiTranslatePage()),
              ),
              setDivider(),
              setRow(
                Icons.language,
                '语言',
                cfgStr('language', '简体中文'),
                () => pushPage(context, const LanguagePage()),
              ),
              setDivider(),
              setRow(
                Icons.palette_outlined,
                '主题设置',
                '配色、字体、应用字体大小',
                () => pushPage(context, const ThemePage()),
              ),
              setDivider(),
              setRow(
                Icons.toggle_on_outlined,
                '功能设置',
                '行为偏好与开关',
                () => pushPage(context, const FeaturePage()),
              ),
              setDivider(),
              setRow(
                Icons.password,
                '锁密码',
                cfgStr('lockHash', '').isEmpty ? '未设置' : '已设置',
                () => pushPage(context, const LockPasswordPage()),
              ),
            ]),
            setGroupLabel('工具'),
            setCard([
              setRow(
                Icons.cloud_upload_outlined,
                '网盘推送',
                '粘贴分享链接解析播放',
                () => pushPage(context, const PushPage()),
              ),
              setDivider(),
              setRow(
                Icons.travel_explore,
                '网页视频嗅探',
                '自动嗅探网页中的视频资源',
                () => pushPage(context, const SnifferPage()),
              ),
            ]),
            setGroupLabel('开发者'),
            setCard([
              setRow(
                Icons.article_outlined,
                '运行日志',
                '实时日志：服务 / 请求 / Node / 播放 / Dart 错误',
                () => pushPage(context, const LogPage()),
              ),
              setDivider(),
              setRow(
                Icons.bug_report_outlined,
                'catpaw 调试',
                '启动与管理 catpaw 实例、服务状态',
                () => pushPage(context, const DebugPage()),
              ),
            ]),
            const Padding(
              padding: EdgeInsets.only(top: 14),
              child: Text(
                '小蛋 v0.4 · MPV 0.42',
                textAlign: TextAlign.center,
                style: TextStyle(color: Colors.grey, fontSize: 12),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ============================================================
// 订阅管理
// ============================================================
class SubscriptionsPage extends StatefulWidget {
  const SubscriptionsPage({super.key});
  @override
  State<SubscriptionsPage> createState() => _SubscriptionsPageState();
}

class _SubscriptionsPageState extends State<SubscriptionsPage> {
  Future<void> _save() =>
      appState.saveNamedList('subscriptions', appState.subscriptions);

  Future<void> _activate(Map<String, dynamic> sub) async {
    for (final e in appState.subscriptions) {
      e['active'] = identical(e, sub);
    }
    await _save();
    appState.sourceUrl = '${sub['url']}';
    setState(() {});
    await appState.loadSource();
    if (mounted) {
      setState(() {});
      toast(
        context,
        appState.status.startsWith('就绪')
            ? '已切换到「${sub['name']}」· ${appState.sites.length} 个站源'
            : '切换未完成：${appState.status}',
      );
    }
  }

  Future<void> _addOrEdit([Map<String, dynamic>? sub]) async {
    final nameCtrl = TextEditingController(text: '${sub?['name'] ?? ''}');
    final urlCtrl = TextEditingController(text: '${sub?['url'] ?? ''}');
    var activateAfter = sub == null;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(sub == null ? '添加订阅' : '编辑订阅'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: nameCtrl,
              decoration: const InputDecoration(labelText: '名称'),
            ),
            TextField(
              controller: urlCtrl,
              decoration: const InputDecoration(
                labelText: '网络地址（index.js.md5）',
                hintText: 'https://…/index.js.md5',
              ),
              keyboardType: TextInputType.url,
              autocorrect: false,
            ),
            if (sub == null)
              StatefulBuilder(
                builder: (ctx, setLocal) => CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('添加后立即激活切换'),
                  value: activateAfter,
                  onChanged: (v) => setLocal(() => activateAfter = v ?? false),
                ),
              ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    final url = urlCtrl.text.trim();
    if (!url.startsWith('http')) {
      if (mounted) toast(context, '地址要以 http 开头');
      return;
    }
    if (appState.subscriptions.any((e) => e['url'] == url && e != sub)) {
      if (mounted) toast(context, '这个地址已经添加过了');
      return;
    }
    Map<String, dynamic>? added;
    if (sub == null) {
      added = {
        'name': nameCtrl.text.trim().isEmpty
            ? '订阅 ${appState.subscriptions.length + 1}'
            : nameCtrl.text.trim(),
        'url': url,
        'updated': 0,
        'active': false,
      };
      appState.subscriptions.add(added);
    } else {
      sub['name'] = nameCtrl.text.trim().isEmpty
          ? '${sub['name']}'
          : nameCtrl.text.trim();
      sub['url'] = url;
    }
    await _save();
    if (mounted) setState(() {});
    if (added != null && activateAfter) {
      await _activate(added);
      return;
    }
    // 改的是当前激活订阅的地址：直接按新地址重载。
    if (sub != null && sub['active'] == true) {
      appState.sourceUrl = url;
      await appState.loadSource();
      if (mounted) setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('订阅管理'),
        actions: [
          IconButton(
            icon: const Icon(Icons.add),
            onPressed: () => _addOrEdit(),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(12, 12, 12, 40),
        children: [
          for (final sub in appState.subscriptions)
            GestureDetector(
              onTap: appState.busy ? null : () => _activate(sub),
              child: Container(
                margin: const EdgeInsets.only(bottom: 10),
                padding: const EdgeInsets.fromLTRB(14, 12, 10, 12),
                decoration: BoxDecoration(
                  color: shellSurface(),
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(
                    color: sub['active'] == true
                        ? const Color(0xFF2F7CF6)
                        : Colors.transparent,
                    width: 1.4,
                  ),
                ),
                child: Row(
                  children: [
                    Container(
                      width: 38,
                      height: 38,
                      decoration: BoxDecoration(
                        color: sub['active'] == true
                            ? const Color(0xFF2F7CF6)
                            : const Color(0xFF2A2A2E),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: const Icon(Icons.rss_feed, size: 20),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '${sub['name']}',
                            style: const TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          Text(
                            '网络地址：${sub['url']}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 11,
                              color: Colors.grey,
                            ),
                          ),
                          Text(
                            fmtTime((sub['updated'] as num? ?? 0).toInt()),
                            style: const TextStyle(
                              fontSize: 11,
                              color: Colors.grey,
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (sub['active'] == true)
                      Padding(
                        padding: const EdgeInsets.only(right: 2),
                        child: Text(
                          appState.busy ? '更新中' : '已激活',
                          style: const TextStyle(
                            fontSize: 13,
                            color: Color(0xFF2F7CF6),
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    IconButton(
                      icon: const Icon(Icons.edit_outlined, size: 20),
                      onPressed: () => _addOrEdit(sub),
                    ),
                    IconButton(
                      icon: const Icon(
                        Icons.delete_outline,
                        size: 20,
                        color: Colors.redAccent,
                      ),
                      onPressed: () async {
                        if (sub['active'] == true) {
                          toast(context, '当前激活的订阅不能删，先激活别的');
                          return;
                        }
                        final ok = await showDialog<bool>(
                          context: context,
                          builder: (ctx) => AlertDialog(
                            title: const Text('删除订阅'),
                            content: Text('确定删除「${sub['name']}」？'),
                            actions: [
                              TextButton(
                                onPressed: () => Navigator.pop(ctx, false),
                                child: const Text('取消'),
                              ),
                              FilledButton(
                                onPressed: () => Navigator.pop(ctx, true),
                                child: const Text('删除'),
                              ),
                            ],
                          ),
                        );
                        if (ok != true) return;
                        appState.subscriptions.remove(sub);
                        await _save();
                        setState(() {});
                      },
                    ),
                  ],
                ),
              ),
            ),
          Padding(
            padding: const EdgeInsets.only(top: 4, bottom: 10),
            child: FilledButton.icon(
              onPressed: () => _addOrEdit(),
              icon: const Icon(Icons.add),
              label: const Text('添加订阅'),
            ),
          ),
          const Padding(
            padding: EdgeInsets.only(top: 6),
            child: Text(
              '可以添加多个订阅源，点一条即激活切换并重新加载站源；已激活的再点一次是检查更新。每个订阅的源包单独缓存，切回不用重下。',
              style: TextStyle(fontSize: 12, color: Colors.grey),
            ),
          ),
        ],
      ),
    );
  }
}

// ============================================================
// 直播：源管理 + EPG + 屏蔽分类；直播页签真实播放
// ============================================================
class LiveChannel {
  final String name;
  final String group;
  final String url;
  final String logo;
  final String tvgId;
  LiveChannel(this.name, this.group, this.url, this.logo, this.tvgId);
}

List<LiveChannel> parseM3u(String text) {
  final out = <LiveChannel>[];
  String name = '', group = '未分类', logo = '', tvgId = '';
  for (final raw in text.split('\n')) {
    final line = raw.trim();
    if (line.startsWith('#EXTINF')) {
      name = line.contains(',') ? line.split(',').last.trim() : '';
      group =
          RegExp(r'group-title="([^"]*)"').firstMatch(line)?.group(1) ?? '未分类';
      logo = RegExp(r'tvg-logo="([^"]*)"').firstMatch(line)?.group(1) ?? '';
      tvgId = RegExp(r'tvg-id="([^"]*)"').firstMatch(line)?.group(1) ?? '';
      if (tvgId.isEmpty) {
        tvgId =
            RegExp(r'tvg-name="([^"]*)"').firstMatch(line)?.group(1) ?? name;
      }
    } else if (line.startsWith('http')) {
      out.add(
        LiveChannel(name.isEmpty ? '频道' : name, group, line, logo, tvgId),
      );
      name = '';
    }
  }
  return out;
}

Future<List<LiveChannel>> fetchLiveChannels(Map<String, dynamic> src) async {
  final bytes = await Http.getBytes(
    '${src['url']}',
    timeout: const Duration(seconds: 30),
  );
  return parseM3u(utf8.decode(bytes, allowMalformed: true));
}

class LiveSettingsPage extends StatefulWidget {
  const LiveSettingsPage({super.key});
  @override
  State<LiveSettingsPage> createState() => _LiveSettingsPageState();
}

class _LiveSettingsPageState extends State<LiveSettingsPage> {
  final _epgCtrl = TextEditingController();
  final Map<String, int> _counts = {};

  @override
  void initState() {
    super.initState();
    _epgCtrl.text = cfgStr('epgUrl', '');
    _refreshCounts();
  }

  @override
  void dispose() {
    _epgCtrl.dispose();
    super.dispose();
  }

  Future<void> _refreshCounts() async {
    for (final src in appState.liveSources) {
      try {
        final ch = await fetchLiveChannels(src);
        _counts['${src['url']}'] = ch.length;
        src['channels'] = ch.length;
      } catch (_) {
        _counts['${src['url']}'] = -1;
      }
      if (mounted) setState(() {});
    }
    await appState.saveNamedList('liveSources', appState.liveSources);
  }

  Future<void> _add() async {
    final nameCtrl = TextEditingController();
    final urlCtrl = TextEditingController();
    final noteCtrl = TextEditingController();
    final uaCtrl = TextEditingController(text: 'okhttp');
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('添加直播源'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: nameCtrl,
                decoration: const InputDecoration(
                  labelText: '名称',
                  hintText: '如：我的直播源',
                ),
              ),
              TextField(
                controller: urlCtrl,
                decoration: const InputDecoration(
                  labelText: '源地址',
                  hintText: 'https://example.com/playlist.m3u',
                ),
                keyboardType: TextInputType.url,
              ),
              TextField(
                controller: noteCtrl,
                decoration: const InputDecoration(
                  labelText: '备注',
                  hintText: '选填，便于区分来源或用途',
                ),
              ),
              TextField(
                controller: uaCtrl,
                decoration: const InputDecoration(labelText: 'User-Agent'),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('验证并保存'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    final url = urlCtrl.text.trim();
    if (!url.startsWith('http')) {
      if (mounted) toast(context, '地址要以 http 开头');
      return;
    }
    final src = <String, dynamic>{
      'name': nameCtrl.text.trim().isEmpty ? '直播源' : nameCtrl.text.trim(),
      'url': url,
      'note': noteCtrl.text.trim(),
      'ua': uaCtrl.text.trim(),
      'enabled': true,
      'channels': 0,
    };
    try {
      final ch = await fetchLiveChannels(src);
      src['channels'] = ch.length;
      if (mounted) toast(context, '验证通过：${ch.length} 个频道');
    } catch (e) {
      if (mounted) toast(context, '拉取失败，仍保存：$e');
    }
    appState.liveSources.add(src);
    await appState.saveNamedList('liveSources', appState.liveSources);
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final blocked = cfgStr('blockedLiveCats', '');
    return Scaffold(
      appBar: AppBar(title: const Text('直播设置')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(12, 12, 12, 40),
        children: [
          for (final src in appState.liveSources)
            Container(
              margin: const EdgeInsets.only(bottom: 10),
              decoration: glassDeco(radius: 16),
              child: ListTile(
                leading: const Icon(
                  Icons.live_tv_outlined,
                  color: Color(0xFF5EA2FF),
                ),
                title: Text('${src['name']}'),
                subtitle: Text(
                  _counts['${src['url']}'] == -1
                      ? '拉取失败 · ${src['url']}'
                      : '频道：${src['channels'] ?? _counts['${src['url']}'] ?? '…'} ch',
                  style: const TextStyle(fontSize: 12, color: Colors.grey),
                ),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Switch(
                      value: src['enabled'] != false,
                      onChanged: (v) async {
                        src['enabled'] = v;
                        await appState.saveNamedList(
                          'liveSources',
                          appState.liveSources,
                        );
                        setState(() {});
                      },
                    ),
                    IconButton(
                      icon: const Icon(Icons.delete_outline, size: 20),
                      onPressed: () async {
                        appState.liveSources.remove(src);
                        await appState.saveNamedList(
                          'liveSources',
                          appState.liveSources,
                        );
                        setState(() {});
                      },
                    ),
                  ],
                ),
              ),
            ),
          OutlinedButton.icon(
            onPressed: _add,
            icon: const Icon(Icons.add),
            label: const Text('添加直播源'),
          ),
          setGroupLabel('全局 EPG 地址'),
          setCard([
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
              child: const Text(
                '拉取失败时回退到此地址；支持 M3U 与 TXT 格式按顺序均可',
                style: TextStyle(fontSize: 12, color: Colors.grey),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
              child: Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _epgCtrl,
                      style: const TextStyle(fontSize: 13),
                      decoration: const InputDecoration(
                        hintText: 'https://epg.example.com/epg.xml.gz',
                        border: OutlineInputBorder(),
                        isDense: true,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: () async {
                      await setCfg('epgUrl', _epgCtrl.text.trim());
                      if (context.mounted) toast(context, 'EPG 地址已保存');
                    },
                    child: const Text('保存'),
                  ),
                ],
              ),
            ),
          ]),
          setGroupLabel('屏蔽分类'),
          setCard([
            setRow(
              Icons.block,
              '屏蔽分类',
              blocked.isEmpty ? '未屏蔽任何分类' : '已屏蔽：$blocked',
              () async {
                final v = await askText(
                  context,
                  '屏蔽分类（逗号分隔）',
                  initial: blocked,
                  hint: '如：购物,广告',
                );
                if (v != null) {
                  await setCfg('blockedLiveCats', v);
                  setState(() {});
                }
              },
            ),
          ]),
        ],
      ),
    );
  }
}

class LiveTab extends StatefulWidget {
  const LiveTab({super.key});
  @override
  State<LiveTab> createState() => _LiveTabState();
}

class _LiveTabState extends State<LiveTab> {
  List<LiveChannel> _channels = [];
  Map<String, String> _epgNow = {};
  String _group = '全部';
  bool _loading = false;
  String _error = '';

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = '';
    });
    final blocked = cfgStr(
      'blockedLiveCats',
      '',
    ).split(RegExp(r'[,，]')).map((e) => e.trim()).toSet();
    final all = <LiveChannel>[];
    var failed = 0;
    for (final src in appState.liveSources) {
      if (src['enabled'] == false) continue;
      try {
        all.addAll(await fetchLiveChannels(src));
      } catch (_) {
        failed++;
      }
    }
    _channels = all.where((c) => !blocked.contains(c.group)).toList();
    if (appState.liveSources.isEmpty) {
      _error = '还没添加直播源\n到「设置 → 直播」添加 m3u 源';
    } else if (_channels.isEmpty) {
      _error = '没有可用频道${failed > 0 ? '（$failed 个源拉取失败）' : ''}';
    }
    if (mounted) {
      setState(() => _loading = false);
    }
    _loadEpg();
  }

  Future<void> _loadEpg() async {
    final url = cfgStr('epgUrl', '');
    if (url.isEmpty) return;
    try {
      var bytes = await Http.getBytes(
        url,
        timeout: const Duration(seconds: 30),
      );
      if (url.endsWith('.gz')) bytes = gzip.decode(bytes);
      final xml = utf8.decode(bytes, allowMalformed: true);
      final now = DateTime.now();
      String key(DateTime t) =>
          '${t.year}${t.month.toString().padLeft(2, '0')}${t.day.toString().padLeft(2, '0')}${t.hour.toString().padLeft(2, '0')}${t.minute.toString().padLeft(2, '0')}';
      final nowKey = key(now);
      final map = <String, String>{};
      for (final m in RegExp(
        r'<programme start="(\d{12})[^"]*" stop="(\d{12})[^"]*" channel="([^"]*)">.*?<title[^>]*>([^<]*)</title>',
        dotAll: true,
      ).allMatches(xml)) {
        if (m.group(1)!.compareTo(nowKey) <= 0 &&
            m.group(2)!.compareTo(nowKey) > 0) {
          map[m.group(3)!] = m.group(4)!;
        }
      }
      if (mounted) setState(() => _epgNow = map);
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    final groups = ['全部', ..._channels.map((c) => c.group).toSet()];
    final shown = _group == '全部'
        ? _channels
        : _channels.where((c) => c.group == _group).toList();
    return Scaffold(
      appBar: AppBar(
        title: const Text('直播'),
        actions: [
          IconButton(icon: const Icon(Icons.refresh), onPressed: _load),
        ],
      ),
      body: Column(
        children: [
          if (groups.length > 1)
            SizedBox(
              height: 44,
              child: ListView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 12),
                children: [
                  for (final g in groups)
                    Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: ChoiceChip(
                        label: Text(g),
                        selected: _group == g,
                        onSelected: (_) => setState(() => _group = g),
                      ),
                    ),
                ],
              ),
            ),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : _error.isNotEmpty
                ? Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          _error,
                          textAlign: TextAlign.center,
                          style: const TextStyle(color: Colors.grey),
                        ),
                        const SizedBox(height: 12),
                        FilledButton(onPressed: _load, child: const Text('重试')),
                      ],
                    ),
                  )
                : ListView.builder(
                    padding: const EdgeInsets.only(bottom: 110),
                    itemCount: shown.length,
                    itemBuilder: (_, i) {
                      final c = shown[i];
                      final now = _epgNow[c.tvgId] ?? _epgNow[c.name] ?? '';
                      return ListTile(
                        leading: c.logo.isEmpty
                            ? const Icon(Icons.live_tv_outlined)
                            : Image.network(
                                c.logo,
                                width: 40,
                                height: 40,
                                cacheWidth: 120,
                                errorBuilder: (_, __, ___) =>
                                    const Icon(Icons.live_tv_outlined),
                              ),
                        title: Text(c.name),
                        subtitle: Text(
                          now.isEmpty ? c.group : '${c.group} · $now',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 12,
                            color: Colors.grey,
                          ),
                        ),
                        onTap: () => pushPage(
                          context,
                          PlayerPage(
                            title: c.name,
                            url: c.url,
                            headers: const {},
                            qualities: [('直播', c.url)],
                          ),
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

// ============================================================
// 弹幕服务（配置页+存储，播放接入后续）
// ============================================================
class DanmakuPage extends StatefulWidget {
  const DanmakuPage({super.key});
  @override
  State<DanmakuPage> createState() => _DanmakuPageState();
}

class _DanmakuPageState extends State<DanmakuPage> {
  Future<void> _set(String k, dynamic v) async {
    await setCfg(k, v);
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final source = cfgStr('danmakuSource', '订阅自带');
    return Scaffold(
      appBar: AppBar(title: const Text('弹幕服务')),
      body: ListView(
        padding: const EdgeInsets.only(top: 12, bottom: 40),
        children: [
          setCard([
            setSwitch(
              '启用弹幕',
              '播放时显示弹幕（播放接入后续版本）',
              cfgBool('danmakuEnabled', false),
              (v) => _set('danmakuEnabled', v),
            ),
            setDivider(),
            setSwitch(
              '优先使用视频返回弹幕数据',
              '站源自带弹幕时优先用站源的',
              cfgBool('danmakuPreferSource', true),
              (v) => _set('danmakuPreferSource', v),
            ),
          ]),
          setGroupLabel('弹幕来源'),
          setCard([
            for (final s in ['订阅自带', '自定义 API', '本地弹幕'])
              RadioListTile<String>(
                title: Text(s),
                value: s,
                groupValue: source,
                onChanged: (v) => _set('danmakuSource', v),
              ),
            if (source == '自定义 API') ...[
              setDivider(),
              setRow(
                Icons.link,
                'API 地址',
                cfgStr('danmakuApi', '').isEmpty
                    ? '未填写'
                    : cfgStr('danmakuApi', ''),
                () async {
                  final v = await askText(
                    context,
                    '弹幕 API 地址',
                    initial: cfgStr('danmakuApi', ''),
                    hint: 'https://…',
                  );
                  if (v != null) _set('danmakuApi', v);
                },
              ),
              setDivider(),
              setRow(
                Icons.key_outlined,
                '访问 Token',
                cfgStr('danmakuToken', '').isEmpty ? '未填写' : '已填写',
                () async {
                  final v = await askText(context, '访问 Token', obscure: true);
                  if (v != null) _set('danmakuToken', v);
                },
              ),
            ],
          ]),
          setGroupLabel('显示'),
          setCard([
            setSwitch(
              '显示顶部弹幕',
              '',
              cfgBool('danmakuTop', true),
              (v) => _set('danmakuTop', v),
            ),
            setDivider(),
            setSwitch(
              '显示底部弹幕',
              '',
              cfgBool('danmakuBottom', true),
              (v) => _set('danmakuBottom', v),
            ),
            setDivider(),
            setRow(
              Icons.block,
              '屏蔽词',
              cfgStr('danmakuBlockWords', '').isEmpty
                  ? '未设置'
                  : cfgStr('danmakuBlockWords', ''),
              () async {
                final v = await askText(
                  context,
                  '屏蔽词（逗号分隔）',
                  initial: cfgStr('danmakuBlockWords', ''),
                );
                if (v != null) _set('danmakuBlockWords', v);
              },
            ),
          ]),
          setGroupLabel('样式'),
          setCard([
            setSlider(
              '字号',
              cfgNum('danmakuFontSize', 16),
              10,
              28,
              cfgNum('danmakuFontSize', 16).round().toString(),
              (v) => _set('danmakuFontSize', v),
            ),
            setSlider(
              '行间距',
              cfgNum('danmakuLineGap', 1.6),
              1,
              3,
              cfgNum('danmakuLineGap', 1.6).toStringAsFixed(1),
              (v) => _set('danmakuLineGap', v),
            ),
            setSlider(
              '透明度',
              cfgNum('danmakuOpacity', 1.0),
              0.2,
              1,
              cfgNum('danmakuOpacity', 1.0).toStringAsFixed(2),
              (v) => _set('danmakuOpacity', v),
            ),
            setSlider(
              '显示区域',
              cfgNum('danmakuArea', 1.0),
              0.25,
              1,
              '${(cfgNum('danmakuArea', 1.0) * 100).round()}%',
              (v) => _set('danmakuArea', v),
            ),
            setSlider(
              '滚动速度',
              cfgNum('danmakuSpeed', 1.0),
              0.5,
              2,
              '${cfgNum('danmakuSpeed', 1.0).toStringAsFixed(1)}x',
              (v) => _set('danmakuSpeed', v),
            ),
            setSlider(
              '描边',
              cfgNum('danmakuStroke', 1.0),
              0,
              3,
              cfgNum('danmakuStroke', 1.0).toStringAsFixed(1),
              (v) => _set('danmakuStroke', v),
            ),
            setSlider(
              '延迟（秒）',
              cfgNum('danmakuDelay', 0),
              -10,
              10,
              cfgNum('danmakuDelay', 0).toStringAsFixed(0),
              (v) => _set('danmakuDelay', v),
            ),
          ]),
        ],
      ),
    );
  }
}

// ============================================================
// 媒体服务器（账号管理+连通测试，片库浏览后续）
// ============================================================
class MediaServersPage extends StatefulWidget {
  const MediaServersPage({super.key});
  @override
  State<MediaServersPage> createState() => _MediaServersPageState();
}

class _MediaServersPageState extends State<MediaServersPage> {
  Future<void> _save() =>
      appState.saveNamedList('mediaServers', appState.mediaServers);

  Future<String> _test(Map<String, dynamic> s) async {
    final base = '${s['server']}'.replaceAll(RegExp(r'/$'), '');
    final path = s['type'] == 'Emby'
        ? '/emby/System/Info/Public'
        : '/System/Info/Public';
    try {
      final data = await Http.getJson(
        '$base$path',
        timeout: const Duration(seconds: 15),
      );
      if (data is Map) {
        return '连通：${data['ServerName'] ?? ''} ${data['Version'] ?? ''}';
      }
      return '连通';
    } catch (e) {
      return '失败：$e';
    }
  }

  Future<void> _add() async {
    var type = 'Emby';
    final serverCtrl = TextEditingController();
    final userCtrl = TextEditingController();
    final passCtrl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setD) => AlertDialog(
          title: const Text('添加媒体服务器'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                SegmentedButton<String>(
                  segments: const [
                    ButtonSegment(value: 'Emby', label: Text('Emby')),
                    ButtonSegment(value: 'Jellyfin', label: Text('Jellyfin')),
                  ],
                  selected: {type},
                  onSelectionChanged: (v) => setD(() => type = v.first),
                ),
                TextField(
                  controller: serverCtrl,
                  decoration: const InputDecoration(
                    labelText: '服务器地址',
                    hintText: 'http://192.168.1.10:8096',
                  ),
                  keyboardType: TextInputType.url,
                ),
                TextField(
                  controller: userCtrl,
                  decoration: const InputDecoration(labelText: '账号'),
                ),
                TextField(
                  controller: passCtrl,
                  obscureText: true,
                  decoration: const InputDecoration(labelText: '密码'),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('保存'),
            ),
          ],
        ),
      ),
    );
    if (ok != true) return;
    if (!serverCtrl.text.trim().startsWith('http')) {
      if (mounted) toast(context, '服务器地址要以 http 开头');
      return;
    }
    appState.mediaServers.add({
      'type': type,
      'server': serverCtrl.text.trim(),
      'user': userCtrl.text.trim(),
      'pass': passCtrl.text,
    });
    await _save();
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('媒体服务器'),
        actions: [IconButton(icon: const Icon(Icons.add), onPressed: _add)],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(12, 12, 12, 40),
        children: [
          if (appState.mediaServers.isEmpty)
            const Padding(
              padding: EdgeInsets.all(24),
              child: Text(
                '还没有媒体服务器，点右上角添加 Emby / Jellyfin。',
                style: TextStyle(color: Colors.grey),
              ),
            ),
          for (final s in appState.mediaServers)
            Container(
              margin: const EdgeInsets.only(bottom: 10),
              decoration: glassDeco(radius: 16),
              child: ListTile(
                leading: const Icon(
                  Icons.dns_outlined,
                  color: Color(0xFF5EA2FF),
                ),
                title: Text('${s['type']} · ${s['server']}'),
                subtitle: Text(
                  '账号：${s['user']}',
                  style: const TextStyle(fontSize: 12, color: Colors.grey),
                ),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    TextButton(
                      onPressed: () async {
                        toast(context, '测试中…');
                        final r = await _test(s);
                        if (context.mounted) toast(context, r);
                      },
                      child: const Text('测试'),
                    ),
                    IconButton(
                      icon: const Icon(Icons.delete_outline, size: 20),
                      onPressed: () async {
                        appState.mediaServers.remove(s);
                        await _save();
                        setState(() {});
                      },
                    ),
                  ],
                ),
              ),
            ),
          const Text(
            '片库浏览后续版本接入；当前可管理账号并测试连通。',
            style: TextStyle(fontSize: 12, color: Colors.grey),
          ),
        ],
      ),
    );
  }
}

// ============================================================
// WebDAV 同步（备份 JSON 上传/下载，真实可用）
// ============================================================
Future<void> webdavRequest(
  String method,
  String url,
  String user,
  String pass, {
  List<int>? body,
}) async {
  final client = HttpClient();
  try {
    final req = await client.openUrl(method, Uri.parse(url));
    req.headers.set(
      'Authorization',
      'Basic ${base64Encode(utf8.encode('$user:$pass'))}',
    );
    if (body != null) {
      req.headers.contentType = ContentType.json;
      req.add(body);
    }
    final resp = await req.close().timeout(const Duration(seconds: 30));
    await resp.drain<void>();
    if (resp.statusCode >= 400) {
      throw HttpException('WebDAV $method HTTP ${resp.statusCode}');
    }
  } finally {
    client.close(force: true);
  }
}

Future<List<int>> webdavGet(String url, String user, String pass) async {
  final client = HttpClient();
  try {
    final req = await client.getUrl(Uri.parse(url));
    req.headers.set(
      'Authorization',
      'Basic ${base64Encode(utf8.encode('$user:$pass'))}',
    );
    final resp = await req.close().timeout(const Duration(seconds: 30));
    if (resp.statusCode != 200) {
      throw HttpException('WebDAV GET HTTP ${resp.statusCode}');
    }
    final chunks = <int>[];
    await for (final c in resp) {
      chunks.addAll(c);
    }
    return chunks;
  } finally {
    client.close(force: true);
  }
}

class WebDavPage extends StatefulWidget {
  const WebDavPage({super.key});
  @override
  State<WebDavPage> createState() => _WebDavPageState();
}

class _WebDavPageState extends State<WebDavPage> {
  final _server = TextEditingController();
  final _user = TextEditingController();
  final _pass = TextEditingController();
  final _path = TextEditingController();
  bool _busy = false;
  String _status = '';

  @override
  void initState() {
    super.initState();
    _server.text = cfgStr('webdavServer', 'https://dav.jianguoyun.com/dav/');
    _user.text = cfgStr('webdavUser', '');
    _pass.text = cfgStr('webdavPass', '');
    _path.text = cfgStr('webdavPath', '/xiaodan-backup.json');
  }

  @override
  void dispose() {
    _server.dispose();
    _user.dispose();
    _pass.dispose();
    _path.dispose();
    super.dispose();
  }

  String get _url {
    var base = _server.text.trim();
    if (!base.endsWith('/')) base += '/';
    var path = _path.text.trim();
    if (path.startsWith('/')) path = path.substring(1);
    return '$base$path';
  }

  Future<void> _saveCfg() async {
    appState.cfg['webdavServer'] = _server.text.trim();
    appState.cfg['webdavUser'] = _user.text.trim();
    appState.cfg['webdavPass'] = _pass.text;
    appState.cfg['webdavPath'] = _path.text.trim();
    await appState.saveCfg();
  }

  Future<void> _run(String label, Future<void> Function() fn) async {
    setState(() {
      _busy = true;
      _status = '$label…';
    });
    try {
      await _saveCfg();
      await fn();
      if (mounted) setState(() => _status = '$label成功');
    } catch (e) {
      if (mounted) setState(() => _status = '$label失败：$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    Widget field(
      TextEditingController c,
      String label, {
      bool obscure = false,
    }) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 6, 16, 6),
        child: TextField(
          controller: c,
          obscureText: obscure,
          style: const TextStyle(fontSize: 13),
          decoration: InputDecoration(
            labelText: label,
            border: const OutlineInputBorder(),
            isDense: true,
          ),
        ),
      );
    }

    return Scaffold(
      appBar: AppBar(title: const Text('WebDAV 同步')),
      body: ListView(
        padding: const EdgeInsets.only(top: 12, bottom: 40),
        children: [
          setCard([
            field(_server, '服务器地址'),
            field(_user, '账号'),
            field(_pass, '应用密码', obscure: true),
            field(_path, '云端路径'),
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 4, 16, 12),
              child: Text(
                '坚果云用应用密码（App 里 设置→第三方应用管理 生成），不要用登录密码。同步内容是壳子设置/订阅/直播源/历史收藏。',
                style: TextStyle(fontSize: 12, color: Colors.grey),
              ),
            ),
          ]),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 12, 12, 0),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                OutlinedButton(
                  onPressed: _busy
                      ? null
                      : () => _run(
                          '测试连接',
                          () => webdavRequest(
                            'PROPFIND',
                            _server.text.trim(),
                            _user.text.trim(),
                            _pass.text,
                          ),
                        ),
                  child: const Text('测试连接'),
                ),
                const SizedBox(height: 8),
                FilledButton(
                  onPressed: _busy
                      ? null
                      : () => _run('上传同步', () async {
                          final data = await buildBackupJson();
                          await webdavRequest(
                            'PUT',
                            _url,
                            _user.text.trim(),
                            _pass.text,
                            body: utf8.encode(jsonEncode(data)),
                          );
                        }),
                  child: const Text('上传同步'),
                ),
                const SizedBox(height: 8),
                OutlinedButton(
                  onPressed: _busy
                      ? null
                      : () => _run('下载恢复', () async {
                          final bytes = await webdavGet(
                            _url,
                            _user.text.trim(),
                            _pass.text,
                          );
                          final data = (jsonDecode(utf8.decode(bytes)) as Map)
                              .cast<String, dynamic>();
                          await applyBackupJson(data);
                        }),
                  child: const Text('下载恢复'),
                ),
                if (_status.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: Text(
                      _status,
                      style: const TextStyle(color: Colors.orangeAccent),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

// ============================================================
// 备份与恢复（zip 导出到文件 App 可见目录 / 导入）
// ============================================================
Future<Map<String, dynamic>> buildBackupJson() async {
  final cfg = Map<String, dynamic>.from(appState.cfg)
    ..remove('lockHash')
    ..remove('webdavPass')
    ..remove('danmakuToken')
    ..remove('aiKey')
    ..remove('assrtToken');
  return {
    'app': 'xiaodan-shell',
    'version': 1,
    'time': DateTime.now().millisecondsSinceEpoch,
    'sourceUrl': appState.sourceUrl,
    'playerPref': appState.playerPref,
    'cfg': cfg,
    'subscriptions': appState.subscriptions,
    'liveSources': appState.liveSources,
    'mediaServers': appState.mediaServers
        .map((e) => Map<String, dynamic>.from(e)..remove('pass'))
        .toList(),
    'history': appState.history,
    'favorites': appState.favorites,
    'tmdbConfig': appState.tmdbConfig.toJson(),
  };
}

Future<void> applyBackupJson(Map<String, dynamic> data) async {
  List<Map<String, dynamic>> listOf(String k) => ((data[k] as List?) ?? [])
      .whereType<Map>()
      .map((e) => e.cast<String, dynamic>())
      .toList();
  if (data['cfg'] is Map) {
    final keepLock = appState.cfg['lockHash'];
    final keepPass = appState.cfg['webdavPass'];
    final keepAiKey = appState.cfg['aiKey'];
    final keepAssrt = appState.cfg['assrtToken'];
    appState.cfg = (data['cfg'] as Map).cast<String, dynamic>();
    if (keepLock != null) appState.cfg['lockHash'] = keepLock;
    if (keepPass != null) appState.cfg['webdavPass'] = keepPass;
    if (keepAiKey != null) appState.cfg['aiKey'] = keepAiKey;
    if (keepAssrt != null) appState.cfg['assrtToken'] = keepAssrt;
    await appState.saveCfg();
  }
  appState.subscriptions = listOf('subscriptions');
  appState.liveSources = listOf('liveSources');
  appState.mediaServers = listOf('mediaServers');
  appState.history = listOf('history');
  appState.favorites = listOf('favorites');
  if (data['sourceUrl'] is String) appState.sourceUrl = data['sourceUrl'];
  appState.playerPref = 'mpv'; // WebView 内核已去除，备份不恢复
  if (data['tmdbConfig'] is Map) {
    appState.tmdbConfig = TmdbConfig.fromJson(
      (data['tmdbConfig'] as Map).cast<String, dynamic>(),
    );
    await appState.saveTmdbConfig();
  }
  await appState.saveNamedList('subscriptions', appState.subscriptions);
  await appState.saveNamedList('liveSources', appState.liveSources);
  await appState.saveNamedList('mediaServers', appState.mediaServers);
  await appState.savePref('history', jsonEncode(appState.history));
  await appState.savePref('favorites', jsonEncode(appState.favorites));
  await appState.savePref('sourceUrl', appState.sourceUrl);
  await appState.savePref('playerPref', appState.playerPref);
  appState.log('已应用备份恢复');
  appState.touch();
}

// 最小 ZIP（store）写入 + 读取（store/deflate），无第三方依赖
int _crc32(List<int> data) {
  var crc = 0xFFFFFFFF;
  for (final b in data) {
    crc ^= b;
    for (var i = 0; i < 8; i++) {
      crc = (crc >> 1) ^ (0xEDB88320 & -(crc & 1));
    }
  }
  return crc ^ 0xFFFFFFFF;
}

List<int> zipStore(Map<String, List<int>> files) {
  final out = <int>[];
  final central = <int>[];
  void u16(List<int> l, int v) {
    l.add(v & 0xFF);
    l.add((v >> 8) & 0xFF);
  }

  void u32(List<int> l, int v) {
    for (var i = 0; i < 4; i++) {
      l.add((v >> (8 * i)) & 0xFF);
    }
  }

  for (final e in files.entries) {
    final name = utf8.encode(e.key);
    final crc = _crc32(e.value);
    final offset = out.length;
    u32(out, 0x04034b50);
    u16(out, 20);
    u16(out, 0x0800); // UTF-8
    u16(out, 0); // store
    u16(out, 0);
    u16(out, 0);
    u32(out, crc);
    u32(out, e.value.length);
    u32(out, e.value.length);
    u16(out, name.length);
    u16(out, 0);
    out.addAll(name);
    out.addAll(e.value);
    u32(central, 0x02014b50);
    u16(central, 20);
    u16(central, 20);
    u16(central, 0x0800);
    u16(central, 0);
    u16(central, 0);
    u16(central, 0);
    u32(central, crc);
    u32(central, e.value.length);
    u32(central, e.value.length);
    u16(central, name.length);
    u16(central, 0);
    u16(central, 0);
    u16(central, 0);
    u16(central, 0);
    u32(central, 0);
    u32(central, offset);
    central.addAll(name);
  }
  final centralOffset = out.length;
  out.addAll(central);
  u32(out, 0x06054b50);
  u16(out, 0);
  u16(out, 0);
  u16(out, files.length);
  u16(out, files.length);
  u32(out, central.length);
  u32(out, centralOffset);
  u16(out, 0);
  return out;
}

Map<String, List<int>> unzipRead(List<int> bytes) {
  final out = <String, List<int>>{};
  int u16(int o) => bytes[o] | (bytes[o + 1] << 8);
  int u32(int o) =>
      bytes[o] |
      (bytes[o + 1] << 8) |
      (bytes[o + 2] << 16) |
      (bytes[o + 3] << 24);
  var i = 0;
  while (i + 30 <= bytes.length && u32(i) == 0x04034b50) {
    final method = u16(i + 8);
    final compSize = u32(i + 18);
    final nameLen = u16(i + 26);
    final extraLen = u16(i + 28);
    final name = utf8.decode(bytes.sublist(i + 30, i + 30 + nameLen));
    final dataStart = i + 30 + nameLen + extraLen;
    final comp = bytes.sublist(dataStart, dataStart + compSize);
    if (method == 0) {
      out[name] = comp;
    } else if (method == 8) {
      out[name] = ZLibDecoder(raw: true).convert(comp);
    }
    i = dataStart + compSize;
  }
  return out;
}

class BackupPage extends StatefulWidget {
  const BackupPage({super.key});
  @override
  State<BackupPage> createState() => _BackupPageState();
}

class _BackupPageState extends State<BackupPage> {
  List<File> _files = [];
  String _status = '';

  @override
  void initState() {
    super.initState();
    _scan();
  }

  Future<Directory> _docs() => getApplicationDocumentsDirectory();

  Future<void> _scan() async {
    final docs = await _docs();
    final list = <File>[];
    await for (final e in docs.list()) {
      if (e is File && e.path.endsWith('.zip')) list.add(e);
    }
    list.sort((a, b) => b.path.compareTo(a.path));
    if (mounted) setState(() => _files = list);
  }

  Future<void> _export() async {
    final data = await buildBackupJson();
    final zip = zipStore({'backup.json': utf8.encode(jsonEncode(data))});
    final docs = await _docs();
    final t = DateTime.now();
    String two(int n) => n.toString().padLeft(2, '0');
    final name =
        'xiaodan-backup-${t.year}${two(t.month)}${two(t.day)}-${two(t.hour)}${two(t.minute)}.zip';
    final f = File('${docs.path}/$name');
    await f.writeAsBytes(zip, flush: true);
    setState(
      () => _status =
          '已导出 $name（${zip.length} 字节）\n在「文件」App → 小蛋 里能看到，可 AirDrop/存网盘',
    );
    await _scan();
  }

  Future<void> _import(File f) async {
    try {
      final files = unzipRead(await f.readAsBytes());
      final jsonBytes = files['backup.json'];
      if (jsonBytes == null) throw const FormatException('zip 里没有 backup.json');
      final data = (jsonDecode(utf8.decode(jsonBytes)) as Map)
          .cast<String, dynamic>();
      await applyBackupJson(data);
      setState(() => _status = '恢复成功：${f.path.split('/').last}');
    } catch (e) {
      setState(() => _status = '恢复失败：$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('备份与恢复')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(12, 12, 12, 40),
        children: [
          FilledButton.icon(
            onPressed: _export,
            icon: const Icon(Icons.archive_outlined),
            label: const Text('导出备份 zip'),
          ),
          const Padding(
            padding: EdgeInsets.fromLTRB(4, 10, 4, 16),
            child: Text(
              '包含订阅、直播源、媒体服务器（不含密码）、TMDB 配置、历史收藏和全部原生设置；不含锁密码、WebDAV 密码、TMDB Key 和网盘 Cookie。把 zip 放回「文件」App 的小蛋目录即可导入。',
              style: TextStyle(fontSize: 12, color: Colors.grey),
            ),
          ),
          if (_status.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: Text(
                _status,
                style: const TextStyle(color: Colors.orangeAccent),
              ),
            ),
          setGroupLabel('可导入的备份'),
          if (_files.isEmpty)
            const Padding(
              padding: EdgeInsets.all(12),
              child: Text(
                '目录里还没有 zip 备份',
                style: TextStyle(color: Colors.grey),
              ),
            ),
          for (final f in _files)
            ListTile(
              leading: const Icon(Icons.folder_zip_outlined),
              title: Text(f.path.split('/').last),
              trailing: TextButton(
                onPressed: () async {
                  if (await askConfirm(
                    context,
                    '恢复备份',
                    '将覆盖当前设置/订阅/历史收藏，确定？',
                  )) {
                    await _import(f);
                  }
                },
                child: const Text('恢复'),
              ),
            ),
        ],
      ),
    );
  }
}

// ============================================================
// 数据清理 + 重置
// ============================================================
Future<void> showDataCleanup(BuildContext context) async {
  final items = <String, String>{
    'image': '图片缓存',
    'tmdb': 'TMDB 缓存',
    'temp': '临时文件',
    'sync': '同步缓存',
    'log': '日志',
    'history': '播放历史',
    'favorites': '收藏',
    'tmdbMatch': 'TMDB 匹配',
    'poster': '片头片尾记录',
    'catpawData': 'catpaw 实例数据（网盘登录等，慎清）',
    'settings': '应用设置（恢复默认偏好）',
  };
  final checked = <String>{};
  final ok = await showModalBottomSheet<bool>(
    context: context,
    isScrollControlled: true,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setD) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                '数据清理',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
              ),
              const Text(
                '勾选要清理的项目，点击底部按钮执行。',
                style: TextStyle(fontSize: 12, color: Colors.grey),
              ),
              CheckboxListTile(
                title: const Text('全选'),
                value: checked.length == items.length,
                onChanged: (v) => setD(() {
                  checked.clear();
                  if (v == true) checked.addAll(items.keys);
                }),
              ),
              Flexible(
                child: ListView(
                  shrinkWrap: true,
                  children: [
                    for (final e in items.entries)
                      CheckboxListTile(
                        title: Text(e.value),
                        value: checked.contains(e.key),
                        onChanged: (v) => setD(() {
                          if (v == true) {
                            checked.add(e.key);
                          } else {
                            checked.remove(e.key);
                          }
                        }),
                      ),
                  ],
                ),
              ),
              SizedBox(
                width: double.infinity,
                child: FilledButton(
                  style: FilledButton.styleFrom(
                    backgroundColor: const Color(0xFF8A5A5A),
                  ),
                  onPressed: checked.isEmpty
                      ? null
                      : () => Navigator.pop(ctx, true),
                  child: const Text('清理选中项'),
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );
  if (ok != true || !context.mounted) return;
  final done = await runDataCleanup(checked);
  if (context.mounted) toast(context, '已清理：$done');
}

Future<String> runDataCleanup(Set<String> checked) async {
  final done = <String>[];
  final docs = await getApplicationDocumentsDirectory();
  final tmp = await getTemporaryDirectory();
  Future<void> wipeDir(Directory d) async {
    if (!await d.exists()) return;
    await for (final e in d.list()) {
      try {
        await e.delete(recursive: true);
      } catch (_) {}
    }
  }

  if (checked.contains('image')) {
    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();
    done.add('图片缓存');
  }
  if (checked.contains('tmdb') || checked.contains('tmdbMatch')) {
    TmdbApi.clearCache();
    done.add('TMDB 缓存');
  }
  if (checked.contains('temp')) {
    await wipeDir(tmp);
    done.add('临时文件');
  }
  if (checked.contains('sync')) {
    await wipeDir(Directory('${docs.path}/sync-cache'));
    done.add('同步缓存');
  }
  if (checked.contains('log')) {
    AppLog.clear();
    done.add('日志');
  }
  if (checked.contains('history')) {
    appState.history = [];
    await appState.savePref('history', '[]');
    done.add('播放历史');
  }
  if (checked.contains('favorites')) {
    appState.favorites = [];
    await appState.savePref('favorites', '[]');
    done.add('收藏');
  }
  if (checked.contains('poster')) {
    final p = await SharedPreferences.getInstance();
    for (final k in p.getKeys().where((k) => k.startsWith('skipIntro:'))) {
      await p.remove(k);
    }
    done.add('片头片尾记录');
  }
  if (checked.contains('catpawData')) {
    await wipeDir(Directory('${docs.path}/catpaw/data'));
    done.add('catpaw 实例数据');
  }
  if (checked.contains('settings')) {
    appState.cfg = {};
    await appState.saveCfg();
    done.add('应用设置');
  }
  appState.log('数据清理：${done.join('、')}');
  appState.touch();
  return done.join('、');
}

Future<void> resetApp() async {
  final p = await SharedPreferences.getInstance();
  await p.clear();
  appState.cfg = {};
  appState.subscriptions = [
    {
      'name': kDefaultSourceName,
      'url': kDefaultSourceUrl,
      'updated': 0,
      'active': true,
    },
  ];
  appState.liveSources = [];
  appState.mediaServers = [];
  appState.history = [];
  appState.favorites = [];
  appState.sourceUrl = kDefaultSourceUrl;
  appState.playerPref = 'mpv';
  appState.tmdbConfig = TmdbConfig();
  appState.tmdbKey = kDefaultTmdbKey;
  await appState.saveNamedList('subscriptions', appState.subscriptions);
  appState.touch();
  await appState.loadSource();
}

// ============================================================
// 偏好：主页页面 / 播放器 / 语言 / 主题 / 功能 / 锁密码
// ============================================================
class TabOrderPage extends StatefulWidget {
  const TabOrderPage({super.key});
  @override
  State<TabOrderPage> createState() => _TabOrderPageState();
}

class _TabOrderPageState extends State<TabOrderPage> {
  List<String> _order = [];
  Set<String> _hidden = {};

  @override
  void initState() {
    super.initState();
    _order = tabOrderIds();
    _hidden = (appState.cfg['tabHidden'] as List? ?? [])
        .map((e) => '$e')
        .toSet();
  }

  Future<void> _save() async {
    appState.cfg['tabOrder'] = _order;
    appState.cfg['tabHidden'] = _hidden.toList();
    await appState.saveCfg();
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('主页页面'),
        actions: [
          TextButton(
            onPressed: () async {
              _order = [
                'home',
                'tmdb',
                'calendar',
                'library',
                'live',
                'settings',
              ];
              _hidden = {};
              await _save();
            },
            child: const Text('恢复默认'),
          ),
        ],
      ),
      body: Column(
        children: [
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 12, 16, 4),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(
                '拖动排序，开关控制是否显示（设置页签始终显示）',
                style: TextStyle(fontSize: 12, color: Colors.grey),
              ),
            ),
          ),
          Expanded(
            child: ReorderableListView.builder(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 40),
              itemCount: _order.length,
              onReorder: (oldI, newI) async {
                if (newI > oldI) newI--;
                final id = _order.removeAt(oldI);
                _order.insert(newI, id);
                await _save();
              },
              itemBuilder: (_, i) {
                final id = _order[i];
                return Container(
                  key: ValueKey(id),
                  margin: const EdgeInsets.only(bottom: 8),
                  decoration: glassDeco(radius: 16),
                  child: ListTile(
                    leading: const Icon(Icons.drag_handle, color: Colors.grey),
                    title: Text(kTabNames[id] ?? id),
                    trailing: id == 'settings'
                        ? const Text(
                            '始终显示',
                            style: TextStyle(fontSize: 12, color: Colors.grey),
                          )
                        : Switch(
                            value: !_hidden.contains(id),
                            onChanged: (v) async {
                              if (v) {
                                _hidden.remove(id);
                              } else {
                                _hidden.add(id);
                              }
                              await _save();
                            },
                          ),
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

// ============================================================
// AI 实时翻译（单独一格设置）
// ============================================================
class AiTranslatePage extends StatefulWidget {
  const AiTranslatePage({super.key});
  @override
  State<AiTranslatePage> createState() => _AiTranslatePageState();
}

class _AiTranslatePageState extends State<AiTranslatePage> {
  Future<void> _set(String k, dynamic v) async {
    await setCfg(k, v);
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('AI 实时翻译')),
      body: ListView(
        padding: const EdgeInsets.only(top: 8, bottom: 40),
        children: [
          setGroupLabel('AI 实时翻译'),
          setCard([
            setSwitch(
              'AI 实时翻译字幕',
              cfgStr('aiKey', '').isEmpty
                  ? '先填下面 Key（DeepSeek/OpenAI 兼容）'
                  : '内嵌字幕逐句译，外挂字幕批量预译',
              cfgBool('aiTranslateEnabled', false),
              (v) {
                if (v && cfgStr('aiKey', '').isEmpty) {
                  toast(context, '先填 AI Key 再开启');
                  return;
                }
                _set('aiTranslateEnabled', v);
              },
            ),
            setDivider(),
            setRow(
              Icons.key_outlined,
              'AI Key',
              cfgStr('aiKey', '').isEmpty ? '未填写' : '已填写（只存本机）',
              () async {
                final v = await askText(
                  context,
                  'AI Key',
                  initial: cfgStr('aiKey', ''),
                  hint: 'DeepSeek / OpenAI 兼容 Key',
                  obscure: true,
                );
                if (v != null) _set('aiKey', v);
              },
            ),
            setDivider(),
            setRow(
              Icons.link_outlined,
              '接口地址',
              cfgStr('aiBaseUrl', 'https://api.deepseek.com/v1'),
              () async {
                final v = await askText(
                  context,
                  '接口地址（OpenAI 兼容）',
                  initial: cfgStr('aiBaseUrl', 'https://api.deepseek.com/v1'),
                  hint: 'https://api.deepseek.com/v1',
                );
                if (v != null && v.isNotEmpty) _set('aiBaseUrl', v);
              },
            ),
            setDivider(),
            setRow(
              Icons.model_training_outlined,
              '模型',
              cfgStr('aiModel', 'deepseek-chat'),
              () async {
                final v = await askText(
                  context,
                  '模型 ID',
                  initial: cfgStr('aiModel', 'deepseek-chat'),
                  hint: 'deepseek-chat',
                );
                if (v != null && v.isNotEmpty) _set('aiModel', v);
              },
            ),
            setDivider(),
            setRow(
              Icons.translate_outlined,
              '目标语言',
              cfgStr('aiTargetLang', '简体中文'),
              () async {
                final v = await askText(
                  context,
                  '目标语言',
                  initial: cfgStr('aiTargetLang', '简体中文'),
                  hint: '简体中文',
                );
                if (v != null && v.isNotEmpty) _set('aiTargetLang', v);
              },
            ),
            setDivider(),
            setSwitch(
              '同时显示原文',
              '译文上方小字显示原字幕',
              cfgBool('aiShowOriginal', false),
              (v) => _set('aiShowOriginal', v),
            ),
          ]),
        ],
      ),
    );
  }
}

class PlayerPrefsPage extends StatefulWidget {
  const PlayerPrefsPage({super.key});
  @override
  State<PlayerPrefsPage> createState() => _PlayerPrefsPageState();
}

class _PlayerPrefsPageState extends State<PlayerPrefsPage> {
  Future<void> _set(String k, dynamic v) async {
    await setCfg(k, v);
    // 与播放页既有键同步
    if (k == 'playerHwdec' || k == 'playerFit') {
      final p = await SharedPreferences.getInstance();
      if (v is bool) await p.setBool(k, v);
      if (v is int) await p.setInt(k, v);
    }
    setState(() {});
  }

  Widget _stepper(
    String title,
    String sub,
    String value,
    VoidCallback dec,
    VoidCallback inc,
  ) {
    return ListTile(
      dense: true,
      visualDensity: const VisualDensity(horizontal: 0, vertical: -2),
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 1),
      title: Text(title, style: const TextStyle(fontSize: 15)),
      subtitle: sub.isEmpty
          ? null
          : Text(sub, style: const TextStyle(fontSize: 12, color: Colors.grey)),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            icon: const Icon(Icons.remove_circle_outline),
            onPressed: dec,
          ),
          SizedBox(width: 52, child: Text(value, textAlign: TextAlign.center)),
          IconButton(
            icon: const Icon(Icons.add_circle_outline),
            onPressed: inc,
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final fitNames = ['原始比例', '裁剪填充', '拉伸填充'];
    return Scaffold(
      appBar: AppBar(title: const Text('播放器')),
      body: ListView(
        padding: const EdgeInsets.only(top: 12, bottom: 40),
        children: [
          setGroupLabel('内核与解码'),
          setCard([
            setRow(
              Icons.play_circle_filled_outlined,
              '播放内核 · MPV 0.42（HDR）',
              'libmpv 新版内核',
              null,
            ),
            setDivider(),
            setSwitch(
              '硬件加速',
              '关闭后使用软解（更耗电，兼容性兜底）',
              cfgBool('playerHwdec', true),
              (v) => _set('playerHwdec', v),
            ),
          ]),
          setGroupLabel('画面与显示'),
          setCard([
            setRow(
              Icons.aspect_ratio,
              '画面填充',
              fitNames[cfgInt('playerFit', 0).clamp(0, 2)],
              () async {
                final v = await showDialog<int>(
                  context: context,
                  builder: (ctx) => SimpleDialog(
                    title: const Text('画面填充'),
                    children: [
                      for (var i = 0; i < fitNames.length; i++)
                        SimpleDialogOption(
                          onPressed: () => Navigator.pop(ctx, i),
                          child: Text(fitNames[i]),
                        ),
                    ],
                  ),
                );
                if (v != null) _set('playerFit', v);
              },
            ),
            setDivider(),
            setSwitch(
              '优先横屏',
              '进入播放页自动横屏全屏',
              cfgBool('preferLandscape', true),
              (v) => _set('preferLandscape', v),
            ),
            setDivider(),
            setSwitch(
              '显示播放信息',
              '徽章行：分辨率/编码/码率/网速',
              cfgBool('showPlayInfo', true),
              (v) => _set('showPlayInfo', v),
            ),
            setDivider(),
            setSwitch(
              '进度条显示总时长',
              '',
              cfgBool('showTotalTime', false),
              (v) => _set('showTotalTime', v),
            ),
            setDivider(),
            setSwitch(
              '起播格式标签',
              '画面就绪时显示 HDR/杜比视界/Atmos 等大标签',
              cfgBool('showFormatTag', true),
              (v) => _set('showFormatTag', v),
            ),
            setDivider(),
            setRow(
              Icons.hdr_on_outlined,
              'HDR→SDR 映射',
              ['自然', '明亮', '更亮', '原始'][cfgInt('hdrToneMode', 0).clamp(0, 3)],
              () async {
                final names = ['自然', '明亮', '更亮', '原始'];
                final v = await showDialog<int>(
                  context: context,
                  builder: (ctx) => SimpleDialog(
                    title: const Text('HDR→SDR 映射'),
                    children: [
                      for (var i = 0; i < names.length; i++)
                        SimpleDialogOption(
                          onPressed: () => Navigator.pop(ctx, i),
                          child: Text(names[i]),
                        ),
                    ],
                  ),
                );
                if (v != null) _set('hdrToneMode', v);
              },
            ),
            setDivider(),
            setRow(
              Icons.high_quality_outlined,
              '画质档位',
              ['流畅', '均衡', '画质'][cfgInt('qualityProfile', 1).clamp(0, 2)],
              () async {
                final names = ['流畅', '均衡', '画质'];
                final v = await showDialog<int>(
                  context: context,
                  builder: (ctx) => SimpleDialog(
                    title: const Text('画质档位'),
                    children: [
                      for (var i = 0; i < names.length; i++)
                        SimpleDialogOption(
                          onPressed: () => Navigator.pop(ctx, i),
                          child: Text(names[i]),
                        ),
                    ],
                  ),
                );
                if (v != null) _set('qualityProfile', v);
              },
            ),
          ]),
          setGroupLabel('字幕'),
          setCard([
            _stepper(
              '字幕大小',
              '默认 100%',
              '${(cfgNum('subtitleScale', 1.0) * 100).round()}%',
              () => _set(
                'subtitleScale',
                (cfgNum('subtitleScale', 1.0) - 0.1).clamp(0.5, 2.0),
              ),
              () => _set(
                'subtitleScale',
                (cfgNum('subtitleScale', 1.0) + 0.1).clamp(0.5, 2.0),
              ),
            ),
            setDivider(),
            setSwitch(
              '智能选字幕轨',
              '自动选简中优先（简中>中文>繁中>英文），手选后不覆盖',
              cfgBool('smartSubtitle', true),
              (v) => _set('smartSubtitle', v),
            ),
            setDivider(),
            _stepper(
              '字幕时间偏移',
              '字幕快了调负、慢了调正',
              '${cfgNum('subtitleDelay', 0).toStringAsFixed(1)} 秒',
              () => _set(
                'subtitleDelay',
                (cfgNum('subtitleDelay', 0) - 0.5).clamp(-30.0, 30.0),
              ),
              () => _set(
                'subtitleDelay',
                (cfgNum('subtitleDelay', 0) + 0.5).clamp(-30.0, 30.0),
              ),
            ),
            setDivider(),
            setRow(
              Icons.key_outlined,
              'Assrt Token',
              cfgStr('assrtToken', '').isEmpty
                  ? '未填写（Assrt 源跳过，迅雷/字幕猫照常）'
                  : '已填写',
              () async {
                final v = await askText(
                  context,
                  'Assrt Token',
                  initial: cfgStr('assrtToken', ''),
                  hint: 'assrt.net 用户面板的 API Token',
                  obscure: true,
                );
                if (v != null) _set('assrtToken', v);
              },
            ),
            setDivider(),
            _stepper(
              '字幕透明度',
              '默认 100%',
              '${(cfgNum('subtitleOpacity', 1.0) * 100).round()}%',
              () => _set(
                'subtitleOpacity',
                (cfgNum('subtitleOpacity', 1.0) - 0.1).clamp(0.2, 1.0),
              ),
              () => _set(
                'subtitleOpacity',
                (cfgNum('subtitleOpacity', 1.0) + 0.1).clamp(0.2, 1.0),
              ),
            ),
          ]),
          setGroupLabel('操控与倍速'),
          setCard([
            _stepper(
              '默认倍速',
              '',
              '${cfgNum('defaultRate', 1.0).toStringAsFixed(2).replaceAll(RegExp(r'0$'), '')}x',
              () => _set(
                'defaultRate',
                (cfgNum('defaultRate', 1.0) - 0.25).clamp(0.5, 3.0),
              ),
              () => _set(
                'defaultRate',
                (cfgNum('defaultRate', 1.0) + 0.25).clamp(0.5, 3.0),
              ),
            ),
            setDivider(),
            _stepper(
              '快进快退秒数',
              '双击左右半屏',
              '${cfgInt('seekSec', 10)} 秒',
              () => _set('seekSec', (cfgInt('seekSec', 10) - 5).clamp(5, 60)),
              () => _set('seekSec', (cfgInt('seekSec', 10) + 5).clamp(5, 60)),
            ),
            setDivider(),
            _stepper(
              '长按倍速',
              '长按画面临时倍速（后续接入）',
              '${cfgNum('longPressRate', 2.0)}x',
              () => _set(
                'longPressRate',
                (cfgNum('longPressRate', 2.0) - 0.5).clamp(1.0, 4.0),
              ),
              () => _set(
                'longPressRate',
                (cfgNum('longPressRate', 2.0) + 0.5).clamp(1.0, 4.0),
              ),
            ),
            setDivider(),
            setSwitch(
              '卡顿自动换线',
              '缓冲超时自动切下一条线路续播',
              cfgBool('autoSwitchLine', true),
              (v) async {
                await _set('autoSwitchLine', v);
                final p = await SharedPreferences.getInstance();
                await p.setBool('playerAutoSwitch', v);
              },
            ),
          ]),
          setGroupLabel('后台与提示'),
          setCard([
            setSwitch(
              '后台暂停',
              '切到后台自动暂停播放',
              cfgBool('bgPause', true),
              (v) => _set('bgPause', v),
            ),
            setDivider(),
            setSwitch(
              '画中画',
              '播放页点画中画按钮启动',
              cfgBool('pip', false),
              (v) => _set('pip', v),
            ),
            setDivider(),
            setSwitch(
              '跳过片头提示',
              '',
              cfgBool('skipTip', true),
              (v) => _set('skipTip', v),
            ),
            setDivider(),
            setSwitch(
              '切集提示',
              '',
              cfgBool('switchTip', true),
              (v) => _set('switchTip', v),
            ),
            setDivider(),
            setSwitch(
              '首页续播弹窗',
              '进入首页提示上次未看完',
              cfgBool('resumePopup', true),
              (v) => _set('resumePopup', v),
            ),
          ]),
          setGroupLabel('预加载'),
          setCard([
            setSwitch(
              '预加载下一集',
              '播放到设定进度后后台预加载',
              cfgBool('preloadNext', true),
              (v) => _set('preloadNext', v),
            ),
            setDivider(),
            _stepper(
              '预加载触发进度',
              '',
              '${cfgInt('preloadAt', 80)}%',
              () => _set(
                'preloadAt',
                (cfgInt('preloadAt', 80) - 5).clamp(50, 95),
              ),
              () => _set(
                'preloadAt',
                (cfgInt('preloadAt', 80) + 5).clamp(50, 95),
              ),
            ),
            setDivider(),
            setSwitch(
              '仅 Wi-Fi 下预加载',
              '',
              cfgBool('preloadWifiOnly', true),
              (v) => _set('preloadWifiOnly', v),
            ),
          ]),
        ],
      ),
    );
  }
}

class LanguagePage extends StatefulWidget {
  const LanguagePage({super.key});
  @override
  State<LanguagePage> createState() => _LanguagePageState();
}

class _LanguagePageState extends State<LanguagePage> {
  @override
  Widget build(BuildContext context) {
    final cur = cfgStr('language', '简体中文');
    return Scaffold(
      appBar: AppBar(title: const Text('语言')),
      body: ListView(
        padding: const EdgeInsets.only(top: 12),
        children: [
          setCard([
            for (final lang in ['简体中文', '繁體中文', 'English'])
              RadioListTile<String>(
                title: Text(lang),
                subtitle: lang == '简体中文' ? null : const Text('界面文案后续版本跟随'),
                value: lang,
                groupValue: cur,
                onChanged: (v) async {
                  await setCfg('language', v);
                  setState(() {});
                },
              ),
          ]),
        ],
      ),
    );
  }
}

class ThemePage extends StatefulWidget {
  const ThemePage({super.key});
  @override
  State<ThemePage> createState() => _ThemePageState();
}

class _ThemePageState extends State<ThemePage> {
  static const accents = <(String, int)>[
    ('蓝色', 0xFF2F7CF6),
    ('紫色', 0xFF8B5CF6),
    ('绿色', 0xFF22C55E),
    ('橙色', 0xFFF97316),
    ('粉色', 0xFFEC4899),
    ('青色', 0xFF06B6D4),
  ];

  @override
  Widget build(BuildContext context) {
    final accent = cfgInt('accent', 0xFF2F7CF6);
    return Scaffold(
      appBar: AppBar(title: const Text('主题设置')),
      body: ListView(
        padding: const EdgeInsets.only(top: 12, bottom: 40),
        children: [
          setGroupLabel('外观模式'),
          setCard([
            Padding(
              padding: const EdgeInsets.all(12),
              child: SegmentedButton<String>(
                segments: const [
                  ButtonSegment(value: 'dark', label: Text('深色')),
                  ButtonSegment(value: 'light', label: Text('浅色')),
                  ButtonSegment(value: 'system', label: Text('跟随系统')),
                ],
                selected: {cfgStr('themeMode', 'dark')},
                onSelectionChanged: (v) async {
                  await setCfg('themeMode', v.first);
                  setState(() {});
                },
              ),
            ),
          ]),
          setGroupLabel('主题配色'),
          setCard([
            Padding(
              padding: const EdgeInsets.all(16),
              child: Wrap(
                spacing: 14,
                runSpacing: 14,
                children: [
                  for (final p in kThemePresets)
                    InkWell(
                      onTap: () async {
                        await setCfg('themePreset', p.id);
                        await setCfg('accent', p.accent);
                        setState(() {});
                      },
                      child: Column(
                        children: [
                          Container(
                            width: 52,
                            height: 52,
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(14),
                              gradient: LinearGradient(
                                colors: [Color(p.darkSurface), Color(p.accent)],
                              ),
                              border: Border.all(
                                color: currentPreset().id == p.id
                                    ? Color(p.accent)
                                    : Colors.transparent,
                                width: 2.5,
                              ),
                            ),
                            child: currentPreset().id == p.id
                                ? const Icon(
                                    Icons.check,
                                    size: 20,
                                    color: Colors.white,
                                  )
                                : null,
                          ),
                          const SizedBox(height: 4),
                          Text(p.name, style: const TextStyle(fontSize: 12)),
                        ],
                      ),
                    ),
                ],
              ),
            ),
          ]),
          setGroupLabel('强调色'),
          setCard([
            Padding(
              padding: const EdgeInsets.all(16),
              child: Wrap(
                spacing: 14,
                runSpacing: 14,
                children: [
                  for (final (name, value) in accents)
                    InkWell(
                      onTap: () async {
                        await setCfg('accent', value);
                        setState(() {});
                      },
                      child: Column(
                        children: [
                          Container(
                            width: 44,
                            height: 44,
                            decoration: BoxDecoration(
                              color: Color(value),
                              shape: BoxShape.circle,
                              border: Border.all(
                                color: accent == value
                                    ? Color(value)
                                    : Colors.transparent,
                                width: 2.5,
                              ),
                            ),
                            child: accent == value
                                ? const Icon(Icons.check, size: 20)
                                : null,
                          ),
                          const SizedBox(height: 4),
                          Text(name, style: const TextStyle(fontSize: 12)),
                        ],
                      ),
                    ),
                ],
              ),
            ),
          ]),
          setGroupLabel('字体大小'),
          setCard([
            setSlider(
              '应用字体大小',
              cfgNum('fontScale', 1.0),
              0.85,
              1.3,
              '${(cfgNum('fontScale', 1.0) * 100).round()}%',
              (v) async {
                await setCfg('fontScale', v);
                setState(() {});
              },
            ),
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 0, 16, 12),
              child: Text(
                '外观模式/主题/强调色/字号即时生效；播放器界面恒深色。',
                style: TextStyle(fontSize: 12, color: Colors.grey),
              ),
            ),
          ]),
        ],
      ),
    );
  }
}

class FeaturePage extends StatefulWidget {
  const FeaturePage({super.key});
  @override
  State<FeaturePage> createState() => _FeaturePageState();
}

class _FeaturePageState extends State<FeaturePage> {
  Future<void> _set(String k, dynamic v) async {
    await setCfg(k, v);
    if (k == 'ignoreSsl' || k == 'serviceTimeoutSec') Http.resetClient();
    setState(() {});
  }

  Future<void> _exportLog() async {
    try {
      final dir = await getTemporaryDirectory();
      final now = DateTime.now();
      String two(int n) => n.toString().padLeft(2, '0');
      final f = File(
        '${dir.path}/xiaodan-log-${now.year}${two(now.month)}${two(now.day)}-${two(now.hour)}${two(now.minute)}${two(now.second)}.txt',
      );
      await f.writeAsString(
        '小蛋运行日志 导出于 $now\n状态: ${appState.status} / 站源 ${appState.sites.length}\n'
        '----------------------------------------\n${AppLog.dump()}\n',
        flush: true,
      );
      final ok = await const MethodChannel('catpaw/node')
          .invokeMethod<bool>('shareFile', {'path': f.path});
      if (ok != true && mounted) {
        await Clipboard.setData(ClipboardData(text: AppLog.dump()));
        if (mounted) toast(context, '已复制日志');
      }
    } catch (e) {
      if (mounted) toast(context, '导出失败：$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final timing = cfgStr('updateTiming', 'startup');
    const timingNames = {'startup': '每次启动', 'daily': '每天一次', 'manual': '仅手动'};
    return Scaffold(
      appBar: AppBar(title: const Text('功能设置')),
      body: ListView(
        padding: const EdgeInsets.only(top: 4, bottom: 40),
        children: [
          setGroupLabel('通用'),
          setCard([
            setSwitch(
              '触感反馈',
              '切换页签与开关时轻震',
              cfgBool('haptic', true),
              (v) => _set('haptic', v),
            ),
            setDivider(),
            setRow(
              Icons.update,
              '启动订阅更新时机',
              timingNames[timing] ?? '每次启动',
              () async {
                final picked = await showModalBottomSheet<String>(
                  context: context,
                  builder: (ctx) => SafeArea(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        for (final e in timingNames.entries)
                          ListTile(
                            title: Text(e.value),
                            trailing: timing == e.key
                                ? const Icon(
                                    Icons.check,
                                    color: Color(0xFF2F7CF6),
                                  )
                                : null,
                            onTap: () => Navigator.pop(ctx, e.key),
                          ),
                      ],
                    ),
                  ),
                );
                if (picked != null) await _set('updateTiming', picked);
              },
            ),
            setDivider(),
            setSwitch(
              '记录播放历史',
              '关闭后不再写入媒体库历史',
              cfgBool('recordHistory', true),
              (v) => _set('recordHistory', v),
            ),
            setDivider(),
            setSwitch(
              '图片省流量',
              '海报使用低清图',
              cfgBool('imageSaver', false),
              (v) => _set('imageSaver', v),
            ),
          ]),
          setGroupLabel('CatPaw 服务'),
          setCard([
            setSlider(
              '服务超时',
              cfgInt('serviceTimeoutSec', 15).toDouble(),
              5,
              60,
              '${cfgInt('serviceTimeoutSec', 15)} 秒',
              (v) => _set('serviceTimeoutSec', v.round()),
            ),
            setDivider(),
            setSwitch(
              '忽略 SSL 证书错误',
              '证书过期/自签的源站也能请求（有安全风险）',
              cfgBool('ignoreSsl', false),
              (v) => _set('ignoreSsl', v),
            ),
            setDivider(),
            setSwitch(
              '搜索失效源自动跳过',
              '聚合搜索单站超时跳过并计数',
              cfgBool('searchSkipDead', true),
              (v) => _set('searchSkipDead', v),
            ),
            setDivider(),
            setSwitch(
              '直播坏台自动跳过',
              '播放失败自动切下一频道',
              cfgBool('liveSkipBad', false),
              (v) => _set('liveSkipBad', v),
            ),
          ]),
          setGroupLabel('日志'),
          setCard([
            setSwitch(
              '日志记录',
              '记录运行日志，查 BUG 用',
              cfgBool('logEnabled', true),
              (v) => _set('logEnabled', v),
            ),
            setDivider(),
            setRow(
              Icons.article_outlined,
              '查看运行日志',
              '共 ${AppLog.entries.length} 条',
              () => pushPage(context, const LogPage()),
            ),
            setDivider(),
            setRow(Icons.ios_share, '导出日志', '分享 .txt 日志文件', _exportLog),
            setDivider(),
            setRow(Icons.delete_outline, '清空日志', '', () async {
              if (await askConfirm(context, '清空日志', '确定清空全部运行日志？')) {
                AppLog.clear();
                setState(() {});
                if (context.mounted) toast(context, '日志已清空');
              }
            }, titleColor: Colors.redAccent),
          ]),
        ],
      ),
    );
  }
}

String lockHashOf(String pin) =>
    sha256.convert(utf8.encode('xiaodan:$pin')).toString();

class LockPasswordPage extends StatefulWidget {
  const LockPasswordPage({super.key});
  @override
  State<LockPasswordPage> createState() => _LockPasswordPageState();
}

class _LockPasswordPageState extends State<LockPasswordPage> {
  @override
  Widget build(BuildContext context) {
    final has = cfgStr('lockHash', '').isNotEmpty;
    return Scaffold(
      appBar: AppBar(title: const Text('锁密码')),
      body: ListView(
        padding: const EdgeInsets.only(top: 12),
        children: [
          setCard([
            setRow(
              Icons.password,
              has ? '修改锁密码' : '设置锁密码',
              '打开 App 时输入密码解锁',
              () async {
                final pin = await askText(
                  context,
                  '输入新密码（至少 4 位）',
                  obscure: true,
                );
                if (pin == null || pin.isEmpty) return;
                if (pin.length < 4) {
                  if (context.mounted) toast(context, '至少 4 位');
                  return;
                }
                final again = await askText(context, '再输入一次确认', obscure: true);
                if (again != pin) {
                  if (context.mounted) toast(context, '两次不一致');
                  return;
                }
                await setCfg('lockHash', lockHashOf(pin));
                setState(() {});
                if (context.mounted) toast(context, '锁密码已设置');
              },
            ),
            if (has) ...[
              setDivider(),
              setRow(Icons.lock_open, '关闭锁密码', '', () async {
                final pin = await askText(context, '输入当前密码', obscure: true);
                if (pin == null) return;
                if (lockHashOf(pin) != cfgStr('lockHash', '')) {
                  if (context.mounted) toast(context, '密码不对');
                  return;
                }
                await setCfg('lockHash', '');
                setState(() {});
              }, titleColor: Colors.redAccent),
            ],
          ]),
        ],
      ),
    );
  }
}

class LockScreen extends StatefulWidget {
  final VoidCallback onUnlock;
  const LockScreen({super.key, required this.onUnlock});
  @override
  State<LockScreen> createState() => _LockScreenState();
}

class _LockScreenState extends State<LockScreen> {
  final _ctrl = TextEditingController();
  String _error = '';

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _try() {
    if (lockHashOf(_ctrl.text) == cfgStr('lockHash', '')) {
      widget.onUnlock();
    } else {
      setState(() => _error = '密码不对');
      _ctrl.clear();
    }
  }

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.black,
      child: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const Icon(
                Icons.lock_outline,
                size: 48,
                color: Color(0xFF5EA2FF),
              ),
              const SizedBox(height: 16),
              const Text('小蛋已锁定', style: TextStyle(fontSize: 18)),
              const SizedBox(height: 24),
              TextField(
                controller: _ctrl,
                obscureText: true,
                autofocus: true,
                textAlign: TextAlign.center,
                decoration: const InputDecoration(
                  hintText: '输入锁密码',
                  border: OutlineInputBorder(),
                ),
                onSubmitted: (_) => _try(),
              ),
              if (_error.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 10),
                  child: Text(
                    _error,
                    style: const TextStyle(color: Colors.redAccent),
                  ),
                ),
              const SizedBox(height: 16),
              FilledButton(onPressed: _try, child: const Text('解锁')),
            ],
          ),
        ),
      ),
    );
  }
}

// ============================================================
// 工具：网页视频嗅探
// ============================================================
class SnifferPage extends StatefulWidget {
  const SnifferPage({super.key});
  @override
  State<SnifferPage> createState() => _SnifferPageState();
}

class _SnifferPageState extends State<SnifferPage> {
  final _urlCtrl = TextEditingController();
  WebViewController? _web;
  final List<String> _found = [];
  bool _showWeb = false;
  Timer? _poll;

  static const _sniffJs = '''
(function(){
  var out = new Set();
  function add(u){ if(u && /\\.(m3u8|mp4|mkv|mov|flv)(\\?|\$)/i.test(u)) out.add(u); }
  document.querySelectorAll('video,source').forEach(function(e){ add(e.src); add(e.currentSrc); });
  try { performance.getEntriesByType('resource').forEach(function(r){ add(r.name); }); } catch(e){}
  if (window.__sniff) window.__sniff.postMessage(JSON.stringify(Array.from(out)));
})();
''';

  void _open() {
    var url = _urlCtrl.text.trim();
    if (url.isEmpty) return;
    if (!url.startsWith('http')) url = 'https://$url';
    _found.clear();
    final ctrl = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..addJavaScriptChannel(
        '__sniff',
        onMessageReceived: (msg) {
          try {
            final list = (jsonDecode(msg.message) as List)
                .map((e) => '$e')
                .toList();
            var changed = false;
            for (final u in list) {
              if (!_found.contains(u)) {
                _found.add(u);
                changed = true;
              }
            }
            if (changed && mounted) setState(() {});
          } catch (_) {}
        },
      )
      ..setNavigationDelegate(
        NavigationDelegate(
          onPageFinished: (_) => _sniff(),
          onUrlChange: (_) => _sniff(),
        ),
      )
      ..loadRequest(Uri.parse(url));
    setState(() {
      _web = ctrl;
      _showWeb = true;
    });
    _poll?.cancel();
    _poll = Timer.periodic(const Duration(seconds: 3), (_) => _sniff());
  }

  void _sniff() {
    _web?.runJavaScript(_sniffJs).catchError((_) {});
  }

  @override
  void dispose() {
    _poll?.cancel();
    _urlCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('网页视频嗅探')),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 12, 12, 8),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _urlCtrl,
                    style: const TextStyle(fontSize: 13),
                    decoration: const InputDecoration(
                      hintText: '输入网页地址，打开后自动嗅探视频',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                    keyboardType: TextInputType.url,
                    onSubmitted: (_) => _open(),
                  ),
                ),
                const SizedBox(width: 8),
                FilledButton(onPressed: _open, child: const Text('打开')),
              ],
            ),
          ),
          if (_found.isNotEmpty)
            Container(
              constraints: const BoxConstraints(maxHeight: 180),
              margin: const EdgeInsets.fromLTRB(12, 0, 12, 8),
              decoration: glassDeco(radius: 16),
              child: ListView.builder(
                shrinkWrap: true,
                itemCount: _found.length,
                itemBuilder: (_, i) => ListTile(
                  dense: true,
                  leading: const Icon(
                    Icons.play_circle_outline,
                    color: Color(0xFF5EA2FF),
                  ),
                  title: Text(
                    _found[i],
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 12),
                  ),
                  onTap: () => pushPage(
                    context,
                    PlayerPage(
                      title: '嗅探播放',
                      url: _found[i],
                      headers: const {},
                      qualities: [('嗅探', _found[i])],
                    ),
                  ),
                ),
              ),
            ),
          Expanded(
            child: _showWeb && _web != null
                ? WebViewWidget(controller: _web!)
                : const Center(
                    child: Text(
                      '打开网页后，页面里的 m3u8/mp4 会出现在这里上方，点一下直接播。',
                      style: TextStyle(color: Colors.grey),
                    ),
                  ),
          ),
        ],
      ),
    );
  }
}

// ============================================================
// 开发者：catpaw 调试
// ============================================================
class DebugPage extends StatefulWidget {
  const DebugPage({super.key});
  @override
  State<DebugPage> createState() => _DebugPageState();
}

class _DebugPageState extends State<DebugPage> {
  bool? _threadAlive;
  bool? _pingOk;

  @override
  void initState() {
    super.initState();
    appState.addListener(_onState);
    _check();
  }

  @override
  void dispose() {
    appState.removeListener(_onState);
    super.dispose();
  }

  void _onState() {
    if (mounted) setState(() {});
  }

  Future<void> _check() async {
    final alive = await NodeEngine.isThreadAlive();
    final ping = await Http.ping();
    if (mounted) {
      setState(() {
        _threadAlive = alive;
        _pingOk = ping;
      });
    }
  }

  Widget _kv(String k, String v) => ListTile(
    dense: true,
    title: Text(k, style: const TextStyle(fontSize: 14)),
    trailing: Text(v, style: const TextStyle(fontSize: 13, color: Colors.grey)),
  );

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('catpaw 调试'),
        actions: [
          IconButton(icon: const Icon(Icons.refresh), onPressed: _check),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.only(top: 12, bottom: 40),
        children: [
          setGroupLabel('实例状态'),
          setCard([
            _kv('状态', appState.status),
            setDivider(),
            _kv('本地服务端口', '${NodeEngine.currentPort}'),
            setDivider(),
            _kv(
              'Node 线程',
              _threadAlive == null ? '检查中' : (_threadAlive! ? '存活' : '已退出'),
            ),
            setDivider(),
            _kv('服务健康检查', _pingOk == null ? '检查中' : (_pingOk! ? '正常' : '不通')),
            setDivider(),
            _kv('站源数量', '${appState.sites.length}'),
            setDivider(),
            _kv('当前订阅', appState.sourceUrl),
          ]),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 12, 12, 0),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                OutlinedButton(
                  onPressed: () async {
                    appState.log('手动触发服务恢复检查');
                    final ok = await appState.ensureService();
                    await _check();
                    if (context.mounted) {
                      toast(context, ok ? '服务正常' : '恢复未成功，看状态行');
                    }
                  },
                  child: const Text('健康检查 / 恢复服务'),
                ),
                const SizedBox(height: 8),
                OutlinedButton(
                  onPressed: appState.busy
                      ? null
                      : () async {
                          await appState.loadSource();
                          await _check();
                        },
                  child: const Text('重新加载订阅'),
                ),
              ],
            ),
          ),
          setGroupLabel('运行日志'),
          setCard([
            setRow(
              Icons.article_outlined,
              '打开运行日志',
              '共 ${AppLog.entries.length} 条，实时滚动 / 筛选 / 导出',
              () => pushPage(context, const LogPage()),
            ),
          ]),
        ],
      ),
    );
  }
}

// ============================================================
// 开发者：运行实时日志
// ============================================================
class LogPage extends StatefulWidget {
  const LogPage({super.key});
  @override
  State<LogPage> createState() => _LogPageState();
}

class _LogPageState extends State<LogPage> {
  final _scroll = ScrollController();
  final _search = TextEditingController();
  Timer? _nodeTimer;
  String _filter = '全部';
  bool _autoScroll = true;
  bool _paused = false;
  int _seenRevision = 0;

  static const _filters = ['全部', '错误', '警告', '服务', '请求', 'Node', '播放', 'Dart'];

  @override
  void initState() {
    super.initState();
    _seenRevision = AppLog.revision.value;
    AppLog.revision.addListener(_onLog);
    // Node 日志落盘回读：打开页面期间每 2 秒增量拉一次
    AppLog.ingestNode();
    _nodeTimer = Timer.periodic(
      const Duration(seconds: 2),
      (_) => AppLog.ingestNode(),
    );
    WidgetsBinding.instance.addPostFrameCallback((_) => _jumpBottom());
  }

  @override
  void dispose() {
    AppLog.revision.removeListener(_onLog);
    _nodeTimer?.cancel();
    _scroll.dispose();
    _search.dispose();
    super.dispose();
  }

  void _onLog() {
    if (!mounted || _paused) return;
    _seenRevision = AppLog.revision.value;
    setState(() {});
    if (_autoScroll) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _jumpBottom());
    }
  }

  void _jumpBottom() {
    if (_scroll.hasClients) {
      _scroll.jumpTo(_scroll.position.maxScrollExtent);
    }
  }

  List<LogEntry> get _visible {
    final kw = _search.text.trim().toLowerCase();
    return AppLog.entries.where((e) {
      final okFilter = switch (_filter) {
        '全部' => true,
        '错误' => e.level == LogLevel.error,
        '警告' => e.level == LogLevel.warn || e.level == LogLevel.error,
        _ => e.cat == _filter,
      };
      if (!okFilter) return false;
      if (kw.isEmpty) return true;
      return e.line.toLowerCase().contains(kw);
    }).toList();
  }

  Color _levelColor(LogLevel l) => switch (l) {
    LogLevel.error => const Color(0xFFFF6B6B),
    LogLevel.warn => const Color(0xFFFFC24B),
    LogLevel.debug => Colors.grey,
    LogLevel.info => const Color(0xFF9ED1A3),
  };

  Future<void> _copy(List<LogEntry> list) async {
    await Clipboard.setData(ClipboardData(text: AppLog.dump(list)));
    if (mounted) toast(context, '已复制 ${list.length} 条日志');
  }

  Future<void> _export(List<LogEntry> list) async {
    try {
      final dir = await getTemporaryDirectory();
      final t = DateTime.now();
      String two(int n) => n.toString().padLeft(2, '0');
      final name =
          'xiaodan-log-${t.year}${two(t.month)}${two(t.day)}-${two(t.hour)}${two(t.minute)}${two(t.second)}.txt';
      final f = File('${dir.path}/$name');
      await f.writeAsString(
        '小蛋运行日志 导出于 $t\n状态: ${appState.status} / 站源 ${appState.sites.length} / 端口 ${NodeEngine.currentPort}\n'
        '----------------------------------------\n${AppLog.dump(list)}\n',
        flush: true,
      );
      final ok = await const MethodChannel('catpaw/node')
          .invokeMethod<bool>('shareFile', {'path': f.path});
      if (ok != true) await _copy(list);
    } catch (e) {
      AppLog.error('服务', '导出日志失败: $e');
      await _copy(list);
    }
  }

  @override
  Widget build(BuildContext context) {
    final list = _visible;
    final errCount = AppLog.entries
        .where((e) => e.level == LogLevel.error)
        .length;
    final newWhilePaused = _paused ? AppLog.revision.value - _seenRevision : 0;
    return Scaffold(
      appBar: AppBar(
        title: Text('运行日志 (${list.length}/${AppLog.entries.length})'),
        actions: [
          IconButton(
            tooltip: _paused ? '继续' : '暂停',
            icon: Icon(_paused ? Icons.play_arrow : Icons.pause),
            onPressed: () => setState(() {
              _paused = !_paused;
              if (!_paused) {
                _seenRevision = AppLog.revision.value;
                WidgetsBinding.instance.addPostFrameCallback(
                  (_) => _jumpBottom(),
                );
              }
            }),
          ),
          IconButton(
            tooltip: '复制当前筛选',
            icon: const Icon(Icons.copy_all_outlined),
            onPressed: list.isEmpty ? null : () => _copy(list),
          ),
          IconButton(
            tooltip: '导出分享',
            icon: const Icon(Icons.ios_share),
            onPressed: list.isEmpty ? null : () => _export(list),
          ),
          IconButton(
            tooltip: '清空',
            icon: const Icon(Icons.delete_outline),
            onPressed: AppLog.entries.isEmpty
                ? null
                : () async {
                    if (await askConfirm(context, '清空日志', '确定清空全部运行日志？')) {
                      AppLog.clear();
                      if (mounted) setState(() {});
                    }
                  },
          ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
            child: TextField(
              controller: _search,
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(
                hintText: '搜索日志关键字',
                prefixIcon: const Icon(Icons.search, size: 20),
                isDense: true,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
              ),
            ),
          ),
          SizedBox(
            height: 44,
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              children: [
                for (final f in _filters)
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: ChoiceChip(
                      label: Text(
                        f == '错误' && errCount > 0 ? '错误 $errCount' : f,
                      ),
                      selected: _filter == f,
                      onSelected: (_) => setState(() => _filter = f),
                    ),
                  ),
                FilterChip(
                  label: const Text('自动滚动'),
                  selected: _autoScroll,
                  onSelected: (v) {
                    setState(() => _autoScroll = v);
                    if (v) _jumpBottom();
                  },
                ),
              ],
            ),
          ),
          if (_paused)
            Container(
              width: double.infinity,
              color: const Color(0xFF3A2E12),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              child: Text(
                '已暂停${newWhilePaused > 0 ? '，期间新增 $newWhilePaused 条' : ''}，点右上 ▶ 继续',
                style: const TextStyle(fontSize: 12, color: Color(0xFFFFC24B)),
              ),
            ),
          Expanded(
            child: list.isEmpty
                ? const Center(
                    child: Text(
                      '暂无日志\n操作 App 后这里实时滚动',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: Colors.grey),
                    ),
                  )
                : ListView.builder(
                    controller: _scroll,
                    padding: const EdgeInsets.fromLTRB(12, 6, 12, 24),
                    itemCount: list.length,
                    itemBuilder: (_, i) {
                      final e = list[i];
                      return Padding(
                        padding: const EdgeInsets.only(bottom: 4),
                        child: SelectableText.rich(
                          TextSpan(
                            children: [
                              TextSpan(
                                text: '${e.clock} ',
                                style: const TextStyle(color: Colors.grey),
                              ),
                              TextSpan(
                                text: '[${e.levelName}][${e.cat}] ',
                                style: TextStyle(
                                  color: _levelColor(e.level),
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                              TextSpan(
                                text:
                                    '${e.msg}${e.repeat > 1 ? ' (x${e.repeat})' : ''}',
                              ),
                            ],
                          ),
                          style: const TextStyle(
                            fontSize: 11.5,
                            height: 1.45,
                            fontFamily: 'Menlo',
                          ),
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
