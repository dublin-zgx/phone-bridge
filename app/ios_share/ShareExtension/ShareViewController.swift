//
//  ShareViewController.swift
//  Phone Bridge Share Extension
//
//  从 相册 / 微信 / 文件 等 App 点「分享」→ 选「Phone Bridge」→ 把内容传到电脑。
//  这里只做三件事：
//   (1) 从分享上下文取出图片/文件/URL；
//   (2) 读设置里保存的电脑地址（App Group 共享，或 UserDefaults 兜底）；
//   (3) 直接 POST 到电脑端的 /api/upload（和 App 用同一个接口），
//      成功后弹「已传输」。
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

    // 与主 App 共享的设置键（App Group）。主 App 用 shared_preferences 存 "flutter.bridge_base_url"。
    private let appGroupId = "group.com.example.phone_bridge"
    private let urlKey = "flutter.bridge_base_url"
    // 扩展自己沙盒里的地址缓存（不依赖 App Group，免费签名也能用）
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
        statusLabel.text = "正在发送到 Phone Bridge 电脑…"
        view.addSubview(statusLabel)
        NSLayoutConstraint.activate([
            statusLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            statusLabel.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            statusLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
            statusLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24),
        ])

        // 稍等一拍，让 extension 的 view 已经挂上再开始
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.start()
        }
    }

    // MARK: - 地址获取：不依赖 App Group

    /// 依次为：App Group（付费账号可用）→ 扩展自己缓存 → UDP 自动发现。
    private func resolveBaseURL() -> String? {
        if let u = UserDefaults(suiteName: appGroupId)?.string(forKey: urlKey), !u.isEmpty {
            return normalize(u)
        }
        if let u = UserDefaults.standard.string(forKey: localUrlKey), !u.isEmpty {
            return normalize(u)
        }
        // 自动发现：和主 App 一样向局域网广播一问，用应答源地址拼出可达 URL
        if let u = discoverHost() {
            UserDefaults.standard.set(u, forKey: localUrlKey)
            DispatchQueue.main.async { [weak self] in
                self?.statusLabel.text = "已自动找到电脑，正在发送…"
            }
            return u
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

    /// BSD socket 发 UDP 广播，读电脑端 / 发现服务 的应答（端口 8766）
    private func discoverHost() -> String? {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var yes: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 1, tv_usec: 200000)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var local = sockaddr_in()
        local.sin_family = sa_family_t(AF_INET)
        local.sin_port = in_port_t(0).bigEndian
        local.sin_addr.s_addr = htonl(INADDR_ANY)
        let bound = withUnsafePointer(to: &local) { p -> Int32 in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { q in
                bind(fd, q, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else { return nil }

        var dest = sockaddr_in()
        dest.sin_family = sa_family_t(AF_INET)
        dest.sin_port = in_port_t(discoverPort).bigEndian
        dest.sin_addr.s_addr = inet_addr("255.255.255.255")
        let payload = Array(discoverMagic.utf8)
        _ = withUnsafePointer(to: &dest) { p -> Int in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { q in
                sendto(fd, payload, payload.count, 0, q, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }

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

        // 用「实际收到应答的源地址」拼 URL：电脑连手机热点、IP 变了也能连上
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

    /// 兜底：第一次用时让用户输入一次，之后存进扩展自己的沙盒
    private func askForAddress() {
        statusLabel.text = "第一次使用，需要填一次电脑地址"
        let alert = UIAlertController(
            title: "连接电脑",
            message: "填电脑上 Phone Bridge 窗口显示的地址，\n例如 https://192.168.1.129:8765",
            preferredStyle: .alert)
        alert.addTextField { tf in
            tf.placeholder = "https://192.168.1.129:8765"
            tf.keyboardType = .URL
            tf.autocorrectionType = .no
        }
        alert.addAction(UIAlertAction(title: "保存并发送", style: .default) { [weak self] _ in
            guard let self = self else { return }
            let u = self.normalize(alert.textFields?.first?.text ?? "")
            guard !u.isEmpty else {
                self.finish("地址不能为空", ok: false)
                return
            }
            UserDefaults.standard.set(u, forKey: self.localUrlKey)
            self.statusLabel.text = "正在发送…"
            self.proceed(with: u)
        })
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { [weak self] _ in
            self?.extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
        })
        present(alert, animated: true)
    }

    // MARK: - 主流程
    private func start() {
        statusLabel.text = "正在查找电脑…"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let base = self.resolveBaseURL()
            DispatchQueue.main.async {
                if let b = base {
                    self.proceed(with: b)
                } else {
                    self.askForAddress()
                }
            }
        }
    }

    private func proceed(with base: String) {
        guard let items = extensionContext?.inputItems as? [NSExtensionItem] else {
            finish("没有可发送的内容", ok: false)
            return
        }

        // 收集所有附件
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
            // 可能是纯文本 / URL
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
            // 2 秒后自动关闭分享面板
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                self.extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
            }
        }
    }
}
