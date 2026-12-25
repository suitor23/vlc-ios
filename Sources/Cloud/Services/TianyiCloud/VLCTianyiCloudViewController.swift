/*****************************************************************************
 * VLCTianyiCloudViewController.swift
 * VLC for iOS (customized build)
 *****************************************************************************
 * Tianyi Cloud (天翼云盘) browser based on the generic
 * VLCCloudStorageTableViewController. Login is done by scanning a QR code
 * with the official Tianyi Cloud app.
 *****************************************************************************/

import Foundation

final class VLCTianyiCloudViewController: VLCCloudStorageTableViewController {

    private var tianyiController: VLCTianyiCloudController {
        return VLCTianyiCloudController.tianyiInstance
    }

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()

        title = "天翼云盘"
        loginButton?.setTitle(NSLocalizedString("LOGIN", comment: ""), for: .normal)

        cloudStorageLogo?.image = UIImage(named: "TianyiCloudCell")
        cloudStorageLogo?.contentMode = .scaleAspectFit

        controller = tianyiController
        controller.delegate = self

        tianyiController.startSession()
        updateViewAfterSessionChange()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        controller = tianyiController
        controller.delegate = self
        updateViewAfterSessionChange()
    }

    // MARK: - Login

    override func loginAction(_ sender: Any!) {
        authorizationInProgress = true
        let qrLoginController = VLCTianyiQRLoginViewController()
        qrLoginController.onCancel = { [weak self] in
            self?.authorizationInProgress = false
        }
        qrLoginController.onSuccess = { [weak self] success, message in
            guard let self = self else { return }
            self.authorizationInProgress = false
            if success {
                self.tianyiController.startSession()
                self.currentPath = ""
                self.updateViewAfterSessionChange()
                self.requestInformationForCurrentPath()
            } else if let message = message, self.view.window != nil {
                let alert = UIAlertController(title: "天翼云盘", message: message, preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: NSLocalizedString("BUTTON_OK", comment: ""), style: .default))
                self.present(alert, animated: true)
            }
        }
        let navigationController = UINavigationController(rootViewController: qrLoginController)
        navigationController.modalPresentationStyle = .formSheet
        present(navigationController, animated: true)
    }

    // MARK: - UITableViewDataSource

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cellIdentifier = "TianyiCloudCell"
        var cell = tableView.dequeueReusableCell(withIdentifier: cellIdentifier) as? VLCCloudStorageTableViewCell
        if cell == nil {
            cell = VLCCloudStorageTableViewCell(reuseIdentifier: cellIdentifier)
        }
        guard let file = tianyiController.files[indexPath.row] as? VLCTianyiCloudFile else {
            return cell ?? UITableViewCell()
        }
        configureCell(cell!, file: file)
        return cell!
    }

    private func configureCell(_ cell: VLCCloudStorageTableViewCell, file: VLCTianyiCloudFile) {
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
        guard let file = tianyiController.files[indexPath.row] as? VLCTianyiCloudFile else { return }
        if file.isDirectory {
            if let current = currentPath, !current.isEmpty {
                folderStack.append(current)
            }
            currentPath = file.fileId
            requestInformationForCurrentPath()
        } else {
            tianyiController.playFile(file)
        }
    }

    // MARK: - Back navigation (folders are addressed by id, so keep a stack)

    private var folderStack: [String] = []

    override func goBack() {
        if let previous = folderStack.popLast() {
            currentPath = previous
            requestInformationForCurrentPath()
        } else {
            navigationController?.popViewController(animated: true)
        }
    }
}

// MARK: - Cell actions

extension VLCTianyiCloudViewController {

    @objc(triggerDownloadForCell:)
    func triggerDownloadCell(_ cell: VLCCloudStorageTableViewCell) {
        guard let indexPath = tableView.indexPath(for: cell) else { return }
        guard let file = tianyiController.files[indexPath.row] as? VLCTianyiCloudFile else { return }
        tianyiController.downloadFileToDocumentFolder(file)
    }

    @objc(triggerFavoriteForCell:)
    func triggerFavoriteCell(_ cell: VLCCloudStorageTableViewCell) {
        // Favorites are not supported for Tianyi Cloud yet.
    }
}

// MARK: - QR login view controller

final class VLCTianyiQRLoginViewController: UIViewController {

    let qrImageView = UIImageView()
    let activityIndicator = UIActivityIndicatorView(style: .large)
    let hintLabel = UILabel()
    var onCancel: (() -> Void)?
    var onSuccess: ((Bool, String?) -> Void)?
    private let flow = VLCTianyiCloudController.newLoginFlow()

    override func viewDidLoad() {
        super.viewDidLoad()

        view.backgroundColor = .systemBackground
        title = "扫码登录"
        navigationItem.rightBarButtonItem = UIBarButtonItem(barButtonSystemItem: .cancel,
                                                            target: self,
                                                            action: #selector(cancelAction))

        qrImageView.contentMode = .scaleAspectFit
        qrImageView.translatesAutoresizingMaskIntoConstraints = false
        qrImageView.layer.cornerRadius = 8
        view.addSubview(qrImageView)

        activityIndicator.translatesAutoresizingMaskIntoConstraints = false
        activityIndicator.startAnimating()
        view.addSubview(activityIndicator)

        hintLabel.text = "请使用天翼云盘 App 扫描二维码"
        hintLabel.textAlignment = .center
        hintLabel.numberOfLines = 0
        hintLabel.font = .preferredFont(forTextStyle: .body)
        hintLabel.adjustsFontForContentSizeCategory = true
        hintLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(hintLabel)

        NSLayoutConstraint.activate([
            qrImageView.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            qrImageView.centerYAnchor.constraint(equalTo: view.centerYAnchor, constant: -30),
            qrImageView.widthAnchor.constraint(equalToConstant: 240),
            qrImageView.heightAnchor.constraint(equalToConstant: 240),
            activityIndicator.centerXAnchor.constraint(equalTo: qrImageView.centerXAnchor),
            activityIndicator.centerYAnchor.constraint(equalTo: qrImageView.centerYAnchor),
            hintLabel.topAnchor.constraint(equalTo: qrImageView.bottomAnchor, constant: 24),
            hintLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
            hintLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24)
        ])

        flow.start(onQRCode: { [weak self] image in
            DispatchQueue.main.async {
                self?.activityIndicator.stopAnimating()
                self?.qrImageView.image = image
            }
        }, completion: { [weak self] success, message in
            DispatchQueue.main.async {
                self?.dismiss(animated: true)
                self?.onSuccess?(success, message)
            }
        })
    }

    @objc private func cancelAction() {
        flow.cancel()
        onCancel?()
        dismiss(animated: true)
    }
}
