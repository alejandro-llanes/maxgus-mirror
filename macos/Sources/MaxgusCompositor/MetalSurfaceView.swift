import AppKit
import CoreVideo
import MaxgusProtocol
import Metal
import QuartzCore

/// Metal-backed `NSView` that uploads Wayland `wl_shm` BGRA/BGRX damage rects
/// directly into an `MTLTexture` and captures mouse/keyboard `NSEvent`s for Linux `evdev`.
@MainActor
public final class MetalSurfaceView: NSView {
    public var surfaceID: UInt32
    public var mapCommandToControl: Bool = true
    public var isPopupSurface: Bool
    public var onInputEvent: (@Sendable (DataMessage) -> Void)?
    public var onCloseShortcut: (() -> Void)?

    private let metalLayer = CAMetalLayer()
    private let device: MTLDevice?
    private let commandQueue: MTLCommandQueue?
    private let pipelineBGRA: MTLRenderPipelineState?
    private let pipelineBGRX: MTLRenderPipelineState?
    private var textureCache: CVMetalTextureCache?
    private var currentCVTexture: CVMetalTexture?
    private let videoDecoder = H264VideoToolboxDecoder()
    private var texture: MTLTexture?
    private var textureWidth: Int = 0
    private var textureHeight: Int = 0
    private var remoteLogicalWidth: Double = 0
    private var remoteLogicalHeight: Double = 0
    private var lastPixelFormat: String = "bgra8"
    private var trackingArea: NSTrackingArea?
    private var currentCursor: NSCursor = .arrow
    private var cursorHidden: Bool = false

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct VertexOut {
        float4 position [[position]];
        float2 uv;
    };

    vertex VertexOut fullscreen_vs(uint vid [[vertex_id]]) {
        const float2 positions[4] = {
            float2(-1.0,  1.0),
            float2( 1.0,  1.0),
            float2(-1.0, -1.0),
            float2( 1.0, -1.0)
        };
        const float2 uvs[4] = {
            float2(0.0, 0.0),
            float2(1.0, 0.0),
            float2(0.0, 1.0),
            float2(1.0, 1.0)
        };
        VertexOut out;
        out.position = float4(positions[vid], 0.0, 1.0);
        out.uv = uvs[vid];
        return out;
    }

    fragment float4 blit_bgra_fs(VertexOut in [[stage_in]],
                                 texture2d<float> tex [[texture(0)]]) {
        constexpr sampler s(mag_filter::linear, min_filter::linear);
        return tex.sample(s, in.uv);
    }

    fragment float4 blit_bgrx_fs(VertexOut in [[stage_in]],
                                 texture2d<float> tex [[texture(0)]]) {
        constexpr sampler s(mag_filter::linear, min_filter::linear);
        float4 c = tex.sample(s, in.uv);
        return float4(c.rgb, 1.0);
    }
    """

    public init(surfaceID: UInt32, frame: NSRect, isPopupSurface: Bool = false) {
        self.surfaceID = surfaceID
        self.isPopupSurface = isPopupSurface
        self.device = MTLCreateSystemDefaultDevice()
        self.commandQueue = device?.makeCommandQueue()

        var bgraPipe: MTLRenderPipelineState?
        var bgrxPipe: MTLRenderPipelineState?
        if let dev = device, let lib = try? dev.makeLibrary(source: Self.shaderSource, options: nil),
           let vs = lib.makeFunction(name: "fullscreen_vs"),
           let fsBGRA = lib.makeFunction(name: "blit_bgra_fs"),
           let fsBGRX = lib.makeFunction(name: "blit_bgrx_fs") {
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = vs
            desc.colorAttachments[0].pixelFormat = .bgra8Unorm

            desc.fragmentFunction = fsBGRA
            bgraPipe = try? dev.makeRenderPipelineState(descriptor: desc)

            desc.fragmentFunction = fsBGRX
            bgrxPipe = try? dev.makeRenderPipelineState(descriptor: desc)
        }
        self.pipelineBGRA = bgraPipe
        self.pipelineBGRX = bgrxPipe

        super.init(frame: frame)

        wantsLayer = true
        metalLayer.device = device
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = true
        metalLayer.isOpaque = !isPopupSurface
        metalLayer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2.0
        layer = metalLayer

        if let device {
            var cache: CVMetalTextureCache?
            if CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache) == kCVReturnSuccess {
                self.textureCache = cache
            }
        }
    }

    public func applyCursorShape(_ shape: String) {
        if shape == "none" {
            if !cursorHidden {
                NSCursor.hide()
                cursorHidden = true
            }
            return
        }
        if cursorHidden {
            NSCursor.unhide()
            cursorHidden = false
        }
        currentCursor = Self.nsCursor(for: shape)
        window?.invalidateCursorRects(for: self)
        currentCursor.set()
    }

    public override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: currentCursor)
    }

    private static func nsCursor(for shape: String) -> NSCursor {
        switch shape {
        case "pointer": .pointingHand
        case "text": .iBeam
        case "ew-resize": .resizeLeftRight
        case "ns-resize": .resizeUpDown
        case "grab": .openHand
        case "grabbing", "move": .closedHand
        case "crosshair": .crosshair
        case "not-allowed": .operationNotAllowed
        default: .arrow
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    public override var acceptsFirstResponder: Bool { true }

    /// Required so clicking inside `.nonactivatingPanel` popup menus/bubbles delivers
    /// `mouseDown`/`mouseUp` immediately on the first click without deactivating the parent window.
    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        // Popup `NSPanel`s use `.nonactivatingPanel` and never become the key window, so they
        // must track pointer hover via `.activeInActiveApp` rather than `.activeInKeyWindow`.
        let activeOption: NSTrackingArea.Options = isPopupSurface ? .activeInActiveApp : .activeInKeyWindow
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, activeOption, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    public override func layout() {
        super.layout()
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        metalLayer.contentsScale = scale
        metalLayer.drawableSize = CGSize(
            width: max(1, bounds.width * scale),
            height: max(1, bounds.height * scale)
        )
        renderCurrentTexture()
    }

    /// Uploads an already-decoded or LZ4-compressed `FrameUpdate` region directly into Metal.
    public func applyFrameUpdate(_ update: FrameUpdate, predecodedPixels: Data? = nil) {
        guard let device else { return }

        let rawPixels: Data
        if let predecodedPixels {
            rawPixels = predecodedPixels
        } else if update.compression == "lz4" {
            guard let decoded = try? LZ4Decoder.decompressPrependedSize(update.payload) else {
                return
            }
            rawPixels = decoded
        } else {
            rawPixels = update.payload
        }

        let w = Int(update.width)
        let h = Int(update.height)
        guard w > 0, h > 0 else { return }

        let rx = Int(update.rectX)
        let ry = Int(update.rectY)
        let rw = Int(update.rectW)
        let rh = Int(update.rectH)
        let stride = Int(update.stride)
        guard rx >= 0, ry >= 0, rw > 0, rh > 0,
              rx + rw <= w, ry + rh <= h,
              rawPixels.count >= stride * rh else {
            return
        }

        let isFullFrame = (rx == 0 && ry == 0 && rw == w && rh == h)
        if texture == nil || textureWidth != w || textureHeight != h {
            // Never allocate a fresh zero-filled black texture for a partial delta rect;
            // wait for a full-frame snapshot so newly created/resized windows never show
            // partial widgets floating on a black background.
            if !isFullFrame {
                return
            }
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm,
                width: w,
                height: h,
                mipmapped: false
            )
            desc.usage = [.shaderRead]
            desc.storageMode = .shared
            texture = device.makeTexture(descriptor: desc)
            textureWidth = w
            textureHeight = h
        }

        // If a VideoToolbox texture is currently displayed and a stray partial LZ4 delta arrives
        // out of order before the full-frame refresh, keep displaying the video frame until
        // the full LZ4 frame arrives so we never show stale pre-video pixels or black regions.
        if currentCVTexture != nil {
            if isFullFrame {
                currentCVTexture = nil
            } else {
                return
            }
        }

        guard let texture else { return }
        let effScale = Double(max(1, update.scale))
        remoteLogicalWidth = Double(w) / effScale
        remoteLogicalHeight = Double(h) / effScale
        lastPixelFormat = update.pixelFormat

        rawPixels.withUnsafeBytes { rawBuf in
            guard let basePtr = rawBuf.baseAddress else { return }
            texture.replace(
                region: MTLRegionMake2D(rx, ry, rw, rh),
                mipmapLevel: 0,
                withBytes: basePtr,
                bytesPerRow: stride
            )
        }

        renderCurrentTexture()
    }

    /// Hardware-decodes an H.264 or H.265/HEVC `VideoFrame` via Apple `VideoToolbox` into an
    /// `IOSurface`-backed `CVPixelBuffer` and binds it zero-copy into Metal via `CVMetalTextureCache`.
    public func applyVideoFrame(_ videoFrame: VideoFrame) {
        guard let pixelBuffer = try? videoDecoder.decodeAnnexB(
            videoFrame.payload,
            codec: videoFrame.codec,
            ptsMs: videoFrame.ptsMs
        ) else {
            return
        }
        applyDecodedPixelBuffer(pixelBuffer, scale: videoFrame.scale)
    }

    /// Presents an already-decoded `IOSurface`-backed `CVPixelBuffer` zero-copy into Metal
    /// (called on `MainActor` after off-main-thread `VideoToolbox` decoding).
    public func applyDecodedPixelBuffer(_ pixelBuffer: CVPixelBuffer, scale: UInt32 = 1) {
        guard let textureCache else { return }

        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        guard w > 0, h > 0 else { return }

        var cvTex: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            textureCache,
            pixelBuffer,
            nil,
            .bgra8Unorm,
            w,
            h,
            0,
            &cvTex
        )
        guard status == kCVReturnSuccess, let cvTex, let mtlTex = CVMetalTextureGetTexture(cvTex) else {
            return
        }

        currentCVTexture = cvTex
        texture = mtlTex
        textureWidth = w
        textureHeight = h
        let effScale = Double(max(1, scale))
        remoteLogicalWidth = Double(w) / effScale
        remoteLogicalHeight = Double(h) / effScale
        lastPixelFormat = "bgrx8"
        renderCurrentTexture()
    }

    private func renderCurrentTexture() {
        guard let texture,
              let commandQueue,
              let drawable = metalLayer.nextDrawable(),
              let pipeline = (lastPixelFormat == "bgra8" ? pipelineBGRA : pipelineBGRX),
              let cmdBuf = commandQueue.makeCommandBuffer() else {
            return
        }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(
            red: 0, green: 0, blue: 0, alpha: isPopupSurface ? 0 : 1
        )

        if let encoder = cmdBuf.makeRenderCommandEncoder(descriptor: pass) {
            encoder.setRenderPipelineState(pipeline)
            encoder.setFragmentTexture(texture, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            encoder.endEncoding()
        }

        cmdBuf.present(drawable)
        cmdBuf.commit()
    }

    // MARK: - NSEvent -> Wayland / evdev Input Capture

    private func eventTimeMs(_ event: NSEvent) -> UInt32 {
        UInt32(truncatingIfNeeded: UInt64(event.timestamp * 1000.0))
    }

    /// Maps an AppKit view-local point (origin bottom-left) to the exact Wayland surface
    /// logical coordinates (origin top-left) rendered at that pixel by the Metal fullscreen quad.
    /// When the macOS window is clamped or resized relative to the remote surface buffer,
    /// normalizing through `viewBounds` prevents vertical/horizontal pointer drift.
    public nonisolated static func mapPointToWayland(
        localPoint: CGPoint,
        viewBounds: CGRect,
        remoteLogicalSize: CGSize
    ) -> (x: Double, y: Double) {
        let bw = Double(viewBounds.width)
        let bh = Double(viewBounds.height)
        guard bw > 0, bh > 0 else { return (0, 0) }
        let normX = max(0.0, min(1.0, Double(localPoint.x - viewBounds.minX) / bw))
        let normY = max(0.0, min(1.0, Double(viewBounds.maxY - localPoint.y) / bh))
        let targetW = remoteLogicalSize.width > 0 ? Double(remoteLogicalSize.width) : bw
        let targetH = remoteLogicalSize.height > 0 ? Double(remoteLogicalSize.height) : bh
        return (normX * targetW, normY * targetH)
    }

    private func emitPointerMotion(_ event: NSEvent) {
        let pointInWindow: NSPoint
        if event.window === self.window {
            pointInWindow = event.locationInWindow
        } else if let win = self.window {
            let screenPt = event.window?.convertPoint(toScreen: event.locationInWindow) ?? NSEvent.mouseLocation
            pointInWindow = win.convertPoint(fromScreen: screenPt)
        } else {
            pointInWindow = event.locationInWindow
        }
        let local = convert(pointInWindow, from: nil)
        let (waylandX, waylandY) = Self.mapPointToWayland(
            localPoint: local,
            viewBounds: bounds,
            remoteLogicalSize: CGSize(width: remoteLogicalWidth, height: remoteLogicalHeight)
        )
        onInputEvent?(.pointerMotion(PointerMotion(
            surfaceID: surfaceID,
            xFixed: Int32((waylandX * 256.0).rounded()),
            yFixed: Int32((waylandY * 256.0).rounded()),
            timeMs: eventTimeMs(event)
        )))
    }

    private func emitPointerButton(_ event: NSEvent, pressed: Bool) {
        emitPointerMotion(event)
        onInputEvent?(.pointerButton(PointerButton(
            surfaceID: surfaceID,
            button: EvdevKeymap.evdevButton(for: event.buttonNumber),
            pressed: pressed,
            timeMs: eventTimeMs(event)
        )))
    }

    public override func mouseMoved(with event: NSEvent) { emitPointerMotion(event) }
    public override func mouseDragged(with event: NSEvent) { emitPointerMotion(event) }
    public override func rightMouseDragged(with event: NSEvent) { emitPointerMotion(event) }
    public override func otherMouseDragged(with event: NSEvent) { emitPointerMotion(event) }
    public override func mouseExited(with event: NSEvent) {
        onInputEvent?(.pointerLeave(PointerLeave(surfaceID: surfaceID)))
    }

    public override func mouseDown(with event: NSEvent) {
        if !isPopupSurface {
            window?.makeFirstResponder(self)
        }
        emitPointerButton(event, pressed: true)
    }
    public override func mouseUp(with event: NSEvent) { emitPointerButton(event, pressed: false) }
    public override func rightMouseDown(with event: NSEvent) { emitPointerButton(event, pressed: true) }
    public override func rightMouseUp(with event: NSEvent) { emitPointerButton(event, pressed: false) }
    public override func otherMouseDown(with event: NSEvent) { emitPointerButton(event, pressed: true) }
    public override func otherMouseUp(with event: NSEvent) { emitPointerButton(event, pressed: false) }

    public override func scrollWheel(with event: NSEvent) {
        // Trackpad precise deltas are already in points; mouse wheel ticks need scaling.
        let multiplier: CGFloat = event.hasPreciseScrollingDeltas ? 1.0 : 15.0
        let dx = -event.scrollingDeltaX * multiplier
        let dy = -event.scrollingDeltaY * multiplier
        onInputEvent?(.pointerAxis(PointerAxis(
            surfaceID: surfaceID,
            dxFixed: Int32((dx * 256.0).rounded()),
            dyFixed: Int32((dy * 256.0).rounded()),
            timeMs: eventTimeMs(event)
        )))
    }

    /// Intercepts macOS `Cmd+<key>` shortcuts before AppKit swallows them so
    /// `Cmd+C/V/X/A/Z/F/S/...` reach Linux apps cleanly as `Ctrl+<key>` (and
    /// avoids macOS's missing `keyUp` under Command by sending press + release).
    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.isKeyWindow == true,
              event.type == .keyDown,
              event.modifierFlags.contains(.command) else {
            return super.performKeyEquivalent(with: event)
        }

        if EvdevKeymap.isMacSystemShortcut(keyCode: event.keyCode, modifiers: event.modifierFlags) {
            return false
        }

        // Cmd+W closes the focused remote Linux window cleanly.
        if event.keyCode == 0x0D && !event.modifierFlags.contains(.shift) {
            onCloseShortcut?()
            return true
        }

        guard let code = EvdevKeymap.evdevKeycode(
            for: event.keyCode,
            mapCommandToControl: mapCommandToControl
        ) else {
            return super.performKeyEquivalent(with: event)
        }

        let t = eventTimeMs(event)
        emitModifiers(event.modifierFlags)
        onInputEvent?(.keyboardKey(KeyboardKey(
            surfaceID: surfaceID,
            keycode: code,
            pressed: true,
            timeMs: t
        )))
        // AppKit suppresses keyUp for non-modifier keys while Command is held;
        // synthesize release immediately so Wayland key repeat never gets stuck.
        onInputEvent?(.keyboardKey(KeyboardKey(
            surfaceID: surfaceID,
            keycode: code,
            pressed: false,
            timeMs: t &+ 1
        )))
        return true
    }

    public override func keyDown(with event: NSEvent) {
        // Wayland clients handle key repeat natively via wl_keyboard.repeat_info;
        // dropping macOS synthetic repeats prevents double/garbled characters.
        guard !event.isARepeat else { return }
        emitModifiers(event.modifierFlags)
        if let code = EvdevKeymap.evdevKeycode(
            for: event.keyCode,
            mapCommandToControl: mapCommandToControl
        ) {
            onInputEvent?(.keyboardKey(KeyboardKey(
                surfaceID: surfaceID,
                keycode: code,
                pressed: true,
                timeMs: eventTimeMs(event)
            )))
        }
    }

    public override func keyUp(with event: NSEvent) {
        emitModifiers(event.modifierFlags)
        if let code = EvdevKeymap.evdevKeycode(
            for: event.keyCode,
            mapCommandToControl: mapCommandToControl
        ) {
            onInputEvent?(.keyboardKey(KeyboardKey(
                surfaceID: surfaceID,
                keycode: code,
                pressed: false,
                timeMs: eventTimeMs(event)
            )))
        }
    }

    public override func flagsChanged(with event: NSEvent) {
        emitModifiers(event.modifierFlags)
    }

    private func emitModifiers(_ flags: NSEvent.ModifierFlags) {
        let (depressed, locked) = EvdevKeymap.xkbModifiers(
            from: flags,
            mapCommandToControl: mapCommandToControl
        )
        onInputEvent?(.keyboardModifiers(KeyboardModifiers(
            surfaceID: surfaceID,
            depressed: depressed,
            latched: 0,
            locked: locked,
            group: 0
        )))
    }
}
