# iPhone 端：用 GitHub Actions 编 IPA（不需要 Mac）

路线：**GitHub 的 macOS 运行器编出未签名 ipa → 下载到 Windows → Sideloadly 用你的 Apple ID 签名并装进 iPhone**。
全程不需要苹果电脑。

```
你推代码 → GitHub Actions（macos-latest 虚拟机）
        → flutter build ios --no-codesign
        → 打包成 phone-bridge-ios-unsigned.ipa（Artifact）
                    ↓ 下载
        Windows + Sideloadly + 免费 Apple ID
                    ↓
                 iPhone
```

---

## 第 1 步：把工程推上 GitHub

在 `phone-bridge/` 目录（和 `server/`、`app/` 同级）执行：

```bash
git init
git add .
git commit -m "Phone Bridge"
```

在 GitHub 上新建一个仓库（New repository），然后：

```bash
git remote add origin https://github.com/<你的用户名>/<仓库名>.git
git branch -M main
git push -u origin main
```

**重要：建议仓库设成 Public。** 公开仓库的 GitHub Actions 标准运行器**免费且不限分钟数**；
私有仓库（Free 计划）每月 2000 分钟，而 macOS 运行器按 **10 倍** 计费 —— 一次构建约 10 分钟
就吃掉 100 分钟额度，一个月只够点几次。公开仓库就没这个问题。

> 不想公开？用私有仓库也行，就是别频繁触发，一个月省着点用。

推送后，Actions 会自动跑一次（工作流在 `.github/workflows/ios.yml`）。
以后改了代码想重新编，去仓库的 **Actions** 页 → 点进去 → **Run workflow** 手动触发即可。

---

## 第 2 步：下载 ipa

在 GitHub 的 **Actions** 页点进最近一次成功的构建，页面下方 **Artifacts** 里有一个：

```
phone-bridge-ios-unsigned.zip
```

下载后解压（GitHub 的 artifact 一律包一层 zip），里面就是 `app-unsigned.ipa`。

工作流做了什么（`ios.yml` 里能看到）：
- 在 `macos-latest` 上 `flutter create` 生成 iOS 平台壳；
- 拷入 `app/pubspec.yaml`、`app/lib/*.dart`；
- 用 PlistBuddy 把本项目的 iOS 权限键**合并**进 `Info.plist`（本地网络、相册、文件共享、ATS、Bonjour）；
- 把 Podfile 的部署目标提到 iOS 14（插件要求）；
- `flutter build ios --release --no-codesign`，然后打包成 ipa 传成 artifact（保留 30 天）。

---

## 第 3 步：Windows 上用 Sideloadly 签名安装

1. 装 **网页版**（不是微软商店版）的 iTunes 和 iCloud：https://www.apple.com/itunes/
   （Sideloadly 明确要求网页版；微软商店版要卸载掉）
2. 装 Sideloadly：https://sideloadly.io/ ，Windows 64 位安装包。
3. iPhone 用数据线连电脑，解锁，弹出「信任」点**信任**。
4. 打开 Sideloadly，把 `app-unsigned.ipa` 拖进去，输入你的 Apple ID（免费账号就行）。
5. 点 Start，等它显示 **Done**（会要 Apple ID 的验证码）。
6. **iOS 16 及以上**：首次安装后若提示，去 **设置 → 隐私与安全性 → 开发者模式** 打开并重启手机。
7. 到 **设置 → 通用 → VPN 与设备管理** 里找到你的 Apple ID，点**信任**。
8. 回桌面，图标出现了。

---

## 已知限制（提前知道，不踩坑）

- **免费 Apple ID 签名的 App 只有 7 天有效期**，到期要重新点一次 Sideloadly（手机连着电脑时会自动续）。
- 免费账号**每台设备最多 3 个**自签 App、**10 个 App ID / 7 天**。
- 想长期用：买 Apple Developer Program（$99/年），签名 1 年有效，还能超过 3 个 App。
- 每次重新编出 ipa 后，Sideloadly 用**同一个 Apple ID + 同一个 bundle ID** 重装，才会覆盖旧版、
  保留数据（Sideloadly 默认会改 bundle ID 以允许多开；想覆盖旧版请在它的设置里关掉「改 bundle ID」）。
- 本工程是「未签名 ipa」路线，**不涉及任何 Apple 证书**，CI 里也不需要存密钥。

---

## 其它路线（备选）

| 情况 | 路线 |
|---|---|
| 能借到 Mac | 在你本地 Xcode 里直接跑，见 `app/README.md` 的「标准流程」 |
| 只是偶尔传几张图 | 用电脑端内置网页 `http://电脑IP:8765`（页面顶部有上传表单），零安装 |
| 不想折腾 | 买 $99/年开发者账号 |

---

## 常见问题

- **Actions 里没看到 workflow / 不自动跑**：推送后去 Actions 页看一下；首次可能需要点「Enable
  Actions」。或者直接点「Run workflow」。
- **构建失败**：点进失败的 run，展开每一步看日志。最常见的是 Flutter 版本太旧（工作流用 stable 频道自动装）
  或插件要求部署目标更高的 iOS（工作流已把 Podfile 提到 14.0，如果还报就再往上提到 15.0）。
- **PlistBuddy 报错 / Info.plist 被改坏**：工作流里都是 `Delete ... || true` 再加 `Add`，
  不会把原有键弄丢；如果报键不存在属于正常。
- **ipa 装不上**：确认 iPhone 已信任电脑、已开开发者模式、Apple ID 未被锁定；
  Sideloadly 需要网页版 iTunes。
