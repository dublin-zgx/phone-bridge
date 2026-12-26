#!/usr/bin/env bash
# Phone Bridge 手机端：生成 Flutter 平台壳并合入本项目的源码与配置
# 用法：在装了 Flutter SDK 的机器上（macOS / Linux），于 phone-bridge/app 目录的上一层执行：
#   bash app/setup_project.sh
# 会在当前目录生成 phone_bridge/ 工程（含 ios/ 与 android/ 平台壳），并自动合入：
#   - lib/main.dart、lib/api.dart、pubspec.yaml
#   - ios 的 Info.plist 权限键值（合并，不覆盖 Flutter 默认键）
#   - android 的权限与 usesCleartextTraffic
set -euo pipefail

APP_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT="phone_bridge"

if ! command -v flutter >/dev/null 2>&1; then
  echo "找不到 flutter，请先安装 Flutter SDK 并把 bin 加进 PATH"; exit 1
fi

if [ -d "$PROJECT" ]; then
  echo "目录 $PROJECT 已存在，跳过 create（如需重建请先删掉它）"
else
  flutter create --org com.example --project-name phone_bridge "$PROJECT"
fi

# 1) 覆盖 pubspec 与源码
cp "$APP_DIR/pubspec.yaml" "$PROJECT/pubspec.yaml"
mkdir -p "$PROJECT/lib"
cp "$APP_DIR/lib/main.dart" "$APP_DIR/lib/api.dart" "$PROJECT/lib/"
# 也带上单元测试
# 先删掉 flutter create 生成的模板 widget_test.dart（它引用 MyApp，会编译失败）
rm -f "$PROJECT/test/widget_test.dart"
mkdir -p "$PROJECT/test" && cp "$APP_DIR"/test/*.dart "$PROJECT/test/" 2>/dev/null || true

# 2) iOS: 合并 Info.plist 的键（用 PlistBuddy，不需要整份覆盖）
IOS_PLIST="$PROJECT/ios/Runner/Info.plist"
if [ -f "$IOS_PLIST" ]; then
  PB=/usr/libexec/PlistBuddy
  # 显式权限说明
  $PB -c "Delete :NSLocalNetworkUsageDescription" "$IOS_PLIST" 2>/dev/null || true
  $PB -c "Add :NSLocalNetworkUsageDescription string 需要访问局域网，才能把图片和文件传到你的电脑。" "$IOS_PLIST"
  $PB -c "Delete :NSPhotoLibraryUsageDescription" "$IOS_PLIST" 2>/dev/null || true
  $PB -c "Add :NSPhotoLibraryUsageDescription string 需要读取相册，才能选出要传到电脑的图片。" "$IOS_PLIST"
  $PB -c "Delete :NSPhotoLibraryAddUsageDescription" "$IOS_PLIST" 2>/dev/null || true
  $PB -c "Add :NSPhotoLibraryAddUsageDescription string 需要把从电脑下载的图片保存到相册。" "$IOS_PLIST"
  # ATS：允许 http 访问局域网
  $PB -c "Delete :NSAppTransportSecurity" "$IOS_PLIST" 2>/dev/null || true
  $PB -c "Add :NSAppTransportSecurity dict" "$IOS_PLIST"
  $PB -c "Add :NSAppTransportSecurity:NSAllowsArbitraryLoads bool true" "$IOS_PLIST"
  $PB -c "Add :NSAppTransportSecurity:NSAllowsLocalNetworking bool true" "$IOS_PLIST"
  # 文件共享，让下载的文档在「文件」App 里可见
  $PB -c "Delete :UIFileSharingEnabled" "$IOS_PLIST" 2>/dev/null || true
  $PB -c "Add :UIFileSharingEnabled bool true" "$IOS_PLIST"
  $PB -c "Delete :LSSupportsOpeningDocumentsInPlace" "$IOS_PLIST" 2>/dev/null || true
  $PB -c "Add :LSSupportsOpeningDocumentsInPlace bool true" "$IOS_PLIST"
  # Bonjour
  $PB -c "Delete :NSBonjourServices" "$IOS_PLIST" 2>/dev/null || true
  $PB -c "Add :NSBonjourServices array" "$IOS_PLIST"
  $PB -c "Add :NSBonjourServices:0 string _http._tcp" "$IOS_PLIST"
  echo "已合并 iOS Info.plist 权限键"
else
  echo "警告：未找到 $IOS_PLIST，跳过 iOS 配置"
fi

# 3) Android: 在 AndroidManifest 里加权限 + usesCleartextTraffic
ANDROID_MANIFEST="$PROJECT/android/app/src/main/AndroidManifest.xml"
if [ -f "$ANDROID_MANIFEST" ]; then
  python3 - "$ANDROID_MANIFEST" <<'PY'
import re, sys
p = sys.argv[1]
s = open(p, encoding='utf-8').read()
perms = [
    '<uses-permission android:name="android.permission.INTERNET" />',
    '<uses-permission android:name="android.permission.ACCESS_NETWORK_STATE" />',
    '<uses-permission android:name="android.permission.CHANGE_WIFI_MULTICAST_STATE" />',
    '<uses-permission android:name="android.permission.READ_MEDIA_IMAGES" />',
    '<uses-permission android:name="android.permission.READ_EXTERNAL_STORAGE" android:maxSdkVersion="32" />',
]
need = [x for x in perms if x not in s]
if need:
    block = "\n".join("    " + x for x in need) + "\n"
    s = s.replace("<application", block + "\n    <application", 1)
if 'android:usesCleartextTraffic' not in s:
    s = s.replace("<application", '<application\n        android:usesCleartextTraffic="true"', 1)
open(p, 'w', encoding='utf-8').write(s)
print("已合并 Android 权限与 cleartext 配置")
PY
else
  echo "警告：未找到 $ANDROID_MANIFEST，跳过 Android 配置"
fi

# 4) 依赖
cd "$PROJECT"
flutter pub get
echo ""
echo "======== 下一步 ========"
echo "iOS:     open ios/Runner.xcworkspace，选 Team / Bundle ID，连手机点运行"
echo "Android: flutter build apk --release，装 apk"
echo "详细见 app/README.md 与 app/安装指南-无Mac.md"
