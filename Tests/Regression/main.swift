// Standalone AVFoundation integration tests; run bash Tests/Regression/run.sh.
import AVFoundation

func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw NSError(domain: "FrameTimingTests", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
}

func waitUntil(_ message: String, _ condition: () -> Bool) throws {
    let deadline = Date().addingTimeInterval(60)
    while !condition() && Date() < deadline {
        RunLoop.current.run(until: Date().addingTimeInterval(0.005))
    }
    try require(condition(), "Timed out: \(message)")
}

final class TimingInstruction: NSObject, AVVideoCompositionInstructionProtocol {
    let timeRange: CMTimeRange
    let enablePostProcessing = true
    let containsTweening = false // Matches the app's VideoInstruction.
    let requiredSourceTrackIDs: [NSValue]?
    let passthroughTrackID = kCMPersistentTrackID_Invalid
    let trackID: CMPersistentTrackID

    init(track: AVAssetTrack) {
        timeRange = track.timeRange
        trackID = track.trackID
        requiredSourceTrackIDs = [NSNumber(value: track.trackID)]
    }
}

final class TimingCompositor: NSObject, AVVideoCompositing {
    static let lock = NSLock()
    static var requestedTimes: [CMTime] = []
    static var failAt: CMTime?
    let sourcePixelBufferAttributes: [String: Any]? = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
    let requiredPixelBufferAttributesForRenderContext: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]

    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {}

    func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
        Self.lock.lock()
        Self.requestedTimes.append(request.compositionTime)
        let shouldFail = Self.failAt.map { request.compositionTime >= $0 } ?? false
        Self.lock.unlock()
        if shouldFail {
            request.finish(with: NSError(domain: "ExporterRegressionCompositor", code: 7777, userInfo: [NSLocalizedDescriptionKey: "Intentional compositor failure"]))
            return
        }
        let instruction = request.videoCompositionInstruction as! TimingInstruction
        if let frame = request.sourceFrame(byTrackID: instruction.trackID) {
            request.finish(withComposedVideoFrame: frame)
        } else {
            request.finish(with: NSError(domain: "FrameTimingTests", code: 2))
        }
    }
}

let directory = FileManager.default.temporaryDirectory.appendingPathComponent("BlurVideoFrameTiming-\(UUID().uuidString)")
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
let size = CGSize(width: 160, height: 96)

func generate(name: String, durations: [CMTime]) throws -> AVAsset {
    let url = directory.appendingPathComponent("\(name)-source.mov")
    let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.h264,
        AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height),
        AVVideoCompressionPropertiesKey: [AVVideoAllowFrameReorderingKey: false]
    ])
    input.mediaTimeScale = 120000
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey as String: Int(size.width), kCVPixelBufferHeightKey as String: Int(size.height)
    ])
    writer.add(input)
    try require(writer.startWriting(), "Start fixture writer: \(String(describing: writer.error))")
    writer.startSession(atSourceTime: .zero)
    var time = CMTime.zero
    for (index, duration) in durations.enumerated() {
        try waitUntil("fixture writer ready") { input.isReadyForMoreMediaData || writer.status == .failed }
        try require(writer.status == .writing, "Fixture writer failed: \(String(describing: writer.error))")
        var buffer: CVPixelBuffer?
        try require(CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer) == kCVReturnSuccess, "Allocate fixture frame")
        let frame = buffer!
        CVPixelBufferLockBaseAddress(frame, [])
        let bytes = CVPixelBufferGetBaseAddress(frame)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(frame)
        for y in 0..<Int(size.height) {
            for x in 0..<Int(size.width) {
                let offset = y * stride + x * 4
                bytes[offset] = UInt8((index * 13) % 220)
                bytes[offset + 1] = UInt8((x + index) % 220)
                bytes[offset + 2] = UInt8((y + index) % 220)
                bytes[offset + 3] = 255
            }
        }
        CVPixelBufferUnlockBaseAddress(frame, [])
        try require(adaptor.append(frame, withPresentationTime: time), "Append fixture: \(String(describing: writer.error))")
        time = time + duration
    }
    writer.endSession(atSourceTime: time)
    input.markAsFinished()
    var finished = false
    writer.finishWriting { DispatchQueue.main.async { finished = true } }
    try waitUntil("finish fixture") { finished }
    try require(writer.status == .completed, "Finish fixture: \(String(describing: writer.error))")
    return AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
}

func audioAsset(duration: Double) throws -> AVAsset {
    let sampleRate = 44100
    let count = Int(ceil(duration * Double(sampleRate)))
    var wav = Data()
    func string(_ value: String) { wav.append(value.data(using: .ascii)!) }
    func integer<T: FixedWidthInteger>(_ value: T) {
        var little = value.littleEndian
        withUnsafeBytes(of: &little) { wav.append(contentsOf: $0) }
    }
    string("RIFF"); integer(UInt32(36 + count * 2)); string("WAVEfmt ")
    integer(UInt32(16)); integer(UInt16(1)); integer(UInt16(1))
    integer(UInt32(sampleRate)); integer(UInt32(sampleRate * 2)); integer(UInt16(2)); integer(UInt16(16))
    string("data"); integer(UInt32(count * 2))
    for index in 0..<count {
        integer(Int16(sin(Double(index) * 2 * .pi * 440 / Double(sampleRate)) * 4000))
    }
    let url = directory.appendingPathComponent("audio-\(UUID().uuidString).wav")
    try wav.write(to: url)
    return AVURLAsset(url: url)
}

// Reproduces EditVC's insertion into a new composition, including flattening
// a Photos-style composition containing scaled time ranges.
func editorAsset(_ source: AVAsset, withAudio: Bool = false) throws -> AVMutableComposition {
    let composition = AVMutableComposition()
    let sourceTrack = source.tracks(withMediaType: .video)[0]
    let track = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)!
    try track.insertTimeRange(CMTimeRange(start: .zero, duration: sourceTrack.timeRange.duration), of: sourceTrack, at: .zero)
    if withAudio {
        let audio = try audioAsset(duration: composition.duration.seconds)
        let audioTrack = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)!
        try audioTrack.insertTimeRange(CMTimeRange(start: .zero, duration: composition.duration), of: audio.tracks(withMediaType: .audio)[0], at: .zero)
    }
    return composition
}

func sampleTimes(_ asset: AVAsset) throws -> [CMTime] {
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(track: asset.tracks(withMediaType: .video)[0], outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
    reader.add(output)
    try require(reader.startReading(), "Start timestamp reader")
    var times: [CMTime] = []
    while let sample = output.copyNextSampleBuffer() { times.append(CMSampleBufferGetPresentationTimeStamp(sample)) }
    try require(reader.status == .completed, "Read timestamps: \(String(describing: reader.error))")
    return times
}

func frameColors(_ asset: AVAsset) throws -> [[Double]] {
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(track: asset.tracks(withMediaType: .video)[0], outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
    reader.add(output)
    try require(reader.startReading(), "Start frame-content reader")
    var colors: [[Double]] = []
    while let sample = output.copyNextSampleBuffer(), let buffer = CMSampleBufferGetImageBuffer(sample) {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        let bytes = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        let rowStride = CVPixelBufferGetBytesPerRow(buffer)
        var sums = [Double](repeating: 0, count: 3)
        var count = 0.0
        for y in stride(from: 0, to: CVPixelBufferGetHeight(buffer), by: 8) {
            for x in stride(from: 0, to: CVPixelBufferGetWidth(buffer), by: 8) {
                for channel in 0..<3 { sums[channel] += Double(bytes[y * rowStride + x * 4 + channel]) }
                count += 1
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, .readOnly)
        colors.append(sums.map { $0 / count })
    }
    try require(reader.status == .completed, "Read frame content")
    return colors
}

func compareContent(_ output: AVAsset, _ source: AVAsset, name: String) throws {
    let actual = try frameColors(output)
    let expected = try frameColors(source)
    try require(actual.count == expected.count, "\(name): content frame count")
    for (index, pair) in zip(actual, expected).enumerated() {
        // Allow lossy H.264 quantization while catching blank/reordered frames.
        try require(zip(pair.0, pair.1).allSatisfy { abs($0 - $1) < 20 }, "\(name): frame \(index) content changed")
    }
}

func resizedAsset(_ asset: AVAsset, preset: String) throws -> AVAsset {
    let exporter = AVAssetExportSession(asset: asset, presetName: preset)!
    exporter.outputURL = directory.appendingPathComponent("resize-\(UUID().uuidString).mov")
    exporter.outputFileType = .mov
    var finished = false
    exporter.exportAsynchronously { DispatchQueue.main.async { finished = true } }
    try waitUntil("import resize") { finished }
    try require(exporter.status == .completed, "Import resize: \(String(describing: exporter.error))")
    let resized = AVURLAsset(url: exporter.outputURL!)
    try compare(sampleTimes(resized), sampleTimes(asset), name: "\(preset) import timing")
    return resized
}

func compare(_ actual: [CMTime], _ expected: [CMTime], name: String) throws {
    try require(actual.count == expected.count, "\(name): \(actual.count) frames, expected \(expected.count)")
    for (index, pair) in zip(actual, expected).enumerated() {
        try require(abs((pair.0 - pair.1).seconds) < 0.00002, "\(name) frame \(index): \(pair.0.seconds), expected \(pair.1.seconds)")
    }
}

func export(_ asset: AVAsset, name: String, isExport: Bool, fileType: AVFileType = .mp4, timeScale: CMTimeScale? = 120000) throws {
    let track = asset.tracks(withMediaType: .video)[0]
    let composition = AVMutableVideoComposition()
    composition.customVideoCompositorClass = TimingCompositor.self
    composition.renderSize = size
    composition.instructions = [TimingInstruction(track: track)]
    composition.frameDuration = CMTime(value: 1, timescale: 30)
    composition.sourceTrackIDForFrameTiming = isExport ? track.trackID : kCMPersistentTrackID_Invalid
    try require(composition.frameDuration == CMTime(value: 1, timescale: 30), "30 fps preview/gap duration")
    try require(composition.sourceTrackIDForFrameTiming == (isExport ? track.trackID : kCMPersistentTrackID_Invalid), "Timing track")
    TimingCompositor.lock.lock()
    TimingCompositor.requestedTimes = []
    TimingCompositor.lock.unlock()

    let exporter = NextLevelSessionExporter(withAsset: asset)
    exporter.videoComposition = composition
    if let timeScale = timeScale { exporter.videoMediaTimeScale = timeScale }
    exporter.outputURL = directory.appendingPathComponent("\(name)-\(isExport ? "export" : "preview").\(fileType == .mp4 ? "mp4" : "mov")")
    exporter.outputFileType = fileType
    let rate = CGFloat(track.nominalFrameRate)
    exporter.videoOutputConfiguration = [
        AVVideoCodecKey: AVVideoCodecType.h264,
        AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height),
        AVVideoCompressionPropertiesKey: [
            AVVideoAverageBitRateKey: Int(size.width * size.height * rate * 2.4 * 0.07),
            AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel
        ]
    ]
    exporter.audioOutputConfiguration = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVEncoderBitRateKey: 128000, AVNumberOfChannelsKey: 2, AVSampleRateKey: 44100]
    var result: Result<AVAssetExportSession.Status, Error>?
    exporter.export { result = $0 }
    try waitUntil("export \(name)") { result != nil }
    let status = try result!.get()
    try require(status == .completed, "Export \(name) failed")
    let saved = AVURLAsset(url: exporter.outputURL!)
    let actual = try sampleTimes(saved)
    let sourceTimes = try sampleTimes(asset)
    if isExport {
        try compare(actual, sourceTimes, name: "\(name) output")
        try compareContent(saved, asset, name: name)
    } else {
        // AVFoundation may omit duplicate frames when containsTweening is false.
        // The preview is capped at 30 fps, including slower parts of VFR clips.
        let maxSourceGap = zip(sourceTimes.dropFirst(), sourceTimes).map { ($0 - $1).seconds }.max()!
        try require(actual.first == .zero, "\(name): preview start")
        try require(actual.count <= Int(ceil(track.timeRange.duration.seconds * 30)), "\(name): preview exceeds 30 fps")
        for time in actual {
            try require(abs(time.seconds * 30 - (time.seconds * 30).rounded()) < 0.001, "\(name): preview off 30 fps grid")
        }
        for (next, previous) in zip(actual.dropFirst(), actual) {
            let delta = (next - previous).seconds
            try require(delta >= 1.0 / 30 - 0.00002 && delta <= maxSourceGap + 1.0 / 30 + 0.00002, "\(name): preview cadence gap")
        }
        try require(actual.last!.seconds >= track.timeRange.duration.seconds - maxSourceGap - 1.0 / 30, "\(name): preview ended early")
    }
    TimingCompositor.lock.lock()
    let requests = TimingCompositor.requestedTimes.sorted { $0 < $1 }
    TimingCompositor.lock.unlock()
    try compare(requests, isExport ? sourceTimes : actual, name: "\(name) compositor requests")
    // Preview is normally played against the original asset's duration, not
    // written to a file; only exports need to preserve the muxed track duration.
    if isExport {
        try require(abs(saved.tracks(withMediaType: .video)[0].timeRange.duration.seconds - track.timeRange.duration.seconds) < 0.035, "\(name): video duration changed")
    }
    if !asset.tracks(withMediaType: .audio).isEmpty {
        try require(saved.tracks(withMediaType: .audio).count == 1, "\(name): missing audio")
        try require(abs(saved.tracks(withMediaType: .audio)[0].timeRange.duration.seconds - asset.duration.seconds) < 0.05, "\(name): audio duration changed")
    }
    print("PASS \(name) \(isExport ? "source timing" : "30 fps preview"): \(actual.count) frames, estimate \(rate) fps")
}

do {
    if ProcessInfo.processInfo.environment["EXPORTER_TESTS"] != "lifecycle" {
    try require(NextLevelSessionExporter().videoMediaTimeScale == 0, "Existing callers retain default writer precision")
    for fps: Int32 in [24, 25, 30, 50, 60, 120, 240] {
        let source = try generate(name: "\(fps)fps", durations: Array(repeating: CMTime(value: 1, timescale: fps), count: Int(fps) * 2))
        let asset = try editorAsset(source, withAudio: fps == 60)
        try export(asset, name: "\(fps)fps", isExport: true)
        if fps == 30 {
            try export(asset, name: "30fps-default-writer", isExport: true, timeScale: nil)
        }
        if fps == 60 {
            try export(asset, name: "60fps-mov", isExport: true, fileType: .mov)
            try export(asset, name: "60fps", isExport: false)
            for preset in [AVAssetExportPreset1280x720, AVAssetExportPreset1920x1080, AVAssetExportPreset3840x2160] {
                try export(editorAsset(resizedAsset(source, preset: preset)), name: "60fps-\(preset)", isExport: true)
            }
        }
    }
    for fps: Int32 in [24000, 30000, 60000] {
        let source = try generate(name: "\(fps)-1001", durations: Array(repeating: CMTime(value: 1001, timescale: fps), count: Int(fps / 1000) * 2))
        try export(editorAsset(source), name: "\(fps)-1001", isExport: true)
    }
    let variable = try generate(name: "variable", durations: (0..<90).map { CMTime(value: 1, timescale: $0 < 60 ? 60 : 24) })
    try export(editorAsset(variable, withAudio: true), name: "variable", isExport: true)
    try export(editorAsset(variable), name: "variable-mov", isExport: true, fileType: .mov)
    try export(editorAsset(variable), name: "variable", isExport: false)
    try export(editorAsset(resizedAsset(variable, preset: AVAssetExportPreset1920x1080)), name: "variable-resized", isExport: true)
    let slowSource = try generate(name: "slow-motion", durations: Array(repeating: CMTime(value: 1, timescale: 120), count: 240))
    let slow = try editorAsset(slowSource)
    slow.scaleTimeRange(CMTimeRange(start: CMTime(value: 1, timescale: 2), duration: CMTime(value: 1, timescale: 1)), toDuration: CMTime(value: 4, timescale: 1))
    try export(editorAsset(slow, withAudio: true), name: "slow-motion", isExport: true)
    let segmented = AVMutableComposition()
    let segmentedTrack = segmented.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)!
    var insertionTime = CMTime.zero
    for (index, speed) in [0.25, 0.5, 1.0, 2.0, 4.0].enumerated() {
        let sourceRange = CMTimeRange(start: CMTime(value: Int64(index * 48), timescale: 120), duration: CMTime(value: 48, timescale: 120))
        try segmentedTrack.insertTimeRange(sourceRange, of: slowSource.tracks(withMediaType: .video)[0], at: insertionTime)
        let scaledDuration = CMTimeMultiplyByFloat64(sourceRange.duration, multiplier: 1 / speed)
        segmentedTrack.scaleTimeRange(CMTimeRange(start: insertionTime, duration: sourceRange.duration), toDuration: scaledDuration)
        insertionTime = insertionTime + scaledDuration
    }
    try export(editorAsset(segmented, withAudio: true), name: "five-variable-speed-segments", isExport: true)
    print("All frame timing checks passed. Fixtures: \(directory.path)")
    }
} catch {
    fputs("FAIL: \(error)\nFixtures: \(directory.path)\n", stderr)
    exit(1)
}

func lifecycleExporter(_ asset: AVAsset) -> NextLevelSessionExporter {
    let exporter = NextLevelSessionExporter(withAsset: asset)
    exporter.outputURL = directory.appendingPathComponent("lifecycle-\(UUID().uuidString).mp4")
    exporter.outputFileType = .mp4
    exporter.videoMediaTimeScale = 120000
    exporter.videoOutputConfiguration = [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 160, AVVideoHeightKey: 96]
    let track = asset.tracks(withMediaType: .video)[0]
    let composition = AVMutableVideoComposition()
    composition.customVideoCompositorClass = TimingCompositor.self
    composition.frameDuration = CMTime(value: 1, timescale: 30)
    composition.sourceTrackIDForFrameTiming = track.trackID
    composition.renderSize = size
    composition.instructions = [TimingInstruction(track: track)]
    exporter.videoComposition = composition
    return exporter
}

func lifecycleResult(_ exporter: NextLevelSessionExporter, cancel: Bool = false) throws -> Result<AVAssetExportSession.Status, Error> {
    var results: [Result<AVAssetExportSession.Status, Error>] = []
    var allOnMainThread = true
    exporter.export {
        allOnMainThread = allOnMainThread && Thread.isMainThread
        results.append($0)
    }
    if cancel {
        exporter.cancelExport()
        exporter.cancelExport() // Repeated cancellation must not double-complete.
    }
    try waitUntil("lifecycle completion") { !results.isEmpty }
    RunLoop.current.run(until: Date().addingTimeInterval(0.25))
    try require(results.count == 1, "Expected exactly one completion, got \(results.count)")
    try require(allOnMainThread, "Completion must run on the main thread")
    return results[0]
}

func failure(_ result: Result<AVAssetExportSession.Status, Error>) throws -> Error {
    switch result {
    case .success(let status):
        throw NSError(domain: "RegressionExpectedFailure", code: status.rawValue)
    case .failure(let error):
        return error
    }
}

func isCancelled(_ error: Error) -> Bool {
    guard let error = error as? NextLevelSessionExporterError else { return false }
    if case .cancelled = error { return true }
    return false
}

do {
    if ProcessInfo.processInfo.environment["EXPORTER_TESTS"] != "timing" {
        let asset = try editorAsset(generate(name: "lifecycle", durations: Array(repeating: CMTime(value: 1, timescale: 60), count: 120)))
        let broken = lifecycleExporter(asset)
        TimingCompositor.lock.lock()
        TimingCompositor.failAt = CMTime(value: 1, timescale: 10)
        TimingCompositor.lock.unlock()
        let readError = try failure(lifecycleResult(broken))
        TimingCompositor.lock.lock()
        TimingCompositor.failAt = nil
        TimingCompositor.lock.unlock()
        try require(!isCancelled(readError), "A compositor/read failure was mislabeled as cancelled: \(readError)")
        let nsError = readError as NSError
        try require(nsError.domain == AVFoundationErrorDomain || nsError.domain == "ExporterRegressionCompositor", "Underlying reader error lost: \(nsError)")
        try require(!FileManager.default.fileExists(atPath: broken.outputURL!.path), "Failed export left a partial file")
        print("PASS compositor/read failure preserved: \(nsError.domain) \(nsError.code)")

        let cancelled = lifecycleExporter(asset)
        let cancelError = try failure(lifecycleResult(cancelled, cancel: true))
        try require(isCancelled(cancelError), "User cancellation was not reported as cancelled")
        try require(!FileManager.default.fileExists(atPath: cancelled.outputURL!.path), "Cancelled export left a partial file")
        print("PASS deliberate cancellation, repeated cancellation and partial-file cleanup")

        let missingAsset = NextLevelSessionExporter()
        let missingError = try failure(lifecycleResult(missingAsset))
        try require(!isCancelled(missingError), "Missing asset incorrectly reported cancellation")
        print("PASS missing configuration completes once")

        let missingOutput = lifecycleExporter(asset)
        missingOutput.outputURL = nil
        let missingOutputError = try failure(lifecycleResult(missingOutput))
        try require(!isCancelled(missingOutputError), "Missing destination incorrectly reported cancellation")
        print("PASS missing destination completes once")

        let invalidSettings = lifecycleExporter(asset)
        invalidSettings.videoOutputConfiguration = [AVVideoCodecKey: AVVideoCodecType.h264]
        let settingsError = try failure(lifecycleResult(invalidSettings))
        try require(!isCancelled(settingsError), "Invalid video settings incorrectly reported cancellation")
        print("PASS invalid video settings stop setup and complete once")

        let occupied = lifecycleExporter(asset)
        let sentinel = Data("Do not remove a pre-existing file".utf8)
        try sentinel.write(to: occupied.outputURL!)
        let setupError = try failure(lifecycleResult(occupied))
        try require(!isCancelled(setupError), "Writer setup error was reported as cancelled")
        let preserved = try Data(contentsOf: occupied.outputURL!)
        try require(preserved == sentinel, "Setup failure deleted or altered an existing file")
        print("PASS existing output file reports a failure and remains untouched")

        let unwritable = lifecycleExporter(asset)
        unwritable.outputURL = directory.appendingPathComponent("missing-directory/output.mp4")
        let destinationError = try failure(lifecycleResult(unwritable))
        try require(!isCancelled(destinationError), "Invalid destination was reported as cancelled")
        print("PASS invalid destination completes once with a failure")

        let nextExport = lifecycleExporter(asset)
        let nextStatus = try lifecycleResult(nextExport).get()
        try require(nextStatus == .completed, "New export failed after cancellation/failure")
        try compare(sampleTimes(AVURLAsset(url: nextExport.outputURL!)), sampleTimes(asset), name: "export after failure/cancellation")
        print("PASS successful export after failure and cancellation")
        print("All lifecycle checks passed.")
    }
} catch {
    fputs("FAIL lifecycle: \(error)\nFixtures: \(directory.path)\n", stderr)
    exit(1)
}
