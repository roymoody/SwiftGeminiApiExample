import AVFoundation

/// Note: Short recordings may result in no reply, as the server likely requires a minimum audio duration.

class AudioRecorder {
    private var audioEngine = AVAudioEngine()
    private var audioFile: AVAudioFile?
    private var currentSession: AVAudioSession?
    private var outputFileURL: URL?

    func startRecording() {
        currentSession = AVAudioSession.sharedInstance()
        guard let session = currentSession else {
            print("Failed to get AVAudioSession shared instance")
            return
        }

        do {
            // Setting category to .playAndRecord with mode .videoChat because:
            // - .playAndRecord is needed to allow both playback and recording audio.
            // - .videoChat mode optimizes the input/output for voice chat scenarios, reducing echo and latency.
            try session.setCategory(.playAndRecord, mode: .videoChat, options: [.defaultToSpeaker])

            // Activating the audio session is necessary before starting the engine.
            try session.setActive(true)

            // We override the output audio port to speaker to ensure audio output is routed to speaker instead of receiver.
            try session.overrideOutputAudioPort(.speaker)
        } catch {
            print("AVAudioSession configuration failed at \(#function): \(error.localizedDescription)")
            return
        }

        let inputNode = audioEngine.inputNode
        let recordingFormat = inputNode.outputFormat(forBus: 0)

        do {
            outputFileURL = FileManager.default.temporaryDirectory.appendingPathComponent("recording.caf")
            if let url = outputFileURL {
                audioFile = try AVAudioFile(forWriting: url, settings: recordingFormat.settings)
            }
        } catch {
            print("Failed to create AVAudioFile for writing: \(error.localizedDescription)")
            return
        }

        inputNode.installTap(onBus: 0, bufferSize: 4096, format: recordingFormat) { [weak self] buffer, _ in
            do {
                try self?.audioFile?.write(from: buffer)
            } catch {
                print("Failed to write buffer to file: \(error.localizedDescription)")
            }
        }

        audioEngine.prepare()

        do {
            try audioEngine.start()
        } catch {
            print("AudioEngine failed to start: \(error.localizedDescription)")
        }
    }

    func stopRecording() {
        audioEngine.inputNode.removeTap(onBus: 0)
        audioEngine.stop()
        do {
            try currentSession?.setActive(false)
        } catch {
            print("Failed to deactivate AVAudioSession at \(#function): \(error.localizedDescription)")
        }
    }
}
