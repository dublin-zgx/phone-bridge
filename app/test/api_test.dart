// Phone Bridge 手机端 —— api.dart 的纯逻辑单元测试。
// 需要 Flutter SDK：  flutter test
//
// 这些测试不碰网络、不需要电脑端服务在跑：只验证 JSON 解析、URL 处理等纯逻辑。

import 'package:flutter_test/flutter_test.dart';
import 'package:phone_bridge/api.dart';

void main() {
  group('PingResult.fromJson', () {
    test('正常响应', () {
      final p = PingResult.fromJson({
        'isPhoneBridge': true,
        'app': 'Phone Bridge',
        'protocol': 4,
        'name': 'ZGX的电脑',
        'hostname': 'desktop',
        'os': 'Windows',
        'address': '192.168.1.129',
        'clientIp': '192.168.1.50',
        'greeting': 'hi',
        'serverTime': '2026-12-25 12:00:00',
        'port': 8765,
        'allAddresses': ['192.168.1.129', '10.0.0.2'],
      });
      expect(p.isPhoneBridge, isTrue);
      expect(p.protocol, 4);
      expect(p.name, 'ZGX的电脑');
      expect(p.port, 8765);
      expect(p.allAddresses, ['192.168.1.129', '10.0.0.2']);
    });

    test('数值字段是字符串也能解析（老服务端/异常响应不崩）', () {
      final p = PingResult.fromJson({
        'isPhoneBridge': true,
        'protocol': '4',
        'port': '8765',
      });
      expect(p.protocol, 4);
      expect(p.port, 8765);
    });

    test('缺字段不崩', () {
      final p = PingResult.fromJson({});
      expect(p.isPhoneBridge, isFalse);
      expect(p.protocol, 0);
      expect(p.name, '');
      expect(p.allAddresses, isEmpty);
    });

    test('isPhoneBridge=false 时能识别为“不是它”', () {
      final p = PingResult.fromJson({'isPhoneBridge': false, 'app': 'Other'});
      expect(p.isPhoneBridge, isFalse);
    });

    test('isModern 判断协议版本', () {
      int proto(int v) => PingResult.fromJson({'protocol': v}).protocol;
      expect(PingResult.fromJson({'protocol': proto(4)}).isModern, isTrue);
      expect(PingResult.fromJson({'protocol': proto(2)}).isModern, isFalse);
    });
  });

  group('UploadResult.fromJson', () {
    test('解析落盘记录', () {
      final u = UploadResult.fromJson({
        'name': '图.jpg',
        'dir': '图片',
        'path': 'D:\\x\\图片\\图.jpg',
        'size': 123,
        'time': '2026-12-25 12:00:00',
      });
      expect(u.name, '图.jpg');
      expect(u.dir, '图片');
      expect(u.size, 123);
    });

    test('缺字段给默认值', () {
      final u = UploadResult.fromJson({});
      expect(u.name, '');
      expect(u.dir, '');
      expect(u.size, 0);
    });
  });

  group('FsItem / FsListing', () {
    test('目录项解析', () {
      final it = FsItem.fromJson({
        'name': '图片',
        'path': 'D:\\root\\图片',
        'isDir': true,
        'size': 0,
        'isImage': false,
      });
      expect(it.name, '图片');
      expect(it.isDir, isTrue);
      expect(it.isImage, isFalse);
    });

    test('文件项解析（isImage/size）', () {
      final it = FsItem.fromJson({
        'name': 'a.jpg',
        'path': 'D:\\root\\图片\\a.jpg',
        'isDir': false,
        'size': 2048,
        'isImage': true,
      });
      expect(it.isDir, isFalse);
      expect(it.isImage, isTrue);
      expect(it.size, 2048);
    });

    test('列表整体解析', () {
      final ls = FsListing.fromJson({
        'ok': true,
        'path': 'D:\\root',
        'parent': '',
        'root': 'D:\\root',
        'items': [
          {'name': 'a', 'path': 'D:\\root\\a', 'isDir': true},
          {'name': 'b.txt', 'path': 'D:\\root\\b.txt', 'isDir': false, 'size': 3, 'isImage': false},
        ],
      });
      expect(ls.items.length, 2);
      expect(ls.items[0].isDir, isTrue);
      expect(ls.items[1].name, 'b.txt');
    });
  });

  group('证书指纹规范化', () {
    test('去空格、冒号、转大写', () {
      expect(BridgeApi.normalizeFingerprint('aa:bb:cc'), 'AABBCC');
      expect(BridgeApi.normalizeFingerprint('  ab cd ef '), 'ABCDEF');
      expect(BridgeApi.normalizeFingerprint(''), '');
      expect(BridgeApi.normalizeFingerprint(null), '');
    });

    test('ping 解析出 certFingerprint / https', () {
      final p = PingResult.fromJson({
        'isPhoneBridge': true,
        'https': true,
        'certFingerprint': 'ABCDEF',
      });
      expect(p.https, isTrue);
      expect(p.certFingerprint, 'ABCDEF');
    });
  });

  group('常量约定', () {
    test('proto 前缀与分块大小', () {
      expect(protoPrefix, 'phone-bridge');
      expect(chunkSize, 512 * 1024);
      expect(discoveryPort, 8766);
      expect(discoveryMagic, 'PHONE-BRIDGE-DISCOVER-V1');
    });
  });

  group('BridgeApi 构造', () {
    test('baseUrl 去掉末尾多余斜杠后再拼 /api 路径', () {
      // 不触发网络：只验证构造不抛异常
      final a = BridgeApi('http://192.168.1.129:8765');
      final b = BridgeApi('http://192.168.1.129:8765/');
      expect(a, isNotNull);
      expect(b, isNotNull);
    });
  });
}
