/*****************************************************************************
 * VLCBaiduNetdiskViewController.swift
 * VLC for iOS (customized build)
 *****************************************************************************
 * Baidu Netdisk browser based on the generic VLCCloudStorageTableViewController.
 * Login uses the open platform OAuth flow with manual code entry ("oob").
 *****************************************************************************/

import Foundation
import SafariServices

final class VLCBaiduNetdiskViewController: VLCCloudStorageTableViewController {

    private var baiduController: VLCBaiduNetdiskController {
        return VLCBaiduNetdiskController.baiduInstance
    }

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()

        title = "百度网盘"
        loginButton?.setTitle(NSLocalizedString("LOGIN", comment: ""), for: .normal)

        cloudStorageLogo?.image = UIImage(named: "BaiduNetdiskCell")
        cloudStorageLogo?.contentMode = .scaleAspectFit

        controller = baiduController
        controller.delegate = self

        baiduController.startSession()
        updateViewAfterSessionChange()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        controller = baiduController
        controller.delegate = self
        updateViewAfterSessionChange()
    }

    // MARK: - Login

    override func loginAction(_ sender: Any!) {
        if !VLCBaiduNetdiskController.hasStoredCredentials {
            presentCredentialsAlert()
            return
        }
        presentLoginChoicesAlert()
    }

    private func presentCredentialsAlert() {
        let alert = UIAlertController(title: "百度网盘开放平台",
                                      message: "请输入你在百度网盘开放平台创建的应用密钥（回调地址请填写 oob，权限勾选 basic 和 netdisk）",
                                      preferredStyle: .alert)
        alert.addTextField { textField in
            textField.placeholder = "AppKey"
            textField.keyboardType = .asciiCapable
            textField.autocorrectionType = .no
            textField.text = VLCBaiduNetdiskController.appKey
        }
        alert.addTextField { textField in
            textField.placeholder = "SecretKey"
            textField.keyboardType = .asciiCapable
            textField.autocorrectionType = .no
            textField.text = VLCBaiduNetdiskController.secretKey
        }
        alert.addAction(UIAlertAction(title: NSLocalizedString("BUTTON_CANCEL", comment: ""), style: .cancel))
        alert.addAction(UIAlertAction(title: NSLocalizedString("BUTTON_SAVE", comment: ""), style: .default) { [weak self] _ in
            let appKey = alert.textFields?.first?.text ?? ""
            let secretKey = alert.textFields?.last?.text ?? ""
            VLCBaiduNetdiskController.storeCredentials(appKey: appKey, secretKey: secretKey)
            self?.presentLoginChoicesAlert()
        })
        present(alert, animated: true)
    }

    private func presentLoginChoicesAlert() {
        let alert = UIAlertController(title: "登录百度网盘",
                                      message: "第一步：点“打开授权页面”，登录并记住页面显示的“授权码”。第二步：回到这里点“粘贴授权码”。",
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: NSLocalizedString("BUTTON_CANCEL", comment: ""), style: .cancel))
        alert.addAction(UIAlertAction(title: "打开授权页面", style: .default) { [weak self] _ in
            self?.openAuthorizationPage()
        })
        alert.addAction(UIAlertAction(title: "粘贴授权码", style: .default) { [weak self] _ in
            self?.presentCodeEntryAlert()
        })
        present(alert, animated: true)
    }

    private func openAuthorizationPage() {
        guard let url = VLCBaiduNetdiskController.authorizeURL else {
            presentCredentialsAlert()
            return
        }
        authorizationInProgress = true
        let safari = SFSafariViewController(url: url)
        present(safari, animated: true)
    }

    private func presentCodeEntryAlert() {
        let alert = UIAlertController(title: "输入授权码",
                                      message: "请粘贴授权页面显示的授权码",
                                      preferredStyle: .alert)
        alert.addTextField { textField in
            textField.placeholder = "授权码"
            textField.keyboardType = .asciiCapable
            textField.autocorrectionType = .no
        }
        alert.addAction(UIAlertAction(title: NSLocalizedString("BUTTON_CANCEL", comment: ""), style: .cancel))
        alert.addAction(UIAlertAction(title: NSLocalizedString("BUTTON_DONE", comment: ""), style: .default) { [weak self] _ in
            let code = alert.textFields?.first?.text ?? ""
            self?.exchangeCode(code)
        })
        present(alert, animated: true)
    }

    private func exchangeCode(_ code: String) {
        guard !code.isEmpty else { return }
        authorizationInProgress = true
        VLCBaiduNetdiskController.exchangeAuthorizationCode(code) { [weak self] success, errorMessage in
            guard let self = self else { return }
            self.authorizationInProgress = false
            if success {
                self.baiduController.startSession()
                self.currentPath = ""
                self.updateViewAfterSessionChange()
                self.requestInformationForCurrentPath()
            } else {
                let message = errorMessage ?? "授权失败，请重试"
                let alert = UIAlertController(title: "百度网盘", message: message, preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: NSLocalizedString("BUTTON_OK", comment: ""), style: .default))
                self.present(alert, animated: true)
            }
        }
    }

    // MARK: - UITableViewDataSource

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cellIdentifier = "BaiduNetdiskCell"
        var cell = tableView.dequeueReusableCell(withIdentifier: cellIdentifier) as? VLCCloudStorageTableViewCell
        if cell == nil {
            cell = VLCCloudStorageTableViewCell(reuseIdentifier: cellIdentifier)
        }
        guard let file = baiduController.files[indexPath.row] as? VLCBaiduNetdiskFile else {
            return cell ?? UITableViewCell()
        }
        configureCell(cell!, file: file)
        return cell!
    }

    private func configureCell(_ cell: VLCCloudStorageTableViewCell, file: VLCBaiduNetdiskFile) {
        cell.delegate = self
        cell.isFavourable = false
        if file.isDirectory {
            cell.folderTitleLabel?.text = file.name
            cell.folderTitleLabel?.isHidden = false
            cell.titleLabel?.isHidden = true
            cell.subtitleLabel?.isHidden = true
            cell.downloadButton?.isHidden = true
            cell.thumbnailView?.image = UIImage(systemName: "folder")
        } else {
            cell.titleLabel?.text = file.name
            cell.titleLabel?.isHidden = false
            cell.subtitleLabel?.isHidden = false
            let subtitle = file.size > 0 ? ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file) : ""
            cell.subtitleLabel?.text = subtitle
            cell.folderTitleLabel?.isHidden = true
            cell.downloadButton?.isHidden = !(file.name as NSString).isSupportedFormat()
            if file.isVideoFile {
                cell.thumbnailView?.image = UIImage(named: "movie")
            } else if file.isAudioFile {
                cell.thumbnailView?.image = UIImage(named: "audioFile")
            } else {
                cell.thumbnailView?.image = UIImage(named: "blank")
            }
        }
    }

    // MARK: - UITableViewDelegate

    override func tableView(_ tableView: UITableView!, didSelectRowAt indexPath: IndexPath!) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard let file = baiduController.files[indexPath.row] as? VLCBaiduNetdiskFile else { return }
        if file.isDirectory {
            currentPath = file.path
            requestInformationForCurrentPath()
        } else {
            baiduController.playFile(file)
        }
    }
}

// MARK: - Cell actions

extension VLCBaiduNetdiskViewController {

    @objc(triggerDownloadForCell:)
    func triggerDownloadCell(_ cell: VLCCloudStorageTableViewCell) {
        guard let indexPath = tableView.indexPath(for: cell) else { return }
        guard let file = baiduController.files[indexPath.row] as? VLCBaiduNetdiskFile else { return }
        baiduController.downloadFileToDocumentFolder(file)
    }

    @objc(triggerFavoriteForCell:)
    func triggerFavoriteCell(_ cell: VLCCloudStorageTableViewCell) {
        // Favorites are not supported for Baidu Netdisk yet.
    }
}
