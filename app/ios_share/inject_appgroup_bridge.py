#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
给 Flutter 生成的 iOS 工程注入「App Group 共享地址」的桥。

背景：手机端要支持 iOS 分享扩展（从相册/微信分享到 Phone Bridge），扩展需要知道
「电脑地址」；但主 App 的 SharedPreferences 在沙盒里，扩展读不到。
做法：在 AppDelegate.swift 里注册一个 MethodChannel(phone_bridge/share)，
Dart 调 setBaseUrl 时，把地址写进 App Group 的 UserDefaults。
扩展（ShareViewController.swift）读同一个 key。

用法： python3 inject_appgroup_bridge.py <ios_gen 目录> <app_group>
"""
import sys
from pathlib import Path

GROUP = sys.argv[2] if len(sys.argv) > 2 else "com.example.phone_bridge"

BRIDGE_SWIFT = '''
    // ---- Phone Bridge: App Group 共享地址（分享扩展读它）----
    private func pbRegisterShareChannel(_ controller: FlutterViewController) {
        let ch = FlutterMethodChannel(name: "phone_bridge/share", binaryMessenger: controller.binaryMessenger)
        ch.setMethodCallHandler { call, result in
            if call.method == "setBaseUrl", let args = call.arguments as? [String: Any],
               let url = args["url"] as? String {
                if let d = UserDefaults(suiteName: "__GROUP__") {
                    d.set(url, forKey: "flutter.bridge_base_url")
                    d.synchronize()
                }
                result(nil)
            } else {
                result(FlutterMethodNotImplemented)
            }
        }
    }
'''.replace("__GROUP__", GROUP)


def main():
    ios_dir = Path(sys.argv[1] if len(sys.argv) > 1 else "ios")
    appdelegate = ios_dir / "Runner" / "AppDelegate.swift"
    if not appdelegate.exists():
        print(f"找不到 {appdelegate}，跳过（也许 Flutter 版本来结构变了）")
        return 0

    s = appdelegate.read_text(encoding="utf-8")
    if "pbRegisterShareChannel" in s:
        print("AppDelegate 已注入，跳过")
        return 0

    # 找到 didFinishLaunchingWithOptions 里的 controller 变量名
    # 典型模板：
    #   func application(...) -> Bool {
    #     let controller : FlutterViewController = window?.rootViewController as! FlutterViewController
    #     ...
    #     GeneratedPluginRegistrant.register(with: self)
    #     return super.application(...)
    #   }
    import re
    m = re.search(r"let\s+(\w+)\s*:\s*FlutterViewController", s)
    if not m:
        print("找不到 FlutterViewController 变量，跳过注入")
        return 0
    controller = m.group(1)

    # 注入方法到类末尾（在最后一个 } 前）
    idx = s.rstrip().rfind("}")
    if idx < 0:
        print("AppDelegate 结构异常")
        return 1
    injected = s[:idx] + "\n" + BRIDGE_SWIFT + "\n}\n"
    # 在 didFinishLaunching 里调用注册（插在 return super.application 之前）
    m2 = re.search(r"return\s+super\.application", injected)
    if m2:
        call = f"\n    pbRegisterShareChannel({controller})\n"
        injected = injected[: m2.start()] + call + injected[m2.start():]
    else:
        print("找不到 return super.application，仍保留方法定义（但不会调用）")

    appdelegate.write_text(injected, encoding="utf-8")
    print(f"已注入 App Group 桥 → {appdelegate}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
