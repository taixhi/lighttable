import SwiftUI
import Photos
import CoreServices
import UniformTypeIdentifiers
import ImageIO
import QuickLookThumbnailing

import SQLite3

struct PhotoStore {
    let directory: URL

    private func run(_ sql: String, path: String? = nil) throws -> Set<String> {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        func failure() -> NSError {
            NSError(domain: "Lighttable", code: 1, userInfo: [
                NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))
            ])
        }
        guard sqlite3_open(directory.appending(path: "Favorites.sqlite").path, &db) == SQLITE_OK,
              sqlite3_exec(db, """
                CREATE TABLE IF NOT EXISTS favorites(path TEXT PRIMARY KEY);
                CREATE TABLE IF NOT EXISTS hidden(path TEXT PRIMARY KEY);
                """, nil, nil, nil) == SQLITE_OK
        else { throw failure() }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw failure() }
        if let path {
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            guard sqlite3_bind_text(statement, 1, path, -1, transient) == SQLITE_OK else { throw failure() }
        }
        var paths = Set<String>()
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: paths.insert(String(cString: sqlite3_column_text(statement, 0)))
            case SQLITE_DONE: return paths
            default: throw failure()
            }
        }
    }

    func readHidden() throws -> Set<String> { try run("SELECT path FROM hidden") }

    func setHidden(_ enabled: Bool, paths: Set<String>) throws {
        let json = String(decoding: try JSONEncoder().encode(paths), as: UTF8.self)
        _ = try run(enabled ? "INSERT OR IGNORE INTO hidden SELECT value FROM json_each(?)" :
                    "DELETE FROM hidden WHERE path IN (SELECT value FROM json_each(?))", path: json)
    }

    func read() throws -> Set<String> { try run("SELECT path FROM favorites") }

    func set(_ enabled: Bool, for path: String) throws {
        _ = try run(enabled ? "INSERT OR IGNORE INTO favorites VALUES (?)" :
                    "DELETE FROM favorites WHERE path = ?", path: path)
    }
}

final class PhotoScrollView: NSScrollView {
    let picture = NSImageView()

    override func layout() {
        super.layout()
        if picture.frame.size != contentSize { picture.setFrameSize(contentSize) }
    }

    @objc func doubleClick(_ gesture: NSClickGestureRecognizer) {
        let point = gesture.location(in: contentView)
        animator().setMagnification(magnification > 1 ? 1 : 2, centeredAt: point)
    }
}

struct ZoomPhoto: NSViewRepresentable {
    let image: CGImage

    func makeNSView(context: Context) -> PhotoScrollView {
        let scroll = PhotoScrollView()
        scroll.drawsBackground = false
        scroll.allowsMagnification = true
        scroll.minMagnification = 1
        scroll.maxMagnification = 8
        scroll.picture.imageScaling = .scaleProportionallyUpOrDown
        scroll.documentView = scroll.picture
        let click = NSClickGestureRecognizer(target: scroll, action: #selector(PhotoScrollView.doubleClick))
        click.numberOfClicksRequired = 2
        scroll.addGestureRecognizer(click)
        return scroll
    }

    func updateNSView(_ scroll: PhotoScrollView, context: Context) {
        scroll.picture.image = NSImage(cgImage: image, size: .zero)
    }
}

let root = UserDefaults.standard.string(forKey:"PhotoFolder").map { URL(fileURLWithPath:$0,isDirectory:true) } ?? FileManager.default.homeDirectoryForCurrentUser
    .appending(path: "Library/Mobile Documents/com~apple~CloudDocs/Photos", directoryHint: .isDirectory)

struct Photo: Identifiable {
    let id: String
    let folder: String
    let modified: Int
    let taken: TimeInterval?
    let local: Bool
    var asset: PHAsset?
    var label: String {
        guard let asset else { return id }
        return asset.creationDate?.formatted(date: .long, time: .shortened) ?? "Apple Photos"
    }
    var companion: String?
    var companionLocal = false
    var onMac: Bool { local || companionLocal }
    var paths: [String] { if let companion { return [id, companion] }; return [id] }
    var url: URL { root.appending(path: id) }
    var name: String { asset == nil ? url.lastPathComponent : label }
    var raw: Bool { asset == nil && ["dng","raf","cr2","cr3","arw","nef","rw2"].contains(url.pathExtension.lowercased()) }
}

extension Photo: Transferable {
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .image) { photo in
            guard let asset = photo.asset else { return SentTransferredFile(photo.url) }
            let options = PHContentEditingInputRequestOptions()
            options.isNetworkAccessAllowed = true
            let url: URL? = await withCheckedContinuation { continuation in
                asset.requestContentEditingInput(with: options) { input, _ in
                    continuation.resume(returning: input?.fullSizeImageURL)
                }
            }
            guard let url else { throw CocoaError(.fileReadUnknown) }
            return SentTransferredFile(url)
        }
    }
}

func applePhotos(in album: PHAssetCollection? = nil) -> [Photo] {
    let options = PHFetchOptions()
    options.includeAssetSourceTypes = .typeUserLibrary
    options.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)
    let assets = album.map { PHAsset.fetchAssets(in: $0, options: options) }
        ?? PHAsset.fetchAssets(with: options)
    var result = [Photo]()
    result.reserveCapacity(assets.count)
    assets.enumerateObjects { asset, _, _ in
        result.append(Photo(id: "photos://" + asset.localIdentifier, folder: "@apple",
                            modified: Int(asset.modificationDate?.timeIntervalSince1970 ?? 0),
                            taken: asset.creationDate?.timeIntervalSince1970,
                            local: false, asset: asset))
    }
    return result
}

func applePreview(_ asset: PHAsset, large: Bool) -> CGImage? {
    // Run on the existing bounded image queues, never on the main thread.
    let options = PHImageRequestOptions()
    options.isSynchronous = true
    options.isNetworkAccessAllowed = true
    options.deliveryMode = large ? .highQualityFormat : .fastFormat
    options.resizeMode = .fast
    let size: CGFloat = large ? 3200 : 480
    var image: CGImage?
    PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: size, height: size),
        contentMode: large ? .aspectFit : .aspectFill, options: options) { result, _ in
        image = result?.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }
    return image
}

func captureDates() -> [String: TimeInterval] {
    guard let query = MDQueryCreate(nil, #"kMDItemFSName == "*.*"cd"# as CFString, nil, [kMDItemContentCreationDate!] as CFArray) else { return [:] }
    MDQuerySetSearchScope(query, [root as CFURL] as CFArray, 0)
    guard MDQueryExecute(query, CFOptionFlags(kMDQuerySynchronous.rawValue)) else { return [:] }
    var dates = [String: TimeInterval]()
    let prefix = root.path + "/"
    for i in 0..<MDQueryGetResultCount(query) {
        guard let item = MDQueryGetResultAtIndex(query, i),
              let value = MDQueryGetAttributeValueOfResultAtIndex(query, kMDItemContentCreationDate, i),
              let path = MDItemCopyAttribute(Unmanaged<MDItem>.fromOpaque(item).takeUnretainedValue(), kMDItemPath) as? String,
              let date = Unmanaged<AnyObject>.fromOpaque(value).takeUnretainedValue() as? Date,
              path.hasPrefix(prefix) else { continue }
        dates[String(path.dropFirst(prefix.count))] = date.timeIntervalSince1970
    }
    return dates
}

func scan() throws -> [Photo] {
    let dates = captureDates()
    let fm = FileManager.default
    var photos = [Photo]()
    func walk(_ path: String) throws {
        let dir = root.path + "/" + path
        var pending = [String: Int]()
        for name in try fm.contentsOfDirectory(atPath: dir) where !name.hasPrefix(".") {
            let relative = path.isEmpty ? name : path + "/" + name
            var s = stat()
            guard lstat(dir + "/" + name, &s) == 0 else { continue }
            if s.st_mode & S_IFMT == S_IFDIR {
                guard !name.hasSuffix(".app") else { continue }
                let folder = root.appending(path: relative, directoryHint: .isDirectory)
                // Children inherit sharing from the user's own Photos folder.
                let values = try folder.resourceValues(forKeys: [.ubiquitousSharedItemCurrentUserRoleKey])
                if values.ubiquitousSharedItemCurrentUserRole != .participant { try walk(relative) }
            } else if s.st_mode & S_IFMT == S_IFREG {
                let photo = Photo(id: relative, folder: path, modified: s.st_mtimespec.tv_sec,
                                  taken: dates[relative],
                                  local: s.st_flags & UInt32(SF_DATALESS) == 0)
                if photo.raw || ["jpg","jpeg","png","heic","tif","tiff","webp","avif"].contains(photo.url.pathExtension.lowercased()) {
                    let ext = photo.url.pathExtension.lowercased()
                    if ["jpg", "jpeg", "dng", "raf"].contains(ext) {
                        let stem = String(name.dropLast(ext.count + 1))
                        if let i = pending[stem], photos[i].raw != photo.raw {
                            let other = photos[i]
                            let (jpeg, raw) = photo.raw ? (other, photo) : (photo, other)
                            photos[i] = jpeg
                            photos[i].companion = raw.id
                            photos[i].companionLocal = raw.local
                            pending.removeValue(forKey: stem)
                            continue
                        }
                        pending[stem] = photos.count
                    }
                    photos.append(photo)
                }
            }
        }
    }
    if fm.fileExists(atPath:root.path) { try walk("") }
    return photos
}

func decode(_ url: URL, pixels: Int) -> CGImage? {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
    let options: [CFString:Any] = [
        kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
        kCGImageSourceCreateThumbnailFromImageAlways: pixels > 600,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceShouldCacheImmediately: true,
        kCGImageSourceThumbnailMaxPixelSize: pixels
    ]
    return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
}

final class Pictures: @unchecked Sendable {
    static let shared = Pictures()
    let cache = NSCache<NSString, CGImage>()
    let grid = OperationQueue()
    let detail = OperationQueue()
    init() {
        cache.totalCostLimit = 320 * 1024 * 1024
        grid.maxConcurrentOperationCount = 5
        detail.maxConcurrentOperationCount = 2
    }

    func load(_ photo: Photo, large: Bool) async -> CGImage? {
        let key = ((large ? "large" : "small") + String(photo.modified) + photo.id)
        if let hit = cache.object(forKey: key as NSString) { return hit }
        if !large && !photo.local && photo.asset == nil {
            // Let Quick Look schedule cloud requests without occupying local decode workers.
            let request = QLThumbnailGenerator.Request(fileAt: photo.url,
                size: CGSize(width: 480, height: 480), scale: 1, representationTypes: .thumbnail)
            let generator = QLThumbnailGenerator.shared
            let thumbnail = await withTaskCancellationHandler {
                guard !Task.isCancelled else { return nil as CGImage? }
                return try? await generator.generateBestRepresentation(for: request).cgImage
            } onCancel: {
                generator.cancel(request)
            }
            if let thumbnail {
                cache.setObject(thumbnail, forKey: key as NSString, cost: thumbnail.bytesPerRow * thumbnail.height)
            }
            return thumbnail
        }
        let job = BlockOperation()
        let image: CGImage? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                job.addExecutionBlock {
                    let result: CGImage? = autoreleasepool {
                        if let asset = photo.asset { return applePreview(asset, large: large) }
                        return decode(photo.url, pixels: large ? 3200 : 480)
                    }
                    if let result {
                        self.cache.setObject(result, forKey: key as NSString, cost: result.bytesPerRow * result.height)
                    }
                }
                job.completionBlock = { continuation.resume(returning: self.cache.object(forKey: key as NSString)) }
                (large ? detail : grid).addOperation(job)
            }
        } onCancel: { job.cancel() }
        return image
    }
}

struct Preview: View {
    let photo: Photo
    var large = false
    var fit = false
    @State private var image: CGImage?
    @State private var loading = true
    @State private var attempt = 0

    var body: some View {
        ZStack {
            Color(white: large ? 0.025 : 0.11)
            if let image {
                if large {
                    ZoomPhoto(image: image)
                } else if fit {
                    Image(decorative: image, scale: 1).resizable().scaledToFit().frame(maxWidth:.infinity,maxHeight:.infinity)
                } else {
                    Image(decorative: image, scale: 1).resizable()
                        .scaledToFill()
                        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
                }
            }
            if loading {
                ProgressView().controlSize(.small).padding(10).background(.ultraThinMaterial,in: Circle())
            } else if image == nil || (large && failed) {
                VStack {
                    if large {
                        Text("Couldn’t load the larger photo")
                        Button("Try again") { attempt += 1 }
                    } else {
                        Image(systemName: "icloud")
                        Text(photo.name).font(.caption)
                    }
                }.padding().background(.regularMaterial,in: RoundedRectangle(cornerRadius: 8))
            }
        }.clipped().task(id: attempt) {
            loading = true
            let store = Pictures.shared
            if large { image = store.cache.object(forKey: ("small" + String(photo.modified) + photo.id) as NSString) }
            let next = await store.load(photo, large: large)
            guard !Task.isCancelled else { return }
            if let next { image = next }
            failed = next == nil
            loading = false
        }
    }
    @State private var failed = false
}

struct Capture: Codable {
    var date: Date?
    var width: Int
    var height: Int
    var names: [String]
    var details = [String]()
    var second: Int? { date.map { Int($0.timeIntervalSince1970) } }

    static func drive(_ url: URL) -> Capture {
        let keys = [kMDItemContentCreationDate, kMDItemPixelWidth, kMDItemPixelHeight,
                    kMDItemAcquisitionModel, kMDItemExposureTimeSeconds, kMDItemFNumber,
                    kMDItemISOSpeed, kMDItemFocalLength, kMDItemFSSize] as [CFString]
        let fields = MDItemCreateWithURL(nil, url as CFURL).flatMap {
            MDItemCopyAttributes($0, keys as CFArray) as? [String: Any]
        } ?? [:]
        var info = Capture(date: fields["kMDItemContentCreationDate"] as? Date,
                           width: fields["kMDItemPixelWidth"] as? Int ?? 0,
                           height: fields["kMDItemPixelHeight"] as? Int ?? 0,
                           names: [url.lastPathComponent])
        if let model = fields["kMDItemAcquisitionModel"] as? String { info.details.append(model) }
        var exposure = [String]()
        if let mm = fields["kMDItemFocalLength"] as? NSNumber { exposure.append("\(mm) mm") }
        if let aperture = fields["kMDItemFNumber"] as? NSNumber { exposure.append("ƒ/\(aperture)") }
        if let time = fields["kMDItemExposureTimeSeconds"] as? Double, time > 0 {
            exposure.append(time < 1 ? "1/\(Int((1/time).rounded())) s" : "\(time) s")
        }
        if let iso = fields["kMDItemISOSpeed"] as? NSNumber { exposure.append("ISO \(iso)") }
        if !exposure.isEmpty { info.details.append(exposure.joined(separator: "  ·  ")) }
        if let bytes = fields["kMDItemFSSize"] as? Int64 {
            info.details.append(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
        }
        return info
    }

    static func photos(_ asset: PHAsset) -> Capture {
        let names = PHAssetResource.assetResources(for: asset)
            .filter { $0.type == .photo || $0.type == .alternatePhoto }
            .map(\.originalFilename)
        return Capture(date: asset.creationDate, width: asset.pixelWidth, height: asset.pixelHeight,
                       names: names, details: asset.isFavorite ? ["Apple Favorite"] : [])
    }
}

// Only live PhotoKit results can contribute entries. Cached metadata never grants access to an asset.
struct AppleIndex {
    struct Entry: Codable {
        let modified: Date?
        let capture: Capture
    }
    let url: URL
    private var entries: [String: Entry]
    private var dirty = false

    init(url: URL = URL.cachesDirectory.appending(path: "Lighttable/ApplePhotos.plist")) {
        self.url = url
        entries = (try? PropertyListDecoder().decode([String: Entry].self, from: Data(contentsOf: url))) ?? [:]
    }

    mutating func lookup(id: String, modified: Date?, read: () -> Capture) -> Capture {
        if let modified, let entry = entries[id], entry.modified == modified {
            return entry.capture
        }
        let capture = read()
        dirty = true
        entries[id] = capture.names.isEmpty ? nil : Entry(modified: modified, capture: capture)
        return capture
    }

    mutating func save(live: Set<String>) throws {
        let previous = entries.count
        entries = entries.filter { live.contains($0.key) }
        guard dirty || entries.count != previous else { return }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try PropertyListEncoder().encode(entries).write(to: url, options: .atomic)
        dirty = false
    }
}

struct Comparison {
    private(set) var matches = [String: Set<String>]()
    private(set) var matchedAssets = Set<String>()
    private var byStem = [String: [(String, Capture)]]()

    private func stem(_ name: String) -> String {
        (name as NSString).deletingPathExtension.lowercased()
    }

    mutating func index(_ capture: Capture, id: String) {
        for key in Set(capture.names.map(stem)) {
            byStem[key, default: []].append((id, capture))
        }
    }

    private func sameShot(_ file: Capture, _ asset: Capture) -> Bool {
        guard let local = file.second, let library = asset.second else { return false }
        // Camera clocks in Drive and Photos can differ by whole time zones
        // and a few seconds between exposure and file creation.
        let delta = abs(local - library)
        let hours = (delta + 1800) / 3600
        guard hours <= 14, abs(delta - hours * 3600) <= 4 else { return false }
        if min(file.width, file.height, asset.width, asset.height) == 0 { return true }
        return min(file.width, file.height) == min(asset.width, asset.height)
            && max(file.width, file.height) == max(asset.width, asset.height)
    }

    mutating func compare(_ photo: Photo, read: (URL) -> Capture = Capture.drive) {
        guard let candidates = byStem[stem(photo.name)] else { return }
        for path in photo.paths {
            let file = read(root.appending(path: path))
            for (id, asset) in candidates where sameShot(file, asset) {
                matches[photo.id, default: []].formUnion(asset.names)
                matchedAssets.insert(id)
            }
        }
    }

    func inBoth(_ photo: Photo) -> Bool { matches[photo.id] != nil }

    static func run(drive: [Photo], apple: [Photo]) throws -> Comparison? {
        var result = Comparison()
        var cache = AppleIndex()
        for photo in apple {
            try Task.checkCancellation()
            if let asset = photo.asset {
                let capture = cache.lookup(id: photo.id, modified: asset.modificationDate) {
                    autoreleasepool { Capture.photos(asset) }
                }
                result.index(capture, id: photo.id)
            }
        }
        try Task.checkCancellation()
        do { try cache.save(live: Set(apple.map(\.id))) }
        catch { NSLog("Could not save Apple Photos index: %@", error.localizedDescription) }
        guard !result.byStem.isEmpty else { return nil }
        for photo in drive {
            try Task.checkCancellation()
            autoreleasepool { result.compare(photo) }
        }
        result.byStem.removeAll()
        return result
    }
}

struct MetadataPanel: View {
    let photo: Photo
    let comparison: Comparison?
    @State private var entries = [Capture]()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("Info").font(.title2.bold())
                Text(photo.asset == nil ? "iCloud Drive  /  " + photo.folder : "Apple Photos")
                    .foregroundStyle(.secondary)
                if photo.asset == nil, let comparison {
                    if let names = comparison.matches[photo.id] {
                        Text("In both").font(.headline)
                        Text("Apple Photos").foregroundStyle(.secondary)
                        Text(names.sorted().joined(separator: "\n"))
                    } else {
                        Text("No matching picture found in Apple Photos.").foregroundStyle(.secondary)
                    }
                }
                ForEach(entries.indices, id: \.self) { i in
                    let entry = entries[i]
                    Divider()
                    Text(entry.names.joined(separator: "\n")).font(.headline)
                    if let date = entry.date {
                        Text(date.formatted(date: .long, time: .standard))
                    }
                    if entry.width > 0 { Text("\(String(entry.width)) × \(String(entry.height)) px") }
                    ForEach(entry.details, id: \.self) { Text($0) }
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(20).textSelection(.enabled)
        }.frame(width: 300).background(Color(white: 0.10))
        .task {
            entries = await Task.detached {
                if let asset = photo.asset { return [Capture.photos(asset)] }
                return photo.paths.map { Capture.drive(root.appending(path: $0)) }
            }.value
        }
    }
}

struct Album: Identifiable {
    let collection: PHAssetCollection
    var id: String { "@album:" + collection.localIdentifier }
    var title: String { collection.localizedTitle ?? "Untitled album" }
    static func fetch() -> [Album] {
        var result = [Album]()
        PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)
            .enumerateObjects { collection, _, _ in
                guard collection.assetCollectionSubtype != .albumCloudShared,
                      collection.assetCollectionSubtype != .albumMyPhotoStream else { return }
                result.append(Album(collection: collection))
            }
        return result.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }
}

enum PhotoOrder: String, CaseIterable {
    case takenNewest, takenOldest, modifiedNewest, modifiedOldest

    var title: String {
        switch self {
        case .takenNewest: return "Date Taken · Newest First"
        case .takenOldest: return "Date Taken · Oldest First"
        case .modifiedNewest: return "Date Modified · Newest First"
        case .modifiedOldest: return "Date Modified · Oldest First"
        }
    }

    func precedes(_ lhs: Photo, _ rhs: Photo) -> Bool {
        func key(_ photo: Photo) -> (TimeInterval, String) {
            let modified = TimeInterval(photo.modified)
            let date = self == .takenNewest || self == .takenOldest ? photo.taken ?? modified : modified
            return (date, photo.id)
        }
        return self == .takenNewest || self == .modifiedNewest ? key(lhs) > key(rhs) : key(lhs) < key(rhs)
    }
}

@MainActor final class Library: ObservableObject {
    @Published var order = PhotoOrder(rawValue: UserDefaults.standard.string(forKey: "photoOrder") ?? "") ?? .takenNewest {
        didSet {
            UserDefaults.standard.set(order.rawValue, forKey: "photoOrder")
            filter()
        }
    }
    @Published var photos = [Photo]()
    @Published var folders = [String]()
    @Published var selection: String? = "@local" {
        didSet {
            guard oldValue != selection else { return }
            albumPhotos = []
            let needsAssets = usesPhotos || (showingHidden && hidden.contains { $0.hasPrefix("photos://") })
                || (selection == "@favorites" && favorites.contains { $0.hasPrefix("photos://") })
            if needsAssets && (apple.isEmpty || album != nil || (compares && comparison == nil)
                               || PHPhotoLibrary.authorizationStatus(for: .readWrite) != .authorized) {
                photos = []
                Task { await loadApplePhotos() }
            } else {
                filter()
            }
        }
    }
    @Published var query = "" { didSet { filter() } }
    @Published var busy = false
    @Published var error: String?
    private var hidden = Set<String>()
    var showingHidden: Bool { selection == "@hidden" }
    @Published var favorites = Set<String>()
    @Published var storeError: String?
    private let store = PhotoStore(directory: URL.applicationSupportDirectory.appending(path: "Lighttable"))

    init() {
        do {
            hidden = try store.readHidden()
            favorites = try store.read()
        }
        catch { storeError = error.localizedDescription }
    }

    func isHidden(_ photo: Photo) -> Bool {
        hidden.contains(photo.id) || photo.companion.map(hidden.contains) == true
    }

    func changeVisibility(_ items: [Photo]) {
        let paths = Set(items.flatMap(\.paths))
        do {
            try store.setHidden(!showingHidden, paths: paths)
            discoveryRevision += 1
            if showingHidden { hidden.subtract(paths) } else { hidden.formUnion(paths) }
            updateFavoriteCount()
            updateComparisonCounts()
            filter()
        } catch { storeError = error.localizedDescription }
    }

    func isFavorite(_ photo: Photo) -> Bool {
        favorites.contains(photo.id) || photo.companion.map(favorites.contains) == true
    }

    @Published private(set) var favoriteCount = 0

    private func updateFavoriteCount() {
        favoriteCount = all.count { isFavorite($0) && !isHidden($0) }
            + favorites.count { $0.hasPrefix("photos://") && !hidden.contains($0) }
    }

    func toggle(_ photo: Photo) {
        do {
            if isFavorite(photo) {
                for path in photo.paths where favorites.contains(path) {
                    try store.set(false, for: path)
                    favorites.remove(path)
                }
            } else {
                try store.set(true, for: photo.id)
                favorites.insert(photo.id)
            }
            updateFavoriteCount()
            if selection == "@favorites" { filter() }
        } catch { storeError = error.localizedDescription }
    }

    @Published private(set) var discoveryRevision = 0
    var discoveryFiles: [Photo] { all }
    private var all = [Photo]()
    private var apple: [Photo] = []
    @Published var albums = [Album]()
    @Published var comparison: Comparison? { didSet { updateComparisonCounts() } }
    private(set) var bothCount = 0
    private(set) var filesOnlyCount = 0

    private func updateComparisonCounts() {
        bothCount = 0
        filesOnlyCount = 0
        guard let comparison else { return }
        for photo in all where !isHidden(photo) {
            if comparison.inBoth(photo) { bothCount += 1 } else { filesOnlyCount += 1 }
        }
    }

    @Published var comparing = false
    private var comparisonTask: Task<Comparison?, Error>?
    private var albumPhotos = [Photo]()
    var album: Album? { albums.first { $0.id == selection } }
    var compares: Bool { ["@missing", "@both", "@combined"].contains(selection ?? "") }
    var usesPhotos: Bool { compares || selection == "@apple" || selection == "@hearts" || album != nil }
    @Published private var appleBusy = false
    @Published private var appleError: String?
    @Published private var comparisonError: String?
    var loading: Bool { (compares && (comparing || busy)) || (usesPhotos ? appleBusy : busy || ((showingHidden || selection == "@favorites") && appleBusy)) }
    var message: String? { usesPhotos ? appleError ?? (compares ? comparisonError ?? error : nil) : error }

    func loadApplePhotos(force: Bool = false) async {
        guard !appleBusy else { return }
        appleBusy = true
        defer { appleBusy = false }
        appleError = nil
        var status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status == .notDetermined && usesPhotos {
            status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        }
        guard status == .authorized || status == .limited else {
            apple = []
            albums = []
            comparison = nil
            appleError = "Allow Lighttable in System Settings → Privacy & Security → Photos, then press ⌘R."
            filter()
            return
        }
        if force || apple.isEmpty {
            comparisonTask?.cancel()
            comparing = false
            comparison = nil
            (apple, albums) = await Task.detached { (applePhotos(), Album.fetch()) }.value
        }
        while let selected = album {
            let items = await Task.detached { applePhotos(in: selected.collection) }.value
            if selected.id == selection { albumPhotos = items; break }
        }
        if compares {
            if comparison == nil { photos = [] }
            guard status == .authorized else {
                comparison = nil
                photos = []
                comparisonError = "Full Photos access is needed to compare both libraries."
                return
            }
            startComparison()
        } else {
            filter()
        }
    }

    private func startComparison() {
        guard !busy, error == nil, !comparing, comparison == nil else { return }
        guard !apple.isEmpty else {
            comparisonError = "No images available in the System Photo Library. Check Photos sync and refresh."
            return
        }
        comparing = true
        comparisonError = nil
        let job = Task.detached(priority: .utility) { [all, apple] in
            try Comparison.run(drive: all, apple: apple)
        }
        comparisonTask = job
        Task {
            let result = try? await job.value
            guard !job.isCancelled else { return }
            if result == nil {
                comparisonError = "Photos returned no original filenames. Check library access and refresh."
            } else {
                comparison = result
            }
            comparing = false
            if compares { filter() }
        }
    }

    func refresh() async {
        if usesPhotos && !compares { await loadApplePhotos(force: true); return }
        comparisonTask?.cancel()
        comparing = false
        comparison = nil
        guard !busy else { return }
        busy = true
        error = nil
        do {
            all = try await Task.detached { try scan() }.value
            updateFavoriteCount()
            folders = Set(all.map(\.folder)).sorted(by: >)
            if selection == "@local" && !all.contains(where: \.onMac) { selection = "@all" }
            filter()
        } catch { self.error = error.localizedDescription }
        busy = false
        if compares { await loadApplePhotos(force: true) }
    }
    func filter() {
        let selected = selection ?? "@all", term = query
        var items: [Photo]
        if compares {
            guard let comparison else { photos = []; return }
            switch selected {
            case "@combined": items = all + apple.filter { !comparison.matchedAssets.contains($0.id) }
            case "@both": items = all.filter(comparison.inBoth)
            default: items = all.filter { !comparison.inBoth($0) }
            }
        } else if showingHidden {
            items = all.filter(isHidden) + apple.filter(isHidden)
        } else if selected == "@apple" {
            items = apple
        } else if selected == "@hearts" {
            items = apple.filter { $0.asset?.isFavorite == true }
        } else if album != nil {
            items = albumPhotos
        } else {
            items = all.filter {
                selected == "@all" || (selected == "@local" && $0.onMac)
                || (selected == "@favorites" && isFavorite($0)) || $0.folder == selected
            }
            if selected == "@favorites" { items += apple.filter(isFavorite) }
        }
        if !showingHidden && !hidden.isEmpty { items.removeAll(where: isHidden) }
        if !term.isEmpty {
            items = items.filter { photo in
                if photo.asset != nil { return photo.label.localizedCaseInsensitiveContains(term) }
                return photo.paths.contains { $0.localizedCaseInsensitiveContains(term) }
            }
        }
        items.sort(by: order.precedes)
        photos = items
    }
}

struct PhotosChange: Identifiable {
    let id = UUID()
    let photos: [Photo]
    let deleting: Bool

    init?(_ selection: [Photo], deleting: Bool) {
        self.deleting = deleting
        photos = selection.filter { ($0.asset != nil) == deleting }
        if photos.isEmpty { return nil }
    }

    var title: String { deleting ? "Delete from Apple Photos" : "Add to Apple Photos" }
    var pairCount: Int { photos.count { $0.companion != nil } }

    func apply(includeRAW: Bool) async throws {
        let access = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard access == .authorized || access == .limited else {
            throw PhotosError.access
        }
        if deleting {
            let assets = photos.compactMap(\.asset)
            guard assets.count == photos.count, assets.allSatisfy({
                $0.sourceType == .typeUserLibrary && $0.canPerform(.delete)
            }) else { throw PhotosError.readOnly }
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.deleteAssets(assets as NSArray)
            }
        } else {
            try await PHPhotoLibrary.shared().performChanges {
                for photo in photos {
                    let request = PHAssetCreationRequest.forAsset()
                    request.addResource(with: .photo, fileURL: photo.url, options: nil)
                    if includeRAW, let raw = photo.companion {
                        request.addResource(with: .alternatePhoto, fileURL: root.appending(path: raw), options: nil)
                    }
                }
            }
        }
    }

    enum PhotosError: LocalizedError {
        case access, readOnly
        var errorDescription: String? {
            switch self {
            case .access: return "Allow Lighttable in System Settings → Privacy & Security → Photos."
            case .readOnly: return "One or more of these photos can’t be deleted. No changes were made."
            }
        }
    }
}

struct PhotosReview: View {
    let change: PhotosChange
    let confirm: (Bool) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var includeRAW = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(change.title).font(.title2.bold())
            Text(change.deleting
                ? "These items will move to Recently Deleted in your library, including all albums and devices using iCloud Photos. Other participants may also lose access to shared library items. Drive files stay untouched."
                : "Apple Photos will copy these files. Drive originals stay in place. iCloud Photos syncs the copies if enabled. Existing photos may be duplicated.")
                .fixedSize(horizontal: false, vertical: true)
            if !change.deleting && change.pairCount > 0 {
                Toggle("Include paired RAW files (\(change.pairCount)) alongside JPEGs", isOn: $includeRAW)
            }
            List(change.photos) { photo in
                HStack {
                    Preview(photo: photo).frame(width: 52, height: 52).clipped()
                    VStack(alignment: .leading) {
                        Text(photo.label).lineLimit(2).truncationMode(.middle)
                        if includeRAW, let raw = photo.companion {
                            Text(raw).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        }
                    }
                }
            }.frame(height: min(310, CGFloat(change.photos.count) * 66 + 16))
            HStack {
                Text("\(change.photos.count) selected").foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(change.deleting ? "Delete from Library" : "Add to Photos",
                       role: change.deleting ? .destructive : nil) { confirm(includeRAW) }
            }
        }.padding(22).frame(width: 500)
    }
}

struct Browser: View {
    @State private var pending: PhotosChange?
    @State private var updatingPhotos = false
    @State private var photosNotice: String?

    @ViewBuilder private func photosActions(_ items: [Photo]) -> some View {
        if let add = PhotosChange(items, deleting: false) {
            Button("Add to Apple Photos…", systemImage: "plus.rectangle.on.folder") { pending = add }
        }
        if let remove = PhotosChange(items, deleting: true) {
            Button("Delete from Apple Photos…", systemImage: "trash", role: .destructive) { pending = remove }
        }
    }

    private func apply(_ change: PhotosChange, includeRAW: Bool) {
        pending = nil
        updatingPhotos = true
        Task {
            defer { updatingPhotos = false }
            do {
                try await change.apply(includeRAW: includeRAW)
                globalIndex.invalidate()
                clearSelection()
                current = nil
                await library.loadApplePhotos(force: true)
                photosNotice = change.deleting
                    ? "Moved to Recently Deleted in Apple Photos (\(change.photos.count))."
                    : "Added to Apple Photos (\(change.photos.count))."
            } catch { photosNotice = error.localizedDescription }
        }
    }

    @StateObject private var library = Library()
    @StateObject private var globalIndex = GlobalIndex()
    @State private var current: Int?
    @State private var viewerKeyMonitor: Any?
    @State private var info = false
    @State private var selecting = false
    @State private var selected = Set<String>()

    @State private var revealID: String?

    private func showInAllPhotos(_ photo: Photo) {
        current = nil
        clearSelection()
        library.query = ""
        library.selection = photo.asset == nil ? "@all" : "@apple"
        revealID = photo.id
    }

    private var readyToReveal: String? {
        guard let id = revealID, library.photos.contains(where: { $0.id == id }) else { return nil }
        return id
    }

    private func clearSelection() {
        selected.removeAll()
        selecting = false
    }

    private func share(_ items: [Photo]) -> some View {
        ShareLink(items: items, preview: { SharePreview($0.name) }) {
            Label(items.count > 1 ? "Share \(items.count) Photos" : "Share Photo", systemImage: "square.and.arrow.up")
        }.labelStyle(.iconOnly).disabled(items.isEmpty)
    }

    @State private var width = 180.0
    var title: String {
        switch library.selection {
        case "@combined": return "Combined"
        case "@missing": return "In files but not in Photos"
        case "@both": return "In both"
        case "@hearts": return "Apple Favorites"
        case "@apple": return "Apple Photos"
        case "@hidden": return "Hidden"
        case "@favorites": return "Favorites"
        case "@local": return "On This Mac"
        case "@all", nil: return "All Photos"
        default:
            if let album = library.album { return album.title }
            return library.selection == "" ? "Photos" : library.selection!
        }
    }
    var body: some View {
        ZStack {
            NavigationSplitView {
                List(selection: $library.selection) {
                    Label("Discover",systemImage:"sparkles").tag("@discover")
                    Label("On This Mac",systemImage:"laptopcomputer").tag("@local")
                    Label("All Photos",systemImage:"photo.stack").tag("@all")
                    Label("Favorites",systemImage:"heart").tag("@favorites").badge(library.favoriteCount)
                    Label("Hidden", systemImage: "eye.slash").tag("@hidden")
                    Section("Compare with Photos") {
                        Label("In both", systemImage: "checkmark.circle").tag("@both").badge(library.bothCount)
                        Label("In files but not in Photos", systemImage: "folder").tag("@missing").badge(library.filesOnlyCount)
                    }
                    Section("Views") {
                        Label("Combined", systemImage: "square.stack").tag("@combined")
                        Label("Apple Photos", systemImage: "photo.on.rectangle.angled").tag("@apple")
                        Label("Apple Favorites", systemImage: "heart.fill").tag("@hearts")
                        ForEach(library.albums) { album in
                            Label(album.title, systemImage: "rectangle.stack").lineLimit(1).tag(album.id)
                        }
                    }
                    Section("Photo folders") {
                        ForEach(library.folders,id: \.self) { folder in
                            Label(folder.isEmpty ? "Photos" : folder,systemImage:"folder")
                                .lineLimit(1).truncationMode(.middle).tag(folder).help(folder)
                        }
                    }
                }.navigationSplitViewColumnWidth(min: 220, ideal: 265)
            } detail: {
                if library.selection == "@discover" { Discover(library:library,index:globalIndex,showInAllPhotos:showInAllPhotos) } else {
                gallery.navigationTitle(title)
                    .navigationSubtitle(library.loading ? (library.comparing && library.compares ? "Comparing metadata…" : "Loading photos…") : "\(library.photos.count.formatted()) photos")
                    .toolbar {
                        if current == nil {
                            Menu {
                                Picker("Sort Photos", selection: $library.order) {
                                    ForEach(PhotoOrder.allCases, id: \.self) { order in
                                        Text(order.title).tag(order)
                                    }
                                }.pickerStyle(.inline)
                            } label: {
                                Label("Sort Photos", systemImage: "arrow.up.arrow.down")
                            }.help(library.order.title)
                            if selecting {
                                Text("\(selected.count) selected")
                                if !selected.isEmpty {
                                    let items = library.photos.filter { selected.contains($0.id) }
                                    Menu("Apple Photos", systemImage: "photo.on.rectangle") {
                                        photosActions(items)
                                    }.disabled(library.loading)
                                    share(items)
                                    visibilityButton(items).labelStyle(.iconOnly)
                                }
                                Button("Done", action: clearSelection)
                            } else {
                                Button("Select") { selecting = true }.help("Select photos or ⌘-click thumbnails")
                            }
                        }
                        Slider(value:$width,in:100...340).frame(width:100).help("Thumbnail size")
                        Button { Task { await library.refresh() } } label: { Image(systemName:"arrow.clockwise") }
                            .keyboardShortcut("r").disabled(library.loading)
                    }
                    .searchable(text:$library.query,placement:.toolbar,prompt: library.usesPhotos && !library.compares ? "Date" : "File or folder")
                }
            }.disabled(current != nil)
            if let current, library.photos.indices.contains(current) { viewer(current) }
        }.frame(minWidth: 850,minHeight: 540)
            .disabled(updatingPhotos)
            .overlay {
                if updatingPhotos {
                    ProgressView("Updating Apple Photos…").padding(24)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                }
            }
            .sheet(item: $pending) { change in
                PhotosReview(change: change) { includeRAW in apply(change, includeRAW: includeRAW) }
            }
            .alert("Apple Photos", isPresented: Binding(
                get: { photosNotice != nil }, set: { if !$0 { photosNotice = nil } }
            )) { Button("OK") {} } message: { Text(photosNotice ?? "") }
            .alert("Lighttable storage unavailable", isPresented: Binding(
                get: { library.storeError != nil },
                set: { if !$0 { library.storeError = nil } }
            )) { Button("OK") {} } message: { Text(library.storeError ?? "") }
            .onChange(of: library.selection) { clearSelection() }
            .onChange(of: library.discoveryRevision) { globalIndex.invalidate() }
            .onChange(of: library.query) { clearSelection() }
            .onReceive(library.$photos) { photos in
                if !selected.isEmpty { selected.formIntersection(photos.map(\.id)) }
            }
            .preferredColorScheme(.dark)
            .task {
                await library.refresh()
                if PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized {
                    globalIndex.start(library)
                    library.albums = await Task.detached { Album.fetch() }.value
                }
            }
    }
    var gallery: some View {
        ScrollViewReader { reader in
            ScrollView {
                LazyVGrid(columns:[GridItem(.adaptive(minimum: width),spacing:4)],spacing:4) {
                    ForEach(library.photos.indices, id: \.self) { i in
                        let photo = library.photos[i]
                        Color.clear.aspectRatio(1,contentMode:.fit)
                            .overlay { Preview(photo:photo) }
                            .overlay(alignment:.bottomLeading) {
                                if photo.raw || photo.companion != nil {
                                    Text(photo.companion.map { ($0 as NSString).pathExtension.uppercased() + " + JPG" } ?? photo.url.pathExtension.uppercased()).font(.caption2.bold())
                                        .padding(4).background(.black.opacity(0.55),in:RoundedRectangle(cornerRadius:4)).padding(5)
                                }
                            }
                            .clipShape(RoundedRectangle(cornerRadius:4))
                            .overlay {
                                if selected.contains(photo.id) || revealID == photo.id {
                                    RoundedRectangle(cornerRadius: 4).strokeBorder(Color.accentColor, lineWidth: 4)
                                }
                            }
                            .overlay(alignment: .topLeading) {
                                if selecting {
                                    Image(systemName: selected.contains(photo.id) ? "checkmark.circle.fill" : "circle")
                                        .font(.title2).symbolRenderingMode(.palette).foregroundStyle(.white, Color.accentColor)
                                        .background(.black.opacity(0.45), in: Circle()).padding(8)
                                }
                            }
                            .contentShape(Rectangle()).onTapGesture {
                                if selecting || NSEvent.modifierFlags.contains(.command) {
                                    selecting = true
                                    if !selected.insert(photo.id).inserted { selected.remove(photo.id) }
                                } else { current = i }
                            }
                            .overlay(alignment: .topTrailing) {
                                favoriteButton(photo).padding(6)
                            }
                            .contextMenu {
                                if !library.showingHidden {
                                    Button("Show in All Photos") { showInAllPhotos(photo) }
                                }
                                visibilityButton([photo])
                                Divider()
                                photosActions([photo]).disabled(library.loading)
                            }
                            .help(photo.label).id(photo.id)
                    }
                }.padding(6)
            }.background(Color(white:0.045))
            .task(id: readyToReveal) {
                guard let id = readyToReveal else { return }
                await Task.yield()
                guard !Task.isCancelled else { return }
                reader.scrollTo(id, anchor: .center)
                try? await Task.sleep(for: .seconds(4))
                if !Task.isCancelled && revealID == id { revealID = nil }
            }
            .onChange(of:current) { old,new in
                if revealID == nil, new == nil, let old, library.photos.indices.contains(old) { reader.scrollTo(library.photos[old].id,anchor:.center) }
            }
            .overlay {
                if library.photos.isEmpty {
                    if library.loading { ProgressView() }
                    else { Text(library.message ?? "No matching photos").foregroundStyle(.secondary) }
                }
            }
        }.id(library.selection).id(library.order)
    }
    private func changeVisibility(_ photos: [Photo]) {
        library.changeVisibility(photos)
        keepCurrentInBounds()
    }

    private func visibilityButton(_ photos: [Photo]) -> some View {
        let title = library.showingHidden ? "Unhide" : "Hide"
        return Button(title, systemImage: library.showingHidden ? "eye" : "eye.slash") {
            changeVisibility(photos)
        }.help(current == nil ? title : title + " (H)")
    }

    private func toggleFavorite(_ photo: Photo) {
        library.toggle(photo)
        keepCurrentInBounds()
    }

    private func keepCurrentInBounds() {
        if let index = current, index >= library.photos.count {
            current = library.photos.indices.last
        }
    }

    func favoriteButton(_ photo: Photo) -> some View {
        let saved = library.isFavorite(photo)
        return Button {
            toggleFavorite(photo)
        } label: {
            Image(systemName: saved ? "heart.fill" : "heart")
                .foregroundStyle(saved ? Color.pink : .white)
                .frame(width: 28, height: 28).background(.black.opacity(0.48), in: Circle())
        }.buttonStyle(.plain)
            .accessibilityLabel(saved ? "Remove from Favorites" : "Add to Favorites")
            .help(saved ? "Remove from Favorites" : "Add to Favorites")
    }

    private func returnToGrid() {
        current = nil
    }

    private func step(_ offset: Int) {
        guard let current, library.photos.indices.contains(current + offset) else { return }
        self.current = current + offset
    }

    private func handleViewerKey(_ event: NSEvent) -> NSEvent? {
        guard !updatingPhotos, pending == nil, event.window?.isKeyWindow == true, event.window?.isMainWindow == true,
              event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
        else { return event }
        if let current, library.photos.indices.contains(current),
           let key = event.charactersIgnoringModifiers?.lowercased(), key == "f" || key == "h" {
            if !event.isARepeat {
                let photo = library.photos[current]
                if key == "h" { changeVisibility([photo]) } else { toggleFavorite(photo) }
            }
            return nil
        }
        switch event.specialKey {
        case .leftArrow: step(-1)
        case .rightArrow: step(1)
        default: return event
        }
        return nil
    }

    func viewer(_ i:Int) -> some View {
        let photo = library.photos[i]
        return VStack(spacing:0) {
            HStack(spacing: 0) {
                Preview(photo:photo,large:true).id(photo.id)
                if info { MetadataPanel(photo: photo, comparison: library.comparison).id(photo.id) }
            }
            HStack(spacing:16) {
                Button("Grid", systemImage: "square.grid.2x2", action: returnToGrid)
                    .keyboardShortcut(.space, modifiers: [])
                    .background {
                        Button("Grid", action: returnToGrid)
                            .keyboardShortcut(.escape, modifiers: [])
                            .hidden()
                    }
                Text(photo.label).lineLimit(1).truncationMode(.middle)
                Spacer()
                if !library.showingHidden {
                    Button("Show in All Photos") { showInAllPhotos(photo) }
                }
                Button("Info", systemImage: "info.circle") { info.toggle() }
                    .labelStyle(.iconOnly).keyboardShortcut("i", modifiers: []).help("Photo info (I)")
                visibilityButton([photo]).labelStyle(.iconOnly)
                Menu {
                    photosActions([photo])
                } label: { Label("Apple Photos", systemImage: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).fixedSize().labelStyle(.iconOnly).disabled(library.loading)
                share([photo])
                favoriteButton(photo)
                if photo.asset == nil {
                    Button("Show in Finder",systemImage:"folder") { NSWorkspace.shared.activateFileViewerSelecting(photo.paths.map { root.appending(path: $0) }) }.labelStyle(.iconOnly)
                }
                Button("Previous",systemImage:"chevron.left") { step(-1) }.labelStyle(.iconOnly).disabled(i == 0)
                Text("\(i+1) / \(library.photos.count)").monospacedDigit()
                Button("Next",systemImage:"chevron.right") { step(1) }.labelStyle(.iconOnly).disabled(i+1 == library.photos.count)
            }.padding()
        }.background(.black)
        .onAppear {
            viewerKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: handleViewerKey)
        }
        .onDisappear {
            if let viewerKeyMonitor { NSEvent.removeMonitor(viewerKeyMonitor) }
            viewerKeyMonitor = nil
        }
    }
}

@main struct Lighttable: App {
    var body: some Scene {
        Window("Lighttable",id:"main") { Browser() }.defaultSize(width:1250,height:820)
    }
}
