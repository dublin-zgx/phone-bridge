import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart' as io_http;

/// 与服务端约定：小块直接一次传，大块分块传。
const int chunkSize = 512 * 1024; // 512KB

/// ping 时带的前缀，服务端会原样回显，用来确认「是不是它」。
const String protoPrefix = 'phone-bridge';

/// UDP 自动发现（手机开热点、电脑连热点时电脑 IP 会变，靠它自己找）
const int discoveryPort = 8766;
const String discoveryMagic = 'PHONE-BRIDGE-DISCOVER-V1';

/// 一台被发现的手机端主机
class DiscoveredHost {
  final String url;
  final String name;
  final List<String> addresses;

  DiscoveredHost({required this.url, required this.name, required this.addresses});
}

/// 上传结果
class UploadResult {
  final String name;
  final String dir;
  final String path;
  final int size;
  final String time;

  UploadResult({
    required this.name,
    required this.dir,
    required this.path,
    required this.size,
    required this.time,
  });

  factory UploadResult.fromJson(Map<String, dynamic> j) => UploadResult(
        name: j['name'] ?? '',
        dir: j['dir'] ?? '',
        path: j['path'] ?? '',
        size: j['size'] ?? 0,
        time: j['time'] ?? '',
      );
}

/// 连通性探测结果
class PingResult {
  final bool isPhoneBridge;
  final String app;
  final int protocol;
  final String name;
  final String hostname;
  final String os;
  final String address;
  final String clientIp;
  final String greeting;
  final String serverTime;
  final int port;
  final List<String> allAddresses;
  final bool https;
  final String certFingerprint;

  PingResult({
    required this.isPhoneBridge,
    required this.app,
    required this.protocol,
    required this.name,
    required this.hostname,
    required this.os,
    required this.address,
    required this.clientIp,
    required this.greeting,
    required this.serverTime,
    required this.port,
    required this.allAddresses,
    required this.https,
    required this.certFingerprint,
  });

  factory PingResult.fromJson(Map<String, dynamic> j) => PingResult(
        isPhoneBridge: j['isPhoneBridge'] == true,
        app: (j['app'] ?? '').toString(),
        protocol: _toInt(j['protocol']),
        name: (j['name'] ?? '').toString(),
        hostname: (j['hostname'] ?? '').toString(),
        os: (j['os'] ?? '').toString(),
        address: (j['address'] ?? '').toString(),
        clientIp: (j['clientIp'] ?? '').toString(),
        greeting: (j['greeting'] ?? '').toString(),
        serverTime: (j['serverTime'] ?? '').toString(),
        port: _toInt(j['port']),
        allAddresses: ((j['allAddresses'] as List?) ?? [])
            .map((e) => e.toString())
            .toList(),
        https: _toBool(j['https']),
        certFingerprint: (j['certFingerprint'] ?? '').toString(),
      );

  /// 对方是不是「比较新的」Phone Bridge（协议版本 >= 3）
  bool get isModern => protocol >= 3;
}

/// 把任意值转成 int（兼容 JSON 里可能出现的字符串/浮点数）
int _toInt(dynamic v) {
  if (v is int) return v;
  if (v is num) return v.toInt();
  if (v is String) return int.tryParse(v) ?? 0;
  return 0;
}

/// 把任意值转成 bool
bool _toBool(dynamic v) {
  if (v is bool) return v;
  if (v is num) return v != 0;
  if (v is String) return v == '1' || v.toLowerCase() == 'true';
  return false;
}

/// 带重试的异步执行：网络抖动/超时自动重试（指数退避）。
/// [retries] 最多重试几次；[baseDelay] 首次等待毫秒，逐次翻倍。
Future<T> _withRetry<T>(Future<T> Function() fn, {int retries = 3, int baseDelay = 400}) async {
  var attempt = 0;
  while (true) {
    try {
      return await fn();
    } catch (e) {
      attempt++;
      if (attempt > retries) rethrow;
      await Future.delayed(Duration(milliseconds: baseDelay * attempt));
    }
  }
}

/// 目录列表项
class FsItem {
  final String name;
  final String path;
  final bool isDir;
  final int size;
  final bool isImage;

  FsItem({
    required this.name,
    required this.path,
    required this.isDir,
    this.size = 0,
    this.isImage = false,
  });

  factory FsItem.fromJson(Map<String, dynamic> j) => FsItem(
        name: (j['name'] ?? '').toString(),
        path: (j['path'] ?? '').toString(),
        isDir: j['isDir'] == true,
        size: j['size'] is int ? j['size'] : 0,
        isImage: j['isImage'] == true,
      );
}

/// 下载结果（电脑 → 手机）
class DownloadResult {
  final String name;
  final bool isImage;
  final int size;
  final String path;

  DownloadResult({
    required this.name,
    required this.isImage,
    required this.size,
    required this.path,
  });
}

class FsListing {
  final String path;
  final String parent;
  final String root;
  final List<FsItem> items;

  FsListing({
    required this.path,
    required this.parent,
    required this.root,
    required this.items,
  });

  factory FsListing.fromJson(Map<String, dynamic> j) => FsListing(
        path: (j['path'] ?? '').toString(),
        parent: (j['parent'] ?? '').toString(),
        root: (j['root'] ?? '').toString(),
        items: (j['items'] as List? ?? [])
            .map((e) => FsItem.fromJson(e as Map<String, dynamic>))
            .toList(),
      );
}

class BridgeApi {
  BridgeApi(this.baseUrl, {this.fingerprint});

  /// 期望的证书 SHA-256 指纹（大写十六进制）。给定时做「证书固定」：
  /// 只信任指纹与它一致的那张证书。为空时（http，或首次尚未拿到指纹）不校验。
  final String? fingerprint;

  http.Client? _client;

  /// 带证书固定的 http 客户端（仅 https 时需要）。
  http.Client get _http => _client ??= _buildClient();

  http.Client _buildClient() {
    final b = baseUrl.endsWith('/') ? baseUrl.substring(0, baseUrl.length - 1) : baseUrl;
    if (!b.startsWith('https://')) return http.Client();

    final expected = (fingerprint ?? '').trim().toUpperCase();
    final hc = HttpClient();
    hc.badCertificateCallback = (X509Certificate cert, String host, int port) {
      if (expected.isEmpty) return true; // 还没固定（首次）→ 先放行，拿到指纹后再固定
      try {
        final digest = crypto.sha256.convert(cert.der).toString().toUpperCase();
        return digest == expected;
      } catch (_) {
        return false;
      }
    };
    return io_http.IOClient(hc);
  }

  /// 把字符串形式的证书指纹规范化（去空格/冒号、大写）
  static String normalizeFingerprint(String? fp) {
    if (fp == null) return '';
    return fp.replaceAll(RegExp(r'[\s:]'), '').toUpperCase();
  }

  /// 解析服务端响应体为 Map；不是 JSON 就返回 null（别让界面崩）。
  static Map<String, dynamic>? _decodeJson(List<int> bytes) {
    if (bytes.isEmpty) return null;
    try {
      final v = jsonDecode(utf8.decode(bytes));
      if (v is Map) return v.cast<String, dynamic>();
    } catch (_) {}
    return null;
  }

  final String baseUrl;

  Uri _u(String path, [Map<String, String>? q]) {
    final b = baseUrl.endsWith('/') ? baseUrl.substring(0, baseUrl.length - 1) : baseUrl;
    final uri = Uri.parse('$b$path');
    return q == null ? uri : uri.replace(queryParameters: q);
  }

  /// 连通性探测：目的主机在不在、是不是它。
  Future<PingResult> ping() async {
    final r = await _http
        .get(_u('/api/ping', {'proto': protoPrefix}))
        .timeout(const Duration(seconds: 3));
    final j = _decodeJson(r.bodyBytes);
    if (j == null) {
      throw Exception('返回的不是 JSON（对端可能不是 Phone Bridge）');
    }
    return PingResult.fromJson(j);
  }

  /// UDP 广播自动发现：手机开热点、电脑连热点时电脑 IP 会变，靠它自己找到。
  /// 往 255.255.255.255 和本机子网广播地址各发一问，等 1.2 秒收应答。
  static Future<List<DiscoveredHost>> discover({int timeoutMs = 1200}) async {
    final found = <String, DiscoveredHost>{};
    RawDatagramSocket? sock;
    try {
      sock = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      sock.broadcastEnabled = true;
      sock.listen((event) {
        if (event != RawSocketEvent.read) return;
        final dg = sock!.receive();
        if (dg == null) return;
        try {
          final j = jsonDecode(utf8.decode(dg.data)) as Map<String, dynamic>;
          if (j['magic'] != discoveryMagic) return;
          final name = (j['name'] ?? '').toString();
          final port = j['port'] is int ? j['port'] as int : 0;
          final ips = ((j['ips'] as List?) ?? [])
              .map((e) => e.toString())
              .where((s) => s.isNotEmpty)
              .toList();
          // 用「实际收到应答的那个源地址」最可靠——手机走哪个网卡，源地址就是哪个
          final srcIp = dg.address.address;
          final portStr = port > 0 ? '$port' : '8765';
          final useHttps = j['https'] == true;
          final url = '${useHttps ? 'https' : 'http'}://$srcIp:$portStr';
          found[url] = DiscoveredHost(
            url: url,
            name: name.isEmpty ? srcIp : name,
            addresses: ips,
          );
        } catch (_) {}
      });

      final payload = utf8.encode(discoveryMagic);
      // 广播到整个局域网
      sock.send(payload, InternetAddress('255.255.255.255'), discoveryPort);
      // 再对常见子网广播地址各发一份（部分路由器不转发 255.255.255.255）
      for (final sub in ['192.168.0.255', '192.168.1.255', '192.168.2.255', '192.168.3.255', '192.168.4.255', '192.168.43.255']) {
        try {
          sock.send(payload, InternetAddress(sub), discoveryPort);
        } catch (_) {}
      }

      await Future.delayed(Duration(milliseconds: timeoutMs));
    } catch (_) {
      // 发现失败不能拖垮主流程
    } finally {
      try {
        sock?.close();
      } catch (_) {}
    }
    return found.values.toList();
  }

  /// 查询服务端当前配置（保存根目录、默认分类目录）。
  Future<Map<String, dynamic>> config() async {
    final r = await _http.get(_u('/api/config')).timeout(const Duration(seconds: 5));
    return _decodeJson(r.bodyBytes) ?? <String, dynamic>{};
  }

  /// 浏览电脑上的目录（path 为空 = 列出盘符；path = "__root__" = 列出保存根目录）。
  /// [includeFiles] 为 true 时同时列出文件（反向传输选文件用）。
  Future<FsListing> listDir(String path, {bool includeFiles = false}) async {
    final q = <String, String>{};
    if (path.isNotEmpty) q['path'] = path;
    if (includeFiles) q['include_files'] = '1';
    final r = await _http
        .get(_u('/api/fs/list', q.isEmpty ? null : q))
        .timeout(const Duration(seconds: 8));
    final j = _decodeJson(r.bodyBytes);
    if (j == null) throw Exception('服务端返回了无法解析的内容');
    if (j['ok'] != true) {
      throw Exception(j['error'] ?? '无法读取目录');
    }
    return FsListing.fromJson(j);
  }

  /// 上传一个本地文件，返回落盘记录。
  /// [target] 是相对保存根目录的路径（如 "手机传过来/图片"）；
  /// 未给时可传 null 或 ""，服务端按默认图片/文件分类落盘。
  /// [resumeOf] 上次传了一半的 uploadId（断点续传）；不传则新开一次上传。
  ///
  /// 失败自动重试（指数退避），重试时**从上次的 uploadId + offset 续传**，不重发已传块。
  Future<UploadResult> uploadFile(
    String filePath, {
    String? displayName,
    String? target,
    void Function(double)? onProgress,
    String? resumeOf,
    void Function(String uploadId, int offset)? onProgress2,
    String? folder,
    String? relPath,
  }) async {
    final file = File(filePath);
    final total = await file.length();
    final name = displayName ?? _basename(filePath);
    final metaMap = <String, dynamic>{
      'name': name,
      'total': total,
      'target': target ?? '',
    };
    if (folder != null && folder.isNotEmpty) metaMap['folder'] = folder;
    if (relPath != null && relPath.isNotEmpty) metaMap['relPath'] = relPath;
    final meta = jsonEncode(metaMap);
    onProgress2?.call(resumeOf ?? '', 0);

    // 小文件：一次性上传（带重试）
    if (total <= chunkSize) {
      final bytes = await file.readAsBytes();
      final r = await _withRetry(() async {
        return await _http
            .post(
              _u('/api/upload'),
              headers: {
                'X-Pb-Meta': Uri.encodeComponent(meta),
                'Content-Type': 'application/octet-stream',
              },
              body: bytes,
            )
            .timeout(const Duration(seconds: 120));
      });
      final j = _decodeJson(r.bodyBytes) ?? <String, dynamic>{};
      if (j['ok'] != true) throw Exception(j['error'] ?? '上传失败');
      onProgress?.call(1.0);
      return UploadResult.fromJson(
          (j['saved'] as Map?)?.cast<String, dynamic>() ?? <String, dynamic>{});
    }

    // 大文件：分块（支持断点续传 + 每块重试）
    String uploadId = (resumeOf ?? '').trim();
    int offset = 0;

    // 首次（或续传）init：带上旧 uploadId，服务端会告诉我们已收到多少
    final initBody = <String, dynamic>{'name': name, 'total': total, 'target': target ?? ''};
    if (folder != null && folder.isNotEmpty) initBody['folder'] = folder;
    if (relPath != null && relPath.isNotEmpty) initBody['relPath'] = relPath;
    if (uploadId.isNotEmpty) initBody['uploadId'] = uploadId;

    final initJson = await _withRetry(() async {
      final initResp = await _http
          .post(
            _u('/api/upload/init'),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode(initBody),
          )
          .timeout(const Duration(seconds: 15));
      return _decodeJson(initResp.bodyBytes) ?? <String, dynamic>{};
    });
    if (initJson['ok'] != true) throw Exception(initJson['error'] ?? '初始化失败');
    uploadId = (initJson['uploadId'] ?? '').toString();
    if (uploadId.isEmpty) throw Exception('服务端没有返回 uploadId');
    offset = (initJson['received'] is int) ? initJson['received'] as int : 0;
    if (offset > 0) onProgress?.call(offset / total);

    final raf = await file.open(mode: FileMode.read);
    try {
      while (offset < total) {
        await raf.setPosition(offset);
        final chunk = await raf.read(chunkSize);
        if (chunk.isEmpty) break;

        // 每一块都带重试：网络抖动/超时只重发这一块
        final j = await _withRetry(() async {
          final r = await _http
              .post(
                _u('/api/upload/chunk', {'uploadId': uploadId, 'offset': '$offset'}),
                headers: {'Content-Type': 'application/octet-stream'},
                body: chunk,
              )
              .timeout(const Duration(seconds: 120));
          return _decodeJson(r.bodyBytes) ?? <String, dynamic>{};
        });
        if (j['ok'] != true) throw Exception(j['error'] ?? '分块上传失败');
        offset += chunk.length;
        onProgress?.call(offset / total);
        onProgress2?.call(uploadId, offset);
      }
    } finally {
      await raf.close();
    }

    final compJson = await _withRetry(() async {
      final compResp = await _http
          .post(
            _u('/api/upload/complete'),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({'uploadId': uploadId}),
          )
          .timeout(const Duration(seconds: 60));
      return _decodeJson(compResp.bodyBytes) ?? <String, dynamic>{};
    });
    if (compJson['ok'] != true) throw Exception(compJson['error'] ?? '合并失败');
    return UploadResult.fromJson(
        (compJson['saved'] as Map?)?.cast<String, dynamic>() ?? <String, dynamic>{});
  }

  /// 文件夹：先把「表」发过去（接收方确认后再逐个文件按 relPath 上传）。
  Future<Map<String, dynamic>> folderPlan(String folder, List<Map<String, dynamic>> files) async {
    final body = jsonEncode({'folder': folder, 'files': files});
    final j = await _withRetry(() async {
      final r = await _http
          .post(_u('/api/folder/plan'), headers: {'Content-Type': 'application/json'}, body: body)
          .timeout(const Duration(seconds: 20));
      return _decodeJson(r.bodyBytes) ?? <String, dynamic>{};
    });
    if (j['ok'] != true) throw Exception(j['error'] ?? '文件夹清单被拒绝');
    return j;
  }

  static String _basename(String p) {
    final s = p.replaceAll('\\', '/');
    final i = s.lastIndexOf('/');
    return i >= 0 ? s.substring(i + 1) : s;
  }

  /// 下载电脑上的一个文件字节（电脑 → 手机）。
  /// [targetPath] 是电脑上的绝对路径，必须在保存根目录以内（服务端有校验）。
  /// 图片保存到相册、其他文件保存到「文件」由调用方按 isImage 决定。
  Future<DownloadResult> downloadFile(String targetPath) async {
    final r = await _http
        .get(_u('/api/download', {'path': targetPath}))
        .timeout(const Duration(seconds: 60));
    if (r.statusCode != 200) {
      throw Exception('下载失败（${r.statusCode}）');
    }
    final name = Uri.decodeComponent(r.headers['x-pb-name'] ?? _basename(targetPath));
    final isImage = (r.headers['x-pb-is-image'] ?? '0') == '1';
    final bytes = r.bodyBytes;
    final tmp = File('${Directory.systemTemp.path}/pb_dl_${DateTime.now().millisecondsSinceEpoch}_$name');
    await tmp.writeAsBytes(bytes, flush: true);
    return DownloadResult(
      name: name,
      isImage: isImage,
      size: bytes.length,
      path: tmp.path,
    );
  }

  /// 下载并返回原始字节（供保存到相册使用）
  Future<Uint8List> downloadBytes(String targetPath) async {
    final r = await _http
        .get(_u('/api/download', {'path': targetPath}))
        .timeout(const Duration(seconds: 60));
    if (r.statusCode != 200) {
      throw Exception('下载失败（${r.statusCode}）');
    }
    return r.bodyBytes;
  }
}
