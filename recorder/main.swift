import AVFoundation
import CoreAudio
import CoreMedia
import Foundation
import ScreenCaptureKit

/// Lightweight, botless macOS meeting audio recorder.
///
/// Captures both system audio (remote participants on Zoom/Teams/Meet) and microphone
/// (your voice) into separate WAV files (`system.wav` and `mic.wav`) without needing
/// a virtual audio driver like BlackHole:
///   - System audio: CoreAudio Process Tap on macOS 14.2+ (works reliably with Zoom,
///     Teams, and Bluetooth AirPods/headphones), with fixed ScreenCaptureKit PCM fallback
///     on macOS 13.0–14.1 (or via `--backend sck`).
///   - Microphone: AVAudioEngine across all macOS 13+ versions (including macOS 14.x),
///     with automatic restart on audio route / Bluetooth HFP sample-rate changes.
///
/// Usage:
///   meeting-recorder --output-dir <dir> [--no-mic] [--no-system] [--backend auto|coreaudio|sck] [--check-permissions]
///
/// Stop cleanly by sending SIGINT or SIGTERM.

// MARK: - Canonical PCM WAV File Writer (handles arbitrary input formats & mid-call rate changes)

final class PCMFileWriter {
    let label: String
    let outputURL: URL
    private let targetFormat: AVAudioFormat
    private let queue: DispatchQueue
    private var file: AVAudioFile?
    private var converter: AVAudioConverter?
    private var lastInputFormat: AVAudioFormat?
    private var closed = false
    private(set) var totalFramesWritten: Int64 = 0
    private(set) var maxPeak: Float = 0.0

    init(label: String, outputURL: URL, sampleRate: Double = 48000.0, channels: AVAudioChannelCount = 2) throws {
        self.label = label
        self.outputURL = outputURL
        self.queue = DispatchQueue(label: "com.librettist.writer.\(label)")

        guard let procFmt = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: channels) else {
            throw NSError(domain: "Librettist", code: 10, userInfo: [NSLocalizedDescriptionKey: "Failed to create target AVAudioFormat"])
        }
        self.targetFormat = procFmt

        try? FileManager.default.removeItem(at: outputURL)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: Int(channels),
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        self.file = try AVAudioFile(
            forWriting: outputURL,
            settings: settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        guard buffer.frameLength > 0 else { return }
        // Dispatch asynchronously so real-time CoreAudio / AVAudioEngine threads never block on disk I/O.
        // Callers must pass an owned buffer (never mutate `buffer` after calling append).
        queue.async { [weak self] in
            guard let self = self, !self.closed, let file = self.file else { return }

            let bufferToWrite: AVAudioPCMBuffer
            if self.formatsMatch(buffer.format, self.targetFormat) {
                bufferToWrite = buffer
            } else {
                guard let converted = self.convert(buffer, to: self.targetFormat) else { return }
                bufferToWrite = converted
            }

            if bufferToWrite.frameLength == 0 { return }
            self.updatePeak(bufferToWrite)

            do {
                try file.write(from: bufferToWrite)
                self.totalFramesWritten += Int64(bufferToWrite.frameLength)
            } catch {
                fputs("[\(self.label)] Write error: \(error.localizedDescription)\n", stderr)
            }
        }
    }

    func finish() {
        queue.sync {
            closed = true
            file = nil
            converter = nil
            let durationSec = Double(totalFramesWritten) / targetFormat.sampleRate
            let peakDB: String
            if maxPeak > 1e-6 {
                peakDB = String(format: "%.1f dB", 20.0 * log10(maxPeak))
            } else {
                peakDB = "-inf dB (silent)"
            }
            fputs(String(format: "[%@] Saved %.1fs (%lld frames, peak: %@) -> %@\n",
                         label, durationSec, totalFramesWritten, peakDB, outputURL.path), stderr)
        }
    }

    private func formatsMatch(_ a: AVAudioFormat, _ b: AVAudioFormat) -> Bool {
        return a.sampleRate == b.sampleRate &&
            a.channelCount == b.channelCount &&
            a.commonFormat == b.commonFormat &&
            a.isInterleaved == b.isInterleaved
    }

    private func convert(_ input: AVAudioPCMBuffer, to outputFormat: AVAudioFormat) -> AVAudioPCMBuffer? {
        if lastInputFormat == nil || !formatsMatch(lastInputFormat!, input.format) {
            converter = AVAudioConverter(from: input.format, to: outputFormat)
            lastInputFormat = input.format
            if converter == nil {
                fputs("[\(label)] Could not create AVAudioConverter from \(input.format) to \(outputFormat)\n", stderr)
                return nil
            }
            fputs("[\(label)] Converting input (\(Int(input.format.sampleRate)) Hz, \(input.format.channelCount) ch) -> (\(Int(outputFormat.sampleRate)) Hz, \(outputFormat.channelCount) ch)\n", stderr)
        }
        guard let converter = converter else { return nil }

        let ratio = outputFormat.sampleRate / max(1.0, input.format.sampleRate)
        let outCapacity = AVAudioFrameCount(ceil(Double(input.frameLength) * ratio)) + 64
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: outCapacity) else {
            return nil
        }

        var provided = false
        var convError: NSError?
        let status = converter.convert(to: outBuffer, error: &convError) { _, outStatus in
            if provided {
                outStatus.pointee = .noDataNow
                return nil
            }
            provided = true
            outStatus.pointee = .haveData
            return input
        }
        if status == .error {
            if let err = convError {
                fputs("[\(label)] Conversion error: \(err.localizedDescription)\n", stderr)
            }
            return nil
        }
        return outBuffer
    }

    private func updatePeak(_ buffer: AVAudioPCMBuffer) {
        guard let channelData = buffer.floatChannelData else { return }
        let chCount = Int(buffer.format.channelCount)
        let frames = Int(buffer.frameLength)
        var localMax = maxPeak
        for ch in 0..<chCount {
            let ptr = channelData[ch]
            var i = 0
            while i < frames {
                let v = abs(ptr[i])
                if v > localMax { localMax = v }
                i += 4 // Stride by 4 for minimal CPU overhead
            }
        }
        maxPeak = localMax
    }
}

// MARK: - Microphone Capture via AVAudioEngine (works on macOS 13, 14, 15, 26+)

final class MicrophoneCapture {
    private let writer: PCMFileWriter
    private var engine: AVAudioEngine?
    private var configObserver: NSObjectProtocol?
    private let lock = NSLock()
    private var stopped = false

    init(writer: PCMFileWriter) {
        self.writer = writer
    }

    func start() throws {
        try startEngineLocked()
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self = self else { return }
            self.lock.lock()
            defer { self.lock.unlock() }
            guard !self.stopped else { return }
            fputs("[mic] Audio hardware configuration changed (e.g. headphones/Bluetooth); restarting mic tap...\n", stderr)
            self.stopEngineLocked()
            // Brief settle delay before re-attaching tap on the new input device.
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.35) { [weak self] in
                guard let self = self else { return }
                self.lock.lock()
                defer { self.lock.unlock() }
                guard !self.stopped else { return }
                do {
                    try self.startEngineLocked()
                } catch {
                    fputs("[mic] Failed to restart mic after device change: \(error.localizedDescription)\n", stderr)
                }
            }
        }
    }

    private func startEngineLocked() throws {
        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0 && hwFormat.channelCount > 0 else {
            throw NSError(domain: "Librettist", code: 20, userInfo: [NSLocalizedDescriptionKey: "No valid microphone input format available"])
        }

        // Passing `format: nil` taps the hardware's native format (works for 16kHz/24kHz AirPods HFP & 48kHz mics).
        inputNode.installTap(onBus: 0, bufferSize: 4096, format: nil) { [weak self] buffer, _ in
            guard let copy = Self.copyPCMBuffer(buffer) else { return }
            self?.writer.append(copy)
        }
        engine.prepare()
        try engine.start()
        self.engine = engine
        fputs("[mic] Recording started via AVAudioEngine (\(Int(hwFormat.sampleRate)) Hz, \(hwFormat.channelCount) ch)\n", stderr)
    }

    private static func copyPCMBuffer(_ src: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard src.frameLength > 0,
              let dst = AVAudioPCMBuffer(pcmFormat: src.format, frameCapacity: src.frameLength) else {
            return nil
        }
        dst.frameLength = src.frameLength
        let srcList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: src.audioBufferList))
        let dstList = UnsafeMutableAudioBufferListPointer(dst.mutableAudioBufferList)
        let count = min(srcList.count, dstList.count)
        for i in 0..<count {
            guard let s = srcList[i].mData, let d = dstList[i].mData else { continue }
            let n = min(Int(srcList[i].mDataByteSize), Int(dstList[i].mDataByteSize))
            if n > 0 { memcpy(d, s, n) }
        }
        return dst
    }

    private func stopEngineLocked() {
        if let engine = engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            self.engine = nil
        }
    }

    func stop() {
        lock.lock()
        stopped = true
        if let obs = configObserver {
            NotificationCenter.default.removeObserver(obs)
            configObserver = nil
        }
        stopEngineLocked()
        lock.unlock()
    }
}

// MARK: - System Audio Backend A: CoreAudio Process Tap (macOS 14.2+)

#if HAS_COREAUDIO_TAP
@available(macOS 14.2, *)
final class CoreAudioSystemCapture {
    private let writer: PCMFileWriter
    private var tapID: AudioObjectID = kAudioObjectUnknown
    private var aggregateDeviceID: AudioObjectID = kAudioObjectUnknown
    private var ioProcID: AudioDeviceIOProcID?
    private let ioQueue = DispatchQueue(label: "com.librettist.coreaudio-tap", qos: .userInitiated)
    private var defaultDeviceListenerBlock: AudioObjectPropertyListenerBlock?
    private let lock = NSLock()
    private var stopped = false

    init(writer: PCMFileWriter) {
        self.writer = writer
    }

    func start() throws {
        lock.lock()
        defer { lock.unlock() }
        try startTapLocked()
        installDefaultOutputListenerLocked()
    }

    private func startTapLocked() throws {
        let tapDesc = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        tapDesc.name = "LibrettistSystemTap"
        tapDesc.uuid = UUID()
        tapDesc.isPrivate = true
        tapDesc.muteBehavior = .unmuted

        var newTapID: AudioObjectID = kAudioObjectUnknown
        let tapStatus = AudioHardwareCreateProcessTap(tapDesc, &newTapID)
        guard tapStatus == noErr, newTapID != kAudioObjectUnknown else {
            throw NSError(domain: "Librettist", code: Int(tapStatus), userInfo: [
                NSLocalizedDescriptionKey: "AudioHardwareCreateProcessTap failed (OSStatus \(tapStatus))"
            ])
        }
        self.tapID = newTapID

        // Query the tap's actual audio stream format.
        var tapASBD = AudioStreamBasicDescription()
        var formatSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var formatAddr = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let fmtStatus = AudioObjectGetPropertyData(newTapID, &formatAddr, 0, nil, &formatSize, &tapASBD)
        guard fmtStatus == noErr, tapASBD.mSampleRate > 0 else {
            stopTapLocked()
            throw NSError(domain: "Librettist", code: Int(fmtStatus), userInfo: [
                NSLocalizedDescriptionKey: "Failed to read tap audio format (OSStatus \(fmtStatus))"
            ])
        }

        guard let tapFormat = AVAudioFormat(streamDescription: &tapASBD) else {
            stopTapLocked()
            throw NSError(domain: "Librettist", code: 31, userInfo: [
                NSLocalizedDescriptionKey: "Could not build AVAudioFormat from tap ASBD"
            ])
        }

        // Build a tap-only private aggregate device (omitting hardware sub-devices avoids
        // stream-index collisions with bidirectional Bluetooth AirPods HFP / USB headsets).
        let aggDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "LibrettistSystemTapDevice",
            kAudioAggregateDeviceUIDKey: "com.librettist.tap.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: tapDesc.uuid.uuidString,
                    kAudioSubTapDriftCompensationKey: true,
                ]
            ],
        ]

        var newAggID: AudioObjectID = kAudioObjectUnknown
        let aggStatus = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &newAggID)
        guard aggStatus == noErr, newAggID != kAudioObjectUnknown else {
            stopTapLocked()
            throw NSError(domain: "Librettist", code: Int(aggStatus), userInfo: [
                NSLocalizedDescriptionKey: "AudioHardwareCreateAggregateDevice failed (OSStatus \(aggStatus))"
            ])
        }
        self.aggregateDeviceID = newAggID

        // Cleanly log before starting the HAL IOProc (on first run macOS may prompt for System Audio Recording).
        var newIOProcID: AudioDeviceIOProcID?
        let procStatus = AudioDeviceCreateIOProcIDWithBlock(&newIOProcID, newAggID, ioQueue) { [weak self] _, inInputData, _, _, _ in
            guard let self = self else { return }
            guard let pcmBuffer = self.copyToPCMBuffer(audioBufferList: inInputData, format: tapFormat) else { return }
            self.writer.append(pcmBuffer)
        }
        guard procStatus == noErr, let validProcID = newIOProcID else {
            stopTapLocked()
            throw NSError(domain: "Librettist", code: Int(procStatus), userInfo: [
                NSLocalizedDescriptionKey: "AudioDeviceCreateIOProcIDWithBlock failed (OSStatus \(procStatus))"
            ])
        }
        self.ioProcID = validProcID

        let startStatus = AudioDeviceStart(newAggID, validProcID)
        guard startStatus == noErr else {
            stopTapLocked()
            throw NSError(domain: "Librettist", code: Int(startStatus), userInfo: [
                NSLocalizedDescriptionKey: "AudioDeviceStart failed (OSStatus \(startStatus))"
            ])
        }

        fputs("[system] Recording started via CoreAudio Process Tap (\(Int(tapASBD.mSampleRate)) Hz, \(tapASBD.mChannelsPerFrame) ch, interleaved=\(tapFormat.isInterleaved))\n", stderr)
    }

    private func installDefaultOutputListenerLocked() {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self = self else { return }
            self.lock.lock()
            guard !self.stopped else {
                self.lock.unlock()
                return
            }
            fputs("[system] Default output device changed; re-anchoring CoreAudio Process Tap...\n", stderr)
            self.stopTapLocked()
            self.lock.unlock()

            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.4) { [weak self] in
                guard let self = self else { return }
                self.lock.lock()
                defer { self.lock.unlock() }
                guard !self.stopped else { return }
                do {
                    try self.startTapLocked()
                } catch {
                    fputs("[system] Failed to restart tap after output change: \(error.localizedDescription)\n", stderr)
                }
            }
        }
        defaultDeviceListenerBlock = block
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, ioQueue, block)
    }

    private func copyToPCMBuffer(audioBufferList: UnsafePointer<AudioBufferList>, format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: audioBufferList))
        guard abl.count > 0 else { return nil }
        let bytesPerFrame = Int(format.streamDescription.pointee.mBytesPerFrame)
        guard bytesPerFrame > 0 else { return nil }
        let firstByteSize = Int(abl[0].mDataByteSize)
        guard firstByteSize > 0 else { return nil }
        let frameCount = AVAudioFrameCount(firstByteSize / bytesPerFrame)
        guard frameCount > 0 else { return nil }

        guard let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else { return nil }
        pcm.frameLength = frameCount

        let dstList = UnsafeMutableAudioBufferListPointer(pcm.mutableAudioBufferList)
        let count = min(abl.count, dstList.count)
        for i in 0..<count {
            guard let srcPtr = abl[i].mData, let dstPtr = dstList[i].mData else { continue }
            let copyBytes = min(Int(abl[i].mDataByteSize), Int(dstList[i].mDataByteSize))
            if copyBytes > 0 {
                memcpy(dstPtr, srcPtr, copyBytes)
            }
        }
        return pcm
    }

    private func stopTapLocked() {
        if let procID = ioProcID, aggregateDeviceID != kAudioObjectUnknown {
            AudioDeviceStop(aggregateDeviceID, procID)
            AudioDeviceDestroyIOProcID(aggregateDeviceID, procID)
            ioProcID = nil
        }
        if aggregateDeviceID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
            aggregateDeviceID = kAudioObjectUnknown
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = kAudioObjectUnknown
        }
    }

    func stop() {
        lock.lock()
        stopped = true
        if let block = defaultDeviceListenerBlock {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, ioQueue, block)
            defaultDeviceListenerBlock = nil
        }
        stopTapLocked()
        lock.unlock()
    }
}
#endif

// MARK: - System Audio Backend B: ScreenCaptureKit with Safe PCM Extraction (macOS 13+)

final class SCKSystemCapture: NSObject, SCStreamOutput, SCStreamDelegate {
    private let writer: PCMFileWriter
    private var stream: SCStream?
    private let sampleQueue = DispatchQueue(label: "com.librettist.sck-audio", qos: .userInitiated)
    private var loggedStart = false
    var onError: ((Error) -> Void)?

    init(writer: PCMFileWriter) {
        self.writer = writer
    }

    func start() async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let display = content.displays.first else {
            throw NSError(domain: "Librettist", code: 40, userInfo: [NSLocalizedDescriptionKey: "No display available for ScreenCaptureKit"])
        }

        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        config.capturesAudio = true
        config.excludesCurrentProcessAudio = true
        config.sampleRate = 48000
        config.channelCount = 2
        // Minimal video footprint since we only need audio.
        config.width = 2
        config.height = 2
        config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        config.showsCursor = false

        let scStream = SCStream(filter: filter, configuration: config, delegate: self)
        try scStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
        try scStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: sampleQueue)
        try await scStream.startCapture()
        self.stream = scStream
    }

    func stop() async {
        if let s = stream {
            try? await s.stopCapture()
            stream = nil
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio else { return }
        guard CMSampleBufferIsValid(sampleBuffer),
              CMSampleBufferDataIsReady(sampleBuffer),
              CMSampleBufferGetNumSamples(sampleBuffer) > 0 else { return }

        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer) else { return }
        let format = AVAudioFormat(cmAudioFormatDescription: formatDesc)

        let frameCount = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
        guard let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else { return }
        pcm.frameLength = frameCount

        // Safely copies interleaved OR deinterleaved Float32 PCM buffers without corruption.
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer,
            at: 0,
            frameCount: Int32(frameCount),
            into: pcm.mutableAudioBufferList
        )
        guard status == noErr else { return }

        if !loggedStart {
            loggedStart = true
            fputs("[system] Recording started via ScreenCaptureKit (\(Int(format.sampleRate)) Hz, \(format.channelCount) ch, interleaved=\(format.isInterleaved))\n", stderr)
        }
        writer.append(pcm)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        fputs("[system] ScreenCaptureKit stopped with error: \(error.localizedDescription)\n", stderr)
        onError?(error)
    }
}

// MARK: - CLI & Entrypoint

enum CaptureBackend: String {
    case auto
    case coreaudio
    case sck
}

struct Options {
    var outputDir: String = "."
    var captureSystem: Bool = true
    var captureMic: Bool = true
    var backend: CaptureBackend = .auto
    var checkPermissionsOnly: Bool = false
}

func parseArgs() -> Options {
    var opts = Options()
    let args = CommandLine.arguments
    var i = 1
    while i < args.count {
        switch args[i] {
        case "--output-dir", "-o":
            if i + 1 < args.count {
                opts.outputDir = args[i + 1]
                i += 1
            }
        case "--backend", "-b":
            if i + 1 < args.count {
                if let parsed = CaptureBackend(rawValue: args[i + 1].lowercased()) {
                    opts.backend = parsed
                } else {
                    fputs("ERROR: Invalid --backend '\(args[i + 1])'. Use auto, coreaudio, or sck.\n", stderr)
                    exit(1)
                }
                i += 1
            }
        case "--no-mic":
            opts.captureMic = false
        case "--no-system":
            opts.captureSystem = false
        case "--check-permissions":
            opts.checkPermissionsOnly = true
        case "--help", "-h":
            print("""
            Usage: meeting-recorder --output-dir <dir> [--no-mic] [--no-system] [--backend auto|coreaudio|sck] [--check-permissions]
            Captures macOS system audio and microphone into system.wav and mic.wav until SIGINT/SIGTERM.
            """)
            exit(0)
        default:
            break
        }
        i += 1
    }
    return opts
}

@main
struct MeetingRecorderApp {
    static func main() async {
        setvbuf(stderr, nil, _IONBF, 0)
        setvbuf(stdout, nil, _IONBF, 0)
        let opts = parseArgs()

        // 1. Microphone permission check.
        if opts.captureMic {
            let micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
            if micStatus == .notDetermined {
                let granted = await AVCaptureDevice.requestAccess(for: .audio)
                if !granted {
                    fputs("WARNING: Microphone permission denied. Grant access in System Settings -> Privacy & Security -> Microphone.\n", stderr)
                }
            } else if micStatus == .denied || micStatus == .restricted {
                fputs("WARNING: Microphone permission denied. Grant access in System Settings -> Privacy & Security -> Microphone.\n", stderr)
            }
        }

        // 2. Permission check mode.
        if opts.checkPermissionsOnly {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                let displayInfo = content.displays.first.map { "\($0.width)x\($0.height)" } ?? "none"
                #if HAS_COREAUDIO_TAP
                let tapSupport = ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(majorVersion: 14, minorVersion: 2, patchVersion: 0))
                    ? "CoreAudio Process Tap (macOS 14.2+)"
                    : "ScreenCaptureKit (macOS 13–14.1)"
                #else
                let tapSupport = "ScreenCaptureKit (compiled without CoreAudio Process Tap SDK)"
                #endif
                print("OK: Audio & ScreenCaptureKit permissions granted (display: \(displayInfo), default system backend: \(tapSupport)).")
                exit(0)
            } catch {
                fputs("ERROR: Failed to verify Screen & System Audio Recording permission: \(error.localizedDescription)\n", stderr)
                fputs("Grant 'Screen & System Audio Recording' permission to your terminal in System Settings -> Privacy & Security.\n", stderr)
                exit(2)
            }
        }

        let outURL = URL(fileURLWithPath: opts.outputDir, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: outURL, withIntermediateDirectories: true)
        } catch {
            fputs("ERROR: Could not create output directory \(opts.outputDir): \(error.localizedDescription)\n", stderr)
            exit(4)
        }

        var systemWriter: PCMFileWriter?
        var micWriter: PCMFileWriter?
        var micCapture: MicrophoneCapture?
        var sckCapture: SCKSystemCapture?
        #if HAS_COREAUDIO_TAP
        var coreAudioCapture: AnyObject?
        #endif

        // 3. Start system audio capture.
        if opts.captureSystem {
            do {
                let writer = try PCMFileWriter(
                    label: "system",
                    outputURL: outURL.appendingPathComponent("system.wav"),
                    sampleRate: 48000.0,
                    channels: 2
                )
                systemWriter = writer

                var startedCoreAudio = false
                #if HAS_COREAUDIO_TAP
                if opts.backend != .sck {
                    if #available(macOS 14.2, *) {
                        do {
                            let ca = CoreAudioSystemCapture(writer: writer)
                            try ca.start()
                            coreAudioCapture = ca
                            startedCoreAudio = true
                        } catch {
                            if opts.backend == .coreaudio {
                                fputs("ERROR: CoreAudio Process Tap failed: \(error.localizedDescription)\n", stderr)
                                exit(5)
                            }
                            fputs("WARNING: CoreAudio Process Tap unavailable (\(error.localizedDescription)); falling back to ScreenCaptureKit...\n", stderr)
                        }
                    } else if opts.backend == .coreaudio {
                        fputs("ERROR: --backend coreaudio requires macOS 14.2+.\n", stderr)
                        exit(5)
                    }
                }
                #else
                if opts.backend == .coreaudio {
                    fputs("ERROR: Binary was compiled without macOS 14.2+ CoreAudio Process Tap SDK.\n", stderr)
                    exit(5)
                }
                #endif

                if !startedCoreAudio {
                    let sck = SCKSystemCapture(writer: writer)
                    try await sck.start()
                    sckCapture = sck
                }
            } catch {
                fputs("ERROR: Failed to start system audio capture: \(error.localizedDescription)\n", stderr)
                fputs("Grant 'Screen & System Audio Recording' permission to your terminal in System Settings -> Privacy & Security.\n", stderr)
                exit(5)
            }
        }

        // 4. Start microphone capture via AVAudioEngine (independent of system audio).
        if opts.captureMic {
            do {
                let writer = try PCMFileWriter(
                    label: "mic",
                    outputURL: outURL.appendingPathComponent("mic.wav"),
                    sampleRate: 48000.0,
                    channels: 1
                )
                micWriter = writer
                let mic = MicrophoneCapture(writer: writer)
                try mic.start()
                micCapture = mic
            } catch {
                fputs("WARNING: Failed to start microphone capture: \(error.localizedDescription)\n", stderr)
                if !opts.captureSystem {
                    exit(6)
                }
            }
        }

        fputs("RECORDING_STARTED pid=\(ProcessInfo.processInfo.processIdentifier)\n", stderr)
        fflush(stderr)

        // 5. Wait until SIGINT or SIGTERM.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            var resumed = false
            let lock = NSLock()
            let resumeOnce = {
                lock.lock()
                defer { lock.unlock() }
                if !resumed {
                    resumed = true
                    continuation.resume()
                }
            }

            signal(SIGINT, SIG_IGN)
            signal(SIGTERM, SIG_IGN)

            let sigIntSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
            sigIntSource.setEventHandler { resumeOnce() }
            sigIntSource.resume()

            let sigTermSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
            sigTermSource.setEventHandler { resumeOnce() }
            sigTermSource.resume()

            sckCapture?.onError = { _ in resumeOnce() }
            SignalHolder.sources = [sigIntSource, sigTermSource]
        }

        fputs("Stopping capture...\n", stderr)
        micCapture?.stop()
        #if HAS_COREAUDIO_TAP
        if #available(macOS 14.2, *), let ca = coreAudioCapture as? CoreAudioSystemCapture {
            ca.stop()
        }
        #endif
        if let sck = sckCapture {
            await sck.stop()
        }

        systemWriter?.finish()
        micWriter?.finish()
        fputs("RECORDING_STOPPED\n", stderr)
        fflush(stderr)
    }
}

enum SignalHolder {
    nonisolated(unsafe) static var sources: [DispatchSourceSignal] = []
}
