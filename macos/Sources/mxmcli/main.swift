import CoreVideo
import Foundation
import MaxgusCompositor
import MaxgusProtocol
import MaxgusTransport

@main
struct MxmCLI {
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let subcommand = args.first else {
            printUsage()
            exit(1)
        }

        do {
            switch subcommand {
            case "pair":
                guard args.count >= 3 else {
                    fputs("Usage: mxmcli pair <host> <token> [port] [expected_server_sha256]\n", stderr)
                    exit(1)
                }
                let host = args[1]
                let token = args[2]
                let port = args.count >= 4 ? (UInt16(args[3]) ?? HostEndpointConfig.defaultPort) : HostEndpointConfig.defaultPort
                let expectedSHA = args.count >= 5 ? args[4] : nil

                let record = try await QUICControlClient.pair(
                    endpoint: HostEndpointConfig(host: host, port: port),
                    token: token,
                    expectedServerSHA256: expectedSHA
                )
                print("Paired with \(record.remoteHostname) (\(record.hostAddress):\(record.port))")
                print("  Host CA SHA256: \(record.caFingerprintSHA256)")

            case "probe":
                guard args.count >= 2 else {
                    fputs("Usage: mxmcli probe <host> [port] [icon_app_id]\n", stderr)
                    exit(1)
                }
                let host = args[1]
                let port = args.count >= 3 ? (UInt16(args[2]) ?? HostEndpointConfig.defaultPort) : HostEndpointConfig.defaultPort
                let requestedIconApp = args.count >= 4 ? args[3] : nil

                let client = QUICControlClient()
                let ack = try await client.connect(endpoint: HostEndpointConfig(host: host, port: port))
                print("Connected via QUIC + TLS 1.3 + mTLS!")
                print("  Remote Host:   \(ack.hostname) (daemon v\(ack.daemonVersion))")
                print("  Capabilities:  \(ack.capabilities.joined(separator: ", "))")

                let rttMs = try await client.heartbeat()
                print("  Heartbeat RTT: \(rttMs) ms")

                let apps = try await client.listApps()
                print("  Applications:  \(apps.count) discovered")
                for app in apps.prefix(10) {
                    print("    - \(app.id) (\(app.name))")
                }

                if let iconTarget = requestedIconApp ?? apps.first(where: { $0.iconName != nil })?.id {
                    do {
                        let icon = try await client.getAppIcon(appID: iconTarget, preferredSize: 64)
                        print("  Icon fetched:  \(icon.appID) [\(icon.mimeType), \(icon.data.count) bytes]")
                    } catch {
                        print("  Icon lookup (\(iconTarget)): \(error.localizedDescription)")
                    }
                }

                client.disconnect()

            case "launch":
                let hevcMode = args.contains("--hevc") || args.contains("--h265")
                let videoMode = args.contains("--video") || hevcMode
                let positional = args.filter { $0 != "--video" && $0 != "--hevc" && $0 != "--h265" }
                guard positional.count >= 3 else {
                    fputs("Usage: mxmcli launch <host> <app_id> [port] [--video|--hevc]\n", stderr)
                    exit(1)
                }
                let host = positional[1]
                let appID = positional[2]
                let port = positional.count >= 4 ? (UInt16(positional[3]) ?? HostEndpointConfig.defaultPort) : HostEndpointConfig.defaultPort

                let client = QUICControlClient()
                let ack = try await client.connect(endpoint: HostEndpointConfig(host: host, port: port))
                let modeLabel = hevcMode ? "H.265/HEVC VideoToolbox" : (videoMode ? "H.264 VideoToolbox" : "LZ4")
                print("Connected to \(ack.hostname) — launching '\(appID)' (\(modeLabel))...")

                let launched = try await client.launchApp(appID: appID, scaleFactor: 240)
                print("  Session ID:      \(launched.sessionID)")
                print("  Stream ID:       \(launched.streamID)")
                print("  Wayland Display: \(launched.waylandDisplay)")

                let dataStream = try await client.openDataStream(sessionID: launched.sessionID)
                let inputSender = try await client.openInputStream(sessionID: launched.sessionID)
                print("  Data + Dedicated Input QUIC streams attached!")
                if hevcMode {
                    inputSender.enqueue(.setStreamMode(SetStreamMode(mode: "hevc")))
                } else if videoMode {
                    inputSender.enqueue(.setStreamMode(SetStreamMode(mode: "h264")))
                }

                let videoDecoder = H264VideoToolboxDecoder()
                var receivedFrames = 0
                var windowSurfaceID: UInt32?
                let deadline = Date().addingTimeInterval(10.0)

                while Date() < deadline && receivedFrames < 1 {
                    let msg = try await dataStream.receive()
                    switch msg {
                    case .windowOpened(let opened):
                        windowSurfaceID = opened.surfaceID
                        print("  WindowOpened:    surface=\(opened.surfaceID) title=\"\(opened.title)\" app_id=\"\(opened.appID)\" \(opened.width)x\(opened.height)")
                    case .windowMetadata(let meta):
                        print("  WindowMetadata:  surface=\(meta.surfaceID) title=\(meta.title ?? "-") app_id=\(meta.appID ?? "-")")
                    case .frameUpdate(let frame):
                        receivedFrames += 1
                        let rawPixels = frame.compression == "lz4"
                            ? try LZ4Decoder.decompressPrependedSize(frame.payload)
                            : frame.payload
                        let ratio = Double(rawPixels.count) / Double(max(1, frame.payload.count))
                        let nonZeroPixels = rawPixels.prefix(4096).contains(where: { $0 != 0 })
                        print(String(
                            format: "  FrameUpdate #%d:  %dx%d (rect %d,%d %dx%d) fmt=%@ scale=%d %dB LZ4 -> %dB raw (%.1fx, nonZero=%@)",
                            receivedFrames,
                            frame.width, frame.height,
                            frame.rectX, frame.rectY, frame.rectW, frame.rectH,
                            frame.pixelFormat, frame.scale,
                            frame.payload.count, rawPixels.count, ratio,
                            nonZeroPixels ? "yes" : "no"
                        ))
                    case .videoFrame(let vf):
                        receivedFrames += 1
                        let pixelBuffer = try videoDecoder.decodeAnnexB(vf.payload, codec: vf.codec, ptsMs: vf.ptsMs)
                        let w = CVPixelBufferGetWidth(pixelBuffer)
                        let h = CVPixelBufferGetHeight(pixelBuffer)
                        let hasIOSurface = CVPixelBufferGetIOSurface(pixelBuffer) != nil
                        print(String(
                            format: "  VideoFrame #%d:   %dx%d codec=%@ encoder=%@ keyframe=%@ %dB -> VideoToolbox CVPixelBuffer %dx%d (IOSurface=%@)",
                            receivedFrames,
                            vf.width, vf.height, vf.codec, vf.encoder,
                            vf.keyframe ? "yes" : "no",
                            vf.payload.count, w, h,
                            hasIOSurface ? "yes" : "no"
                        ))
                    case .sessionExited(let exited):
                        print("  SessionExited:   code=\(exited.exitCode.map(String.init) ?? "nil")")
                        receivedFrames = 999
                    case .dataError(let err):
                        print("  DataError:       \(err.code): \(err.message)")
                        receivedFrames = 999
                    default:
                        break
                    }
                }

                if let sid = windowSurfaceID {
                    try? await dataStream.send(.closeWindow(CloseWindow(surfaceID: sid)))
                }
                let killed = try await client.killApp(sessionID: launched.sessionID)
                print("  KillApp(\(launched.sessionID)): terminated=\(killed)")

                inputSender.close()
                dataStream.close()
                client.disconnect()

            case "audio-test":
                guard args.count >= 2 else {
                    fputs("Usage: mxmcli audio-test <host> [port]\n", stderr)
                    exit(1)
                }
                let host = args[1]
                let port = args.count >= 3 ? (UInt16(args[2]) ?? HostEndpointConfig.defaultPort) : HostEndpointConfig.defaultPort
                let devices = MacAudioDeviceCatalog.listDevices()
                print("Local macOS CoreAudio devices: \(devices.count) (\(devices.filter(\.hasOutput).count) output, \(devices.filter(\.hasInput).count) input)")
                for d in devices.prefix(6) {
                    print("  - \(d.name) [out=\(d.hasOutput), in=\(d.hasInput)]")
                }

                let client = QUICControlClient()
                let ack = try await client.connect(endpoint: HostEndpointConfig(host: host, port: port))
                print("Connected to \(ack.hostname) (dedicatedInputConn=\(client.hasDedicatedInputConnection))")
                let audioConn = try await client.openAudioConnection(enableOutput: true, enableInput: true)
                print("Dedicated Audio QUIC/UDP connected! PipeWire sink=\(audioConn.status.outputSink ?? "none"), mic=\(audioConn.status.inputSource ?? "none")")
                let chunk = try await audioConn.receiveOutputPCM()
                print("Received 48kHz stereo PCM output chunk: \(chunk.count) bytes")
                audioConn.sendMicPCM(Data(repeating: 0, count: MacAudioBridge.micChunkBytes))
                print("Sent 48kHz mono PCM mic chunk: \(MacAudioBridge.micChunkBytes) bytes")
                audioConn.close()
                client.disconnect()

            case "share":
                let readOnly = args.contains("--ro")
                var seconds: UInt64 = 0
                var positional: [String] = []
                var idx = 1
                while idx < args.count {
                    if args[idx] == "--ro" {
                        idx += 1
                    } else if args[idx] == "--seconds", idx + 1 < args.count {
                        seconds = UInt64(args[idx + 1]) ?? 0
                        idx += 2
                    } else {
                        positional.append(args[idx])
                        idx += 1
                    }
                }
                guard positional.count >= 2 else {
                    fputs("Usage: mxmcli share <host> <local_dir> [mount_point] [--ro] [--seconds N]\n", stderr)
                    exit(1)
                }
                let host = positional[0]
                let localDir = URL(fileURLWithPath: (positional[1] as NSString).expandingTildeInPath, isDirectory: true)
                let mountPoint = positional.count >= 3 ? positional[2] : ""
                let shareName = localDir.lastPathComponent.isEmpty ? "Shared" : localDir.lastPathComponent

                let client = QUICControlClient()
                let ack = try await client.connect(endpoint: HostEndpointConfig(host: host, port: HostEndpointConfig.defaultPort))
                print("Connected to \(ack.hostname) — mounting '\(localDir.path)'...")
                let fsConn = try await client.openFolderShareConnection(
                    folders: [LocalSharedFolder(name: shareName, rootURL: localDir, readOnly: readOnly)],
                    mountPoint: mountPoint
                ) { reason in
                    fputs("Shared folder disconnected: \(reason ?? "closed")\n", stderr)
                    fflush(stderr)
                }
                print("Mounted! \(fsConn.status.message)")
                print("  Linux path: \(fsConn.status.mountPoint)/\(shareName)")
                fflush(stdout)
                if seconds > 0 {
                    try? await Task.sleep(for: .seconds(seconds))
                } else {
                    try? await Task.sleep(for: .seconds(3600 * 24))
                }
                fsConn.close()
                try? await Task.sleep(for: .milliseconds(150))
                client.disconnect()

            default:
                printUsage()
                exit(1)
            }
        } catch {
            fputs("Error: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    private static func printUsage() {
        fputs(
            """
            Usage:
              mxmcli pair <host> <token> [port] [expected_server_sha256]
              mxmcli probe <host> [port] [icon_app_id]
              mxmcli launch <host> <app_id> [port]
              mxmcli share <host> <local_dir> [mount_point] [--ro] [--seconds N]
            \n
            """,
            stderr
        )
    }
}
