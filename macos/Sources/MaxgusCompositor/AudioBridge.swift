import AVFoundation
import CoreAudio
import Foundation

/// Describes a macOS CoreAudio input or output hardware device (speakers, AirPods, mic, USB DAC).
public struct MacAudioDevice: Identifiable, Hashable, Sendable {
    public let id: AudioDeviceID
    public let uid: String
    public let name: String
    public let hasOutput: Bool
    public let hasInput: Bool

    public init(id: AudioDeviceID, uid: String, name: String, hasOutput: Bool, hasInput: Bool) {
        self.id = id
        self.uid = uid
        self.name = name
        self.hasOutput = hasOutput
        self.hasInput = hasInput
    }
}

/// Enumerates live macOS CoreAudio output & input devices so the user can choose which
/// MacBook speakers/headphones and microphone to forward to remote Linux applications.
public enum MacAudioDeviceCatalog {
    public static func listDevices() -> [MacAudioDevice] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            0,
            nil,
            &size
        ) == noErr, size > 0 else {
            return []
        }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.stride
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            0,
            nil,
            &size,
            &ids
        ) == noErr else {
            return []
        }

        return ids.compactMap { devID in
            guard let name = stringProperty(devID, selector: kAudioObjectPropertyName),
                  let uid = stringProperty(devID, selector: kAudioDevicePropertyDeviceUID) else {
                return nil
            }
            let outChannels = channelCount(devID, scope: kAudioDevicePropertyScopeOutput)
            let inChannels = channelCount(devID, scope: kAudioDevicePropertyScopeInput)
            guard outChannels > 0 || inChannels > 0 else { return nil }
            return MacAudioDevice(
                id: devID,
                uid: uid,
                name: name,
                hasOutput: outChannels > 0,
                hasInput: inChannels > 0
            )
        }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    public static func deviceID(forUID uid: String?) -> AudioDeviceID? {
        guard let uid, !uid.isEmpty else { return nil }
        return listDevices().first { $0.uid == uid }?.id
    }

    private static func stringProperty(_ devID: AudioDeviceID, selector: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(devID, &addr, 0, nil, &size, &cfStr)
        guard status == noErr, let str = cfStr?.takeRetainedValue() as String? else {
            return nil
        }
        return str
    }

    private static func channelCount(_ devID: AudioDeviceID, scope: AudioObjectPropertyScope) -> Int {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(devID, &addr, 0, nil, &size) == noErr, size > 0 else {
            return 0
        }
        let rawPtr = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawPtr.deallocate() }
        guard AudioObjectGetPropertyData(devID, &addr, 0, nil, &size, rawPtr) == noErr else {
            return 0
        }
        let listPtr = UnsafeMutableAudioBufferListPointer(rawPtr.assumingMemoryBound(to: AudioBufferList.self))
        return listPtr.reduce(0) { $0 + Int($1.mNumberChannels) }
    }
}

/// Low-latency bidirectional macOS CoreAudio / AVAudioEngine bridge:
/// - Plays 48 kHz stereo `s16le` PCM received from Linux PipeWire onto the selected Mac output device
/// - Captures audio from the selected Mac microphone, resamples to 48 kHz mono `s16le` PCM (20 ms chunks),
///   and forwards it to Linux PipeWire's virtual microphone.
public final class MacAudioBridge: @unchecked Sendable {
    public static let sampleRate: Double = 48_000
    public static let micChunkBytes = 1_920 // 20 ms * 48 kHz * 1ch * 2 bytes

    private let lock = NSLock()
    private var outputEngine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var outputFormat: AVAudioFormat?
    private var queuedOutputBuffers = 0

    private var inputEngine: AVAudioEngine?
    private var micAccum = Data()

    public init() {}

    deinit {
        stopAll()
    }

    /// Starts low-latency 48 kHz stereo playback to the specified CoreAudio output device UID
    /// (or the macOS system default output when `deviceUID` is nil/empty).
    public func startOutput(deviceUID: String? = nil) throws {
        stopOutput()
        let engine = AVAudioEngine()
        if let devID = MacAudioDeviceCatalog.deviceID(forUID: deviceUID),
           let audioUnit = engine.outputNode.audioUnit {
            var mutableID = devID
            AudioUnitSetProperty(
                audioUnit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &mutableID,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            )
        }

        let player = AVAudioPlayerNode()
        guard let fmt = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Self.sampleRate,
            channels: 2,
            interleaved: false
        ) else {
            return
        }
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: fmt)
        engine.prepare()
        try engine.start()
        player.play()

        lock.lock()
        self.outputEngine = engine
        self.playerNode = player
        self.outputFormat = fmt
        self.queuedOutputBuffers = 0
        lock.unlock()
    }

    /// Schedules a 48 kHz stereo `s16le` PCM chunk for immediate playback (dropping if > 5 chunks
    /// are already queued so audio latency stays tightly bounded at < 100 ms).
    public func enqueueOutputPCM(_ s16leData: Data) {
        lock.lock()
        guard let player = playerNode, let fmt = outputFormat, queuedOutputBuffers < 5 else {
            lock.unlock()
            return
        }
        queuedOutputBuffers += 1
        lock.unlock()

        let frameCount = s16leData.count / 4
        guard frameCount > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(frameCount)),
              let left = buffer.floatChannelData?[0],
              let right = buffer.floatChannelData?[1] else {
            lock.lock()
            queuedOutputBuffers = max(0, queuedOutputBuffers - 1)
            lock.unlock()
            return
        }
        buffer.frameLength = AVAudioFrameCount(frameCount)
        let scale: Float = 1.0 / 32768.0
        s16leData.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            for i in 0..<frameCount {
                left[i] = Float(Int16(littleEndian: samples[i * 2])) * scale
                right[i] = Float(Int16(littleEndian: samples[i * 2 + 1])) * scale
            }
        }

        player.scheduleBuffer(buffer, completionCallbackType: .dataConsumed) { [weak self] _ in
            guard let self else { return }
            self.lock.lock()
            self.queuedOutputBuffers = max(0, self.queuedOutputBuffers - 1)
            self.lock.unlock()
        }
    }

    /// Starts capturing from the specified CoreAudio input device UID (or macOS default mic),
    /// converting to 48 kHz mono `s16le` 20 ms chunks delivered to `onMicPCM`.
    public func startInput(
        deviceUID: String? = nil,
        onMicPCM: @escaping @Sendable (Data) -> Void
    ) throws {
        stopInput()
        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        if let devID = MacAudioDeviceCatalog.deviceID(forUID: deviceUID),
           let audioUnit = inputNode.audioUnit {
            var mutableID = devID
            AudioUnitSetProperty(
                audioUnit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &mutableID,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            )
        }

        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0,
              let targetFormat = AVAudioFormat(
                commonFormat: .pcmFormatInt16,
                sampleRate: Self.sampleRate,
                channels: 1,
                interleaved: true
              ),
              let converter = AVAudioConverter(from: hwFormat, to: targetFormat) else {
            return
        }

        let ratio = Self.sampleRate / hwFormat.sampleRate
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: hwFormat) { [weak self] inBuf, _ in
            guard let self else { return }
            let outCapacity = AVAudioFrameCount(ceil(Double(inBuf.frameLength) * ratio)) + 64
            guard let outBuf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity) else {
                return
            }
            var error: NSError?
            var provided = false
            let status = converter.convert(to: outBuf, error: &error) { _, outStatus in
                if provided {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                provided = true
                outStatus.pointee = .haveData
                return inBuf
            }
            guard status != .error, outBuf.frameLength > 0,
                  let int16Ptr = outBuf.int16ChannelData?[0] else {
                return
            }
            let byteCount = Int(outBuf.frameLength) * 2
            let chunk = Data(bytes: int16Ptr, count: byteCount)

            self.lock.lock()
            self.micAccum.append(chunk)
            var ready: [Data] = []
            while self.micAccum.count >= Self.micChunkBytes {
                ready.append(Data(self.micAccum.prefix(Self.micChunkBytes)))
                self.micAccum.removeFirst(Self.micChunkBytes)
            }
            self.lock.unlock()

            for frame in ready {
                onMicPCM(frame)
            }
        }

        engine.prepare()
        try engine.start()

        lock.lock()
        self.inputEngine = engine
        self.micAccum.removeAll()
        lock.unlock()
    }

    public func stopOutput() {
        lock.lock()
        let player = playerNode
        let engine = outputEngine
        playerNode = nil
        outputEngine = nil
        outputFormat = nil
        queuedOutputBuffers = 0
        lock.unlock()

        player?.stop()
        engine?.stop()
    }

    public func stopInput() {
        lock.lock()
        let engine = inputEngine
        inputEngine = nil
        micAccum.removeAll()
        lock.unlock()

        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
    }

    public func stopAll() {
        stopOutput()
        stopInput()
    }
}
