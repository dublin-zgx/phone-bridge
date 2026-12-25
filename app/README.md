# Phone Bridge

手机 → 电脑 的本机中转传输。只负责传，不存云端。手机和电脑在同一个 Wi-Fi 即可。

## 目录结构

```
phone-bridge/
├─ 启动桌面应用.bat              # 双击启动电脑端「桌面应用」（图形窗口，推荐）
├─ start-server.bat              # 只开命令行服务（无 tkinter 时的备选），窗口里显示手机该填的地址
├─ server/
│  ├─ desktop_app.py             # 电脑端桌面应用（Tkinter 窗口：状态/地址/规则/已收文件/启停）
│  └─ bridge_server.py           # 电脑端服务核心（零第三方依赖，Python 3.8+）
└─ app/                          # Flutter 手机端工程（iPhone / Android 通用）
   ├─ pubspec.yaml
   └─ lib/
      ├─ main.dart               # 界面：连接地址 + 选图片/选文件 + 本批记录
      └─ api.dart                # 与电脑端对接的上传逻辑（小文件直传、大文件分块）
```

## 一、启动电脑端

**推荐：双击 `启动桌面应用.bat`** —— 会打开一个桌面窗口，显示：服务状态、手机要填的地址、
落盘规则、最近收到的文件，还能停止/启动服务、打开保存目录。

> 桌面窗口用的是 Python 自带的 Tkinter。如果你的 Python 没带它（报 `No module named tkinter`），
> 去 python.org 装一个标准 Python（默认带 tkinter），或者改用 `start-server.bat`（命令行服务，
> 同样能传，手机浏览器打开 `https://电脑IP:8765` 也能用）。

或者命令行方式：双击 `start-server.bat`，窗口会打印类似：

```
  手机 App 里填这个地址:  https://192.168.1.129:8765
```

3. 保持窗口开着。文件**按提前设好的规则自动归类**（改 `server/rules.json` 即可定制）：

```
phone-bridge/手机传过来/
├─ 图片/          ← jpg png heic webp bmp …
└─ 文件/
   ├─ 文档/       ← pdf docx xlsx pptx txt md csv
   ├─ 压缩包/     ← zip rar 7z tar gz
   ├─ 音视频/     ← mp3 mp4 mov mkv …
   └─ 其他/       ← 没匹配到的
```

**落盘规则怎么改**：编辑 `phone-bridge/server/rules.json`，每条是
`{"name":"类别名","match":[".扩展名",…],"dir":"相对保存根目录的目录"}`，
`match` 写 `["*"]` 表示兜底。改完重启服务生效（启动时控制台会打印当前规则）。
启动时也可用 `--rules 你的规则.json` 指定。

同名文件自动变成 `名字 (1).jpg`，不会覆盖。电脑浏览器打开 `https://127.0.0.1:8765`
能看到最近收到的清单。

## 二、生成并安装手机 App

> **没有 Mac？** 走 `app/安装指南-无Mac.md` 的「GitHub Actions」路线：推上 GitHub → macOS 运行器
> 自动编出未签名 ipa → 下载到 Windows 用 Sideloadly 签名安装。工作流已放在 `.github/workflows/ios.yml`。
> 下面这段是「有 Mac 时本地编」的标准流程。



Flutter 工程必须由 Flutter 工具链生成平台壳（ios/android 目录），所以顺序是：

```bash
# 1. 安装 Flutter SDK（如已有可跳过），然后：
flutter create --org com.example --project-name phone_bridge app_gen
```

把本目录 `app/pubspec.yaml`、`app/lib/` 拷贝进 `app_gen/`（覆盖同名文件），再：

```bash
cd app_gen
flutter pub get
```

### iPhone（你的情况）

```bash
open ios/Runner.xcworkspace      # Xcode
```
1. 选中 Runner → Signing & Capabilities → Team 选你的 Apple ID（免费也可以）。
2. 把 Bundle Identifier 改成唯一值，例如 `com.zgx.phonebridge`。
3. 打开 `ios/Runner/Info.plist`，把本目录 `app/ios/Runner/Info.plist` 里的
   `NSLocalNetworkUsageDescription`、`NSAppTransportSecurity`、`NSPhotoLibraryUsageDescription`、
   `NSPhotoLibraryAddUsageDescription`、`NSBonjourServices`、`UISupportsDocumentBrowser`、
   `UIFileSharingEnabled`、`LSSupportsOpeningDocumentsInPlace` 这些键值合并进去
   （**不要整份覆盖**，会丢 Flutter 默认键）。
   后两个键是为了让「从电脑下载」的**非图片文件**能在 iPhone 的「文件」App →「我的 iPhone」
   → Phone Bridge 里看到。
4. 手机用数据线连电脑，选中手机作为运行目标，点 ▶ 运行。
   首次运行要在 iPhone 上：设置 → 通用 → VPN与设备管理 → 信任你的开发者证书。

> 免费 Apple ID 签的 App 有效期 7 天，到期重新点一次运行即可。
> 想长期用就买个 Apple 开发者账号（$99/年）或者用 AltStore 自续。

### Android（可选）

```bash
flutter build apk --release
```
把生成的 apk 装到手机即可；Android 无需证书信任。

## 三、使用

1. 手机和电脑连同一个 Wi-Fi（或电脑连手机热点，见下）。
2. 打开 App：以前连过的电脑会出现在「常用发送主机」里，点它一下就自动测连通性。
   第一次用点「自动发现」或「添加新主机」。
3. 连通性测试通过后，会显示主机名、系统、服务地址、手机 IP、协议版本；只有通过后
   才出现「电脑落盘规则」「选图片」「选文件」。
4. 「电脑落盘规则」卡片会列出电脑端当前的类型→目录映射（来自 `rules.json`）。
   一般不用管——文件到电脑会自动按类型归类。确实想强行指定某次落点时，点「另存到指定处」，
   选电脑上保存根目录以内的任意文件夹（不存在的多级目录会自动创建）。
5. 点「选图片」多选相册图片 → 自动传完。或点「选文件」选任意文件。
6. 反向传输：点「从电脑下载」→ 浏览电脑上保存根目录以内的文件 → 点一个文件下载。
   自动按类型落位：**图片存到相册**，**其他文件存到手机「文件」**（iPhone 记法见下）。

> **不想装 App 也可以**：手机浏览器直接打开 `https://电脑IP:8765`（电脑端窗口里打印的地址），
> 页面顶部有一个上传表单（选文件 → 上传），传完同样按 rules.json 自动归类。零安装、零签名。

## 四、电脑连手机热点时怎么传

手机开热点、电脑连热点，两者仍属同一个局域网，能直接传；麻烦在于**电脑每次连热点都会
拿到新 IP**，手输地址就找不到它了。为此做了三层处理：

1. **UDP 自动发现（推荐）**：电脑端启动时自动监听 UDP 8766。手机端
   「自动发现」按钮会向局域网广播一问（`PHONE-BRIDGE-DISCOVER-V1`），电脑端回一个
   应答（带电脑名、HTTP 端口、本机全部 IP）。手机端用「实际收到应答的源地址」
   拼出可达的 URL，所以热点里也一样能连上。
2. **多地址兜底**：`/api/ping` 的 `allAddresses` 列出电脑所有网卡的 IP，电脑窗口启动时
   也会把所有地址都打印出来——电脑有几张网卡就有几个地址，手机走哪个网就用哪个。
3. **常用主机自动探测**：打开 App 会先用最近用过的那台自动测连通性，失败再切到发现/
   手输，不用每次重选。

注意：UDP 8766 是发现端口，需在电脑防火墙放行；如果自动发现没反应，手输电脑窗口里
打印的那个地址同样能用。iPhone 首次访问本地网络会弹「允许访问本地网络」，必须点允许。

## 八½、传文件夹（手机 → 电脑）

设计：**传的是「文件 + 一张表」，新建文件夹和整理由接收方（电脑）做**。

- 手机端点「传文件夹」→ 选一个文件夹 → App 递归扫目录，生成清单
  `{folder, files:[{relPath, size}]}`（这就是「表」）。
- 先把表发到 `/api/folder/plan`；电脑端确认（记录数量/总字节）后，
  手机端再**逐个文件**上传，每个文件的 meta 里带 `folder` + `relPath`。
- 电脑端 `_store_file` 遇到 `folder` 就**自己建目录**：
  `保存根目录/文件夹名/<relPath 的目录>/文件名`。
  例：`我的相册/2026/春节/a.jpg` → `手机传过来/我的相册/2026/春节/a.jpg`。
- 路径穿越：`relPath` 经 `sanitize_relpath`（去掉 `..`），再 `is_under` 兜底，只能落在保存根目录内。
- 每个文件仍享受断点续传 + 失败重试（与普通上传同一套）。

## 五、常见问题

- **连不上**：确认手机和电脑在同一 Wi-Fi/热点下；确认电脑防火墙放行了 Python 的 8765（HTTP）
  和 8766（UDP 发现）端口（Windows 首次启动会弹窗，选「允许」）。地址里 IP 是电脑窗口打印的那个。
- **iPhone 连不上但 Wi-Fi 正常**：iOS 首次访问局域网会弹「允许访问本地网络」，要选允许；
  若之前误点了拒绝，去 设置 → 隐私与安全性 → 本地网络 里把 Phone Bridge 打开。
- **传大文件卡住**：大于 512KB 的文件走分块上传，界面有百分比进度。
- **想换保存位置**：启动时加 `--root D:\某个文件夹`。
- **关闭自动发现**：启动时加 `--no-discovery`（默认开启）。

## 六、落盘规则（核心）

文件不是传到之后再让人选目录，而是**两边提前配好规则，文件到了自动归类**：

- **电脑端**：`server/rules.json` 定义「文件类型 → 电脑上的目录」。默认见上文的
  `图片/`、`文件/文档/`、`文件/压缩包/`、`文件/音视频/`、`文件/其他/`。
- **手机端**：接收电脑发来的文件时，规则是「图片 → 相册，其他 → 手机『文件』」。
- 手机端「电脑落盘规则」卡片展示电脑端的规则（通过 `/api/config` 的 `rules` 拿到），
  方便双方对得上；改规则只改电脑上的 `rules.json` 或 `--rules`，手机端不用动。
- 高级：某次确实想指定电脑上的确切落点，用「另存到指定处」传 `target`，
  否则去掉这个选择，全程走规则。

## 六½、安全（HTTPS + 证书指纹）

- 电脑端默认用 **HTTPS**（自签名证书，首次启动自动生成在 `.certs/`）。
- 手机端 `ping` 会拿到电脑端证书的 **SHA-256 指纹**：
  - 第一次连接 → 记住这台主机的指纹（按主机 URL 存本地）；
  - 之后每次 → 校验证书指纹是否一致，**变了直接拒绝并提示**（防止有人中间人/换了证书）。
- 电脑端窗口/启动日志会打印当前指纹，方便你人工核对。
- 需要退回 HTTP 时：命令行 `--http`。
- 浏览器打开 `https://电脑IP:8765` 会提示自签名证书，点「继续访问」即可（它是你自己的电脑）。

**手机端在这个安全模型里做什么**：给 `dart:io HttpClient` 装 `badCertificateCallback`，
只认指纹匹配的那张证书（用 `crypto` 包对证书 DER 算 SHA-256）；启动/连接时把指纹存进
SharedPreferences，下次核对。

## 六¾、iOS 分享扩展（从相册/微信直接分享到电脑）

- 源码在 `app/ios_share/ShareExtension/`（Swift）：
  - `ShareViewController.swift`：从分享菜单取图片/文件/文本 → 读设置里的电脑地址 → 直接
    POST 到 `https://电脑IP:8765/api/upload`（与主 App 同一接口、同一 meta 格式）。
  - `Info.plist`：声明 `NSExtensionPointIdentifier = com.apple.share-services`，
    接受图片(≤50)/文件(≤20)/文本。
- CI 里用 `xcodeproj` gem（`add_share_extension.rb`）在 macOS runner 上**自动**把它加进
  Runner 工程（新建 ShareExtension target + Embed Foundation Extensions + App Group）。
- 装好后：相册点「分享」→ 底部/右侧会看到 **Phone Bridge** → 点它 → 自动传到你电脑。
  微信里长按图片→转发→更多→也能看到（iOS 系统分享面板）。
- 前提：App 里已经连过一次电脑（扩展共享的是同一份电脑地址设置）。

## 七、完整流程一览（按顺序）

电脑端启动后（`python bridge_server.py`）：

```
手机 App
  │
  ├─① 打开 App → 列出「常用发送主机」；没有就点「自动发现」或「添加新主机」
  │
  ├─② 测试连通性 /api/ping?proto=phone-bridge
  │      ✅ 对：显示主机名/系统/服务地址/协议，解锁后续界面
  │      ❌ 连上了但不是 Phone Bridge → 明确提示「不是它」
  │      ❌ 连不上（超时）→ 提示检查 Wi-Fi、地址、电脑窗口
  │
  ├─③ 读 /api/config → 显示「电脑落盘规则」（类型→目录，来自 rules.json）
  │
  ├─④ 手机 → 电脑：点「选图片」/「选文件」→ 上传
  │      小文件一次 POST /api/upload；大文件 init→chunk→complete
  │      电脑端按 rules.json 查表，自动落到对应目录；同名自动加 (1)
  │
  └─⑤ 电脑 → 手机：点「从电脑下载」→ 浏览根目录内文件 → 点一个下载
        图片 → Gal.putImage 存相册；其他 → 存 App 文档目录
```

**安全边界**（贯穿全流程）：

- 目录浏览（fs/list）与下载（download）都只允许保存根目录以内，越界 403；
- 上传落盘路径经 `sanitize_relpath` 清洗，`..` 被压掉；最终目录再被 `is_under` 兜底；
- 文件名经 `sanitize_filename` 清洗（非法字符替换、过长截断、去首尾点）。

**自动回归测试**（服务端）：

```bash
python test_e2e.py
```

它会自己起一个临时端口的服务 + 临时保存目录，跑完自动清理，不碰真实文件。覆盖
连通性、配置、规则落盘、分块上传、同名去重、目录浏览、下载、自定义 rules.json、首页。

## 八、反向传输（电脑 → 手机）

- 电脑端接口：`GET /api/download?path=<绝对路径>`，只放行保存根目录以内的文件（越界 403）；
  响应带 `X-Pb-Is-Image` 头告诉手机端这是不是图片。
- 文件列表：`GET /api/fs/list?path=...&include_files=1` 会把文件也列出来（带大小、是否图片）。
- 手机端规则（按类型自动落位，不传大文件）：
  - **图片**（jpg/png/heic/webp 等）→ `Gal.putImage` 存到**相册**（相册名 Phone Bridge）；
  - **其他文件** → 存到 App 文档目录，iPhone 在「文件」App →「我的 iPhone」→ Phone Bridge 可见，
    安卓在应用私有目录（`getApplicationDocumentsDirectory()`）。
- 需要 `pubspec.yaml` 里的 `gal` 与 `path_provider`（已加）。
