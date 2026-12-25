> 说明：本目录的 `Info.plist` 是「合并清单」，不是要整份覆盖 flutter 生成的那个。
> 原因：`flutter create` 生成的 Runner/Info.plist 里还有 Flutter 必需的键
> （CFBundleExecutable、LSRequiresIPhoneOS、UILaunchStoryboardName →
>  LaunchScreen.storyboard、UIMainStoryboardFile → Main、UISupportedInterfaceOrientations、
>  UIApplicationSupportsIndirectInputEvents 等），整份覆盖会启动不了。
>
> 操作：打开 `ios/Runner/Info.plist`（flutter 生成的那个），把下面这些键值**合并进去**。
> 如果某个 key 已存在，保留抖音/你原来的值即可（本文件里都写了推荐值）。

需要合并的键值：

| Key | Value | 用途 |
|---|---|---|
| `NSLocalNetworkUsageDescription` | 需要访问局域网，才能把图片和文件传到你的电脑。 | iOS 14+ 弹窗说明 |
| `NSBonjourServices` | 数组，含 `_http._tcp` | 局域网发现用 |
| `NSAppTransportSecurity` | `NSAllowsArbitraryLoads=true`、`NSAllowsLocalNetworking=true` | 允许 http 访问局域网 IP |
| `NSPhotoLibraryUsageDescription` | 需要读取相册，才能选出要传到电脑的图片。 | 选图片 |
| `NSPhotoLibraryAddUsageDescription` | 需要把从电脑下载的图片保存到相册。 | 下载图片存相册 |
| `UIFileSharingEnabled` | `true` | 让 App 文档目录在「文件」App 里可见（从电脑下载的文档能看到） |
| `LSSupportsOpeningDocumentsInPlace` | `true` | 同上，配合「文件」App 打开 |
| `UISupportsDocumentBrowser` | `true` | 可选 |

合并好后，`Info.plist` 里这些键会和 Flutter 默认键并存，App 才能正常启动 + 能访问局域网 + 能存相册。
