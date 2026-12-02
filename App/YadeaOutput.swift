// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import CoreImage
import CoreVideo
import Foundation

/// Decodes CarPlay H.264 off the receive queue and streams bounded JPEG frames to a Yadea dashboard
/// over TCP 8888 (control) + UDP 8889 (fragmented JPEG). Uses CPU Core Image so projection continues
/// while the iPhone screen is locked.
final class YadeaOutput {
    private let queue = DispatchQueue(label: "CarWithin.yadea", qos: .userInitiated)
    private var session: Session?
    private var bmsImage: CGImage?
    private var bmsConfiguration = ANTBMSCardConfiguration()

    deinit { stop() }

    func setBMSOverlay(_ image: CGImage?, configuration: ANTBMSCardConfiguration) {
        bmsImage = image
        bmsConfiguration = configuration
        let current = session
        queue.async { current?.setBMSOverlay(image, configuration: configuration) }
    }

    func start(localAddress: String, targetAddress: String,
               controlPort: UInt16 = YadeaProtocol.controlPort,
               videoPort: UInt16 = YadeaProtocol.videoPort,
               onState: @escaping (String) -> Void,
               onLog: @escaping (String) -> Void,
               requestKeyframe: @escaping () -> Void) {
        stop()
        let next = Session(queue: queue, localAddress: localAddress, targetAddress: targetAddress,
                           controlPort: controlPort, videoPort: videoPort,
                           onState: onState, onLog: onLog, requestKeyframe: requestKeyframe)
        session = next
        let overlay = bmsImage, configuration = bmsConfiguration
        queue.async { next.setBMSOverlay(overlay, configuration: configuration) }
        next.start()
    }

    func append(_ data: Data, codec: VideoCodec, keyframe: Bool) {
        guard codec == .h264 else { return }
        session?.append(data, keyframe: keyframe)
    }

    func stop() {
        guard let previous = session else { return }
        session = nil
        previous.cancel()
        queue.async { previous.close() }
    }

    private final class Session: @unchecked Sendable {
        let queue: DispatchQueue
        let localAddress: String
        let targetAddress: String
        let controlPort: UInt16
        let videoPort: UInt16
        let onState: (String) -> Void
        let onLog: (String) -> Void
        let requestKeyframe: () -> Void

        private let lock = NSLock()
        private var cancelled = false
        private var acceptingFrames = true
        private var queued = 0
        private var skipping = false
        private var decoded: CVPixelBuffer?
        private var decodeError: Error?

        private static let maxRetries = 5
        private static let stableSeconds: TimeInterval = 10

        private var activeConnection: YadeaConnection?
        private var decoder: TailingH264Decoder?
        private var parameters = VideoParameterSets(codec: .h264)
        private var waitingForIDR = true
        private var latest: CVPixelBuffer?
        private var fresh = false
        private let canvas = InstrumentVideoCanvas()
        private var lastCodecFailure = -Double.infinity
        private var lastTransientUDPLog = -Double.infinity
        private var status = ""

        init(queue: DispatchQueue, localAddress: String, targetAddress: String,
             controlPort: UInt16, videoPort: UInt16,
             onState: @escaping (String) -> Void, onLog: @escaping (String) -> Void,
             requestKeyframe: @escaping () -> Void) {
            self.queue = queue
            self.localAddress = localAddress
            self.targetAddress = targetAddress
            self.controlPort = controlPort
            self.videoPort = videoPort
            self.onState = onState
            self.onLog = onLog
            self.requestKeyframe = requestKeyframe
        }

        func setBMSOverlay(_ image: CGImage?, configuration: ANTBMSCardConfiguration) {
            canvas.setBMSOverlay(image, configuration: configuration)
            fresh = true
        }

        func start() {
            report(CWL("正在连接雅迪仪表…"))
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                var retryAttempt = 0
                while active {
                    let connection = YadeaConnection(log: onLog)
                    let registered = lock.withLock { () -> Bool in
                        guard !cancelled else { return false }
                        activeConnection = connection
                        return true
                    }
                    guard registered else {
                        connection.close()
                        break
                    }

                    var connected = false
                    var connectedAt: TimeInterval = 0
                    var failure: Error?
                    do {
                        let display = try connection.start(local: localAddress, target: targetAddress,
                                                           tcpPort: controlPort, udpPort: videoPort)
                        connected = true
                        connectedAt = ProcessInfo.processInfo.systemUptime
                        guard active else { break }

                        queue.async { [self] in
                            fresh = true
                            if latest == nil { requestKeyframe() }
                        }

                        let bounds = CGRect(x: 0, y: 0, width: display.width, height: display.height)
                        let baseQuality: CGFloat = display.width * display.height > 320 * 240 ? 0.72 : 0.80
                        let qualities: [CGFloat] = [baseQuality, baseQuality - 0.08, 0.50, 0.35, 0.20, 0.10]
                        let frameInterval = 1.0 / Double(max(1, display.fps))

                        report(CWL("仪表已连接 · {1}×{2} @ {3} FPS，等待 CarPlay 画面…",
                                   [String(display.width), String(display.height), String(display.fps)]))
                        onLog(CWL("雅迪 JPEG 转码使用 CPU，锁屏后继续更新画面（上限 80 KiB）"))

                        var nextFrame = ProcessInfo.processInfo.systemUptime
                        var statsStarted = nextFrame
                        var sentFrames = 0
                        var droppedFrames = 0
                        var totalBytes = 0
                        var maxBytes = 0

                        while active {
                            let shouldContinue = try autoreleasepool { () throws -> Bool in
                                try connection.checkHealth()
                                let hasFrame = queue.sync { latest != nil }
                                if !hasFrame {
                                    Thread.sleep(forTimeInterval: 0.03)
                                    return true
                                }
                                let now = ProcessInfo.processInfo.systemUptime
                                if retryAttempt > 0, now - connectedAt >= Self.stableSeconds {
                                    retryAttempt = 0
                                }
                                let remaining = nextFrame - now
                                if remaining > 0 {
                                    Thread.sleep(forTimeInterval: min(remaining, 0.02))
                                    return true
                                }
                                nextFrame = now + frameInterval
                                guard active else { return false }

                                let jpeg: Data? = queue.sync {
                                    guard active, let image = latest else { return nil }
                                    let needsRefresh = fresh
                                    fresh = false
                                    return canvas.boundedJPEG(image, in: bounds, refresh: needsRefresh,
                                                              byteLimit: YadeaProtocol.imageHardLimit,
                                                              qualities: qualities)
                                }
                                guard let jpeg else {
                                    droppedFrames += 1
                                    return true
                                }

                                do {
                                    try connection.sendJPEG(jpeg)
                                    sentFrames += 1
                                    totalBytes += jpeg.count
                                    maxBytes = max(maxBytes, jpeg.count)
                                    report(CWL("正在投屏 · {1}×{2} · JPEG · {3} FPS",
                                               [String(display.width), String(display.height), String(display.fps)]))
                                } catch let error as NinebotSocketError where error.isTransient {
                                    droppedFrames += 1
                                    let t = ProcessInfo.processInfo.systemUptime
                                    if t - lastTransientUDPLog >= 5 {
                                        lastTransientUDPLog = t
                                        onLog(CWL("雅迪 UDP 发送缓冲区繁忙，已跳过一帧：{1}", [error.localizedDescription]))
                                    }
                                }

                                let elapsed = ProcessInfo.processInfo.systemUptime - statsStarted
                                if elapsed >= 5, sentFrames > 0 {
                                    let fps = Double(sentFrames) / elapsed
                                    let avgKB = Double(totalBytes) / Double(sentFrames) / 1024.0
                                    let maxKB = Double(maxBytes) / 1024.0
                                    onLog(String(format: CWL("雅迪窗口 %.1f 秒：发送 %.1f FPS，JPEG 平均 %.1f / 最大 %.1f KiB，跳过 %d 帧"),
                                                 elapsed, fps, avgKB, maxKB, droppedFrames))
                                    statsStarted = ProcessInfo.processInfo.systemUptime
                                    sentFrames = 0; droppedFrames = 0; totalBytes = 0; maxBytes = 0
                                }
                                return true
                            }
                            if !shouldContinue { break }
                        }
                    } catch {
                        failure = error
                    }

                    if connected {
                        connection.finish()
                    } else {
                        connection.close()
                    }
                    lock.withLock {
                        if activeConnection === connection { activeConnection = nil }
                    }

                    guard active else { break }
                    guard let error = failure else { break }

                    if connected, ProcessInfo.processInfo.systemUptime - connectedAt >= Self.stableSeconds {
                        retryAttempt = 0
                    }
                    guard retryAttempt < Self.maxRetries else {
                        let message = CWL("雅迪重连失败 {1} 次，请检查仪表 Wi-Fi：{2}",
                                          [String(Self.maxRetries), error.localizedDescription])
                        onLog(message)
                        report(message)
                        break
                    }
                    retryAttempt += 1
                    let delay = min(10, 1 << (retryAttempt - 1))
                    onLog(CWL("雅迪连接中断（{1}），{2} 秒后重试（第 {3}/{4} 次）",
                              [error.localizedDescription, String(delay), String(retryAttempt), String(Self.maxRetries)]))
                    report(CWL("雅迪连接中断，{1} 秒后重试（{2}/{3}）",
                               [String(delay), String(retryAttempt), String(Self.maxRetries)]))
                    if !sleepInterruptible(TimeInterval(delay)) { break }
                    report(CWL("正在重连雅迪仪表（第 {1}/{2} 次）…",
                               [String(retryAttempt), String(Self.maxRetries)]))
                }
                queue.async { [self] in close() }
            }
        }

        private func sleepInterruptible(_ duration: TimeInterval) -> Bool {
            let deadline = ProcessInfo.processInfo.systemUptime + duration
            while active {
                let remaining = deadline - ProcessInfo.processInfo.systemUptime
                if remaining <= 0 { return true }
                Thread.sleep(forTimeInterval: min(remaining, 0.05))
            }
            return false
        }

        private var active: Bool { lock.withLock { !cancelled } }

        func cancel() {
            let connection: YadeaConnection? = lock.withLock {
                cancelled = true
                return activeConnection
            }
            connection?.requestStop()
        }

        func append(_ data: Data, keyframe: Bool) {
            let (accepted, needsKeyframe) = lock.withLock {
                guard !cancelled, acceptingFrames else { return (false, false) }
                if queued >= 6 {
                    let request = !skipping
                    skipping = true
                    return (false, request)
                }
                guard !skipping || keyframe else { return (false, false) }
                skipping = false
                queued += 1
                return (true, false)
            }
            if needsKeyframe { requestKeyframe() }
            guard accepted else { return }
            queue.async { [self] in
                defer { lock.withLock { queued -= 1 } }
                guard lock.withLock({ !cancelled && acceptingFrames }) else { return }
                decode(data, keyframe: keyframe)
            }
        }

        private func decode(_ data: Data, keyframe: Bool) {
            autoreleasepool {
                do {
                    var picture: [Data] = []
                    for unit in try AnnexB.units(in: data) {
                        if VideoCodec.h264.parameterSet(unit) != nil {
                            if parameters.absorb(unit) { waitingForIDR = true }
                        } else {
                            picture.append(unit)
                        }
                    }
                    if waitingForIDR {
                        guard parameters.isComplete, keyframe, !picture.isEmpty else { return }
                        guard ProcessInfo.processInfo.systemUptime - lastCodecFailure >= 0.5 else {
                            requestKeyframe()
                            return
                        }
                        decoder?.invalidate()
                        decoder = try TailingH264Decoder(configuration: parameters.decoderConfigurationRecord(),
                            output: { [weak self] image in
                                guard let self else { return }
                                self.lock.withLock { self.decoded = image }
                            }, failure: { [weak self] error in
                                guard let self else { return }
                                self.lock.withLock { self.decodeError = error }
                            })
                        waitingForIDR = false
                    }
                    guard let decoder, !picture.isEmpty else { return }
                    try decoder.decode(AnnexB.lengthPrefixed(picture),
                        presentationTimeMicroseconds: Int64(ProcessInfo.processInfo.systemUptime * 1_000_000),
                        isKeyframe: keyframe)
                    decoder.waitForFrames()
                    let (image, error) = lock.withLock {
                        defer { decoded = nil; decodeError = nil }
                        return (decoded, decodeError)
                    }
                    if let error { throw error }
                    if let image {
                        latest = image
                        fresh = true
                    }
                } catch {
                    decoder?.invalidate()
                    decoder = nil
                    lock.withLock { decoded = nil; decodeError = nil }
                    waitingForIDR = true
                    let now = ProcessInfo.processInfo.systemUptime
                    if now - lastCodecFailure > 4 {
                        onLog(CWL("雅迪解码恢复：{1}", [error.localizedDescription]))
                    }
                    lastCodecFailure = now
                    requestKeyframe()
                }
            }
        }

        private func report(_ message: String) {
            guard active, message != status else { return }
            status = message
            DispatchQueue.main.async { [weak self] in
                guard let self, self.active else { return }
                self.onState(message)
            }
        }

        func close() {
            let connection: YadeaConnection? = lock.withLock {
                acceptingFrames = false
                return activeConnection
            }
            connection?.requestStop()
            decoder?.invalidate()
            decoder = nil
            latest = nil
        }
    }
}
