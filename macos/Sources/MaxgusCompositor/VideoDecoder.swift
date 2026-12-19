import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

public enum VideoDecoderError: Error, Sendable, LocalizedError {
    case missingParameterSets
    case formatDescriptionFailed(OSStatus)
    case sessionCreationFailed(OSStatus)
    case blockBufferFailed(OSStatus)
    case sampleBufferFailed(OSStatus)
    case decodeFailed(OSStatus)
    case noDecodedPixelBuffer

    public var errorDescription: String? {
        switch self {
        case .missingParameterSets: "H.264 decoder waiting for SPS/PPS keyframe"
        case .formatDescriptionFailed(let s): "CMVideoFormatDescription failed (OSStatus \(s))"
        case .sessionCreationFailed(let s): "VTDecompressionSession creation failed (OSStatus \(s))"
        case .blockBufferFailed(let s): "CMBlockBuffer creation failed (OSStatus \(s))"
        case .sampleBufferFailed(let s): "CMSampleBuffer creation failed (OSStatus \(s))"
        case .decodeFailed(let s): "VideoToolbox decode failed (OSStatus \(s))"
        case .noDecodedPixelBuffer: "VideoToolbox produced no output CVPixelBuffer"
        }
    }
}

/// Hardware-accelerated Apple `VideoToolbox` H.264 & H.265 (HEVC) Annex-B decoder producing
/// `IOSurface`-backed `kCVPixelFormatType_32BGRA` `CVPixelBuffer`s for zero-copy Metal rendering.
public final class H264VideoToolboxDecoder {
    private var formatDescription: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    private var activeCodec: String?
    private var lastVPS: Data?
    private var lastSPS: Data?
    private var lastPPS: Data?

    public init() {}

    deinit {
        invalidate()
    }

    public func invalidate() {
        if let session {
            VTDecompressionSessionInvalidate(session)
        }
        session = nil
        formatDescription = nil
        activeCodec = nil
        lastVPS = nil
        lastSPS = nil
        lastPPS = nil
    }

    /// Decodes a single H.264 or H.265/HEVC Annex-B Access Unit (`00 00 00 01` / `00 00 01`
    /// delimited NALUs) into an `IOSurface`-backed `kCVPixelFormatType_32BGRA` `CVPixelBuffer`.
    public func decodeAnnexB(
        _ annexB: Data,
        codec: String = "h264",
        ptsMs: UInt64
    ) throws -> CVPixelBuffer {
        let isHEVC = codec == "hevc" || codec == "h265"
        let nalus = Self.splitAnnexBNALUs(annexB)
        var vps: Data?
        var sps: Data?
        var pps: Data?
        var sliceNALUs: [Data] = []

        if isHEVC {
            for nalu in nalus {
                guard let firstByte = nalu.first else { continue }
                let nalType = (firstByte >> 1) & 0x3F
                switch nalType {
                case 32: vps = nalu
                case 33: sps = nalu
                case 34: pps = nalu
                case 0...31: sliceNALUs.append(nalu)
                default: break // AUD (35), SEI (39/40), etc.
                }
            }
            if let vps, let sps, let pps,
               (activeCodec != "hevc" || vps != lastVPS || sps != lastSPS || pps != lastPPS || session == nil) {
                try recreateHEVCSession(vps: vps, sps: sps, pps: pps)
            }
        } else {
            for nalu in nalus {
                guard let firstByte = nalu.first else { continue }
                let nalType = firstByte & 0x1F
                switch nalType {
                case 7: sps = nalu
                case 8: pps = nalu
                case 1...5: sliceNALUs.append(nalu)
                default: break // AUD (9), SEI (6), etc.
                }
            }
            if let sps, let pps,
               (activeCodec != "h264" || sps != lastSPS || pps != lastPPS || session == nil) {
                try recreateH264Session(sps: sps, pps: pps)
            }
        }

        guard let session, let formatDescription else {
            throw VideoDecoderError.missingParameterSets
        }
        guard !sliceNALUs.isEmpty else {
            throw VideoDecoderError.noDecodedPixelBuffer
        }

        // Convert Annex-B slices into 4-byte big-endian AVCC length-prefixed payload
        var avccData = Data()
        for nalu in sliceNALUs {
            var lenBE = UInt32(nalu.count).bigEndian
            withUnsafeBytes(of: &lenBE) { avccData.append(contentsOf: $0) }
            avccData.append(nalu)
        }

        var blockBuffer: CMBlockBuffer?
        let blockStatus = avccData.withUnsafeBytes { rawBuf -> OSStatus in
            var bb: CMBlockBuffer?
            let st = CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: nil,
                blockLength: avccData.count,
                blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: avccData.count,
                flags: 0,
                blockBufferOut: &bb
            )
            guard st == kCMBlockBufferNoErr, let bb, let base = rawBuf.baseAddress else {
                return st
            }
            let copySt = CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: bb,
                offsetIntoDestination: 0,
                dataLength: avccData.count
            )
            blockBuffer = bb
            return copySt
        }
        guard blockStatus == kCMBlockBufferNoErr, let blockBuffer else {
            throw VideoDecoderError.blockBufferFailed(blockStatus)
        }

        var sampleSize = avccData.count
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: CMTimeValue(ptsMs), timescale: 1000),
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        let sampleStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sampleStatus == noErr, let sampleBuffer else {
            throw VideoDecoderError.sampleBufferFailed(sampleStatus)
        }

        final class DecodeResultBox: @unchecked Sendable {
            var pixelBuffer: CVPixelBuffer?
            var error: OSStatus = noErr
        }
        let box = DecodeResultBox()
        var infoFlags = VTDecodeInfoFlags()

        let status = VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sampleBuffer,
            flags: [],
            infoFlagsOut: &infoFlags
        ) { cbStatus, _, imageBuffer, _, _ in
            box.error = cbStatus
            if cbStatus == noErr, let imageBuffer {
                box.pixelBuffer = imageBuffer
            }
        }

        guard status == noErr else {
            throw VideoDecoderError.decodeFailed(status)
        }
        guard box.error == noErr else {
            throw VideoDecoderError.decodeFailed(box.error)
        }
        guard let decodedBuffer = box.pixelBuffer else {
            throw VideoDecoderError.noDecodedPixelBuffer
        }
        return decodedBuffer
    }

    private func recreateH264Session(sps: Data, pps: Data) throws {
        var formatDesc: CMVideoFormatDescription?
        let descStatus: OSStatus = sps.withUnsafeBytes { spsRaw in
            pps.withUnsafeBytes { ppsRaw in
                guard let spsBase = spsRaw.bindMemory(to: UInt8.self).baseAddress,
                      let ppsBase = ppsRaw.bindMemory(to: UInt8.self).baseAddress else {
                    return kCMFormatDescriptionError_InvalidParameter
                }
                let pointers: [UnsafePointer<UInt8>] = [spsBase, ppsBase]
                let sizes: [Int] = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 2,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &formatDesc
                )
            }
        }
        guard descStatus == noErr, let formatDesc else {
            throw VideoDecoderError.formatDescriptionFailed(descStatus)
        }
        try installDecompressionSession(formatDesc: formatDesc)
        self.activeCodec = "h264"
        self.lastVPS = nil
        self.lastSPS = sps
        self.lastPPS = pps
    }

    private func recreateHEVCSession(vps: Data, sps: Data, pps: Data) throws {
        var formatDesc: CMVideoFormatDescription?
        let descStatus: OSStatus = vps.withUnsafeBytes { vpsRaw in
            sps.withUnsafeBytes { spsRaw in
                pps.withUnsafeBytes { ppsRaw in
                    guard let vpsBase = vpsRaw.bindMemory(to: UInt8.self).baseAddress,
                          let spsBase = spsRaw.bindMemory(to: UInt8.self).baseAddress,
                          let ppsBase = ppsRaw.bindMemory(to: UInt8.self).baseAddress else {
                        return kCMFormatDescriptionError_InvalidParameter
                    }
                    let pointers: [UnsafePointer<UInt8>] = [vpsBase, spsBase, ppsBase]
                    let sizes: [Int] = [vps.count, sps.count, pps.count]
                    return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: 3,
                        parameterSetPointers: pointers,
                        parameterSetSizes: sizes,
                        nalUnitHeaderLength: 4,
                        extensions: nil,
                        formatDescriptionOut: &formatDesc
                    )
                }
            }
        }
        guard descStatus == noErr, let formatDesc else {
            throw VideoDecoderError.formatDescriptionFailed(descStatus)
        }
        try installDecompressionSession(formatDesc: formatDesc)
        self.activeCodec = "hevc"
        self.lastVPS = vps
        self.lastSPS = sps
        self.lastPPS = pps
    }

    private func installDecompressionSession(formatDesc: CMVideoFormatDescription) throws {
        if let old = session {
            VTDecompressionSessionInvalidate(old)
            session = nil
        }

        let decoderSpec: [CFString: Any] = [
            kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: true,
        ]
        let destAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
        ]

        var newSession: VTDecompressionSession?
        let sessStatus = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: formatDesc,
            decoderSpecification: decoderSpec as CFDictionary,
            imageBufferAttributes: destAttrs as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &newSession
        )
        guard sessStatus == noErr, let newSession else {
            throw VideoDecoderError.sessionCreationFailed(sessStatus)
        }

        VTSessionSetProperty(newSession, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)

        self.formatDescription = formatDesc
        self.session = newSession
    }

    /// Splits an Annex-B byte buffer into individual NAL units (stripping 3- and 4-byte start codes).
    public static func splitAnnexBNALUs(_ data: Data) -> [Data] {
        let bytes = Array(data)
        let count = bytes.count
        var starts: [(offset: Int, scLen: Int)] = []
        var i = 0
        while i + 3 < count {
            if bytes[i] == 0 && bytes[i + 1] == 0 {
                if bytes[i + 2] == 1 {
                    starts.append((i, 3))
                    i += 3
                    continue
                } else if i + 4 < count && bytes[i + 2] == 0 && bytes[i + 3] == 1 {
                    starts.append((i, 4))
                    i += 4
                    continue
                }
            }
            i += 1
        }

        var nalus: [Data] = []
        nalus.reserveCapacity(starts.count)
        for idx in 0..<starts.count {
            let payloadStart = starts[idx].offset + starts[idx].scLen
            let payloadEnd = (idx + 1 < starts.count) ? starts[idx + 1].offset : count
            if payloadEnd > payloadStart {
                nalus.append(Data(bytes[payloadStart..<payloadEnd]))
            }
        }
        return nalus
    }
}
