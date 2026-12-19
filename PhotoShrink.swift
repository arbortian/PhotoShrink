import AppKit
import SwiftUI
import UniformTypeIdentifiers
import ImageIO
import CoreGraphics
import CoreImage
import Vision

private let imageExtensions: Set<String> = [
    "heic", "heif", "jpg", "jpeg", "png", "tif", "tiff", "webp", "gif", "bmp"
]

private let outputSuffix = "_缩小"

struct PhotoItem: Identifiable, Equatable {
    let id: URL
    var url: URL { id }
    var originalBytes: Int64
    var outputURL: URL?
    var outputBytes: Int64?
    var status: Status

    enum Status: Equatable {
        case pending
        case converting
        case done
        case failed(String)
    }

    var fileName: String { url.lastPathComponent }

    var outputName: String {
        url.deletingPathExtension().lastPathComponent + outputSuffix + ".jpg"
    }
}

enum PreviewDisplayMode: String, CaseIterable, Identifiable {
    case adjusted = "效果"
    case original = "原图"
    case split = "并排对比"

    var id: String { rawValue }
}

func isConvertedOutputName(_ stem: String) -> Bool {
    if stem.hasSuffix(outputSuffix) { return true }
    let marker = outputSuffix + "-"
    guard let range = stem.range(of: marker, options: .backwards) else { return false }
    let tail = stem[range.upperBound...]
    return !tail.isEmpty && tail.allSatisfy(\.isNumber)
}

func uniqueOutputURL(for sourceURL: URL) -> URL {
    let directory = sourceURL.deletingLastPathComponent()
    let stem = sourceURL.deletingPathExtension().lastPathComponent + outputSuffix
    let first = directory.appendingPathComponent(stem + ".jpg")
    if !FileManager.default.fileExists(atPath: first.path) {
        return first
    }
    var index = 1
    while true {
        let candidate = directory.appendingPathComponent("\(stem)-\(index).jpg")
        if !FileManager.default.fileExists(atPath: candidate.path) {
            return candidate
        }
        index += 1
    }
}

enum ConvertError: LocalizedError {
    case cannotRead
    case cannotWrite

    var errorDescription: String? {
        switch self {
        case .cannotRead: return "读不出这张图"
        case .cannotWrite: return "写不出缩小后的文件"
        }
    }
}

func collectImages(from urls: [URL]) -> [URL] {
    var found: [URL] = []
    var seen = Set<URL>()

    func consider(_ file: URL) {
        let ext = file.pathExtension.lowercased()
        guard imageExtensions.contains(ext) else { return }
        let stem = file.deletingPathExtension().lastPathComponent
        guard !isConvertedOutputName(stem) else { return }
        let standardized = file.standardizedFileURL
        guard seen.insert(standardized).inserted else { return }
        found.append(standardized)
    }

    for url in urls {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
        if isDir.boolValue {
            let enumerator = FileManager.default.enumerator(
                at: url,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            )
            while let file = enumerator?.nextObject() as? URL {
                consider(file)
            }
        } else {
            consider(url)
        }
    }
    return found.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
}

func fileSize(_ url: URL) -> Int64 {
    (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
}

func formatBytes(_ bytes: Int64) -> String {
    let value = Double(bytes)
    if bytes < 1024 { return "\(bytes) B" }
    if bytes < 1024 * 1024 { return String(format: "%.0f KB", value / 1024) }
    return String(format: "%.1f MB", value / (1024 * 1024))
}

private let ciContext = CIContext(options: [.useSoftwareRenderer: false])

func loadUprightImage(at url: URL, maxLongEdge: Int) -> CGImage? {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
    let opts: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: maxLongEdge,
        kCGImageSourceShouldCacheImmediately: true
    ]
    return CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary)
}

func detectDocument(in image: CGImage) -> VNRectangleObservation? {
    let request = VNDetectDocumentSegmentationRequest()
    let handler = VNImageRequestHandler(cgImage: image, options: [:])
    do {
        try handler.perform([request])
    } catch {
        return nil
    }
    guard let best = request.results?.max(by: { $0.confidence < $1.confidence }) else {
        return nil
    }
    let area = best.boundingBox.width * best.boundingBox.height
    guard best.confidence >= 0.55, area >= 0.22 else { return nil }
    return best
}

func insetPoint(_ point: CGPoint, toward center: CGPoint, fraction: CGFloat) -> CGPoint {
    CGPoint(
        x: point.x + (center.x - point.x) * fraction,
        y: point.y + (center.y - point.y) * fraction
    )
}

func perspectiveCorrect(_ image: CIImage, rect: VNRectangleObservation) -> CIImage {
    let extent = image.extent
    let corners = [rect.topLeft, rect.topRight, rect.bottomLeft, rect.bottomRight]
    let center = CGPoint(
        x: corners.map(\.x).reduce(0, +) / 4,
        y: corners.map(\.y).reduce(0, +) / 4
    )
    func map(_ point: CGPoint) -> CGPoint {
        let inset = insetPoint(point, toward: center, fraction: 0.012)
        return CGPoint(
            x: extent.origin.x + inset.x * extent.width,
            y: extent.origin.y + inset.y * extent.height
        )
    }

    guard let filter = CIFilter(name: "CIPerspectiveCorrection") else { return image }
    filter.setValue(image, forKey: kCIInputImageKey)
    filter.setValue(CIVector(cgPoint: map(rect.topLeft)), forKey: "inputTopLeft")
    filter.setValue(CIVector(cgPoint: map(rect.topRight)), forKey: "inputTopRight")
    filter.setValue(CIVector(cgPoint: map(rect.bottomLeft)), forKey: "inputBottomLeft")
    filter.setValue(CIVector(cgPoint: map(rect.bottomRight)), forKey: "inputBottomRight")
    filter.setValue(true, forKey: "inputCrop")
    guard var output = filter.outputImage else { return image }
    let origin = output.extent.origin
    if origin.x != 0 || origin.y != 0 {
        output = output.transformed(by: CGAffineTransform(translationX: -origin.x, y: -origin.y))
    }
    return output
}

struct ToneSettings: Equatable, Sendable {
    var enabled: Bool
    var blackPoint: Double
    var midtone: Double
    var whitePoint: Double
    var exposure: Double
    var contrast: Double
    var clarity: Double

    static let factory = ToneSettings(
        enabled: true,
        blackPoint: 0.03,
        midtone: 1.00,
        whitePoint: 0.86,
        exposure: 0.18,
        contrast: 1.12,
        clarity: 0.35
    )
}

func computeHistogram(from pixels: [UInt8], width: Int, height: Int, bins: Int = 128) -> [Float] {
    var counts = [Int](repeating: 0, count: bins)
    let strideStep = max(1, (width * height) / 60_000)
    let totalPixels = width * height
    var i = 0
    while i < totalPixels {
        let offset = i * 4
        let r = Int(pixels[offset])
        let g = Int(pixels[offset + 1])
        let b = Int(pixels[offset + 2])
        let lum = (r * 54 + g * 183 + b * 19) >> 8
        let bin = min((lum * bins) >> 8, bins - 1)
        counts[bin] += 1
        i += strideStep
    }
    // Use 99th percentile cap so the huge white-paper spike doesn't squash the tail where bleed-through sits.
    let sorted = counts.sorted()
    let capIndex = max(0, Int(Double(bins) * 0.96) - 1)
    let cap = max(Float(sorted[capIndex]), Float(counts.max() ?? 1) * 0.18, 1)
    return counts.map { min(Float($0) / cap, 1.0) }
}

func computeHistogram(from image: CGImage, bins: Int = 128) -> [Float] {
    let width = image.width
    let height = image.height
    let bytesPerRow = width * 4
    var pixels = [UInt8](repeating: 0, count: height * bytesPerRow)
    guard let context = CGContext(
        data: &pixels,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: bytesPerRow,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        return [Float](repeating: 0, count: bins)
    }
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    return computeHistogram(from: pixels, width: width, height: height, bins: bins)
}

func applyToneAdjustments(
    _ image: CGImage,
    settings: ToneSettings,
    histogramOut: UnsafeMutablePointer<[Float]>? = nil
) -> CGImage? {
    guard settings.enabled else {
        if let histogramOut {
            histogramOut.pointee = computeHistogram(from: image)
        }
        return image
    }

    var ci = CIImage(cgImage: image)
    if abs(settings.exposure) > 0.001, let exposure = CIFilter(name: "CIExposureAdjust") {
        exposure.setValue(ci, forKey: kCIInputImageKey)
        exposure.setValue(settings.exposure, forKey: kCIInputEVKey)
        ci = exposure.outputImage ?? ci
    }
    if abs(settings.contrast - 1.0) > 0.001, let contrast = CIFilter(name: "CIColorControls") {
        contrast.setValue(ci, forKey: kCIInputImageKey)
        contrast.setValue(settings.contrast, forKey: kCIInputContrastKey)
        contrast.setValue(1.0, forKey: kCIInputSaturationKey)
        ci = contrast.outputImage ?? ci
    }
    guard let rendered = ciContext.createCGImage(ci, from: ci.extent.integral) else { return nil }

    let width = rendered.width
    let height = rendered.height
    let bytesPerRow = width * 4
    var pixels = [UInt8](repeating: 0, count: height * bytesPerRow)
    guard let context = CGContext(
        data: &pixels,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: bytesPerRow,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        return nil
    }
    context.draw(rendered, in: CGRect(x: 0, y: 0, width: width, height: height))

    if let histogramOut {
        histogramOut.pointee = computeHistogram(from: pixels, width: width, height: height)
    }

    let black = Float(settings.blackPoint)
    let white = Float(max(settings.whitePoint, settings.blackPoint + 0.05))
    let gamma = Float(max(settings.midtone, 0.2))
    let span = white - black

    var lut = [UInt8](repeating: 0, count: 256)
    for i in 0..<256 {
        var value = Float(i) / 255
        value = min(max((value - black) / span, 0), 1)
        value = pow(value, gamma)
        lut[i] = UInt8(min(max(value * 255, 0), 255))
    }

    let totalPixels = width * height
    for i in 0..<totalPixels {
        let offset = i * 4
        pixels[offset] = lut[Int(pixels[offset])]
        pixels[offset + 1] = lut[Int(pixels[offset + 1])]
        pixels[offset + 2] = lut[Int(pixels[offset + 2])]
        pixels[offset + 3] = 255
    }

    guard let leveled = CGContext(
        data: &pixels,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: bytesPerRow,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )?.makeImage() else {
        return nil
    }

    if settings.clarity > 0.001, let sharpen = CIFilter(name: "CISharpenLuminance") {
        var sharpened = CIImage(cgImage: leveled)
        sharpen.setValue(sharpened, forKey: kCIInputImageKey)
        sharpen.setValue(settings.clarity, forKey: kCIInputSharpnessKey)
        sharpened = sharpen.outputImage ?? sharpened
        return ciContext.createCGImage(sharpened, from: sharpened.extent.integral) ?? leveled
    }
    return leveled
}

func resizeCIImage(_ image: CIImage, maxLongEdge: Int) -> CIImage {
    let extent = image.extent
    let longEdge = max(extent.width, extent.height)
    guard longEdge > CGFloat(maxLongEdge), longEdge > 0 else { return image }
    let scale = CGFloat(maxLongEdge) / longEdge
    return image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
}

func renderCGImage(_ image: CIImage) -> CGImage? {
    let extent = image.extent.integral
    guard extent.width >= 1, extent.height >= 1, extent.width.isFinite, extent.height.isFinite else {
        return nil
    }
    return ciContext.createCGImage(image, from: extent)
}

func resizeCGImage(_ image: CGImage, maxLongEdge: Int) -> CGImage? {
    let longEdge = max(image.width, image.height)
    guard longEdge > maxLongEdge else { return image }
    let scale = CGFloat(maxLongEdge) / CGFloat(longEdge)
    let width = max(Int((CGFloat(image.width) * scale).rounded()), 1)
    let height = max(Int((CGFloat(image.height) * scale).rounded()), 1)
    guard let context = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        return nil
    }
    context.interpolationQuality = .high
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    return context.makeImage()
}

func grayscaleImage(_ image: CGImage) -> CGImage? {
    guard let context = CGContext(
        data: nil,
        width: image.width,
        height: image.height,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceGray(),
        bitmapInfo: CGImageAlphaInfo.none.rawValue
    ) else {
        return nil
    }
    context.interpolationQuality = .high
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    return context.makeImage()
}

func prepareEnhancedBase(from url: URL, maxLongEdge: Int, enhance: Bool) -> (raw: CGImage, base: CGImage)? {
    guard let loaded = loadUprightImage(at: url, maxLongEdge: maxLongEdge) else { return nil }
    if !enhance {
        return (loaded, loaded)
    }
    guard let document = detectDocument(in: loaded) else {
        return (loaded, loaded)
    }
    let corrected = perspectiveCorrect(CIImage(cgImage: loaded), rect: document)
    guard let rendered = renderCGImage(corrected) else {
        return (loaded, loaded)
    }
    return (loaded, rendered)
}

func convertImage(
    at sourceURL: URL,
    to destURL: URL,
    maxLongEdge: Int,
    quality: Double,
    grayscale: Bool,
    enhance: Bool,
    tone: ToneSettings
) throws {
    let loadLimit = (enhance || tone.enabled) ? 4096 : maxLongEdge
    guard let loaded = loadUprightImage(at: sourceURL, maxLongEdge: loadLimit) else {
        throw ConvertError.cannotRead
    }

    var working = CIImage(cgImage: loaded)
    if enhance {
        if let document = detectDocument(in: loaded) {
            working = perspectiveCorrect(working, rect: document)
        }
    } else {
        working = resizeCIImage(working, maxLongEdge: maxLongEdge)
    }

    guard var outputImage = renderCGImage(working) else {
        throw ConvertError.cannotWrite
    }
    if enhance || tone.enabled {
        guard let resized = resizeCGImage(outputImage, maxLongEdge: maxLongEdge) else {
            throw ConvertError.cannotWrite
        }
        outputImage = resized
    }
    if tone.enabled {
        guard let toned = applyToneAdjustments(outputImage, settings: tone) else {
            throw ConvertError.cannotWrite
        }
        outputImage = toned
    }
    if grayscale {
        guard let gray = grayscaleImage(outputImage) else { throw ConvertError.cannotWrite }
        outputImage = gray
    }

    let tempURL = destURL.deletingLastPathComponent()
        .appendingPathComponent(".\(destURL.lastPathComponent).tmp")
    try? FileManager.default.removeItem(at: tempURL)

    guard let destination = CGImageDestinationCreateWithURL(
        tempURL as CFURL,
        UTType.jpeg.identifier as CFString,
        1,
        nil
    ) else {
        throw ConvertError.cannotWrite
    }

    let destOpts: [CFString: Any] = [
        kCGImageDestinationLossyCompressionQuality: quality
    ]
    CGImageDestinationAddImage(destination, outputImage, destOpts as CFDictionary)
    guard CGImageDestinationFinalize(destination) else {
        try? FileManager.default.removeItem(at: tempURL)
        throw ConvertError.cannotWrite
    }

    if FileManager.default.fileExists(atPath: destURL.path) {
        try FileManager.default.removeItem(at: destURL)
    }
    try FileManager.default.moveItem(at: tempURL, to: destURL)
}

@MainActor
final class AppModel: ObservableObject {
    @Published var items: [PhotoItem] = []
    @Published var selectedID: URL?
    @Published var thumbnails: [URL: NSImage] = [:]

    @Published var isTargeted = false
    @Published var isConverting = false
    @Published var convertingProgress = ""

    @Published var longEdge = 2000
    @Published var quality = 0.80
    @Published var grayscale = false
    @Published var enhance = true
    @Published var toneEnabled = true
    @Published var blackPoint = ToneSettings.factory.blackPoint
    @Published var midtone = ToneSettings.factory.midtone
    @Published var whitePoint = ToneSettings.factory.whitePoint
    @Published var exposure = ToneSettings.factory.exposure
    @Published var contrast = ToneSettings.factory.contrast
    @Published var clarity = ToneSettings.factory.clarity

    @Published var displayMode: PreviewDisplayMode = .adjusted
    @Published var isFitToWindow = true
    @Published var zoomScale: CGFloat = 1.0
    @Published var previewOriginal: NSImage?
    @Published var previewAdjusted: NSImage?
    @Published var histogram: [Float] = []
    @Published var isUpdatingPreview = false
    @Published var previewDimensionsText = ""

    @Published var message = "把照片拖进窗口，右侧边调边看效果，满意后点转换。"

    private let toneDefaultsKey = "photoShrink.toneSettings.v1"

    private var cachedBaseKey: String?
    private var cachedRawCG: CGImage?
    private var cachedBaseCG: CGImage?
    private var baseLoadTask: Task<Void, Never>?
    private var renderTask: Task<Void, Never>?

    init() {
        loadToneSettings()
    }

    var canConvert: Bool {
        !items.isEmpty && !isConverting
    }

    var selectedItem: PhotoItem? {
        guard let selectedID else { return nil }
        return items.first(where: { $0.id == selectedID })
    }

    var currentTone: ToneSettings {
        ToneSettings(
            enabled: toneEnabled,
            blackPoint: blackPoint,
            midtone: midtone,
            whitePoint: whitePoint,
            exposure: exposure,
            contrast: contrast,
            clarity: clarity
        )
    }

    func persistToneSettings() {
        let payload: [String: Double] = [
            "enabled": toneEnabled ? 1 : 0,
            "blackPoint": blackPoint,
            "midtone": midtone,
            "whitePoint": whitePoint,
            "exposure": exposure,
            "contrast": contrast,
            "clarity": clarity
        ]
        UserDefaults.standard.set(payload, forKey: toneDefaultsKey)
    }

    func resetToneSettings() {
        let defaults = ToneSettings.factory
        toneEnabled = defaults.enabled
        blackPoint = defaults.blackPoint
        midtone = defaults.midtone
        whitePoint = defaults.whitePoint
        exposure = defaults.exposure
        contrast = defaults.contrast
        clarity = defaults.clarity
        persistToneSettings()
        scheduleTonePreview()
    }

    func clampLevels(changedBlack: Bool) {
        let minGap = 0.08
        if changedBlack {
            if blackPoint > whitePoint - minGap {
                whitePoint = min(1.0, blackPoint + minGap)
            }
        } else {
            if whitePoint < blackPoint + minGap {
                blackPoint = max(0.0, whitePoint - minGap)
            }
        }
    }

    private func loadToneSettings() {
        guard let payload = UserDefaults.standard.dictionary(forKey: toneDefaultsKey) as? [String: Double] else {
            return
        }
        toneEnabled = (payload["enabled"] ?? 1) >= 0.5
        blackPoint = min(max(payload["blackPoint"] ?? ToneSettings.factory.blackPoint, 0.0), 0.45)
        midtone = min(max(payload["midtone"] ?? ToneSettings.factory.midtone, 0.60), 1.50)
        whitePoint = min(max(payload["whitePoint"] ?? ToneSettings.factory.whitePoint, 0.40), 1.00)
        exposure = min(max(payload["exposure"] ?? ToneSettings.factory.exposure, -0.40), 1.20)
        contrast = min(max(payload["contrast"] ?? ToneSettings.factory.contrast, 0.85), 1.55)
        clarity = min(max(payload["clarity"] ?? ToneSettings.factory.clarity, 0.0), 0.80)
        clampLevels(changedBlack: false)
    }

    func add(urls: [URL]) {
        let images = collectImages(from: urls)
        guard !images.isEmpty else {
            message = "没有找到可用的照片。支持 HEIC、JPG、PNG 等常见格式。"
            return
        }

        var firstNew: URL?
        var added = 0
        for url in images {
            if items.contains(where: { $0.url == url }) { continue }
            items.append(
                PhotoItem(
                    id: url,
                    originalBytes: fileSize(url),
                    outputURL: nil,
                    outputBytes: nil,
                    status: .pending
                )
            )
            if firstNew == nil { firstNew = url }
            added += 1
            loadThumbnail(for: url)
        }

        if let firstNew, selectedID == nil {
            select(firstNew)
        } else if let firstNew, added > 0 {
            select(firstNew)
        }

        if added == 0 {
            message = "这些照片已经在列表里了。"
        } else {
            message = "共 \(items.count) 张。调好右侧参数后点转换，缩小图会保存在原位置。"
        }
    }

    private func loadThumbnail(for url: URL) {
        Task.detached(priority: .utility) {
            guard let cg = loadUprightImage(at: url, maxLongEdge: 140) else { return }
            let image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            await MainActor.run {
                self.thumbnails[url] = image
            }
        }
    }

    func select(_ id: URL?) {
        selectedID = id
        reloadPreviewBase()
    }

    func removeItem(_ id: URL) {
        guard !isConverting else { return }
        items.removeAll(where: { $0.id == id })
        thumbnails.removeValue(forKey: id)
        if selectedID == id {
            selectedID = items.first?.id
            reloadPreviewBase()
        }
        if items.isEmpty {
            message = "把照片拖进窗口，右侧边调边看效果，满意后点转换。"
        }
    }

    func clear() {
        guard !isConverting else { return }
        baseLoadTask?.cancel()
        renderTask?.cancel()
        items.removeAll()
        thumbnails.removeAll()
        selectedID = nil
        cachedBaseKey = nil
        cachedRawCG = nil
        cachedBaseCG = nil
        previewOriginal = nil
        previewAdjusted = nil
        histogram = []
        previewDimensionsText = ""
        isUpdatingPreview = false
        message = "把照片拖进窗口，右侧边调边看效果，满意后点转换。"
    }

    func chooseFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.image, .folder]
        panel.message = "选择要缩小的照片，或选择装着照片的文件夹"
        panel.prompt = "加入"
        if panel.runModal() == .OK {
            add(urls: panel.urls)
        }
    }

    func reloadPreviewBase() {
        baseLoadTask?.cancel()
        renderTask?.cancel()

        guard let url = selectedID else {
            cachedBaseKey = nil
            cachedRawCG = nil
            cachedBaseCG = nil
            previewOriginal = nil
            previewAdjusted = nil
            histogram = []
            previewDimensionsText = ""
            isUpdatingPreview = false
            return
        }

        let useEnhance = enhance
        let key = "\(url.path)|\(useEnhance)"
        if cachedBaseKey == key, cachedBaseCG != nil {
            scheduleTonePreview()
            return
        }

        isUpdatingPreview = true
        let tone = currentTone
        let useGray = grayscale

        baseLoadTask = Task.detached(priority: .userInitiated) {
            guard let prepared = prepareEnhancedBase(from: url, maxLongEdge: 1400, enhance: useEnhance) else {
                await MainActor.run {
                    self.isUpdatingPreview = false
                }
                return
            }
            if Task.isCancelled { return }

            var hist: [Float] = []
            var processed = applyToneAdjustments(prepared.base, settings: tone, histogramOut: &hist) ?? prepared.base
            if useGray, let gray = grayscaleImage(processed) {
                processed = gray
            }
            if Task.isCancelled { return }

            let rawImg = NSImage(cgImage: prepared.raw, size: NSSize(width: prepared.raw.width, height: prepared.raw.height))
            let adjImg = NSImage(cgImage: processed, size: NSSize(width: processed.width, height: processed.height))
            let finalHist = hist
            let aspectText = Self.estimateOutputText(width: prepared.base.width, height: prepared.base.height, longEdge: await MainActor.run { self.longEdge })

            await MainActor.run {
                if self.selectedID != url || self.enhance != useEnhance { return }
                self.cachedBaseKey = key
                self.cachedRawCG = prepared.raw
                self.cachedBaseCG = prepared.base
                self.previewOriginal = rawImg
                self.previewAdjusted = adjImg
                self.histogram = finalHist
                self.previewDimensionsText = aspectText
                self.isUpdatingPreview = false
            }
        }
    }

    func scheduleTonePreview() {
        guard let base = cachedBaseCG else {
            reloadPreviewBase()
            return
        }

        renderTask?.cancel()
        let tone = currentTone
        let useGray = grayscale
        let targetLongEdge = longEdge
        isUpdatingPreview = true

        renderTask = Task.detached(priority: .userInitiated) {
            try? await Task.sleep(nanoseconds: 16_000_000)
            if Task.isCancelled { return }

            var hist: [Float] = []
            var processed = applyToneAdjustments(base, settings: tone, histogramOut: &hist) ?? base
            if useGray, let gray = grayscaleImage(processed) {
                processed = gray
            }
            if Task.isCancelled { return }

            let adjImg = NSImage(cgImage: processed, size: NSSize(width: processed.width, height: processed.height))
            let finalHist = hist
            let aspectText = Self.estimateOutputText(width: base.width, height: base.height, longEdge: targetLongEdge)

            await MainActor.run {
                self.previewAdjusted = adjImg
                self.histogram = finalHist
                self.previewDimensionsText = aspectText
                self.isUpdatingPreview = false
            }
        }
    }

    nonisolated private static func estimateOutputText(width: Int, height: Int, longEdge: Int) -> String {
        let currentLong = max(width, height)
        guard currentLong > 0 else { return "" }
        let scale = Double(longEdge) / Double(currentLong)
        let outW = Int((Double(width) * scale).rounded())
        let outH = Int((Double(height) * scale).rounded())
        return "输出约 \(outW) × \(outH)"
    }

    func zoomIn() {
        isFitToWindow = false
        zoomScale = min(zoomScale * 1.25, 3.0)
    }

    func zoomOut() {
        isFitToWindow = false
        zoomScale = max(zoomScale / 1.25, 0.35)
    }

    func zoomActual() {
        isFitToWindow = false
        zoomScale = 1.0
    }

    func zoomFit() {
        isFitToWindow = true
        zoomScale = 1.0
    }

    func convertAll() {
        guard canConvert else { return }
        isConverting = true
        convertingProgress = "准备中…"
        message = "正在转换…"

        let snapshot = items
        let maxLongEdge = longEdge
        let jpegQuality = quality
        let useGray = grayscale
        let useEnhance = enhance
        let tone = currentTone

        Task.detached(priority: .userInitiated) {
            var success = 0
            var failure = 0
            let total = snapshot.count

            for (offset, item) in snapshot.enumerated() {
                await MainActor.run {
                    self.convertingProgress = "正在转换 \(offset + 1)/\(total)…"
                    if let index = self.items.firstIndex(where: { $0.id == item.id }) {
                        self.items[index].status = .converting
                    }
                }

                do {
                    let destURL = uniqueOutputURL(for: item.url)
                    try convertImage(
                        at: item.url,
                        to: destURL,
                        maxLongEdge: maxLongEdge,
                        quality: jpegQuality,
                        grayscale: useGray,
                        enhance: useEnhance,
                        tone: tone
                    )
                    let bytes = fileSize(destURL)
                    await MainActor.run {
                        if let index = self.items.firstIndex(where: { $0.id == item.id }) {
                            self.items[index].status = .done
                            self.items[index].outputURL = destURL
                            self.items[index].outputBytes = bytes
                        }
                    }
                    success += 1
                } catch {
                    let text = error.localizedDescription
                    await MainActor.run {
                        if let index = self.items.firstIndex(where: { $0.id == item.id }) {
                            self.items[index].status = .failed(text)
                        }
                    }
                    failure += 1
                }
            }

            let doneCount = success
            let failCount = failure
            await MainActor.run {
                self.isConverting = false
                self.convertingProgress = ""
                if failCount == 0 {
                    self.message = "完成 \(doneCount) 张。已保存到原照片旁边，重名自动加 -1、-2、-3。"
                } else {
                    self.message = "完成 \(doneCount) 张，失败 \(failCount) 张。原图没有被改动。"
                }
            }
        }
    }

    func revealOutputs() {
        let urls = items.compactMap(\.outputURL)
        guard !urls.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }
}

// MARK: - Interactive Preview-style Histogram

struct LevelsHistogramView: View {
    let bins: [Float]
    @Binding var blackPoint: Double
    @Binding var midtone: Double
    @Binding var whitePoint: Double
    let disabled: Bool
    let onCommit: () -> Void

    private let blackRange: ClosedRange<Double> = 0.0...0.45
    private let whiteRange: ClosedRange<Double> = 0.40...1.0
    private let midRange: ClosedRange<Double> = 0.60...1.50

    private var midHandleRatio: Double {
        // Maps gamma [0.60 ... 1.50] onto a handle position between blackPoint and whitePoint.
        let t = (midtone - midRange.lowerBound) / (midRange.upperBound - midRange.lowerBound)
        let clampedT = min(max(t, 0.08), 0.92)
        return blackPoint + (whitePoint - blackPoint) * clampedT
    }

    var body: some View {
        VStack(spacing: 4) {
            GeometryReader { geo in
                let width = max(geo.size.width, 1)
                let height = max(geo.size.height, 1)
                let blackX = CGFloat(blackPoint) * width
                let whiteX = CGFloat(whitePoint) * width

                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color(nsColor: .textBackgroundColor))

                    // Histogram bars
                    if bins.isEmpty {
                        Text("加入照片后显示色阶直方图")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        Canvas { ctx, size in
                            let barWidth = size.width / CGFloat(bins.count)
                            var path = Path()
                            path.move(to: CGPoint(x: 0, y: size.height))
                            for (index, val) in bins.enumerated() {
                                let x = CGFloat(index) * barWidth
                                let barH = CGFloat(val) * (size.height - 4)
                                path.addRect(CGRect(x: x, y: size.height - barH, width: max(barWidth, 1), height: barH))
                            }
                            ctx.fill(path, with: .color(Color.accentColor.opacity(0.65)))
                        }
                    }

                    // Clipped black region overlay
                    Rectangle()
                        .fill(Color.black.opacity(0.32))
                        .frame(width: max(0, blackX), height: height)

                    // Clipped white region overlay (bleed-through washout zone)
                    Rectangle()
                        .fill(Color.white.opacity(0.55))
                        .frame(width: max(0, width - whiteX), height: height)
                        .offset(x: whiteX)

                    // Guide lines
                    Rectangle()
                        .fill(Color.primary.opacity(0.45))
                        .frame(width: 1, height: height)
                        .offset(x: blackX)
                    Rectangle()
                        .fill(Color.accentColor)
                        .frame(width: 1.5, height: height)
                        .offset(x: whiteX)
                }
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(Color.secondary.opacity(0.3), lineWidth: 1)
                )
            }
            .frame(height: 76)

            // Draggable triangle handles below the histogram (just like Preview)
            GeometryReader { geo in
                let width = max(geo.size.width, 1)
                let blackX = CGFloat(blackPoint) * width
                let midX = CGFloat(midHandleRatio) * width
                let whiteX = CGFloat(whitePoint) * width

                ZStack(alignment: .topLeading) {
                    Color.clear

                    handleView(fill: Color(white: 0.2), stroke: Color.primary.opacity(0.6))
                        .position(x: blackX, y: 9)
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onChanged { value in
                                    guard !disabled else { return }
                                    let ratio = Double(value.location.x / width)
                                    let maxBlack = min(blackRange.upperBound, whitePoint - 0.08)
                                    blackPoint = min(max(ratio, blackRange.lowerBound), maxBlack)
                                    onCommit()
                                }
                        )

                    handleView(fill: Color(white: 0.55), stroke: Color.primary.opacity(0.5))
                        .position(x: midX, y: 9)
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onChanged { value in
                                    guard !disabled else { return }
                                    let ratio = Double(value.location.x / width)
                                    let span = max(whitePoint - blackPoint, 0.08)
                                    let t = min(max((ratio - blackPoint) / span, 0.0), 1.0)
                                    midtone = midRange.lowerBound + t * (midRange.upperBound - midRange.lowerBound)
                                    onCommit()
                                }
                        )

                    handleView(fill: Color.white, stroke: Color.accentColor)
                        .position(x: whiteX, y: 9)
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onChanged { value in
                                    guard !disabled else { return }
                                    let ratio = Double(value.location.x / width)
                                    let minWhite = max(whiteRange.lowerBound, blackPoint + 0.08)
                                    whitePoint = min(max(ratio, minWhite), whiteRange.upperBound)
                                    onCommit()
                                }
                        )
                }
            }
            .frame(height: 18)
            .opacity(disabled ? 0.45 : 1.0)
        }
    }

    private func handleView(fill: Color, stroke: Color) -> some View {
        TriangleHandle()
            .fill(fill)
            .overlay(TriangleHandle().stroke(stroke, lineWidth: 1.2))
            .frame(width: 12, height: 12)
            .shadow(color: .black.opacity(0.18), radius: 1, y: 1)
            .contentShape(Rectangle().inset(by: -6))
    }
}

struct TriangleHandle: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.midX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.midY))
        path.closeSubpath()
        return path
    }
}

// MARK: - Main ContentView (Preview-style Three-Pane Workspace)

struct ContentView: View {
    @StateObject private var model = AppModel()

    var body: some View {
        ZStack {
            HStack(spacing: 0) {
                sidebar
                Divider()
                previewStage
                Divider()
                inspector
            }

            if model.isTargeted {
                dropOverlay
            }
        }
        .frame(minWidth: 980, minHeight: 680)
        .background(Color(nsColor: .windowBackgroundColor))
        .onDrop(of: [.fileURL], isTargeted: $model.isTargeted, perform: handleDrop)
    }

    // MARK: Left Sidebar (File Queue)

    private var sidebar: some View {
        VStack(spacing: 0) {
            HStack {
                Text(model.items.isEmpty ? "照片列表" : "照片 (\(model.items.count))")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Button {
                    model.chooseFiles()
                } label: {
                    Image(systemName: "plus")
                }
                .buttonStyle(.borderless)
                .help("添加照片或文件夹")
                .disabled(model.isConverting)

                Button("清空") {
                    model.clear()
                }
                .buttonStyle(.borderless)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .disabled(model.items.isEmpty || model.isConverting)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            Divider()

            if model.items.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Image(systemName: "tray")
                        .font(.system(size: 24))
                        .foregroundStyle(.tertiary)
                    Text("还没有照片")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Text("拖进来即可预览")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(model.items) { item in
                            sidebarRow(for: item)
                        }
                    }
                    .padding(8)
                }
            }
        }
        .frame(width: 218)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.6))
    }

    private func sidebarRow(for item: PhotoItem) -> some View {
        let isSelected = model.selectedID == item.id
        return HStack(spacing: 9) {
            ZStack {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(Color.secondary.opacity(0.12))
                if let thumb = model.thumbnails[item.id] {
                    Image(nsImage: thumb)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else {
                    Image(systemName: "photo")
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 36, height: 48)
            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))

            VStack(alignment: .leading, spacing: 3) {
                Text(item.fileName)
                    .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                    .lineLimit(1)
                Text(shortStatus(for: item))
                    .font(.system(size: 10))
                    .foregroundStyle(statusColor(for: item))
                    .lineLimit(1)
                Text(sizeText(for: item))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 0)

            if !model.isConverting {
                Button {
                    model.removeItem(item.id)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .help("从列表移除")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isSelected ? Color.accentColor.opacity(0.16) : Color.clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(isSelected ? Color.accentColor.opacity(0.55) : Color.clear, lineWidth: 1)
        )
        .contentShape(Rectangle())
        .onTapGesture {
            model.select(item.id)
        }
    }

    // MARK: Center Preview Canvas (Like macOS Preview)

    private var previewStage: some View {
        VStack(spacing: 0) {
            previewToolbar
            Divider()
            ZStack {
                Color(nsColor: .underPageBackgroundColor)

                if model.selectedID == nil {
                    emptyCanvas
                } else {
                    imageCanvas
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 420)
    }

    private var previewToolbar: some View {
        HStack(spacing: 12) {
            if let item = model.selectedItem {
                Text(item.fileName)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
            } else {
                Text("照片缩小 · 实时预览")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.secondary)
            }

            if model.isUpdatingPreview {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.75)
            } else if !model.previewDimensionsText.isEmpty {
                Text(model.previewDimensionsText)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Picker("", selection: $model.displayMode) {
                ForEach(PreviewDisplayMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .frame(width: 196)
            .disabled(model.selectedID == nil)

            Divider()
                .frame(height: 16)

            HStack(spacing: 4) {
                Button {
                    model.zoomOut()
                } label: {
                    Image(systemName: "minus.magnifyingglass")
                }
                .buttonStyle(.borderless)
                .disabled(model.selectedID == nil)

                Button(model.isFitToWindow ? "适应" : "\(Int(model.zoomScale * 100))%") {
                    if model.isFitToWindow {
                        model.zoomActual()
                    } else {
                        model.zoomFit()
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .frame(minWidth: 52)
                .disabled(model.selectedID == nil)

                Button {
                    model.zoomIn()
                } label: {
                    Image(systemName: "plus.magnifyingglass")
                }
                .buttonStyle(.borderless)
                .disabled(model.selectedID == nil)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var emptyCanvas: some View {
        VStack(spacing: 14) {
            Image(systemName: "doc.viewfinder")
                .font(.system(size: 46, weight: .light))
                .foregroundStyle(.secondary)
            Text("把学习资料照片或文件夹拖到这里")
                .font(.system(size: 17, weight: .medium))
            Text("就像系统「预览」一样，拖进来后可以直接在右边调白场、曝光、对比度，实时看清去透字效果。")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
            Button("选择照片") {
                model.chooseFiles()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .padding(.top, 4)
        }
        .padding(36)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color(nsColor: .windowBackgroundColor).opacity(0.75))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.secondary.opacity(0.25), style: StrokeStyle(lineWidth: 1.5, dash: [8, 6]))
        )
        .padding(32)
    }

    @ViewBuilder
    private var imageCanvas: some View {
        switch model.displayMode {
        case .adjusted:
            singleImagePane(model.previewAdjusted ?? model.previewOriginal)
        case .original:
            singleImagePane(model.previewOriginal)
        case .split:
            HStack(spacing: 12) {
                labeledPane(title: "原图", image: model.previewOriginal)
                labeledPane(title: "转换效果", image: model.previewAdjusted)
            }
            .padding(16)
        }
    }

    @ViewBuilder
    private func singleImagePane(_ image: NSImage?) -> some View {
        if let image {
            if model.isFitToWindow {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .shadow(color: .black.opacity(0.22), radius: 10, y: 4)
                    .padding(20)
            } else {
                ScrollView([.horizontal, .vertical]) {
                    Image(nsImage: image)
                        .resizable()
                        .frame(
                            width: image.size.width * model.zoomScale * 0.65,
                            height: image.size.height * model.zoomScale * 0.65
                        )
                        .shadow(color: .black.opacity(0.22), radius: 10, y: 4)
                        .padding(24)
                }
            }
        } else {
            ProgressView("正在载入预览…")
        }
    }

    private func labeledPane(title: String, image: NSImage?) -> some View {
        VStack(spacing: 8) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
            if let image {
                if model.isFitToWindow {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
                } else {
                    ScrollView([.horizontal, .vertical]) {
                        Image(nsImage: image)
                            .resizable()
                            .frame(
                                width: image.size.width * model.zoomScale * 0.5,
                                height: image.size.height * model.zoomScale * 0.5
                            )
                            .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
                            .padding(8)
                    }
                }
            } else {
                Spacer()
                ProgressView()
                Spacer()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Right Inspector (Adjust Color & Convert)

    private var inspector: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    levelsCard
                    outputCard
                }
                .padding(14)
            }

            Divider()
            inspectorFooter
        }
        .frame(width: 332)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var levelsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Toggle("去透字（色阶与曝光）", isOn: $model.toneEnabled)
                    .font(.system(size: 13, weight: .semibold))
                    .disabled(model.isConverting)
                    .onChange(of: model.toneEnabled) { _ in
                        model.persistToneSettings()
                        model.scheduleTonePreview()
                    }
                Spacer()
                Button("恢复默认") {
                    model.resetToneSettings()
                }
                .buttonStyle(.borderless)
                .font(.system(size: 11))
                .foregroundStyle(Color.accentColor)
                .disabled(model.isConverting)
            }

            LevelsHistogramView(
                bins: model.histogram,
                blackPoint: $model.blackPoint,
                midtone: $model.midtone,
                whitePoint: $model.whitePoint,
                disabled: model.isConverting || !model.toneEnabled,
                onCommit: {
                    model.persistToneSettings()
                    model.scheduleTonePreview()
                }
            )

            Text("拖右侧白三角往左可洗掉背面浅字；若正面铅笔字变淡，往右退一点。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Divider()

            toneSlider("黑场", value: $model.blackPoint, range: 0.00...0.45, text: "\(Int(model.blackPoint * 100))") {
                model.clampLevels(changedBlack: true)
            }
            toneSlider("中间调", value: $model.midtone, range: 0.60...1.50, text: String(format: "%.2f", model.midtone))
            toneSlider("白场", value: $model.whitePoint, range: 0.40...1.00, text: "\(Int(model.whitePoint * 100))") {
                model.clampLevels(changedBlack: false)
            }

            Divider()

            toneSlider("曝光", value: $model.exposure, range: -0.40...1.20, text: String(format: "%.2f", model.exposure))
            toneSlider("对比度", value: $model.contrast, range: 0.85...1.55, text: String(format: "%.2f", model.contrast))
            toneSlider("清晰度", value: $model.clarity, range: 0.00...0.80, text: String(format: "%.2f", model.clarity))
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
    }

    private func toneSlider(
        _ title: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        text: String,
        onAdjust: (() -> Void)? = nil
    ) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 12))
                .frame(width: 44, alignment: .leading)
            Slider(value: value, in: range)
                .disabled(model.isConverting || !model.toneEnabled)
                .onChange(of: value.wrappedValue) { _ in
                    onAdjust?()
                    model.persistToneSettings()
                    model.scheduleTonePreview()
                }
            Text(text)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: 38, alignment: .trailing)
        }
    }

    private var outputCard: some View {
        VStack(alignment: .leading, spacing: 11) {
            Text("纸面与输出")
                .font(.system(size: 13, weight: .semibold))

            Toggle("裁纸、拉正", isOn: $model.enhance)
                .font(.system(size: 12))
                .disabled(model.isConverting)
                .onChange(of: model.enhance) { _ in
                    model.reloadPreviewBase()
                }

            Toggle("转成灰度（只适合纯黑字白纸）", isOn: $model.grayscale)
                .font(.system(size: 12))
                .disabled(model.isConverting)
                .onChange(of: model.grayscale) { _ in
                    model.scheduleTonePreview()
                }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Text("长边像素")
                    .font(.system(size: 12))
                Picker("长边", selection: $model.longEdge) {
                    Text("1600 更快").tag(1600)
                    Text("2000 日常").tag(2000)
                    Text("2400 小字").tag(2400)
                }
                .pickerStyle(.segmented)
                .disabled(model.isConverting)
                .onChange(of: model.longEdge) { _ in
                    model.scheduleTonePreview()
                }
            }

            HStack(spacing: 8) {
                Text("质量")
                    .font(.system(size: 12))
                    .frame(width: 44, alignment: .leading)
                Slider(value: $model.quality, in: 0.60...0.90, step: 0.05)
                    .disabled(model.isConverting)
                Text("\(Int(model.quality * 100))")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .frame(width: 30, alignment: .trailing)
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
    }

    private var inspectorFooter: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(model.message)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Button {
                model.convertAll()
            } label: {
                Text(convertButtonTitle)
                    .font(.system(size: 19, weight: .semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
            }
            .keyboardShortcut(.return, modifiers: [.command])
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(!model.canConvert)

            HStack {
                Button("在 Finder 中显示结果") {
                    model.revealOutputs()
                }
                .controlSize(.small)
                .disabled(!model.items.contains(where: { $0.outputURL != nil }))

                Spacer()

                Text("输出到原位置 · 不覆盖")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(14)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var convertButtonTitle: String {
        if model.isConverting {
            return model.convertingProgress.isEmpty ? "正在转换…" : model.convertingProgress
        }
        if model.items.count > 1 {
            return "转换全部（\(model.items.count) 张）"
        }
        return "转换"
    }

    private var dropOverlay: some View {
        ZStack {
            Color.accentColor.opacity(0.14)
                .ignoresSafeArea()
            VStack(spacing: 10) {
                Image(systemName: "arrow.down.doc.fill")
                    .font(.system(size: 38))
                    .foregroundStyle(Color.accentColor)
                Text("松开即可加入照片并预览")
                    .font(.system(size: 18, weight: .semibold))
            }
            .padding(.horizontal, 36)
            .padding(.vertical, 26)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.accentColor, lineWidth: 2)
            )
        }
    }

    // MARK: Helpers

    private func shortStatus(for item: PhotoItem) -> String {
        switch item.status {
        case .pending:
            return "待转换"
        case .converting:
            return "转换中…"
        case .done:
            return item.outputURL?.lastPathComponent ?? "已完成"
        case .failed(let reason):
            return reason
        }
    }

    private func statusColor(for item: PhotoItem) -> Color {
        switch item.status {
        case .pending: return .secondary
        case .converting: return .accentColor
        case .done: return .green
        case .failed: return .red
        }
    }

    private func sizeText(for item: PhotoItem) -> String {
        if let output = item.outputBytes {
            return "\(formatBytes(item.originalBytes)) → \(formatBytes(output))"
        }
        return formatBytes(item.originalBytes)
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        let group = DispatchGroup()
        var urls: [URL] = []
        let lock = NSLock()

        for provider in providers {
            group.enter()
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                defer { group.leave() }
                var url: URL?
                if let data = item as? Data {
                    url = URL(dataRepresentation: data, relativeTo: nil)
                } else if let value = item as? URL {
                    url = value
                } else if let value = item as? NSURL {
                    url = value as URL
                }
                if let url {
                    lock.lock()
                    urls.append(url)
                    lock.unlock()
                }
            }
        }

        group.notify(queue: .main) {
            model.add(urls: urls)
        }
        return true
    }
}

@main
struct PhotoShrinkApp: App {
    var body: some Scene {
        WindowGroup("照片缩小") {
            ContentView()
        }
        .defaultSize(width: 1180, height: 780)
        .windowResizability(.contentMinSize)
    }
}
