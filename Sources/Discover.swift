import SwiftUI
import Photos
import SQLite3
import Vision
import Accelerate

struct Look {
    var global = [Float]()
    let vector: [Float]
    let style: [Float]
    var data: Data { (style + vector).withUnsafeBytes { Data($0) } }
    init(_ values: [Float], _ visual: [Float]) { style = values; vector = visual }
    init(data: Data) {
        let values = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        style = Array(values.prefix(24))
        vector = Array(values.dropFirst(24))
    }

    // Measure a small full frame, retaining the layout of quiet and detailed areas.
    static func describe(_ image: CGImage) -> [Float] {
        let n = 64
        var pixels = [UInt8](repeating: 0, count: n*n*4)
        pixels.withUnsafeMutableBytes { bytes in
            let context = CGContext(data: bytes.baseAddress, width:n, height:n, bitsPerComponent:8,
                bytesPerRow:4*n, space:CGColorSpaceCreateDeviceRGB(), bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue)!
            context.interpolationQuality = .high
            context.draw(image, in:CGRect(x:0,y:0,width:n,height:n))
        }
        var result = [Float](repeating:0,count:24)
        var luma = [Float](repeating:0,count:n*n)
        for i in luma.indices {
            let r = Float(pixels[4*i])/255, g = Float(pixels[4*i+1])/255, b = Float(pixels[4*i+2])/255
            let y = 0.299*r + 0.587*g + 0.114*b
            let u = r-g, v = b-g
            luma[i] = y
            let edge = (i%n == 0 ? 0 : abs(y-luma[i-1])) + (i<n ? 0 : abs(y-luma[i-n]))
            result[0] += y
            result[1] += y*y
            result[2] += u
            result[3] += v
            result[4] += u*u+v*v
            result[5] += max(r,g,b)-min(r,g,b)
            result[6] += edge < 0.035 ? 1 : 0
            result[7] += min(1,edge*4)
            result[8 + i/1024*4 + (i%64)/16] += min(1,edge*4)*16
        }
        result = result.map { $0/4096 }
        result[1] = sqrt(max(0,result[1]-result[0]*result[0]))
        result[4] = sqrt(max(0,result[4]-result[2]*result[2]-result[3]*result[3]))
        return result
    }

    static func analyze(_ image: CGImage) throws -> Look? {
        let request = VNGenerateImageFeaturePrintRequest()
        request.revision = VNGenerateImageFeaturePrintRequestRevision2
        request.imageCropAndScaleOption = .scaleFit
        let faces = VNDetectFaceRectanglesRequest()
        try VNImageRequestHandler(cgImage:image).perform([faces,request])
        let boxes = (faces.results ?? []).map(\.boundingBox)
        if boxes.contains(where: { $0.height > 0.125 || $0.width > 0.16 }) ||
            boxes.reduce(CGFloat.zero, { $0 + $1.width*$1.height }) > 0.032 { return nil }
        guard let feature = request.results?.first, feature.elementType == .float else {
            throw CocoaError(.coderInvalidValue)
        }
        let values = feature.data.withUnsafeBytes { Array($0.bindMemory(to:Float.self)) }
        return Look(describe(image), vDSP.divide(values, max(0.0001,sqrt(vDSP.sumOfSquares(values)))))
    }

    func similarity(_ other: Look) -> Float {
        guard vector.count == other.vector.count else { return 0 }
        return vDSP.dot(vector, other.vector)
    }
    func affinity(_ other: Look) -> Float {
        let delta = zip(style,other.style).map { $0-$1 }
        let layout = vDSP.sumOfSquares(Array(delta.dropFirst(8)))
        let palette = delta[4]*delta[4]*8 + delta[5]*delta[5]*3
        let detail = delta[6]*delta[6] + delta[7]*delta[7]*3
        let tone = vDSP.sumOfSquares(Array(delta.prefix(4)))
        return 0.72*exp(-palette-detail-tone-layout/10) + 0.28*similarity(other)
    }

}

struct Decision: Codable {
    let a: String
    let b: String
    let choice: Int // 0 left, 1 right, 2 both, 3 neither
}

extension Look {
    // Relative detail distribution avoids treating a sharp frame as a busy one.
    var composition: [Float] {
        let g = vDSP.divide(Array(style[8..<24]),max(0.08,style[7]))
        var rows = [Float](repeating:0,count:4), columns = rows
        var mirror: Float = 0, reflection: Float = 0, center: Float = 0
        for i in 0..<16 {
            let r = i/4, c = i%4
            rows[r] += g[i]/4
            columns[c] += g[i]/4
            mirror += abs(g[i]-g[r*4+3-c])/16
            reflection += abs(g[i]-g[(3-r)*4+c])/16
            if (1...2).contains(r) && (1...2).contains(c) { center += g[i]/4 }
        }
        let focus = (g.max() ?? 0) - (g.min() ?? 0)
        return vDSP.multiply(0.12, rows + columns + [mirror, reflection, center, focus/2] + vDSP.multiply(0.45,g))
    }
    var preferenceInput: [Float] {
        global
    }
}

struct Taste {
    var weights: [Float]
    let prior: Float
    init(_ decisions: [Decision], _ looks: [String:Look], seed: Look) {
        let count = 384
        weights = .init(repeating:0,count:count)
        var pairs = [([Float],[Float],Int)]()
        var mean = weights
        for d in decisions {
            guard let a = looks[d.a]?.preferenceInput, let b = looks[d.b]?.preferenceInput,
                  a.count == count, b.count == count else { continue }
            pairs.append((a,b,d.choice))
            mean = vDSP.add(mean,vDSP.add(a,b))
        }
        prior = pairs.isEmpty ? 1 : 0
        mean = vDSP.divide(mean,Float(max(1,2*pairs.count)))
        var samples = [[Float]]()
        for (a,b,choice) in pairs {
            if choice < 2 {
                let diff = choice == 0 ? vDSP.subtract(a,b) : vDSP.subtract(b,a)
                // Give subtle within-scene differences a comparable training signal.
                samples.append(vDSP.divide(diff,max(0.42,sqrt(vDSP.sumOfSquares(diff)))))
            } else {
                for x in [a,b] {
                    let diff = choice == 2 ? vDSP.subtract(x,mean) : vDSP.subtract(mean,x)
                    samples.append(vDSP.multiply(0.45,diff))
                }
            }
        }
        // Batch logistic loss with L2 regularization, independent of vote order.
        for _ in 0..<12 {
            var gradient = weights.map { -0.8 * $0 }
            for x in samples {
                let residual: Float = 1 / (1 + exp(vDSP.dot(weights,x)))
                gradient = vDSP.add(gradient,vDSP.multiply(residual,x))
            }
            let rate: Float = 0.9 / (1 + Float(samples.count)*0.06)
            weights = vDSP.add(weights,vDSP.multiply(rate,gradient))
        }
    }
    func learned(_ x:Look) -> Float { vDSP.dot(weights,x.preferenceInput) }
    func score(_ x:Look,seed:Look) -> Float {
        prior > 0 ? x.affinity(seed) : 0.38*learned(x)
    }
}

final class LookCache {
    private var db: OpaquePointer?
    private var read: OpaquePointer?
    private var write: OpaquePointer?
    init(_ directory: URL, name:String = "Looks-v1.sqlite") throws {
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        guard sqlite3_open(directory.appending(path:name).path,&db) == SQLITE_OK,
              sqlite3_exec(db,"PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; CREATE TABLE IF NOT EXISTS looks(id TEXT PRIMARY KEY, data BLOB)",nil,nil,nil) == SQLITE_OK,
              sqlite3_prepare_v2(db,"SELECT data FROM looks WHERE id=?",-1,&read,nil) == SQLITE_OK,
              sqlite3_prepare_v2(db,"INSERT OR REPLACE INTO looks VALUES(?,?)",-1,&write,nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
    }
    deinit { sqlite3_finalize(read); sqlite3_finalize(write); sqlite3_close(db) }
    func get(_ key:String) -> Data? {
        defer { sqlite3_reset(read) }
        sqlite3_bind_text(read,1,key,-1,unsafeBitCast(-1,to:sqlite3_destructor_type.self))
        guard sqlite3_step(read) == SQLITE_ROW else { return nil }
        let n = Int(sqlite3_column_bytes(read,0))
        guard n > 0, let bytes = sqlite3_column_blob(read,0) else { return Data() }
        return Data(bytes:bytes,count:n)
    }
    func put(_ key:String,_ data:Data) throws {
        defer { sqlite3_reset(write) }
        sqlite3_bind_text(write,1,key,-1,unsafeBitCast(-1,to:sqlite3_destructor_type.self))
        _ = data.withUnsafeBytes { sqlite3_bind_blob(write,2,$0.baseAddress,Int32(data.count),unsafeBitCast(-1,to:sqlite3_destructor_type.self)) }
        guard sqlite3_step(write) == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
    }
}

let discoveryDir = URL.applicationSupportDirectory.appending(path:"Lighttable")
struct Study {
    var photos = [Photo]()
    var looks = [String:Look]()
    var checked = 0, missing = 0, total = 0
    var seed: Look?
}

enum Shelf: String, CaseIterable {
    case best = "Best overall", similar = "More like this", gems = "Hidden gems", recent = "Recent", unseen = "Unreviewed", random = "Surprise me"
}

extension Photo {
    var shootingTime: Double { taken ?? Double(modified) }
    func sameTripWindow(_ other: Photo) -> Bool {
        abs(shootingTime - other.shootingTime) < 3 * 86400
    }
}

extension Study {
    func ranked(_ mode:Shelf, _ decisions:[Decision], _ anchor:String?) -> [Photo] {
        guard let seed else { return [] }
        let taste = Taste(decisions,looks,seed:seed)
        let reviewed = Set(decisions.flatMap { [$0.a,$0.b] })
        let rejected = Set(decisions.filter { $0.choice == 3 }.flatMap { [$0.a,$0.b] })
        let target = anchor.flatMap { looks[$0] } ?? seed
        let pool = photos.filter { p in
            if rejected.contains(p.id) { return false }
            if mode == .similar { return p.id != anchor }
            return !(mode == .unseen || mode == .gems) || !reviewed.contains(p.id)
        }
        let recent = mode == .recent ? Array(pool.sorted { $0.modified > $1.modified }.prefix(500)) : pool
        var scores: [(Photo,Float)] = recent.map { p -> (Photo,Float) in
            let x = looks[p.id]!
            if mode == .random { return (p,Float.random(in:0...1)) }
            if mode == .similar { return (p,x.affinity(target)+0.65*x.similarity(target)) }
            let score = taste.score(x,seed:seed)
            return (p,mode == .gems ? score - 0.34*x.similarity(seed) : score)
        }
        scores.sort { $0.1 == $1.1 ? $0.0.id < $1.0.id : $0.1 > $1.1 }
        var result = [Photo]()
        for (p,_) in scores {
            let x = looks[p.id]!
            if mode == .best || mode == .gems || mode == .unseen {
                let nearby = result.filter { p.sameTripWindow($0) }
                if nearby.count >= (result.count < 24 ? 1 : 3) { continue }
                if nearby.contains(where: { x.similarity(looks[$0.id]!) > 0.77 }) { continue }
            }
            if result.contains(where: { q in
                let close = abs((p.taken ?? Double(p.modified)) - (q.taken ?? Double(q.modified))) < 8
                return x.similarity(looks[q.id]!) > (close ? 0.89 : 0.965)
            }) { continue }
            result.append(p)
            if result.count == 120 { break }
        }
        return result
    }
}

/// Each pair owns its two previews until consumed, independent of grid cache eviction.
@MainActor final class TrainingPair: ObservableObject, Identifiable {
    let photos: [Photo]
    @Published var images: [CGImage?] = [nil,nil]
    @Published var failed = [false,false]
    private var jobs: [Task<Void,Never>?] = [nil,nil]
    private let load: (Photo) async -> CGImage?

    init(_ photos: [Photo], load: @escaping (Photo) async -> CGImage? = {
        await Pictures.shared.load($0, large:true)
    }) {
        self.photos = photos
        self.load = load
        for i in photos.indices { fetch(i) }
    }

    func fetch(_ i:Int) {
        failed[i] = false
        let photo = photos[i]
        jobs[i] = Task { [weak self, load] in
            guard !Task.isCancelled else { return }
            let result = await load(photo)
            guard !Task.isCancelled else { return }
            self?.images[i] = result
            self?.failed[i] = result == nil
        }
    }

    deinit { for job in jobs { job?.cancel() } }
}

private struct TrainingFrames: View {
    @ObservedObject var pair: TrainingPair
    let choose: (Int) -> Void
    let showInAllPhotos: (Photo) -> Void
    @State private var hovered: Int?

    var body: some View {
        HStack(spacing:8) {
            ForEach(0..<2, id: \.self) { i in
                Color(white: 0.025).overlay {
                    if let image = pair.images[i] {
                        Image(decorative: image, scale: 1).resizable().interpolation(.high)
                            .scaledToFit().frame(maxWidth: .infinity, maxHeight: .infinity)
                            .contentShape(Rectangle()).onTapGesture { choose(i) }
                    } else if pair.failed[i] {
                        VStack {
                            Text("Couldn’t load the high-resolution preview")
                            Button("Try again") { pair.fetch(i) }
                        }
                    } else {
                        ProgressView("Loading high-resolution preview…").controlSize(.small)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if hovered == i {
                        Button("Show in All Photos") { showInAllPhotos(pair.photos[i]) }.padding(10)
                    }
                }
                .onHover { inside in
                    if inside { hovered = i } else if hovered == i { hovered = nil }
                }
            }
        }
    }
}

extension Study {
    // Start from a prior winner or a strong recommendation. Find a close scene
    // with a different distribution of detail and an uncertain preference.
    func framingPair(_ decisions:[Decision], picks:[Photo], excluding:Set<String>,
                     recent:[Photo], focus:Photo? = nil) -> [Photo]? {
        guard let seed else { return nil }
        let seen = Set(decisions.flatMap { [$0.a,$0.b] })
        let winners = Set(decisions.compactMap { d -> String? in
            d.choice == 0 ? d.a : d.choice == 1 ? d.b : nil
        })
        var anchors = photos.filter { winners.contains($0.id) }.shuffled()
        if !picks.isEmpty { anchors += picks.prefix(50).shuffled() }
        anchors += (0..<12).compactMap { _ in photos.randomElement() }
        anchors = anchors.filter { p in
            !excluding.contains(p.id) && !recent.contains(where: { p.sameTripWindow($0) })
        }
        if let focus { anchors = [focus] }
        let taste = Taste(decisions,looks,seed:seed)
        for a in anchors.prefix(3) {
            guard let x = looks[a.id] else { continue }
            let layout = x.composition
            let score = taste.score(x,seed:seed)
            var candidates = [(Photo,Float)]()
            for b in photos {
                guard b.id != a.id, !excluding.contains(b.id), !seen.contains(b.id),
                      let y = looks[b.id] else { continue }
                let similarity = x.similarity(y)
                guard similarity >= 0.74 && similarity < 0.976 else { continue }
                let sameShoot = abs(a.shootingTime-b.shootingTime) < 6*3600
                let change = sqrt(vDSP.sumOfSquares(vDSP.subtract(layout,y.composition)))
                guard change > 0.055 else { continue }
                let uncertainty = abs(score-taste.score(y,seed:seed))
                let merit = similarity + (sameShoot ? Float(0.11) : 0)
                    + min(change,0.27)*0.45 - min(uncertainty,1)*0.13
                candidates.append((b,merit))
            }
            if let b = candidates.sorted(by: { $0.1 > $1.1 }).prefix(3).randomElement()?.0 {
                return Bool.random() ? [a,b] : [b,a]
            }
        }
        return nil
    }

    func trainingPhotos(_ decisions:[Decision], picks:[Photo], excluding:Set<String>, recent:[Photo] = []) -> [Photo]? {
        guard let seed, photos.count >= 2 else { return nil }
        let seen = excluding.union(decisions.flatMap { [$0.a,$0.b] })
        // Sample without shuffling the whole library on every keystroke.
        var pool = [Photo]()
        var ids = seen
        for _ in 0..<240 {
            if let p = photos.randomElement(), ids.insert(p.id).inserted { pool.append(p) }
            if pool.count == 82 { break }
        }
        if pool.count < 2 {
            pool = Array(photos.lazy.filter { !seen.contains($0.id) }.prefix(82))
            if pool.count < 2 { pool = Array(photos.lazy.filter { !excluding.contains($0.id) }.prefix(82)) }
        }
        guard pool.count >= 2, var a = pool.first else { return nil }
        let references = recent.compactMap { looks[$0.id] }
        func varied(_ p: Photo) -> Bool {
            guard let x = looks[p.id], !recent.contains(where: { p.sameTripWindow($0) }) else { return false }
            return !references.contains { x.similarity($0) > 0.82 }
        }
        let variedPool = pool.filter(varied)
        if variedPool.count >= 2 { pool = variedPool; a = pool[0] }
        if Int.random(in:0..<100) >= 30, let candidate = picks.prefix(80).filter({
            !seen.contains($0.id) && varied($0)
        }).randomElement() { a = candidate }
        guard let look = looks[a.id] else { return nil }
        let sample = pool.filter { $0.id != a.id && !a.sameTripWindow($0) && look.similarity(looks[$0.id]!) < 0.80 }
        let taste = Taste(decisions,looks,seed:seed)
        let base = taste.score(look,seed:seed)
        let candidates = sample.map { ($0,abs(base-taste.score(looks[$0.id]!,seed:seed))) }
        guard let b = candidates.min(by: { $0.1 < $1.1 })?.0 ?? pool.first(where: { $0.id != a.id }) else { return nil }
        return Bool.random() ? [a,b] : [b,a]
    }
}

struct Discover: View {
    @ObservedObject var library: Library
    @ObservedObject var index: GlobalIndex
    let showInAllPhotos: (Photo) -> Void
    private var study: Study { index.study }
    @State private var decisions = [Decision]()
    @State private var shelf = Shelf.best
    @State private var anchor: String?
    @State private var roundNumber = 0
    @State private var queue = [TrainingPair]()
    @State private var recentFrames = [Photo]()
    @State private var picks = [Photo]()
    @State private var detail: Photo?
    @State private var issue = ""
    @State private var ticket = 0
    @State private var training = false
    @State private var canSave = false
    @State private var width = 245.0
    private var history: URL { discoveryDir.appending(path:"Taste.json") }

    func refreshRanking() {
        ticket += 1
        let id = ticket
        let snapshot = study
        let job = Task.detached(priority:.userInitiated) { [shelf,decisions,anchor] in
            snapshot.ranked(shelf,decisions,anchor)
        }
        Task {
            let results = await job.value
            guard id == ticket else { return }
            picks = results
        }
    }

    func openIndex() {
        do {
            if FileManager.default.fileExists(atPath:history.path) {
                decisions = try JSONDecoder().decode([Decision].self,from:Data(contentsOf:history))
            }
            canSave = true
            index.start(library)
            refreshRanking()
        } catch { issue = error.localizedDescription }
    }

    func compareFraming(_ photo:Photo) {
        guard let match = study.framingPair(decisions,picks:picks,excluding:[],recent:[],focus:photo) else {
            issue = "No unreviewed framing match found for this photo."
            return
        }
        if issue.hasPrefix("No unreviewed") { issue = "" }
        queue = [TrainingPair(match)]
        roundNumber = 1
        training = true
        refill()
    }

    func refill() {
        if recentFrames.isEmpty && !decisions.isEmpty {
            let ids = Set(decisions.suffix(8).flatMap { [$0.a,$0.b] })
            recentFrames = study.photos.filter { ids.contains($0.id) }
        }
        while training && queue.count < 4 {
            let reserved = Set(queue.flatMap { $0.photos.map(\.id) })
            let recent = recentFrames + queue.flatMap { $0.photos }
            let framing = roundNumber % 4 != 3
            let match = framing ? study.framingPair(decisions,picks:picks,excluding:reserved,recent:recent) : nil
            guard let photos = match ?? study.trainingPhotos(decisions,picks:picks,excluding:reserved,recent:recent) else { break }
            roundNumber += 1
            queue.append(TrainingPair(photos))
        }
    }

    func save(_ updated:[Decision]) -> Bool {
        do {
            guard canSave else { return false }
            try JSONEncoder().encode(updated).write(to:history,options:.atomic)
            decisions = updated
            refreshRanking()
            return true
        } catch { issue = error.localizedDescription; return false }
    }

    func vote(_ choice:Int) {
        guard let pair = queue.first?.photos else { return }
        if choice == 4 || save(decisions + [Decision(a:pair[0].id,b:pair[1].id,choice:choice)]) {
            recentFrames = Array((recentFrames + pair).suffix(16))
            queue.removeFirst()
            refill()
        }
    }

    var body: some View {
        VStack(spacing:12) {
            HStack {
                if index.running { ProgressView().controlSize(.small) }
                Text("DINOv2 · \(study.checked.formatted()) / \(study.total.formatted())   ·   \(study.photos.count.formatted()) ranked   ·   \(decisions.count) choices")
                    .monospacedDigit().foregroundStyle(.secondary)
                Spacer()
                if index.running {
                    Button("Pause") { index.pause() }
                } else {
                    Button(index.paused ? "Resume" : "Rescan") { index.start(library,force:true) }
                }
                Button("Undo") {
                    if let last = decisions.last, save(Array(decisions.dropLast())), training {
                        let old = [last.a,last.b].compactMap { id in study.photos.first { $0.id == id } }
                        if old.count == 2 {
                            queue.removeAll { item in item.photos.contains { $0.id == last.a || $0.id == last.b } }
                            queue.insert(TrainingPair(old),at:0)
                            if queue.count > 4 { queue.removeLast() }
                            refill()
                        }
                    }
                }.disabled(decisions.isEmpty || !canSave)
                Button(training ? "Show picks" : "Train my taste") {
                    training.toggle()
                    if training { roundNumber = 0; refill() } else { queue.removeAll() }
                }.buttonStyle(.borderedProminent).disabled(study.photos.count < 2 || !canSave)
            }.font(.callout)
            if !index.issue.isEmpty { Text(index.issue).foregroundStyle(.orange) }
            if !index.photoAccess { Text("Files only. Allow Lighttable under Privacy & Security → Photos, then rescan.") }
            if !issue.isEmpty { Text(issue).foregroundStyle(.orange) }
            if study.missing > 0 { Text("\(study.missing) previews unavailable. Rescan to retry.").foregroundStyle(.secondary) }
            if training {
                if let current = queue.first {
                    if let left = study.looks[current.photos[0].id], let right = study.looks[current.photos[1].id] {
                        Text(left.similarity(right) >= 0.74 ? "Which framing works better?" : "Which photograph do you prefer?")
                            .font(.headline)
                    }
                    TrainingFrames(pair:current,choose:vote,showInAllPhotos:showInAllPhotos).id(current.id)
                }
                HStack {
                    Button("← Left") { vote(0) }.keyboardShortcut(.leftArrow,modifiers:[])
                    Button("↑ Both") { vote(2) }.keyboardShortcut(.upArrow,modifiers:[])
                    Button("Skip") { vote(4) }.keyboardShortcut(.space,modifiers:[])
                    Button("↓ Neither") { vote(3) }.keyboardShortcut(.downArrow,modifiers:[])
                    Button("Right →") { vote(1) }.keyboardShortcut(.rightArrow,modifiers:[])
                }.controlSize(.large)
            } else {
                HStack {
                    Picker("View",selection:$shelf) {
                        ForEach(Shelf.allCases,id:\.self) { Text($0.rawValue) }
                    }.labelsHidden().frame(width:170)
                    if shelf == .random { Button("Shuffle") { refreshRanking() } }
                    if shelf == .similar {
                        Button(anchor == nil ? "Reference photo" : "Use reference photo") { anchor = nil; refreshRanking() }.disabled(anchor == nil)
                    }
                    Spacer()
                    Slider(value:$width,in:155...420).frame(width:100)
                }
                if picks.isEmpty {
                    ContentUnavailableView(index.running ? "Finding photographs…" : "No picks in this view",systemImage:"photo.stack")
                } else {
                    ScrollView {
                        LazyVGrid(columns:[GridItem(.adaptive(minimum:width),spacing:12)],spacing:16) {
                            ForEach(picks) { p in
                                Color.clear.aspectRatio(1,contentMode:.fit)
                                    .overlay { Preview(photo:p,fit:true).id(p.id) }
                                    .contentShape(Rectangle()).onTapGesture { detail = p }
                                    .overlay(alignment:.bottomTrailing) {
                                        HStack {
                                            Button { showInAllPhotos(p) } label: { Image(systemName:"photo.on.rectangle.angled") }
                                                .accessibilityLabel("Show in All Photos").help("Show in All Photos")
                                            Button { compareFraming(p) } label: { Image(systemName:"rectangle.split.2x1") }.help("Compare framing").disabled(!canSave)
                                            Button { anchor = p.id; shelf = .similar; refreshRanking() } label: { Image(systemName:"square.stack") }.help("More like this")
                                            Button { library.toggle(p) } label: { Image(systemName:library.isFavorite(p) ? "heart.fill" : "heart") }.help("Favorite")
                                        }.buttonStyle(.plain).padding(8).background(.ultraThinMaterial,in:Capsule()).padding(6)
                                    }.help(p.label)
                            }
                        }
                    }.id(shelf)
                }
            }
        }.padding().navigationTitle("Discover")
        .onDisappear { queue.removeAll(); training = false }
        .onAppear { openIndex() }
        .onReceive(index.$study) { snapshot in
            guard canSave else { return }
            if shelf != .random || picks.isEmpty || snapshot.checked == snapshot.total {
                Task { refreshRanking() }
            }
        }
        .onChange(of:shelf) { refreshRanking() }
        .sheet(item:$detail) { p in
            VStack {
                Preview(photo:p,large:true)
                HStack {
                    Text(p.label).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("Show in All Photos") {
                        detail = nil
                        showInAllPhotos(p)
                    }
                    ShareLink(item:p,preview:SharePreview(p.name))
                    Button(library.isFavorite(p) ? "Unfavorite" : "Favorite") { library.toggle(p) }
                    Button("Done") { detail = nil }.keyboardShortcut(.cancelAction)
                }.padding()
            }.frame(minWidth:750,minHeight:530)
        }
    }
}
