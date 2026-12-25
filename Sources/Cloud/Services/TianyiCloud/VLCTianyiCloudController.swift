/*****************************************************************************
 * VLCTianyiCloudController.swift
 * VLC for iOS (customized build)
 *****************************************************************************
 * Adds Tianyi Cloud (天翼云盘, China Telecom e.189.cn) browsing, streaming
 * and download support. Login uses the QR code flow of the official PC web
 * client (same endpoints as the OpenList/AList 189pc driver), so no password
 * is stored. Only the personal cloud (个人云) is supported in this version.
 *****************************************************************************/

import Foundation
import UIKit
import CoreImage
import CommonCrypto

// MARK: - File model

final class VLCTianyiCloudFile: NSObject {
    let fileId: String
    let name: String
    let isDirectory: Bool
    let size: Int64
    let parentId: String

    init(fileId: String, name: String, isDirectory: Bool, size: Int64, parentId: String) {
        self.fileId = fileId
        self.name = name
        self.isDirectory = isDirectory
        self.size = size
        self.parentId = parentId
        super.init()
    }

    private static let audioExtensions: Set<String> = ["mp3", "aac", "flac", "wav", "ogg", "wma", "m4a", "opus", "ape", "mid"]
    private static let videoExtensions: Set<String> = ["mp4", "mkv", "mov", "avi", "wmv", "flv", "webm", "m4v", "ts", "rmvb", "rm", "3gp", "mpg", "mpeg", "vob", "f4v"]

    private var pathExtensionLowercased: String {
        let components = name.split(separator: ".")
        guard components.count > 1 else { return "" }
        return components.last?.lowercased() ?? ""
    }

    var isAudioFile: Bool {
        return VLCTianyiCloudFile.audioExtensions.contains(pathExtensionLowercased)
    }

    var isVideoFile: Bool {
        return VLCTianyiCloudFile.videoExtensions.contains(pathExtensionLowercased)
    }
}

// MARK: - Controller

final class VLCTianyiCloudController: VLCCloudStorageController {

    @objc static let tianyiInstance = VLCTianyiCloudController()

    // MARK: Constants (shared with the login flow in this file)

    static let appId = "9317140619"
    static let loginClientType = "10020"
    static let apiClientType = "TELEPC"
    static let apiVersion = "7.2.4.0"
    static let channelId = "web_cloud.189.cn"
    static let webURL = "https://cloud.189.cn"
    static let authURL = "https://open.e.189.cn"
    static let apiURL = "https://api.cloud.189.cn"
    static let returnUrl = "https://m.cloud.189.cn/zhuanti/2020/loginErrorPc/index.html"
    static let rootFolderId = "-11"
    static let browserUserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36"

    static let accessTokenDefaultsKey = "vlc-tianyi-access-token"
    static let refreshTokenDefaultsKey = "vlc-tianyi-refresh-token"
    static let sessionKeyDefaultsKey = "vlc-tianyi-session-key"
    static let sessionSecretDefaultsKey = "vlc-tianyi-session-secret"
    static let userFingerDefaultsKey = "vlc-tianyi-user-finger"

    private(set) var files: [VLCTianyiCloudFile] = []

    private lazy var urlSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        return URLSession(configuration: configuration)
    }()

    private var downloadDelegate: VLCTianyiCloudDownloadDelegate?
    private lazy var downloadSession: URLSession = {
        let delegate = VLCTianyiCloudDownloadDelegate()
        delegate.controller = self
        self.downloadDelegate = delegate
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 300
        return URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }()
    private var pendingDownloadNames: [Int: String] = [:]

    private var isRefreshingSession = false

    override var currentListFiles: [Any] {
        return files
    }

    // MARK: - Stored state

    static var accessToken: String {
        return UserDefaults.standard.string(forKey: accessTokenDefaultsKey) ?? ""
    }

    static var refreshToken: String {
        return UserDefaults.standard.string(forKey: refreshTokenDefaultsKey) ?? ""
    }

    static var sessionKey: String {
        return UserDefaults.standard.string(forKey: sessionKeyDefaultsKey) ?? ""
    }

    static var sessionSecret: String {
        return UserDefaults.standard.string(forKey: sessionSecretDefaultsKey) ?? ""
    }

    static var userFinger: String {
        let defaults = UserDefaults.standard
        if let existing = defaults.string(forKey: userFingerDefaultsKey), !existing.isEmpty {
            return existing
        }
        let generated = String(format: "%010d", Int.random(in: 0..<1000000000))
        defaults.set(generated, forKey: userFingerDefaultsKey)
        return generated
    }

    static func storeSession(accessToken: String, refreshToken: String, sessionKey: String, sessionSecret: String) {
        let defaults = UserDefaults.standard
        defaults.set(accessToken, forKey: accessTokenDefaultsKey)
        defaults.set(refreshToken, forKey: refreshTokenDefaultsKey)
        defaults.set(sessionKey, forKey: sessionKeyDefaultsKey)
        defaults.set(sessionSecret, forKey: sessionSecretDefaultsKey)
    }

    // MARK: - Session handling

    override func startSession() {
        if VLCTianyiCloudController.accessToken.isEmpty || VLCTianyiCloudController.sessionKey.isEmpty {
            isAuthorized = false
            return
        }
        isAuthorized = true
    }

    override func logout() {
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: VLCTianyiCloudController.accessTokenDefaultsKey)
        defaults.removeObject(forKey: VLCTianyiCloudController.refreshTokenDefaultsKey)
        defaults.removeObject(forKey: VLCTianyiCloudController.sessionKeyDefaultsKey)
        defaults.removeObject(forKey: VLCTianyiCloudController.sessionSecretDefaultsKey)
        files = []
        isAuthorized = false
        delegate?.mediaListUpdated()
    }

    // MARK: - QR login

    static func newLoginFlow() -> VLCTianyiCloudLoginFlow {
        return VLCTianyiCloudLoginFlow()
    }

    // MARK: - Directory listing

    override func requestDirectoryListing(atPath path: String!) {
        if !isAuthorized {
            files = []
            delegate?.mediaListUpdated()
            return
        }
        let folderId: String
        if let path = path, !path.isEmpty {
            folderId = path
        } else {
            folderId = VLCTianyiCloudController.rootFolderId
        }
        listFiles(folderId: folderId, allowRefresh: true)
    }

    private func listFiles(folderId: String, allowRefresh: Bool) {
        // Personal cloud endpoints have NO "/person/file" prefix (only family cloud uses "/family/file/...").
        var components = URLComponents(string: VLCTianyiCloudController.apiURL + "/listFiles.action")
        components?.queryItems = [
            URLQueryItem(name: "folderId", value: folderId),
            URLQueryItem(name: "fileType", value: "0"),
            URLQueryItem(name: "mediaAttr", value: "0"),
            URLQueryItem(name: "iconOption", value: "5"),
            URLQueryItem(name: "pageNum", value: "1"),
            URLQueryItem(name: "pageSize", value: "1000"),
            URLQueryItem(name: "recursive", value: "0"),
            URLQueryItem(name: "orderBy", value: "name"),
            URLQueryItem(name: "descending", value: "false"),
            URLQueryItem(name: "clientType", value: VLCTianyiCloudController.apiClientType),
            URLQueryItem(name: "version", value: VLCTianyiCloudController.apiVersion),
            URLQueryItem(name: "channelId", value: VLCTianyiCloudController.channelId),
            URLQueryItem(name: "rand", value: VLCTianyiCloudController.randSuffix())
        ]
        guard let url = components?.url else { return }
        var request = URLRequest(url: url)
        VLCTianyiCloudController.applySignatureHeaders(to: &request, method: "GET", urlPath: url.path)
        let task = urlSession.dataTask(with: request) { [weak self] data, _, error in
            guard let self = self else { return }
            if error == nil, let data = data, let bodyString = String(data: data, encoding: .utf8) {
                if allowRefresh && (bodyString.contains("InvalidSessionKey") || bodyString.contains("userSessionBO is null")) {
                    self.refreshSession { [weak self] success in
                        guard let self = self else { return }
                        if success {
                            self.listFiles(folderId: folderId, allowRefresh: false)
                        } else {
                            self.finishListing(with: [])
                        }
                    }
                    return
                }
                if let parsed = self.parseFileListResponse(data, parentFolderId: folderId) {
                    self.finishListing(with: parsed)
                    return
                }
            }
            self.finishListing(with: [])
        }
        task.resume()
    }

    private func finishListing(with parsed: [VLCTianyiCloudFile]) {
        files = parsed
        DispatchQueue.main.async { [weak self] in
            self?.delegate?.mediaListUpdated()
        }
    }

    private func parseFileListResponse(_ data: Data, parentFolderId: String) -> [VLCTianyiCloudFile]? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let fileListAO = json["fileListAO"] as? [String: Any] else {
            return nil
        }
        var parsed: [VLCTianyiCloudFile] = []
        if let folderList = fileListAO["folderList"] as? [[String: Any]] {
            for folder in folderList {
                let folderId = VLCTianyiCloudController.stringValue(of: folder["id"]) ?? ""
                guard !folderId.isEmpty, let name = folder["name"] as? String else { continue }
                let parentId = VLCTianyiCloudController.stringValue(of: folder["parentId"]) ?? parentFolderId
                parsed.append(VLCTianyiCloudFile(fileId: folderId, name: name, isDirectory: true, size: 0, parentId: parentId))
            }
        }
        if let fileList = fileListAO["fileList"] as? [[String: Any]] {
            for file in fileList {
                let fileId = VLCTianyiCloudController.stringValue(of: file["id"]) ?? ""
                guard !fileId.isEmpty, let name = file["name"] as? String else { continue }
                let size = (file["size"] as? NSNumber)?.int64Value ?? 0
                parsed.append(VLCTianyiCloudFile(fileId: fileId, name: name, isDirectory: false, size: size, parentId: parentFolderId))
            }
        }
        parsed.sort { a, b in
            if a.isDirectory != b.isDirectory {
                return a.isDirectory
            }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
        return parsed
    }

    // MARK: - Session refresh

    private func refreshSession(completion: @escaping (Bool) -> Void) {
        if isRefreshingSession {
            completion(false)
            return
        }
        isRefreshingSession = true
        var components = URLComponents(string: VLCTianyiCloudController.apiURL + "/getSessionForPC.action")
        components?.queryItems = [
            URLQueryItem(name: "appId", value: VLCTianyiCloudController.appId),
            URLQueryItem(name: "accessToken", value: VLCTianyiCloudController.accessToken),
            URLQueryItem(name: "clientType", value: VLCTianyiCloudController.apiClientType),
            URLQueryItem(name: "version", value: VLCTianyiCloudController.apiVersion),
            URLQueryItem(name: "channelId", value: VLCTianyiCloudController.channelId),
            URLQueryItem(name: "rand", value: VLCTianyiCloudController.randSuffix()),
            URLQueryItem(name: "returnType", value: "JSON")
        ]
        guard let url = components?.url else {
            isRefreshingSession = false
            completion(false)
            return
        }
        var request = URLRequest(url: url)
        request.setValue(UUID().uuidString, forHTTPHeaderField: "X-Request-ID")
        let task = urlSession.dataTask(with: request) { [weak self] data, _, _ in
            guard let self = self else { return }
            self.isRefreshingSession = false
            guard let data = data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let sessionKey = json["sessionKey"] as? String,
                  let sessionSecret = json["sessionSecret"] as? String else {
                completion(false)
                return
            }
            let defaults = UserDefaults.standard
            defaults.set(sessionKey, forKey: VLCTianyiCloudController.sessionKeyDefaultsKey)
            defaults.set(sessionSecret, forKey: VLCTianyiCloudController.sessionSecretDefaultsKey)
            completion(true)
        }
        task.resume()
    }

    // MARK: - Playback

    func playFile(_ file: VLCTianyiCloudFile) {
        fetchDownloadLink(for: file) { url in
            guard let url = url, let media = VLCMedia(url: url) else { return }
            media.addOption(":http-user-agent=" + VLCTianyiCloudController.browserUserAgent)
            let mediaList = VLCMediaList()
            _ = mediaList.add(media)
            let playbackService = PlaybackService.sharedInstance()
            playbackService.playMediaList(mediaList, firstIndex: 0, subtitlesFilePath: nil)
        }
    }

    private func fetchDownloadLink(for file: VLCTianyiCloudFile, completion: @escaping (URL?) -> Void) {
        var components = URLComponents(string: VLCTianyiCloudController.apiURL + "/getFileDownloadUrl.action")
        components?.queryItems = [
            URLQueryItem(name: "fileId", value: file.fileId),
            URLQueryItem(name: "dt", value: "3"),
            URLQueryItem(name: "flag", value: "1"),
            URLQueryItem(name: "clientType", value: VLCTianyiCloudController.apiClientType),
            URLQueryItem(name: "version", value: VLCTianyiCloudController.apiVersion),
            URLQueryItem(name: "channelId", value: VLCTianyiCloudController.channelId),
            URLQueryItem(name: "rand", value: VLCTianyiCloudController.randSuffix())
        ]
        guard let url = components?.url else {
            completion(nil)
            return
        }
        var request = URLRequest(url: url)
        VLCTianyiCloudController.applySignatureHeaders(to: &request, method: "GET", urlPath: url.path)
        let task = urlSession.dataTask(with: request) { data, _, _ in
            var result: URL?
            if let data = data,
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               var downloadUrl = json["fileDownloadUrl"] as? String {
                downloadUrl = downloadUrl.replacingOccurrences(of: "&amp;", with: "&")
                if downloadUrl.hasPrefix("http://") {
                    downloadUrl = "https://" + String(downloadUrl.dropFirst("http://".count))
                }
                result = URL(string: downloadUrl)
            }
            DispatchQueue.main.async {
                completion(result)
            }
        }
        task.resume()
    }

    // MARK: - Download

    func downloadFileToDocumentFolder(_ file: VLCTianyiCloudFile) {
        delegate?.operationWithProgressInformationStarted?()
        fetchDownloadLink(for: file) { [weak self] url in
            guard let url = url, let self = self else {
                DispatchQueue.main.async {
                    self?.delegate?.operationWithProgressInformationStopped?()
                }
                return
            }
            var request = URLRequest(url: url)
            request.setValue(VLCTianyiCloudController.browserUserAgent, forHTTPHeaderField: "User-Agent")
            let task = self.downloadSession.downloadTask(with: request)
            self.pendingDownloadNames[task.taskIdentifier] = file.name
            task.resume()
        }
    }

    fileprivate func handleDownloadProgress(_ progress: Double) {
        DispatchQueue.main.async { [weak self] in
            self?.delegate?.currentProgressInformation?(CGFloat(progress))
        }
    }

    fileprivate func handleDownloadFinished(taskIdentifier: Int, temporaryURL: URL?, error: Error?) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            let name = self.pendingDownloadNames.removeValue(forKey: taskIdentifier) ?? "file"
            defer {
                self.delegate?.operationWithProgressInformationStopped?()
#if os(iOS)
                NotificationCenter.default.post(name: .VLCNewFileAddedNotification, object: self)
#endif
            }
            guard error == nil, let temporaryURL = temporaryURL else { return }
            guard let documentsDirectory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
            let destinationURL = VLCTianyiCloudController.uniqueDestinationURL(for: name, in: documentsDirectory)
            do {
                try? FileManager.default.removeItem(at: destinationURL)
                try FileManager.default.moveItem(at: temporaryURL, to: destinationURL)
            } catch {
                print("VLCTianyiCloudController: failed to move downloaded file: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Helpers

    static func stringValue(of value: Any?) -> String? {
        if let string = value as? String {
            return string
        }
        if let number = value as? NSNumber {
            return number.stringValue
        }
        return nil
    }

    static func randSuffix() -> String {
        return "\(Int.random(in: 0..<100000))_\(Int.random(in: 0..<10000000000))"
    }

    static func applySignatureHeaders(to request: inout URLRequest, method: String, urlPath: String) {
        let date = VLCTianyiCloudController.httpDateString()
        let sessionKey = VLCTianyiCloudController.sessionKey
        let sessionSecret = VLCTianyiCloudController.sessionSecret
        let signature = VLCTianyiCloudController.hmacSHA1Hex(key: sessionSecret,
                                                             string: "SessionKey=\(sessionKey)&Operate=\(method)&RequestURI=\(urlPath)&Date=\(date)")
        request.setValue(date, forHTTPHeaderField: "Date")
        request.setValue(sessionKey, forHTTPHeaderField: "SessionKey")
        request.setValue(UUID().uuidString, forHTTPHeaderField: "X-Request-ID")
        request.setValue(signature, forHTTPHeaderField: "Signature")
        request.setValue("application/json;charset=UTF-8", forHTTPHeaderField: "Accept")
        request.setValue(VLCTianyiCloudController.webURL, forHTTPHeaderField: "Referer")
    }

    static func httpDateString() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter.string(from: Date())
    }

    static func hmacSHA1Hex(key: String, string: String) -> String {
        let keyData = Data(key.utf8)
        let messageData = Data(string.utf8)
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
        keyData.withUnsafeBytes { keyBytes in
            messageData.withUnsafeBytes { messageBytes in
                let keyPointer = keyBytes.baseAddress?.assumingMemoryBound(to: UInt8.self)
                let messagePointer = messageBytes.baseAddress?.assumingMemoryBound(to: UInt8.self)
                CCHmac(CCHmacAlgorithm(kCCHmacAlgSHA1),
                       keyPointer, keyData.count,
                       messagePointer, messageData.count,
                       &digest)
            }
        }
        return digest.map { String(format: "%02x", $0) }.joined().uppercased()
    }

    static func formBody(_ parameters: [String: String]) -> Data {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        var parts: [String] = []
        for (name, value) in parameters {
            let encodedName = name.addingPercentEncoding(withAllowedCharacters: allowed) ?? name
            let encodedValue = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
            parts.append("\(encodedName)=\(encodedValue)")
        }
        return parts.joined(separator: "&").data(using: .utf8) ?? Data()
    }

    static func qrCodeImage(for string: String) -> UIImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(string.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let outputImage = filter.outputImage else { return nil }
        let scaledImage = outputImage.transformed(by: CGAffineTransform(scaleX: 12, y: 12))
        let context = CIContext()
        guard let cgImage = context.createCGImage(scaledImage, from: scaledImage.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }

    static func uniqueDestinationURL(for fileName: String, in directory: URL) -> URL {
        let fileManager = FileManager.default
        let candidate = directory.appendingPathComponent(fileName)
        guard fileManager.fileExists(atPath: candidate.path) else { return candidate }
        let fileExtension = candidate.pathExtension
        let stem: String
        if fileExtension.isEmpty {
            stem = fileName
        } else {
            stem = String(fileName.dropLast(fileExtension.count + 1))
        }
        var counter = 1
        var next = candidate
        while fileManager.fileExists(atPath: next.path) && counter < 1000 {
            let newName = fileExtension.isEmpty ? "\(stem) (\(counter))" : "\(stem) (\(counter)).\(fileExtension)"
            next = directory.appendingPathComponent(newName)
            counter += 1
        }
        return next
    }
}

// MARK: - Redirect reader

/// Stops after each redirect hop so the Location header can be inspected.
private final class VLCTianyiRedirectReader: NSObject, URLSessionDelegate {
    var lastRedirectURL: URL?

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        lastRedirectURL = request.url
        // Follow the redirect chain; the LAST value captured before the final
        // 200 page is the login-page URL that carries lt/reqId.
        completionHandler(request)
    }
}

// MARK: - QR login flow

final class VLCTianyiCloudLoginFlow: NSObject {

    private let urlSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        return URLSession(configuration: configuration)
    }()

    private var lt = ""
    private var reqId = ""
    private var paramId = ""
    private var refererString = VLCTianyiCloudController.authURL
    private var uuid = ""
    private var encryUuid = ""
    private var pollCount = 0
    private var cancelled = false

    // The flow object is kept alive by its in-flight URL requests, so
    // closures must capture self strongly while polling is in progress.
    func start(onQRCode: @escaping (UIImage?) -> Void, completion: @escaping (Bool, String?) -> Void) {
        fetchLoginParameters { success, message in
            if self.cancelled { return }
            guard success else {
                completion(false, message ?? "无法初始化登录")
                return
            }
            self.fetchUUID { qrSuccess, qrMessage in
                if self.cancelled { return }
                guard qrSuccess else {
                    completion(false, qrMessage ?? "无法获取二维码")
                    return
                }
                DispatchQueue.main.async {
                    onQRCode(VLCTianyiCloudController.qrCodeImage(for: self.uuid))
                }
                self.pollLoginState(completion: completion)
            }
        }
    }

    func cancel() {
        cancelled = true
    }

    // Step 1: unifyLoginForPC -> 302 unifyAccountLogin -> 302 login page URL carrying lt/reqId.
    // Auto-redirect hides the intermediate Location header, so use a dedicated
    // session whose delegate stops after the FIRST redirect and reads Location.
    private func fetchLoginParameters(completion: @escaping (Bool, String?) -> Void) {
        var components = URLComponents(string: VLCTianyiCloudController.webURL + "/api/portal/unifyLoginForPC.action")
        components?.queryItems = [
            URLQueryItem(name: "appId", value: VLCTianyiCloudController.appId),
            URLQueryItem(name: "clientType", value: VLCTianyiCloudController.loginClientType),
            URLQueryItem(name: "returnURL", value: VLCTianyiCloudController.returnUrl),
            URLQueryItem(name: "timeStamp", value: String(Int(Date().timeIntervalSince1970 * 1000)))
        ]
        guard let url = components?.url else {
            completion(false, nil)
            return
        }
        var request = URLRequest(url: url)
        request.setValue(VLCTianyiCloudController.browserUserAgent, forHTTPHeaderField: "User-Agent")
        let firstHopDelegate = VLCTianyiRedirectReader()
        let redirectSession = URLSession(configuration: .ephemeral, delegate: firstHopDelegate, delegateQueue: nil)
        let task = redirectSession.dataTask(with: request) { [weak self] data, response, error in
            defer { redirectSession.finishTasksAndInvalidate() }
            guard let self = self else { return }
            guard error == nil else {
                completion(false, "网络错误")
                return
            }
            // The delegate captured the Location of the last 302 it saw. On the
            // login page URL the parameters are on the query string.
            var candidateURL: URL? = firstHopDelegate.lastRedirectURL
            if let direct = (response as? HTTPURLResponse)?.url, direct?.absoluteString.contains("lt=") == true {
                candidateURL = direct
            }
            // If we were not redirected (shouldn't happen), fall back to page scraping.
            let body = String(data: data ?? Data(), encoding: .utf8) ?? ""
            var ltValue = ""
            var reqIdValue = ""
            var paramIdValue = ""
            var encryptUrlValue = ""
            if let url = candidateURL, let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems {
                for item in items {
                    switch item.name {
                    case "lt": ltValue = item.value ?? ""
                    case "reqId": reqIdValue = item.value ?? ""
                    case "paramId": paramIdValue = item.value ?? ""
                    case "encryptUrl": encryptUrlValue = item.value ?? ""
                    default: break
                    }
                }
                self.refererString = url.absoluteString
            }
            if ltValue.isEmpty || reqIdValue.isEmpty {
                ltValue = self.match(body, pattern: "lt = \"(.+?)\"") ?? ""
                reqIdValue = self.match(body, pattern: "reqId = \"(.+?)\"") ?? ""
                paramIdValue = self.match(body, pattern: "paramId = \"(.+?)\"") ?? ""
            }
            if !encryptUrlValue.isEmpty {
                // The login page is the new SPA variant; keep the full URL as Referer including encryptUrl.
            }
            guard !ltValue.isEmpty, !reqIdValue.isEmpty else {
                completion(false, "无法获取登录参数")
                return
            }
            self.lt = ltValue
            self.reqId = reqIdValue
            self.paramId = paramIdValue
            if paramIdValue.isEmpty {
                self.fetchParamId { success in
                    completion(success, success ? nil : "无法获取登录配置")
                }
            } else {
                completion(true, nil)
            }
        }
        task.resume()
    }

    // Step 2: appConf.do -> paramId
    private func fetchParamId(completion: @escaping (Bool) -> Void) {
        guard let url = URL(string: VLCTianyiCloudController.authURL + "/api/logbox/oauth2/appConf.do") else {
            completion(false)
            return
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue(reqId, forHTTPHeaderField: "REQID")
        request.setValue(lt, forHTTPHeaderField: "lt")
        request.setValue(VLCTianyiCloudController.userFinger, forHTTPHeaderField: "user-finger")
        request.setValue(refererString, forHTTPHeaderField: "Referer")
        request.httpBody = VLCTianyiCloudController.formBody(["version": "2.0", "appKey": VLCTianyiCloudController.appId])
        let task = urlSession.dataTask(with: request) { data, _, _ in
            guard let data = data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let appConfData = json["data"] as? [String: Any],
                  let paramId = appConfData["paramId"] as? String, !paramId.isEmpty else {
                completion(false)
                return
            }
            self.paramId = paramId
            completion(true)
        }
        task.resume()
    }

    // Step 3: getUUID.do -> uuid, encryuuid
    private func fetchUUID(completion: @escaping (Bool, String?) -> Void) {
        guard let url = URL(string: VLCTianyiCloudController.authURL + "/api/logbox/oauth2/getUUID.do") else {
            completion(false, nil)
            return
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue(VLCTianyiCloudController.browserUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(reqId, forHTTPHeaderField: "REQID")
        request.setValue(lt, forHTTPHeaderField: "lt")
        request.setValue(VLCTianyiCloudController.userFinger, forHTTPHeaderField: "user-finger")
        request.setValue(refererString, forHTTPHeaderField: "Referer")
        request.httpBody = VLCTianyiCloudController.formBody(["appId": VLCTianyiCloudController.appId])
        let task = urlSession.dataTask(with: request) { data, _, _ in
            guard let data = data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let uuidValue = json["uuid"] as? String, !uuidValue.isEmpty else {
                completion(false, nil)
                return
            }
            self.uuid = uuidValue
            self.encryUuid = json["encryuuid"] as? String ?? ""
            completion(true, nil)
        }
        task.resume()
    }

    // Step 4: poll qrcodeLoginState.do
    private func pollLoginState(completion: @escaping (Bool, String?) -> Void) {
        pollCount += 1
        if cancelled {
            return
        }
        if pollCount > 120 {
            completion(false, "二维码已超时，请重新登录")
            return
        }
        guard let url = URL(string: VLCTianyiCloudController.authURL + "/api/logbox/oauth2/qrcodeLoginState.do") else {
            completion(false, nil)
            return
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue(VLCTianyiCloudController.browserUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(reqId, forHTTPHeaderField: "REQID")
        request.setValue(lt, forHTTPHeaderField: "lt")
        request.setValue(VLCTianyiCloudController.userFinger, forHTTPHeaderField: "user-finger")
        request.setValue(refererString, forHTTPHeaderField: "Referer")
        let now = Date()
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT+8")
        formatter.dateFormat = "yyyy-MM-ddHH:mm:ss.SSS"
        let form: [String: String] = [
            "appId": VLCTianyiCloudController.appId,
            "clientType": "1",
            "returnUrl": VLCTianyiCloudController.returnUrl,
            "paramId": paramId,
            "uuid": uuid,
            "encryuuid": encryUuid,
            "cb_SaveName": "3",
            "isOauth2": "false",
            "state": "",
            "date": formatter.string(from: now),
            "timeStamp": String(Int(now.timeIntervalSince1970 * 1000))
        ]
        request.httpBody = VLCTianyiCloudController.formBody(form)
        let task = urlSession.dataTask(with: request) { data, _, _ in
            guard let data = data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let status = VLCTianyiCloudController.stringValue(of: json["status"]).flatMap({ Int($0) }) else {
                completion(false, "查询登录状态失败")
                return
            }
            if status == 0 {
                guard let redirectUrl = json["redirectUrl"] as? String, !redirectUrl.isEmpty else {
                    completion(false, "登录回调地址获取失败")
                    return
                }
                self.exchangeSession(redirectUrl: redirectUrl, completion: completion)
                return
            }
            if status == -106 || status == -11002 {
                DispatchQueue.global().asyncAfter(deadline: .now() + 2.5) {
                    self.pollLoginState(completion: completion)
                }
                return
            }
            if status == -11001 {
                completion(false, "二维码已过期，请重新登录")
                return
            }
            completion(false, json["msg"] as? String ?? "登录失败")
        }
        task.resume()
    }

    // Step 5: getSessionForPC.action -> tokens
    private func exchangeSession(redirectUrl: String, completion: @escaping (Bool, String?) -> Void) {
        var components = URLComponents(string: VLCTianyiCloudController.apiURL + "/getSessionForPC.action")
        components?.queryItems = [
            URLQueryItem(name: "redirectURL", value: redirectUrl),
            URLQueryItem(name: "clientType", value: VLCTianyiCloudController.apiClientType),
            URLQueryItem(name: "version", value: VLCTianyiCloudController.apiVersion),
            URLQueryItem(name: "channelId", value: VLCTianyiCloudController.channelId),
            URLQueryItem(name: "rand", value: VLCTianyiCloudController.randSuffix()),
            URLQueryItem(name: "returnType", value: "JSON")
        ]
        guard let url = components?.url else {
            completion(false, nil)
            return
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(UUID().uuidString, forHTTPHeaderField: "X-Request-ID")
        let task = urlSession.dataTask(with: request) { data, _, _ in
            guard let data = data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let accessToken = json["accessToken"] as? String, !accessToken.isEmpty,
                  let sessionKey = json["sessionKey"] as? String,
                  let sessionSecret = json["sessionSecret"] as? String else {
                completion(false, "获取会话失败")
                return
            }
            let refreshToken = json["refreshToken"] as? String ?? ""
            VLCTianyiCloudController.storeSession(accessToken: accessToken,
                                                  refreshToken: refreshToken,
                                                  sessionKey: sessionKey,
                                                  sessionSecret: sessionSecret)
            completion(true, nil)
        }
        task.resume()
    }

    private func match(_ body: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(body.startIndex..., in: body)
        guard let result = regex.firstMatch(in: body, options: [], range: range),
              result.numberOfRanges > 1,
              let matchRange = Range(result.range(at: 1), in: body) else {
            return nil
        }
        return String(body[matchRange])
    }
}

// MARK: - Download delegate

private final class VLCTianyiCloudDownloadDelegate: NSObject, URLSessionDownloadDelegate {

    weak var controller: VLCTianyiCloudController?

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        controller?.handleDownloadProgress(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        controller?.handleDownloadFinished(taskIdentifier: downloadTask.taskIdentifier, temporaryURL: location, error: nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error = error else { return }
        controller?.handleDownloadFinished(taskIdentifier: task.taskIdentifier, temporaryURL: nil, error: error)
    }
}
