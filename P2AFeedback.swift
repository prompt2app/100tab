// 来自 prompt2app/feedback-sdk，请勿直接修改，版本号 0.1.2
// 同步脚本：scripts/sync.sh。改动请到 feedback-sdk 仓库做，再重新同步。
// P2AFeedback.swift：Prompt2App「反馈问题」SDK（Swift 版，macOS 12+）
// 来源：github.com/prompt2app/feedback-sdk（MIT License）
//
// 单文件，只依赖 AppKit / Foundation / ImageIO，可直接拖进 swiftc 编译的工程。
// 用法：P2AFeedback.open(app: "100shot", version: "1.0.0")
// 注意：菜单栏应用（LSUIElement / accessory）也能用，窗口会自动激活；
// 为了让 ⌘V / ⌘Z 等快捷键在输入框里生效，没有「编辑」菜单时会自动补一个隐藏的。

import AppKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum P2AFeedback {
    static let sdkVersion = "0.1.2"

    /// 「macOS 27.2.1」：不用 operatingSystemVersionString（那是「Version 27.2.1 (Build 26B131)」）
    static var osDescription: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return v.patchVersion > 0 ? "macOS \(v.majorVersion).\(v.minorVersion).\(v.patchVersion)" : "macOS \(v.majorVersion).\(v.minorVersion)"
    }
    static let endpoints = ["https://prompt2app.cn/api/app-feedback", "https://prompt2app.dev/api/app-feedback"]

    static let maxTextLength = 2000
    static let minTextLength = 2
    static let maxContactLength = 100
    static let maxOSLength = 100
    static let maxImageSide: CGFloat = 1600
    static let maxImageBytes = 900_000 // 解码后字节数上限（按 900KB 较小口径）
    static let contactDefaultsKey = "p2a.feedback.contact"

    enum Lang: String { case zh, en, ja }

    enum Failure: Error {
        case network, timeout, tooShort, tooLong, contactLong, imageTooBig, imageFail
        case server(String) // 服务端返回的错误文案（已按 Accept-Language 本地化）
    }

    /// 弹出反馈窗口（非模态，可在任何线程调用）
    static func open(app: String, version: String, lang: String? = nil) {
        let resolved = resolveLang(lang)
        DispatchQueue.main.async {
            FeedbackWindowController.show(app: app, version: version, lang: resolved)
        }
    }

    /// 只发送，不出界面。image 为 data:image/jpeg;base64,... 字符串（可选）。
    static func send(app: String, version: String, text: String, contact: String = "",
                     image: String? = nil, lang: Lang = .en,
                     completion: @escaping (Result<String, Failure>) -> Void) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count < minTextLength { completion(.failure(.tooShort)); return }
        if trimmed.count > maxTextLength { completion(.failure(.tooLong)); return }
        if let image = image, !isAcceptableImage(image) { completion(.failure(.imageTooBig)); return }

        var body: [String: Any] = [
            "app": app,
            "version": String(version.prefix(100)),
            "platform": "macos",
            "os": String(P2AFeedback.osDescription.prefix(maxOSLength)),
            "lang": lang.rawValue,
            "text": trimmed,
            "contact": String(contact.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maxContactLength)),
            "website": "",
        ]
        if let image = image { body["image"] = image }
        guard let data = try? JSONSerialization.data(withJSONObject: body) else {
            completion(.failure(.server("")))
            return
        }
        post(endpoints, index: 0, body: data, lang: lang, last: .network, completion: completion)
    }

    /// 把图片文件压成 JPEG data URL：长边 ≤ 1600px，解码后 ≤ 900KB。失败返回 nil。
    static func prepareImage(fileURL: URL) -> String? {
        guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, nil) else { return nil }
        return jpegDataURL(from: source)
    }

    static func prepareImage(data: Data) -> String? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return jpegDataURL(from: source)
    }

    // MARK: - 内部实现

    static func resolveLang(_ value: String?) -> Lang {
        let s = (value ?? Locale.preferredLanguages.first ?? "en").lowercased()
        if s.hasPrefix("zh") { return .zh }
        if s.hasPrefix("ja") { return .ja }
        return .en
    }

    static func acceptLanguage(_ lang: Lang) -> String {
        switch lang {
        case .zh: return "zh-CN,zh;q=0.9"
        case .en: return "en-US,en;q=0.9"
        case .ja: return "ja-JP,ja;q=0.9"
        }
    }

    static func isAcceptableImage(_ dataURL: String) -> Bool {
        guard dataURL.hasPrefix("data:image/jpeg;base64,") else { return false }
        let b64 = dataURL.dropFirst("data:image/jpeg;base64,".count)
        let padding = b64.hasSuffix("==") ? 2 : (b64.hasSuffix("=") ? 1 : 0)
        return (b64.count * 3) / 4 - padding <= maxImageBytes
    }

    /// 按顺序尝试；网络错误 / 超时 / 5xx / 413 才换下一个地址，其他 4xx（含 429）直接报错
    private static func post(_ urls: [String], index: Int, body: Data, lang: Lang, last: Failure,
                             completion: @escaping (Result<String, Failure>) -> Void) {
        guard index < urls.count, let url = URL(string: urls[index]) else {
            completion(.failure(last))
            return
        }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(acceptLanguage(lang), forHTTPHeaderField: "Accept-Language")

        func next(_ failure: Failure) {
            post(urls, index: index + 1, body: body, lang: lang, last: failure, completion: completion)
        }

        URLSession.shared.dataTask(with: request) { data, response, error in
            if let error = error {
                next((error as NSError).code == NSURLErrorTimedOut ? .timeout : .network)
                return
            }
            guard let http = response as? HTTPURLResponse else { next(.network); return }
            let json = (try? JSONSerialization.jsonObject(with: data ?? Data())) as? [String: Any]
            let status = http.statusCode
            if (200..<300).contains(status), let ok = json?["ok"] as? Bool, ok {
                let id = json?["id"].map { "\($0)" } ?? ""
                completion(.success(id))
                return
            }
            let serverMessage = (json?["error"] as? String) ?? ""
            let failure = Failure.server(serverMessage)
            if (200..<300).contains(status) || status == 413 || status >= 500 {
                next(failure)
            } else {
                completion(.failure(failure))
            }
        }.resume()
    }

    /// 图片：长边不超过 1600px，先降 JPEG 质量，不够再缩小尺寸；白底，去掉透明通道
    fileprivate static func jpegDataURL(from source: CGImageSource) -> String? {
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let w = props?[kCGImagePropertyPixelWidth] as? Int ?? 0
        let h = props?[kCGImagePropertyPixelHeight] as? Int ?? 0
        let maxPixel = (w == 0 && h == 0) ? Int(maxImageSide) : min(Int(maxImageSide), max(w, h))
        // 缩略图接口会按 EXIF 方向转正，且不会放大
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        guard let base = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) else { return nil }

        var scale = 1.0
        for _ in 0..<6 {
            let tw = max(1, Int(Double(base.width) * scale))
            let th = max(1, Int(Double(base.height) * scale))
            guard let ctx = CGContext(data: nil, width: tw, height: th, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
            ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: tw, height: th))
            ctx.interpolationQuality = .high
            ctx.draw(base, in: CGRect(x: 0, y: 0, width: tw, height: th))
            guard let image = ctx.makeImage() else { return nil }

            for quality in [0.92, 0.85, 0.78, 0.7, 0.6, 0.5, 0.4] {
                let out = NSMutableData()
                guard let dest = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil) else { return nil }
                CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
                guard CGImageDestinationFinalize(dest) else { return nil }
                if out.length <= maxImageBytes {
                    return "data:image/jpeg;base64," + (out as Data).base64EncodedString()
                }
            }
            scale *= 0.7
        }
        return nil
    }
}

// MARK: - 文案

private struct Tr {
    let zh: String
    let en: String
    let ja: String
    func get(_ lang: P2AFeedback.Lang) -> String {
        switch lang {
        case .zh: return zh
        case .en: return en
        case .ja: return ja
        }
    }
}

private enum S {
    static let title = Tr(zh: "反馈问题", en: "Send Feedback", ja: "フィードバックを送る")
    static let desc = Tr(zh: "问题描述", en: "Description", ja: "内容")
    static let descPlaceholder = Tr(zh: "请描述你遇到的问题、复现步骤或建议", en: "Describe the problem, steps to reproduce, or your suggestion", ja: "発生した問題、再現手順、ご要望などをご記入ください")
    static let required = Tr(zh: "必填", en: "Required", ja: "必須")
    static let optional = Tr(zh: "选填", en: "Optional", ja: "任意")
    static let contact = Tr(zh: "联系方式", en: "Contact", ja: "連絡先")
    static let contactPlaceholder = Tr(zh: "邮箱 / 微信 / 手机，方便我们回复", en: "Email / WeChat / phone, so we can reply", ja: "メール / WeChat / 電話番号（ご返信用）")
    static let shot = Tr(zh: "截图", en: "Screenshot", ja: "スクリーンショット")
    static let pick = Tr(zh: "选择图片", en: "Choose image", ja: "画像を選択")
    static let pasteHint = Tr(zh: "也可以直接粘贴截图（⌘V）", en: "You can also paste a screenshot (⌘V)", ja: "スクリーンショットを貼り付けることもできます（⌘V）")
    static let remove = Tr(zh: "移除截图", en: "Remove screenshot", ja: "画像を削除")
    static let cancel = Tr(zh: "取消", en: "Cancel", ja: "キャンセル")
    static let submit = Tr(zh: "提交", en: "Submit", ja: "送信")
    static let submitting = Tr(zh: "提交中…", en: "Submitting…", ja: "送信中…")
    static let success = Tr(zh: "已收到，谢谢你的反馈！", en: "Received. Thank you for your feedback!", ja: "受け付けました。ご協力ありがとうございます！")
    static let tooShort = Tr(zh: "问题描述至少需要 2 个字", en: "Please enter at least 2 characters", ja: "2文字以上で入力してください")
    static let tooLong = Tr(zh: "问题描述最多 2000 个字", en: "Please keep it under 2000 characters", ja: "2000文字以内で入力してください")
    static let contactLong = Tr(zh: "联系方式最多 100 个字", en: "Contact must be 100 characters or fewer", ja: "連絡先は100文字以内で入力してください")
    static let network = Tr(zh: "网络错误，请检查网络后重试", en: "Network error. Please check your connection and try again.", ja: "ネットワークエラーです。接続を確認して再度お試しください。")
    static let timeout = Tr(zh: "请求超时，请稍后重试", en: "The request timed out. Please try again later.", ja: "タイムアウトしました。しばらくしてから再度お試しください。")
    static let generic = Tr(zh: "提交失败，请稍后重试", en: "Failed to submit. Please try again later.", ja: "送信に失敗しました。しばらくしてから再度お試しください。")
    static let imageFail = Tr(zh: "图片无法处理，请换一张图片", en: "Could not process this image. Try another one.", ja: "画像を処理できませんでした。別の画像をお試しください。")
    static let imageTooBig = Tr(zh: "图片太大，请换一张更小的图片", en: "This image is too large. Try a smaller one.", ja: "画像が大きすぎます。小さい画像をお試しください。")
    static let imageType = Tr(zh: "请选择图片文件", en: "Please choose an image file", ja: "画像ファイルを選択してください")
    static let closeTitle = Tr(zh: "关闭", en: "Close", ja: "閉じる")
}

private let appNames: [String: String] = [
    "100bot": "100bot 百工", "100shot": "100shot 百截", "ppdesk": "PPDesk PP远程", "100pass": "100Pass 百密",
    "100mail": "100mail 百邮", "localblock": "LocalBlock 本地拦截", "100night": "100night 百夜",
    "quickswitch": "QuickSwitch 开关栏", "weblink-launcher": "WebLink 网页快开",
]

// MARK: - 窗口

private final class FeedbackWindowController: NSObject, NSWindowDelegate, NSTextViewDelegate {
    private static var current: FeedbackWindowController?

    private let app: String
    private let version: String
    private let lang: P2AFeedback.Lang
    private let window: NSWindow
    private let textView = NSTextView()
    private let counterLabel = NSTextField(labelWithString: "")
    private let contactField = NSTextField()
    private let pickButton = NSButton()
    private let thumbView = NSImageView()
    private let thumbContainer = NSView()
    private let statusLabel = NSTextField(labelWithString: "")
    private let submitButton = NSButton()
    private let cancelButton = NSButton()
    private var imageDataURL: String?
    private var keyMonitor: Any?

    static func show(app: String, version: String, lang: P2AFeedback.Lang) {
        current?.window.close()
        ensureEditMenu()
        let controller = FeedbackWindowController(app: app, version: version, lang: lang)
        current = controller
        controller.window.center()
        NSApp.activate(ignoringOtherApps: true)
        controller.window.makeKeyAndOrderFront(nil)
        controller.window.makeFirstResponder(controller.textView)
    }

    private init(app: String, version: String, lang: P2AFeedback.Lang) {
        self.app = app
        self.version = version
        self.lang = lang
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 470),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init()
        window.title = S.title.get(lang)
        window.isReleasedWhenClosed = false
        window.delegate = self
        buildUI()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self = self, self.window.isKeyWindow else { return event }
            // 纯图片剪贴板（如截图）：⌘V 直接当成截图处理；有文字时保持文字粘贴
            if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
               event.charactersIgnoringModifiers == "v" {
                let pb = NSPasteboard.general
                if pb.string(forType: .string) == nil {
                    if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
                       let url = urls.first {
                        self.setImage(fileURL: url)
                        return nil
                    }
                    if let data = pb.data(forType: .png) ?? pb.data(forType: .tiff) {
                        self.setImage(data: data)
                        return nil
                    }
                }
            }
            return event
        }
    }

    deinit {
        if let monitor = keyMonitor { NSEvent.removeMonitor(monitor) }
    }

    private func buildUI() {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 16, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false

        func fullWidth(_ v: NSView) {
            v.translatesAutoresizingMaskIntoConstraints = false
            stack.addArrangedSubview(v)
            v.trailingAnchor.constraint(equalTo: stack.trailingAnchor, constant: -20).isActive = true
            v.leadingAnchor.constraint(equalTo: stack.leadingAnchor, constant: 20).isActive = true
        }

        func label(_ text: String, size: CGFloat = 13, weight: NSFont.Weight = .regular, color: NSColor = .labelColor) -> NSTextField {
            let f = NSTextField(labelWithString: text)
            f.font = .systemFont(ofSize: size, weight: weight)
            f.textColor = color
            return f
        }

        let tag = { (text: String) -> NSTextField in label(text, size: 12, color: .secondaryLabelColor) }

        let titleLabel = label(S.title.get(lang), size: 15, weight: .semibold)
        fullWidth(titleLabel)

        let appName = appNames[app] ?? app
        let osString = String(P2AFeedback.osDescription.prefix(P2AFeedback.maxOSLength))
        let meta = [[appName, version].filter { !$0.isEmpty }.joined(separator: " "), osString]
            .filter { !$0.isEmpty }.joined(separator: " · ")
        let metaLabel = label(meta, size: 12, color: .secondaryLabelColor)
        metaLabel.lineBreakMode = NSLineBreakMode.byTruncatingTail
        fullWidth(metaLabel)
        stack.setCustomSpacing(14, after: metaLabel)

        // 问题描述
        let descRow = NSStackView(views: [label("\(S.desc.get(lang))  ·  \(S.required.get(lang))", weight: .medium), NSView(), counterLabel])
        descRow.orientation = .horizontal
        counterLabel.font = .systemFont(ofSize: 12)
        counterLabel.textColor = .secondaryLabelColor
        fullWidth(descRow)

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        textView.isRichText = false
        textView.font = .systemFont(ofSize: 13)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: 400, height: CGFloat.greatestFiniteMagnitude)
        textView.minSize = NSSize(width: 0, height: 110)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.frame = NSRect(x: 0, y: 0, width: 400, height: 110)
        textView.delegate = self
        textView.setAccessibilityLabel(S.desc.get(lang))
        scroll.documentView = textView
        scroll.heightAnchor.constraint(equalToConstant: 110).isActive = true
        fullWidth(scroll)
        updateCounter()

        // 联系方式
        let contactRow = NSStackView(views: [label(S.contact.get(lang), weight: .medium), NSView(), tag(S.optional.get(lang))])
        contactRow.orientation = .horizontal
        stack.setCustomSpacing(12, after: scroll)
        fullWidth(contactRow)
        contactField.placeholderString = S.contactPlaceholder.get(lang)
        contactField.stringValue = UserDefaults.standard.string(forKey: P2AFeedback.contactDefaultsKey) ?? ""
        contactField.lineBreakMode = NSLineBreakMode.byTruncatingTail
        fullWidth(contactField)

        // 截图
        let shotRow = NSStackView(views: [label(S.shot.get(lang), weight: .medium), NSView(), tag(S.optional.get(lang))])
        shotRow.orientation = .horizontal
        stack.setCustomSpacing(12, after: contactField)
        fullWidth(shotRow)

        pickButton.title = S.pick.get(lang)
        pickButton.bezelStyle = .rounded
        pickButton.target = self
        pickButton.action = #selector(pickImage)

        thumbContainer.translatesAutoresizingMaskIntoConstraints = false
        thumbContainer.wantsLayer = true
        thumbContainer.layer?.cornerRadius = 6
        thumbContainer.layer?.masksToBounds = true
        thumbContainer.isHidden = true
        thumbView.imageScaling = .scaleProportionallyUpOrDown
        thumbView.translatesAutoresizingMaskIntoConstraints = false
        thumbContainer.addSubview(thumbView)
        let removeButton = NSButton()
        removeButton.isBordered = false
        removeButton.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: S.remove.get(lang))
        removeButton.contentTintColor = .white
        removeButton.toolTip = S.remove.get(lang)
        removeButton.target = self
        removeButton.action = #selector(clearImage)
        removeButton.translatesAutoresizingMaskIntoConstraints = false
        thumbContainer.addSubview(removeButton)
        NSLayoutConstraint.activate([
            thumbContainer.widthAnchor.constraint(equalToConstant: 96),
            thumbContainer.heightAnchor.constraint(equalToConstant: 64),
            thumbView.leadingAnchor.constraint(equalTo: thumbContainer.leadingAnchor),
            thumbView.trailingAnchor.constraint(equalTo: thumbContainer.trailingAnchor),
            thumbView.topAnchor.constraint(equalTo: thumbContainer.topAnchor),
            thumbView.bottomAnchor.constraint(equalTo: thumbContainer.bottomAnchor),
            removeButton.trailingAnchor.constraint(equalTo: thumbContainer.trailingAnchor, constant: -2),
            removeButton.topAnchor.constraint(equalTo: thumbContainer.topAnchor, constant: 2),
            removeButton.widthAnchor.constraint(equalToConstant: 18),
            removeButton.heightAnchor.constraint(equalToConstant: 18),
        ])
        let hint = label(S.pasteHint.get(lang), size: 12, color: .secondaryLabelColor)
        let pickRow = NSStackView(views: [pickButton, thumbContainer, hint])
        pickRow.orientation = .horizontal
        pickRow.spacing = 10
        pickRow.alignment = .centerY
        fullWidth(pickRow)

        // 状态与按钮
        statusLabel.font = .systemFont(ofSize: 13)
        stack.setCustomSpacing(14, after: pickRow)
        fullWidth(statusLabel)

        cancelButton.title = S.cancel.get(lang)
        cancelButton.bezelStyle = .rounded
        cancelButton.keyEquivalent = "\u{1b}"
        cancelButton.target = self
        cancelButton.action = #selector(cancelTapped)
        submitButton.title = S.submit.get(lang)
        submitButton.bezelStyle = .rounded
        submitButton.keyEquivalent = "\r"
        submitButton.keyEquivalentModifierMask = [.command]
        submitButton.hasDestructiveAction = false
        submitButton.target = self
        submitButton.action = #selector(submitTapped)
        let buttons = NSStackView(views: [NSView(), cancelButton, submitButton])
        buttons.orientation = .horizontal
        buttons.spacing = 10
        fullWidth(buttons)

        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        window.contentView = content
        window.setContentSize(NSSize(width: 460, height: max(stack.fittingSize.height, 400)))
    }

    private func setStatus(_ text: String, color: NSColor = .secondaryLabelColor) {
        statusLabel.stringValue = text
        statusLabel.textColor = color
    }

    private func updateCounter() {
        let n = textView.string.trimmingCharacters(in: .whitespacesAndNewlines).count
        counterLabel.stringValue = "\(textView.string.count) / \(P2AFeedback.maxTextLength)"
        counterLabel.textColor = n > P2AFeedback.maxTextLength ? .systemRed : .secondaryLabelColor
    }

    func textDidChange(_ notification: Notification) {
        updateCounter()
    }

    private func setBusy(_ busy: Bool) {
        submitButton.isEnabled = !busy
        submitButton.title = busy ? S.submitting.get(lang) : S.submit.get(lang)
        pickButton.isEnabled = !busy
    }

    @objc private func pickImage() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [UTType.image]
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.setImage(fileURL: url)
        }
    }

    @objc private func clearImage() {
        imageDataURL = nil
        thumbView.image = nil
        thumbContainer.isHidden = true
    }

    private func setImage(fileURL: URL) {
        guard let url = P2AFeedback.prepareImage(fileURL: fileURL) else {
            setStatus(S.imageFail.get(lang), color: .systemRed)
            return
        }
        applyImage(dataURL: url)
    }

    private func setImage(data: Data) {
        guard let url = P2AFeedback.prepareImage(data: data) else {
            setStatus(S.imageFail.get(lang), color: .systemRed)
            return
        }
        applyImage(dataURL: url)
    }

    private func applyImage(dataURL: String) {
        imageDataURL = dataURL
        if let comma = dataURL.firstIndex(of: ","),
           let bytes = Data(base64Encoded: String(dataURL[dataURL.index(after: comma)...])) {
            thumbView.image = NSImage(data: bytes)
        }
        thumbContainer.isHidden = false
        setStatus("")
    }

    @objc private func cancelTapped() {
        window.close()
    }

    @objc private func submitTapped() {
        let text = textView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.count < P2AFeedback.minTextLength {
            setStatus(S.tooShort.get(lang), color: .systemRed)
            window.makeFirstResponder(textView)
            return
        }
        if text.count > P2AFeedback.maxTextLength {
            setStatus(S.tooLong.get(lang), color: .systemRed)
            return
        }
        let contact = contactField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if contact.count > P2AFeedback.maxContactLength {
            setStatus(S.contactLong.get(lang), color: .systemRed)
            window.makeFirstResponder(contactField)
            return
        }
        setStatus("")
        setBusy(true)
        P2AFeedback.send(app: app, version: version, text: text, contact: contact,
                         image: imageDataURL, lang: lang) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success:
                UserDefaults.standard.set(contact, forKey: P2AFeedback.contactDefaultsKey)
                self.setBusy(false)
                self.submitButton.isEnabled = false
                self.setStatus(S.success.get(self.lang), color: .systemGreen)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
                    self?.window.close()
                }
            case .failure(let failure):
                self.setBusy(false)
                self.setStatus(self.message(for: failure), color: .systemRed)
            }
        }
    }

    private func message(for failure: P2AFeedback.Failure) -> String {
        switch failure {
        case .network: return S.network.get(lang)
        case .timeout: return S.timeout.get(lang)
        case .tooShort: return S.tooShort.get(lang)
        case .tooLong: return S.tooLong.get(lang)
        case .contactLong: return S.contactLong.get(lang)
        case .imageTooBig: return S.imageTooBig.get(lang)
        case .imageFail: return S.imageFail.get(lang)
        case .server(let text): return text.isEmpty ? S.generic.get(lang) : text
        }
    }

    func windowWillClose(_ notification: Notification) {
        // 下一轮事件循环再释放，避免在窗口关闭回调里销毁自己
        DispatchQueue.main.async {
            if FeedbackWindowController.current === self { FeedbackWindowController.current = nil }
        }
    }

    /// 没有「编辑」菜单时，⌘V / ⌘C / ⌘A 在输入框里不生效（菜单栏应用常见），这里补一个
    private static func ensureEditMenu() {
        if NSApp.mainMenu == nil { NSApp.mainMenu = NSMenu() }
        guard let mainMenu = NSApp.mainMenu else { return }
        let hasPaste = mainMenu.items.contains { item in
            item.submenu?.items.contains { $0.action == #selector(NSText.paste(_:)) } ?? false
        }
        if hasPaste { return }
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let item = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        item.submenu = edit
        mainMenu.addItem(item)
    }
}
