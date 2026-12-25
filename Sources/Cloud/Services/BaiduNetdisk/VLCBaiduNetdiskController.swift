/*****************************************************************************
 * VLCBaiduNetdiskController.swift
 * VLC for iOS (customized build)
 *****************************************************************************
 * Adds Baidu Netdisk (百度网盘) browsing, streaming and download support
 * based on the official Baidu Netdisk Open Platform APIs (OAuth 2.0 + xpan).
 *
 * Users must register their own open platform application to obtain
 * AppKey / SecretKey and enter them once in the login panel.
 *****************************************************************************/

import Foundation

// MARK: - File model

final class VLCBaiduNetdiskFile: NSObject {
    let fsId: Int64
    let path: String
    let name: String
    let isDirectory: Bool
    let size: Int64

    init(fsId: Int64, path: String, name: String, isDirectory: Bool, size: Int64) {
        self.fsId = fsId
        self.path = path
        self.name = name
        self.isDirectory = isDirectory
        self.size = size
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
        return VLCBaiduNetdiskFile.audioExtensions.contains(pathExtensionLowercased)
    }

    var isVideoFile: Bool {
        return VLCBaiduNetdiskFile.videoExtensions.contains(pathExtensionLowercased)
    }
}

// MARK: - Controller

final class VLCBaiduNetdiskController: VLCCloudStorageController {

    @objc static let baiduInstance = VLCBaiduNetdiskController()

    private static let appKeyDefaultsKey = "vlc-baidu-appkey"
    private static let secretKeyDefaultsKey = "vlc-baidu-secretkey"
    private static let accessTokenDefaultsKey = "vlc-baidu-access-token"
    private static let refreshTokenDefaultsKey = "vlc-baidu-refresh-token"
    private static let expiryDefaultsKey = "vlc-baidu-token-expiry"

    private(set) var files: [VLCBaiduNetdiskFile] = []

    private lazy var urlSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        return URLSession(configuration: configuration)
    }()

    private var downloadDelegate: VLCBaiduNetdiskDownloadDelegate?
    private lazy var downloadSession: URLSession = {
        let delegate = VLCBaiduNetdiskDownloadDelegate()
        delegate.controller = self
        self.downloadDelegate = delegate
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 300
        return URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }()
    private var pendingDownloadNames: [Int: String] = [:]

    override var currentListFiles: [Any] {
        return files
    }

    // MARK: - Credentials

    class var appKey: String {
        return UserDefaults.standard.string(forKey: appKeyDefaultsKey) ?? ""
    }

    class var secretKey: String {
        return UserDefaults.standard.string(forKey: secretKeyDefaultsKey) ?? ""
    }

    class var accessToken: String {
        return UserDefaults.standard.string(forKey: accessTokenDefaultsKey) ?? ""
    }

    class var hasStoredCredentials: Bool {
        return !appKey.isEmpty && !secretKey.isEmpty
    }

    class func storeCredentials(appKey newAppKey: String, secretKey newSecretKey: String) {
        let defaults = UserDefaults.standard
        defaults.set(newAppKey, forKey: appKeyDefaultsKey)
        defaults.set(newSecretKey, forKey: secretKeyDefaultsKey)
    }

    class var authorizeURL: URL? {
        guard !appKey.isEmpty else { return nil }
        var components = URLComponents(string: "https://openapi.baidu.com/oauth/2.0/authorize")
        components?.queryItems = [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: appKey),
            URLQueryItem(name: "redirect_uri", value: "oob"),
            URLQueryItem(name: "scope", value: "basic,netdisk"),
            URLQueryItem(name: "display", value: "mobile")
        ]
        return components?.url
    }

    // MARK: - Session handling

    override func startSession() {
        if VLCBaiduNetdiskController.accessToken.isEmpty {
            isAuthorized = false
            return
        }
        isAuthorized = true
        let expiry = UserDefaults.standard.double(forKey: VLCBaiduNetdiskController.expiryDefaultsKey)
        if expiry > 0 && Date().timeIntervalSince1970 > (expiry - 3600) {
            refreshAccessToken { [weak self] success, _ in
                guard let self = self else { return }
                if success {
                    self.delegate?.mediaListUpdated()
                } else {
                    self.logout()
                }
            }
        }
    }

    class func exchangeAuthorizationCode(_ code: String, completion: @escaping (Bool, String?) -> Void) {
        var components = URLComponents(string: "https://openapi.baidu.com/oauth/2.0/token")
        components?.queryItems = [
            URLQueryItem(name: "grant_type", value: "authorization_code"),
            URLQueryItem(name: "code", value: code),
            URLQueryItem(name: "client_id", value: appKey),
            URLQueryItem(name: "client_secret", value: secretKey),
            URLQueryItem(name: "redirect_uri", value: "oob")
        ]
        guard let url = components?.url else {
            completion(false, "请先填写 AppKey 和 SecretKey")
            return
        }
        requestToken(url: url, completion: completion)
    }

    private func refreshAccessToken(completion: @escaping (Bool, String?) -> Void) {
        var components = URLComponents(string: "https://openapi.baidu.com/oauth/2.0/token")
        components?.queryItems = [
            URLQueryItem(name: "grant_type", value: "refresh_token"),
            URLQueryItem(name: "refresh_token", value: UserDefaults.standard.string(forKey: VLCBaiduNetdiskController.refreshTokenDefaultsKey) ?? ""),
            URLQueryItem(name: "client_id", value: VLCBaiduNetdiskController.appKey),
            URLQueryItem(name: "client_secret", value: VLCBaiduNetdiskController.secretKey)
        ]
        guard let url = components?.url else {
            completion(false, nil)
            return
        }
        VLCBaiduNetdiskController.requestToken(url: url, completion: completion)
    }

    private class func requestToken(url: URL, completion: @escaping (Bool, String?) -> Void) {
        let task = URLSession.shared.dataTask(with: url) { data, _, _ in
            guard let data = data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                DispatchQueue.main.async { completion(false, nil) }
                return
            }
            if let errorMessage = json["error_description"] as? String {
                DispatchQueue.main.async { completion(false, errorMessage) }
                return
            }
            if let errorMessage = json["error"] as? String {
                DispatchQueue.main.async { completion(false, errorMessage) }
                return
            }
            guard let accessToken = json["access_token"] as? String else {
                DispatchQueue.main.async { completion(false, nil) }
                return
            }
            let defaults = UserDefaults.standard
            defaults.set(accessToken, forKey: accessTokenDefaultsKey)
            if let refreshToken = json["refresh_token"] as? String {
                defaults.set(refreshToken, forKey: refreshTokenDefaultsKey)
            }
            let expiresIn = (json["expires_in"] as? NSNumber)?.doubleValue ?? 2592000
            defaults.set(Date().timeIntervalSince1970 + expiresIn, forKey: expiryDefaultsKey)
            DispatchQueue.main.async { completion(true, nil) }
        }
        task.resume()
    }

    override func logout() {
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: VLCBaiduNetdiskController.accessTokenDefaultsKey)
        defaults.removeObject(forKey: VLCBaiduNetdiskController.refreshTokenDefaultsKey)
        defaults.removeObject(forKey: VLCBaiduNetdiskController.expiryDefaultsKey)
        files = []
        isAuthorized = false
        delegate?.mediaListUpdated()
    }

    // MARK: - Directory listing

    override func requestDirectoryListing(atPath path: String!) {
        if !isAuthorized {
            files = []
            delegate?.mediaListUpdated()
            return
        }
        let dir: String
        if let path = path, !path.isEmpty {
            dir = path
        } else {
            dir = "/"
        }
        var components = URLComponents(string: "https://pan.baidu.com/rest/2.0/xpan/file")
        components?.queryItems = [
            URLQueryItem(name: "method", value: "list"),
            URLQueryItem(name: "dir", value: dir),
            URLQueryItem(name: "order", value: "name"),
            URLQueryItem(name: "start", value: "0"),
            URLQueryItem(name: "limit", value: "1000"),
            URLQueryItem(name: "access_token", value: VLCBaiduNetdiskController.accessToken)
        ]
        guard let url = components?.url else { return }
        let task = urlSession.dataTask(with: url) { [weak self] data, _, error in
            guard let self = self else { return }
            var parsed: [VLCBaiduNetdiskFile] = []
            if error == nil, let data = data,
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               (json["errno"] as? NSNumber)?.intValue == 0,
               let list = json["list"] as? [[String: Any]] {
                for item in list {
                    guard let name = item["server_filename"] as? String else { continue }
                    let fsId = (item["fs_id"] as? NSNumber)?.int64Value ?? 0
                    let size = (item["size"] as? NSNumber)?.int64Value ?? 0
                    var isDirectory = false
                    if let flag = item["isdir"] as? NSNumber {
                        isDirectory = flag.intValue == 1
                    } else if let flag = item["dir"] as? NSNumber {
                        isDirectory = flag.intValue == 1
                    } else {
                        isDirectory = item["size"] == nil
                    }
                    let itemPath = item["path"] as? String ?? dir
                    parsed.append(VLCBaiduNetdiskFile(fsId: fsId, path: itemPath, name: name, isDirectory: isDirectory, size: size))
                }
                parsed.sort { a, b in
                    if a.isDirectory != b.isDirectory {
                        return a.isDirectory
                    }
                    return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
                }
            }
            self.files = parsed
            DispatchQueue.main.async {
                self.delegate?.mediaListUpdated()
            }
        }
        task.resume()
    }

    // MARK: - Playback

    func playFile(_ file: VLCBaiduNetdiskFile) {
        fetchDownloadLink(for: file) { url in
            guard let url = url, let media = VLCMedia(url: url) else { return }
            media.addOption(":http-user-agent=netdisk")
            let mediaList = VLCMediaList()
            _ = mediaList.add(media)
            let playbackService = PlaybackService.sharedInstance()
            playbackService.playMediaList(mediaList, firstIndex: 0, subtitlesFilePath: nil)
        }
    }

    private func fetchDownloadLink(for file: VLCBaiduNetdiskFile, completion: @escaping (URL?) -> Void) {
        var components = URLComponents(string: "https://pan.baidu.com/rest/2.0/xpan/multimedia")
        components?.queryItems = [
            URLQueryItem(name: "method", value: "filemetas"),
            URLQueryItem(name: "access_token", value: VLCBaiduNetdiskController.accessToken),
            URLQueryItem(name: "fsids", value: "[\(file.fsId)]"),
            URLQueryItem(name: "dlink", value: "1")
        ]
        guard let url = components?.url else {
            completion(nil)
            return
        }
        let task = urlSession.dataTask(with: url) { data, _, _ in
            var result: URL?
            if let data = data,
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               (json["errno"] as? NSNumber)?.intValue == 0,
               let list = json["list"] as? [[String: Any]],
               let first = list.first,
               let dlink = first["dlink"] as? String {
                var downloadLink = dlink
                if !downloadLink.contains("access_token") {
                    downloadLink += "&access_token=\(VLCBaiduNetdiskController.accessToken)"
                }
                result = URL(string: downloadLink)
            }
            DispatchQueue.main.async {
                completion(result)
            }
        }
        task.resume()
    }

    // MARK: - Download

    func downloadFileToDocumentFolder(_ file: VLCBaiduNetdiskFile) {
        delegate?.operationWithProgressInformationStarted?()
        fetchDownloadLink(for: file) { [weak self] url in
            guard let url = url, let self = self else {
                DispatchQueue.main.async {
                    self?.delegate?.operationWithProgressInformationStopped?()
                }
                return
            }
            var request = URLRequest(url: url)
            request.setValue("netdisk", forHTTPHeaderField: "User-Agent")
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
            let destinationURL = VLCBaiduNetdiskController.uniqueDestinationURL(for: name, in: documentsDirectory)
            do {
                try? FileManager.default.removeItem(at: destinationURL)
                try FileManager.default.moveItem(at: temporaryURL, to: destinationURL)
            } catch {
                print("VLCBaiduNetdiskController: failed to move downloaded file: \(error.localizedDescription)")
            }
        }
    }

    private class func uniqueDestinationURL(for fileName: String, in directory: URL) -> URL {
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

// MARK: - Download delegate

private final class VLCBaiduNetdiskDownloadDelegate: NSObject, URLSessionDownloadDelegate {

    weak var controller: VLCBaiduNetdiskController?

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
