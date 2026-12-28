/*****************************************************************************
 * VLCAutoTranslatedSubtitles.swift
 * VLC for iOS
 *****************************************************************************
 * Machine-translates an external English subtitle file while the media plays
 * and shows the translation in a separate overlay so that the original
 * subtitle rendered by libvlc is never covered.
 *
 * Refer to the COPYING file of the official project for license.
 *****************************************************************************/

import UIKit
import CoreFoundation

// MARK: - Cue model

struct VLCSubtitleCue {
    let start: TimeInterval
    let end: TimeInterval
    let text: String
}

// MARK: - Loading and parsing

final class VLCAutoSubtitleLoader {

    private static let englishMarkers: Set<String> = [
        "en", "eng", "english", "en-us", "en-gb", "en_us", "en_gb", "eng-us", "eng-gb",
        "us", "uk", "gb", "usa"
    ]

    private static let chineseMarkers: Set<String> = [
        "zh", "chs", "cht", "chi", "zho", "chinese", "hans", "hant", "cn", "tw", "hk",
        "简体", "繁体", "简中", "繁中", "中字", "中文", "双语", "中英", "英中", "字幕"
    ]

    /// Finds the subtitle file that belongs to `videoURL` and is English.
    /// Supports .srt and .vtt (YouTube captions). Files named "<video>.zh.srt"
    /// and friends are rejected so that a Chinese subtitle is never used as
    /// translation input.
    static func englishSubtitleURL(for videoURL: URL) -> URL? {
        guard videoURL.isFileURL else {
            return nil
        }
        let base = videoURL.deletingPathExtension().lastPathComponent
        guard !base.isEmpty else {
            return nil
        }
        let directory = videoURL.deletingLastPathComponent()
        guard let items = try? FileManager.default.contentsOfDirectory(at: directory,
                                                                      includingPropertiesForKeys: nil,
                                                                      options: [.skipsHiddenFiles]) else {
            return nil
        }

        let lowerBase = base.lowercased()
        var exactMatch: URL?
        var markerMatch: URL?

        for item in items where ["srt", "vtt"].contains(item.pathExtension.lowercased()) {
            let stem = item.deletingPathExtension().lastPathComponent
            let lowerStem = stem.lowercased()
            if lowerStem == lowerBase {
                exactMatch = item
                continue
            }
            guard lowerStem.hasPrefix(lowerBase) else {
                continue
            }
            let rest = String(lowerStem.dropFirst(lowerBase.count))
            guard let first = rest.first, "._- ".contains(first) else {
                continue
            }
            let tokens = rest
                .trimmingCharacters(in: CharacterSet(charactersIn: "._- "))
                .split(whereSeparator: { "._- &+".contains($0) })
                /* Re-downloads often carry a trailing "(1)" duplicate marker. */
                .map { String($0).replacingOccurrences(of: "\\(\\d+\\)$", with: "", options: .regularExpression) }
                .filter { !$0.isEmpty }
            guard !tokens.isEmpty else {
                continue
            }
            if tokens.contains(where: { chineseMarkers.contains($0) }) {
                continue
            }
            if tokens.allSatisfy({ englishMarkers.contains($0) }) {
                markerMatch = item
            }
        }

        /* An exact-name subtitle wins: if it is Chinese the video already has
         * proper subtitles (nothing to translate), otherwise it is the
         * natural translation source. */
        return exactMatch ?? markerMatch
    }

    static func cues(from url: URL) -> [VLCSubtitleCue] {
        guard let data = try? Data(contentsOf: url) else {
            return []
        }
        guard let text = decode(data) else {
            return []
        }
        return parse(text)
    }

    /// Very cheap language sanity check: a Chinese subtitle cannot be translated
    /// from English, so refuse to run on one.
    static func looksChinese(_ cues: [VLCSubtitleCue]) -> Bool {
        let sample = cues.prefix(20).map { $0.text }.joined()
        guard !sample.isEmpty else {
            return false
        }
        var cjk = 0
        var total = 0
        for scalar in sample.unicodeScalars {
            total += 1
            if (0x4E00...0x9FFF).contains(scalar.value) {
                cjk += 1
            }
        }
        return total > 0 && Double(cjk) / Double(total) > 0.15
    }

    // MARK: Decoding

    private static func decode(_ data: Data) -> String? {
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }
        /* UTF-16 (with BOM) is common for subtitles exported on Windows. */
        let head = [UInt8](data.prefix(2))
        if head.count == 2 && ((head[0] == 0xFF && head[1] == 0xFE) || (head[0] == 0xFE && head[1] == 0xFF)) {
            if let utf16 = String(data: data, encoding: .utf16) {
                return utf16
            }
        }
        let gb18030 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        if let gb = String(data: data, encoding: gb18030) {
            return gb
        }
        return String(data: data, encoding: .isoLatin1)
    }

    // MARK: Parsing

    private static func parse(_ text: String) -> [VLCSubtitleCue] {
        let normalized = text
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        var cues: [VLCSubtitleCue] = []
        for block in normalized.components(separatedBy: "\n\n") {
            let lines = block
                .components(separatedBy: "\n")
                .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            guard let timeIndex = lines.firstIndex(where: { $0.contains("-->") }) else {
                continue
            }
            guard let times = parseTimeLine(lines[timeIndex]) else {
                continue
            }
            let body = lines[(timeIndex + 1)...].joined(separator: " ")
            let cleaned = clean(body)
            if cleaned.isEmpty {
                continue
            }
            let end = times.end > times.start ? times.end : times.start + 2
            cues.append(VLCSubtitleCue(start: times.start, end: end, text: cleaned))
        }
        return cues.sorted { $0.start < $1.start }
    }

    private static func parseTimeLine(_ line: String) -> (start: TimeInterval, end: TimeInterval)? {
        let parts = line.components(separatedBy: "-->")
        guard parts.count >= 2 else {
            return nil
        }
        /* Trim before splitting: the text after "-->" starts with a space,
         * and VTT cue settings follow the end time. Without trimming, the
         * split yielded an empty leading component and every cue was
         * dropped — no subtitle ever parsed. */
        let endRaw = parts[1].trimmingCharacters(in: .whitespaces)
        let endToken = endRaw.components(separatedBy: " ").first ?? endRaw
        guard let start = parseTime(parts[0]),
              let end = parseTime(endToken) else {
            return nil
        }
        return (start, end)
    }

    private static func parseTime(_ raw: String) -> TimeInterval? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        let parts = trimmed.components(separatedBy: ":")
        switch parts.count {
        case 3:
            guard let hours = Double(parts[0]), let minutes = Double(parts[1]) else {
                return nil
            }
            return hours * 3600 + minutes * 60 + seconds(parts[2])
        case 2:
            guard let minutes = Double(parts[0]) else {
                return nil
            }
            return minutes * 60 + seconds(parts[1])
        default:
            return nil
        }
    }

    private static func seconds(_ raw: String) -> Double {
        Double(raw.replacingOccurrences(of: ",", with: ".").trimmingCharacters(in: .whitespaces)) ?? 0
    }

    private static func clean(_ raw: String) -> String {
        var text = raw
        text = text.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: "\\{[^}]*\\}", with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Bing translator (no API key, reachable from mainland China)

final class VLCBingTranslator {

    private struct Tokens {
        var ig: String
        var iid: String
        var key: String
        var token: String
        var expiry: Date
    }

    private var tokens: Tokens?
    private var isRefreshing = false
    private var tokenHost = "https://cn.bing.com"
    private let session: URLSession

    /// Human-readable reason of the most recent failure, for diagnostics.
    private(set) var lastError: String?

    private static let userAgent =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 12
        configuration.httpAdditionalHeaders = ["Accept-Language": "zh-CN,zh;q=0.9"]
        session = URLSession(configuration: configuration)
    }

    /// Translates `texts` (English) into Simplified Chinese. The completion is
    /// called on the main queue and has the same count as the input; failed
    /// entries are returned as empty strings.
    func translate(_ texts: [String], completion: @escaping ([String]) -> Void) {
        translate(texts, attempt: 0, completion: completion)
    }

    private func translate(_ texts: [String], attempt: Int, completion: @escaping ([String]) -> Void) {
        guard !texts.isEmpty else {
            DispatchQueue.main.async { completion([]) }
            return
        }
        /* The endpoint only honours a single "text" field, so several cues are
         * joined with newlines and split again afterwards. */
        let payload = texts.count == 1 ? texts[0] : texts.joined(separator: "\n")

        withTokens { [weak self] tokens in
            guard let self = self, let tokens = tokens else {
                DispatchQueue.main.async { completion(texts.map { _ in "" }) }
                return
            }
            self.request(payload, tokens: tokens) { [weak self] result in
                guard let self = self else {
                    return
                }
                guard let result = result else {
                    self.tokens = nil
                    if attempt < 2 {
                        self.translate(texts, attempt: attempt + 1, completion: completion)
                    } else {
                        DispatchQueue.main.async { completion(texts.map { _ in "" }) }
                    }
                    return
                }
                if texts.count == 1 {
                    DispatchQueue.main.async { completion([result]) }
                    return
                }
                let parts = result.components(separatedBy: "\n")
                if parts.count == texts.count {
                    DispatchQueue.main.async { completion(parts) }
                } else {
                    /* The model merged or split lines, fall back to one request
                     * per cue so the mapping stays correct. */
                    self.translateSeparately(texts, attempt: attempt, completion: completion)
                }
            }
        }
    }

    private func withTokens(completion: @escaping (Tokens?) -> Void) {
        if let tokens = tokens, tokens.expiry > Date() {
            completion(tokens)
            return
        }
        refreshTokens { [weak self] success in
            guard let self = self, success else {
                completion(nil)
                return
            }
            completion(self.tokens)
        }
    }

    private func translateSeparately(_ texts: [String], attempt: Int, completion: @escaping ([String]) -> Void) {
        var results = [String](repeating: "", count: texts.count)
        let lock = NSLock()
        let group = DispatchGroup()
        for (index, text) in texts.enumerated() {
            group.enter()
            translate([text], attempt: attempt) { single in
                lock.lock()
                results[index] = single.first ?? ""
                lock.unlock()
                group.leave()
            }
        }
        group.notify(queue: .main) {
            completion(results)
        }
    }

    // MARK: Token handling

    private func refreshTokens(completion: @escaping (Bool) -> Void) {
        if isRefreshing {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                completion(self?.tokens != nil)
            }
            return
        }
        isRefreshing = true
        tryHosts(["https://cn.bing.com/translator", "https://www.bing.com/translator"],
                 index: 0,
                 completion: completion)
    }

    private func tryHosts(_ hosts: [String], index: Int, completion: @escaping (Bool) -> Void) {
        guard index < hosts.count, let url = URL(string: hosts[index]) else {
            isRefreshing = false
            lastError = "令牌页获取/解析失败"
            completion(false)
            return
        }
        var request = URLRequest(url: url)
        request.setValue(VLCBingTranslator.userAgent, forHTTPHeaderField: "User-Agent")
        session.dataTask(with: request) { [weak self] data, _, _ in
            guard let self = self else {
                return
            }
            if let data = data,
               let html = String(data: data, encoding: .utf8),
               let parsed = VLCBingTranslator.parseTokens(from: html) {
                self.isRefreshing = false
                self.tokens = parsed
                self.tokenHost = hosts[index]
                    .replacingOccurrences(of: "/translator", with: "")
                completion(true)
                return
            }
            self.tryHosts(hosts, index: index + 1, completion: completion)
        }.resume()
    }

    private static func parseTokens(from html: String) -> Tokens? {
        guard let igRange = html.range(of: "IG:\"[^\"]+\"", options: .regularExpression),
              let iidRange = html.range(of: "data-iid=\"[^\"]+\"", options: .regularExpression),
              let helperRange = html.range(of: "params_AbusePreventionHelper\\s*=\\s*\\[[^\\]]+\\]",
                                          options: .regularExpression) else {
            return nil
        }
        let ig = String(html[igRange])
            .replacingOccurrences(of: "IG:\"", with: "")
            .replacingOccurrences(of: "\"", with: "")
        let iid = String(html[iidRange])
            .replacingOccurrences(of: "data-iid=\"", with: "")
            .replacingOccurrences(of: "\"", with: "")
        let helper = String(html[helperRange])
        guard let open = helper.firstIndex(of: "["), let close = helper.lastIndex(of: "]") else {
            return nil
        }
        let parts = helper[helper.index(after: open)..<close]
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " \"\n\t")) }
        guard parts.count >= 2 else {
            return nil
        }
        let lifetime = parts.count >= 3 ? (Double(parts[2]) ?? 3600) / 1000.0 : 3600
        return Tokens(ig: ig,
                      iid: iid,
                      key: parts[0],
                      token: parts[1],
                      expiry: Date().addingTimeInterval(max(lifetime - 60, 60)))
    }

    // MARK: Request

    private func request(_ text: String, tokens: Tokens, completion: @escaping (String?) -> Void) {
        var components = URLComponents(string: tokenHost + "/ttranslatev3")
        components?.queryItems = [
            URLQueryItem(name: "isVertical", value: "1"),
            URLQueryItem(name: "IG", value: tokens.ig),
            URLQueryItem(name: "IID", value: tokens.iid)
        ]
        guard let url = components?.url else {
            completion(nil)
            return
        }

        var body: [String] = ["fromLang=en"]
        body.append("text=" + VLCBingTranslator.formEncode(text))
        body.append("to=zh-Hans")
        body.append("token=" + VLCBingTranslator.formEncode(tokens.token))
        body.append("key=" + VLCBingTranslator.formEncode(tokens.key))

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue(VLCBingTranslator.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(tokenHost + "/translator", forHTTPHeaderField: "Referer")
        request.httpBody = body.joined(separator: "&").data(using: .utf8)

        session.dataTask(with: request) { [weak self] data, response, _ in
            guard let self = self,
                  let data = data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
                  let first = json.first,
                  let translations = first["translations"] as? [[String: Any]],
                  let entry = translations.first,
                  let translated = entry["text"] as? String else {
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                self?.lastError = "翻译接口失败（HTTP \(status)）"
                completion(nil)
                return
            }
            completion(translated)
        }.resume()
    }

    private static func formEncode(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let encoded = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        /* The endpoint answers statusCode 205 when spaces are sent as %20;
         * form encoding expects '+'. */
        return encoded.replacingOccurrences(of: "%20", with: "+")
    }
}

// MARK: - Translation service (Bing, Google, MyMemory fallbacks)

final class VLCTranslationService {

    /// Human-readable reason when every backend failed.
    private(set) var lastError: String?
    /// Which backend produced the last successful translation.
    private(set) var lastBackend: String?

    private let bing = VLCBingTranslator()
    private let session: URLSession
    private var googleLastError: String?
    private var memoryLastError: String?

    private static let userAgent =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 12
        configuration.httpAdditionalHeaders = ["Accept-Language": "zh-CN,zh;q=0.9"]
        session = URLSession(configuration: configuration)
    }

    /// Same contract as VLCBingTranslator: completion on the main queue,
    /// same count as the input, failed entries as empty strings.
    func translate(_ texts: [String], completion: @escaping ([String]) -> Void) {
        guard !texts.isEmpty else {
            DispatchQueue.main.async { completion([]) }
            return
        }
        bing.translate(texts) { [weak self] results in
            guard let self = self else {
                return
            }
            if results.contains(where: { !$0.isEmpty }) {
                self.lastBackend = "必应"
                DispatchQueue.main.async { completion(results) }
                return
            }
            self.translateWithGoogle(texts) { googleResults in
                if let googleResults = googleResults {
                    self.lastBackend = "Google"
                    DispatchQueue.main.async { completion(googleResults) }
                    return
                }
                self.translateWithMyMemory(texts) { memoryResults in
                    if let memoryResults = memoryResults {
                        self.lastBackend = "MyMemory"
                        DispatchQueue.main.async { completion(memoryResults) }
                        return
                    }
                    let bingError = self.bing.lastError ?? "必应失败"
                    let googleError = self.googleLastError ?? "Google失败"
                    let memoryError = self.memoryLastError ?? "MyMemory失败"
                    self.lastError = "\(bingError)；\(googleError)；\(memoryError)"
                    DispatchQueue.main.async { completion(texts.map { _ in "" }) }
                }
            }
        }
    }

    // MARK: Google (gtx endpoint, no key)

    private func translateWithGoogle(_ texts: [String], completion: @escaping ([String]?) -> Void) {
        let payload = texts.joined(separator: "\n")
        var components = URLComponents(string: "https://translate.googleapis.com/translate_a/single")
        components?.queryItems = [
            URLQueryItem(name: "client", value: "gtx"),
            URLQueryItem(name: "sl", value: "en"),
            URLQueryItem(name: "tl", value: "zh-CN"),
            URLQueryItem(name: "dt", value: "t"),
            URLQueryItem(name: "q", value: payload)
        ]
        guard let url = components?.url else {
            googleLastError = "Google请求构造失败"
            completion(nil)
            return
        }
        var request = URLRequest(url: url)
        request.setValue(VLCTranslationService.userAgent, forHTTPHeaderField: "User-Agent")
        session.dataTask(with: request) { [weak self] data, response, _ in
            guard let self = self else {
                return
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard let data = data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [Any],
                  let segments = json.first as? [[Any]] else {
                self.googleLastError = "Google接口失败（HTTP \(status)）"
                completion(nil)
                return
            }
            let joined = segments.compactMap { $0.first as? String }.joined()
            guard !joined.isEmpty else {
                self.googleLastError = "Google返回为空"
                completion(nil)
                return
            }
            if texts.count == 1 {
                completion([joined])
                return
            }
            let lines = joined.components(separatedBy: "\n")
            guard lines.count == texts.count else {
                self.googleLastError = "Google返回行数不匹配"
                completion(nil)
                return
            }
            completion(lines)
        }.resume()
    }

    // MARK: MyMemory (free API, one request per text)

    private func translateWithMyMemory(_ texts: [String], completion: @escaping ([String]?) -> Void) {
        var results = [String](repeating: "", count: texts.count)
        let lock = NSLock()
        let group = DispatchGroup()
        for (index, text) in texts.enumerated() {
            group.enter()
            var components = URLComponents(string: "https://api.mymemory.translated.net/get")
            components?.queryItems = [
                URLQueryItem(name: "q", value: text),
                URLQueryItem(name: "langpair", value: "en|zh-CN")
            ]
            guard let url = components?.url else {
                group.leave()
                continue
            }
            var request = URLRequest(url: url)
            request.setValue(VLCTranslationService.userAgent, forHTTPHeaderField: "User-Agent")
            session.dataTask(with: request) { data, _, _ in
                if let data = data,
                   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let responseData = json["responseData"] as? [String: Any],
                   let translated = responseData["translatedText"] as? String {
                    lock.lock()
                    results[index] = translated
                    lock.unlock()
                }
                group.leave()
            }.resume()
        }
        group.notify(queue: .global()) { [weak self] in
            if results.allSatisfy({ !$0.isEmpty }) {
                completion(results)
            } else {
                self?.memoryLastError = "MyMemory接口失败"
                completion(nil)
            }
        }
    }
}

// MARK: - Overlay

final class VLCTranslatedSubtitleOverlayView: UIView {

    private let container = UIView()
    private let label = UILabel()
    private var lastKey = ""

    /* Frame-based on purpose: the player positions this view manually in
     * viewDidLayoutSubviews, which is reliable on every device, unlike an
     * Auto Layout height derived from the label's intrinsic content size. */
    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isHidden = true
        backgroundColor = .clear

        container.backgroundColor = UIColor.black.withAlphaComponent(0.45)
        container.layer.cornerRadius = 8
        container.layer.masksToBounds = true
        addSubview(container)

        label.font = UIFont.systemFont(ofSize: 19, weight: .semibold)
        label.textColor = .white
        label.textAlignment = .center
        label.numberOfLines = 0
        container.addSubview(label)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        container.frame = bounds
        label.frame = bounds.insetBy(dx: 10, dy: 5)
    }

    /// Height needed to show the current text at `width`.
    func heightThatFits(width: CGFloat) -> CGFloat {
        let size = label.sizeThatFits(CGSize(width: max(width - 20, 1),
                                            height: .greatestFiniteMagnitude))
        return size.height + 10
    }

    func update(primary: String?, secondary: String?) {
        let primaryText = primary?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let secondaryText = secondary?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        guard !primaryText.isEmpty || !secondaryText.isEmpty else {
            label.text = nil
            label.attributedText = nil
            isHidden = true
            lastKey = ""
            superview?.setNeedsLayout()
            return
        }

        let key = primaryText + "\u{1}" + secondaryText
        if key == lastKey {
            return
        }
        lastKey = key
        /* Player panels are added later; keep the subtitle on top of them. */
        superview?.bringSubviewToFront(self)

        if secondaryText.isEmpty {
            label.attributedText = nil
            label.text = primaryText
            label.font = UIFont.systemFont(ofSize: 19, weight: .semibold)
            label.textColor = .white
        } else if primaryText.isEmpty {
            label.attributedText = nil
            label.text = secondaryText
            label.font = UIFont.systemFont(ofSize: 15, weight: .regular)
            label.textColor = UIColor.white.withAlphaComponent(0.9)
        } else {
            let attributed = NSMutableAttributedString(
                string: primaryText,
                attributes: [.font: UIFont.systemFont(ofSize: 19, weight: .semibold),
                             .foregroundColor: UIColor.white])
            attributed.append(NSAttributedString(
                string: "\n" + secondaryText,
                attributes: [.font: UIFont.systemFont(ofSize: 14, weight: .regular),
                             .foregroundColor: UIColor.white.withAlphaComponent(0.82)]))
            label.attributedText = attributed
        }
        isHidden = false
        superview?.setNeedsLayout()
    }
}

// MARK: - Session

final class VLCAutoSubtitleSession {

    private enum State {
        case idle
        case ready
        case unavailable
    }

    private weak var overlay: VLCTranslatedSubtitleOverlayView?
    private let translator = VLCTranslationService()

    var timeProvider: (() -> TimeInterval)?
    var mediaURLProvider: (() -> URL?)?

    private var cues: [VLCSubtitleCue] = []
    private var translations: [Int: String] = [:]
    private var failed: Set<Int> = []
    private var requestQueue: [Int] = []
    private var isRequesting = false
    private var currentIndex: Int?
    private var loadedMediaURL: URL?
    private var loadedSubtitleURL: URL?
    private var timer: Timer?
    private var state: State = .idle
    private var hintText: String?
    private var hintTimer: Timer?

    // MARK: Speech recognition state (phase 2)

    private var audioCapture: VLCAppAudioCapture?
    private var asrTranscriber: VLCContinuousSpeechTranscriber?
    private var asrPartialText = ""
    private var asrDisplayChinese: String?
    private var asrLastSentence: String?
    private var asrFedBuffers = 0
    private var lastPlaybackTime: TimeInterval?
    private var asrStatus = "未启动"
    private var asrCutOffset = 0
    private var asrTranslateOK = 0
    private var asrTranslateFail = 0
    private var asrTranslateLastError: String?
    private var selfTestResult: String?
    private var captureRetryTimer: Timer?
    private var captureRetryCount = 0
    private var speechPermission: Bool?
    private var speechPermissionAsked = false
    private var asrUnavailable = false
    private var asrSuppressed = false

    var isEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: kVLCSettingAutoSubtitleTranslationEnabled)
            if isEnabled {
                start()
            } else {
                overlay?.update(primary: nil, secondary: nil)
                teardownSpeech()
            }
        }
    }

    var showsSourceText: Bool {
        UserDefaults.standard.bool(forKey: kVLCSettingAutoSubtitleTranslationShowSource)
    }

    init(overlay: VLCTranslatedSubtitleOverlayView) {
        self.overlay = overlay
        if let stored = UserDefaults.standard.object(forKey: kVLCSettingAutoSubtitleTranslationEnabled) as? Bool {
            isEnabled = stored
        } else {
            isEnabled = true
        }
    }

    func start() {
        guard isEnabled, timer == nil else {
            return
        }
        let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        clearStatusHint()
        teardownSpeech()
    }

    /// Called when the user taps the toggle: flips the switch, then shows a
    /// short live diagnostic so a silent overlay can always be explained.
    func flashStatusHint() {
        showStatusHint(debugSummary())
    }

    /// Human-readable snapshot of everything the pipeline knows right now.
    func debugSummary() -> String {
        var lines: [String] = []
        lines.append(isEnabled ? "字幕翻译：开" : "字幕翻译：关（再点一下开启）")
        if let url = mediaURLProvider?() {
            lines.append((url.isFileURL ? "媒体：本地 " : "媒体：网络，暂不支持 ") + url.lastPathComponent)
        } else {
            lines.append("媒体：未播放")
        }
        switch state {
        case .idle:
            lines.append("外挂字幕：未加载")
        case .ready:
            lines.append("外挂字幕：英文 \(cues.count) 条")
        case .unavailable:
            if asrSuppressed {
                lines.append("外挂字幕：中文，跳过翻译")
            } else if let subtitle = loadedSubtitleURL {
                lines.append("外挂字幕：解析失败 \(subtitle.lastPathComponent)")
            } else {
                lines.append("外挂字幕：同目录未找到")
            }
        }
        let time = timeProvider?() ?? 0
        lines.append(String(format: "播放时间：%.1f 秒", time))
        if state == .unavailable, !asrSuppressed {
            lines.append("语音识别：授权" + permissionText())
            lines.append("语音识别：引擎" + (asrUnavailable ? "不可用" : "就绪"))
            lines.append("音频采集：" + asrStatus)
            lines.append("已收音频缓冲：\(asrFedBuffers)")
            lines.append("识别文本：" + (asrPartialText.isEmpty ? "尚无" : "\(asrPartialText.count) 字符"))
            lines.append("翻译：成功 \(asrTranslateOK) 句 / 失败 \(asrTranslateFail) 次")
            if let backend = translator.lastBackend {
                lines.append("翻译通道：" + backend)
            }
        }
        if let lastError = asrTranslateLastError {
            lines.append("翻译末次错误：" + lastError)
        }
        if let selfTest = selfTestResult {
            lines.append("翻译自测：" + selfTest)
        }
        return lines.joined(separator: "\n") + "\n版本：v13"
    }

    /// True when translation is switched on but cannot work at all, so the UI
    /// should explain why instead of staying silent.
    var shouldExplain: Bool {
        switch state {
        case .idle, .ready:
            return false
        case .unavailable:
            if asrSuppressed || asrUnavailable || speechPermission == false {
                return true
            }
            /* Audio has been fed for a while yet nothing was recognized. */
            if asrFedBuffers > 0 && asrPartialText.isEmpty {
                return true
            }
            return false
        }
    }

    /// Fires a tiny translation to prove whether the backends are reachable
    /// from this device; shown in the live diagnostic panel.
    func runTranslationSelfTest() {
        translator.translate(["The stock market is booming."]) { [weak self] results in
            guard let self = self else {
                return
            }
            let text = results.first ?? ""
            if text.isEmpty {
                self.selfTestResult = "失败：" + (self.translator.lastError ?? "未知")
            } else {
                self.selfTestResult = "成功（\(self.translator.lastBackend ?? "?"))：" + text
            }
        }
    }

    private func permissionText() -> String {
        switch speechPermission {
        case .none:
            return "未询问"
        case .some(true):
            return "已允许"
        case .some(false):
            return "被拒绝"
        }
    }

    private func showStatusHint(_ hint: String) {
        hintTimer?.invalidate()
        hintText = hint
        overlay?.update(primary: hint, secondary: nil)
        let timer = Timer(timeInterval: 8, repeats: false) { [weak self] _ in
            guard let self = self else {
                return
            }
            self.hintText = nil
            self.hintTimer = nil
            self.overlay?.update(primary: nil, secondary: nil)
        }
        RunLoop.main.add(timer, forMode: .common)
        hintTimer = timer
    }

    private func clearStatusHint() {
        hintTimer?.invalidate()
        hintTimer = nil
        hintText = nil
    }

    // MARK: Tick

    private func tick() {
        guard isEnabled else {
            return
        }
        guard let mediaURL = mediaURLProvider?(), mediaURL.isFileURL else {
            if state != .idle {
                reset()
            }
            return
        }
        if loadedMediaURL?.path != mediaURL.path {
            load(mediaURL)
        }
        guard state == .ready, !cues.isEmpty else {
            if state == .unavailable {
                /* No usable external subtitle: fall back to on-device speech
                 * recognition of the audio track (embedded or no subtitles). */
                pumpSpeechRecognition(mediaURL: mediaURL)
            } else if hintText == nil {
                overlay?.update(primary: nil, secondary: nil)
            }
            return
        }

        let time = timeProvider?() ?? 0
        guard let activeIndex = cueIndex(for: time) else {
            if currentIndex != nil {
                currentIndex = nil
                overlay?.update(primary: nil, secondary: nil)
            }
            return
        }

        if currentIndex != activeIndex {
            currentIndex = activeIndex
            prefetch(from: activeIndex)
        }
        refreshOverlay(for: activeIndex)
        pumpTranslation()
    }

    private func reset() {
        cues = []
        translations = [:]
        failed = []
        requestQueue = []
        currentIndex = nil
        loadedMediaURL = nil
        loadedSubtitleURL = nil
        state = .idle
        asrSuppressed = false
        clearStatusHint()
        teardownSpeech()
        overlay?.update(primary: nil, secondary: nil)
    }

    private func load(_ mediaURL: URL) {
        reset()
        loadedMediaURL = mediaURL

        guard let subtitleURL = VLCAutoSubtitleLoader.englishSubtitleURL(for: mediaURL) else {
            state = .unavailable
            return
        }
        loadedSubtitleURL = subtitleURL
        let parsed = VLCAutoSubtitleLoader.cues(from: subtitleURL)
        guard !parsed.isEmpty, !VLCAutoSubtitleLoader.looksChinese(parsed) else {
            /* An explicit Chinese subtitle needs no translation; running the
             * English recognizer on top of it would only produce noise. */
            asrSuppressed = VLCAutoSubtitleLoader.looksChinese(parsed)
            state = .unavailable
            return
        }
        cues = parsed
        state = .ready
        prefetch(from: 0)
    }

    // MARK: Speech recognition (embedded or missing subtitles)

    /// Keeps the app-audio capture and recognizer running in sync with playback.
    private func pumpSpeechRecognition(mediaURL: URL) {
        guard !asrSuppressed, !asrUnavailable else {
            if hintText == nil {
                overlay?.update(primary: nil, secondary: nil)
            }
            return
        }
        let time = timeProvider?() ?? 0

        /* Seek detection: a rewind or a big jump means the recognizer must be
         * restarted so its accumulated text starts from the new position. */
        if let previous = lastPlaybackTime, time < previous - 1.0 || time > previous + 3.0 {
            asrPartialText = ""
            asrDisplayChinese = nil
            asrCutOffset = 0
            asrTranscriber?.start()
        }
        lastPlaybackTime = time

        if audioCapture == nil {
            startSpeechPipeline()
        }
    }

    private func startSpeechPipeline() {
        if let granted = speechPermission {
            guard granted else {
                asrUnavailable = true
                asrStatus = "语音识别授权被拒绝"
                return
            }
        } else {
            /* The system prompt is up: don't re-request it on every tick. */
            guard !speechPermissionAsked else {
                return
            }
            speechPermissionAsked = true
            asrStatus = "等待语音识别授权…"
            VLCContinuousSpeechTranscriber.requestAuthorization { [weak self] granted in
                self?.speechPermissionAsked = false
                self?.speechPermission = granted
            }
            return
        }
        ensureTranscriber()
        let capture = VLCAppAudioCapture()
        capture.onBuffer = { [weak self] pcm in
            self?.asrFedBuffers += 1
            self?.asrTranscriber?.append(pcm)
        }
        capture.onStatus = { [weak self] status in
            guard let self = self else {
                return
            }
            self.asrStatus = status
            if status == "音频采集中" {
                self.captureRetryCount = 0
            } else if status.contains("失败") {
                /* The singleton recorder is busy or refused; stop, drop this
                 * object and try again after a short delay. */
                self.audioCapture?.stop()
                self.audioCapture = nil
                if self.captureRetryCount < 6 {
                    self.captureRetryCount += 1
                    self.scheduleCaptureRetry()
                } else {
                    self.asrUnavailable = true
                }
            }
        }
        guard capture.isAvailable else {
            asrUnavailable = true
            asrStatus = "设备不支持音频采集"
            return
        }
        audioCapture = capture
        asrTranscriber?.start()
        capture.start()
    }

    private func scheduleCaptureRetry() {
        captureRetryTimer?.invalidate()
        let timer = Timer(timeInterval: 2.5, repeats: false) { [weak self] _ in
            guard let self = self else {
                return
            }
            self.captureRetryTimer = nil
            guard self.isEnabled, self.state == .unavailable,
                  !self.asrUnavailable, !self.asrSuppressed else {
                return
            }
            self.startSpeechPipeline()
        }
        RunLoop.main.add(timer, forMode: .common)
        captureRetryTimer = timer
    }

    private func ensureTranscriber() {
        guard asrTranscriber == nil else {
            return
        }
        let transcriber = VLCContinuousSpeechTranscriber()
        transcriber.onText = { [weak self] text in
            self?.handleSpeechText(text)
        }
        transcriber.onUnavailable = { [weak self] in
            self?.asrUnavailable = true
        }
        asrTranscriber = transcriber
    }

    /// Live text from the recognizer: shows the English tail immediately and
    /// translates each sentence once it is complete. On-device recognition
    /// often produces no punctuation, so long segments are force-cut.
    private func handleSpeechText(_ text: String) {
        guard isEnabled, state == .unavailable else {
            return
        }
        asrPartialText = text
        refreshSpeechOverlay()

        let chars = Array(asrPartialText)
        if asrCutOffset > chars.count {
            asrCutOffset = 0
        }

        var sentenceEnd: Int?
        var index = asrCutOffset
        while index < chars.count {
            if ".?!".contains(chars[index]) {
                sentenceEnd = index + 1
            }
            index += 1
        }

        if let end = sentenceEnd {
            let sentence = String(chars[asrCutOffset..<end])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            asrCutOffset = end
            translateSegment(sentence)
            return
        }

        /* No punctuation at all (common on-device): cut at the last space
         * once the segment grows long, so translation is not starved. */
        if chars.count - asrCutOffset >= 70 {
            var cut: Int?
            var probe = chars.count - 1
            while probe >= asrCutOffset + 40 {
                if chars[probe] == " " {
                    cut = probe
                    break
                }
                probe -= 1
            }
            let end = cut ?? chars.count
            let sentence = String(chars[asrCutOffset..<end])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            asrCutOffset = end
            translateSegment(sentence)
        }
    }

    private func translateSegment(_ sentence: String) {
        guard sentence.count > 1 else {
            return
        }
        asrLastSentence = sentence
        translator.translate([sentence]) { [weak self] results in
            guard let self = self, self.asrLastSentence == sentence else {
                return
            }
            let chinese = results.first ?? ""
            if chinese.isEmpty {
                self.asrTranslateFail += 1
                self.asrTranslateLastError = self.translator.lastError
            } else {
                self.asrTranslateOK += 1
                self.asrDisplayChinese = chinese
            }
            self.refreshSpeechOverlay()
        }
    }

    /// Chinese translation of the last translated segment on top, the English
    /// words currently being recognized underneath.
    private func refreshSpeechOverlay() {
        guard hintText == nil else {
            return
        }
        let chars = Array(asrPartialText)
        let cut = min(asrCutOffset, chars.count)
        var english = cut < chars.count ? String(chars[cut...]) : ""
        english = english.trimmingCharacters(in: .whitespacesAndNewlines)
        if english.count > 140 {
            english = String(english.suffix(140))
        }
        overlay?.update(primary: asrDisplayChinese, secondary: english.isEmpty ? nil : english)
    }

    private func teardownSpeech() {
        captureRetryTimer?.invalidate()
        captureRetryTimer = nil
        captureRetryCount = 0
        audioCapture?.stop()
        audioCapture = nil
        asrTranscriber?.stop()
        asrTranscriber = nil
        asrPartialText = ""
        asrDisplayChinese = nil
        asrLastSentence = nil
        asrFedBuffers = 0
        asrCutOffset = 0
        asrTranslateOK = 0
        asrTranslateFail = 0
        asrTranslateLastError = nil
        lastPlaybackTime = nil
        asrStatus = "未启动"
        asrUnavailable = false
        speechPermissionAsked = false
    }

    // MARK: Index lookup

    private func cueIndex(for time: TimeInterval) -> Int? {
        if let current = currentIndex, current < cues.count {
            let cue = cues[current]
            if time >= cue.start && time <= cue.end {
                return current
            }
        }
        var low = 0
        var high = cues.count - 1
        var candidate: Int?
        while low <= high {
            let middle = (low + high) / 2
            if cues[middle].start <= time {
                candidate = middle
                low = middle + 1
            } else {
                high = middle - 1
            }
        }
        if let index = candidate, time <= cues[index].end {
            return index
        }
        return nil
    }

    // MARK: Translation

    private func prefetch(from index: Int) {
        let upper = min(index + 5, cues.count - 1)
        guard upper >= index else {
            return
        }
        for offset in index...upper where !isKnown(offset) {
            enqueue(offset)
        }
    }

    private func isKnown(_ index: Int) -> Bool {
        translations[index] != nil || failed.contains(index) || requestQueue.contains(index)
    }

    private func enqueue(_ index: Int) {
        guard index >= 0, index < cues.count, !isKnown(index) else {
            return
        }
        requestQueue.append(index)
    }

    private func pumpTranslation() {
        guard !isRequesting, !requestQueue.isEmpty else {
            return
        }
        isRequesting = true

        var batch: [Int] = []
        var characters = 0
        while !requestQueue.isEmpty, batch.count < 5 {
            let next = requestQueue[0]
            let length = cues[next].text.count
            if !batch.isEmpty && characters + length > 900 {
                break
            }
            batch.append(next)
            characters += length
            requestQueue.removeFirst()
        }

        let texts = batch.map { cues[$0].text }
        translator.translate(texts) { [weak self] results in
            DispatchQueue.main.async {
                guard let self = self else {
                    return
                }
                self.isRequesting = false
                if results.count == batch.count && !results.isEmpty {
                    for (offset, index) in batch.enumerated() {
                        let text = results[offset]
                        if text.isEmpty {
                            self.failed.insert(index)
                        } else {
                            self.translations[index] = text
                        }
                    }
                } else {
                    for index in batch {
                        self.failed.insert(index)
                    }
                    self.asrTranslateLastError = self.translator.lastError
                }
                if let active = self.currentIndex {
                    self.refreshOverlay(for: active)
                }
                self.pumpTranslation()
            }
        }
    }

    // MARK: Rendering

    private func refreshOverlay(for index: Int) {
        /* Keep a diagnostic hint readable for its few seconds of life. */
        guard hintText == nil else {
            return
        }
        let source = showsSourceText ? cues[index].text : nil
        if let translated = translations[index] {
            overlay?.update(primary: translated, secondary: source)
        } else if failed.contains(index) {
            overlay?.update(primary: nil, secondary: nil)
        } else {
            overlay?.update(primary: "…", secondary: source)
        }
    }
}
