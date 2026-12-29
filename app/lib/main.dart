import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:file_picker/file_picker.dart';
import 'package:gal/gal.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'api.dart';

void main() {
  runApp(const PhoneBridgeApp());
}

const _prefsKey = 'bridge_base_url';
const _prefsTargetKey = 'bridge_target';
const _prefsHostsKey = 'bridge_hosts';
const _prefsStarredKey = 'bridge_starred';

/// 常用发送主机（地址 + 显示名 + 上次使用时间）
class SavedHost {
  final String url;
  final String name;
  final int lastUsed;

  SavedHost({required this.url, required this.name, required this.lastUsed});

  Map<String, dynamic> toJson() => {'url': url, 'name': name, 'lastUsed': lastUsed};

  factory SavedHost.fromJson(Map<String, dynamic> j) => SavedHost(
        url: (j['url'] ?? '').toString(),
        name: (j['name'] ?? '').toString(),
        lastUsed: j['lastUsed'] is int ? j['lastUsed'] : 0,
      );
}

/// 星标文件（本地收藏的传输记录，跨会话保留）
class StarredFile {
  final String name;
  final String dir;
  final int size;
  final String? path;

  StarredFile({required this.name, required this.dir, required this.size, this.path});

  Map<String, dynamic> toJson() => {'name': name, 'dir': dir, 'size': size, 'path': path};

  factory StarredFile.fromJson(Map<String, dynamic> j) => StarredFile(
        name: (j['name'] ?? '').toString(),
        dir: (j['dir'] ?? '').toString(),
        size: j['size'] is int ? j['size'] : 0,
        path: j['path']?.toString(),
      );
}

class PhoneBridgeApp extends StatelessWidget {
  const PhoneBridgeApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Phone Bridge',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorSchemeSeed: const Color(0xFF3B82F6),
        useMaterial3: true,
      ),
      home: const HomePage(),
    );
  }
}

class UploadRecord {
  final String name;
  final String dir;
  final int size;
  final DateTime at;
  final bool ok;
  final String? error;

  /// 对应的本地文件路径（上传失败时用来重试）
  final String? path;

  UploadRecord(this.name, this.dir, this.size, this.at,
      {this.ok = true, this.error, this.path});
}

/// 连通性测试的状态
enum ConnState { unknown, testing, reachable, wrongHost, unreachable }

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final _urlCtrl = TextEditingController();
  final _picker = ImagePicker();

  ConnState _conn = ConnState.unknown;
  PingResult? _ping;
  String? _connMsg;
  String? _saveRoot;
  String _targetRel = ''; // 相对保存根目录的目标路径

  List<SavedHost> _hosts = []; // 常用主机列表
  bool _addrExpanded = false; // 是否展开「添加新主机」的输入框
  bool _discovering = false; // 正在 UDP 自动发现
  String? _discovered; // 发现到的主机地址
  List<Map<String, dynamic>> _computerRules = []; // 电脑端落盘规则（从 /api/config 拉取）

  /// 证书指纹按主机存：key = bridge_fp_<url>
  String _fpKey(String url) => 'bridge_fp_${url.trim()}';

  /// filePath -> uploadId（断点续传：失败后下次续传用）
  final Map<String, String> _resumeIds = {};

  bool _uploading = false;
  double _progress = 0;
  String _progressName = '';
  final List<UploadRecord> _history = [];
  final List<UploadRecord> _reverseHistory = []; // 从电脑收到的历史（不进本次已传）

  // ---------- 三栏导航 ----------
  int _tabIndex = 0; // 0 连接 / 1 内容 / 2 我的
  SavedHost? _detailHost; // null=主机列表页；非 null=该主机的详情页
  int _contentSubIndex = 0; // 0 中转文件 / 1 星标文件
  bool _showSettings = false;
  final List<StarredFile> _starred = [];
  FsListing? _fsListing; // 电脑端当前目录列表（内容页展示）
  bool _fsLoading = false;
  String? _fsError;

  @override
  void initState() {
    super.initState();
    _loadSaved();
  }

  Future<void> _loadSaved() async {
    final prefs = await SharedPreferences.getInstance();
    final savedTarget = prefs.getString(_prefsTargetKey);
    if (savedTarget != null) _targetRel = savedTarget;

    // 载入常用主机
    final raw = prefs.getString(_prefsHostsKey);
    if (raw != null && raw.isNotEmpty) {
      try {
        final list = jsonDecode(raw) as List;
        _hosts = list
            .map((e) => SavedHost.fromJson(e as Map<String, dynamic>))
            .toList()
          ..sort((a, b) => b.lastUsed.compareTo(a.lastUsed));
      } catch (_) {}
    }

    // 载入星标文件
    final starRaw = prefs.getString(_prefsStarredKey);
    if (starRaw != null && starRaw.isNotEmpty) {
      try {
        final sl = jsonDecode(starRaw) as List;
        _starred.addAll(sl.map((e) => StarredFile.fromJson(e as Map<String, dynamic>)));
      } catch (_) {}
    }

    final saved = prefs.getString(_prefsKey);
    if (saved != null && saved.isNotEmpty) {
      _urlCtrl.text = saved;
      _testConnection();
    } else if (_hosts.isNotEmpty) {
      // 有常用主机就直接用最近用的那台自动测
      _urlCtrl.text = _hosts.first.url;
      _testConnection();
    } else if (mounted) {
      setState(() {});
    }
  }

  // ---------- 自动发现（手机开热点/电脑 IP 变了时用） ----------
  Future<void> _discover() async {
    if (_discovering) return;
    setState(() {
      _discovering = true;
      _discovered = null;
    });
    final list = await BridgeApi.discover();
    if (!mounted) return;

    if (list.isEmpty) {
      setState(() {
        _discovering = false;
        _discovered = null;
        _connMsg = '没发现到主机：确认电脑端窗口开着、手机和电脑在同一个热点/Wi-Fi，且电脑端 UDP 自动发现已开启。';
      });
      return;
    }

    // 只取第一个发现到的主机：它的地址是本次网络下真实可达的
    final d = list.first;
    setState(() => _discovering = false);
    _urlCtrl.text = d.url;
    setState(() => _addrExpanded = false);
    await _testConnection();
  }

  /// 与 iOS 分享扩展共享地址：调原生注入的方法（App Group UserDefaults）。
  /// 非 iOS / 没注入桥时静默失败，不影响主流程。
  static const _shareChannel = MethodChannel('phone_bridge/share');

  Future<void> _syncUrlToShareExtension(String url) async {
    try {
      await _shareChannel.invokeMethod('setBaseUrl', {'url': url});
    } catch (_) {
      // ignore
    }
  }

  Future<void> _saveUrl() async {
    final prefs = await SharedPreferences.getInstance();
    final u = _normUrl();
    await prefs.setString(_prefsKey, u);
    await prefs.setString(_prefsTargetKey, _targetRel);
    await _syncUrlToShareExtension(u);
  }

  /// 取某台主机已固定的证书指纹（没有就返回空串 = 还没固定）
  Future<String> _fpFor(String url) async {
    final prefs = await SharedPreferences.getInstance();
    return (prefs.getString(_fpKey(url)) ?? '').trim();
  }

  /// 点「证书指纹」这一行 → 忘记当前主机的指纹（电脑端重装证书后用）
  Future<void> _forgetFp() async {
    final url = _normUrl();
    if (url.isEmpty) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_fpKey(url));
    _toast('已忘记这台主机的证书指纹，下次连接会重新记录');
  }

  Future<void> _rememberFp(String url, String? fp) async {
    final norm = (fp ?? '').trim().toUpperCase();
    if (norm.isEmpty) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_fpKey(url), norm);
  }

  /// 把一台主机加进常用列表（按地址去重，更新时间与显示名）
  Future<void> _rememberHost(String url, String name) async {
    final norm = url.trim();
    var list = _hosts.where((h) => h.url != norm).toList();
    list.insert(
      0,
      SavedHost(url: norm, name: name.isEmpty ? norm : name, lastUsed: DateTime.now().millisecondsSinceEpoch),
    );
    setState(() => _hosts = list);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefsHostsKey, jsonEncode(list.map((e) => e.toJson()).toList()));
  }

  Future<void> _removeHost(SavedHost h) async {
    final wasActive = _urlCtrl.text.trim() == h.url && _conn == ConnState.reachable;
    final list = _hosts.where((e) => e.url != h.url).toList();
    setState(() {
      _hosts = list;
      if (wasActive) {
        _conn = ConnState.unknown;
        _ping = null;
        _connMsg = null;
        _saveRoot = null;
      }
    });
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefsHostsKey, jsonEncode(list.map((e) => e.toJson()).toList()));
    if (wasActive) {
      await prefs.remove(_prefsKey);
    }
  }

  Future<void> _useHost(SavedHost h) async {
    _urlCtrl.text = h.url;
    setState(() => _addrExpanded = false);
    await _testConnection();
  }

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(msg), duration: const Duration(seconds: 2)));
  }

  /// 指纹太长，界面上显示前 8 后 8 位；完整值在电脑端窗口能看到
  static String _shortFp(String fp) {
    final f = fp.trim().toUpperCase();
    if (f.length <= 20) return f;
    return '${f.substring(0, 8)}…${f.substring(f.length - 8)}';
  }

  String _normUrl() {
    var u = _urlCtrl.text.trim();
    if (u.isEmpty) return u;
    if (!u.startsWith('http://') && !u.startsWith('https://')) u = 'https://$u';
    return u;
  }

  // ---------- 连通性测试 ----------
  Future<void> _testConnection() async {
    final url = _normUrl();
    if (url.isEmpty) {
      _toast('先填电脑地址');
      return;
    }
    setState(() {
      _conn = ConnState.testing;
      _connMsg = null;
      _ping = null;
    });

    try {
      final api = BridgeApi(url, fingerprint: await _fpFor(url));
      final p = await api.ping();
      if (!mounted) return;

      if (!p.isPhoneBridge) {
        setState(() {
          _conn = ConnState.wrongHost;
          _connMsg = '连上了，但它不是 Phone Bridge。请确认地址是电脑窗口里那一串。';
        });
        return;
      }

      // 拿到配置里的保存根目录 + 电脑端落盘规则
      String root = '';
      var rules = <Map<String, dynamic>>[];
      try {
        final cfg = await api.config();
        root = (cfg['root'] ?? '').toString();
        final rawRules = cfg['rules'];
        if (rawRules is List) {
          rules = rawRules
              .whereType<Map>()
              .map((e) => e.map((k, v) => MapEntry(k.toString(), v)))
              .toList();
        }
      } catch (_) {}

      // 证书指纹：首次记录，之后校验（变了就说明不是原来那台/被换了证书）
      final newFp = BridgeApi.normalizeFingerprint(p.certFingerprint);
      if (newFp.isNotEmpty) {
        final oldFp = await _fpFor(url);
        if (oldFp.isNotEmpty && oldFp != newFp) {
          if (!mounted) return;
          setState(() {
            _conn = ConnState.wrongHost;
            _connMsg = '⚠ 证书指纹变了：这台电脑可能不是之前那台，或有人在中间。旧 $oldFp 新 $newFp';
          });
          return;
        }
        await _rememberFp(url, newFp);
      }

      if (!mounted) return;
      // 老版本电脑端（协议 < 3）部分功能不可用，给个提示
      final oldServer = p.protocol < 3;
      setState(() {
        _conn = ConnState.reachable;
        _ping = p;
        _saveRoot = root;
        _computerRules = rules;
        _connMsg = oldServer
            ? '目的主机在线，确认是「${p.name}」。⚠ 电脑端版本较旧（协议 v${p.protocol}），请更新电脑端'
            : '目的主机在线，确认是「${p.name}」。';
      });
      await _saveUrl();
      await _rememberHost(url, p.name);
      await _loadFs();
    } on SocketException {
      if (!mounted) return;
      setState(() {
        _conn = ConnState.unreachable;
        _connMsg = '找不到这台主机：连不上。检查地址、Wi-Fi 是否同一个、电脑端窗口是否还开着。';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _conn = ConnState.unreachable;
        _connMsg = '连不上：$e';
      });
    }
  }

  // ---------- 目标路径 ----------
  String get _absTarget {
    if (_targetRel.isEmpty || _targetRel == '__root__') return _saveRoot ?? '';
    return _saveRoot == null ? _targetRel : '$_saveRoot\\$_targetRel';
  }

  String get _displayTarget {
    if (_targetRel.isEmpty) return '默认分类（图片 / 文件）';
    if (_targetRel == '__root__') return '保存根目录';
    return _targetRel;
  }

  static String _normalizeFsPath(String p) => p.replaceAll('/', '\\');

  Future<void> _pickTarget() async {
    if (_saveRoot == null || _saveRoot!.isEmpty) {
      _toast('先测一次连通性，才能读到电脑上的目录');
      return;
    }
    final api = BridgeApi(_normUrl(), fingerprint: await _fpFor(_normUrl()));
    FsListing listing;
    try {
      final start = (_targetRel.isEmpty || _targetRel == '__root__')
          ? _normalizeFsPath(_saveRoot!)
          : _normalizeFsPath('$_saveRoot\\$_targetRel');
      listing = await api.listDir(start);
    } catch (e) {
      _toast('读不到目录：$e');
      return;
    }

    if (!mounted) return;
    final chosen = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => _DirPickerSheet(api: api, initial: listing, root: _saveRoot ?? ''),
    );
    if (chosen == null) return;

    var rel = '';
    final root = _normalizeFsPath(_saveRoot ?? '');
    final normChosen = _normalizeFsPath(chosen);
    if (normChosen == root) {
      rel = '__root__';
    } else if (normChosen.toLowerCase().startsWith(root.toLowerCase())) {
      rel = normChosen.substring(root.length).replaceAll(RegExp(r'^[\\/]+'), '');
    } else {
      rel = '';
    }

    setState(() => _targetRel = rel);
    await _saveUrl();
  }

  // ---------- 电脑 → 手机：下载文件 ----------
  /// 图片保存到相册，其他文件保存到手机「文件」目录（App 沙箱）。
  Future<void> _runDownload(FsItem item) async {
    if (_conn != ConnState.reachable) {
      _toast('先测试连通性');
      return;
    }
    final api = BridgeApi(_normUrl(), fingerprint: await _fpFor(_normUrl()));
    _toast('正在下载 ${item.name} …');
    try {
      final dl = await api.downloadFile(item.path);
      if (dl.isImage) {
        // 图片 → 相册
        try {
          await Gal.putImage(dl.path, album: 'Phone Bridge');
          _toast('已保存到相册：${dl.name}');
        } catch (e) {
          _toast('保存相册失败：$e');
        }
      } else {
        // 其他文件 → 手机「文件」目录（App 文档目录，iPhone 可在「文件」App 里看到）
        final dir = await getApplicationDocumentsDirectory();
        final out = File('${dir.path}/${dl.name}');
        await File(dl.path).copy(out.path);
        _toast('已保存到文件：${out.path}');
      }
      try {
        await File(dl.path).delete();
      } catch (_) {}
      setState(() {
        _reverseHistory.insert(
          0,
          UploadRecord(dl.name, dl.isImage ? '相册' : '文件', dl.size, DateTime.now()),
        );
      });
    } catch (e) {
      _toast('下载失败：$e');
    }
  }

  /// 打开电脑上的文件选择器（含文件），选一个下载
  Future<void> _pickFromPc() async {
    if (_saveRoot == null || _saveRoot!.isEmpty) {
      _toast('先测一次连通性，才能读到电脑上的文件');
      return;
    }
    final api = BridgeApi(_normUrl(), fingerprint: await _fpFor(_normUrl()));
    FsListing listing;
    try {
      listing = await api.listDir(
        _normalizeFsPath(_saveRoot!),
        includeFiles: true,
      );
    } catch (e) {
      _toast('读不到目录：$e');
      return;
    }
    if (!mounted) return;
    final picked = await showModalBottomSheet<FsItem>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => _FilePickerSheet(api: api, initial: listing, root: _saveRoot ?? ''),
    );
    if (picked == null) return;
    await _runDownload(picked);
  }

  // ---------- 上传 ----------
  Future<void> _runUpload(List<String> paths, {List<String>? names}) async {
    if (_conn != ConnState.reachable) {
      _toast('先测试连通性，确认目的主机在线');
      return;
    }
    final api = BridgeApi(_normUrl(), fingerprint: await _fpFor(_normUrl()));
    setState(() {
      _uploading = true;
      _progress = 0;
    });

    for (var i = 0; i < paths.length; i++) {
      final p = paths[i];
      final display = (names != null && i < names.length) ? names[i] : null;
      final baseName = display ?? p.split(Platform.pathSeparator).last.split('/').last;
      setState(() => _progressName = baseName);
      try {
        final res = await api.uploadFile(
          p,
          displayName: display,
          target: _targetRel,
          resumeOf: _resumeIds[p],
          onProgress: (v) => setState(() => _progress = v),
          onProgress2: (uid, _) {
            // 记住这块传到了哪个 uploadId；失败时下次点同一文件可以续传
            if (uid.isNotEmpty) _resumeIds[p] = uid;
          },
        );
        _resumeIds.remove(p); // 传完清掉
        setState(() {
          _history.insert(0, UploadRecord(res.name, res.dir, res.size, DateTime.now()));
        });
      } catch (e) {
        setState(() {
          _history.insert(0, UploadRecord(baseName, '-', 0, DateTime.now(), ok: false, error: '$e', path: p));
        });
      }
    }
    if (!mounted) return;
    setState(() {
      _uploading = false;
      _progressName = '';
    });
  }

  /// 重试一条失败的上传记录（会从断点续传）
  Future<void> _retryRecord(UploadRecord r) async {
    final p = r.path;
    if (p == null) return;
    setState(() => _history.remove(r));
    await _runUpload([p], names: [r.name]);
  }

  /// 选一个文件夹：扫描出「表」→ 发清单 → 逐个文件按 relPath 传
  Future<void> _pickFolder() async {
    if (_conn != ConnState.reachable) {
      _toast('先测试连通性');
      return;
    }
    final dirPath = await FilePicker.platform.getDirectoryPath();
    if (dirPath == null || dirPath.isEmpty) return;

    final dir = Directory(dirPath);
    final folderName = dir.uri.pathSegments.where((s) => s.isNotEmpty).last;
    if (folderName.isEmpty) {
      _toast('拿不到文件夹名字');
      return;
    }

    // 扫描目录：生成 [{relPath, size}]
    final files = <Map<String, dynamic>>[];
    await for (final ent in dir.list(recursive: true, followLinks: false)) {
      if (ent is File) {
        final rel = ent.path.substring(dirPath.length).replaceAll('\\', '/').replaceFirst(RegExp(r'^/'), '');
        files.add({'relPath': rel, 'size': await ent.length()});
      }
    }
    if (files.isEmpty) {
      _toast('这个文件夹是空的');
      return;
    }

    final api = BridgeApi(_normUrl(), fingerprint: await _fpFor(_normUrl()));
    // (1) 先把「表」发过去，让接收方确认
    try {
      await api.folderPlan(folderName, files);
    } catch (e) {
      _toast('文件夹清单被拒：$e');
      return;
    }
    _toast('已发送清单：$folderName（${files.length} 个文件）');

    // (2) 逐个文件按 relPath 上传
    setState(() {
      _uploading = true;
      _progress = 0;
      _progressName = '$folderName（0/${files.length}）';
    });
    var done = 0;
    for (final f in files) {
      final rel = f['relPath'] as String;
      final full = '$dirPath/$rel'.replaceAll('\\', '/');
      setState(() => _progressName = '$folderName（${done + 1}/${files.length}）$rel');
      try {
        final res = await api.uploadFile(
          full,
          displayName: rel.split('/').last,
          folder: folderName,
          relPath: rel,
          onProgress: (v) => setState(() => _progress = v),
          onProgress2: (uid, _) { if (uid.isNotEmpty) _resumeIds[full] = uid; },
        );
        _resumeIds.remove(full);
        setState(() {
          _history.insert(0, UploadRecord(res.name, res.dir, res.size, DateTime.now()));
        });
      } catch (e) {
        setState(() {
          _history.insert(0, UploadRecord(rel, '-', 0, DateTime.now(), ok: false, error: '$e', path: full));
        });
      }
      done++;
    }
    if (!mounted) return;
    setState(() {
      _uploading = false;
      _progressName = '';
    });
  }

  Future<void> _pickImages() async {
    final list = await _picker.pickMultiImage();
    if (list.isEmpty) return;
    await _runUpload(list.map((x) => x.path).toList());
  }

  Future<void> _pickFiles() async {
    final res = await FilePicker.platform.pickFiles(allowMultiple: true);
    if (res == null) return;
    final paths = res.files.where((f) => f.path != null).map((f) => f.path!).toList();
    final names = res.files.where((f) => f.path != null).map((f) => f.name).toList();
    await _runUpload(paths, names: names);
  }

  @override
  void dispose() {
    _urlCtrl.dispose();
    super.dispose();
  }

  // ---------- 界面 ----------
  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final inDetail = _tabIndex == 0 && _detailHost != null;
    return Scaffold(
      backgroundColor: cs.surface,
      appBar: AppBar(
        backgroundColor: cs.surface,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        titleSpacing: inDetail ? 0 : 16,
        leading: inDetail
            ? IconButton(
                icon: const Icon(Icons.arrow_back_rounded),
                onPressed: () => setState(() => _detailHost = null),
              )
            : null,
        title: inDetail
            ? Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    _detailHost!.name,
                    style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  Text(
                    _detailHost!.url,
                    style: theme.textTheme.labelSmall?.copyWith(color: cs.onSurfaceVariant),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              )
            : Row(
                children: [
                  Container(
                    width: 34,
                    height: 34,
                    decoration: BoxDecoration(
                      color: cs.primaryContainer,
                      borderRadius: BorderRadius.circular(11),
                    ),
                    child: Icon(Icons.swap_horiz_rounded, color: cs.onPrimaryContainer, size: 20),
                  ),
                  const SizedBox(width: 10),
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        _tabIndex == 0 ? 'Phone Bridge' : (_tabIndex == 1 ? '内容' : '我的'),
                        style: theme.textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.w700,
                          letterSpacing: -0.3,
                        ),
                      ),
                      Text(
                        _tabIndex == 0
                            ? '局域网直连 · 不经云端'
                            : (_tabIndex == 1 ? '中转文件与收藏' : '设备信息与设置'),
                        style: theme.textTheme.labelSmall?.copyWith(color: cs.onSurfaceVariant),
                      ),
                    ],
                  ),
                ],
              ),
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: 16),
            child: Center(child: _statusPill(theme)),
          ),
        ],
      ),
      body: SafeArea(
        child: IndexedStack(
          index: _tabIndex,
          children: [
            _connectTab(theme),
            _contentTab(theme),
            _mineTab(theme),
          ],
        ),
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _tabIndex,
        onDestinationSelected: (i) => setState(() => _tabIndex = i),
        destinations: const [
          NavigationDestination(
            icon: Icon(Icons.computer_outlined),
            selectedIcon: Icon(Icons.computer_rounded),
            label: '连接',
          ),
          NavigationDestination(
            icon: Icon(Icons.folder_outlined),
            selectedIcon: Icon(Icons.folder_rounded),
            label: '内容',
          ),
          NavigationDestination(
            icon: Icon(Icons.person_outline_rounded),
            selectedIcon: Icon(Icons.person_rounded),
            label: '我的',
          ),
        ],
      ),
    );
  }

  // ================= 通用组件 =================

  Widget _panel(ThemeData theme, {required Widget child, EdgeInsets? padding}) {
    final cs = theme.colorScheme;
    return Container(
      width: double.infinity,
      padding: padding ?? const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLowest,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: cs.outlineVariant),
      ),
      child: child,
    );
  }

  Widget _sectionHeader(ThemeData theme, String title, String subtitle, IconData icon) {
    final cs = theme.colorScheme;
    return Row(
      children: [
        Icon(icon, size: 17, color: cs.primary),
        const SizedBox(width: 8),
        Text(title, style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700)),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            subtitle,
            style: theme.textTheme.labelSmall?.copyWith(color: cs.onSurfaceVariant),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ],
    );
  }

  Widget _statusPill(ThemeData theme) {
    final cs = theme.colorScheme;
    final Color bg;
    final Color fg;
    final String label;
    final IconData icon;
    switch (_conn) {
      case ConnState.reachable:
        bg = cs.primaryContainer;
        fg = cs.onPrimaryContainer;
        label = '已连接';
        icon = Icons.check_rounded;
        break;
      case ConnState.wrongHost:
        bg = cs.errorContainer;
        fg = cs.onErrorContainer;
        label = '主机不符';
        icon = Icons.error_outline_rounded;
        break;
      case ConnState.unreachable:
        bg = cs.errorContainer;
        fg = cs.onErrorContainer;
        label = '离线';
        icon = Icons.wifi_off_rounded;
        break;
      case ConnState.testing:
        bg = cs.secondaryContainer;
        fg = cs.onSecondaryContainer;
        label = '检测中';
        icon = Icons.sync_rounded;
        break;
      default:
        bg = cs.surfaceContainerHighest;
        fg = cs.onSurfaceVariant;
        label = '未连接';
        icon = Icons.wifi_rounded;
    }
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(999)),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 14, color: fg),
          const SizedBox(width: 5),
          Text(label,
              style: theme.textTheme.labelSmall?.copyWith(color: fg, fontWeight: FontWeight.w600)),
        ],
      ),
    );
  }

  Widget _emptyState(ThemeData theme, IconData icon, String title, String desc) {
    final cs = theme.colorScheme;
    return _panel(
      theme,
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 28),
      child: Column(
        children: [
          Container(
            width: 52,
            height: 52,
            decoration: BoxDecoration(
              color: cs.surfaceContainerHigh,
              borderRadius: BorderRadius.circular(17),
            ),
            child: Icon(icon, color: cs.onSurfaceVariant, size: 26),
          ),
          const SizedBox(height: 14),
          Text(title, style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600)),
          const SizedBox(height: 6),
          Text(
            desc,
            style: theme.textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant),
            textAlign: TextAlign.center,
          ),
        ],
      ),
    );
  }

  // ================= 第一栏：连接 =================

  Widget _connectTab(ThemeData theme) {
    if (_detailHost != null) return _hostDetailPage(theme, _detailHost!);
    return _hostListPage(theme);
  }

  Widget _hostListPage(ThemeData theme) {
    final cs = theme.colorScheme;
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
      children: [
        _sectionHeader(theme, '我的电脑', '选一台进入传输详情', Icons.dns_rounded),
        const SizedBox(height: 10),
        if (_hosts.isEmpty)
          _emptyState(
            theme,
            Icons.computer_outlined,
            '还没有主机',
            '点下面「自动发现」在同一 Wi-Fi 里找电脑，\n或「添加新主机」手填一次地址。',
          )
        else
          ..._hosts.map((h) => _hostTile(h, theme)),
        const SizedBox(height: 18),
        _sectionHeader(theme, '添加主机', '发现或手填', Icons.add_link_rounded),
        const SizedBox(height: 10),
        _panel(
          theme,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (_addrExpanded)
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _urlCtrl,
                        decoration: InputDecoration(
                          labelText: '电脑地址',
                          hintText: 'https://192.168.1.x:8765',
                          isDense: true,
                          filled: true,
                          fillColor: cs.surfaceContainerHigh,
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(12),
                            borderSide: BorderSide(color: cs.outlineVariant),
                          ),
                          enabledBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(12),
                            borderSide: BorderSide(color: cs.outlineVariant),
                          ),
                        ),
                        keyboardType: TextInputType.url,
                        autocorrect: false,
                      ),
                    ),
                    const SizedBox(width: 8),
                    FilledButton.icon(
                      onPressed: _conn == ConnState.testing ? null : _testConnection,
                      icon: _conn == ConnState.testing
                          ? const SizedBox(
                              width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                          : const Icon(Icons.link_rounded, size: 18),
                      label: const Text('测试'),
                      style: FilledButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                      ),
                    ),
                  ],
                )
              else
                Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  children: [
                    FilledButton.tonalIcon(
                      onPressed: () => setState(() => _addrExpanded = true),
                      icon: const Icon(Icons.add_link_rounded, size: 18),
                      label: const Text('添加新主机'),
                    ),
                    FilledButton.tonalIcon(
                      onPressed: _discovering ? null : _discover,
                      icon: _discovering
                          ? const SizedBox(
                              width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                          : const Icon(Icons.travel_explore_rounded, size: 18),
                      label: const Text('自动发现'),
                    ),
                  ],
                ),
              if (_connMsg != null) ...[
                const SizedBox(height: 10),
                Text(_connMsg!, style: theme.textTheme.bodySmall?.copyWith(color: cs.error)),
              ],
              const SizedBox(height: 10),
              Text(
                '电脑端要先打开「启动桌面应用.bat」，手机和电脑在同一个 Wi-Fi / 热点下。',
                style: theme.textTheme.labelSmall?.copyWith(color: cs.onSurfaceVariant),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Future<void> _openHostDetail(SavedHost h) async {
    setState(() => _detailHost = h);
    await _useHost(h);
  }

  Widget _hostDetailPage(ThemeData theme, SavedHost h) {
    final cs = theme.colorScheme;
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
      children: [
        _statusCard(theme),
        const SizedBox(height: 20),
        if (_conn == ConnState.reachable) ...[
          _sectionHeader(theme, '传输', '文件自动按类型归类', Icons.swap_vert_rounded),
          const SizedBox(height: 10),
          if (_uploading) _progressCard(theme) else _actionGrid(theme),
          const SizedBox(height: 20),
          _targetCard(theme),
        ] else
          _emptyState(
            theme,
            Icons.lock_outline_rounded,
            '先连上这台电脑',
            '确认电脑端服务已启动、网络可达后，\n点右上角状态重新测试。',
          ),
        const SizedBox(height: 20),
        Row(
          children: [
            Expanded(
              child: OutlinedButton.icon(
                onPressed: _testConnection,
                icon: const Icon(Icons.refresh_rounded, size: 18),
                label: const Text('重新测试'),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: OutlinedButton.icon(
                onPressed: () {
                  setState(() => _detailHost = null);
                  _removeHost(h);
                },
                icon: const Icon(Icons.delete_outline_rounded, size: 18),
                label: const Text('移除主机'),
              ),
            ),
          ],
        ),
        if (_history.isNotEmpty || _reverseHistory.isNotEmpty) ...[
          const SizedBox(height: 22),
          _sectionHeader(theme, '本次记录', '本次会话的传输结果', Icons.history_rounded),
          const SizedBox(height: 10),
          ..._history.map((r) => _historyTile(r, showStar: true)),
          if (_reverseHistory.isNotEmpty) ...[
            Padding(
              padding: const EdgeInsets.only(left: 2, top: 6, bottom: 6),
              child: Text('从电脑收到',
                  style: theme.textTheme.labelMedium?.copyWith(color: cs.onSurfaceVariant)),
            ),
            ..._reverseHistory.map((r) => _historyTile(r, showStar: true)),
          ],
        ],
        const SizedBox(height: 24),
      ],
    );
  }

  Widget _statusCard(ThemeData theme) {
    final cs = theme.colorScheme;
    final statusColor = switch (_conn) {
      ConnState.reachable => cs.primary,
      ConnState.wrongHost => cs.error,
      ConnState.unreachable => cs.error,
      ConnState.testing => cs.secondary,
      _ => cs.onSurfaceVariant,
    };
    final label = switch (_conn) {
      ConnState.reachable => '目的主机在线',
      ConnState.wrongHost => '不是 Phone Bridge',
      ConnState.unreachable => '找不到主机',
      ConnState.testing => '测试中…',
      _ => '未测试',
    };
    final statusIcon = switch (_conn) {
      ConnState.reachable => Icons.wifi_rounded,
      ConnState.wrongHost => Icons.error_outline_rounded,
      ConnState.unreachable => Icons.wifi_off_rounded,
      ConnState.testing => Icons.sync_rounded,
      _ => Icons.wifi_find_rounded,
    };
    return _panel(
      theme,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 42,
                height: 42,
                decoration: BoxDecoration(
                  color: cs.surfaceContainerHigh,
                  borderRadius: BorderRadius.circular(13),
                ),
                child: Icon(statusIcon, color: statusColor, size: 22),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(label,
                        style: theme.textTheme.titleMedium
                            ?.copyWith(fontWeight: FontWeight.w700, color: statusColor)),
                    const SizedBox(height: 2),
                    Text(
                      _ping == null ? '连接一台电脑后即可传输' : (_ping!.hostname.isEmpty ? '已连通' : _ping!.hostname),
                      style: theme.textTheme.labelSmall?.copyWith(color: cs.onSurfaceVariant),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
            ],
          ),
          if (_connMsg != null) ...[
            const SizedBox(height: 10),
            Text(_connMsg!, style: theme.textTheme.bodySmall?.copyWith(color: statusColor)),
          ],
          if (_ping != null) ...[
            const SizedBox(height: 14),
            _detailsBlock(theme),
          ],
        ],
      ),
    );
  }

  Widget _detailsBlock(ThemeData theme) {
    final cs = theme.colorScheme;
    final p = _ping!;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(14),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _infoLine(theme, '主机名', p.hostname),
          _infoLine(theme, '系统', p.os),
          _infoLine(theme, '服务地址', p.address.isEmpty ? '-' : '${p.address}:${p.port}'),
          _infoLine(theme, '你的手机 IP', p.clientIp),
          _infoLine(theme, '协议版本', 'v${p.protocol}'),
          _infoLine(theme, '连接', p.https ? 'HTTPS（已加密）' : 'HTTP（未加密）'),
          if (p.certFingerprint.isNotEmpty)
            _infoLine(theme, '证书指纹', _shortFp(p.certFingerprint), onTap: _forgetFp),
        ],
      ),
    );
  }

  Widget _hostTile(SavedHost h, ThemeData theme) {
    final cs = theme.colorScheme;
    final active = _urlCtrl.text.trim() == h.url && _conn == ConnState.reachable;
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      decoration: BoxDecoration(
        color: active ? cs.primaryContainer : cs.surfaceContainerLowest,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: active ? cs.primary : cs.outlineVariant),
      ),
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(16),
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: _conn == ConnState.testing ? null : () => _openHostDetail(h),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
            child: Row(
              children: [
                Container(
                  width: 38,
                  height: 38,
                  decoration: BoxDecoration(
                    color: active ? cs.primary : cs.surfaceContainerHigh,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Icon(Icons.computer_rounded,
                      color: active ? cs.onPrimary : cs.primary, size: 20),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(h.name,
                          style: theme.textTheme.bodyMedium
                              ?.copyWith(fontWeight: FontWeight.w600, color: active ? cs.onPrimaryContainer : cs.onSurface)),
                      const SizedBox(height: 2),
                      Text(h.url,
                          style: theme.textTheme.labelSmall
                              ?.copyWith(color: active ? cs.onPrimaryContainer : cs.onSurfaceVariant),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis),
                    ],
                  ),
                ),
                Icon(Icons.chevron_right_rounded,
                    size: 20, color: active ? cs.onPrimaryContainer : cs.onSurfaceVariant),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _infoLine(ThemeData theme, String k, String v, {VoidCallback? onTap}) {
    final cs = theme.colorScheme;
    final row = Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          SizedBox(
              width: 76,
              child: Text(k, style: theme.textTheme.labelSmall?.copyWith(color: cs.onSurfaceVariant))),
          Expanded(
            child: Text(v.isEmpty ? '-' : v,
                style: theme.textTheme.labelMedium?.copyWith(fontWeight: FontWeight.w500),
                maxLines: 1,
                overflow: TextOverflow.ellipsis),
          ),
          if (onTap != null) Icon(Icons.chevron_right_rounded, size: 15, color: cs.onSurfaceVariant),
        ],
      ),
    );
    return onTap == null ? row : InkWell(onTap: onTap, borderRadius: BorderRadius.circular(8), child: row);
  }

  // ================= 传输动作 =================

  Widget _actionGrid(ThemeData theme) {
    return Column(
      children: [
        Row(
          children: [
            Expanded(
              child: _actionTile(theme,
                  icon: Icons.photo_library_rounded,
                  title: '选图片',
                  subtitle: '相册多选',
                  primary: true,
                  onTap: _pickImages),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: _actionTile(theme,
                  icon: Icons.insert_drive_file_rounded,
                  title: '选文件',
                  subtitle: '任意类型',
                  onTap: _pickFiles),
            ),
          ],
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: _actionTile(theme,
                  icon: Icons.folder_copy_rounded,
                  title: '传文件夹',
                  subtitle: '保留目录结构',
                  onTap: _pickFolder),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: _actionTile(theme,
                  icon: Icons.download_rounded,
                  title: '从电脑下载',
                  subtitle: '图片进相册',
                  onTap: _pickFromPc),
            ),
          ],
        ),
      ],
    );
  }

  Widget _actionTile(ThemeData theme,
      {required IconData icon,
      required String title,
      required String subtitle,
      bool primary = false,
      VoidCallback? onTap}) {
    final cs = theme.colorScheme;
    final bg = primary ? cs.primaryContainer : cs.surfaceContainerLowest;
    final fg = primary ? cs.onPrimaryContainer : cs.onSurface;
    final iconBg = primary ? cs.primary : cs.secondaryContainer;
    final iconFg = primary ? cs.onPrimary : cs.onSecondaryContainer;
    return Material(
      color: bg,
      borderRadius: BorderRadius.circular(18),
      child: InkWell(
        borderRadius: BorderRadius.circular(18),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: primary ? Colors.transparent : cs.outlineVariant),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: 34,
                height: 34,
                decoration: BoxDecoration(color: iconBg, borderRadius: BorderRadius.circular(11)),
                child: Icon(icon, size: 18, color: iconFg),
              ),
              const SizedBox(height: 12),
              Text(title,
                  style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600, color: fg),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis),
              const SizedBox(height: 2),
              Text(subtitle,
                  style: theme.textTheme.labelSmall
                      ?.copyWith(color: primary ? fg : cs.onSurfaceVariant),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis),
            ],
          ),
        ),
      ),
    );
  }

  Widget _progressCard(ThemeData theme) {
    final cs = theme.colorScheme;
    return _panel(
      theme,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.cloud_upload_rounded, color: cs.primary, size: 20),
              const SizedBox(width: 8),
              Expanded(
                  child: Text('正在传输',
                      style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600))),
              Text('${(_progress * 100).toStringAsFixed(0)}%',
                  style: theme.textTheme.labelLarge
                      ?.copyWith(color: cs.primary, fontWeight: FontWeight.w700)),
            ],
          ),
          const SizedBox(height: 4),
          Text(_progressName,
              style: theme.textTheme.labelSmall?.copyWith(color: cs.onSurfaceVariant),
              maxLines: 1,
              overflow: TextOverflow.ellipsis),
          const SizedBox(height: 12),
          ClipRRect(
            borderRadius: BorderRadius.circular(999),
            child: LinearProgressIndicator(
              value: _progress == 0 ? null : _progress,
              minHeight: 8,
              backgroundColor: cs.surfaceContainerHighest,
            ),
          ),
        ],
      ),
    );
  }

  Widget _targetCard(ThemeData theme) {
    final cs = theme.colorScheme;
    final rules = _computerRules;
    return _panel(
      theme,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.rule_folder_rounded, color: cs.primary, size: 20),
              const SizedBox(width: 8),
              Expanded(
                  child: Text('电脑落盘规则',
                      style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600))),
              TextButton.icon(
                onPressed: _pickTarget,
                icon: const Icon(Icons.edit_outlined, size: 16),
                label: const Text('另存到指定处'),
              ),
            ],
          ),
          const SizedBox(height: 2),
          Text('文件到了电脑，自动按类型归到这些文件夹，不用每次选：',
              style: theme.textTheme.labelSmall?.copyWith(color: cs.onSurfaceVariant)),
          const SizedBox(height: 12),
          if (rules.isEmpty)
            Text('（读不到规则）',
                style: theme.textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant))
          else
            ...rules.map((r) {
              final name = (r['name'] ?? '').toString();
              final list = (r['match'] as List? ?? []).map((e) => e.toString()).toList();
              final ext = list.length > 3 ? '${list.take(3).join(' ')} …' : list.join(' ');
              final dir = (r['dir'] ?? '').toString();
              return Container(
                margin: const EdgeInsets.only(bottom: 8),
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                decoration: BoxDecoration(
                    color: cs.surfaceContainerHigh, borderRadius: BorderRadius.circular(13)),
                child: Row(
                  children: [
                    Icon(_ruleIcon(name), size: 18, color: cs.primary),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(name,
                              style: theme.textTheme.labelMedium?.copyWith(fontWeight: FontWeight.w600)),
                          Text(ext,
                              style: theme.textTheme.labelSmall?.copyWith(color: cs.onSurfaceVariant),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    Icon(Icons.arrow_forward_rounded, size: 14, color: cs.onSurfaceVariant),
                    const SizedBox(width: 6),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 96),
                      child: Text(dir,
                          style: theme.textTheme.labelSmall
                              ?.copyWith(fontWeight: FontWeight.w700, color: cs.primary),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          textAlign: TextAlign.right),
                    ),
                  ],
                ),
              );
            }),
          if (_targetRel.isNotEmpty) ...[
            const SizedBox(height: 2),
            Text('当前手动指定：$_displayTarget',
                style: theme.textTheme.labelSmall?.copyWith(color: cs.tertiary)),
          ],
          const SizedBox(height: 10),
          Text('改规则：改电脑上 phone-bridge/server/rules.json 后重启服务。',
              style: theme.textTheme.labelSmall?.copyWith(color: cs.onSurfaceVariant)),
        ],
      ),
    );
  }

  IconData _ruleIcon(String name) {
    if (name.contains('图片')) return Icons.image_outlined;
    if (name.contains('文档')) return Icons.description_outlined;
    if (name.contains('压缩')) return Icons.folder_zip_outlined;
    if (name.contains('音视频')) return Icons.audiotrack_outlined;
    return Icons.insert_drive_file_outlined;
  }

  // ================= 第二栏：内容 =================

  /// 读取电脑端保存目录（含文件），供「内容」页直接展示
  Future<void> _loadFs([String? path]) async {
    if (_saveRoot == null || _saveRoot!.isEmpty) return;
    setState(() {
      _fsLoading = true;
      _fsError = null;
    });
    try {
      final api = BridgeApi(_normUrl(), fingerprint: await _fpFor(_normUrl()));
      final listing = await api.listDir(
        _normalizeFsPath(path ?? _saveRoot!),
        includeFiles: true,
      );
      if (!mounted) return;
      setState(() => _fsListing = listing);
    } catch (e) {
      if (mounted) setState(() => _fsError = '$e');
    } finally {
      if (mounted) setState(() => _fsLoading = false);
    }
  }

  /// 电脑文件浏览器：直接列出目录和文件，不用弹选择框
  Widget _fsBrowser(ThemeData theme) {
    final cs = theme.colorScheme;
    final listing = _fsListing;
    return _panel(
      theme,
      padding: const EdgeInsets.fromLTRB(14, 14, 14, 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.folder_open_rounded, color: cs.primary, size: 20),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('电脑上的文件',
                        style: theme.textTheme.labelLarge?.copyWith(fontWeight: FontWeight.w600)),
                    Text(listing?.path ?? (_saveRoot ?? '未连接电脑'),
                        style: theme.textTheme.labelSmall?.copyWith(color: cs.onSurfaceVariant),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis),
                  ],
                ),
              ),
              if (_fsLoading)
                const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
              else
                IconButton(
                  tooltip: '刷新',
                  onPressed: _conn == ConnState.reachable ? () => _loadFs() : null,
                  icon: const Icon(Icons.refresh_rounded, size: 18),
                ),
            ],
          ),
          if (listing != null && listing.parent.isNotEmpty) ...[
            const SizedBox(height: 2),
            TextButton.icon(
              onPressed: _fsLoading ? null : () => _loadFs(listing.parent),
              icon: const Icon(Icons.arrow_upward_rounded, size: 16),
              label: const Text('上一级'),
            ),
          ],
          if (_fsError != null) ...[
            const SizedBox(height: 6),
            Text(_fsError!, style: theme.textTheme.labelSmall?.copyWith(color: cs.error)),
          ],
          const SizedBox(height: 4),
          if (listing == null)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 18),
              child: Center(
                child: Text(
                  _conn == ConnState.reachable ? '点右上角刷新，载入电脑上的文件' : '先在「连接」里连上电脑',
                  style: theme.textTheme.labelSmall?.copyWith(color: cs.onSurfaceVariant),
                ),
              ),
            )
          else if (listing.items.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 18),
              child: Center(
                child: Text('这个目录里没有文件',
                    style: theme.textTheme.labelSmall?.copyWith(color: cs.onSurfaceVariant)),
              ),
            )
          else
            ...listing.items.map((it) => _fsTile(it, theme)),
          const SizedBox(height: 4),
          Text('点文件即下载：图片进相册，其他进「文件」',
              style: theme.textTheme.labelSmall?.copyWith(color: cs.onSurfaceVariant)),
        ],
      ),
    );
  }

  Widget _fsTile(FsItem it, ThemeData theme) {
    final cs = theme.colorScheme;
    return ListTile(
      dense: true,
      contentPadding: EdgeInsets.zero,
      leading: Icon(
        it.isDir
            ? Icons.folder_outlined
            : (it.isImage ? Icons.image_outlined : Icons.insert_drive_file_outlined),
        color: it.isDir ? cs.tertiary : cs.primary,
        size: 20,
      ),
      title: Text(it.name,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: theme.textTheme.bodySmall?.copyWith(fontWeight: FontWeight.w500)),
      subtitle: it.isDir
          ? null
          : Text(
              it.isImage ? '图片 · ${_fmtSize(it.size)} · 存相册' : '${_fmtSize(it.size)} · 存「文件」',
              style: theme.textTheme.labelSmall?.copyWith(color: cs.onSurfaceVariant),
            ),
      trailing: Icon(it.isDir ? Icons.chevron_right_rounded : Icons.download_outlined,
          size: 18, color: cs.onSurfaceVariant),
      onTap: _fsLoading
          ? null
          : (it.isDir ? () => _loadFs(it.path) : () => _runDownload(it)),
    );
  }

  Widget _contentTab(ThemeData theme) {
    final cs = theme.colorScheme;
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
      children: [
        Row(
          children: [
            Expanded(
              child: _contentChip(theme, 0, Icons.swap_vert_rounded, '中转文件', _history.length + _reverseHistory.length),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: _contentChip(theme, 1, Icons.star_outline_rounded, '星标文件', _starred.length),
            ),
          ],
        ),
        const SizedBox(height: 16),
        if (_contentSubIndex == 0) ...[
          _sectionHeader(theme, '中转文件', '本次会话的传输记录', Icons.swap_vert_rounded),
          const SizedBox(height: 10),
          _fsBrowser(theme),
          const SizedBox(height: 16),
          if (_history.isEmpty && _reverseHistory.isEmpty)
            _emptyState(theme, Icons.inbox_outlined, '还没有中转文件',
                '连上电脑后传几个文件，\n这里会列出本次会话的传输记录。')
          else ...[
            ..._history.map((r) => _historyTile(r, showStar: true)),
            if (_reverseHistory.isNotEmpty) ...[
              Padding(
                padding: const EdgeInsets.only(left: 2, top: 6, bottom: 6),
                child: Text('从电脑收到',
                    style: theme.textTheme.labelMedium?.copyWith(color: cs.onSurfaceVariant)),
              ),
              ..._reverseHistory.map((r) => _historyTile(r, showStar: true)),
            ],
          ],
        ] else ...[
          _sectionHeader(theme, '星标文件', '点记录右侧星标即可收藏', Icons.star_outline_rounded),
          const SizedBox(height: 10),
          if (_starred.isEmpty)
            _emptyState(theme, Icons.star_border_rounded, '还没有星标文件',
                '在「中转文件」里点记录右侧的星标，\n收藏会一直保留在手机上。')
          else
            ..._starred.map((f) => _starredTile(f, theme)),
        ],
      ],
    );
  }

  Widget _contentChip(ThemeData theme, int idx, IconData icon, String label, int count) {
    final cs = theme.colorScheme;
    final active = _contentSubIndex == idx;
    return Material(
      color: active ? cs.primaryContainer : cs.surfaceContainerLowest,
      borderRadius: BorderRadius.circular(16),
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: () => setState(() => _contentSubIndex = idx),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 14),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: active ? cs.primary : cs.outlineVariant),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, size: 18, color: active ? cs.onPrimaryContainer : cs.primary),
              const SizedBox(width: 8),
              Text(label,
                  style: theme.textTheme.labelLarge?.copyWith(
                      fontWeight: FontWeight.w600,
                      color: active ? cs.onPrimaryContainer : cs.onSurface)),
              const SizedBox(width: 6),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: active ? cs.primary : cs.surfaceContainerHigh,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text('$count',
                    style: theme.textTheme.labelSmall
                        ?.copyWith(color: active ? cs.onPrimary : cs.onSurfaceVariant)),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _saveStarred() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefsStarredKey, jsonEncode(_starred.map((e) => e.toJson()).toList()));
  }

  bool _isStarred(String name) => _starred.any((f) => f.name == name);

  Future<void> _toggleStar(UploadRecord r) async {
    setState(() {
      if (_isStarred(r.name)) {
        _starred.removeWhere((f) => f.name == r.name);
      } else {
        _starred.insert(0, StarredFile(name: r.name, dir: r.dir, size: r.size, path: r.path));
      }
    });
    await _saveStarred();
    _toast(_isStarred(r.name) ? '已加入星标' : '已取消星标');
  }

  Widget _starredTile(StarredFile f, ThemeData theme) {
    final cs = theme.colorScheme;
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLowest,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: cs.outlineVariant),
      ),
      child: ListTile(
        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        leading: Container(
          width: 32,
          height: 32,
          decoration: BoxDecoration(
            color: cs.tertiaryContainer,
            borderRadius: BorderRadius.circular(10),
          ),
          child: Icon(Icons.star_rounded, size: 18, color: cs.onTertiaryContainer),
        ),
        title: Text(f.name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w500)),
        subtitle: Text('${f.dir} · ${_fmtSize(f.size)}',
            style: theme.textTheme.labelSmall?.copyWith(color: cs.onSurfaceVariant)),
        trailing: IconButton(
          tooltip: '取消星标',
          icon: const Icon(Icons.star_border_rounded, size: 20),
          onPressed: () async {
            setState(() => _starred.removeWhere((e) => e.name == f.name));
            await _saveStarred();
          },
        ),
      ),
    );
  }

  // ================= 第三栏：我的 =================

  Widget _mineTab(ThemeData theme) {
    final cs = theme.colorScheme;
    final totalSent = _history.length;
    final totalRecv = _reverseHistory.length;
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
      children: [
        _panel(
          theme,
          child: Column(
            children: [
              Container(
                width: 56,
                height: 56,
                decoration: BoxDecoration(
                  color: cs.primaryContainer,
                  borderRadius: BorderRadius.circular(18),
                ),
                child: Icon(Icons.phone_iphone_rounded, color: cs.onPrimaryContainer, size: 28),
              ),
              const SizedBox(height: 12),
              Text('我的设备',
                  style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700)),
              const SizedBox(height: 4),
              Text('Phone Bridge 手机端 · 协议 v${_ping?.protocol ?? 5}',
                  style: theme.textTheme.labelSmall?.copyWith(color: cs.onSurfaceVariant)),
            ],
          ),
        ),
        const SizedBox(height: 16),
        Row(
          children: [
            Expanded(child: _metricCard(theme, '本次已传', '$totalSent', Icons.upload_rounded)),
            const SizedBox(width: 10),
            Expanded(child: _metricCard(theme, '收到', '$totalRecv', Icons.download_rounded)),
            const SizedBox(width: 10),
            Expanded(child: _metricCard(theme, '星标', '${_starred.length}', Icons.star_rounded)),
          ],
        ),
        const SizedBox(height: 20),
        _sectionHeader(theme, '连接信息', '当前会话状态', Icons.info_outline_rounded),
        const SizedBox(height: 10),
        _panel(
          theme,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _infoLine(theme, '连接状态', _connLabel()),
              _infoLine(theme, '当前主机', _detailHost?.name ?? (_hosts.isEmpty ? '-' : _hosts.first.name)),
              _infoLine(theme, '你的手机 IP', _ping?.clientIp ?? '-'),
              _infoLine(theme, '常用主机', '${_hosts.length} 台'),
              if (_ping != null && _ping!.certFingerprint.isNotEmpty)
                _infoLine(theme, '证书指纹', _shortFp(_ping!.certFingerprint), onTap: _forgetFp),
            ],
          ),
        ),
        const SizedBox(height: 20),
        _sectionHeader(theme, '设置', '点击展开', Icons.settings_outlined),
        const SizedBox(height: 10),
        _panel(
          theme,
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: Column(
            children: [
              ListTile(
                leading: Icon(Icons.settings_outlined, color: cs.primary, size: 20),
                title: Text('设置界面', style: theme.textTheme.bodyMedium),
                subtitle: Text(_showSettings ? '已展开' : '证书、主机与收藏管理',
                    style: theme.textTheme.labelSmall?.copyWith(color: cs.onSurfaceVariant)),
                trailing: Icon(_showSettings ? Icons.expand_less_rounded : Icons.expand_more_rounded,
                    color: cs.onSurfaceVariant),
                onTap: () => setState(() => _showSettings = !_showSettings),
              ),
              if (_showSettings) ...[
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.fingerprint_rounded, size: 20),
                  title: Text('忘记证书指纹', style: theme.textTheme.bodyMedium),
                  subtitle: Text('电脑端重装证书后使用',
                      style: theme.textTheme.labelSmall?.copyWith(color: cs.onSurfaceVariant)),
                  onTap: _forgetFp,
                ),
                ListTile(
                  leading: const Icon(Icons.delete_sweep_outlined, size: 20),
                  title: Text('清空常用主机', style: theme.textTheme.bodyMedium),
                  subtitle: Text('当前 ${_hosts.length} 台',
                      style: theme.textTheme.labelSmall?.copyWith(color: cs.onSurfaceVariant)),
                  onTap: _clearHosts,
                ),
                ListTile(
                  leading: const Icon(Icons.star_border_rounded, size: 20),
                  title: Text('清空星标文件', style: theme.textTheme.bodyMedium),
                  subtitle: Text('当前 ${_starred.length} 个',
                      style: theme.textTheme.labelSmall?.copyWith(color: cs.onSurfaceVariant)),
                  onTap: _clearStarred,
                ),
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.info_outline_rounded, size: 20),
                  title: Text('关于', style: theme.textTheme.bodyMedium),
                  subtitle: Text('v1.0 · 局域网直连，不经云端',
                      style: theme.textTheme.labelSmall?.copyWith(color: cs.onSurfaceVariant)),
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 24),
        Center(
          child: Text('Phone Bridge v1.0 · 协议 v5',
              style: theme.textTheme.labelSmall?.copyWith(color: cs.onSurfaceVariant)),
        ),
      ],
    );
  }

  String _connLabel() => switch (_conn) {
        ConnState.reachable => '已连接',
        ConnState.wrongHost => '主机不符',
        ConnState.unreachable => '离线',
        ConnState.testing => '检测中',
        _ => '未连接',
      };

  Widget _metricCard(ThemeData theme, String label, String value, IconData icon) {
    final cs = theme.colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 14),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(14),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 16, color: cs.primary),
          const SizedBox(height: 8),
          Text(value,
              style: theme.textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w700, color: cs.onSurface)),
          const SizedBox(height: 2),
          Text(label, style: theme.textTheme.labelSmall?.copyWith(color: cs.onSurfaceVariant)),
        ],
      ),
    );
  }

  Future<void> _clearHosts() async {
    setState(() {
      _hosts = [];
      _detailHost = null;
      _conn = ConnState.unknown;
      _ping = null;
      _connMsg = null;
      _saveRoot = null;
    });
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_prefsHostsKey);
    await prefs.remove(_prefsKey);
    _toast('已清空常用主机');
  }

  Future<void> _clearStarred() async {
    setState(() => _starred.clear());
    await _saveStarred();
    _toast('已清空星标文件');
  }

  // ================= 记录条目 =================

  Widget _historyTile(UploadRecord r, {bool showStar = false}) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final ok = r.ok;
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLowest,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: cs.outlineVariant),
      ),
      child: ListTile(
        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        leading: Container(
          width: 32,
          height: 32,
          decoration: BoxDecoration(
            color: ok ? cs.primaryContainer : cs.errorContainer,
            borderRadius: BorderRadius.circular(10),
          ),
          child: Icon(ok ? Icons.check_rounded : Icons.error_outline_rounded,
              size: 18, color: ok ? cs.onPrimaryContainer : cs.onErrorContainer),
        ),
        title: Text(r.name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w500)),
        subtitle: Text(
          ok ? '${r.dir} · ${_fmtSize(r.size)} · ${_hhmm(r.at)}' : '失败：${r.error}',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: theme.textTheme.labelSmall?.copyWith(color: cs.onSurfaceVariant),
        ),
        trailing: ok
            ? (showStar
                ? IconButton(
                    tooltip: _isStarred(r.name) ? '取消星标' : '加入星标',
                    icon: Icon(_isStarred(r.name) ? Icons.star_rounded : Icons.star_border_rounded,
                        size: 20,
                        color: _isStarred(r.name) ? cs.tertiary : cs.onSurfaceVariant),
                    onPressed: () => _toggleStar(r),
                  )
                : null)
            : IconButton(
                tooltip: '重试',
                icon: const Icon(Icons.refresh_rounded, size: 20),
                onPressed: r.path == null ? null : () => _retryRecord(r),
              ),
        onTap: ok
            ? () async {
                await Clipboard.setData(ClipboardData(text: r.name));
                _toast('已复制文件名');
              }
            : (r.path == null ? null : () => _retryRecord(r)),
      ),
    );
  }

  static String _hhmm(DateTime t) {
    final h = t.hour.toString().padLeft(2, '0');
    final m = t.minute.toString().padLeft(2, '0');
    return '$h:$m';
  }

  static String _fmtSize(int n) => _fmtSizeGlobal(n);
}

/// 全局字节格式化（供多个界面复用）
String _fmtSizeGlobal(int n) {
  if (n < 1024) return '$n B';
  if (n < 1024 * 1024) return '${(n / 1024).toStringAsFixed(1)} KB';
  return '${(n / 1024 / 1024).toStringAsFixed(1)} MB';
}

/// 电脑目录选择器（BottomSheet）
class _DirPickerSheet extends StatefulWidget {
  const _DirPickerSheet({required this.api, required this.initial, required this.root});

  final BridgeApi api;
  final FsListing initial;
  final String root;

  @override
  State<_DirPickerSheet> createState() => _DirPickerSheetState();
}

class _DirPickerSheetState extends State<_DirPickerSheet> {
  late FsListing _cur;
  bool _loading = false;
  String? _err;

  @override
  void initState() {
    super.initState();
    _cur = widget.initial;
  }

  Future<void> _open(String path) async {
    setState(() {
      _loading = true;
      _err = null;
    });
    try {
      final listing = await widget.api.listDir(path);
      if (!mounted) return;
      setState(() => _cur = listing);
    } catch (e) {
      if (!mounted) return;
      setState(() => _err = '$e');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return SafeArea(
      child: Padding(
        padding: EdgeInsets.only(
          left: 16,
          right: 16,
          top: 16,
          bottom: MediaQuery.of(context).viewInsets.bottom + 16,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text('选择目标文件夹', style: theme.textTheme.titleMedium),
                ),
                TextButton(
                  onPressed: () => Navigator.pop(context, _cur.path),
                  child: const Text('就用这个'),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              _cur.path.isEmpty ? '请选择' : _cur.path,
              style: theme.textTheme.bodySmall?.copyWith(color: Colors.grey),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                if (_cur.parent.isNotEmpty)
                  TextButton.icon(
                    onPressed: _loading ? null : () => _open(_cur.parent),
                    icon: const Icon(Icons.arrow_upward, size: 18),
                    label: const Text('上一级'),
                  ),
                TextButton.icon(
                  onPressed: _loading
                      ? null
                      : () async {
                          final root = widget.root;
                          if (root.isNotEmpty) await _open(root);
                        },
                  icon: const Icon(Icons.home_outlined, size: 18),
                  label: const Text('保存根目录'),
                ),
                const Spacer(),
                if (_loading)
                  const SizedBox(
                      width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)),
              ],
            ),
            if (_err != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(_err!, style: TextStyle(color: theme.colorScheme.error)),
              ),
            const Divider(height: 1),
            Flexible(
              child: _cur.items.isEmpty
                  ? Padding(
                      padding: const EdgeInsets.symmetric(vertical: 28),
                      child: Center(
                        child: Text('这里没有子文件夹', style: theme.textTheme.bodySmall),
                      ),
                    )
                  : ListView.separated(
                      shrinkWrap: true,
                      itemCount: _cur.items.length,
                      separatorBuilder: (_, __) => const Divider(height: 1),
                      itemBuilder: (_, i) {
                        final it = _cur.items[i];
                        return ListTile(
                          leading: const Icon(Icons.folder_outlined, color: Colors.amber),
                          title: Text(it.name),
                          onTap: _loading ? null : () => _open(it.path),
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

/// 电脑文件选择器（BottomSheet）——电脑 → 手机 反向传输时选文件
class _FilePickerSheet extends StatefulWidget {
  const _FilePickerSheet({required this.api, required this.initial, required this.root});

  final BridgeApi api;
  final FsListing initial;
  final String root;

  @override
  State<_FilePickerSheet> createState() => _FilePickerSheetState();
}

class _FilePickerSheetState extends State<_FilePickerSheet> {
  late FsListing _cur;
  bool _loading = false;
  String? _err;

  @override
  void initState() {
    super.initState();
    _cur = widget.initial;
  }

  Future<void> _open(String path) async {
    setState(() {
      _loading = true;
      _err = null;
    });
    try {
      final listing = await widget.api.listDir(path, includeFiles: true);
      if (!mounted) return;
      setState(() => _cur = listing);
    } catch (e) {
      if (!mounted) return;
      setState(() => _err = '$e');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return SafeArea(
      child: Padding(
        padding: EdgeInsets.only(
          left: 16,
          right: 16,
          top: 16,
          bottom: MediaQuery.of(context).viewInsets.bottom + 16,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('从电脑选文件', style: theme.textTheme.titleMedium),
            const SizedBox(height: 6),
            Text(
              _cur.path.isEmpty ? '请选择' : _cur.path,
              style: theme.textTheme.bodySmall?.copyWith(color: Colors.grey),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                if (_cur.parent.isNotEmpty)
                  TextButton.icon(
                    onPressed: _loading ? null : () => _open(_cur.parent),
                    icon: const Icon(Icons.arrow_upward, size: 18),
                    label: const Text('上一级'),
                  ),
                TextButton.icon(
                  onPressed: _loading ? null : () => _open(widget.root),
                  icon: const Icon(Icons.home_outlined, size: 18),
                  label: const Text('保存根目录'),
                ),
                const Spacer(),
                if (_loading)
                  const SizedBox(
                      width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)),
              ],
            ),
            if (_err != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(_err!, style: TextStyle(color: theme.colorScheme.error)),
              ),
            const Divider(height: 1),
            Flexible(
              child: _cur.items.isEmpty
                  ? Padding(
                      padding: const EdgeInsets.symmetric(vertical: 28),
                      child: Center(
                        child: Text('这里没有文件或子文件夹', style: theme.textTheme.bodySmall),
                      ),
                    )
                  : ListView.separated(
                      shrinkWrap: true,
                      itemCount: _cur.items.length,
                      separatorBuilder: (_, __) => const Divider(height: 1),
                      itemBuilder: (_, i) {
                        final it = _cur.items[i];
                        if (it.isDir) {
                          return ListTile(
                            leading: const Icon(Icons.folder_outlined, color: Colors.amber),
                            title: Text(it.name),
                            onTap: _loading ? null : () => _open(it.path),
                          );
                        }
                        return ListTile(
                          leading: Icon(
                            it.isImage
                                ? Icons.image_outlined
                                : Icons.insert_drive_file_outlined,
                          ),
                          title: Text(it.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                          subtitle: Text(
                            it.isImage
                                ? '图片 · 保存到相册'
                                : '${_fmtSize(it.size)} · 保存到「文件」',
                            style: theme.textTheme.bodySmall,
                          ),
                          trailing: const Icon(Icons.download_outlined),
                          onTap: _loading ? null : () => Navigator.pop(context, it),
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

String _fmtSize(int n) => _fmtSizeGlobal(n);
