# GitHub Actions 工作流

`ios.yml`：在 GitHub 的 macOS 运行器上编出 iPhone 用的未签名 ipa。

触发：推送 main、或 Actions 页面手动 Run workflow。
产物：`phone-bridge-ios-unsigned` 这个 Artifact（里面是 `app-unsigned.ipa`，保留 30 天）。
