import CryptoKit
import Foundation
import MaxgusCompositor
import MaxgusProtocol
import MaxgusTransport
import Testing

@Suite("Control Plane & Wayland Wire Tests")
struct ControlPlaneTests {
    @Test("Roundtrip Hello envelope")
    func roundtripHello() throws {
        let env = ControlEnvelope(
            requestID: 1,
            message: .hello(Hello(
                clientName: "maxgus-mirror-macos",
                clientVersion: "0.1.0",
                capabilities: ["wl_shm_lz4", "clipboard"]
            ))
        )

        let frame = try ControlPlaneCodec.encodeFrame(env)
        let decoded = try ControlPlaneCodec.decodeFrame(frame)
        #expect(decoded == env)
    }

    @Test("Binary payload encodes as CBOR byte string (major type 2)")
    func roundtripBinaryPayload() throws {
        let pngMagic = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let env = ControlEnvelope(
            requestID: 42,
            message: .appIcon(AppIcon(
                appID: "org.kde.konsole",
                mimeType: "image/png",
                data: pngMagic
            ))
        )

        let frame = try ControlPlaneCodec.encodeFrame(env)
        let decoded = try ControlPlaneCodec.decodeFrame(frame)
        #expect(decoded == env)

        var expectedSequence = Data([0x48])
        expectedSequence.append(pngMagic)
        #expect(frame.range(of: expectedSequence) != nil)
    }

    @Test("Golden Heartbeat wire vector matches Rust ciborium byte-for-byte")
    func goldenHeartbeatWireVectorMatchesRust() throws {
        let env = ControlEnvelope(
            requestID: 7,
            message: .heartbeat(Heartbeat(timestampMs: 1_700_000_000_000))
        )

        let frame = try ControlPlaneCodec.encodeFrame(env)
        let actualHex = frame.map { String(format: "%02x", $0) }.joined()
        let expectedHex =
            "00000040"
            + "a3"
            + "6776657273696f6e" + "01"
            + "6a726571756573745f6964" + "07"
            + "676d657373616765"
            + "a1"
            + "69686561727462656174"
            + "a1"
            + "6c74696d657374616d705f6d73"
            + "1b0000018bcfe56800"

        #expect(actualHex == expectedHex)
        let decoded = try ControlPlaneCodec.decodeFrame(frame)
        #expect(decoded == env)
    }

    @Test("Rejects oversized frame header")
    func rejectsOversizedFrame() {
        var lenBE = UInt32(ProtocolConstants.maxFrameSize + 1).bigEndian
        let header = withUnsafeBytes(of: &lenBE) { Data($0) }
        #expect(throws: ControlPlaneError.frameTooLarge(ProtocolConstants.maxFrameSize + 1)) {
            _ = try ControlPlaneCodec.decodeFrame(header)
        }
    }

    @Test("Wayland wire header roundtrip and fractional scale conversion")
    func waylandWireAndScale() throws {
        let header = WaylandMessageHeader(objectID: 3, opcode: 2, size: 16)
        let encoded = header.encode()
        #expect(encoded.count == 8)
        let decoded = try #require(WaylandMessageHeader.decode(from: encoded))
        #expect(decoded == header)

        #expect(WaylandScale.toFixed120(2.0) == 240)
        #expect(WaylandScale.fromFixed120(180) == 1.5)
    }

    @Test("Pairing frame roundtrip and PKCS#10 P-256 CSR generation")
    func pairingAndPKCS10CSR() throws {
        let key = P256.Signing.PrivateKey()
        let csrDER = try PKCS10Builder.createP256CSR(commonName: "maxgus-test-mac", privateKey: key)

        // ASN.1 SEQUENCE tag (0x30) + reasonable P-256 PKCS#10 DER size
        #expect(csrDER.first == 0x30)
        #expect(csrDER.count > 180)

        let req = PairMessage.pairRequest(PairRequest(
            token: "ABCD-EFGH-JKLM-NPQR",
            clientName: "maxgus-test-mac",
            csrDER: csrDER
        ))
        let frame = try PairingCodec.encodeFrame(req)
        let decoded = try PairingCodec.decodeFrame(frame)
        #expect(decoded == req)
    }

    @Test("Data Plane frame roundtrip, LZ4 decompression, and evdev keymap")
    func dataPlaneLZ4AndEvdev() throws {
        // Compress 64 zero-padded/repeating bytes using raw LZ4 block + 4-byte LE size prefix
        // (exact format produced by Rust's lz4_flex::compress_prepend_size):
        // 16 bytes of 0xAA: literal 0xAA, match offset=1 length=10+4=14? Simpler:
        // 16 literal bytes (token 0xF0, extra len 0x01 = 16 literals, no match)
        var rawBlock = Data([16, 0, 0, 0, 0xF0, 0x01])
        let expected = Data(repeating: 0x5A, count: 16)
        rawBlock.append(expected)
        let decompressed = try LZ4Decoder.decompressPrependedSize(rawBlock)
        #expect(decompressed == expected)

        let update = DataMessage.frameUpdate(FrameUpdate(
            surfaceID: 1,
            width: 2,
            height: 2,
            stride: 8,
            scale: 2,
            pixelFormat: "bgra8",
            rectX: 0,
            rectY: 0,
            rectW: 2,
            rectH: 2,
            compression: "lz4",
            payload: rawBlock
        ))
        let encoded = try DataPlaneCodec.encodeFrame(update)
        let decoded = try DataPlaneCodec.decodeFrame(encoded)
        #expect(decoded == update)

        let motion = DataMessage.pointerMotion(PointerMotion(
            surfaceID: 1,
            xFixed: -512,
            yFixed: 25600,
            timeMs: 999
        ))
        let encodedMotion = try DataPlaneCodec.encodeFrame(motion)
        #expect(try DataPlaneCodec.decodeFrame(encodedMotion) == motion)

        #expect(EvdevKeymap.evdevKeycode(for: 0x00) == 30) // A -> KEY_A
        #expect(EvdevKeymap.evdevKeycode(for: 0x24) == 28) // Return -> KEY_ENTER
        #expect(EvdevKeymap.evdevButton(for: 0) == EvdevKeymap.btnLeft)

        // Cmd -> Ctrl ergonomics mapping & macOS system shortcut preservation
        #expect(EvdevKeymap.evdevKeycode(for: 0x37, mapCommandToControl: true) == 29)  // KEY_LEFTCTRL
        #expect(EvdevKeymap.evdevKeycode(for: 0x37, mapCommandToControl: false) == 125) // KEY_LEFTMETA
        #expect(EvdevKeymap.xkbModifiers(from: [.command], mapCommandToControl: true).depressed == 4)
        #expect(EvdevKeymap.xkbModifiers(from: [.command], mapCommandToControl: false).depressed == 64)
        #expect(EvdevKeymap.isMacSystemShortcut(keyCode: 0x0C, modifiers: [.command]) == true) // Cmd+Q
        #expect(EvdevKeymap.isMacSystemShortcut(keyCode: 0x08, modifiers: [.command]) == false) // Cmd+C

        // ClipboardUpdate, PointerLeave, and WindowHints Data Plane framing
        let cbMsg = DataMessage.clipboardUpdate(DataClipboardUpdate(
            mimeType: "text/plain;charset=utf-8",
            data: Data("hello linux".utf8)
        ))
        #expect(try DataPlaneCodec.decodeFrame(try DataPlaneCodec.encodeFrame(cbMsg)) == cbMsg)

        let leaveMsg = DataMessage.pointerLeave(PointerLeave(surfaceID: 7))
        #expect(try DataPlaneCodec.decodeFrame(try DataPlaneCodec.encodeFrame(leaveMsg)) == leaveMsg)

        let hintsMsg = DataMessage.windowHints(WindowHints(
            surfaceID: 7, minWidth: 320, minHeight: 240, maxWidth: 0, maxHeight: 0
        ))
        #expect(try DataPlaneCodec.decodeFrame(try DataPlaneCodec.encodeFrame(hintsMsg)) == hintsMsg)

        let popupMsg = DataMessage.popupOpened(PopupOpened(
            surfaceID: 9, parentSurfaceID: 1, x: 40, y: 28, width: 220, height: 180
        ))
        #expect(try DataPlaneCodec.decodeFrame(try DataPlaneCodec.encodeFrame(popupMsg)) == popupMsg)

        let cursorMsg = DataMessage.cursorShape(CursorShape(shape: "pointer"))
        #expect(try DataPlaneCodec.decodeFrame(try DataPlaneCodec.encodeFrame(cursorMsg)) == cursorMsg)

        let modeMsg = DataMessage.setStreamMode(SetStreamMode(mode: "h264"))
        #expect(try DataPlaneCodec.decodeFrame(try DataPlaneCodec.encodeFrame(modeMsg)) == modeMsg)

        let sampleAnnexB = Data([0x00, 0x00, 0x00, 0x01, 0x67, 0x42, 0x00, 0x1E, 0x00, 0x00, 0x00, 0x01, 0x68, 0xCE, 0x3C, 0x80])
        let nalus = H264VideoToolboxDecoder.splitAnnexBNALUs(sampleAnnexB)
        #expect(nalus.count == 2)
        #expect(nalus[0].first == 0x67) // SPS
        #expect(nalus[1].first == 0x68) // PPS

        let vfMsg = DataMessage.videoFrame(VideoFrame(
            surfaceID: 1,
            width: 1280,
            height: 720,
            scale: 2,
            codec: "h264",
            encoder: "libx264",
            ptsMs: 1234,
            keyframe: true,
            payload: sampleAnnexB
        ))
        #expect(try DataPlaneCodec.decodeFrame(try DataPlaneCodec.encodeFrame(vfMsg)) == vfMsg)
    }

    @Test("AsyncStreamGate serializes concurrent callers and prioritizes high-priority RPCs")
    func asyncStreamGatePriority() async {
        let gate = AsyncStreamGate()
        await gate.acquire(highPriority: true)

        actor OrderLog {
            var order: [String] = []
            func append(_ s: String) { order.append(s) }
        }
        let log = OrderLog()

        let normalTask = Task {
            await gate.acquire(highPriority: false)
            await log.append("normal")
            await gate.release()
        }
        let highTask = Task {
            await gate.acquire(highPriority: true)
            await log.append("high")
            await gate.release()
        }

        try? await Task.sleep(for: .milliseconds(20))
        await gate.release()
        await normalTask.value
        await highTask.value

        let recorded = await log.order
        #expect(recorded == ["high", "normal"])
    }

    @Test("Pointer coordinate mapping stays accurate when macOS window height is clamped")
    func pointerMappingHandlesClampedHeight() {
        // 1:1 window: bottom-left AppKit (100, 200) in 1000x800 -> top-left Wayland (100, 600)
        let exact = MetalSurfaceView.mapPointToWayland(
            localPoint: CGPoint(x: 100, y: 200),
            viewBounds: CGRect(x: 0, y: 0, width: 1000, height: 800),
            remoteLogicalSize: CGSize(width: 1000, height: 800)
        )
        #expect(abs(exact.x - 100.0) < 0.01)
        #expect(abs(exact.y - 600.0) < 0.01)

        // Clamped window: remote 1200x900 squished into macOS 1200x750
        // Clicking visually 80% down (AppKit y = 150 -> 600pt from top) must map to 0.8 * 900 = 720, not 600!
        let clamped = MetalSurfaceView.mapPointToWayland(
            localPoint: CGPoint(x: 600, y: 150),
            viewBounds: CGRect(x: 0, y: 0, width: 1200, height: 750),
            remoteLogicalSize: CGSize(width: 1200, height: 900)
        )
        #expect(abs(clamped.x - 600.0) < 0.01)
        #expect(abs(clamped.y - 720.0) < 0.01)
    }
}
