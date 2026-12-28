/*****************************************************************************
 * VLCSpeechSubtitles.swift
 * VLC for iOS
 *****************************************************************************
 * Second phase of the bilingual subtitle feature: videos WITHOUT any external
 * subtitle. The audio track is read straight from the media file with
 * AVAssetReader (no libvlc internals involved) and streamed into the system
 * speech recognizer, forced to on-device so it can run without a request
 * limit. Recognized English is surfaced as live text and handed to the
 * translation pipeline of the first phase.
 *
 * Refer to the COPYING file of the official project for license.
 *****************************************************************************/

import Foundation
import AVFoundation
import Speech

// MARK: - Audio track reader

final class VLCAudioTrackReader {

    private let url: URL
    private var reader: AVAssetReader?
    private var output: AVAssetReaderTrackOutput?
    private(set) var startOffset: TimeInterval = 0
    private(set) var isExhausted = false

    init(url: URL) {
        self.url = url
    }

    static func hasAudioTrack(at url: URL) -> Bool {
        let asset = AVURLAsset(url: url)
        let tracks = asset.tracks(withMediaType: .audio)
        return !tracks.isEmpty
    }

    /// Recreates the reader so the next buffers start at `seconds`.
    func restart(from seconds: TimeInterval) -> Bool {
        cancel()

        let asset = AVURLAsset(url: url)
        guard let track = asset.tracks(withMediaType: .audio).first else {
            return false
        }
        let duration = CMTimeGetSeconds(asset.duration)
        let start = max(seconds - 0.3, 0)
        guard duration > start else {
            return false
        }
        guard let reader = try? AVAssetReader(asset: asset) else {
            return false
        }
        reader.timeRange = CMTimeRange(
            start: CMTime(seconds: start, preferredTimescale: 600),
            duration: CMTime(seconds: duration - start, preferredTimescale: 600))

        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVNumberOfChannelsKey: 1,
            AVSampleRateKey: 16000
        ])
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else {
            return false
        }

        self.reader = reader
        self.output = output
        self.startOffset = start
        self.isExhausted = false
        return true
    }

    /// Reads buffers until the file position passes `through` (playback time).
    /// Returned buffers are ready to be appended to a recognition request.
    func read(through playbackTime: TimeInterval) -> [CMSampleBuffer] {
        guard let output = output, let reader = reader else {
            return []
        }
        var buffers: [CMSampleBuffer] = []
        while reader.status == .reading {
            guard let buffer = output.copyNextSampleBuffer() else {
                isExhausted = true
                break
            }
            buffers.append(buffer)
            let position = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(buffer)) - startOffset
            if position >= playbackTime + 1.2 {
                break
            }
        }
        return buffers
    }

    func cancel() {
        reader?.cancelReading()
        reader = nil
        output = nil
        isExhausted = false
    }
}

// MARK: - Continuous speech transcriber

final class VLCContinuousSpeechTranscriber: NSObject, SFSpeechRecognizerDelegate {

    private let recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var isRestartScheduled = false

    /// Live transcription of everything recognized so far (grows over time).
    var onText: ((String) -> Void)?
    var onUnavailable: (() -> Void)?

    init(localeIdentifier: String = "en-US") {
        recognizer = SFSpeechRecognizer(locale: Locale(identifier: localeIdentifier))
        super.init()
        recognizer?.delegate = self
    }

    /// Asks for the speech-recognition permission once; the completion runs
    /// on the main queue. On-device recognition from a file still requires
    /// the user to grant this permission and the Info.plist description.
    static func requestAuthorization(_ completion: @escaping (Bool) -> Void) {
        SFSpeechRecognizer.requestAuthorization { status in
            DispatchQueue.main.async {
                completion(status == .authorized)
            }
        }
    }

    var isReady: Bool {
        guard let recognizer = recognizer else {
            return false
        }
        return recognizer.isAvailable && recognizer.supportsOnDeviceRecognition
    }

    func start() {
        stop()
        guard let recognizer = recognizer, isReady else {
            onUnavailable?()
            return
        }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        /* On-device has no per-request length limit and works without network. */
        request.requiresOnDeviceRecognition = true
        self.request = request
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            guard let self = self else {
                return
            }
            if let result = result {
                let text = result.bestTranscription.formattedString
                if !text.isEmpty {
                    DispatchQueue.main.async {
                        self.onText?(text)
                    }
                }
            }
            if let error = error as NSError? {
                /* Cancellation is triggered by stop(), anything else restarts. */
                if error.domain == kAFAssistantErrorDomain && error.code == 216 {
                    return
                }
                self.scheduleRestart()
            }
        }
    }

    func append(_ buffer: CMSampleBuffer) {
        request?.append(buffer)
    }

    func stop() {
        task?.cancel()
        task = nil
        request?.endAudio()
        request = nil
    }

    // MARK: Error recovery

    private func scheduleRestart() {
        guard !isRestartScheduled else {
            return
        }
        isRestartScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let self = self else {
                return
            }
            self.isRestartScheduled = false
            self.start()
        }
    }
}
