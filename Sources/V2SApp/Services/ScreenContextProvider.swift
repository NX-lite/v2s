import AppKit
import CoreGraphics
import CoreImage
import Foundation
import ScreenCaptureKit
import Vision

enum ScreenCaptureOutcome: Equatable, Sendable {
    case captured(Data)
    case permissionNeeded
    case failed
}

enum ScreenCaptureImageOutcome: Sendable {
    case captured(fullImage: CGImage, pngData: Data)
    case permissionNeeded
    case failed
}

protocol ScreenCapturing: Sendable {
    func captureCurrentDisplayPNG() async -> ScreenCaptureOutcome
}

protocol ScreenImageCapturing: ScreenCapturing {
    func captureCurrentDisplay() async -> ScreenCaptureImageOutcome
}

protocol TextRecognizing: Sendable {
    func recognizeText(from pngData: Data) async -> String?
    func recognizeText(from cgImage: CGImage) async -> String?
}

extension TextRecognizing {
    func recognizeText(from cgImage: CGImage) async -> String? {
        guard let pngData = NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:]) else {
            return nil
        }
        return await recognizeText(from: pngData)
    }
}

struct ScreenDescriptor: Equatable, Sendable {
    let displayID: CGDirectDisplayID
    let frame: CGRect
    let backingScaleFactor: CGFloat
}

struct ScreenPixelSize: Equatable, Sendable {
    let width: Int
    let height: Int
}

enum ScreenCaptureGeometry {
    static func screen(containing point: CGPoint, in screens: [ScreenDescriptor]) -> ScreenDescriptor? {
        screens.first { $0.frame.contains(point) }
    }

    static func pixelSize(
        logicalWidth: CGFloat,
        logicalHeight: CGFloat,
        backingScaleFactor: CGFloat
    ) -> ScreenPixelSize {
        let scale = backingScaleFactor.isFinite ? max(1, backingScaleFactor) : 1
        return ScreenPixelSize(
            width: pixelDimension(logicalWidth, scale: scale),
            height: pixelDimension(logicalHeight, scale: scale)
        )
    }

    private static func pixelDimension(_ logicalDimension: CGFloat, scale: CGFloat) -> Int {
        guard logicalDimension.isFinite, logicalDimension > 0 else { return 1 }
        return max(1, Int((logicalDimension * scale).rounded(.toNearestOrAwayFromZero)))
    }
}

struct OCRTextCandidate: Equatable, Sendable {
    let text: String
    let boundingBox: CGRect
    let originalIndex: Int
}

enum OCRCandidateOrdering {
    private static let rowTolerance: CGFloat = 0.01

    static func ordered(_ candidates: [OCRTextCandidate]) -> [OCRTextCandidate] {
        let verticallySorted = candidates.sorted(by: isAbove)
        var rowAnchors = [CGFloat]()
        var rows = [[OCRTextCandidate]]()

        for candidate in verticallySorted {
            if let rowIndex = rowAnchors.firstIndex(where: { abs($0 - candidate.boundingBox.midY) <= rowTolerance }) {
                rows[rowIndex].append(candidate)
            } else {
                rowAnchors.append(candidate.boundingBox.midY)
                rows.append([candidate])
            }
        }

        return rows.flatMap { $0.sorted(by: isBeforeWithinRow) }
    }

    private static func isAbove(_ lhs: OCRTextCandidate, _ rhs: OCRTextCandidate) -> Bool {
        if lhs.boundingBox.midY != rhs.boundingBox.midY {
            return lhs.boundingBox.midY > rhs.boundingBox.midY
        }
        if lhs.boundingBox.minX != rhs.boundingBox.minX {
            return lhs.boundingBox.minX < rhs.boundingBox.minX
        }
        return lhs.originalIndex < rhs.originalIndex
    }

    private static func isBeforeWithinRow(_ lhs: OCRTextCandidate, _ rhs: OCRTextCandidate) -> Bool {
        if lhs.boundingBox.minX != rhs.boundingBox.minX {
            return lhs.boundingBox.minX < rhs.boundingBox.minX
        }
        return lhs.originalIndex < rhs.originalIndex
    }
}

struct ScreenContext: Equatable, Sendable {
    let pngData: Data?
    let ocrText: String?
    let status: ScreenContextStatus
}

enum ScreenContextStatus: Equatable, Sendable {
    case unknown
    case ready
    case permissionNeeded
    case captureFailed
    case ocrFailed
    case screenshotSent
    case providerRejectedImage

    var isWarning: Bool {
        switch self {
        case .permissionNeeded, .captureFailed, .ocrFailed, .providerRejectedImage:
            true
        case .unknown, .ready, .screenshotSent:
            false
        }
    }
}

struct ScreenContextProvider: Sendable {
    let capture: any ScreenCapturing
    let recognizer: any TextRecognizing

    func current() async -> ScreenContext {
        if let imageCapture = capture as? any ScreenImageCapturing {
            switch await imageCapture.captureCurrentDisplay() {
            case .captured(let fullImage, let pngData):
                return await makeScreenContext(pngData: pngData) {
                    await recognizer.recognizeText(from: fullImage)
                }
            case .permissionNeeded:
                return ScreenContext(pngData: nil, ocrText: nil, status: .permissionNeeded)
            case .failed:
                return ScreenContext(pngData: nil, ocrText: nil, status: .captureFailed)
            }
        }

        switch await capture.captureCurrentDisplayPNG() {
        case .captured(let pngData):
            return await makeScreenContext(pngData: pngData) {
                await recognizer.recognizeText(from: pngData)
            }
        case .permissionNeeded:
            return ScreenContext(pngData: nil, ocrText: nil, status: .permissionNeeded)
        case .failed:
            return ScreenContext(pngData: nil, ocrText: nil, status: .captureFailed)
        }
    }

    private func makeScreenContext(
        pngData: Data,
        recognize: () async -> String?
    ) async -> ScreenContext {
        guard let ocrText = await recognize() else {
            return ScreenContext(pngData: pngData, ocrText: nil, status: .ocrFailed)
        }
        return ScreenContext(pngData: pngData, ocrText: ocrText, status: .ready)
    }
}

struct SystemScreenCapturer: ScreenImageCapturing {
    static let screenshotMaxLongestEdge = 1600

    static func downscaledImage(_ image: CGImage, maxLongestEdge: Int = screenshotMaxLongestEdge) -> CGImage {
        let width = image.width
        let height = image.height
        let longestEdge = max(width, height)
        guard maxLongestEdge > 0, longestEdge > maxLongestEdge, width > 0, height > 0 else {
            return image
        }

        let scale = Double(maxLongestEdge) / Double(longestEdge)
        let targetWidth = max(1, Int((Double(width) * scale).rounded()))
        let targetHeight = max(1, Int((Double(height) * scale).rounded()))

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        guard let context = CGContext(
            data: nil,
            width: targetWidth,
            height: targetHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return image
        }

        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
        return context.makeImage() ?? image
    }

    func captureCurrentDisplayPNG() async -> ScreenCaptureOutcome {
        switch await captureCurrentDisplay() {
        case .captured(_, let pngData):
            return .captured(pngData)
        case .permissionNeeded:
            return .permissionNeeded
        case .failed:
            return .failed
        }
    }

    func captureCurrentDisplay() async -> ScreenCaptureImageOutcome {
        guard CGPreflightScreenCaptureAccess() else {
            guard CGRequestScreenCaptureAccess() else {
                return .permissionNeeded
            }
            return .failed
        }

        let selection = await MainActor.run { currentScreenSelection() }

        do {
            let content = try await SCShareableContent.excludingDesktopWindows(
                false,
                onScreenWindowsOnly: true
            )
            let display = content.displays.first(where: { $0.displayID == selection.preferred?.displayID })
                ?? content.displays.first(where: { $0.displayID == selection.mainDisplayID })
                ?? content.displays.first
            guard let display,
                  let screen = selection.screens.first(where: { $0.displayID == display.displayID })
            else { return .failed }

            let configuration = SCStreamConfiguration()
            let pixelSize = ScreenCaptureGeometry.pixelSize(
                logicalWidth: screen.frame.width,
                logicalHeight: screen.frame.height,
                backingScaleFactor: screen.backingScaleFactor
            )
            configuration.width = pixelSize.width
            configuration.height = pixelSize.height
            configuration.showsCursor = true

            let image = try await SCScreenshotManager.captureImage(
                contentFilter: SCContentFilter(display: display, excludingWindows: []),
                configuration: configuration
            )
            // Keep Retina resolution for OCR while bounding the PNG payload sent to vision models.
            let screenshotImage = Self.downscaledImage(image, maxLongestEdge: Self.screenshotMaxLongestEdge)
            guard let pngData = NSBitmapImageRep(cgImage: screenshotImage).representation(using: .png, properties: [:]) else {
                return .failed
            }
            return .captured(fullImage: image, pngData: pngData)
        } catch {
            return .failed
        }
    }

    @MainActor private func currentScreenSelection() -> ScreenSelection {
        let screens: [ScreenDescriptor] = NSScreen.screens.compactMap { screen -> ScreenDescriptor? in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                return nil
            }
            return ScreenDescriptor(
                displayID: number.uint32Value,
                frame: screen.frame,
                backingScaleFactor: screen.backingScaleFactor
            )
        }
        let mainDisplayID = (NSScreen.main?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
            ?? CGMainDisplayID()
        let fallback = screens.first(where: { $0.displayID == mainDisplayID }) ?? screens.first
        let preferred = ScreenCaptureGeometry.screen(containing: NSEvent.mouseLocation, in: screens) ?? fallback
        return ScreenSelection(screens: screens, preferred: preferred, mainDisplayID: mainDisplayID)
    }
}

private struct ScreenSelection: Sendable {
    let screens: [ScreenDescriptor]
    let preferred: ScreenDescriptor?
    let mainDisplayID: CGDirectDisplayID
}

struct VisionTextRecognizer: TextRecognizing {
    func recognizeText(from pngData: Data) async -> String? {
        await recognizeText {
            guard let image = CIImage(data: pngData) else { return nil }
            return VNImageRequestHandler(ciImage: image, options: [:])
        }
    }

    func recognizeText(from cgImage: CGImage) async -> String? {
        await recognizeText {
            VNImageRequestHandler(cgImage: cgImage, options: [:])
        }
    }

    private func recognizeText(
        makeHandler: @Sendable @escaping () -> VNImageRequestHandler?
    ) async -> String? {
        await Task.detached(priority: .userInitiated) {
            guard let handler = makeHandler() else { return nil }

            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true
            request.automaticallyDetectsLanguage = true

            do {
                try handler.perform([request])
                guard let observations = request.results else {
                    return nil
                }
                let candidates = observations.enumerated().compactMap { index, observation -> OCRTextCandidate? in
                    guard let text = observation.topCandidates(1).first?.string else { return nil }
                    return OCRTextCandidate(text: text, boundingBox: observation.boundingBox, originalIndex: index)
                }
                let text = OCRCandidateOrdering.ordered(candidates)
                    .map(\.text)
                    .joined(separator: "\n")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return text.isEmpty ? nil : text
            } catch {
                return nil
            }
        }.value
    }
}
