import AppKit
import ImageIO
import QuartzCore

enum SpriteAtlasError: LocalizedError {
    case missingResource
    case decodeFailed
    case wrongDimensions(width: Int, height: Int)
    case missingFrame(state: PetAnimationState, column: Int)
    case orientationMismatch

    var errorDescription: String? {
        switch self {
        case .missingResource: return "找不到球球 v2 动画图集"
        case .decodeFailed: return "球球 v2 动画图集无法解码"
        case let .wrongDimensions(width, height): return "球球 v2 图集尺寸错误：\(width)×\(height)"
        case let .missingFrame(state, column): return "球球 v2 图集缺少 \(state.rawValue) 第 \(column) 帧"
        case .orientationMismatch: return "球球 v2 图集方向或 neutral 单元格不符合 8×11 约定"
        }
    }
}

struct SpriteAlphaMask {
    let width: Int
    let height: Int
    let pixels: [Bool]

    func contains(_ point: NSPoint, in bounds: NSRect) -> Bool {
        guard bounds.width > 0, bounds.height > 0, bounds.contains(point) else { return false }
        let x = min(width - 1, max(0, Int(point.x / bounds.width * CGFloat(width))))
        let y = min(height - 1, max(0, Int(point.y / bounds.height * CGFloat(height))))
        let direct = pixels[y * width + x]
        let flipped = pixels[(height - 1 - y) * width + x]
        return direct || flipped
    }
}

final class SpriteAtlas {
    static let columns = 8
    static let rows = 11
    static let cellWidth = 192
    static let cellHeight = 208

    private let image: CGImage
    private var clips: [PetAnimationState: [CGImage]] = [:]
    private var masks: [PetAnimationState: SpriteAlphaMask] = [:]
    let neutralFrame: CGImage
    let isFallback: Bool

    init(url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path) else { throw SpriteAtlasError.missingResource }
        let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options),
              let decoded = CGImageSourceCreateImageAtIndex(source, 0, options) else {
            throw SpriteAtlasError.decodeFailed
        }
        guard decoded.width == Self.columns * Self.cellWidth,
              decoded.height == Self.rows * Self.cellHeight else {
            throw SpriteAtlasError.wrongDimensions(width: decoded.width, height: decoded.height)
        }
        image = decoded
        isFallback = false

        guard let neutral = SpriteAtlas.crop(decoded, row: 0, column: 6) else {
            throw SpriteAtlasError.orientationMismatch
        }
        neutralFrame = neutral

        for state in PetAnimationState.allCases {
            var frames: [CGImage] = []
            for column in 0..<state.frameCount {
                guard let frame = SpriteAtlas.crop(decoded, row: state.row, column: column),
                      SpriteAtlas.hasVisiblePixels(frame) else {
                    throw SpriteAtlasError.missingFrame(state: state, column: column)
                }
                frames.append(frame)
            }
            clips[state] = frames
            masks[state] = SpriteAtlas.unionMask(frames, dilation: 3)
        }

        // Top-down crop orientation is part of the approved atlas contract:
        // r0c7 is blank and the last direction cell r10c7 is populated.
        guard let blank = SpriteAtlas.crop(decoded, row: 0, column: 7),
              let last = SpriteAtlas.crop(decoded, row: 10, column: 7),
              !SpriteAtlas.hasVisiblePixels(blank),
              SpriteAtlas.hasVisiblePixels(last),
              SpriteAtlas.hasVisiblePixels(neutral) else {
            throw SpriteAtlasError.orientationMismatch
        }
    }

    init(staticImageURL url: URL) throws {
        let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options),
              let decoded = CGImageSourceCreateImageAtIndex(source, 0, options) else {
            throw SpriteAtlasError.decodeFailed
        }
        image = decoded
        neutralFrame = decoded
        isFallback = true
        for state in PetAnimationState.allCases {
            clips[state] = Array(repeating: decoded, count: state.frameCount)
            masks[state] = SpriteAtlas.unionMask([decoded], dilation: 3)
        }
    }

    func frame(for state: PetAnimationState, column: Int) -> CGImage {
        let frames = clips[state] ?? clips[.idle]!
        return frames[min(max(column, 0), frames.count - 1)]
    }

    func mask(for state: PetAnimationState) -> SpriteAlphaMask {
        masks[state] ?? masks[.idle]!
    }

    private static func crop(_ image: CGImage, row: Int, column: Int) -> CGImage? {
        image.cropping(to: CGRect(
            x: column * cellWidth,
            y: row * cellHeight,
            width: cellWidth,
            height: cellHeight
        ))
    }

    private static func rgbaBytes(_ image: CGImage) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: cellWidth * cellHeight * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        bytes.withUnsafeMutableBytes { raw in
            guard let context = CGContext(
                data: raw.baseAddress,
                width: cellWidth,
                height: cellHeight,
                bitsPerComponent: 8,
                bytesPerRow: cellWidth * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return }
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: cellWidth, height: cellHeight))
        }
        return bytes
    }

    private static func hasVisiblePixels(_ image: CGImage) -> Bool {
        let bytes = rgbaBytes(image)
        return stride(from: 3, to: bytes.count, by: 4).contains { bytes[$0] >= 16 }
    }

    private static func unionMask(_ images: [CGImage], dilation: Int) -> SpriteAlphaMask {
        var mask = [Bool](repeating: false, count: cellWidth * cellHeight)
        for image in images {
            let bytes = rgbaBytes(image)
            for index in 0..<(cellWidth * cellHeight) where bytes[index * 4 + 3] >= 16 {
                mask[index] = true
            }
        }
        guard dilation > 0 else { return SpriteAlphaMask(width: cellWidth, height: cellHeight, pixels: mask) }
        var expanded = mask
        for y in 0..<cellHeight {
            for x in 0..<cellWidth where mask[y * cellWidth + x] {
                for dy in -dilation...dilation {
                    for dx in -dilation...dilation where dx * dx + dy * dy <= dilation * dilation {
                        let nx = x + dx, ny = y + dy
                        if nx >= 0, nx < cellWidth, ny >= 0, ny < cellHeight {
                            expanded[ny * cellWidth + nx] = true
                        }
                    }
                }
            }
        }
        return SpriteAlphaMask(width: cellWidth, height: cellHeight, pixels: expanded)
    }

    func writeQASheet(to url: URL) throws {
        let displayWidth: CGFloat = 140
        let displayHeight = ceil(displayWidth * CGFloat(Self.cellHeight) / CGFloat(Self.cellWidth))
        let labelHeight: CGFloat = 22
        let cell = NSSize(width: displayWidth, height: displayHeight + labelHeight)
        let canvas = NSImage(size: NSSize(width: cell.width * 3, height: cell.height * 3))
        canvas.lockFocus()
        NSColor(calibratedWhite: 0.12, alpha: 1).setFill()
        NSBezierPath(rect: NSRect(origin: .zero, size: canvas.size)).fill()
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        for (index, state) in PetAnimationState.allCases.enumerated() {
            let column = index % 3
            let row = 2 - index / 3
            let origin = NSPoint(x: CGFloat(column) * cell.width, y: CGFloat(row) * cell.height)
            NSImage(cgImage: frame(for: state, column: 0), size: .zero).draw(
                in: NSRect(x: origin.x, y: origin.y + labelHeight, width: displayWidth, height: displayHeight),
                from: .zero,
                operation: .sourceOver,
                fraction: 1
            )
            state.rawValue.draw(
                in: NSRect(x: origin.x, y: origin.y + 3, width: displayWidth, height: labelHeight),
                withAttributes: [
                    .font: NSFont.systemFont(ofSize: 12, weight: .medium),
                    .foregroundColor: NSColor.white,
                    .paragraphStyle: paragraph
                ]
            )
        }
        canvas.unlockFocus()
        guard let tiff = canvas.tiffRepresentation,
              let representation = NSBitmapImageRep(data: tiff),
              let png = representation.representation(using: .png, properties: [:]) else {
            throw SpriteAtlasError.decodeFailed
        }
        try png.write(to: url, options: .atomic)
    }
}

final class PetPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

enum PetPlaybackMode: Equatable {
    case still
    case looping
    case once
}

final class PetSpriteView: NSView {
    let atlas: SpriteAtlas
    private(set) var animation: PetAnimationState = .idle
    private var clipStartedAt = ProcessInfo.processInfo.systemUptime
    private(set) var displayedColumn = -1
    private var isShowingStill = false
    private(set) var playbackMode: PetPlaybackMode = .looping
    private(set) var motionEnabled = true
    private var animationTimer: Timer?
    private(set) var isManualDragging = false
    private var mouseDownScreenPoint = NSPoint.zero
    private var mouseDownWindowOrigin = NSPoint.zero

    var onClick: (() -> Void)?
    var onDragBegan: (() -> Void)?
    var onDragMoved: (() -> Void)?
    var onDragEnded: (() -> Void)?

    init(frame: NSRect, atlas: SpriteAtlas) {
        self.atlas = atlas
        super.init(frame: frame)
        wantsLayer = true
        layer?.contentsGravity = .resizeAspect
        layer?.magnificationFilter = .linear
        layer?.minificationFilter = .trilinear
        layer?.masksToBounds = false
        updateFrame(force: true)
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            self?.updateFrame()
        }
        RunLoop.main.add(timer, forMode: .common)
        animationTimer = timer
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit { animationTimer?.invalidate() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func setMotionEnabled(_ value: Bool) {
        guard value != motionEnabled else { return }
        motionEnabled = value
        if !value { showNeutral() }
    }

    func setAnimation(_ value: PetAnimationState, restart: Bool = false) {
        startAnimation(value, mode: .looping, restart: restart)
    }

    func playOnce(_ value: PetAnimationState, restart: Bool = false) {
        startAnimation(value, mode: .once, restart: restart)
    }

    private func startAnimation(_ value: PetAnimationState, mode: PetPlaybackMode, restart: Bool) {
        guard motionEnabled else {
            showNeutral()
            return
        }
        guard value != animation || restart || isShowingStill || playbackMode != mode else { return }
        animation = value
        isShowingStill = false
        playbackMode = mode
        clipStartedAt = ProcessInfo.processInfo.systemUptime
        displayedColumn = -1
        updateFrame(force: true)
    }

    func showStill(_ value: PetAnimationState) {
        let column = value == .idle ? 6 : 0
        guard animation != value || !isShowingStill || displayedColumn != column else { return }
        animation = value
        isShowingStill = true
        playbackMode = .still
        displayedColumn = column
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.contents = value == .idle ? atlas.neutralFrame : atlas.frame(for: value, column: column)
        CATransaction.commit()
    }

    func showNeutral() { showStill(.idle) }

    func containsSprite(at point: NSPoint) -> Bool {
        atlas.mask(for: animation).contains(point, in: bounds)
    }

    private func updateFrame(force: Bool = false) {
        guard !isShowingStill else { return }
        let durations = animation.frameDurations
        let cycle = durations.reduce(0, +)
        var cursor = ProcessInfo.processInfo.systemUptime - clipStartedAt
        if cycle > 0 {
            switch playbackMode {
            case .looping:
                cursor.formTruncatingRemainder(dividingBy: cycle)
            case .once:
                cursor = min(cursor, cycle)
            case .still:
                return
            }
        }
        var column = 0
        for (index, duration) in durations.enumerated() {
            if cursor < duration { column = index; break }
            cursor -= duration
            column = index
        }
        guard force || column != displayedColumn else { return }
        displayedColumn = column
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.contents = atlas.frame(for: animation, column: column)
        CATransaction.commit()
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard containsSprite(at: point), let window else { return }
        mouseDownScreenPoint = NSEvent.mouseLocation
        mouseDownWindowOrigin = window.frame.origin
        isManualDragging = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window else { return }
        let current = NSEvent.mouseLocation
        let dx = current.x - mouseDownScreenPoint.x
        let dy = current.y - mouseDownScreenPoint.y
        if !isManualDragging, hypot(dx, dy) > 4 {
            isManualDragging = true
            onDragBegan?()
        }
        guard isManualDragging else { return }
        window.setFrameOrigin(NSPoint(x: mouseDownWindowOrigin.x + dx, y: mouseDownWindowOrigin.y + dy))
        if abs(dx) > 1 { setAnimation(dx > 0 ? .runningRight : .runningLeft) }
        onDragMoved?()
    }

    override func mouseUp(with event: NSEvent) {
        if isManualDragging {
            isManualDragging = false
            onDragEnded?()
        } else {
            onClick?()
        }
    }
}
