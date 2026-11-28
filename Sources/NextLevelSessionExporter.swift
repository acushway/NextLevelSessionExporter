//
//  NextLevelSessionExporter.swift
//  NextLevelSessionExporter (http://nextlevel.engineering/)
//
//  Permission is hereby granted, free of charge, to any person obtaining a copy
//  of this software and associated documentation files (the "Software"), to deal
//  in the Software without restriction, including without limitation the rights
//  to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
//  copies of the Software, and to permit persons to whom the Software is
//  furnished to do so, subject to the following conditions:
//
//  The above copyright notice and this permission notice shall be included in all
//  copies or substantial portions of the Software.
//
//  THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
//  IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
//  FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
//  AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
//  LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
//  OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
//  SOFTWARE.
//

import Foundation
import AVFoundation

// MARK: - types

/// Session export errors.
public enum NextLevelSessionExporterError: Error, CustomStringConvertible {
    case setupFailure
    case readingFailure
    case writingFailure
    case cancelled
    
    public var description: String {
        get {
            switch self {
            case .setupFailure:
                return "Setup failure"
            case .readingFailure:
                return "Reading failure"
            case .writingFailure:
                return "Writing failure"
            case .cancelled:
                return "Cancelled"
            }
        }
    }
}

/// Describes an export that was rescued after the reader failed close to the end.
/// See `NextLevelSessionExporter.nearEndReaderFailureTolerance`.
public struct NearEndRecovery {
    /// The reader error that was ignored.
    public let readerErrorDomain: String
    public let readerErrorCode: Int
    /// The reader error's `NSUnderlyingErrorKey`, if it had one.
    public let underlyingDomain: String?
    public let underlyingCode: Int?
    /// Export duration minus the end of the last video frame kept, in seconds.
    public let secondsMissing: TimeInterval
    /// Last video and audio presentation times written, relative to `timeRange.start`.
    public let lastVideoTime: TimeInterval
    public let lastAudioTime: TimeInterval?
    /// The duration the export expected, in seconds.
    public let duration: TimeInterval
}

// MARK: - NextLevelSessionExporter

/// 🔄 NextLevelSessionExporter, export and transcode media in Swift
open class NextLevelSessionExporter: NSObject {

    /// Input asset for export, provided when initialized.
    public var asset: AVAsset?
    
    /// Enables video composition and parameters for the session.
    public var videoComposition: AVVideoComposition?
    
    /// Enables audio mixing and parameters for the session.
    public var audioMix: AVAudioMix?
    
    /// Output file location for the session.
    public var outputURL: URL?
    
    /// Output file type. UTI string defined in `AVMediaFormat.h`.
    public var outputFileType: AVFileType? = AVFileType.mp4
    
    /// Time range or limit of an export from `kCMTimeZero` to `kCMTimePositiveInfinity`
    public var timeRange: CMTimeRange
    
    /// Indicates if an export session should expect media data in real time.
    public var expectsMediaDataInRealTime: Bool = false
    
    /// Indicates if an export should be optimized for network use.
    public var optimizeForNetworkUse: Bool = false
    
    /// Metadata to be added to an export.
    public var metadata: [AVMetadataItem]?
    
    /// Video input configuration dictionary, using keys defined in `<CoreVideo/CVPixelBuffer.h>`
    public var videoInputConfiguration: [String : Any]?
    
    /// Video output configuration dictionary, using keys defined in `<AVFoundation/AVVideoSettings.h>`
    public var videoOutputConfiguration: [String : Any]?

    /// Video timestamp precision. Zero retains AVAssetWriterInput's default.
    /// Set before export to preserve fractional and high-frame-rate timing.
    public var videoMediaTimeScale: CMTimeScale = 0
    
    /// Audio output configuration dictionary, using keys defined in `<AVFoundation/AVAudioSettings.h>`
    public var audioOutputConfiguration: [String : Any]?
    
    /// Export session status state.
    public var status: AVAssetExportSession.Status {
        get {
            if let writer = self._writer {
                switch writer.status {
                case .writing:
                    return .exporting
                case .failed:
                    return .failed
                case .completed:
                    return .completed
                case.cancelled:
                    return .cancelled
                case .unknown:
                    fallthrough
                @unknown default:
                    break
                }
            }
            return .unknown
        }
    }
    
    /// Session exporting progress from 0 to 1.
    public var progress: Float {
        get {
            return self._progress
        }
    }
    
    /// Which side of the export failed: "reader", "writer", or nil when neither did.
    /// Set before the completion handler fires, so it can be read inside it.
    public private(set) var failureSource: String?
    
    /// True once `cancelExport()` has been called for the current export.
    public private(set) var cancelRequested: Bool = false
    
    /// When the reader fails within this many seconds of the end (and at least 2 s of video
    /// were written), finish the file with what was written and report success instead of
    /// the reader error. Zero (the default) turns this off. Interruption (-11847) and media
    /// services reset (-11819) reader errors are never rescued.
    public var nearEndReaderFailureTolerance: TimeInterval = 0

    /// Underlying OSStatus codes (the reader error's `NSUnderlyingErrorKey` in
    /// NSOSStatusErrorDomain) that are never rescued, so the caller can handle them its own
    /// way, for example by restarting the export.
    public var nearEndExcludedUnderlyingOSStatus: Set<Int> = []

    /// Set when the current export succeeded through a near-end rescue, nil otherwise.
    /// Set before the completion handler fires.
    public private(set) var nearEndRecovery: NearEndRecovery?
    
    /// True when a near-end rescue was attempted but the writer could not finish the file.
    /// The export then reports the original reader error, with `failureSource` "reader".
    public private(set) var nearEndRecoveryFailed: Bool = false
    
    /// Last video presentation time written, in seconds relative to `timeRange.start`;
    /// nil before any video sample was written. Read it in the completion handler.
    public var lastWrittenVideoTime: TimeInterval? {
        return self._lastSamplePresentationTime.isNumeric ? CMTimeGetSeconds(self._lastSamplePresentationTime) : nil
    }
    
    /// Last audio presentation time written, in seconds relative to `timeRange.start`;
    /// nil before any audio sample was written. Read it in the completion handler.
    public var lastWrittenAudioTime: TimeInterval? {
        return self._lastAudioPresentationTime.isNumeric ? CMTimeGetSeconds(self._lastAudioPresentationTime) : nil
    }
    
    /// The duration of the current export, in seconds (the time range, or the asset's duration).
    public var exportDuration: TimeInterval {
        return self._duration
    }
    
    // private instance vars
    
    fileprivate let InputQueueLabel = "NextLevelSessionExporterInputQueue"

    fileprivate var _writer: AVAssetWriter?
    fileprivate var _reader: AVAssetReader?
    fileprivate var _pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor?
    
    fileprivate var _inputQueue: DispatchQueue
    
    fileprivate var _videoOutput: AVAssetReaderVideoCompositionOutput?
    fileprivate var _audioOutput: AVAssetReaderAudioMixOutput?
    fileprivate var _videoInput: AVAssetWriterInput?
    fileprivate var _audioInput: AVAssetWriterInput?
    
    fileprivate var _progress: Float = 0
    
    fileprivate var _progressHandler: ProgressHandler?
    fileprivate var _renderHandler: RenderHandler?
    fileprivate var _completionHandler: CompletionHandler?
    
    fileprivate var _outputFileExistedBeforeExport = false
    fileprivate var _duration: TimeInterval = 0
    fileprivate var _lastSamplePresentationTime: CMTime = .invalid
    fileprivate var _lastAudioPresentationTime: CMTime = .invalid
    fileprivate var _lastVideoSampleDuration: CMTime = .invalid
    // Written on the input queue as each input is marked finished; read in finish().
    fileprivate var _videoInputFinished = false
    fileprivate var _audioInputFinished = false
    // finish() started finishWriting for a near-end rescue (main thread only).
    fileprivate var _nearEndRescueInFlight = false
    
    // MARK: - object lifecycle
    
    /// Initializes a session with an asset to export.
    ///
    /// - Parameter asset: The asset to export.
    public convenience init(withAsset asset: AVAsset) {
        self.init()
        self.asset = asset
    }
    
    public override init() {
        self._inputQueue = DispatchQueue(label: InputQueueLabel, autoreleaseFrequency: .workItem, target: DispatchQueue.global())
        self.timeRange = CMTimeRange(start: CMTime.zero, end: CMTime.positiveInfinity)
        super.init()
    }
    
    deinit {
        self._writer = nil
        self._reader = nil
        self._pixelBufferAdaptor = nil
        self._videoOutput = nil
        self._audioOutput = nil
        self._videoInput = nil
        self._audioInput = nil
    }
}

// MARK: - export

extension NextLevelSessionExporter {
    
    /// Completion handler type for when an export finishes.
    public typealias CompletionHandler = (Swift.Result<AVAssetExportSession.Status, Error>) -> Void
    
    /// Progress handler type
    public typealias ProgressHandler = (_ progress: Float) -> Void
    
    /// Render handler type for frame processing
    public typealias RenderHandler = (_ renderFrame: CVPixelBuffer, _ presentationTime: CMTime, _ resultingBuffer: CVPixelBuffer) -> Void
    
    /// Initiates an export session.
    ///
    /// - Parameter completionHandler: Handler called when an export session completes.
    /// - Throws: Failure indication thrown when an error has occurred during export.
    public func export(renderHandler: RenderHandler? = nil,
                       progressHandler: ProgressHandler? = nil,
                       completionHandler: CompletionHandler? = nil) {
        self.failureSource = nil
        self.cancelRequested = false
        self.resetNearEndState()
        self._progressHandler = progressHandler
        self._renderHandler = renderHandler
        self._completionHandler = completionHandler
        self._outputFileExistedBeforeExport = self.outputURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false

        guard let asset = self.asset,
              let outputURL = self.outputURL,
              let outputFileType = self.outputFileType else {
            print("NextLevelSessionExporter, an asset and output URL are required for encoding")
            self.failSetup(with: NextLevelSessionExporterError.setupFailure)
            return
        }
        
        if self._writer?.status == .writing {
            self._writer?.cancelWriting()
            self._writer = nil
        }
        
        if self._reader?.status == .reading {
            self._reader?.cancelReading()
            self._reader = nil
        }
        
        self._progress = 0
        
        do {
            self._reader = try AVAssetReader(asset: asset)
        } catch {
            print("NextLevelSessionExporter, could not setup a reader for the provided asset \(asset)")
            self.failSetup(with: error)
            return
        }
        
        do {
            self._writer = try AVAssetWriter(outputURL: outputURL, fileType: outputFileType)
        } catch {
            print("NextLevelSessionExporter, could not setup a reader for the provided asset \(asset)")
            self.failSetup(with: error)
            return
        }

        // if a video configuration exists, validate it (otherwise, proceed as audio)
        if let _ = self.videoOutputConfiguration, self.validateVideoOutputConfiguration() == false {
            print("NextLevelSessionExporter, could not setup with the specified video output configuration")
            self.failSetup(with: NextLevelSessionExporterError.setupFailure)
            return
        }
        
        self._reader?.timeRange = self.timeRange
        self._writer?.shouldOptimizeForNetworkUse = self.optimizeForNetworkUse
        
        if let metadata = self.metadata {
            self._writer?.metadata = metadata
        }
        
        if self.timeRange.duration.isValid && self.timeRange.duration.isPositiveInfinity == false {
            self._duration = CMTimeGetSeconds(self.timeRange.duration)
        } else {
            self._duration = CMTimeGetSeconds(asset.duration)
        }
        
        if self.videoOutputConfiguration?.keys.contains(AVVideoCodecKey) == false {
            print("NextLevelSessionExporter, warning a video output configuration codec wasn't specified")
            if #available(iOS 11.0, *) {
                self.videoOutputConfiguration?[AVVideoCodecKey] = AVVideoCodecType.h264
            } else {
                self.videoOutputConfiguration?[AVVideoCodecKey] = AVVideoCodecH264
            }
        }
        
        self.setupVideoOutput(withAsset: asset)
        self.setupAudioOutput(withAsset: asset)
        self.setupAudioInput()
        
        // export
        
        guard let writer = self._writer, let reader = self._reader,
              !writer.inputs.isEmpty, !reader.outputs.isEmpty,
              asset.tracks(withMediaType: .video).isEmpty || self._videoInput != nil else {
            self.failSetup(with: NextLevelSessionExporterError.setupFailure)
            return
        }
        guard writer.startWriting() else {
            self.failSetup(with: writer.error ?? NextLevelSessionExporterError.writingFailure)
            return
        }
        guard reader.startReading() else {
            let error = reader.error ?? NextLevelSessionExporterError.readingFailure
            writer.cancelWriting()
            self.failSetup(with: error)
            return
        }
        writer.startSession(atSourceTime: self.timeRange.start)
        
        let dispatchGroup = DispatchGroup()
    
        let videoTracks = asset.tracks(withMediaType: AVMediaType.video)
        if let videoInput = self._videoInput,
           let videoOutput = self._videoOutput,
           videoTracks.count > 0 {
            dispatchGroup.enter()
            videoInput.requestMediaDataWhenReady(on: self._inputQueue, using: {
                if self.encode(readySamplesFromReaderOutput: videoOutput, toWriterInput: videoInput) == false {
                    dispatchGroup.leave()
                }
            })
        }
        
        if let audioInput = self._audioInput,
            let audioOutput = self._audioOutput {
            dispatchGroup.enter()
            audioInput.requestMediaDataWhenReady(on: self._inputQueue, using: {
                if self.encode(readySamplesFromReaderOutput: audioOutput, toWriterInput: audioInput) == false {
                    dispatchGroup.leave()
                }
            })
        }
        
        dispatchGroup.notify(queue: .global()) {
            DispatchQueue.main.async {
                self.finish()
            }
        }
    }
    
    /// Cancels any export in progress.
    public func cancelExport() {
        self.cancelRequested = true
        if Thread.isMainThread && self._nearEndRescueInFlight {
            return // the rescue's finishWriting callback reports the cancel
        }
        self._inputQueue.async {
            if self._writer?.status == .writing {
                self._writer?.cancelWriting()
            }
            
            if self._reader?.status == .reading {
                self._reader?.cancelReading()
            }
            
            DispatchQueue.main.async {
                self.complete()
                self.reset()
            }
        }
    }
    
}

// MARK: - setup funcs

extension NextLevelSessionExporter {
    
    private func setupVideoOutput(withAsset asset: AVAsset) {
        let videoTracks = asset.tracks(withMediaType: AVMediaType.video)
        
        guard videoTracks.count > 0 else {
            return
        }
        
        self._videoOutput = AVAssetReaderVideoCompositionOutput(videoTracks: videoTracks, videoSettings: self.videoInputConfiguration)
        self._videoOutput?.alwaysCopiesSampleData = false
        
        if let videoComposition = self.videoComposition {
            self._videoOutput?.videoComposition = videoComposition
        } else {
            self._videoOutput?.videoComposition = self.createVideoComposition()
        }
        
        if let videoOutput = self._videoOutput,
            let reader = self._reader {
            if reader.canAdd(videoOutput) {
                reader.add(videoOutput)
            }
        }
        
        // video input
        if self._writer?.canApply(outputSettings: self.videoOutputConfiguration, forMediaType: AVMediaType.video) == true {
            self._videoInput = AVAssetWriterInput(mediaType: AVMediaType.video, outputSettings: self.videoOutputConfiguration)
            self._videoInput?.mediaTimeScale = self.videoMediaTimeScale
            self._videoInput?.expectsMediaDataInRealTime = self.expectsMediaDataInRealTime
        } else {
            print("Unsupported output configuration")
            return
        }
        
        if let writer = self._writer,
            let videoInput = self._videoInput {
            if writer.canAdd(videoInput) {
                writer.add(videoInput)
            }
            
            // setup pixelbuffer adaptor
            
            // Only needed when a renderHandler will draw into the adaptor's buffers. Without one,
            // every frame would still try (and fail with -6680: 32RGBA has no pixel format
            // description on iOS) to allocate from this pool before falling back to appending
            // the composited sample buffer, logging two lines per frame.
            guard self._renderHandler != nil else { return }
            
            var pixelBufferAttrib: [String : Any] = [:]
            pixelBufferAttrib[kCVPixelBufferPixelFormatTypeKey as String] = NSNumber(integerLiteral: Int(kCVPixelFormatType_32RGBA))
            if let videoComposition = self._videoOutput?.videoComposition {
                pixelBufferAttrib[kCVPixelBufferWidthKey as String] = NSNumber(integerLiteral: Int(videoComposition.renderSize.width))
                pixelBufferAttrib[kCVPixelBufferHeightKey as String] = NSNumber(integerLiteral: Int(videoComposition.renderSize.height))
            }
            pixelBufferAttrib["IOSurfaceOpenGLESTextureCompatibility"] = NSNumber(booleanLiteral:  true)
            pixelBufferAttrib["IOSurfaceOpenGLESFBOCompatibility"] = NSNumber(booleanLiteral:  true)
            
            self._pixelBufferAdaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoInput, sourcePixelBufferAttributes: pixelBufferAttrib)
        }
    }
    
    /// Uncompressed interleaved 16-bit stereo at 44.1 kHz: a format a 2-channel AAC writer
    /// input can always take, whatever the source tracks were.
    static let readerAudioSettings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVNumberOfChannelsKey: 2,
        AVSampleRateKey: 44100,
        AVLinearPCMBitDepthKey: 16,
        AVLinearPCMIsFloatKey: false,
        AVLinearPCMIsBigEndianKey: false,
        AVLinearPCMIsNonInterleaved: false,
    ]
    
    private func setupAudioOutput(withAsset asset: AVAsset) {
        let audioTracks = asset.tracks(withMediaType: AVMediaType.audio)
        
        guard audioTracks.count > 0 else {
            self._audioOutput = nil
            return
        }

        // Hand the writer PCM it can encode. With nil settings the mix output vends PCM in
        // the SOURCE's channel count, and a 2-channel AAC writer input rejects anything
        // wider (4.0 spatial capture, 5.1) with -11800/-12780 within the first second of
        // an export - which, before failures outranked cancellation in complete(), was
        // reported as a cancel at ~0% progress.
        self._audioOutput = AVAssetReaderAudioMixOutput(audioTracks: audioTracks, audioSettings: Self.readerAudioSettings)
        self._audioOutput?.alwaysCopiesSampleData = false
        self._audioOutput?.audioMix = self.audioMix
        if let reader = self._reader,
            let audioOutput = self._audioOutput {
            if reader.canAdd(audioOutput) {
                reader.add(audioOutput)
            }
        }
    }
    
    private func setupAudioInput() {
        guard let _ = self._audioOutput else {
            return
        }
        
        self._audioInput = AVAssetWriterInput(mediaType: AVMediaType.audio, outputSettings: self.audioOutputConfiguration)
        self._audioInput?.expectsMediaDataInRealTime = self.expectsMediaDataInRealTime
        if let writer = self._writer, let audioInput = self._audioInput {
            if writer.canAdd(audioInput) {
                writer.add(audioInput)
            }
        }
    }
    
}

// MARK: - internal funcs

extension NextLevelSessionExporter {
    
    // called on the inputQueue
    internal func encode(readySamplesFromReaderOutput output: AVAssetReaderOutput, toWriterInput input: AVAssetWriterInput) -> Bool {
        while input.isReadyForMoreMediaData {
            guard self._reader?.status == .reading && self._writer?.status == .writing,
                  let sampleBuffer = output.copyNextSampleBuffer() else {
                input.markAsFinished()
                if input === self._videoInput { self._videoInputFinished = true }
                if input === self._audioInput { self._audioInputFinished = true }
                return false
            }
            
            if self._audioOutput == output {
                self._lastAudioPresentationTime = CMSampleBufferGetPresentationTimeStamp(sampleBuffer) - self.timeRange.start
            }
            
            var handled = false
            var error = false
            if self._videoOutput == output {
                // determine progress
                self._lastSamplePresentationTime = CMSampleBufferGetPresentationTimeStamp(sampleBuffer) - self.timeRange.start
                self._lastVideoSampleDuration = CMSampleBufferGetDuration(sampleBuffer)
                let progress = self._duration == 0 ? 1 : Float(CMTimeGetSeconds(self._lastSamplePresentationTime) / self._duration)
                self.updateProgress(progress: progress)
                
                // prepare progress frames
                if let pixelBufferAdaptor = self._pixelBufferAdaptor,
                    let pixelBufferPool = pixelBufferAdaptor.pixelBufferPool,
                    let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) {
                    
                    var toRenderBuffer: CVPixelBuffer? = nil
                    let result = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pixelBufferPool, &toRenderBuffer)
                    if result == kCVReturnSuccess {
                        if let toBuffer = toRenderBuffer {
                            self._renderHandler?(pixelBuffer, self._lastSamplePresentationTime, toBuffer)
                            if pixelBufferAdaptor.append(toBuffer, withPresentationTime:self._lastSamplePresentationTime) == false {
                                error = true
                            }
                            handled = true
                        }
                    }
                }
            }
            
            if handled == false && input.append(sampleBuffer) == false {
                error = true
            }
            
            if error {
                return false
            }
        }
        return true
    }
    
    internal func createVideoComposition() -> AVMutableVideoComposition {
        let videoComposition = AVMutableVideoComposition()
        
        if let asset = self.asset,
            let videoTrack = asset.tracks(withMediaType: AVMediaType.video).first {
            
            // determine the framerate
            
            var frameRate: Float = 0
            if let videoConfiguration = self.videoOutputConfiguration {
                if let videoCompressionConfiguration = videoConfiguration[AVVideoCompressionPropertiesKey] as? [String: Any] {
                    if let trackFrameRate = videoCompressionConfiguration[AVVideoAverageNonDroppableFrameRateKey] as? NSNumber {
                        frameRate = trackFrameRate.floatValue
                    }
                }
            } else {
                frameRate = videoTrack.nominalFrameRate
            }
            
            if frameRate == 0 {
                frameRate = 30
            }
            videoComposition.frameDuration = CMTimeMake(value: 1, timescale: Int32(frameRate))
            
            // determine the appropriate size and transform
            
            if let videoConfiguration = self.videoOutputConfiguration {
                
                let videoWidth = videoConfiguration[AVVideoWidthKey] as? NSNumber
                let videoHeight = videoConfiguration[AVVideoHeightKey] as? NSNumber
                
                // validated to be non-nil byt this point
                let width = videoWidth!.intValue
                let height = videoHeight!.intValue
                
                let targetSize = CGSize(width: width, height: height)
                var naturalSize = videoTrack.naturalSize
                
                var transform = videoTrack.preferredTransform
                
                let rect = CGRect(x: 0, y: 0, width: naturalSize.width, height: naturalSize.height)
                let transformedRect = rect.applying(transform)
                // transformedRect should have origin at 0 if correct; otherwise add offset to correct it
                transform.tx -= transformedRect.origin.x;
                transform.ty -= transformedRect.origin.y;
                
                
                let videoAngleInDegrees = atan2(transform.b, transform.a) * 180 / .pi
                if videoAngleInDegrees == 90 || videoAngleInDegrees == -90 {
                    let tempWidth = naturalSize.width
                    naturalSize.width = naturalSize.height
                    naturalSize.height = tempWidth
                }
                videoComposition.renderSize = naturalSize
                
                // center the video
                
                var ratio: CGFloat = 0
                let xRatio: CGFloat = targetSize.width / naturalSize.width
                let yRatio: CGFloat = targetSize.height / naturalSize.height
                ratio = min(xRatio, yRatio)
                
                let postWidth = naturalSize.width * ratio
                let postHeight = naturalSize.height * ratio
                let transX = (targetSize.width - postWidth) * 0.5
                let transY = (targetSize.height - postHeight) * 0.5
                
                var matrix = CGAffineTransform(translationX: (transX / xRatio), y: (transY / yRatio))
                matrix = matrix.scaledBy(x: (ratio / xRatio), y: (ratio / yRatio))
                transform = transform.concatenating(matrix)
                
                // make the composition
                
                let compositionInstruction = AVMutableVideoCompositionInstruction()
                compositionInstruction.timeRange = CMTimeRange(start: CMTime.zero, duration: asset.duration)
                
                let layerInstruction = AVMutableVideoCompositionLayerInstruction(assetTrack: videoTrack)
                layerInstruction.setTransform(transform, at: CMTime.zero)
                
                compositionInstruction.layerInstructions = [layerInstruction]
                videoComposition.instructions = [compositionInstruction]
                
            }
        }
        
        return videoComposition
    }
    
    internal func updateProgress(progress: Float) {
        self.willChangeValue(forKey: "progress")
        self._progress = progress
        self.didChangeValue(forKey: "progress")
        self._progressHandler?(progress)
    }
    
    // always called on the main thread
    internal func finish() {
        if self._reader?.status == .cancelled || self._writer?.status == .cancelled {
            self.complete()
        } else if self._writer?.status == .failed {
            self._reader?.cancelReading()
            self.complete()
        } else if self._reader?.status == .failed, !self.cancelRequested, let writer = self._writer,
                  let recovery = self.nearEndRecoveryCandidate() {
            // The reader gave up close to the end: keep what was written.
            // Only inputs of this writer (a reused exporter can hold a stale input).
            if let videoInput = self._videoInput, !self._videoInputFinished, writer.inputs.contains(videoInput) { videoInput.markAsFinished() }
            if let audioInput = self._audioInput, !self._audioInputFinished, writer.inputs.contains(audioInput) { audioInput.markAsFinished() }
            // End with the last video frame, so audio that got further is not left running
            // over a frozen picture.
            var end = self.timeRange.start + self._lastSamplePresentationTime
            if self._lastVideoSampleDuration.isNumeric && self._lastVideoSampleDuration > .zero {
                end = end + self._lastVideoSampleDuration
            }
            writer.endSession(atSourceTime: end)
            // cancelExport() must not cancel the writer while it finishes; the callback handles a cancel.
            self._nearEndRescueInFlight = true
            writer.finishWriting {
                DispatchQueue.main.async {
                    // Ignore a late callback from an export this exporter no longer runs.
                    guard self._writer === writer else { return }
                    self._nearEndRescueInFlight = false
                    if self.cancelRequested {
                        self.failureSource = nil
                        self.complete(with: .failure(NextLevelSessionExporterError.cancelled))
                        self.reset()
                    } else if writer.status == .completed {
                        self.nearEndRecovery = recovery
                        self.failureSource = nil
                        self.complete(with: .success(.completed))
                    } else {
                        // complete() reports the original reader error, failureSource "reader".
                        self.nearEndRecoveryFailed = true
                        self.complete()
                    }
                }
            }
        } else if self._reader?.status == .failed {
            self._writer?.cancelWriting()
            self.complete()
        } else {
            self._writer?.finishWriting {
                self.complete()
            }
        }
    }
    
    /// The rescue to apply when the reader has failed, or nil when it must not be rescued.
    /// Called on main from finish(), after both inputs have stopped.
    internal func nearEndRecoveryCandidate() -> NearEndRecovery? {
        guard self.nearEndReaderFailureTolerance > 0,
              self._reader?.status == .failed,
              self._writer?.status == .writing,
              let lastVideoTime = self.lastWrittenVideoTime,
              lastVideoTime.isFinite, lastVideoTime >= 2 else {
            return nil
        }
        guard self._duration.isFinite, self._duration > 0,
              self._duration - lastVideoTime <= self.nearEndReaderFailureTolerance else { return nil }
        // What is actually left out: the kept file runs to the end of the last video frame.
        var lastFrameEnd = lastVideoTime
        if self._lastVideoSampleDuration.isNumeric && self._lastVideoSampleDuration > .zero {
            lastFrameEnd += CMTimeGetSeconds(self._lastVideoSampleDuration)
        }
        let secondsMissing = max(0, self._duration - lastFrameEnd)
        let error = (self._reader?.error ?? NextLevelSessionExporterError.readingFailure) as NSError
        if error.domain == AVFoundationErrorDomain,
           error.code == -11847 || error.code == -11819 {
            return nil // operation interrupted / media services reset: the app retries these itself
        }
        let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError
        if let underlying = underlying, underlying.domain == NSOSStatusErrorDomain,
           self.nearEndExcludedUnderlyingOSStatus.contains(underlying.code) {
            return nil // the caller handles this one itself
        }
        return NearEndRecovery(readerErrorDomain: error.domain, readerErrorCode: error.code,
                               underlyingDomain: underlying?.domain, underlyingCode: underlying?.code,
                               secondsMissing: secondsMissing, lastVideoTime: lastVideoTime,
                               lastAudioTime: self.lastWrittenAudioTime, duration: self._duration)
    }
    
    private func resetNearEndState() {
        self.nearEndRecovery = nil
        self.nearEndRecoveryFailed = false
        self._lastSamplePresentationTime = .invalid
        self._lastAudioPresentationTime = .invalid
        self._lastVideoSampleDuration = .invalid
        self._videoInputFinished = false
        self._audioInputFinished = false
        self._nearEndRescueInFlight = false
    }
    
    internal func complete() {
        // AVAssetWriter's finishWriting callback is not guaranteed to be main.
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.complete() }
            return
        }

        // A failure can cancel the other participant as cleanup. Preserve the
        // original failure before considering either participant's cancellation.
        let readerStatus = self._reader?.status ?? .unknown
        let writerStatus = self._writer?.status ?? .unknown
        if readerStatus == .failed {
            self.failureSource = "reader"
        } else if writerStatus == .failed {
            self.failureSource = "writer"
        } else {
            self.failureSource = nil
        }
        if let error = Self.failureError(readerStatus: readerStatus, readerError: self._reader?.error,
                                         writerStatus: writerStatus, writerError: self._writer?.error) {
            self.complete(with: .failure(error))
        } else if self._reader == nil || self._writer == nil {
            self.complete(with: .failure(NextLevelSessionExporterError.setupFailure))
        } else {
            self.complete(with: .success(self.status))
        }
    }

    private func failSetup(with error: Error) {
        DispatchQueue.main.async { self.complete(with: .failure(error)) }
    }

    private func complete(with result: Swift.Result<AVAssetExportSession.Status, Error>) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.complete(with: result) }
            return
        }
        // finish(), cancellation and writer completion can all converge here.
        // Consume the handler before calling client code, for exactly one result.
        guard let completionHandler = self._completionHandler else { return }
        self._completionHandler = nil

        if case .failure = result, self._writer != nil, !self._outputFileExistedBeforeExport, let outputURL = self.outputURL {
            // Setup/startWriting failures must not delete a pre-existing file.
            if FileManager.default.fileExists(atPath: outputURL.path) {
                try? FileManager.default.removeItem(at: outputURL)
            }
        }
        completionHandler(result)
    }

    /// Turns the reader/writer end state into the error to report, or nil when the export
    /// should be reported by its session status. Pure so the truth table is testable.
    ///
    /// Real failures outrank cancellation: when one side fails, finish() cancels the other
    /// side to stop it, and checking that internal .cancelled first masked the real error
    /// as a cancel. A genuine cancelExport() cancels both sides and fails neither, so it
    /// still reports .cancelled.
    internal static func failureError(readerStatus: AVAssetReader.Status, readerError: Error?,
                                      writerStatus: AVAssetWriter.Status, writerError: Error?) -> Error? {
        if readerStatus == .failed {
            return readerError ?? NextLevelSessionExporterError.readingFailure
        }
        if writerStatus == .failed {
            return writerError ?? NextLevelSessionExporterError.writingFailure
        }
        if readerStatus == .cancelled || writerStatus == .cancelled {
            return NextLevelSessionExporterError.cancelled
        }
        return nil
    }

    // subclass and add more checks, if needed
    open func validateVideoOutputConfiguration() -> Bool {
        guard let videoOutputConfiguration = self.videoOutputConfiguration else {
            return false
        }

        let videoWidth = videoOutputConfiguration[AVVideoWidthKey] as? NSNumber
        let videoHeight = videoOutputConfiguration[AVVideoHeightKey] as? NSNumber
        if videoWidth == nil || videoHeight == nil {
            return false
        }
                
        return true
    }
    
    internal func reset() {
        self._progress = 0
        self._writer = nil
        self._reader = nil
        self._pixelBufferAdaptor = nil
        
        self._videoOutput = nil
        self._audioOutput = nil
        self._videoInput = nil
        self._audioInput = nil

        self._progressHandler = nil
        self._renderHandler = nil
        self._completionHandler = nil
        
        self.failureSource = nil
        self.cancelRequested = false
        self.resetNearEndState()
    }
    
}

// MARK: - AVAsset extension

extension AVAsset {

    /// Initiates a NextLevelSessionExport on the asset
    ///
    /// - Parameters:
    ///   - outputFileType: type of resulting file to create
    ///   - outputURL: location of resulting file
    ///   - metadata: data to embed in the result
    ///   - videoInputConfiguration: video input configuration
    ///   - videoOutputConfiguration: video output configuration
    ///   - audioOutputConfiguration: audio output configuration
    ///   - progressHandler: progress fraction handler
    ///   - completionHandler: completion handler
    public func nextlevel_export(outputFileType: AVFileType? = AVFileType.mp4,
                                   outputURL: URL,
                                   metadata: [AVMetadataItem]? = nil,
                                   videoInputConfiguration: [String : Any]? = nil,
                                   videoOutputConfiguration: [String : Any],
                                   audioOutputConfiguration: [String : Any],
                                   progressHandler: NextLevelSessionExporter.ProgressHandler? = nil,
                                   completionHandler: NextLevelSessionExporter.CompletionHandler? = nil) {
        let exporter = NextLevelSessionExporter(withAsset: self)
        exporter.outputFileType = outputFileType
        exporter.outputURL = outputURL
        exporter.videoOutputConfiguration = videoOutputConfiguration
        exporter.audioOutputConfiguration = audioOutputConfiguration
        exporter.export(progressHandler: progressHandler, completionHandler: completionHandler)
    }
    
}
