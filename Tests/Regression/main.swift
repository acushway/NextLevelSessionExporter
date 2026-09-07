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
    let sourcePixelBufferAttributes: [String: Any]? = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
    let requiredPixelBufferAttributesForRenderContext: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]

    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {}

    func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
        Self.lock.lock()
        Self.requestedTimes.append(request.compositionTime)
        Self.lock.unlock()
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
    print("All frame timing checks passed. Fixtures: \(directory.path)")
} catch {
    fputs("FAIL: \(error)\nFixtures: \(directory.path)\n", stderr)
    exit(1)
}
