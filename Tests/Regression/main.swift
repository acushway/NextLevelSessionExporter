// Standalone AVFoundation integration tests; run bash Tests/Regression/run.sh.
import AVFoundation
import AudioToolbox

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

// MARK: - Failure reporting and audio format

struct MarkerError: Error {}

func checkFailureErrorTruthTable() throws {
    typealias E = NextLevelSessionExporterError
    let check = NextLevelSessionExporter.failureError
    // A failing side cancels the other as cleanup - the real error must win.
    try require(check(.cancelled, nil, .failed, MarkerError()) is MarkerError, "writer failure with cancelled reader")
    try require(check(.failed, MarkerError(), .cancelled, nil) is MarkerError, "reader failure with cancelled writer")
    try require(check(.failed, MarkerError(), .failed, nil) is MarkerError, "reader failure outranks writer failure")
    try require(check(.failed, nil, .cancelled, nil) as? E == .readingFailure, "reader failure without error")
    try require(check(.cancelled, nil, .failed, nil) as? E == .writingFailure, "writer failure without error")
    try require(check(.cancelled, nil, .cancelled, nil) as? E == .cancelled, "genuine cancel")
    try require(check(.reading, nil, .cancelled, nil) as? E == .cancelled, "writer-only cancel")
    try require(check(.completed, nil, .completed, nil) == nil, "healthy completion")
    try require(check(.completed, nil, .writing, nil) == nil, "healthy in-flight statuses")
    print("PASS failureError truth table")
}

// Clips are synthesised at runtime (no fixture files): h264 video plus an N-channel tone.
// AAC is tried first, as phones record it; LPCM in a .mov is the fallback when the
// platform's AAC encoder will not take the layout. Either way the reader-side conversion
// to stereo is what is under test.
let clipSampleRate: Double = 48000

func channelLayoutTags(_ channels: Int) -> [AudioChannelLayoutTag?] {
    switch channels {
    case 4: return [kAudioChannelLayoutTag_Quadraphonic, kAudioChannelLayoutTag_AAC_4_0]
    case 6: return [kAudioChannelLayoutTag_MPEG_5_1_A, kAudioChannelLayoutTag_AAC_5_1]
    default: return [nil]
    }
}

// AVAssetWriterInput raises an uncatchable Objective-C exception for a layout its encoder
// does not support, so only offer AAC layouts the encoder advertises.
func aacLayoutTags(_ channels: Int) -> [AudioChannelLayoutTag?] {
    let preferred = channelLayoutTags(channels)
    guard preferred.contains(where: { $0 != nil }) else { return preferred }
    var asbd = AudioStreamBasicDescription(mSampleRate: clipSampleRate, mFormatID: kAudioFormatMPEG4AAC, mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: 1024, mBytesPerFrame: 0, mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 0, mReserved: 0)
    let asbdSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
    var size: UInt32 = 0
    guard AudioFormatGetPropertyInfo(kAudioFormatProperty_AvailableEncodeChannelLayoutTags, asbdSize, &asbd, &size) == noErr, size > 0 else { return [] }
    var available = [AudioChannelLayoutTag](repeating: 0, count: Int(size) / MemoryLayout<AudioChannelLayoutTag>.size)
    guard AudioFormatGetProperty(kAudioFormatProperty_AvailableEncodeChannelLayoutTags, asbdSize, &asbd, &size, &available) == noErr else { return [] }
    return preferred.filter { tag in tag.map { available.contains($0) } ?? false }
}

func layout(_ tag: AudioChannelLayoutTag) -> AudioChannelLayout {
    var layout = AudioChannelLayout()
    layout.mChannelLayoutTag = tag
    return layout
}

func audioChannelCount(_ asset: AVAsset) -> Int? {
    guard let description = asset.tracks(withMediaType: .audio).first?.formatDescriptions.first,
          let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description as! CMAudioFormatDescription) else { return nil }
    return Int(asbd.pointee.mChannelsPerFrame)
}

func audioFormatID(_ asset: AVAsset) -> AudioFormatID? {
    guard let description = asset.tracks(withMediaType: .audio).first?.formatDescriptions.first else { return nil }
    return CMFormatDescriptionGetMediaSubType(description as! CMFormatDescription)
}

func pcmSample(channels: Int, frames: Int, start: Int, format: CMAudioFormatDescription) throws -> CMSampleBuffer {
    var samples = [Int16](repeating: 0, count: frames * channels)
    for frame in 0..<frames {
        let value = Int16(sin(Double(start + frame) / clipSampleRate * 440 * 2 * .pi) * 4000)
        for channel in 0..<channels { samples[frame * channels + channel] = value }
    }
    let length = samples.count * 2
    var block: CMBlockBuffer?
    try require(CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: length, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: length, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr, "Audio block")
    try require(samples.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block!, offsetIntoDestination: 0, dataLength: length) } == noErr, "Audio bytes")
    var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(clipSampleRate)), presentationTimeStamp: CMTime(value: CMTimeValue(start), timescale: CMTimeScale(clipSampleRate)), decodeTimeStamp: .invalid)
    var sampleSize = channels * 2
    var sample: CMSampleBuffer?
    try require(CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: frames, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize, sampleBufferOut: &sample) == noErr, "Audio sample")
    return sample!
}

func writeClip(url: URL, fileType: AVFileType, audioSettings: [String: Any], channels: Int, seconds: Double) throws {
    let writer = try AVAssetWriter(outputURL: url, fileType: fileType)
    let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height)])
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoInput, sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey as String: Int(size.width), kCVPixelBufferHeightKey as String: Int(size.height)
    ])
    let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
    try require(writer.canAdd(videoInput) && writer.canAdd(audioInput), "Clip writer refused inputs")
    writer.add(videoInput)
    writer.add(audioInput)
    try require(writer.startWriting(), "Start clip writer: \(String(describing: writer.error))")
    writer.startSession(atSourceTime: .zero)

    var asbd = AudioStreamBasicDescription(mSampleRate: clipSampleRate, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, mBytesPerPacket: UInt32(2 * channels), mFramesPerPacket: 1, mBytesPerFrame: UInt32(2 * channels), mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 16, mReserved: 0)
    var format: CMAudioFormatDescription?
    if let tag = channelLayoutTags(channels).compactMap({ $0 }).first {
        var channelLayout = layout(tag)
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: MemoryLayout<AudioChannelLayout>.size, layout: &channelLayout, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &format)
    } else {
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &format)
    }
    try require(format != nil, "Audio format description")

    // Feed both inputs as they become ready: the writer holds back an input that runs
    // ahead, so "all video then all audio" would deadlock.
    let group = DispatchGroup()
    let lock = NSLock()
    var failure: Error?
    func record(_ error: Error) { lock.lock(); if failure == nil { failure = error }; lock.unlock() }
    let frameCount = Int(seconds * 30)
    var frame = 0
    var videoDone = false
    group.enter()
    videoInput.requestMediaDataWhenReady(on: DispatchQueue(label: "clip.video")) {
        while videoInput.isReadyForMoreMediaData && !videoDone {
            do {
                guard frame < frameCount else { throw CancellationError() }
                var buffer: CVPixelBuffer?
                try require(CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer) == kCVReturnSuccess, "Clip frame")
                CVPixelBufferLockBaseAddress(buffer!, [])
                memset(CVPixelBufferGetBaseAddress(buffer!)!, Int32((frame * 7) % 200 + 30), CVPixelBufferGetBytesPerRow(buffer!) * CVPixelBufferGetHeight(buffer!))
                CVPixelBufferUnlockBaseAddress(buffer!, [])
                try require(adaptor.append(buffer!, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 30)), "Clip video append: \(String(describing: writer.error))")
                frame += 1
            } catch {
                if !(error is CancellationError) { record(error) }
                videoDone = true
                videoInput.markAsFinished()
                group.leave()
            }
        }
    }
    let audioFrameCount = Int(seconds * clipSampleRate)
    var audioFrame = 0
    var audioDone = false
    group.enter()
    audioInput.requestMediaDataWhenReady(on: DispatchQueue(label: "clip.audio")) {
        while audioInput.isReadyForMoreMediaData && !audioDone {
            do {
                guard audioFrame < audioFrameCount else { throw CancellationError() }
                let frames = min(4800, audioFrameCount - audioFrame)
                let sample = try pcmSample(channels: channels, frames: frames, start: audioFrame, format: format!)
                try require(audioInput.append(sample), "Clip audio append: \(String(describing: writer.error))")
                audioFrame += frames
            } catch {
                if !(error is CancellationError) { record(error) }
                audioDone = true
                audioInput.markAsFinished()
                group.leave()
            }
        }
    }
    // An encoder that will not take a layout never becomes ready rather than failing.
    guard group.wait(timeout: .now() + 20) == .success else {
        writer.cancelWriting()
        throw NSError(domain: "AudioFormatTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Clip writing stalled"])
    }
    if let failure = failure { writer.cancelWriting(); throw failure }
    let finished = DispatchSemaphore(value: 0)
    writer.finishWriting { finished.signal() }
    try require(finished.wait(timeout: .now() + 20) == .success && writer.status == .completed, "Finish clip: \(String(describing: writer.error))")
}

func multichannelClip(channels: Int) throws -> (asset: AVAsset, encoding: String) {
    var candidates: [(String, AVFileType, [String: Any])] = []
    for tag in aacLayoutTags(channels) {
        var settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVNumberOfChannelsKey: channels, AVSampleRateKey: clipSampleRate, AVEncoderBitRateKey: 64000 * channels]
        if let tag = tag { var channelLayout = layout(tag); settings[AVChannelLayoutKey] = Data(bytes: &channelLayout, count: MemoryLayout<AudioChannelLayout>.size) }
        candidates.append(("AAC", .mp4, settings))
    }
    for tag in channelLayoutTags(channels) {
        var settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVNumberOfChannelsKey: channels, AVSampleRateKey: clipSampleRate, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false]
        if let tag = tag { var channelLayout = layout(tag); settings[AVChannelLayoutKey] = Data(bytes: &channelLayout, count: MemoryLayout<AudioChannelLayout>.size) }
        candidates.append(("LPCM", .mov, settings))
    }
    var lastError: Error?
    for (name, fileType, settings) in candidates {
        let url = directory.appendingPathComponent("audio-\(channels)ch-\(UUID().uuidString).\(fileType == .mp4 ? "mp4" : "mov")")
        do {
            try writeClip(url: url, fileType: fileType, audioSettings: settings, channels: channels, seconds: 2)
            let asset = AVURLAsset(url: url)
            // Only a clip that really carries N channels may prove anything.
            if audioChannelCount(asset) == channels { return (asset, name) }
        } catch {
            lastError = error
        }
    }
    throw lastError ?? NSError(domain: "AudioFormatTests", code: 2, userInfo: [NSLocalizedDescriptionKey: "No \(channels)ch encoding worked"])
}

func checkMultichannelAudioExportsAsStereo() throws {
    for channels in [1, 2, 4, 6] {
        let (source, encoding) = try multichannelClip(channels: channels)
        // Mirrors the app: a composition with the video track and the first audio track.
        let composition = AVMutableComposition()
        let range = CMTimeRange(start: .zero, duration: source.duration)
        try composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)!.insertTimeRange(range, of: source.tracks(withMediaType: .video)[0], at: .zero)
        try composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)!.insertTimeRange(range, of: source.tracks(withMediaType: .audio)[0], at: .zero)

        let exporter = NextLevelSessionExporter(withAsset: composition)
        exporter.outputURL = directory.appendingPathComponent("audio-\(channels)ch-export.mp4")
        exporter.outputFileType = .mp4
        exporter.videoOutputConfiguration = [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height), AVVideoScalingModeKey: AVVideoScalingModeResizeAspectFill]
        exporter.audioOutputConfiguration = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVEncoderBitRateKey: NSNumber(integerLiteral: 128000), AVNumberOfChannelsKey: NSNumber(integerLiteral: 2), AVSampleRateKey: NSNumber(value: Float(44100))]
        var result: Result<AVAssetExportSession.Status, Error>?
        exporter.export { result = $0 }
        try waitUntil("export \(channels)ch audio") { result != nil }
        switch result! {
        case .success(let status):
            try require(status == .completed, "\(channels)ch source: status \(status.rawValue)")
        case .failure(let error):
            let nsError = error as NSError
            let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError
            throw NSError(domain: "AudioFormatTests", code: 3, userInfo: [NSLocalizedDescriptionKey: "\(channels)ch source (\(encoding)) failed in \(exporter.failureSource ?? "-"): \(nsError.domain) \(nsError.code), underlying \(underlying?.domain ?? "-") \(underlying?.code ?? 0)"])
        }
        let output = AVURLAsset(url: exporter.outputURL!)
        try require(audioChannelCount(output) == 2, "\(channels)ch source: output has \(audioChannelCount(output) ?? 0) channels")
        try require(audioFormatID(output) == kAudioFormatMPEG4AAC, "\(channels)ch source: output audio is not AAC")
        print("PASS \(channels)ch \(encoding) source audio exports as 2ch AAC")
    }
}

// The completion handler must be able to read the new diagnostics. Exactly-once delivery,
// "failure is not cancellation" and file cleanup are covered by the lifecycle checks above.
func diagnosticsInsideHandler(_ exporter: NextLevelSessionExporter, cancel: Bool = false) throws -> (String?, Bool) {
    var seen: [(String?, Bool)] = []
    exporter.export { _ in seen.append((exporter.failureSource, exporter.cancelRequested)) }
    if cancel { exporter.cancelExport() }
    try waitUntil("diagnostics completion") { !seen.isEmpty }
    return seen[0]
}

func checkDiagnostics() throws {
    let asset = try editorAsset(generate(name: "diagnostics", durations: Array(repeating: CMTime(value: 1, timescale: 60), count: 120)))
    TimingCompositor.lock.lock()
    TimingCompositor.failAt = CMTime(value: 1, timescale: 10)
    TimingCompositor.lock.unlock()
    let failed = try diagnosticsInsideHandler(lifecycleExporter(asset))
    TimingCompositor.lock.lock()
    TimingCompositor.failAt = nil
    TimingCompositor.lock.unlock()
    try require(failed.0 == "reader" && !failed.1, "Compositor failure: failureSource \(failed.0 ?? "nil"), cancelRequested \(failed.1)")
    let cancelled = try diagnosticsInsideHandler(lifecycleExporter(asset), cancel: true)
    try require(cancelled.0 == nil && cancelled.1, "Cancel: failureSource \(cancelled.0 ?? "nil"), cancelRequested \(cancelled.1)")
    let setup = try diagnosticsInsideHandler(NextLevelSessionExporter())
    try require(setup.0 == nil && !setup.1, "Setup failure: failureSource \(setup.0 ?? "nil"), cancelRequested \(setup.1)")
    print("PASS failureSource/cancelRequested readable inside the completion handler")
}

// MARK: - Near-end reader failure rescue

// A 10 s h264 + SILENT stereo AAC mp4 with the moov atom first, then cut short: the index
// still lists every sample but the last bytes of mdat are gone, so AVAssetReader fails with
// -11880 / -12551 ("invalid sample cursor") close to the end, as some downloaded files do.
func truncatedClip(keeping fraction: Double) throws -> AVAsset {
    let full = directory.appendingPathComponent("truncate-source.mp4")
    if !FileManager.default.fileExists(atPath: full.path) {
        let writer = try AVAssetWriter(outputURL: full, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true // moov before mdat, so truncation keeps the index
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height)])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoInput, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: Int(size.width), kCVPixelBufferHeightKey as String: Int(size.height)
        ])
        let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVNumberOfChannelsKey: 2, AVSampleRateKey: clipSampleRate, AVEncoderBitRateKey: 128000])
        writer.add(videoInput)
        writer.add(audioInput)
        try require(writer.startWriting(), "Start truncation clip writer: \(String(describing: writer.error))")
        writer.startSession(atSourceTime: .zero)
        var asbd = AudioStreamBasicDescription(mSampleRate: clipSampleRate, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 2, mBitsPerChannel: 16, mReserved: 0)
        var format: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &format)
        let seconds = 10.0
        let group = DispatchGroup()
        var frame = 0, audioFrame = 0
        var videoDone = false, audioDone = false
        group.enter()
        videoInput.requestMediaDataWhenReady(on: DispatchQueue(label: "truncate.video")) {
            while videoInput.isReadyForMoreMediaData && !videoDone {
                var buffer: CVPixelBuffer?
                if frame < Int(seconds * 30), CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer) == kCVReturnSuccess {
                    CVPixelBufferLockBaseAddress(buffer!, [])
                    let bytes = CVPixelBufferGetBaseAddress(buffer!)!.assumingMemoryBound(to: UInt8.self)
                    for i in 0..<(CVPixelBufferGetBytesPerRow(buffer!) * CVPixelBufferGetHeight(buffer!)) { bytes[i] = UInt8((i * 31 + frame * 17) % 251) }
                    CVPixelBufferUnlockBaseAddress(buffer!, [])
                    if adaptor.append(buffer!, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 30)) { frame += 1; continue }
                }
                videoDone = true; videoInput.markAsFinished(); group.leave()
            }
        }
        group.enter()
        audioInput.requestMediaDataWhenReady(on: DispatchQueue(label: "truncate.audio")) {
            while audioInput.isReadyForMoreMediaData && !audioDone {
                let total = Int(seconds * clipSampleRate)
                if audioFrame < total {
                    // Silence: zeroed PCM.
                    let frames = min(4800, total - audioFrame), length = frames * 4
                    var block: CMBlockBuffer?
                    CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: length, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: length, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
                    CMBlockBufferFillDataBytes(with: 0, blockBuffer: block!, offsetIntoDestination: 0, dataLength: length)
                    var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(clipSampleRate)), presentationTimeStamp: CMTime(value: CMTimeValue(audioFrame), timescale: CMTimeScale(clipSampleRate)), decodeTimeStamp: .invalid)
                    var sampleSize = 4
                    var sample: CMSampleBuffer?
                    CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: frames, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize, sampleBufferOut: &sample)
                    if let sample = sample, audioInput.append(sample) { audioFrame += frames; continue }
                }
                audioDone = true; audioInput.markAsFinished(); group.leave()
            }
        }
        try require(group.wait(timeout: .now() + 30) == .success, "Truncation clip writing stalled")
        let finished = DispatchSemaphore(value: 0)
        writer.finishWriting { finished.signal() }
        try require(finished.wait(timeout: .now() + 30) == .success && writer.status == .completed, "Finish truncation clip: \(String(describing: writer.error))")
        try require(frame == Int(seconds * 30), "Truncation clip: wrote \(frame) frames")
    }
    let data = try Data(contentsOf: full)
    let url = directory.appendingPathComponent("truncated-\(Int(fraction * 1000)).mp4")
    try data.prefix(Int(Double(data.count) * fraction)).write(to: url)
    return AVURLAsset(url: url)
}

func nearEndExport(_ source: AVAsset, tolerance: TimeInterval, excludedOSStatus: Set<Int> = []) throws -> (NextLevelSessionExporter, Result<AVAssetExportSession.Status, Error>) {
    // Mirrors the app: a composition with the video track and the audio track.
    let composition = AVMutableComposition()
    let video = source.tracks(withMediaType: .video)[0]
    try composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)!.insertTimeRange(video.timeRange, of: video, at: .zero)
    if let audio = source.tracks(withMediaType: .audio).first {
        try composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)!.insertTimeRange(CMTimeRange(start: .zero, duration: min(video.timeRange.duration, audio.timeRange.duration)), of: audio, at: .zero)
    }
    let exporter = NextLevelSessionExporter(withAsset: composition)
    exporter.nearEndReaderFailureTolerance = tolerance
    exporter.nearEndExcludedUnderlyingOSStatus = excludedOSStatus
    exporter.outputURL = directory.appendingPathComponent("near-end-\(UUID().uuidString).mp4")
    exporter.outputFileType = .mp4
    exporter.videoOutputConfiguration = [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height), AVVideoScalingModeKey: AVVideoScalingModeResizeAspectFill]
    exporter.audioOutputConfiguration = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVEncoderBitRateKey: NSNumber(integerLiteral: 128000), AVNumberOfChannelsKey: NSNumber(integerLiteral: 2), AVSampleRateKey: NSNumber(value: Float(44100))]
    var result: Result<AVAssetExportSession.Status, Error>?
    var recoveryInHandler: NearEndRecovery?
    exporter.export { result = $0; recoveryInHandler = exporter.nearEndRecovery }
    try waitUntil("near-end export") { result != nil }
    try require((recoveryInHandler == nil) == (exporter.nearEndRecovery == nil), "nearEndRecovery not set before the completion handler")
    return (exporter, result!)
}

func checkNearEndReaderFailureRescue() throws {
    try require(NextLevelSessionExporter().nearEndReaderFailureTolerance == 0, "Rescue is off by default")
    let truncated = try truncatedClip(keeping: 0.95)

    // Off (the default for other apps): the reader failure is reported as before.
    let (off, offResult) = try nearEndExport(truncated, tolerance: 0)
    let offError = try failure(offResult) as NSError
    try require(off.failureSource == "reader" && off.nearEndRecovery == nil && !off.nearEndRecoveryFailed, "Tolerance 0: source \(off.failureSource ?? "nil"), recovery \(String(describing: off.nearEndRecovery))")
    try require(!FileManager.default.fileExists(atPath: off.outputURL!.path), "Tolerance 0 left a partial file")
    let offLast = off.lastWrittenVideoTime ?? 0
    try require(off.exportDuration - offLast > 0.1 && off.exportDuration - offLast <= 2.5 && offLast >= 2, "Fixture must fail near the end: last video \(offLast) of \(off.exportDuration)")
    print("PASS truncated mp4, tolerance 0: \(offError.domain) \(offError.code) at \(String(format: "%.2f", offLast)) of \(String(format: "%.2f", off.exportDuration)) s")

    // On: success, with the rescue recorded and a playable, slightly shorter file.
    let (on, onResult) = try nearEndExport(truncated, tolerance: 2.5)
    let status = try onResult.get()
    try require(status == .completed && on.failureSource == nil && !on.nearEndRecoveryFailed, "Tolerance 2.5: status \(status.rawValue), source \(on.failureSource ?? "nil")")
    guard let recovery = on.nearEndRecovery else { throw NSError(domain: "NearEndTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Rescued export has no nearEndRecovery"]) }
    try require(recovery.readerErrorDomain == offError.domain && recovery.readerErrorCode == offError.code, "Recovery error \(recovery.readerErrorDomain) \(recovery.readerErrorCode)")
    // secondsMissing runs from the end of the last kept frame (up to one frame less than duration - lastVideoTime)
    let ptsGap = recovery.duration - recovery.lastVideoTime
    try require(recovery.secondsMissing <= ptsGap && ptsGap - recovery.secondsMissing < 0.1 && recovery.secondsMissing > 0.1 && recovery.secondsMissing <= 2.5, "secondsMissing \(recovery.secondsMissing)")
    try require(recovery.lastAudioTime != nil, "Recovery lost the last audio time")
    let saved = AVURLAsset(url: on.outputURL!)
    let times = try sampleTimes(saved) // throws unless the whole output reads back
    try require(!times.isEmpty && abs(times.last!.seconds - recovery.lastVideoTime) < 0.1, "Output last frame \(times.last?.seconds ?? -1), last written \(recovery.lastVideoTime)")
    try require(abs(saved.duration.seconds - recovery.lastVideoTime) < 0.2, "Output duration \(saved.duration.seconds), last written \(recovery.lastVideoTime)")
    try require(saved.tracks(withMediaType: .audio).count == 1, "Rescued output lost its audio")
    try require(abs((recovery.duration - recovery.secondsMissing) - saved.duration.seconds) < 0.1, "Reported missing \(recovery.secondsMissing) s, but the output is \(saved.duration.seconds) of \(recovery.duration) s")
    print("PASS truncated mp4, tolerance 2.5: rescued, \(String(format: "%.2f", recovery.secondsMissing)) s missing (\(recovery.readerErrorDomain) \(recovery.readerErrorCode) / \(recovery.underlyingCode.map(String.init) ?? "-")), output \(times.count) frames, \(String(format: "%.2f", saved.duration.seconds)) s")

    // The caller excluded this underlying OSStatus: not rescued, reported as before.
    if let offUnderlying = offError.userInfo[NSUnderlyingErrorKey] as? NSError, offUnderlying.domain == NSOSStatusErrorDomain {
        let (excluded, excludedResult) = try nearEndExport(truncated, tolerance: 2.5, excludedOSStatus: [offUnderlying.code])
        _ = try failure(excludedResult)
        try require(excluded.failureSource == "reader" && excluded.nearEndRecovery == nil && !excluded.nearEndRecoveryFailed, "Excluded OSStatus \(offUnderlying.code) was rescued")
        let (other, otherResult) = try nearEndExport(truncated, tolerance: 2.5, excludedOSStatus: [offUnderlying.code + 1])
        try require((try? otherResult.get()) == .completed && other.nearEndRecovery != nil, "A different excluded OSStatus blocked the rescue")
        print("PASS truncated mp4, excluded OSStatus \(offUnderlying.code): not rescued; other codes still rescued")
    } else {
        throw NSError(domain: "NearEndTests", code: 2, userInfo: [NSLocalizedDescriptionKey: "Fixture reader error has no underlying OSStatus"])
    }

    // Far from the end: still a reader failure, no rescue attempted.
    let (far, farResult) = try nearEndExport(try truncatedClip(keeping: 0.5), tolerance: 2.5)
    _ = try failure(farResult)
    try require(far.failureSource == "reader" && far.nearEndRecovery == nil && !far.nearEndRecoveryFailed, "Mid-file failure was rescued")
    try require(!FileManager.default.fileExists(atPath: far.outputURL!.path), "Mid-file failure left a partial file")
    print("PASS truncated mp4 at 50%, tolerance 2.5: reader failure at \(String(format: "%.2f", far.lastWrittenVideoTime ?? -1)) s is not rescued")

    // An intact clip is unaffected by the setting.
    let intact = AVURLAsset(url: directory.appendingPathComponent("truncate-source.mp4"))
    let (whole, wholeResult) = try nearEndExport(intact, tolerance: 2.5)
    let wholeStatus = try wholeResult.get()
    try require(wholeStatus == .completed && whole.nearEndRecovery == nil && whole.failureSource == nil, "Intact clip with tolerance 2.5")
    print("PASS intact mp4, tolerance 2.5: success, no recovery")
}

do {
    if ProcessInfo.processInfo.environment["EXPORTER_TESTS"] != "timing" {
        try checkFailureErrorTruthTable()
        try checkMultichannelAudioExportsAsStereo()
        try checkDiagnostics()
        try checkNearEndReaderFailureRescue()
        print("All failure reporting and audio format checks passed.")
    }
} catch {
    fputs("FAIL failure reporting/audio: \(error)\nFixtures: \(directory.path)\n", stderr)
    exit(1)
}
