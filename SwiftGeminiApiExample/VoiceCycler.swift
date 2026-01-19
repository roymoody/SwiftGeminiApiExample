//
//  VoiceCycler.swift
//  SwiftGeminiApiExample
//
//  Created by Roy Moody on 19/01/2026.
//


@MainActor
final class VoiceCycler {

    func cycleAllVoices(
        apiKey: String,
        defaultVoice: Voice,
        makeClient: (Voice) -> GeminiLiveClient,
        onStatus: @escaping (String) -> Void
    ) async {
        for (index, voice) in Voice.allCases.enumerated() {
            onStatus("Voice \(index + 1)/\(Voice.allCases.count): \(voice.rawValue)")

            // Create and connect a client for this voice
            let client = makeClient(voice)
            client.connect(apiKey: apiKey)

            // Allow websocket to establish
            try? await Task.sleep(nanoseconds: 1_200_000_000)

            // Speak the identification sentence
            let sample = "Hi, this is the \(voice.rawValue) voice. I hope you are having a good day today."
            client.sendTextPrompt(sample)

            // Wait for speech to complete (tuned for clarity)
            try? await Task.sleep(nanoseconds: 4_500_000_000)

            // Disconnect before next voice
            client.disconnect()

            // Small gap to avoid socket churn
            try? await Task.sleep(nanoseconds: 500_000_000)
        }

        // Restore default voice at the end
        onStatus("Restoring default voice: \(defaultVoice.rawValue)")
        let defaultClient = makeClient(defaultVoice)
        defaultClient.connect(apiKey: apiKey)
    }
}
