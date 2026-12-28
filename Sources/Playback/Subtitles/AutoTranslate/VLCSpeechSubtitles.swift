/*****************************************************************************
 * VLCSpeechSubtitles.swift
 * VLC for iOS
 *****************************************************************************
 * Second phase of the bilingual subtitle feature: videos WITHOUT any external
 * subtitle. The audio that libvlc is already playing is captured with
 * ReplayKit (app-audio only, microphone off), which works for every container
 * and codec VLC can play — including WebM and MKV that AVAssetReader cannot
 * open. The captured PCM is streamed into the system speech recognizer,
 * forced to on-device so it can run without a request limit. Recognized
 * English is surfaced as live text and handed to the translation pipeline of
 * the first phase.
 *
 * Refer to the COPYING file of the official project for license.
 *****************************************************************************/

import Foundation
import AVFoundation
import Speech
import ReplayKit

// MARK: - App audio capture (ReplayKit)

final class VLCAppAudioCapture {

    /// Delivered on the main queue.
    var onBuffer: ((AVAudioPCMBuffer) -> Void)?
    var onStatus: ((String) -> Void)?

    /* RPScreenRecorder is a process-wide singleton and its start/stop calls
     * are asynchronous: starting while a stop is still in flight fails with
     * "attempting to start recording while already recording". The flags and
     * the pending-start queue keep this object sane across quick toggles. */
    private var isCapturing = false
    private var isStopping = false
    private var pendingStart = false

    var isAvailable: Bool {
        RPScreenRecorder.shared().isAvailable
    }

    func start() {
        let recorder = RPScreenRecorder.shared()
        guard recorder.isAvailable else {
            report("设备不支持音频采集")
            return
        }
        if isCapturing {
            report("音频采集中")
            return
        }
        if isStopping {
            pendingStart = true
            report("等待上次采集结束…")
            return
        }
        recorder.isMicrophoneEnabled = false
        report("正在启动音频采集…")
        recorder.startCapture(handler: { [weak self] sampleBuffer, type, error in
            guard let self = self else {
                return
            }
            if let error = error {
                self.report("采集错误：\(error.localizedDescription)")
                return
            }
            /* Only the audio produced by this app (the video soundtrack). */
            guard type == .audioApp else {
                return
            }
            guard let pcm = self.pcmBuffer(from: sampleBuffer) else {
                return
            }
            DispatchQueue.main.async {
                self.onBuffer?(pcm)
            }
        }) { [weak self] error in
            guard let self = self else {
                return
            }
            if let error = error {
                self.isCapturing = false
                self.report("采集启动失败：\(error.localizedDescription)")
            } else {
                self.isCapturing = true
                self.report("音频采集中")
            }
        }
    }

    func stop() {
        guard isCapturing || isStopping else {
            return
        }
        isStopping = true
        isCapturing = false
        pendingStart = false
        RPScreenRecorder.shared().stopCapture { [weak self] _ in
            guard let self = self else {
                return
            }
            self.isStopping = false
            if self.pendingStart {
                self.pendingStart = false
                self.start()
            }
        }
    }

    private func report(_ text: String) {
        DispatchQueue.main.async { [weak self] in
            self?.onStatus?(text)
        }
    }

    /// Copies the captured samples into an AVAudioPCMBuffer in their native
    /// format; the speech recognizer resamples internally.
    private func pcmBuffer(from sampleBuffer: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPointer = CMAudioFormatDescriptionGetStreamBasicDescription(formatDescription) else {
            return nil
        }
        var asbd = asbdPointer.pointee
        guard let format = AVAudioFormat(streamDescription: &asbd) else {
            return nil
        }
        let frames = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frames > 0,
              let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else {
            return nil
        }
        pcm.frameLength = AVAudioFrameCount(frames)
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(sampleBuffer,
                                                                  at: 0,
                                                                  frameCount: Int32(frames),
                                                                  into: pcm.mutableAudioBufferList)
        guard status == noErr else {
            return nil
        }
        return pcm
    }
}

// MARK: - Continuous speech transcriber

final class VLCContinuousSpeechTranscriber: NSObject, SFSpeechRecognizerDelegate {

    private let recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var isRestartScheduled = false
    private var generation = 0
    private var consecutiveErrors = 0

    /// Live transcription of everything recognized so far (grows over time).
    var onText: ((String) -> Void)?
    var onUnavailable: (() -> Void)?

    init(localeIdentifier: String = "en-US") {
        recognizer = SFSpeechRecognizer(locale: Locale(identifier: localeIdentifier))
        super.init()
        recognizer?.delegate = self
    }

    /// Asks for the speech-recognition permission once; the completion runs
    /// on the main queue.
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
        /* On-device recognition needs no network, so isAvailable (which also
         * reflects service/Siri state) is deliberately not required here. */
        return recognizer.supportsOnDeviceRecognition
    }

    func start() {
        stop()
        guard let recognizer = recognizer, isReady else {
            onUnavailable?()
            return
        }
        generation += 1
        let current = generation
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        /* On-device has no per-request length limit and works without network. */
        request.requiresOnDeviceRecognition = true
        self.request = request
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            guard let self = self, self.generation == current else {
                return
            }
            if let result = result {
                self.consecutiveErrors = 0
                let text = result.bestTranscription.formattedString
                if !text.isEmpty {
                    DispatchQueue.main.async {
                        guard self.generation == current else {
                            return
                        }
                        self.onText?(text)
                    }
                }
            }
            /* Cancellation triggered by stop()/start() bumps the generation and
             * all callbacks of the old task are ignored above, so any error that
             * reaches this point means the session died and must be restarted. */
            if error != nil {
                self.consecutiveErrors += 1
                if self.consecutiveErrors > 5 {
                    self.onUnavailable?()
                    return
                }
                self.scheduleRestart()
            }
        }
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        request?.append(buffer)
    }

    func stop() {
        generation += 1
        consecutiveErrors = 0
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