// Copyright 2025 Google LLC
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import SwiftUI
import Foundation
import Combine


struct LiveView: View {
    // Retrieve the saved api key from UserDefaults
    @AppStorage("apiKey") private var apiKey:String?
    
    @State var setupComplete = false
    @StateObject private var recorder = IOSAudioRecorder()
    @State private var client: GeminiLiveClient?

    @State private var lastChunkCount: Int = 0
    @State private var showShortRecordingAlert = false
    
    // New state for tracking if a reply from Gemini is in progress
    @State private var replyInProgress = false

    // TEMP: Voice cycling helper (safe to remove)
//    private let voiceCycler = VoiceCycler()

    fileprivate func ts() -> String {
        struct Static { static let df: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"; return f }() }
        return Static.df.string(from: Date())
    }

    func onSetupComplete(flag:Bool) {
        print("[\(ts())] 🔌 onSetupComplete: \(flag)")
        DispatchQueue.main.async {
            setupComplete = flag
            if !flag {
                // If the socket drops, stop producing audio chunks immediately.
                recorder.stopRecording()
            }
        }
    }
    
    private func connectIfPossible() {
        guard !setupComplete else { return }
        guard let apiKey, !apiKey.isEmpty else {
            print("❌ Missing API key")
            return
        }

        // Create a fresh client and connect.
        // Add playback start/finish callbacks to update replyInProgress.
        client = GeminiLiveClient(
            model: "gemini-2.5-flash-native-audio-preview-12-2025",
            systemPrompt: "You are a helpful assistant.",
            host: "generativelanguage.googleapis.com",
            version: "v1beta",
            onSetupComplete: self.onSetupComplete,
            verbose: false,
            input_audio_transcription: false,
            output_audio_transcription: false
        )
        
        // Setup callbacks for playback start and end to track replyInProgress
        client?.onPlaybackStarted = {
            print("[\(ts())] ▶️ Playback started")
            DispatchQueue.main.async {
                replyInProgress = true
            }
        }
        client?.onPlaybackFinished = {
            print("[\(ts())] ⏹️ Playback finished")
            DispatchQueue.main.async {
                replyInProgress = false
            }
        }
        
        client?.connect(apiKey: apiKey)
        print("[\(ts())] 🔗 connectIfPossible: client?.connect called")
    }
    
    
    var body: some View {
        VStack(spacing: 16) {
            Text("Gemini Live Voice")
                .font(.title2)

            Text(setupComplete ? "Connected" : "Not connected")
                .foregroundStyle(setupComplete ? .green : .secondary)

            if !setupComplete {
                Text(apiKey == nil || apiKey?.isEmpty == true ? "Add API key in KeyView" : "Connecting…")
                    .foregroundStyle(.secondary)
                    .font(.callout)
            } else {
                VStack(spacing: 20) {
                    HStack(spacing: 16) {
                        Button(role: .destructive) {
                            client?.disconnect()
                            print("[\(ts())] ❌ Disconnect button tapped")
                            recorder.stopRecording()
                            setupComplete = false
                        } label: {
                            Text("Disconnect")
                        }
                        .disabled(recorder.isRecording)
                    }

                    // ==============================
                    // TEMP VOICE CYCLER (comment out)
                    // ==============================
                    // (left here intentionally — uncomment when you wire VoiceCycler back in)

                    Button {
                        if recorder.isRecording {
                            recorder.stopRecording()
                            client?.sendTextPrompt("", endOfTurn: true)
                            lastChunkCount = chunkCount
                            if lastChunkCount < 2 {
                                print("[\(ts())] ⚠️ Warning: Very few audio chunks sent; recording may be too short.")
                                showShortRecordingAlert = true
                            }
                            print("[\(ts())] ➡️ Request sent to Gemini (audio turn complete)")
                        } else {
                            // If a reply is in progress, cancel it before starting a new recording
                            if replyInProgress {
                                print("[\(ts())] 🛑 Cancelling current reply before starting new recording")
                                client?.cancelCurrentReply()
                            }
                            client?.stopPlayback()
                            // Reset replyInProgress since user overrides playback by recording
                            replyInProgress = false
                            recorder.startRecording()
                            chunkCount = 0
                            print("[\(ts())] 🎙️ Recording started")
                        }
                    } label: {
                        ZStack {
                            Circle()
                                .fill(recorder.isRecording ? Color.red : Color.green)
                                .frame(width: 140, height: 140)
                                .shadow(radius: 8)

                            Image(systemName: "mic.fill")
                                .font(.system(size: 54, weight: .bold))
                                .foregroundStyle(.white)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(recorder.isRecording ? "Stop recording" : "Start recording")

                    Text(recorder.isRecording ? "Recording…" : "Hold to talk (tap to start/stop)")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()
        }
        .padding()
        .alert("Recording too short", isPresented: $showShortRecordingAlert) {
            Button("OK") { showShortRecordingAlert = false }
        } message: {
            Text("The recording was very short and may not have captured enough audio. Please try again.")
        }
        .onAppear {
            // Start streaming mic chunks to Gemini Live when recording.
            chunkCount = 0
            recorder.setOnChunk { chunk in
                guard setupComplete else { return }
                chunkCount += 1
                client?.sendAudio(base64: chunk)
            }
            print("[\(ts())] 🎤 recorder.setOnChunk handler set")
            // Auto-connect on launch.
            connectIfPossible()
        }
        .onChange(of: apiKey) { _, _ in
            connectIfPossible()
            print("[\(ts())] 🔑 apiKey changed; connectIfPossible() called")
        }
    }

    @State private var chunkCount = 0
}


#if os(iOS)
import AVFoundation

/// Minimal mic recorder that captures PCM and streams base64 chunks.
@MainActor
final class IOSAudioRecorder: ObservableObject {
    @Published private(set) var isRecording: Bool = false

    private let engine = AVAudioEngine()
    private var onChunk: ((String) -> Void)?

    // Configure the format you want to send.
    // Gemini Live commonly accepts 16 kHz, mono, PCM16.
    private let targetSampleRate: Double = 16_000

    func setOnChunk(_ handler: @escaping (String) -> Void) {
        onChunk = handler
    }

    func startRecording() {
        guard !isRecording else { return }

        let session = AVAudioSession.sharedInstance()
        do {
            // `.voiceChat` can sound quieter because it optimizes for duplex calls.
            // `.videoChat` often sounds a bit louder/natural for assistant playback while still being duplex-friendly.
            try session.setCategory(.playAndRecord, mode: .videoChat, options: [.defaultToSpeaker, .allowBluetooth])
            try session.setPreferredSampleRate(targetSampleRate)
            try session.setActive(true)

            // Force loudspeaker output (prevents accidentally routing to the quiet receiver/earpiece).
            try session.overrideOutputAudioPort(.speaker)
        } catch {
            print("❌ AVAudioSession error: \(error)")
            return
        }

        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)

        // Convert input audio to 16kHz mono PCM16.
        guard let targetFormat = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                               sampleRate: targetSampleRate,
                                               channels: 1,
                                               interleaved: true) else {
            print("❌ Failed to create target AVAudioFormat")
            return
        }

        guard let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
            print("❌ Failed to create AVAudioConverter")
            return
        }

        input.removeTap(onBus: 0)

        // Use a small buffer for low latency.
        let bufferSize: AVAudioFrameCount = 1024

        input.installTap(onBus: 0, bufferSize: bufferSize, format: inputFormat) { [weak self] buffer, _ in
            guard let self else { return }

            // Prepare an output buffer.
            let ratio = targetFormat.sampleRate / inputFormat.sampleRate
            let outCapacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1
            guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity) else { return }

            var error: NSError?
            let inputBlock: AVAudioConverterInputBlock = { _, outStatus in
                outStatus.pointee = .haveData
                return buffer
            }

            converter.convert(to: outBuffer, error: &error, withInputFrom: inputBlock)

            if let error {
                print("❌ Audio convert error: \(error)")
                return
            }

            guard let data = outBuffer.toPCM16InterleavedData() else { return }
            let b64 = data.base64EncodedString()
            self.onChunk?(b64)
        }

        do {
            try engine.start()
            isRecording = true
            print("[\(LiveView().ts())] ✅ Audio engine started")
        } catch {
            print("❌ AVAudioEngine start error: \(error)")
        }
    }

    func stopRecording() {
        guard isRecording else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        isRecording = false
        // Keep AVAudioSession active so playback from the assistant isn't interrupted.
        print("[\(LiveView().ts())] 🛑 Audio engine stopped")
    }
}

private extension AVAudioPCMBuffer {
    /// Extracts PCM16 interleaved data from a `.pcmFormatInt16` interleaved buffer.
    func toPCM16InterleavedData() -> Data? {
        guard format.commonFormat == .pcmFormatInt16 else { return nil }
        guard format.isInterleaved else { return nil }
        guard let int16Ptr = int16ChannelData else { return nil }

        let channels = Int(format.channelCount)
        let frames = Int(frameLength)
        let samples = frames * channels

        return Data(bytes: int16Ptr.pointee, count: samples * MemoryLayout<Int16>.size)
    }
}
#endif

// MARK: - GeminiLiveClient extension & stub for cancelCurrentReply

// Assuming GeminiLiveClient class exists somewhere else in your project, add the following extension here:

extension GeminiLiveClient {
    // Callbacks to notify playback start and finish
    // Clients like LiveView can assign handlers here to update UI state.
    var onPlaybackStarted: (() -> Void)? {
        get { return objc_getAssociatedObject(self, &AssociatedKeys.playbackStarted) as? () -> Void }
        set { objc_setAssociatedObject(self, &AssociatedKeys.playbackStarted, newValue, .OBJC_ASSOCIATION_COPY_NONATOMIC) }
    }
    var onPlaybackFinished: (() -> Void)? {
        get { return objc_getAssociatedObject(self, &AssociatedKeys.playbackFinished) as? () -> Void }
        set { objc_setAssociatedObject(self, &AssociatedKeys.playbackFinished, newValue, .OBJC_ASSOCIATION_COPY_NONATOMIC) }
    }

    /// Cancels the current reply by disconnecting and reconnecting the client.
    /// This effectively aborts any in-progress playback or response from Gemini.
    func cancelCurrentReply() {
        DispatchQueue.global().async { [weak self] in
            guard let self = self else { return }
            print("🛑 GeminiLiveClient.cancelCurrentReply: Disconnecting to cancel reply.")
            self.disconnect()
            // Small delay to ensure disconnection propagates.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                // Reconnect with the same API key and config.
                // Access stored apiKey via UserDefaults or other means.
                if let apiKey = UserDefaults.standard.string(forKey: "apiKey"), !apiKey.isEmpty {
                    print("🔄 GeminiLiveClient.cancelCurrentReply: Reconnecting after cancel.")
                    self.connect(apiKey: apiKey)
                } else {
                    print("❌ GeminiLiveClient.cancelCurrentReply: No API key found on reconnect attempt.")
                }
            }
        }
    }

    // Private AssociatedKeys struct for objc associated objects.
    private struct AssociatedKeys {
        static var playbackStarted = "geminiPlaybackStartedKey"
        static var playbackFinished = "geminiPlaybackFinishedKey"
    }
}

// #Preview is unchanged
#Preview {
    LiveView()
}

