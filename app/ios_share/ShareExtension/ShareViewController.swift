//
//  ShareViewController.swift
//  Phone Bridge Share Extension
//
//  从 相册 / 微信 / 文件 等 App 点「分享」→ 选「Phone Bridge」→ 把内容传到电脑。
//
//  地址获取（不依赖 App Group，免费签名也能用）：
//   1) App Group 共享设置（付费账号/正确 entitlement 时自动生效）
//   2) 扩展自己沙盒里缓存的地址（填一次后长期记住）
//   3) UDP 自动发现：广播一问、电脑端应答，自动连上（与主 App 同一协议，无需手填）
//   4) 都没有 → 弹输入框填一次
//   取到地址后先用 URLSession 验证 /api/ping，通了才发；不通则让用户改地址。
//
//  说明：Share Extension 与被分享内容同在一个沙盒里，不能直接跑 Flutter 界面，
//  所以这里用原生 URLSession 完成上传（协议与主 App 的 api.dart 完全一致）。
//

import UIKit
import UniformTypeIdentifiers
import MobileCoreServices
import Darwin

// 电脑端用自签名 HTTPS 证书，默认 URLSession 会拒绝 TLS 握手；
// 这里信任服务器证书（仅用于本局域网自用工具），让分享扩展能连上电脑。
final class SelfSignedTrustDelegate: NSObject, URLSessionDelegate {
    func urlSession(_ session: URLSession,
                    didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }
}

class ShareViewController: UIViewController {

    private let appGroupId = "group.com.example.phone_bridge"
    private let urlKey = "flutter.bridge_base_url"
    // 扩展自己沙盒里的地址缓存（不依赖 App Group）
    private let localUrlKey = "pb_share_base_url"
    private let discoverMagic = "PHONE-BRIDGE-DISCOVER-V1"
    private let discoverPort: UInt16 = 8766

    private let statusLabel = UILabel()
    private let trustDelegate = SelfSignedTrustDelegate()
    private var sent = 0
    private var failed = 0
    private var total = 0

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor.systemBackground

        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.numberOfLines = 0
        statusLabel.textAlignment = .center
        statusLabel.font = UIFont.preferredFont(forTextStyle: .body)
        statusLabel.text = "正在连接 Phone Bridge 电脑…"
        view.addSubview(statusLabel)
        NSLayoutConstraint.activate([
            statusLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            statusLabel.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            statusLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
            statusLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24),
        ])

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.start()
        }
    }

    // MARK: - 地址获取（不依赖 App Group）

    private func cachedBaseURL() -> String? {
        if let u = UserDefaults(suiteName: appGroupId)?.string(forKey: urlKey), !u.isEmpty {
            return normalize(u)
        }
        if let u = UserDefaults.standard.string(forKey: localUrlKey), !u.isEmpty {
            return normalize(u)
        }
        return nil
    }

    private func normalize(_ raw: String) -> String {
        var u = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if u.isEmpty { return "" }
        if !u.hasPrefix("http://") && !u.hasPrefix("https://") { u = "https://" + u }
        while u.hasSuffix("/") { u.removeLast() }
        return u
    }

    private func saveBaseURL(_ u: String) {
        UserDefaults.standard.set(u, forKey: localUrlKey)
    }

    /// UDP 广播自动发现：往 255.255.255.255 发一问，电脑端(8766)应答后返回其地址。
    /// 与主 App api.dart 的 discover() 协议一致；用「实际应答源地址」拼 URL，
    /// 电脑连手机热点、IP 变了也能自动连上，无需手填。
    private func discoverHost() -> String? {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var yes: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 1, tv_usec: 200000)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        // 绑定本机任意端口；sin_addr 用 0 即 INADDR_ANY（htonl(0)==0，避开 htonl 宏）
        var local = sockaddr_in()
        local.sin_family = sa_family_t(AF_INET)
        local.sin_port = in_port_t(0).bigEndian
        local.sin_addr.s_addr = 0
        let bound = withUnsafePointer(to: &local) { p -> Int32 in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { q in
                bind(fd, q, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else { return nil }

        // 往全网广播地址发探测包（255.255.255.255 即大端 0xFFFFFFFF）
        var dest = sockaddr_in()
        dest.sin_family = sa_family_t(AF_INET)
        dest.sin_port = in_port_t(discoverPort).bigEndian
        dest.sin_addr.s_addr = 0xFFFFFFFF
        let payload = Array(discoverMagic.utf8)
        _ = withUnsafePointer(to: &dest) { p -> Int in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { q in
                sendto(fd, payload, payload.count, 0, q, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }

        // 收电脑端应答
        var buf = [UInt8](repeating: 0, count: 4096)
        var from = sockaddr_in()
        var fromLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let n = withUnsafeMutablePointer(to: &from) { p -> Int in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { q in
                recvfrom(fd, &buf, buf.count, 0, q, &fromLen)
            }
        }
        guard n > 0 else { return nil }

        let data = Data(buf.prefix(n))
        guard let j = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              (j["magic"] as? String) == discoverMagic else { return nil }

        // 用「实际收到应答的源地址」拼 URL
        var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        var sinAddr = from.sin_addr
        let ip: String = ipBuf.withUnsafeMutableBufferPointer { bp -> String in
            guard let base = bp.baseAddress else { return "" }
            return withUnsafePointer(to: &sinAddr) { ap -> String in
                guard inet_ntop(AF_INET, ap, base, socklen_t(INET_ADDRSTRLEN)) != nil else { return "" }
                return String(cString: base)
            }
        }
        guard !ip.isEmpty else { return nil }
        let port = (j["port"] as? Int) ?? 8765
        let https = (j["https"] as? Bool) ?? true
        return "\(https ? "https" : "http")://\(ip):\(port)"
    }

    /// 用已有的 URLSession 验证电脑是否可达，通了才发送
    private func verify(_ base: String, completion: @escaping (Bool) -> Void) {
        guard let url = URL(string: base + "/api/ping?proto=phone-bridge") else {
            completion(false)
            return
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 3
        let session = URLSession(configuration: .ephemeral, delegate: trustDelegate, delegateQueue: nil)
        session.dataTask(with: req) { data, _, err in
            if err != nil {
                completion(false)
                return
            }
            guard let d = data,
                  let j = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else {
                completion(false)
                return
            }
            completion(j["isPhoneBridge"] as? Bool == true)
        }.resume()
    }

    /// 第一次使用（或地址失效）时填一次，之后存进扩展沙盒
    private func askForAddress(prefill: String = "") {
        statusLabel.text = "需要填一次电脑地址"
        let alert = UIAlertController(
            title: "连接电脑",
            message: "填电脑上 Phone Bridge 窗口显示的地址，\n例如 https://192.168.1.129:8765",
            preferredStyle: .alert)
        alert.addTextField { tf in
            tf.placeholder = "https://192.168.1.129:8765"
            tf.keyboardType = .URL
            tf.autocorrectionType = .no
            tf.text = prefill
        }
        alert.addAction(UIAlertAction(title: "保存并发送", style: .default) { [weak self] _ in
            guard let self = self else { return }
            let u = self.normalize(alert.textFields?.first?.text ?? "")
            guard !u.isEmpty else {
                self.finish("地址不能为空", ok: false)
                return
            }
            self.saveBaseURL(u)
            self.statusLabel.text = "正在连接电脑…"
            self.verify(u) { [weak self] ok in
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    if ok {
                        self.proceed(with: u)
                    } else {
                        self.finish("连不上 \(u)。\n确认电脑端服务开着、手机和电脑在同一 Wi-Fi，再分享一次改地址。", ok: false)
                    }
                }
            }
        })
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { [weak self] _ in
            self?.extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
        })
        present(alert, animated: true)
    }

    // MARK: - 主流程
    private func start() {
        // 1) 先用缓存过的地址（App Group 或扩展沙盒）
        if let base = cachedBaseURL() {
            verifyAndProceed(base)
            return
        }
        // 2) 没缓存 → 后台 UDP 自动发现（不阻塞 UI）
        statusLabel.text = "正在自动查找电脑…"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            if let u = self.discoverHost() {
                self.saveBaseURL(u)
                DispatchQueue.main.async {
                    self.statusLabel.text = "已自动找到电脑，正在连接…"
                    self.verifyAndProceed(u)
                }
            } else {
                // 3) 发现不到 → 手填一次
                DispatchQueue.main.async { self.askForAddress() }
            }
        }
    }

    private func verifyAndProceed(_ base: String) {
        statusLabel.text = "正在连接电脑…"
        verify(base) { [weak self] ok in
            DispatchQueue.main.async {
                guard let self = self else { return }
                if ok {
                    self.proceed(with: base)
                } else {
                    self.askForAddress(prefill: base)
                }
            }
        }
    }

    private func proceed(with base: String) {
        statusLabel.text = "正在发送…"
        guard let items = extensionContext?.inputItems as? [NSExtensionItem] else {
            finish("没有可发送的内容", ok: false)
            return
        }

        var attachments: [NSItemProvider] = []
        for item in items {
            for a in item.attachments ?? [] {
                if a.hasItemConformingToTypeIdentifier(UTType.image.identifier)
                    || a.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
                    || a.hasItemConformingToTypeIdentifier(UTType.data.identifier) {
                    attachments.append(a)
                }
            }
        }
        if attachments.isEmpty {
            let texts = items.compactMap { $0.attributedContentText?.string }.joined(separator: "\n")
            if !texts.isEmpty { uploadText(texts, base: base) } else { finish("没有可发送的内容", ok: false) }
            return
        }

        total = attachments.count
        sent = 0
        failed = 0
        uploadNext(attachments, at: 0, base: base)
    }

    // MARK: - 逐个附件上传
    private func uploadNext(_ attachments: [NSItemProvider], at index: Int, base: String) {
        if index >= attachments.count {
            finish(sent > 0 ? "已发送 \(sent) 个文件到电脑" : "发送失败（\(failed) 个）", ok: sent > 0)
            return
        }
        let provider = attachments[index]
        let typeId = provider.registeredTypeIdentifiers.first ?? UTType.data.identifier

        provider.loadItem(forTypeIdentifier: typeId, options: nil) { [weak self] item, _ in
            guard let self = self else { return }
            var data: Data?
            var name = "分享文件"

            if let url = item as? URL {
                data = try? Data(contentsOf: url)
                name = url.lastPathComponent
            } else if let img = item as? UIImage {
                data = img.jpegData(compressionQuality: 0.95)
                name = "image_\(Int(Date().timeIntervalSince1970)).jpg"
            } else if let d = item as? Data {
                data = d
                let ext = UTType(typeId)?.preferredFilenameExtension ?? "bin"
                name = "share_\(Int(Date().timeIntervalSince1970)).\(ext)"
            }

            guard let payload = data, !payload.isEmpty else {
                self.failed += 1
                DispatchQueue.main.async { self.uploadNext(attachments, at: index + 1, base: base) }
                return
            }
            self.uploadOne(data: payload, name: name, base: base) {
                DispatchQueue.main.async { self.uploadNext(attachments, at: index + 1, base: base) }
            }
        }
    }

    // MARK: - 单个文件上传（与 api.dart 的 meta 格式一致）
    private func uploadOne(data: Data, name: String, base: String, done: @escaping () -> Void) {
        guard let url = URL(string: base + "/api/upload") else {
            failed += 1
            done(); return
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let meta = "{\"name\":\"\(escape(name))\",\"total\":\(data.count)}"
        let encoded = meta.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? meta
        req.setValue(encoded, forHTTPHeaderField: "X-Pb-Meta")
        req.httpBody = data

        let session = URLSession(configuration: .ephemeral, delegate: trustDelegate, delegateQueue: nil)
        session.dataTask(with: req) { [weak self] _, resp, err in
            if err == nil, let http = resp as? HTTPURLResponse, http.statusCode == 200 {
                self?.sent += 1
            } else {
                self?.failed += 1
            }
            done()
        }.resume()
    }

    private func uploadText(_ text: String, base: String) {
        let now = Int(Date().timeIntervalSince1970)
        if let d = text.data(using: .utf8) {
            uploadOne(data: d, name: "分享文字_\(now).txt", base: base) {
                DispatchQueue.main.async { self.finish("已发送文字到电脑", ok: true) }
            }
        } else {
            finish("发送失败", ok: false)
        }
    }

    private func escape(_ s: String) -> String {
        return s.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
    }

    // MARK: - 收尾
    private func finish(_ message: String, ok: Bool) {
        DispatchQueue.main.async {
            self.statusLabel.text = message
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                self.extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
            }
        }
    }
}
