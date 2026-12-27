import CoreML
import Accelerate
import Photos
import QuickLookThumbnailing
import SwiftUI

/// ViT-S/14. 224-square full-frame sRGB, ImageNet normalization and unit CLS.
final class DinoGlobal {
    private let model: MLModel
    private let input: MLMultiArray
    private let space = CGColorSpace(name:CGColorSpace.sRGB)!
    init(url:URL, units:MLComputeUnits = .all) throws {
        input = try MLMultiArray(shape:[1,3,224,224],dataType:.float32)
        let config = MLModelConfiguration()
        config.computeUnits = units
        model = try MLModel(contentsOf:url,configuration:config)
    }

    // Called serially by the index worker. Never share the mutable input across tasks.
    func encode(_ image: CGImage) throws -> [Float] {
        let n = 224*224
        var bytes = [UInt8](repeating:0,count:4*n)
        try bytes.withUnsafeMutableBytes { buffer in
            guard let ctx = CGContext(data:buffer.baseAddress,width:224,height:224,bitsPerComponent:8,
                bytesPerRow:896,space:space,bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue) else {
                throw CocoaError(.coderInvalidValue)
            }
            ctx.interpolationQuality = .high
            ctx.draw(image,in:CGRect(x:0,y:0,width:224,height:224))
        }
        let ptr = input.dataPointer.assumingMemoryBound(to:Float.self)
        for i in 0..<n {
            ptr[i] = (Float(bytes[i*4])/255 - 0.485)/0.229
            ptr[n+i] = (Float(bytes[i*4+1])/255 - 0.456)/0.224
            ptr[2*n+i] = (Float(bytes[i*4+2])/255 - 0.406)/0.225
        }
        let features = try MLDictionaryFeatureProvider(dictionary:["pixels":input])
        guard let out = try model.prediction(from:features).featureValue(for:"embedding")?.multiArrayValue,
              out.count == 384 else { throw CocoaError(.coderInvalidValue) }
        let vector = (0..<384).map { out[$0].floatValue }
        let norm = sqrt(vDSP.sumOfSquares(vector))
        guard norm.isFinite && norm > 0 else { throw CocoaError(.coderInvalidValue) }
        return vDSP.divide(vector,norm)
    }
}

/// Indexing does not occupy the two full-resolution training workers.
private func assetPreview(_ asset:PHAsset, network:Bool) async -> CGImage? {
    let manager = PHImageManager.default()
    let options = PHImageRequestOptions()
    options.deliveryMode = .highQualityFormat
    options.resizeMode = .fast
    options.isNetworkAccessAllowed = network
    let (stream, continuation) = AsyncStream<CGImage>.makeStream(bufferingPolicy:.bufferingNewest(1))
    let request = manager.requestImage(for:asset,targetSize:CGSize(width:640,height:640),
        contentMode:.aspectFit,options:options) { image,_ in
        if let cg = image?.cgImage(forProposedRect:nil,context:nil,hints:nil) { continuation.yield(cg) }
        continuation.finish()
    }
    let timer = Task {
        do { try await Task.sleep(for:.seconds(network ? 30 : 3)) } catch { return }
        continuation.finish()
    }
    defer {
        timer.cancel()
        manager.cancelImageRequest(request)
    }
    for await image in stream { return image }
    return nil
}

private func indexPreview(_ p:Photo, network:Bool) async -> CGImage? {
    if let asset = p.asset { return await assetPreview(asset,network:network) }
    if p.local { return autoreleasepool { decode(p.url,pixels:680) } }
    let generator = QLThumbnailGenerator.shared
    let request = QLThumbnailGenerator.Request(fileAt:p.url,size:CGSize(width:640,height:640),
                                                scale:1,representationTypes:.thumbnail)
    return await withTaskCancellationHandler {
        try? await generator.generateBestRepresentation(for:request).cgImage
    } onCancel: { generator.cancel(request) }
}

func indexLooks(_ photos:[Photo], reference:URL?, directory:URL, modelURL:URL,
                report:@escaping @MainActor (Study) -> Void) async throws {
    let cache = try LookCache(directory)
    let globals = try LookCache(directory,name:"Dino-vits14-global-224-v1.sqlite")
    // Start without a personal reference. The first eligible frame anchors
    // similarity search until a reference or a specific photo is selected.
    var seed: Look?
    if let reference, let image = decode(reference,pixels:512) {
        seed = try Look.analyze(image)
    }
    var study = Study(total:photos.count,seed:seed)
    var pending = [(Photo,Look?)]()
    func key(_ p:Photo) -> String { "\(p.modified):\(p.id)" }
    func accept(_ p:Photo,_ look:Look?) {
        if let look {
            if study.seed == nil { study.seed = look }
            study.photos.append(p)
            study.looks[p.id] = look
        }
        study.checked += 1
    }
    let size = (24 + 768) * MemoryLayout<Float>.stride
    for p in photos {
        try Task.checkCancellation()
        if p.asset?.mediaSubtypes.contains(.photoScreenshot) == true { accept(p,nil); continue }
        let k = key(p)
        let data = cache.get(k)
        if data?.isEmpty == true { accept(p,nil); continue }
        var look = data.flatMap { $0.count == size ? Look(data:$0) : nil }
        if look != nil, let d = globals.get(k), d.count == 384*4 {
            let v = d.withUnsafeBytes { Array($0.bindMemory(to:Float.self)) }
            if abs(vDSP.sumOfSquares(v)-1) < 0.001 {
                look?.global = v
                accept(p,look)
                continue
            }
        }
        pending.append((p,look))
    }
    await report(study)
    guard !pending.isEmpty else { return }
    let encoder = try DinoGlobal(url:modelURL)
    var consecutiveErrors = 0
    var last = Date()
    // Defer network-dependent PhotoKit requests until local previews have drained.
    for network in [false,true] {
      try await withThrowingTaskGroup(of:(Photo,Look?,CGImage?).self) { group in
        var iterator = pending.makeIterator()
        pending = []
        func enqueue(_ work:(Photo,Look?)) {
            group.addTask(priority:.utility) {
                try Task.checkCancellation()
                return (work.0,work.1,await indexPreview(work.0, network:network))
            }
        }
        for _ in 0..<5 { if let item = iterator.next() { enqueue(item) } }
        while let (photo,old,image) = try await group.next() {
            try Task.checkCancellation()
            if let next = iterator.next() { enqueue(next) }
            let k = key(photo)
            if let image {
                try autoreleasepool {
                    var look = old
                    if look == nil {
                        do { look = try Look.analyze(image) }
                        catch { study.missing += 1; accept(photo,nil); return }
                        try cache.put(k,look?.data ?? Data())
                    }
                    if look != nil {
                        let vector: [Float]
                        do {
                            vector = try encoder.encode(image)
                            consecutiveErrors = 0
                        } catch {
                            consecutiveErrors += 1
                            if consecutiveErrors >= 3 { throw error }
                            study.missing += 1
                            accept(photo,nil)
                            return
                        }
                        try globals.put(k,vector.withUnsafeBytes { Data($0) })
                        look?.global = vector
                    }
                    accept(photo,look)
                }
            } else if photo.asset != nil && !network {
                pending.append((photo,old))
            } else {
                study.missing += 1
                accept(photo,nil)
            }
            if Date().timeIntervalSince(last) > 8 || (image != nil && (study.photos.count == 12 || study.photos.count == 200)) {
                await report(study)
                last = Date()
            }
        }
      }
      if pending.isEmpty { break }
    }
    await report(study)
}

/// Owned by the window, so moving between the gallery and Discover keeps indexing.
@MainActor final class GlobalIndex: ObservableObject {
    @Published var study = Study()
    @Published var running = false
    @Published var paused = false
    @Published var issue = ""
    @Published var photoAccess = true
    private var work: Task<Void,Never>?
    private var generation = 0
    private var loaded = false

    func pause() {
        generation += 1
        work?.cancel()
        paused = true
        running = false
    }

    func start(_ library:Library,force:Bool = false) {
        let access = PHPhotoLibrary.authorizationStatus(for:.readWrite)
        let allowed = access == .authorized || access == .limited
        if !force && (running || paused || loaded) && allowed == photoAccess { return }
        if !allowed && photoAccess { study = Study() }
        generation += 1
        let token = generation
        work?.cancel()
        running = true
        paused = false
        issue = ""
        work = Task {
            defer { if token == generation { running = false } }
            do {
                while library.busy { try await Task.sleep(for:.milliseconds(150)) }
                var status = PHPhotoLibrary.authorizationStatus(for:.readWrite)
                if status == .notDetermined { status = await PHPhotoLibrary.requestAuthorization(for:.readWrite) }
                try Task.checkCancellation()
                photoAccess = status == .authorized || status == .limited
                let apple = photoAccess ? await Task.detached { applePhotos() }.value : []
                try Task.checkCancellation()
                let files = library.discoveryFiles
                let history = discoveryDir.appending(path:"Taste.json")
                let decisions = FileManager.default.fileExists(atPath:history.path)
                    ? try JSONDecoder().decode([Decision].self,from:Data(contentsOf:history)) : []
                let known = Set(decisions.flatMap { [$0.a,$0.b] })
                let available = (files+apple).filter { !library.isHidden($0) }.shuffled()
                let photos = available.filter { known.contains($0.id) }
                    + available.filter { !known.contains($0.id) && $0.onMac }
                    + available.filter { !known.contains($0.id) && !$0.onMac }
                let ref = discoveryDir.appending(path:"Reference.jpg")
                guard let model = Bundle.main.url(forResource:"DinoGlobal",withExtension:"mlmodelc") else {
                    throw CocoaError(.fileNoSuchFile)
                }
                try await indexLooks(photos,reference:FileManager.default.fileExists(atPath:ref.path) ? ref : nil,directory:discoveryDir,modelURL:model) { update in
                    guard token == self.generation, !Task.isCancelled else { return }
                    self.study = update
                }
                if token == generation { loaded = true }
            } catch {
                if token == generation && !Task.isCancelled { issue = "DINOv2 stopped · \(error.localizedDescription)" }
            }
        }
    }
    func invalidate() {
        guard running || loaded || paused else { return }
        generation += 1
        work?.cancel()
        study = Study()
        running = false
        loaded = false
    }
}
