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
    
    func onSetupComplete(flag:Bool) {
        print("onSetupComplete called with \(flag)")
        DispatchQueue.main.async {
            setupComplete = flag
        }
    }
    
    var body: some View {
        VStack(spacing: 16) {
            Text("Gemini Live Voice")
                .font(.title2)

            Text(setupComplete ? "Connected" : "Not connected")
                .foregroundStyle(setupComplete ? .green : .secondary)

            if !setupComplete {
                Button("Start Gemini Live Session") {
                    Task {
                        guard let apiKey, !apiKey.isEmpty else {
                            print("❌ Missing API key")
                            return
                        }

                        // Create client with explicit v1beta.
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

                        client?.connect(apiKey: apiKey)
                    }
                }
            } else {
                HStack(spacing: 16) {
                    Button(role: .destructive) {
                        client?.disconnect()
                        recorder.stopRecording()
                        setupComplete = false
                    } label: {
                        Text("Disconnect")
                    }

                    Button {
                        if recorder.isRecording {
                            recorder.stopRecording()
                        } else {
                            recorder.startRecording()
                        }
                    } label: {
                        Text(recorder.isRecording ? "Stop Talking" : "Talk")
                    }
                }
            }

            Spacer()
        }
        .padding()
        .onAppear {
            // Start streaming mic chunks to Gemini Live when recording.
            recorder.setOnChunk { chunk in
                client?.sendAudio(base64: chunk)
            }
        }
    }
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
            try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker, .allowBluetooth])
            try session.setPreferredSampleRate(targetSampleRate)
            try session.setActive(true)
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
            print("✅ Audio engine started")
        } catch {
            print("❌ AVAudioEngine start error: \(error)")
        }
    }

    func stopRecording() {
        guard isRecording else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        isRecording = false
        do {
            try AVAudioSession.sharedInstance().setActive(false)
        } catch {
            // Not fatal.
        }
        print("🛑 Audio engine stopped")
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

#Preview {
    LiveView()
}

