// Podobné fotky
// Číslo verze je v souboru VERSION (build.sh z něj vygeneruje Version.swift s konstantou appVersion).
// Najde skupiny podobných fotek ve složce, nechá vás v každé vybrat, které ponechat,
// a ostatní buď rovnou přesune do Koše, nebo je jen označí ke smazání.
// Překlad: build.sh (macOS 13+, Xcode Command Line Tools). Vydání na GitHub: release.sh.
//
// Pozn.: kód záměrně nepoužívá @State ani @AppStorage – s Command Line Tools
// (bez plného Xcode) chybí modul maker SwiftUI a překlad by selhal.

import SwiftUI
import AppKit
import Vision
import Accelerate
import ImageIO
import CoreImage
import UniformTypeIdentifiers

// MARK: - Nastavení

enum CompareMode: String, CaseIterable, Identifiable {
    case subject, whole
    var id: Self { self }
    var title: String { self == .subject ? "Hlavní motiv" : "Celou fotku" }
    var explanation: String {
        switch self {
        case .subject:
            return "Porovná hlavní motiv a jeho natočení, pozadí téměř nehraje roli. Analýza je pomalejší."
        case .whole:
            return "Porovná celou fotku včetně pozadí. Nejrychlejší, hodí se na série a duplicity."
        }
    }
}

enum ActionMode: String, CaseIterable, Identifiable {
    case mark, trash
    var id: Self { self }
    var title: String {
        switch self {
        case .mark: return "Jen označit, smazat až po potvrzení"
        case .trash: return "Hned přesunout do Koše"
        }
    }
}

enum Prefs {
    static let compareMode = "compareMode"
    static let actionMode = "actionMode"
    static let sensitivity = "sensitivityPercentV2"
    static let recursive = "recursive"
}

/// Citlivost 0–100 % → maximální vzdálenost dvou fotek, aby patřily do jedné skupiny.
/// 0 % = i volně podobné fotky, 100 % = jen téměř stejné.
enum Sensitivity {
    static let minDistance = 0.10
    static let maxDistance = 0.80
    static func threshold(percent: Double) -> Float {
        let p = min(max(percent, 0), 100) / 100
        return Float(maxDistance - (maxDistance - minDistance) * p)
    }
}

// MARK: - Formáty souborů

/// Z dvojic se stejným názvem (IMG_1.HEIC + IMG_1.DNG + IMG_1.MOV) se zobrazí jeden soubor
/// podle tohoto pořadí, ostatní jsou „přílohy“ a mažou se s ním.
let primaryOrder = ["heic", "heif", "jpg", "jpeg", "png", "tif", "tiff", "webp", "gif", "bmp",
                    "dng", "cr2", "cr3", "nef", "arw", "raf", "orf", "rw2", "srw", "pef"]
let imageExts = Set(primaryOrder)
let companionExts: Set<String> = imageExts.union(["mov", "mp4", "aae", "xmp"])

// MARK: - Datové typy

struct ScanEntry {
    let primary: URL
    let companions: [URL]
}

struct PhotoItem: Identifiable {
    let id: Int
    let url: URL
    let companions: [URL]
    let bytes: Int64
    let width: Int
    let height: Int
    let date: Date
    let sharpness: Float

    var pixels: Int { width * height }
    var allFiles: [URL] { [url] + companions }
    var companionLabel: String {
        companions.map { $0.pathExtension.uppercased() }.joined(separator: " + ")
    }
}

struct FileMove {
    let original: URL
    let inTrash: URL
}

enum UndoAction {
    /// Vyřešená skupina. `removed` = fotky označené nebo přesunuté do Koše.
    case resolve(group: [Int], groupIndex: Int, kept: [Int], removed: [Int], moves: [FileMove], trashed: Bool)
    /// Hromadné smazání označených fotek.
    case deleteMarked(ids: [Int], moves: [FileMove])
    /// Zrušení označení jedné fotky.
    case unmark(id: Int)
}

struct Stats {
    var photos = 0
    var files = 0
    var bytes: Int64 = 0
}

final class CancelToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
}

// MARK: - Procházení složky

enum FolderScanner {
    static func collect(folder: URL, recursive: Bool) -> [ScanEntry] {
        var options: FileManager.DirectoryEnumerationOptions = [.skipsHiddenFiles, .skipsPackageDescendants]
        if !recursive { options.insert(.skipsSubdirectoryDescendants) }
        guard let enumerator = FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: [.isRegularFileKey], options: options) else { return [] }

        var byStem: [String: [URL]] = [:]
        for case let url as URL in enumerator {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
            let ext = url.pathExtension.lowercased()
            guard companionExts.contains(ext) else { continue }
            let key = url.deletingPathExtension().path.lowercased()
            byStem[key, default: []].append(url)
        }

        var result: [ScanEntry] = []
        for (_, urls) in byStem {
            let images = urls.filter { imageExts.contains($0.pathExtension.lowercased()) }
            guard let primary = images.min(by: { rank($0) < rank($1) }) else { continue }
            let others = urls.filter { $0 != primary }.sorted { $0.lastPathComponent < $1.lastPathComponent }
            result.append(ScanEntry(primary: primary, companions: others))
        }
        return result.sorted { $0.primary.path < $1.primary.path }
    }

    private static func rank(_ url: URL) -> Int {
        primaryOrder.firstIndex(of: url.pathExtension.lowercased()) ?? 999
    }
}

// MARK: - Práce s obrázky

enum ImageTools {
    static func thumbnail(_ url: URL, maxPixel: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    static let exifDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return f
    }()

    /// Rozměry (po otočení podle EXIF) a datum pořízení.
    static func info(_ url: URL) -> (width: Int, height: Int, date: Date?) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any]
        else { return (0, 0, nil) }
        var w = props[kCGImagePropertyPixelWidth as String] as? Int ?? 0
        var h = props[kCGImagePropertyPixelHeight as String] as? Int ?? 0
        if let o = props[kCGImagePropertyOrientation as String] as? Int, o >= 5 { swap(&w, &h) }
        var date: Date?
        if let exif = props[kCGImagePropertyExifDictionary as String] as? [String: Any],
           let s = exif[kCGImagePropertyExifDateTimeOriginal as String] as? String {
            date = exifDateFormatter.date(from: s)
        }
        return (w, h, date)
    }

    /// Vektor vzhledu z frameworku Vision, normalizovaný na délku 1.
    static func featureVector(_ image: CGImage,
                              crop: VNImageCropAndScaleOption = .scaleFill) -> [Float]? {
        let request = VNGenerateImageFeaturePrintRequest()
        if #available(macOS 14.0, *) {
            request.revision = VNGenerateImageFeaturePrintRequestRevision2
        }
        request.imageCropAndScaleOption = crop
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do { try handler.perform([request]) } catch { return nil }
        guard let observation = request.results?.first else { return nil }

        var vector: [Float]
        switch observation.elementType {
        case .float:
            vector = [Float](repeating: 0, count: observation.elementCount)
            _ = vector.withUnsafeMutableBytes { observation.data.copyBytes(to: $0) }
        case .double:
            var d = [Double](repeating: 0, count: observation.elementCount)
            _ = d.withUnsafeMutableBytes { observation.data.copyBytes(to: $0) }
            vector = d.map { Float($0) }
        default:
            return nil
        }
        let norm = sqrt(vDSP.sumOfSquares(vector))
        guard norm > 0, norm.isFinite else { return nil }
        return vDSP.multiply(1 / norm, vector)
    }

    /// Ostrost = rozptyl Laplaceova filtru na zmenšenině ve stupních šedi.
    /// Hodnoty jsou smysluplné jen pro porovnání podobných fotek mezi sebou.
    static func sharpness(_ image: CGImage) -> Float {
        let side = 384
        let scale = Double(side) / Double(max(image.width, image.height))
        let w = max(3, Int(Double(image.width) * min(scale, 1)))
        let h = max(3, Int(Double(image.height) * min(scale, 1)))
        var pixels = [UInt8](repeating: 0, count: w * h)
        let drawn: Bool = pixels.withUnsafeMutableBytes { buffer in
            guard let ctx = CGContext(data: buffer.baseAddress, width: w, height: h,
                                      bitsPerComponent: 8, bytesPerRow: w,
                                      space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return 0 }
        var sum = 0.0, sumSq = 0.0
        var count = 0
        for y in 1..<(h - 1) {
            for x in 1..<(w - 1) {
                let i = y * w + x
                let l = 4 * Int(pixels[i]) - Int(pixels[i - 1]) - Int(pixels[i + 1])
                      - Int(pixels[i - w]) - Int(pixels[i + w])
                let d = Double(l)
                sum += d
                sumSq += d * d
                count += 1
            }
        }
        guard count > 0 else { return 0 }
        let mean = sum / Double(count)
        return Float(sumSq / Double(count) - mean * mean)
    }
}

/// Vystřihne hlavní motiv: nejdřív „zvednutí objektu“ (macOS 14+),
/// když se nepovede, ořízne na nejvýraznější oblast fotky.
enum SubjectExtractor {
    static let ciContext = CIContext(options: [.cacheIntermediates: false])

    static func subjectImage(_ image: CGImage) -> CGImage? {
        if #available(macOS 14.0, *), let lifted = liftedSubject(image) { return lifted }
        return salientCrop(image)
    }

    @available(macOS 14.0, *)
    static func liftedSubject(_ image: CGImage) -> CGImage? {
        let request = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do { try handler.perform([request]) } catch { return nil }
        guard let observation = request.results?.first,
              !observation.allInstances.isEmpty,
              let buffer = try? observation.generateMaskedImage(
                  ofInstances: observation.allInstances, from: handler, croppedToInstancesExtent: true)
        else { return nil }
        let subject = CIImage(cvPixelBuffer: buffer)
        let extent = subject.extent
        // Příliš malý motiv (pod 2 % plochy) bereme jako nespolehlivý.
        guard extent.width * extent.height >= 0.02 * CGFloat(image.width * image.height) else { return nil }
        let gray = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5)).cropped(to: extent)
        return ciContext.createCGImage(subject.composited(over: gray), from: extent)
    }

    static func salientCrop(_ image: CGImage) -> CGImage? {
        let request = VNGenerateObjectnessBasedSaliencyImageRequest()
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do { try handler.perform([request]) } catch { return nil }
        guard let observation = request.results?.first,
              let objects = observation.salientObjects, let first = objects.first else { return nil }
        var box = first.boundingBox
        for object in objects.dropFirst() { box = box.union(object.boundingBox) }
        let w = CGFloat(image.width), h = CGFloat(image.height)
        let rect = CGRect(x: box.minX * w, y: (1 - box.maxY) * h,
                          width: box.width * w, height: box.height * h).integral
        guard rect.width >= 16, rect.height >= 16 else { return nil }
        return image.cropping(to: rect)
    }
}

/// Mezipaměť náhledů pro zobrazení.
enum ThumbnailLoader {
    static let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 400
        return c
    }()

    static func load(_ url: URL, size: Int) async -> NSImage? {
        let key = "\(url.path)#\(size)" as NSString
        if let cached = cache.object(forKey: key) { return cached }
        let image: NSImage? = await Task.detached(priority: .userInitiated) {
            guard let cg = ImageTools.thumbnail(url, maxPixel: size) else { return nil }
            return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        }.value
        if let image { cache.setObject(image, forKey: key) }
        return image
    }
}

// MARK: - Analýza a seskupení

struct AnalyzedEntry {
    let entry: ScanEntry
    let bytes: Int64
    let width: Int
    let height: Int
    let date: Date
    let sharpness: Float
    let vector: [Float]
}

enum Analyzer {
    /// Výsledek má stejné pořadí jako `entries`; nil = fotku se nepodařilo načíst.
    static func analyze(_ entries: [ScanEntry], mode: CompareMode, cancel: CancelToken,
                        progress: @escaping (Int) -> Void) -> [AnalyzedEntry?] {
        var results = [AnalyzedEntry?](repeating: nil, count: entries.count)
        let lock = NSLock()
        var done = 0
        DispatchQueue.concurrentPerform(iterations: entries.count) { i in
            if cancel.isCancelled { return }
            let result: AnalyzedEntry? = autoreleasepool {
                analyzeOne(entries[i], mode: mode)
            }
            lock.lock()
            results[i] = result
            done += 1
            let current = done
            lock.unlock()
            if current % 10 == 0 || current == entries.count { progress(current) }
        }
        return results
    }

    private static func analyzeOne(_ entry: ScanEntry, mode: CompareMode) -> AnalyzedEntry? {
        guard let thumb = ImageTools.thumbnail(entry.primary, maxPixel: mode == .subject ? 768 : 512),
              let whole = ImageTools.featureVector(thumb) else { return nil }
        var vector = whole
        if mode == .subject {
            // 80 % váhy má vystřižený motiv, 20 % celá fotka (pojistka, když se motiv nepovede najít).
            let subjectImage = SubjectExtractor.subjectImage(thumb) ?? thumb
            guard let subject = ImageTools.featureVector(subjectImage, crop: .scaleFit),
                  subject.count == whole.count else { return nil }
            vector = vDSP.multiply(Float(0.8).squareRoot(), subject)
                   + vDSP.multiply(Float(0.2).squareRoot(), whole)
        }
        let info = ImageTools.info(entry.primary)
        var bytes: Int64 = 0
        var fileDate: Date?
        for url in [entry.primary] + entry.companions {
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .creationDateKey, .contentModificationDateKey])
            bytes += Int64(values?.fileSize ?? 0)
            if url == entry.primary { fileDate = values?.creationDate ?? values?.contentModificationDate }
        }
        return AnalyzedEntry(entry: entry, bytes: bytes,
                             width: info.width > 0 ? info.width : thumb.width,
                             height: info.height > 0 ? info.height : thumb.height,
                             date: info.date ?? fileDate ?? Date.distantPast,
                             sharpness: ImageTools.sharpness(thumb),
                             vector: vector)
    }
}

enum Grouper {
    /// `vectors`: n × dim (po řádcích), normalizované. Vrací skupiny (≥ 2 fotky),
    /// ve kterých jsou fotky spojené řetězcem dvojic se vzdáleností pod prahem.
    static func groups(vectors: [Float], n: Int, dim: Int, threshold: Float) -> [[Int]] {
        guard n > 1, dim > 0, vectors.count == n * dim else { return [] }
        var parent = Array(0..<n)
        func find(_ x: Int) -> Int {
            var x = x
            while parent[x] != x { parent[x] = parent[parent[x]]; x = parent[x] }
            return x
        }
        func union(_ a: Int, _ b: Int) {
            let ra = find(a), rb = find(b)
            if ra != rb { parent[rb] = ra }
        }

        // Pro jednotkové vektory platí: vzdálenost² = 2 − 2 · skalární součin.
        let minDot = 1 - threshold * threshold / 2

        var transposed = [Float](repeating: 0, count: dim * n)
        vDSP_mtrans(vectors, 1, &transposed, 1, vDSP_Length(dim), vDSP_Length(n))

        let blockRows = 256
        var block = [Float](repeating: 0, count: blockRows * n)
        var start = 0
        while start < n {
            let m = min(blockRows, n - start)
            vectors.withUnsafeBufferPointer { v in
                transposed.withUnsafeBufferPointer { t in
                    block.withUnsafeMutableBufferPointer { c in
                        vDSP_mmul(v.baseAddress! + start * dim, 1, t.baseAddress!, 1, c.baseAddress!, 1,
                                  vDSP_Length(m), vDSP_Length(n), vDSP_Length(dim))
                    }
                }
            }
            block.withUnsafeBufferPointer { c in
                for r in 0..<m {
                    let i = start + r
                    let row = r * n
                    var j = i + 1
                    while j < n {
                        if c[row + j] >= minDot { union(i, j) }
                        j += 1
                    }
                }
            }
            start += m
        }

        var buckets: [Int: [Int]] = [:]
        for i in 0..<n { buckets[find(i), default: []].append(i) }
        return buckets.values.filter { $0.count >= 2 }
    }
}

// MARK: - Stav aplikace

@MainActor
final class AppModel: ObservableObject {
    enum Phase { case start, analyzing, review }

    // Průběh
    @Published var phase: Phase = .start
    @Published var progress: Double = 0
    @Published var processed = 0
    @Published var totalToProcess = 0
    @Published var statusText = ""

    // Nastavení (ukládají se)
    @Published var compareMode: CompareMode =
        CompareMode(rawValue: UserDefaults.standard.string(forKey: Prefs.compareMode) ?? "") ?? .subject {
        didSet { UserDefaults.standard.set(compareMode.rawValue, forKey: Prefs.compareMode) }
    }
    @Published var actionMode: ActionMode =
        ActionMode(rawValue: UserDefaults.standard.string(forKey: Prefs.actionMode) ?? "") ?? .mark {
        didSet { UserDefaults.standard.set(actionMode.rawValue, forKey: Prefs.actionMode) }
    }
    @Published var sensitivity: Double =
        (UserDefaults.standard.object(forKey: Prefs.sensitivity) as? Double) ?? 65 {
        didSet { UserDefaults.standard.set(sensitivity, forKey: Prefs.sensitivity) }
    }
    @Published var recursive: Bool =
        (UserDefaults.standard.object(forKey: Prefs.recursive) as? Bool) ?? true {
        didSet { UserDefaults.standard.set(recursive, forKey: Prefs.recursive) }
    }

    // Data
    @Published private(set) var photos: [PhotoItem] = []
    @Published private(set) var groups: [[Int]] = []
    @Published private(set) var groupIndex = 0
    @Published var keep: Set<Int> = []
    @Published private(set) var marked: Set<Int> = []
    @Published private(set) var trashed: Set<Int> = []
    @Published private(set) var undoStack: [UndoAction] = []
    @Published private(set) var regrouping = false

    // Dialogy
    @Published var errorMessage: String?
    @Published var preview: PhotoItem?
    @Published var showDeleteMarkedConfirm = false
    @Published var showDeleteMarkedConfirmInSheet = false
    @Published var showMarkedSheet = false
    @Published var pendingFolder: URL?
    @Published var isDropTargeted = false

    private(set) var folder: URL?
    private var vectors: [Float] = []
    private var dim = 0
    private var reviewed: Set<Int> = []
    private var analysisToken = UUID()
    private var regroupToken = UUID()
    private var cancelToken: CancelToken?
    private var isRecomputing = false
    private var modeBeforeRecompute: CompareMode = .subject

    var currentGroup: [Int]? { groupIndex < groups.count ? groups[groupIndex] : nil }

    // MARK: Statistika

    func stats(_ ids: Set<Int>) -> Stats {
        ids.reduce(into: Stats()) { s, id in
            let p = photos[id]
            s.photos += 1
            s.files += p.allFiles.count
            s.bytes += p.bytes
        }
    }
    var markedStats: Stats { stats(marked) }
    var trashedStats: Stats { stats(trashed) }
    var resolvedCount: Int {
        undoStack.reduce(0) { count, action in
            if case .resolve = action { return count + 1 }
            return count
        }
    }

    // MARK: Výběr složky

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Vybrat"
        panel.message = "Vyberte složku s fotkami"
        if panel.runModal() == .OK, let url = panel.url { openFolder(url) }
    }

    /// Když jsou nějaké fotky označené, nejdřív se zeptá, co s nimi.
    func openFolder(_ url: URL) {
        if marked.isEmpty { analyze(folder: url) } else { pendingFolder = url }
    }

    /// Přetažená položka: složka se otevře, u souboru se otevře složka, ve které leží.
    func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }) else { return false }
        _ = provider.loadObject(ofClass: URL.self) { url, _ in
            guard let url else { return }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { return }
            let folder = isDir.boolValue ? url : url.deletingLastPathComponent()
            Task { @MainActor in self.openFolder(folder) }
        }
        return true
    }

    func openPendingFolder(deleteMarkedFirst: Bool) {
        guard let url = pendingFolder else { return }
        pendingFolder = nil
        if deleteMarkedFirst { deleteMarked() }
        analyze(folder: url)
    }

    // MARK: Analýza

    func analyze(folder: URL) {
        cancelToken?.cancel()
        let token = UUID()
        analysisToken = token
        regroupToken = UUID()
        let cancel = CancelToken()
        cancelToken = cancel
        isRecomputing = false

        self.folder = folder
        phase = .analyzing
        progress = 0; processed = 0; totalToProcess = 0
        statusText = "Hledám fotky…"
        photos = []; groups = []; groupIndex = 0; keep = []
        marked = []; trashed = []; reviewed = []; undoStack = []
        vectors = []; dim = 0
        regrouping = false
        let recursive = self.recursive
        let mode = self.compareMode

        Task.detached(priority: .userInitiated) {
            let entries = FolderScanner.collect(folder: folder, recursive: recursive)
            let total = entries.count
            await self.analysisStarted(total: total, token: token)

            let results = Analyzer.analyze(entries, mode: mode, cancel: cancel) { done in
                Task { @MainActor in self.analysisProgress(done, total: total, token: token) }
            }
            if cancel.isCancelled { return }

            let analyzed = results.compactMap { $0 }
            let dim = analyzed.first?.vector.count ?? 0
            var photosTmp: [PhotoItem] = []
            var flatTmp: [Float] = []
            flatTmp.reserveCapacity(analyzed.count * dim)
            for a in analyzed where a.vector.count == dim {
                photosTmp.append(PhotoItem(id: photosTmp.count, url: a.entry.primary,
                                           companions: a.entry.companions, bytes: a.bytes,
                                           width: a.width, height: a.height, date: a.date,
                                           sharpness: a.sharpness))
                flatTmp.append(contentsOf: a.vector)
            }
            let photos = photosTmp
            let flat = flatTmp
            await self.analysisFinished(photos: photos, vectors: flat, dim: dim, token: token)
        }
    }

    private func analysisStarted(total: Int, token: UUID) {
        guard token == analysisToken else { return }
        totalToProcess = total
        statusText = "Analyzuji \(Format.photos(total))…"
    }

    private func analysisProgress(_ done: Int, total: Int, token: UUID) {
        guard token == analysisToken else { return }
        processed = done
        totalToProcess = total
        progress = Double(done) / Double(max(total, 1))
    }

    private func analysisFinished(photos: [PhotoItem], vectors: [Float], dim: Int, token: UUID) {
        guard token == analysisToken else { return }
        self.photos = photos
        self.vectors = vectors
        self.dim = dim
        statusText = "Seskupuji podobné fotky…"
        regroup()
    }

    /// Změna režimu porovnání: přepočítá vektory, ale zachová označení, smazané fotky i historii Zpět.
    func setCompareMode(_ newMode: CompareMode) {
        guard newMode != compareMode else { return }
        let old = compareMode
        compareMode = newMode
        switch phase {
        case .start:
            return
        case .analyzing:
            // Běžící analýzu spustíme znovu v novém režimu.
            if isRecomputing { recomputeVectors(previousMode: modeBeforeRecompute) }
            else if let folder { analyze(folder: folder) }
        case .review:
            guard !photos.isEmpty else { return }
            recomputeVectors(previousMode: old)
        }
    }

    private func recomputeVectors(previousMode: CompareMode) {
        cancelToken?.cancel()
        let token = UUID()
        analysisToken = token
        regroupToken = UUID()
        let cancel = CancelToken()
        cancelToken = cancel
        isRecomputing = true
        modeBeforeRecompute = previousMode

        phase = .analyzing
        progress = 0; processed = 0; totalToProcess = photos.count
        statusText = "Znovu analyzuji – režim \(compareMode.title)…"
        let entries = photos.map { ScanEntry(primary: $0.url, companions: $0.companions) }
        let mode = compareMode
        let total = entries.count

        Task.detached(priority: .userInitiated) {
            let results = Analyzer.analyze(entries, mode: mode, cancel: cancel) { done in
                Task { @MainActor in self.analysisProgress(done, total: total, token: token) }
            }
            if cancel.isCancelled { return }
            let dim = results.compactMap { $0 }.first?.vector.count ?? 0
            var flatTmp: [Float] = []
            flatTmp.reserveCapacity(total * dim)
            for r in results {
                // Fotky, které už jsou v Koši, dostanou nulový vektor → s ničím se nespojí.
                if let v = r?.vector, v.count == dim { flatTmp.append(contentsOf: v) }
                else { flatTmp.append(contentsOf: [Float](repeating: 0, count: dim)) }
            }
            let flat = flatTmp
            await self.recomputeFinished(vectors: flat, dim: dim, token: token)
        }
    }

    private func recomputeFinished(vectors: [Float], dim: Int, token: UUID) {
        guard token == analysisToken else { return }
        isRecomputing = false
        guard dim > 0 else {
            compareMode = modeBeforeRecompute
            phase = .review
            errorMessage = "Fotky se nepodařilo znovu analyzovat."
            return
        }
        self.vectors = vectors
        self.dim = dim
        regroup()
    }

    func cancelAnalysis() {
        cancelToken?.cancel()
        analysisToken = UUID()
        regroupToken = UUID()
        regrouping = false
        if isRecomputing {
            isRecomputing = false
            compareMode = modeBeforeRecompute
            phase = .review
        } else {
            phase = .start
        }
    }

    // MARK: Seskupení

    func regroupIfLoaded() {
        if phase == .review { regroup() }
    }

    func regroup() {
        let token = UUID()
        regroupToken = token
        regrouping = true
        let vectors = self.vectors, n = photos.count, dim = self.dim
        let threshold = Sensitivity.threshold(percent: sensitivity)
        let excluded = trashed.union(marked)
        let reviewed = self.reviewed
        let dates = photos.map(\.date)

        Task.detached(priority: .userInitiated) {
            var computed = Grouper.groups(vectors: vectors, n: n, dim: dim, threshold: threshold)
            computed = computed
                .map { group in group.filter { id in !excluded.contains(id) } }
                .filter { group in group.count >= 2 && !group.allSatisfy { id in reviewed.contains(id) } }
                .map { group in group.sorted { a, b in dates[a] < dates[b] } }
            // Nejdřív skupiny s nejvíce fotkami, při shodě podle data.
            computed.sort { a, b in a.count != b.count ? a.count > b.count : dates[a[0]] < dates[b[0]] }
            let result = computed
            await self.regroupFinished(result, token: token)
        }
    }

    private func regroupFinished(_ result: [[Int]], token: UUID) {
        guard token == regroupToken else { return }
        groups = result
        groupIndex = 0
        regrouping = false
        phase = .review
        resetKeep()
    }

    // MARK: Výběr ve skupině

    /// Předvybere nejostřejší fotku z těch, které mají aspoň 90 % nejvyššího rozlišení ve skupině.
    func resetKeep() {
        guard let group = currentGroup else { keep = []; return }
        let maxPixels = group.map { photos[$0].pixels }.max() ?? 0
        let candidates = group.filter { Double(photos[$0].pixels) >= 0.9 * Double(maxPixels) }
        let best = candidates.max { a, b in
            let pa = photos[a], pb = photos[b]
            return pa.sharpness != pb.sharpness ? pa.sharpness < pb.sharpness : pa.bytes < pb.bytes
        }
        keep = best.map { [$0] } ?? []
        prefetchNext()
    }

    func keepOnly(_ id: Int) { keep = [id] }

    func keepOnly(position: Int) {
        guard let group = currentGroup, position < group.count else { return }
        keep = [group[position]]
    }

    func toggle(_ id: Int) {
        if keep.contains(id) { keep.remove(id) } else { keep.insert(id) }
    }

    func keepAll() {
        if let group = currentGroup { keep = Set(group) }
    }

    var removeCount: Int { currentGroup?.filter { !keep.contains($0) }.count ?? 0 }
    var removeBytes: Int64 {
        currentGroup?.filter { !keep.contains($0) }.reduce(0) { $0 + photos[$1].bytes } ?? 0
    }

    // MARK: Navigace

    func next() {
        guard groupIndex < groups.count else { return }
        groupIndex += 1
        resetKeep()
    }

    func previous() {
        guard groupIndex > 0 else { return }
        groupIndex -= 1
        resetKeep()
    }

    func restartSkipped() {
        groupIndex = 0
        resetKeep()
    }

    // MARK: Akce

    /// Potvrdí výběr v aktuální skupině – podle nastavení fotky označí, nebo přesune do Koše.
    func resolveCurrent() {
        guard let group = currentGroup else { return }
        let index = groupIndex
        let kept = group.filter { keep.contains($0) }
        let toRemove = group.filter { !keep.contains($0) }
        var removed = toRemove
        var moves: [FileMove] = []
        let trashNow = actionMode == .trash

        if trashNow && !toRemove.isEmpty {
            let r = moveToTrash(toRemove)
            removed = r.done
            moves = r.moves
            trashed.formUnion(r.done)
            report(r.failed, "Tyto soubory se nepodařilo přesunout do Koše:")
        } else {
            marked.formUnion(toRemove)
        }

        reviewed.formUnion(kept)
        undoStack.append(.resolve(group: group, groupIndex: index, kept: kept,
                                  removed: removed, moves: moves, trashed: trashNow))
        groups.remove(at: index)
        resetKeep()
    }

    /// Přesune všechny označené fotky do Koše.
    func deleteMarked() {
        let ids = marked.sorted()
        guard !ids.isEmpty else { return }
        let r = moveToTrash(ids)
        trashed.formUnion(r.done)
        marked.subtract(r.done)
        if !r.done.isEmpty {
            undoStack.append(.deleteMarked(ids: r.done, moves: r.moves))
        }
        report(r.failed, "Tyto soubory se nepodařilo přesunout do Koše:")
        if marked.isEmpty { showMarkedSheet = false }
    }

    func unmark(_ id: Int) {
        guard marked.contains(id) else { return }
        marked.remove(id)
        undoStack.append(.unmark(id: id))
    }

    /// Vrátí poslední krok – i obnovení souborů z Koše. Počet kroků není omezen.
    func undo() {
        guard let action = undoStack.popLast() else { return }
        switch action {
        case let .resolve(group, index, kept, removed, moves, wasTrashed):
            if wasTrashed {
                report(restore(moves), "Tyto soubory se nepodařilo vrátit z Koše:")
                trashed.subtract(removed)
            } else {
                marked.subtract(removed)
            }
            reviewed.subtract(kept)
            reinsert(group, at: index, keep: Set(kept))

        case let .deleteMarked(ids, moves):
            report(restore(moves), "Tyto soubory se nepodařilo vrátit z Koše:")
            trashed.subtract(ids)
            marked.formUnion(ids)

        case let .unmark(id):
            marked.insert(id)
        }
    }

    private func reinsert(_ group: [Int], at index: Int, keep kept: Set<Int>) {
        let members = Set(group)
        // Mezitím mohlo proběhnout nové seskupení – ať fotka není ve dvou skupinách.
        groups = groups
            .map { g in g.filter { !members.contains($0) } }
            .filter { $0.count >= 2 }
        let i = min(index, groups.count)
        groups.insert(group, at: i)
        groupIndex = i
        keep = kept
        if phase != .review { phase = .review }
    }

    // MARK: Soubory

    private func moveToTrash(_ ids: [Int]) -> (done: [Int], moves: [FileMove], failed: [String]) {
        let fm = FileManager.default
        var done: [Int] = []
        var moves: [FileMove] = []
        var failed: [String] = []
        for id in ids {
            for url in photos[id].allFiles {
                guard fm.fileExists(atPath: url.path) else { continue }
                var resulting: NSURL?
                do {
                    try fm.trashItem(at: url, resultingItemURL: &resulting)
                    if let r = resulting as URL? { moves.append(FileMove(original: url, inTrash: r)) }
                } catch {
                    failed.append(url.lastPathComponent)
                }
            }
            if !fm.fileExists(atPath: photos[id].url.path) { done.append(id) }
        }
        return (done, moves, failed)
    }

    private func restore(_ moves: [FileMove]) -> [String] {
        let fm = FileManager.default
        var failed: [String] = []
        for move in moves.reversed() {
            if fm.fileExists(atPath: move.original.path) {
                failed.append("\(move.original.lastPathComponent) (na původním místě už soubor je)")
                continue
            }
            guard fm.fileExists(atPath: move.inTrash.path) else {
                failed.append("\(move.original.lastPathComponent) (v Koši už není)")
                continue
            }
            do {
                try fm.createDirectory(at: move.original.deletingLastPathComponent(),
                                       withIntermediateDirectories: true)
                try fm.moveItem(at: move.inTrash, to: move.original)
            } catch {
                failed.append(move.original.lastPathComponent)
            }
        }
        return failed
    }

    private func report(_ failed: [String], _ title: String) {
        guard !failed.isEmpty else { return }
        errorMessage = title + "\n" + failed.prefix(20).joined(separator: "\n")
            + (failed.count > 20 ? "\n… a další (\(failed.count - 20))" : "")
    }

    private func prefetchNext() {
        guard groupIndex + 1 < groups.count else { return }
        let urls = groups[groupIndex + 1].map { photos[$0].url }
        Task {
            for url in urls { _ = await ThumbnailLoader.load(url, size: 700) }
        }
    }
}

// MARK: - Aktualizace z GitHubu

let updateRepository = "Luboshort/PodobneFotky"

struct ReleaseInfo {
    let version: String
    let notes: String
    let assetURL: URL
    let assetSize: Int64
}

private struct GitHubRelease: Decodable {
    let tag_name: String
    let body: String?
    let assets: [GitHubAsset]
}

private struct GitHubAsset: Decodable {
    let name: String
    let browser_download_url: String
    let size: Int
}

enum UpdateError: LocalizedError {
    case http(Int), noAsset, notBundle, notWritable(String), unzip, noApp, badResponse

    var errorDescription: String? {
        switch self {
        case .http(let code): return "GitHub odpověděl chybou \(code)."
        case .noAsset: return "Vydání na GitHubu neobsahuje soubor .zip s aplikací."
        case .notBundle: return "Aplikace neběží jako balíček .app, nejde ji aktualizovat."
        case .notWritable(let path): return "Do složky \(path) nejde zapisovat. Přesuňte aplikaci např. do Aplikací."
        case .unzip: return "Stažený soubor se nepodařilo rozbalit."
        case .noApp: return "Ve staženém souboru není aplikace."
        case .badResponse: return "Stahování se nezdařilo."
        }
    }
}

enum VersionCompare {
    static func clean(_ v: String) -> String {
        var s = v.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("v") || s.hasPrefix("V") { s.removeFirst() }
        return s
    }

    static func parts(_ v: String) -> [Int] {
        clean(v).split(separator: ".").map { part in
            Int(String(part.prefix(while: { ch in ch.isNumber }))) ?? 0
        }
    }

    static func isNewer(_ a: String, than b: String) -> Bool {
        let pa = parts(a), pb = parts(b)
        for i in 0..<max(pa.count, pb.count) {
            let x = i < pa.count ? pa[i] : 0
            let y = i < pb.count ? pb[i] : 0
            if x != y { return x > y }
        }
        return false
    }
}

final class DownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let expected: Int64
    private let onProgress: (Double) -> Void
    var continuation: CheckedContinuation<URL, Error>?

    init(expected: Int64, onProgress: @escaping (Double) -> Void) {
        self.expected = expected
        self.onProgress = onProgress
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        let total = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : expected
        guard total > 0 else { return }
        onProgress(min(Double(totalBytesWritten) / Double(total), 1))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            continuation?.resume(throwing: UpdateError.http(status))
            continuation = nil
            return
        }
        // Soubor je potřeba přesunout ještě uvnitř této metody, jinak ho systém smaže.
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("PodobneFotky-\(UUID().uuidString).zip")
        do {
            try FileManager.default.moveItem(at: location, to: dest)
            continuation?.resume(returning: dest)
        } catch {
            continuation?.resume(throwing: error)
        }
        continuation = nil
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let continuation else { return }
        continuation.resume(throwing: error ?? UpdateError.badResponse)
        self.continuation = nil
    }
}

@MainActor
final class Updater: ObservableObject {
    @Published var available: ReleaseInfo?
    @Published var showUpdateAlert = false
    @Published var isDownloading = false
    @Published var progress: Double = 0
    @Published var statusText = ""
    @Published var message: String?

    private var checkedOnLaunch = false
    private var downloadTask: URLSessionDownloadTask?
    private var cancelled = false

    /// Volá se po spuštění – zkontroluje jen jednou.
    func checkOnLaunch() {
        guard !checkedOnLaunch else { return }
        checkedOnLaunch = true
        check(manual: false)
    }

    /// `manual`: hlásit i „máte nejnovější verzi“ a chyby.
    func check(manual: Bool) {
        Task {
            do {
                guard let info = try await Updater.fetchLatest() else {
                    if manual { message = "Na GitHubu zatím není žádné vydání." }
                    return
                }
                if VersionCompare.isNewer(info.version, than: appVersion) {
                    available = info
                    showUpdateAlert = true
                } else if manual {
                    message = "Máte nejnovější verzi \(appVersion)."
                }
            } catch {
                if manual { message = "Nepodařilo se zjistit aktualizace: \(error.localizedDescription)" }
            }
        }
    }

    nonisolated static func fetchLatest() async throws -> ReleaseInfo? {
        guard let url = URL(string: "https://api.github.com/repos/\(updateRepository)/releases/latest") else { return nil }
        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("PodobneFotky/\(appVersion)", forHTTPHeaderField: "User-Agent")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 15
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 404 { return nil }              // zatím žádné vydání
        guard (200..<300).contains(status) else { throw UpdateError.http(status) }
        let release = try JSONDecoder().decode(GitHubRelease.self, from: data)
        guard let asset = release.assets.first(where: { $0.name.lowercased().hasSuffix(".zip") }),
              let assetURL = URL(string: asset.browser_download_url) else { throw UpdateError.noAsset }
        return ReleaseInfo(version: VersionCompare.clean(release.tag_name),
                           notes: release.body ?? "",
                           assetURL: assetURL,
                           assetSize: Int64(asset.size))
    }

    func installAvailable() {
        guard let info = available else { return }
        showUpdateAlert = false
        cancelled = false
        progress = 0
        statusText = "Stahuji verzi \(info.version)…"
        isDownloading = true
        Task {
            do {
                let zip = try await download(info)
                if cancelled { return }
                statusText = "Instaluji a restartuji…"
                progress = 1
                try Updater.installAndRelaunch(zip: zip)
            } catch {
                isDownloading = false
                if !cancelled { message = "Aktualizace se nezdařila: \(error.localizedDescription)" }
            }
        }
    }

    func cancelDownload() {
        cancelled = true
        downloadTask?.cancel()
        isDownloading = false
    }

    private func download(_ info: ReleaseInfo) async throws -> URL {
        let delegate = DownloadDelegate(expected: info.assetSize) { p in
            Task { @MainActor in self.progress = p }
        }
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.downloadTask(with: info.assetURL)
        downloadTask = task
        return try await withCheckedThrowingContinuation { continuation in
            delegate.continuation = continuation
            task.resume()
        }
    }

    /// Rozbalí novou verzi, spustí pomocný skript, který po ukončení aplikace vymění
    /// balíček .app (starý si nechá jako zálohu, dokud se výměna nepovede) a znovu ji otevře.
    static func installAndRelaunch(zip: URL) throws {
        let fm = FileManager.default
        let current = Bundle.main.bundleURL
        guard current.pathExtension == "app" else { throw UpdateError.notBundle }
        let parent = current.deletingLastPathComponent()
        guard fm.isWritableFile(atPath: parent.path),
              fm.isWritableFile(atPath: current.path) else { throw UpdateError.notWritable(parent.path) }

        let work = fm.temporaryDirectory.appendingPathComponent("PodobneFotky-update-\(UUID().uuidString)")
        try fm.createDirectory(at: work, withIntermediateDirectories: true)

        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        unzip.arguments = ["-x", "-k", zip.path, work.path]
        try unzip.run()
        unzip.waitUntilExit()
        try? fm.removeItem(at: zip)
        guard unzip.terminationStatus == 0 else { throw UpdateError.unzip }
        guard let newApp = try fm.contentsOfDirectory(at: work, includingPropertiesForKeys: nil)
            .first(where: { $0.pathExtension == "app" }) else { throw UpdateError.noApp }

        func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let pid = ProcessInfo.processInfo.processIdentifier
        let oldApp = quote(current.path)
        let newAppQ = quote(newApp.path)
        let backup = quote(work.appendingPathComponent("predchozi-verze.app").path)
        let workQ = quote(work.path)
        let script = """
        #!/bin/sh
        while kill -0 \(pid) 2>/dev/null; do sleep 0.2; done
        mv \(oldApp) \(backup) || { open \(oldApp); exit 1; }
        if mv \(newAppQ) \(oldApp); then
          xattr -dr com.apple.quarantine \(oldApp) 2>/dev/null
          open \(oldApp)
          rm -rf \(workQ)
        else
          mv \(backup) \(oldApp)
          open \(oldApp)
        fi
        """
        let scriptURL = work.appendingPathComponent("install.sh")
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)

        let installer = Process()
        installer.executableURL = URL(fileURLWithPath: "/bin/sh")
        installer.arguments = [scriptURL.path]
        installer.standardOutput = FileHandle.nullDevice
        installer.standardError = FileHandle.nullDevice
        try installer.run()
        NSApp.terminate(nil)
    }
}

struct UpdateProgressView: View {
    @EnvironmentObject var updater: Updater

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(updater.statusText).font(.headline)
            ProgressView(value: updater.progress)
                .frame(width: 380)
            HStack {
                Text("\(Int(updater.progress * 100)) %")
                    .monospacedDigit().foregroundStyle(.secondary)
                Spacer()
                Button("Zrušit") { updater.cancelDownload() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(24)
        .interactiveDismissDisabled()
    }
}

// MARK: - Formátování

enum Format {
    static func bytes(_ b: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: b, countStyle: .file)
    }

    static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .medium
        return f
    }()

    static func date(_ d: Date) -> String {
        d == .distantPast ? "datum neznámé" : dateFormatter.string(from: d)
    }

    /// Česká množná čísla: 1 fotka, 2–4 fotky, 5+ fotek.
    static func plural(_ n: Int, _ one: String, _ few: String, _ many: String) -> String {
        let word = n == 1 ? one : (2...4).contains(n) ? few : many
        return "\(n) \(word)"
    }
    static func photos(_ n: Int) -> String { plural(n, "fotka", "fotky", "fotek") }
    static func files(_ n: Int) -> String { plural(n, "soubor", "soubory", "souborů") }
    static func groups(_ n: Int) -> String { plural(n, "skupina", "skupiny", "skupin") }
}

// MARK: - Aplikace

@main
struct PodobneFotkyApp: App {
    @StateObject private var model = AppModel()
    @StateObject private var updater = Updater()

    var body: some Scene {
        WindowGroup("Podobné fotky \(appVersion)") {
            ContentView()
                .environmentObject(model)
                .environmentObject(updater)
                .frame(minWidth: 1000, minHeight: 660)
        }
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Zkontrolovat aktualizace…") { updater.check(manual: true) }
            }
            CommandGroup(replacing: .newItem) {
                Button("Otevřít složku…") { model.chooseFolder() }
                    .keyboardShortcut("o")
            }
            CommandGroup(replacing: .undoRedo) {
                Button("Zpět") { model.undo() }
                    .keyboardShortcut("z")
                    .disabled(model.undoStack.isEmpty)
            }
            CommandMenu("Fotky") {
                Button("Zobrazit označené") { model.showMarkedSheet = true }
                    .keyboardShortcut("l")
                    .disabled(model.marked.isEmpty)
                Button("Smazat označené…") { model.showDeleteMarkedConfirm = true }
                    .keyboardShortcut(.delete, modifiers: .command)
                    .disabled(model.marked.isEmpty)
                Divider()
                Button("Ponechat všechny ve skupině") { model.keepAll() }
                    .keyboardShortcut("a")
                    .disabled(model.currentGroup == nil)
            }
        }

        Settings {
            SettingsView()
                .environmentObject(model)
        }
    }
}

// MARK: - Společné prvky

@MainActor
final class ImageHolder: ObservableObject {
    @Published var image: NSImage?
}

struct ThumbView: View {
    let url: URL
    let size: Int
    @StateObject private var holder = ImageHolder()

    var body: some View {
        ZStack {
            Color.primary.opacity(0.05)
            if let image = holder.image {
                Image(nsImage: image).resizable().scaledToFit()
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .task(id: url) {
            holder.image = await ThumbnailLoader.load(url, size: size)
        }
    }
}

struct SensitivityControl: View {
    @EnvironmentObject var model: AppModel
    var sliderWidth: CGFloat = 160

    var body: some View {
        HStack(spacing: 6) {
            Text("Citlivost").foregroundStyle(.secondary)
            Slider(value: $model.sensitivity, in: 0...100, step: 1, onEditingChanged: { editing in
                if !editing { model.regroupIfLoaded() }
            })
            .frame(width: sliderWidth)
            Text("\(Int(model.sensitivity.rounded())) %")
                .monospacedDigit()
                .frame(width: 44, alignment: .trailing)
        }
        .help("0 % = i volně podobné fotky, 100 % = jen téměř stejné. Nižší citlivost najde víc a větších skupin.")
    }
}

@MainActor
extension View {
    func deleteMarkedDialog(model: AppModel, isPresented: Binding<Bool>) -> some View {
        confirmationDialog("Přesunout označené fotky do Koše?",
                           isPresented: isPresented, titleVisibility: .visible) {
            Button("Přesunout do Koše (\(Format.photos(model.marked.count)))", role: .destructive) {
                model.deleteMarked()
            }
            Button("Zrušit", role: .cancel) {}
        } message: {
            let s = model.markedStats
            Text("\(Format.files(s.files)), \(Format.bytes(s.bytes)). Dokud nevysypete Koš, jde to vrátit tlačítkem Zpět.")
        }
    }
}

// MARK: - Hlavní okno

struct ContentView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var updater: Updater

    private var updateMessage: String {
        guard let info = updater.available else { return "" }
        var text = "Máte verzi \(appVersion), nová je \(info.version)."
        let notes = info.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        if !notes.isEmpty {
            text += "\n\nCo je nového:\n" + String(notes.prefix(600)) + (notes.count > 600 ? "…" : "")
        }
        if !model.marked.isEmpty {
            text += "\n\nPozor: označení \(Format.photos(model.marked.count)) se po restartu ztratí."
        }
        text += "\n\nAplikace novou verzi stáhne a sama se restartuje."
        return text
    }

    var body: some View {
        Group {
            switch model.phase {
            case .start:
                StartView()
            case .analyzing:
                AnalyzingView()
            case .review:
                if model.currentGroup != nil {
                    ReviewView()
                } else {
                    DoneView()
                }
            }
        }
        .alert("Upozornění", isPresented: Binding(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.errorMessage = nil } })
        ) {
            Button("OK") { model.errorMessage = nil }
        } message: {
            Text(model.errorMessage ?? "")
        }
        .deleteMarkedDialog(model: model, isPresented: $model.showDeleteMarkedConfirm)
        .confirmationDialog("Máte \(Format.photos(model.marked.count)) označených ke smazání",
                            isPresented: Binding(get: { model.pendingFolder != nil },
                                                 set: { if !$0 { model.pendingFolder = nil } }),
                            titleVisibility: .visible) {
            Button("Přesunout označené do Koše a otevřít složku", role: .destructive) {
                model.openPendingFolder(deleteMarkedFirst: true)
            }
            Button("Zahodit označení a otevřít složku") {
                model.openPendingFolder(deleteMarkedFirst: false)
            }
            Button("Zrušit", role: .cancel) { model.pendingFolder = nil }
        } message: {
            Text("Po otevření jiné složky se označení i historie Zpět ztratí.")
        }
        .sheet(item: $model.preview) { photo in
            PreviewView(photo: photo)
        }
        .sheet(isPresented: $model.showMarkedSheet) {
            MarkedView()
                .environmentObject(model)
        }
        .alert("Je k dispozici nová verze \(updater.available?.version ?? "")",
               isPresented: $updater.showUpdateAlert) {
            Button("Nainstalovat a restartovat") { updater.installAvailable() }
            Button("Později", role: .cancel) {}
        } message: {
            Text(updateMessage)
        }
        .alert("Aktualizace", isPresented: Binding(
            get: { updater.message != nil },
            set: { if !$0 { updater.message = nil } })
        ) {
            Button("OK") { updater.message = nil }
        } message: {
            Text(updater.message ?? "")
        }
        .sheet(isPresented: $updater.isDownloading) {
            UpdateProgressView()
                .environmentObject(updater)
        }
        .overlay {
            if model.isDropTargeted {
                ZStack {
                    Color.accentColor.opacity(0.12)
                    RoundedRectangle(cornerRadius: 16)
                        .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 4, dash: [14, 8]))
                        .padding(12)
                    VStack(spacing: 10) {
                        Image(systemName: "folder.badge.plus").font(.system(size: 54))
                        Text("Pusťte složku – hledání začne znovu").font(.title2.bold())
                        if !model.marked.isEmpty {
                            Text("Nejdřív se zeptám, co s \(Format.photos(model.marked.count)) označenými ke smazání.")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(28)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                }
                .allowsHitTesting(false)
            }
        }
        .onDrop(of: [UTType.fileURL],
                isTargeted: Binding(get: { model.isDropTargeted },
                                    set: { model.isDropTargeted = $0 })) { providers in
            model.handleDrop(providers)
        }
        .onAppear { updater.checkOnLaunch() }
    }
}

struct StartView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "photo.stack")
                .font(.system(size: 64))
                .foregroundStyle(.secondary)
            Text("Podobné fotky").font(.largeTitle.bold())
            Text("Vyberte složku. Aplikace najde skupiny podobných fotek a v každé zvolíte, které ponechat.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 480)

            Form {
                Picker("Porovnávat:", selection: $model.compareMode) {
                    ForEach(CompareMode.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                Text(model.compareMode.explanation)
                    .font(.caption).foregroundStyle(.secondary)
                Picker("Nevybrané fotky:", selection: $model.actionMode) {
                    ForEach(ActionMode.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.radioGroup)
                Toggle("Procházet i podsložky", isOn: $model.recursive)
                SensitivityControl(sliderWidth: 200)
            }
            .frame(width: 520)

            Button("Vybrat složku…") { model.chooseFolder() }
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
            Text("nebo složku přetáhněte do okna – jde to kdykoli, i během třídění · ⌘, otevře nastavení").font(.caption).foregroundStyle(.secondary)
            Text("Verze \(appVersion)").font(.caption2).foregroundStyle(.tertiary)
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct AnalyzingView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(spacing: 16) {
            Text(model.statusText).font(.headline)
            ProgressView(value: model.progress)
                .frame(width: 380)
            Text(model.totalToProcess > 0
                 ? "\(model.processed) z \(model.totalToProcess) · \(Int(model.progress * 100)) %"
                 : "")
                .foregroundStyle(.secondary).monospacedDigit()
            Button("Zrušit") { model.cancelAnalysis() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Třídění

struct ReviewView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        let group = model.currentGroup ?? []
        let sharpest = group.max { model.photos[$0].sharpness < model.photos[$1].sharpness }
        VStack(spacing: 0) {
            // Horní lišta
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Skupina \(model.groupIndex + 1) z \(model.groups.count)").font(.headline)
                    Text("\(Format.photos(group.count)) · \(model.folder?.lastPathComponent ?? "")")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if model.regrouping { ProgressView().controlSize(.small) }
                Picker("", selection: Binding(get: { model.compareMode },
                                              set: { model.setCompareMode($0) })) {
                    ForEach(CompareMode.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 210)
                .help("Změna režimu znovu analyzuje fotky, označení i historie zůstanou")
                SensitivityControl()
                Button("Jiná složka…") { model.chooseFolder() }
            }
            .padding(.horizontal, 16).padding(.vertical, 10)

            StatsBar()

            Divider()

            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 250), spacing: 16)], spacing: 18) {
                    ForEach(Array(group.enumerated()), id: \.element) { position, id in
                        PhotoCell(photo: model.photos[id],
                                  number: position + 1,
                                  isKept: model.keep.contains(id),
                                  isSharpest: id == sharpest)
                    }
                }
                .padding(16)
            }

            Divider()

            // Spodní lišta
            HStack(spacing: 10) {
                Button { model.previous() } label: { Label("Předchozí", systemImage: "chevron.left") }
                    .keyboardShortcut(.leftArrow, modifiers: [])
                    .disabled(model.groupIndex == 0)
                Button { model.next() } label: { Label("Přeskočit", systemImage: "chevron.right") }
                    .keyboardShortcut(.rightArrow, modifiers: [])
                Button { model.undo() } label: {
                    Label(model.undoStack.isEmpty ? "Zpět" : "Zpět (\(model.undoStack.count))",
                          systemImage: "arrow.uturn.backward")
                }
                .disabled(model.undoStack.isEmpty)
                .help("Vrátí poslední krok včetně obnovení souborů z Koše (⌘Z)")

                Spacer()

                Text("Klik = ponechat jen tuto · ⌘klik = přidat/odebrat · dvojklik = zvětšit · 1–9 · ⌘A = ponechat vše · ↩ potvrdit")
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1)

                Spacer()

                Button {
                    model.resolveCurrent()
                } label: {
                    Text(confirmTitle(groupSize: group.count))
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .tint(model.keep.isEmpty ? Color.red : Color.accentColor)
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
        }
        .background(numberShortcuts)
    }

    private func confirmTitle(groupSize: Int) -> String {
        let n = model.removeCount
        if n == 0 { return "Ponechat vše a dál" }
        let verb = model.actionMode == .mark ? "Označit" : "Smazat"
        if model.keep.isEmpty { return "\(verb) všechny (\(n))" }
        return "\(verb) \(n) (\(Format.bytes(model.removeBytes))) a dál"
    }

    /// Neviditelná tlačítka pro klávesy 1–9.
    private var numberShortcuts: some View {
        ZStack {
            ForEach(1...9, id: \.self) { k in
                Button("") { model.keepOnly(position: k - 1) }
                    .keyboardShortcut(KeyEquivalent(Character(String(k))), modifiers: [])
            }
        }
        .opacity(0)
        .allowsHitTesting(false)
    }
}

struct StatsBar: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        let m = model.markedStats
        let t = model.trashedStats
        HStack(spacing: 12) {
            Label("Označeno ke smazání: \(Format.photos(m.photos)) · \(Format.files(m.files)) · \(Format.bytes(m.bytes))",
                  systemImage: "tag.fill")
                .foregroundStyle(m.photos > 0 ? Color.orange : Color.secondary)
            if m.photos > 0 {
                Button("Zobrazit") { model.showMarkedSheet = true }
                    .controlSize(.small)
                Button("Smazat označené…") { model.showDeleteMarkedConfirm = true }
                    .controlSize(.small)
            }
            Divider().frame(height: 14)
            Label("V Koši: \(Format.photos(t.photos)) · \(Format.bytes(t.bytes))", systemImage: "trash")
                .foregroundStyle(.secondary)
            Spacer()
            Text("Vyřešeno: \(model.resolvedCount) · zbývá: \(Format.groups(model.groups.count))")
                .foregroundStyle(.secondary)
            Text("Režim: \(model.actionMode == .mark ? "označovat" : "mazat hned")")
                .foregroundStyle(.secondary)
                .help("Změníte v Nastavení (⌘,)")
        }
        .font(.callout)
        .padding(.horizontal, 16).padding(.vertical, 6)
        .background(Color.primary.opacity(0.04))
    }
}

struct PhotoCell: View {
    @EnvironmentObject var model: AppModel
    let photo: PhotoItem
    let number: Int
    let isKept: Bool
    let isSharpest: Bool

    var body: some View {
        let removeLabel = model.actionMode == .mark ? "Označit" : "Smazat"
        let removeColor = model.actionMode == .mark ? Color.orange : Color.red
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .topLeading) {
                ThumbView(url: photo.url, size: 700)
                    .frame(height: 240)
                    .opacity(isKept ? 1 : 0.4)

                HStack(spacing: 6) {
                    Text("\(number)")
                        .font(.caption.bold())
                        .frame(width: 22, height: 22)
                        .background(.regularMaterial, in: Circle())
                    if isSharpest {
                        Label("nejostřejší", systemImage: "scope")
                            .font(.caption2.bold())
                            .padding(.horizontal, 6).padding(.vertical, 3)
                            .background(.regularMaterial, in: Capsule())
                    }
                    Spacer()
                    Label(isKept ? "Ponechat" : removeLabel,
                          systemImage: isKept ? "checkmark.circle.fill" : "trash.fill")
                        .font(.caption.bold())
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(isKept ? Color.green : removeColor, in: Capsule())
                        .foregroundStyle(.white)
                }
                .padding(6)
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8)
                .stroke(isKept ? Color.green : removeColor.opacity(0.5), lineWidth: isKept ? 3 : 1))

            Text(photo.url.lastPathComponent)
                .font(.callout)
                .lineLimit(1).truncationMode(.middle)
            Text("\(photo.width) × \(photo.height) · \(Format.bytes(photo.bytes))"
                 + (photo.companions.isEmpty ? "" : " · + \(photo.companionLabel)"))
                .font(.caption).foregroundStyle(.secondary)
            Text(Format.date(photo.date))
                .font(.caption).foregroundStyle(.secondary)
        }
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { model.preview = photo }
        .onTapGesture {
            if NSEvent.modifierFlags.contains(.command) { model.toggle(photo.id) }
            else { model.keepOnly(photo.id) }
        }
        .contextMenu {
            Button("Zvětšit") { model.preview = photo }
            Button("Zobrazit ve Finderu") { NSWorkspace.shared.activateFileViewerSelecting([photo.url]) }
            Button("Otevřít ve výchozí aplikaci") { NSWorkspace.shared.open(photo.url) }
        }
    }
}

struct PreviewView: View {
    @Environment(\.dismiss) private var dismiss
    let photo: PhotoItem

    var body: some View {
        VStack(spacing: 10) {
            ThumbView(url: photo.url, size: 2400)
                .background(Color.black)
                .frame(minWidth: 800, idealWidth: 1100, minHeight: 550, idealHeight: 750)
            HStack {
                Text(photo.url.lastPathComponent).font(.headline)
                Text("\(photo.width) × \(photo.height) · \(Format.bytes(photo.bytes)) · \(Format.date(photo.date))")
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Zobrazit ve Finderu") { NSWorkspace.shared.activateFileViewerSelecting([photo.url]) }
                Button("Zavřít") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding([.horizontal, .bottom], 12)
        }
    }
}

struct MarkedView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let ids = model.marked.sorted { model.photos[$0].date < model.photos[$1].date }
        let s = model.markedStats
        VStack(spacing: 0) {
            HStack {
                Text("Označeno ke smazání").font(.headline)
                Text("\(Format.photos(s.photos)) · \(Format.files(s.files)) · \(Format.bytes(s.bytes))")
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Přesunout vše do Koše…") { model.showDeleteMarkedConfirmInSheet = true }
                    .disabled(ids.isEmpty)
                Button("Hotovo") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding()
            Divider()
            if ids.isEmpty {
                Text("Nic není označeno.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), spacing: 12)], spacing: 14) {
                        ForEach(ids, id: \.self) { id in
                            let photo = model.photos[id]
                            VStack(spacing: 4) {
                                ThumbView(url: photo.url, size: 400)
                                    .frame(height: 140)
                                    .clipShape(RoundedRectangle(cornerRadius: 6))
                                    .onTapGesture(count: 2) {
                                        NSWorkspace.shared.open(photo.url)
                                    }
                                Text(photo.url.lastPathComponent)
                                    .font(.caption).lineLimit(1).truncationMode(.middle)
                                Button("Ponechat") { model.unmark(id) }
                                    .controlSize(.small)
                            }
                        }
                    }
                    .padding()
                }
            }
        }
        .frame(minWidth: 760, minHeight: 520)
        .deleteMarkedDialog(model: model, isPresented: $model.showDeleteMarkedConfirmInSheet)
    }
}

struct DoneView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        let m = model.markedStats
        let t = model.trashedStats
        VStack(spacing: 16) {
            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 56))
                .foregroundStyle(.green)
            if model.photos.isEmpty {
                Text("Žádné fotky").font(.largeTitle.bold())
                Text("Ve vybrané složce jsem nenašel žádné fotky, které by šly načíst.")
                    .foregroundStyle(.secondary)
            } else if model.groups.isEmpty {
                Text("Hotovo").font(.largeTitle.bold())
                Text(model.resolvedCount == 0
                     ? "V \(Format.photos(model.photos.count)) jsem při citlivosti \(Int(model.sensitivity)) % nenašel žádné podobné. Zkuste citlivost snížit."
                     : "Všechny skupiny jsou vyřešené.")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 520)
            } else {
                Text("Konec seznamu").font(.largeTitle.bold())
                Text("Zbývá \(Format.groups(model.groups.count)), které jste přeskočil.")
                    .foregroundStyle(.secondary)
                Button("Projít přeskočené znovu") { model.restartSkipped() }
            }

            if m.photos > 0 {
                Text("Označeno ke smazání: \(Format.photos(m.photos)), \(Format.bytes(m.bytes)).")
                    .foregroundStyle(.orange)
                HStack {
                    Button("Zobrazit označené") { model.showMarkedSheet = true }
                    Button("Přesunout označené do Koše…") { model.showDeleteMarkedConfirm = true }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                }
            }
            if t.photos > 0 {
                Text("V Koši: \(Format.photos(t.photos)), uvolní se \(Format.bytes(t.bytes)) po vysypání Koše.")
                    .foregroundStyle(.secondary)
            }

            HStack {
                Button("Snížit citlivost na \(Int(max(model.sensitivity - 10, 0))) %") {
                    model.sensitivity = max(model.sensitivity - 10, 0)
                    model.regroup()
                }
                .disabled(model.sensitivity <= 0 || model.photos.isEmpty)
                Button("Zpět") { model.undo() }
                    .disabled(model.undoStack.isEmpty)
                Button("Jiná složka…") { model.chooseFolder() }
            }
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Nastavení

struct SettingsView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        Form {
            Picker("Nevybrané fotky:", selection: $model.actionMode) {
                ForEach(ActionMode.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.radioGroup)
            Text("Při označování se nic nemaže, dokud nepotvrdíte „Smazat označené“. Soubory jdou vždy do Koše.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Divider().padding(.vertical, 4)

            Picker("Porovnávat:", selection: Binding(get: { model.compareMode },
                                                     set: { model.setCompareMode($0) })) {
                ForEach(CompareMode.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.radioGroup)
            Text(model.compareMode.explanation)
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Divider().padding(.vertical, 4)

            SensitivityControl(sliderWidth: 220)
            Toggle("Procházet i podsložky", isOn: $model.recursive)
        }
        .padding(20)
        .frame(width: 500)
    }
}
