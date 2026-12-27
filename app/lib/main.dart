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

    final saved = prefs.getString(_prefsKey);
    if (saved != null && saved.isNotEmpty) {
      _urlCtrl.text = saved;
      _testConnection();
    } else if (_hosts.isNotEmpty) {
      // 有常用主机就直接用最近用的那台自动测
      _urlCtrl.text = _hosts.first.url;
      _testConnection();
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
    return Scaffold(
      appBar: AppBar(title: const Text('Phone Bridge'), centerTitle: false),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            _connectionCard(theme),
            const SizedBox(height: 16),
            if (_conn == ConnState.reachable) ...[
              _targetCard(theme),
              const SizedBox(height: 16),
              _uploadSection(theme),
              const SizedBox(height: 8),
              _folderSection(theme),
              const SizedBox(height: 12),
              _downloadSection(theme),
            ] else
              _lockedHint(theme),
            const SizedBox(height: 20),
            if (_history.isNotEmpty) ...[
              Text('本次已传', style: theme.textTheme.titleSmall),
              const SizedBox(height: 8),
              ..._history.map(_historyTile),
            ],
            if (_reverseHistory.isNotEmpty) ...[
              const SizedBox(height: 16),
              Text('从电脑收到', style: theme.textTheme.titleSmall),
              const SizedBox(height: 8),
              ..._reverseHistory.map(_historyTile),
            ],
            const SizedBox(height: 24),
            Center(
              child: Text(
                'Phone Bridge 手机端 v1.0 · 协议 v5',
                style: theme.textTheme.bodySmall?.copyWith(color: Colors.grey),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _connectionCard(ThemeData theme) {
    final color = switch (_conn) {
      ConnState.reachable => Colors.green,
      ConnState.wrongHost => Colors.orange,
      ConnState.unreachable => Colors.red,
      _ => Colors.grey,
    };
    final label = switch (_conn) {
      ConnState.reachable => '目的主机在线',
      ConnState.wrongHost => '不是 Phone Bridge',
      ConnState.unreachable => '找不到主机',
      ConnState.testing => '测试中…',
      _ => '未测试',
    };

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.wifi_tethering, color: color),
              const SizedBox(width: 8),
              Text(label, style: theme.textTheme.titleMedium?.copyWith(color: color)),
              const Spacer(),
              if (_conn != ConnState.unknown &&
                  _conn != ConnState.testing &&
                  _addrExpanded)
                IconButton(
                  tooltip: '重新测试',
                  icon: const Icon(Icons.refresh),
                  onPressed: _testConnection,
                ),
            ],
          ),
          // 常用发送主机：打开 App 就能看到，点一下直接测连通性，不用每次输地址
          if (_hosts.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text('常用发送主机', style: theme.textTheme.labelLarge?.copyWith(color: Colors.grey)),
            const SizedBox(height: 4),
            ..._hosts.map((h) => _hostTile(h, theme)),
          ],
          const SizedBox(height: 8),
          if (_addrExpanded)
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _urlCtrl,
                    decoration: const InputDecoration(
                      labelText: '电脑地址',
                      hintText: 'https://192.168.1.x:8765',
                      border: OutlineInputBorder(),
                      isDense: true,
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
                      : const Icon(Icons.link),
                  label: const Text('测试'),
                ),
              ],
            )
          else
            Wrap(
              spacing: 4,
              runSpacing: 4,
              children: [
                TextButton.icon(
                  onPressed: () => setState(() => _addrExpanded = true),
                  icon: const Icon(Icons.add_link, size: 18),
                  label: const Text('添加新主机'),
                ),
                TextButton.icon(
                  onPressed: _discovering ? null : _discover,
                  icon: _discovering
                      ? const SizedBox(
                          width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.travel_explore, size: 18),
                  label: const Text('自动发现'),
                ),
                if (_hosts.isNotEmpty && _conn == ConnState.reachable)
                  TextButton.icon(
                    onPressed: _testConnection,
                    icon: const Icon(Icons.refresh, size: 18),
                    label: const Text('重新测试'),
                  ),
              ],
            ),
          if (_connMsg != null) ...[
            const SizedBox(height: 10),
            Text(_connMsg!, style: theme.textTheme.bodySmall?.copyWith(color: color)),
          ],
          if (_ping != null) ...[
            const SizedBox(height: 10),
            _infoLine(theme, '主机名', _ping!.hostname),
            _infoLine(theme, '系统', _ping!.os),
            _infoLine(theme, '服务地址',
                _ping!.address.isEmpty ? '-' : '${_ping!.address}:${_ping!.port}'),
            _infoLine(theme, '你的手机 IP', _ping!.clientIp),
            _infoLine(theme, '协议版本', 'v${_ping!.protocol}'),
            _infoLine(theme, '连接', _ping!.https ? 'HTTPS（已加密）' : 'HTTP（未加密）'),
            if ((_ping!.certFingerprint).isNotEmpty)
              _infoLine(theme, '证书指纹', _shortFp(_ping!.certFingerprint), onTap: _forgetFp),
          ],
          if (_ping == null && _hosts.isEmpty && !_addrExpanded) ...[
            const SizedBox(height: 10),
            Text(
              '还没添加过主机。点「自动发现」找电脑（手机开热点、电脑连热点时最省事），或者点「添加新主机」手填一次地址。',
              style: theme.textTheme.bodySmall?.copyWith(color: Colors.grey),
            ),
          ],
        ],
      ),
    );
  }

  Widget _hostTile(SavedHost h, ThemeData theme) {
    final active = _urlCtrl.text.trim() == h.url && _conn == ConnState.reachable;
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Material(
        color: active ? theme.colorScheme.primaryContainer : theme.colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(12),
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: _conn == ConnState.testing ? null : () => _useHost(h),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            child: Row(
              children: [
                Icon(active ? Icons.computer : Icons.computer_outlined,
                    color: active ? Colors.green : theme.colorScheme.primary),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(h.name, style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600)),
                      Text(h.url, style: theme.textTheme.bodySmall?.copyWith(color: Colors.grey)),
                    ],
                  ),
                ),
                if (active)
                  const Icon(Icons.link, color: Colors.green, size: 18)
                else
                  IconButton(
                    tooltip: '删除这台',
                    icon: const Icon(Icons.delete_outline, size: 18),
                    onPressed: () => _removeHost(h),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _infoLine(ThemeData theme, String k, String v, {VoidCallback? onTap}) {
    final row = Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 92,
            child: Text(k, style: theme.textTheme.bodySmall?.copyWith(color: Colors.grey)),
          ),
          Expanded(
            child: Text(v.isEmpty ? '-' : v, style: theme.textTheme.bodySmall),
          ),
        ],
      ),
    );
    return onTap == null ? row : InkWell(onTap: onTap, child: row);
  }

  Widget _targetCard(ThemeData theme) {
    final rules = _computerRules;
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.folder_outlined, color: theme.colorScheme.primary),
              const SizedBox(width: 8),
              Text('电脑落盘规则', style: theme.textTheme.titleMedium),
              const Spacer(),
              TextButton.icon(
                onPressed: _pickTarget,
                icon: const Icon(Icons.edit_outlined, size: 18),
                label: const Text('另存到指定处'),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            '文件到了电脑，自动按类型归到这些文件夹，不用每次选：',
            style: theme.textTheme.bodySmall?.copyWith(color: Colors.grey),
          ),
          const SizedBox(height: 6),
          if (rules.isEmpty)
            Text('（读不到规则）', style: theme.textTheme.bodySmall?.copyWith(color: Colors.grey))
          else
            ...rules.map((r) {
              final name = (r['name'] ?? '').toString();
              final match = (r['match'] as List? ?? []).map((e) => e.toString()).join(', ');
              final dir = (r['dir'] ?? '').toString();
              return Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: Text(
                        '$name  ($match)',
                        style: theme.textTheme.bodySmall,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    const Icon(Icons.arrow_forward, size: 14, color: Colors.grey),
                    const SizedBox(width: 4),
                    Expanded(
                      child: Text(
                        dir,
                        style: theme.textTheme.bodySmall?.copyWith(
                          fontWeight: FontWeight.w600,
                          color: theme.colorScheme.primary,
                        ),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
              );
            }),
          if (_targetRel.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              '当前手动指定：$_displayTarget',
              style: theme.textTheme.bodySmall?.copyWith(color: Colors.grey),
            ),
          ],
          const SizedBox(height: 8),
          Text(
            '改规则：改电脑上 phone-bridge/server/rules.json 后重启服务。',
            style: theme.textTheme.bodySmall?.copyWith(color: Colors.grey),
          ),
        ],
      ),
    );
  }

  Widget _lockedHint(ThemeData theme) {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Row(
        children: [
          const Icon(Icons.lock_outline, color: Colors.grey),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              '先完成「测试连通性」，确认目的主机在线，才会出现传图片、传文件和目标文件夹。',
              style: theme.textTheme.bodySmall?.copyWith(color: Colors.grey),
            ),
          ),
        ],
      ),
    );
  }

  Widget _uploadSection(ThemeData theme) {
    if (_uploading) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          LinearProgressIndicator(value: _progress == 0 ? null : _progress),
          const SizedBox(height: 8),
          Text('正在传：$_progressName  ${(_progress * 100).toStringAsFixed(0)}%'),
        ],
      );
    }
    return Row(
      children: [
        Expanded(
          child: FilledButton.icon(
            onPressed: _pickImages,
            icon: const Icon(Icons.photo_library),
            label: const Text('选图片'),
            style: FilledButton.styleFrom(padding: const EdgeInsets.symmetric(vertical: 16)),
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: FilledButton.tonalIcon(
            onPressed: _pickFiles,
            icon: const Icon(Icons.folder_open),
            label: const Text('选文件'),
            style: FilledButton.styleFrom(padding: const EdgeInsets.symmetric(vertical: 16)),
          ),
        ),
      ],
    );
  }

  /// 「传文件夹」按钮
  Widget _folderSection(ThemeData theme) {
    return Row(
      children: [
        Expanded(
          child: FilledButton.tonalIcon(
            onPressed: _pickFolder,
            icon: const Icon(Icons.folder_copy_outlined),
            label: const Text('传文件夹'),
            style: FilledButton.styleFrom(padding: const EdgeInsets.symmetric(vertical: 14)),
          ),
        ),
      ],
    );
  }

  /// 电脑 → 手机 的一排按钮
  Widget _downloadSection(ThemeData theme) {
    return Row(
      children: [
        Expanded(
          child: OutlinedButton.icon(
            onPressed: _pickFromPc,
            icon: const Icon(Icons.download_outlined),
            label: const Text('从电脑下载'),
            style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(vertical: 14)),
          ),
        ),
      ],
    );
  }

  Widget _historyTile(UploadRecord r) {
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: ListTile(
        leading: Icon(
          r.ok ? Icons.check_circle : Icons.error,
          color: r.ok ? Colors.green : Colors.red,
        ),
        title: Text(r.name, maxLines: 1, overflow: TextOverflow.ellipsis),
        subtitle: Text(r.ok ? '${r.dir} · ${_fmtSize(r.size)}' : '失败：${r.error}'),
        onTap: r.ok
            ? () async {
                await Clipboard.setData(ClipboardData(text: r.name));
                _toast('已复制文件名');
              }
            : (r.path == null ? null : () => _retryRecord(r)),
        trailing: r.ok
            ? null
            : IconButton(
                tooltip: '重试',
                icon: const Icon(Icons.refresh, size: 20),
                onPressed: r.path == null ? null : () => _retryRecord(r),
              ),
      ),
    );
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
