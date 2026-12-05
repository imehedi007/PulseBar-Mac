import AppKit
import FinderSync

final class FinderExtension: FIFinderSync {
    enum CopyFormat {
        case path, url
    }

    private let homeDirectory: URL?
    private let pasteboard: NSPasteboard

    override convenience init() {
        // An extension's default home can be its sandbox container.
        let account = getpwuid(getuid())
        let homePath = account?.pointee.pw_dir.map { String(cString: $0) }
        let url = homePath.map { URL(fileURLWithPath: $0, isDirectory: true) }
        self.init(homeDirectory: url, pasteboard: .general)
        FIFinderSyncController.default().directoryURLs = homeDirectory.map { [$0] } ?? []
    }

    init(homeDirectory: URL?, pasteboard: NSPasteboard) {
        self.homeDirectory = homeDirectory?.standardizedFileURL
        self.pasteboard = pasteboard
        super.init()
    }

    override func menu(for menuKind: FIMenuKind) -> NSMenu? {
        guard menuKind == .contextualMenuForContainer else { return nil }
        return folderMenu(target: FIFinderSyncController.default().targetedURL(),
                          settings: .load(from: FinderCopySettings.storageURL))
    }

    func folderMenu(target: URL?, settings: FinderCopySettings) -> NSMenu? {
        guard settings.copyAsPath || settings.copyAsURL else { return nil }
        guard folderURL(for: target) != nil else { return nil }
        let menu = NSMenu()
        if settings.copyAsPath {
            menu.addItem(withTitle: "Copy as Path", action: #selector(copyAsPath(_:)), keyEquivalent: "").target = self
        }
        if settings.copyAsURL {
            menu.addItem(withTitle: "Copy as URL", action: #selector(copyAsURL(_:)), keyEquivalent: "").target = self
        }
        return menu
    }

    @objc private func copyAsPath(_ item: NSMenuItem) {
        copyFolder(target: FIFinderSyncController.default().targetedURL(), format: .path)
    }

    @objc private func copyAsURL(_ item: NSMenuItem) {
        copyFolder(target: FIFinderSyncController.default().targetedURL(), format: .url)
    }

    func copyFolder(target: URL?, format: CopyFormat) {
        guard let folder = folderURL(for: target) else { return }
        pasteboard.clearContents()
        pasteboard.setString(format == .path ? folder.path : folder.absoluteString, forType: .string)
    }

    private func folderURL(for target: URL?) -> URL? {
        guard let target, let homeDirectory, target.isFileURL,
              target.host == nil || target.host == "localhost" || target.host == "" else { return nil }
        let folder = target.standardizedFileURL
        return folder.pathComponents.starts(with: homeDirectory.pathComponents) ? folder : nil
    }
}
