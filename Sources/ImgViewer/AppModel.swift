import AppKit
import Combine
import ImageIO

struct ImageProperties {
    let name: String
    let path: String
    let format: String
    let width: Int?
    let height: Int?
    let bytes: Int64?
    let modified: Date?
    let rotation: Int
}

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var images: [ImageItem] = []
    @Published private(set) var index = 0
    @Published private(set) var folder: URL?
    @Published private(set) var recent: [URL] = []
    @Published var settings: AppSettings
    @Published var showingOptions = false
    @Published var showingProperties = false
    @Published var properties: ImageProperties?
    @Published var alertMessage: String?
    @Published var slideshowImage: NSImage?
    @Published var isSlideshowRunning = false
    @Published var showingOnboarding = false

    let canvas = CanvasState()
    let store: SettingsStore
    weak var window: NSWindow?
    var requestOpen: ((URL) -> Void)?
    private var loadToken = 0
    private var fullRequested = false
    private var fullLoaded = false
    private var cancellables = Set<AnyCancellable>()
    private let watcher = FolderWatcher()
    private let bookmarks = BookmarkStore.shared
    private var accessingURL: URL?

    init(store: SettingsStore = .shared) {
        self.store = store
        settings = store.settings
        refreshRecent()
        showingOnboarding = !store.hasCompletedOnboarding

        NotificationCenter.default.publisher(for: .imgViewerSettingsChanged, object: store)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.settings = store.settings
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .imgViewerRecentChanged, object: store)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.refreshRecent()
            }
            .store(in: &cancellables)

        canvas.$scale
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] scale in
                guard scale >= 0.75 else { return }
                self?.requestFullResolution()
            }
            .store(in: &cancellables)
    }

    var current: ImageItem? {
        images.indices.contains(index) ? images[index] : nil
    }

    var hasImages: Bool { !images.isEmpty }

    var windowTitle: String {
        guard let current else { return "照片查看器" }
        return "\(current.name) - 照片查看器"
    }

    var counterText: String {
        guard hasImages else { return "" }
        return "第 \(index + 1) 张 / 共 \(images.count) 张"
    }

    var folderName: String {
        folder?.lastPathComponent ?? "未打开文件夹"
    }

    var canGoPrevious: Bool { index > 0 }
    var canGoNext: Bool { index + 1 < images.count }

    var menuEntries: [CanvasMenuEntry] {
        [
            CanvasMenuEntry(key: "open-folder", title: "打开文件夹…"),
            CanvasMenuEntry(key: "-", title: ""),
            CanvasMenuEntry(key: "copy", title: "复制", enabled: hasImages),
            CanvasMenuEntry(key: "copy-path", title: "复制文件路径", enabled: hasImages),
            CanvasMenuEntry(key: "reveal", title: "在访达中显示", enabled: hasImages),
            CanvasMenuEntry(key: "save-as", title: "另存为…", enabled: hasImages),
            CanvasMenuEntry(key: "-", title: ""),
            CanvasMenuEntry(key: "wallpaper", title: "设为桌面背景", enabled: hasImages),
            CanvasMenuEntry(key: "rotate-left", title: "逆时针旋转", enabled: hasImages),
            CanvasMenuEntry(key: "rotate-right", title: "顺时针旋转", enabled: hasImages),
            CanvasMenuEntry(key: "delete", title: "删除", enabled: hasImages),
            CanvasMenuEntry(key: "-", title: ""),
            CanvasMenuEntry(key: "properties", title: "属性", enabled: hasImages),
            CanvasMenuEntry(key: "print", title: "打印…", enabled: hasImages),
            CanvasMenuEntry(key: "reset-rotation", title: "重置旋转", enabled: hasImages && (current?.rotation ?? 0) != 0),
            CanvasMenuEntry(key: "options", title: "选项"),
        ]
    }

    func refreshRecent() {
        recent = store.recentFolders
            .map { URL(fileURLWithPath: $0).standardizedFileURL }
            .filter { url in
                var isDirectory: ObjCBool = false
                return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
                    && isDirectory.boolValue
            }
    }

    func openFolderPanel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "打开"
        panel.message = "选择包含图片的文件夹"
        if let folder { panel.directoryURL = folder }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        bookmarks.save(url)
        store.hasCompletedOnboarding = true
        if let requestOpen {
            requestOpen(url)
        } else {
            loadFolder(url)
        }
    }

    func openImagePanel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "打开"
        panel.message = "选择一张图片"
        if let folder { panel.directoryURL = folder }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if let requestOpen {
            requestOpen(url)
        } else {
            openImage(url)
        }
    }

    func loadFolder(_ url: URL) {
        let folderURL = (bookmarks.resolve(url.path) ?? url).standardizedFileURL
        beginAccess(folderURL)
        do {
            let items = try ImageLibrary.scan(folder: folderURL, rotations: store.allRotations)
            guard !items.isEmpty else {
                alertMessage = "这个文件夹里没有可显示的图片"
                return
            }
            bookmarks.save(folderURL)
            images = items
            folder = folderURL
            index = 0
            if settings.rememberRecent {
                store.remember(folder: folderURL)
                refreshRecent()
            }
            startWatching(folderURL)
            loadCurrent(fit: settings.fitOnOpen)
        } catch {
            alertMessage = "无法读取这个文件夹。请在打开文件夹里重新选择一次，授权会保存下来。"
        }
    }

    private func beginAccess(_ url: URL) {
        if accessingURL?.standardizedFileURL.path == url.standardizedFileURL.path {
            return
        }
        accessingURL?.stopAccessingSecurityScopedResource()
        _ = url.startAccessingSecurityScopedResource()
        accessingURL = url
    }

    func openImage(_ url: URL) {
        if loadImageFromKnownFolder(url) {
            return
        }
        DispatchQueue.main.async { [weak self] in
            self?.askForFolderAccess(around: url)
        }
    }

    private func loadImageFromKnownFolder(_ url: URL) -> Bool {
        let parent = url.deletingLastPathComponent()
        let folderURL = (bookmarks.resolve(parent.path) ?? parent).standardizedFileURL
        beginAccess(folderURL)
        guard let items = try? ImageLibrary.scan(folder: folderURL, rotations: store.allRotations),
              let position = items.firstIndex(where: { $0.url == url.standardizedFileURL }) else {
            return false
        }
        bookmarks.save(folderURL)
        apply(items: items, folder: folderURL, index: position)
        return true
    }

    private func askForFolderAccess(around url: URL) {
        let alert = NSAlert()
        alert.messageText = "允许访问这个文件夹？"
        alert.informativeText = "macOS 只授权了这一张图片。允许访问它所在的文件夹，才能用左右方向键浏览同目录的其他图片。只需授权一次。"
        alert.addButton(withTitle: "允许访问文件夹")
        alert.addButton(withTitle: "只打开这一张")
        guard alert.runModal() == .alertFirstButtonReturn else {
            loadSingle(url)
            return
        }

        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "允许访问"
        panel.message = "选择包含这张图片的文件夹，授权会保存下来"
        panel.directoryURL = url.deletingLastPathComponent()
        guard panel.runModal() == .OK, let chosen = panel.url else {
            loadSingle(url)
            return
        }

        let folderURL = chosen.standardizedFileURL
        bookmarks.save(folderURL)
        beginAccess(folderURL)
        guard let items = try? ImageLibrary.scan(folder: folderURL, rotations: store.allRotations),
              !items.isEmpty else {
            loadSingle(url)
            return
        }
        let position = items.firstIndex(where: { $0.url == url.standardizedFileURL }) ?? 0
        apply(items: items, folder: folderURL, index: position)
    }

    private func loadSingle(_ url: URL) {
        let target = url.standardizedFileURL
        images = [ImageItem(url: target, rotation: store.rotation(for: target))]
        folder = target.deletingLastPathComponent()
        index = 0
        beginAccess(target)
        watcher.stop()
        loadCurrent(fit: settings.fitOnOpen)
    }

    private func apply(items: [ImageItem], folder folderURL: URL, index position: Int) {
        images = items
        folder = folderURL
        index = position
        if settings.rememberRecent {
            store.remember(folder: folderURL)
            refreshRecent()
        }
        startWatching(folderURL)
        loadCurrent(fit: settings.fitOnOpen)
    }

    func openRecentFolder(_ path: String) {
        guard let url = bookmarks.resolve(path) else {
            alertMessage = "这个文件夹的访问权限已经失效，请用打开文件夹重新选择一次。"
            return
        }
        loadFolder(url)
    }

    func completeOnboarding() {
        store.hasCompletedOnboarding = true
        showingOnboarding = false
        openFolderPanel()
    }

    func dismissOnboarding() {
        store.hasCompletedOnboarding = true
        showingOnboarding = false
    }

    func loadCurrent(fit: Bool? = nil) {
        guard let item = current else {
            canvas.clear()
            slideshowImage = nil
            return
        }
        let token = loadToken + 1
        loadToken = token
        fullRequested = false
        fullLoaded = false
        let shouldFit = fit ?? settings.fitOnOpen
        canvas.setImage(nil, rotation: item.rotation, fit: shouldFit)
        let url = item.url
        ImageLoader.shared.load(url: url, maxPixel: 4096) { [weak self] loaded in
            guard let self, self.loadToken == token else { return }
            guard let loaded else {
                self.alertMessage = "无法显示这张图片，格式可能不受支持"
                return
            }
            let rotation = self.current?.rotation ?? item.rotation
            self.canvas.setImage(loaded.image, rotation: rotation, fit: shouldFit)
            if max(loaded.pixelSize.width, loaded.pixelSize.height) <= 4096 {
                self.fullLoaded = true
            } else if self.canvas.scale >= 0.75 {
                self.requestFullResolution()
            }
        }
    }

    private func startWatching(_ folder: URL) {
        watcher.watch(folder) { [weak self] in
            self?.refreshFromDisk()
        }
    }

    private func refreshFromDisk() {
        guard let folder, hasImages else { return }
        guard let items = try? ImageLibrary.scan(folder: folder, rotations: store.allRotations) else { return }
        guard !items.isEmpty else {
            watcher.stop()
            return
        }
        if items.map({ $0.url.path }) == images.map({ $0.url.path }) {
            return
        }
        let currentURL = current?.url
        images = items
        if let currentURL, let position = items.firstIndex(where: { $0.url == currentURL }) {
            index = position
        } else {
            index = min(index, items.count - 1)
        }
        loadCurrent(fit: true)
    }

    private func requestFullResolution() {
        guard canvas.hasImage, let item = current, !fullLoaded, !fullRequested else { return }
        fullRequested = true
        let token = loadToken
        ImageLoader.shared.load(url: item.url, maxPixel: 0) { [weak self] loaded in
            guard let self, self.loadToken == token, let loaded else { return }
            self.fullLoaded = true
            self.canvas.replaceImage(loaded.image)
        }
    }

    func loadFullImage(for item: ImageItem, completion: @escaping (NSImage) -> Void) {
        ImageLoader.shared.load(url: item.url, maxPixel: 0) { loaded in
            if let image = loaded?.image {
                completion(image)
            }
        }
    }

    func goNext() {
        guard canGoNext else { return }
        index += 1
        loadCurrent(fit: true)
    }

    func goPrevious() {
        guard canGoPrevious else { return }
        index -= 1
        loadCurrent(fit: true)
    }

    func goFirst() {
        guard hasImages else { return }
        index = 0
        loadCurrent(fit: true)
    }

    func goLast() {
        guard hasImages else { return }
        index = images.count - 1
        loadCurrent(fit: true)
    }

    func rotate(_ delta: Int) {
        guard var item = current else { return }
        let angle = ((item.rotation + delta) % 360 + 360) % 360
        store.setRotation(angle, for: item.url)
        item.rotation = angle
        images[index] = item
        canvas.setRotation(angle)
    }

    func deleteCurrent() {
        guard let item = current else { return }
        let alert = NSAlert()
        alert.messageText = "删除图片"
        alert.informativeText = "要把“\(item.name)”放入废纸篓吗？原文件会从当前文件夹移除。"
        alert.addButton(withTitle: "放入废纸篓")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do {
            try FileManager.default.trashItem(at: item.url, resultingItemURL: nil)
        } catch {
            alertMessage = "删除失败：\(error.localizedDescription)"
            return
        }
        store.forgetRotation(for: item.url)
        images.remove(at: index)
        if images.isEmpty {
            index = 0
            canvas.clear()
            watcher.stop()
        } else {
            index = min(index, images.count - 1)
            loadCurrent(fit: true)
        }
    }

    func copyImage() {
        guard let item = current else { return }
        loadFullImage(for: item) { image in
            let rotated = ImageRotation.rotated(image, degrees: item.rotation)
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.writeObjects([rotated])
        }
    }

    func copyPath() {
        guard let item = current else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(item.url.path, forType: .string)
    }

    func revealInFinder() {
        guard let item = current else { return }
        NSWorkspace.shared.activateFileViewerSelecting([item.url])
    }

    func saveAs() {
        guard let item = current else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = item.name
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        if destination.standardizedFileURL == item.url.standardizedFileURL { return }
        if item.rotation % 360 == 0 {
            do {
                if FileManager.default.fileExists(atPath: destination.path) {
                    try FileManager.default.removeItem(at: destination)
                }
                try FileManager.default.copyItem(at: item.url, to: destination)
            } catch {
                alertMessage = "另存为失败：\(error.localizedDescription)"
            }
            return
        }
        loadFullImage(for: item) { [weak self] image in
            guard let self else { return }
            if !ImageRotation.write(image, degrees: item.rotation, to: destination) {
                self.alertMessage = "另存为失败，无法写入旋转后的图片"
            }
        }
    }

    func setAsWallpaper() {
        guard let item = current, let screen = NSScreen.main else { return }
        if item.rotation % 360 == 0 {
            do {
                try NSWorkspace.shared.setDesktopImageURL(item.url, for: screen, options: [:])
            } catch {
                alertMessage = "设置桌面背景失败：\(error.localizedDescription)"
            }
            return
        }
        loadFullImage(for: item) { [weak self] image in
            guard let self else { return }
            let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("ImgViewer", isDirectory: true)
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let target = directory.appendingPathComponent("wallpaper.png")
            guard ImageRotation.write(image, degrees: item.rotation, to: target) else {
                self.alertMessage = "设置桌面背景失败，无法写入旋转后的图片"
                return
            }
            do {
                try NSWorkspace.shared.setDesktopImageURL(target, for: screen, options: [:])
            } catch {
                self.alertMessage = "设置桌面背景失败：\(error.localizedDescription)"
            }
        }
    }

    func printCurrent() {
        guard let item = current, let window = window ?? NSApp.keyWindow else { return }
        loadFullImage(for: item) { [weak self] image in
            guard let self else { return }
            let rotated = ImageRotation.rotated(image, degrees: item.rotation)
            let imageView = NSImageView(frame: NSRect(origin: .zero, size: rotated.size))
            imageView.image = rotated
            imageView.imageScaling = .scaleProportionallyUpOrDown
            let info = NSPrintInfo.shared.copy() as? NSPrintInfo ?? NSPrintInfo.shared
            info.orientation = rotated.size.width >= rotated.size.height ? .landscape : .portrait
            info.topMargin = 18
            info.bottomMargin = 18
            info.leftMargin = 18
            info.rightMargin = 18
            info.horizontalPagination = .fit
            info.verticalPagination = .fit
            let operation = NSPrintOperation(view: imageView, printInfo: info)
            operation.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
        }
    }

    func resetRotation() {
        guard var item = current else { return }
        store.setRotation(0, for: item.url)
        item.rotation = 0
        images[index] = item
        canvas.setRotation(0)
    }

    func clearRecent() {
        store.clearRecent()
        refreshRecent()
    }

    func showProperties() {
        guard let item = current else { return }
        let attributes = try? FileManager.default.attributesOfItem(atPath: item.url.path)
        var width: Int?
        var height: Int?
        if let source = CGImageSourceCreateWithURL(item.url as CFURL, nil),
           let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
            width = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue
            height = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue
        }
        properties = ImageProperties(
            name: item.name,
            path: item.url.path,
            format: item.url.pathExtension.uppercased(),
            width: width,
            height: height,
            bytes: (attributes?[.size] as? NSNumber)?.int64Value,
            modified: attributes?[.modificationDate] as? Date,
            rotation: item.rotation
        )
        showingProperties = true
    }

    func openOptions() {
        showingOptions = true
    }

    func apply(settings newSettings: AppSettings) {
        let validated = newSettings.validated()
        settings = validated
        store.settings = validated
    }

    func handleMenu(_ key: String) {
        switch key {
        case "open-folder": openFolderPanel()
        case "copy": copyImage()
        case "copy-path": copyPath()
        case "reveal": revealInFinder()
        case "save-as": saveAs()
        case "wallpaper": setAsWallpaper()
        case "rotate-left": rotate(-90)
        case "rotate-right": rotate(90)
        case "delete": deleteCurrent()
        case "properties": showProperties()
        case "print": printCurrent()
        case "reset-rotation": resetRotation()
        case "options": openOptions()
        default: break
        }
    }

    func startSlideshow() {
        SlideshowController.shared.start(model: self)
    }

    func stopSlideshow() {
        SlideshowController.shared.stop()
        isSlideshowRunning = false
    }

    func showSlideshowImage(at position: Int) {
        guard images.indices.contains(position) else { return }
        index = position
        slideshowImage = nil
        let url = images[position].url
        ImageLoader.shared.load(url: url, maxPixel: 3200) { [weak self] loaded in
            guard let self, self.index == position, let loaded else { return }
            let rotation = self.images[position].rotation
            self.slideshowImage = ImageRotation.rotated(loaded.image, degrees: rotation)
        }
    }

    func dismissAlert() {
        alertMessage = nil
    }

    deinit {
        watcher.stop()
        accessingURL?.stopAccessingSecurityScopedResource()
    }
}

func formatByteCount(_ bytes: Int64?) -> String {
    guard let bytes else { return "未知" }
    let formatter = ByteCountFormatter()
    formatter.countStyle = .file
    return formatter.string(fromByteCount: bytes)
}
