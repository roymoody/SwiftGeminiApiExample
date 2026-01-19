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

import Foundation

@Observable
public final class GeminiLiveClient: NSObject, URLSessionWebSocketDelegate {
    private let sampleRate: Int = 24000 // Based on mimeType
    private let numChannels: Int = 1    // mono audio
    private let bitsPerSample: Int = 16 // PCM is typically 16-bit
    
    public let setup = Setup()
    public var onSetupComplete: ((Bool) -> Void)?
    
    private var socket: URLSessionWebSocketTask?
    private var apiKey: String = ""
    private var urlSession: URLSession?
    
    private let audioPlayer = StreamingAudioPlayer()

    // --- Playback smoothing (jitter buffer) ---
    // We prebuffer a small amount of audio before starting playback to avoid underruns.
    private var prebufferChunks: [Data] = []
    private var prebufferedBytes: Int = 0
    private var didStartPlayback: Bool = false
    // Target ~250ms of 24kHz mono PCM16 => 24000 * 2 bytes * 0.25 = 12000 bytes
    private var prebufferTargetBytes: Int {
        Int(Double(sampleRate) * Double(numChannels) * Double(bitsPerSample / 8) * 0.25)
    }
    
    public var onOutputTranscription: ((String) -> Void)?
    public var onInputTranscription: ((String) -> Void)?
    public var onToolCall: ((_ name:String, _ id:String, _ args: [String: Any]) -> Void)?
    
    public var mute:Bool = false
    public var playAudio: Bool = true
    public var input_audio_transcription = true
    public var output_audio_transcription = true
    public var response_modalities = ["AUDIO"]
    public var candidateCount = 1
    public var maxOutputTokens = 1024 // 256
    public var temperature = 0.7
    public var topP = 1
    public var topK = 0
    public var enable_affective_dialog = false
    
    let systemPrompt: String
    
    let model: String
    var host: String
    var version: String
    var language: Language
    var voice: Voice
    var enableGoogleSearch: Bool
    let verbose: Bool
    let automaticActivityDetection: Bool
    let proactive_audio: Bool
    
    private var disconnected = false

    // Added property for exponential backoff retry delay (starting at 1 second)
    private var reconnectDelaySeconds: Double = 1.0
    private let maxReconnectDelaySeconds: Double = 32.0

    public init(
        model: String = "gemini-live-2.5-flash-preview",
        systemPrompt: String = "You are a helpful assistant.",
        host: String = "generativelanguage.googleapis.com",
        version: String = "v1alpha", // v1beta
        language: Language = .ENGLISH_US,
        voice: Voice = .AUTONOE,
        enableGoogleSearch: Bool = true,
        onSetupComplete: ((Bool) -> Void)? = nil,
        verbose: Bool = false, // Set true during development for detailed logs, false for release
        input_audio_transcription:Bool = true,
        output_audio_transcription:Bool = true,
        automaticActivityDetection: Bool = false,
        proactive_audio: Bool = false // does not work with the model
    ) {
        self.model = model
        self.host = host
        self.version = version
        self.systemPrompt = systemPrompt
        self.language = language
        self.voice = voice
        self.enableGoogleSearch = enableGoogleSearch
        self.verbose = verbose
        self.output_audio_transcription = output_audio_transcription
        self.input_audio_transcription = input_audio_transcription
        self.automaticActivityDetection = automaticActivityDetection
        self.proactive_audio = proactive_audio
        self.onSetupComplete = onSetupComplete
        
        super.init()
        
        self.urlSession = URLSession(configuration: .default, delegate: self, delegateQueue: OperationQueue())

        if verbose {
            print("[GeminiLiveClient] Initialized with verbose logging enabled.")
        }
    }
    
    public func setOutputTranscription(onOutputTranscription: ((String) -> Void)?) {
        self.onOutputTranscription = onOutputTranscription
    }
    
    public func setInputTranscription(onInputTranscription: ((String) -> Void)?) {
        self.onInputTranscription = onInputTranscription
    }
    
    public func setToolCall(onToolCall: @escaping ((_ name:String, _ id:String, _ args: [String: Any]) -> Void)) {
        self.onToolCall = onToolCall
    }

    public func connect(apiKey: String?) {
        disconnected = false
        prebufferChunks.removeAll()
        prebufferedBytes = 0
        didStartPlayback = false
        reconnectDelaySeconds = 1.0
        
        // if apiKey is not nil and is a string and longer than 0 length then assign api key
        if apiKey != nil && (apiKey!.isEmpty == false) {
            self.apiKey = apiKey!
        }
        
        // Only connect if we aren't already connected.
        guard socket?.state != .running else {
            print("WebSocket is already connected.")
            return
        }
        
        guard let url = URL(string: "wss://\(self.host)/ws/google.ai.generativelanguage.\(self.version).GenerativeService.BidiGenerateContent?key=\(self.apiKey)") else {
            print("Invalid WebSocket URL")
            return
        }
       
        let socket = urlSession!.webSocketTask(with: url)
        self.socket = socket
        socket.resume()
        
        listen()
    }

    public func disconnect() {
        disconnected = true
        prebufferChunks.removeAll()
        prebufferedBytes = 0
        didStartPlayback = false
        reconnectDelaySeconds = 1.0
        Task {
            await self.setup.no()
            onSetupComplete?(false)
        }
        audioPlayer.stop()
        print("disconnecting...")
        socket?.cancel(with: .goingAway, reason: nil)
    }
    
    /// Cancels the current reply by disconnecting and reconnecting the WebSocket connection.
    /// This allows a new turn to begin cleanly.
    public func cancelCurrentReply(apiKey: String) {
        self.disconnect()
        // Reconnect to allow a new turn
        self.connect(apiKey: apiKey)
    }
    
    public func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didOpenWithProtocol protocol: String?
    ) {
        print("web socket opened!")
        reconnectDelaySeconds = 1.0 // Reset reconnect delay on successful connection
        
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
            self.sendSetup()
        }
    }
    
    public func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {
        disconnected = true
        print("web socket closed! close code \(closeCode)")
        self.socket = nil
        prebufferChunks.removeAll()
        prebufferedBytes = 0
        didStartPlayback = false
        Task {
            await self.setup.no()
            onSetupComplete?(false)
        }
    }
    
    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error = error {
            let nsError = error as NSError
            print("❌ WebSocket task failed with error: \(error.localizedDescription)")
            print("   Domain: \(nsError.domain)")
            print("   Code: \(nsError.code)")
            print("   UserInfo: \(nsError.userInfo)")
            // TODO: Implement exponential backoff and automatic reconnect logic here if needed.
        } else {
//            print("✅ WebSocket task completed successfully.")
        }
    }
    
    @Sendable
    private func checkSetupComplete(_ jsonObject: [String: Any]) {
        if let setupComplete = jsonObject["setupComplete"] {
            switch setupComplete {
            case _ as Bool:
                Task {
                    await self.setup.yes()
                    onSetupComplete?(true)
                }
            case _ as [String: Any]:
                Task {
                    await self.setup.yes()
                    onSetupComplete?(true)
                }
            default:
                break
            }
        }
    }
    
    private func dumpData(_ data: Data) {
        guard var jsonObject = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else {
            fatalError("Failed to parse JSON")
        }

        // Navigate and update the `data` field
        if var serverContent = jsonObject["serverContent"] as? [String: Any],
           var modelTurn = serverContent["modelTurn"] as? [String: Any],
           var parts = modelTurn["parts"] as? [[String: Any]],
           var inlineData = parts[0]["inlineData"] as? [String: Any] {

            inlineData["data"] = "LONG_AUDIO_DATA"
            parts[0]["inlineData"] = inlineData
            modelTurn["parts"] = parts
            serverContent["modelTurn"] = modelTurn
            jsonObject["serverContent"] = serverContent
        }
        
        print("🧩 Parsed JSON from data: \(jsonObject)")
    }
    
    private func onData(_ data: Data) {
        if verbose {
            print("📦 Received binary data (\(data.count) bytes)")
        }
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            do {
                if let jsonObject = try JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    if self.verbose {
                        self.dumpData(data)
                        print("[GeminiLiveClient] Parsed server message: \(jsonObject)")
                    }

                    if !(await self.setup.didComplete()) {
                        self.checkSetupComplete(jsonObject)
                    }

                    // Process toolCall
                    if let toolCall = jsonObject["toolCall"] as? [String: Any] {
                        // ["toolCall": { functionCalls = ... }]
                        if let functionCalls = toolCall["functionCalls"] as? [[String: Any]] {
                            for functionCall in functionCalls {
                                let name = functionCall["name"] as? String
                                let args = functionCall["args"] as? [String: Any]
                                let id = functionCall["id"] as? String
                                self.onToolCall?(name ?? "", id ?? "", args ?? [:])
                            }
                        }
                    }

                    // Process serverContent
                    if let serverContent = jsonObject["serverContent"] as? [String: Any] {
                        if let outputTranscription = serverContent["outputTranscription"] as? [String: Any],
                           let text = outputTranscription["text"] as? String {
                            self.onOutputTranscription?(text)
                        }

                        if let inputTranscription = serverContent["inputTranscription"] as? [String: Any],
                           let text = inputTranscription["text"] as? String {
                            self.onInputTranscription?(text)
                        }

                        if let modelTurn = serverContent["modelTurn"] as? [String: Any],
                           let parts = modelTurn["parts"] as? [[String: Any]] {
                            for part in parts {
                                if let inlineData = part["inlineData"] as? [String: Any],
                                   let base64 = inlineData["data"] as? String,
                                   let data = Data(base64Encoded: base64) {
                                    self.enqueueAudioForPlayback(data)
                                }
                            }
                        }
                    }
                }
            } catch {
                print("❌ Failed to parse JSON from data: \(error)")
            }
        }
    }

    private func enqueueAudioForPlayback(_ chunk: Data) {
        guard playAudio else { return }

        // If we haven't started playback yet, prebuffer a bit to avoid underruns.
        if !didStartPlayback {
            prebufferChunks.append(chunk)
            prebufferedBytes += chunk.count

            if prebufferedBytes >= prebufferTargetBytes {
                didStartPlayback = true
                // Flush buffered chunks to the player.
                for c in prebufferChunks {
                    audioPlayer.enqueue(c)
                }
                prebufferChunks.removeAll()
                prebufferedBytes = 0
            }
            return
        }

        // Normal streaming after prebuffer.
        audioPlayer.enqueue(chunk)
    }
    

    private func listen() {
        if socket?.state != .running {
            // Connection not ready, try again after delay
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
                self.listen()
            }
        } else {
            socket?.receive { [weak self] result in
                guard let self = self else { return }
                switch result {
                case .success(let message):
                    switch message {
                    case .string(let text):
                        if self.verbose {
                            print("📩 Received: \(text)")
                        }
                    case .data(let data):
                        self.onData(data)
                    @unknown default:
                        print("⚠️ Unknown message format")
                    }
                case .failure(let error):
                    if self.disconnected == false {
                        let nsError = error as NSError
                        print("❌ Error receiving message: \(error.localizedDescription)")
                        print("   Domain: \(nsError.domain)")
                        print("   Code: \(nsError.code)")
                        print("   UserInfo: \(nsError.userInfo)")

                        // TODO: Implement exponential backoff and automatic reconnect here.
                        // Example snippet for reconnect with backoff:
                        /*
                        DispatchQueue.global().asyncAfter(deadline: .now() + self.reconnectDelaySeconds) {
                            guard !self.disconnected else { return }
                            if self.verbose {
                                print("[GeminiLiveClient] Attempting to reconnect after error...")
                            }
                            self.connect(apiKey: self.apiKey)
                        }
                        self.reconnectDelaySeconds = min(self.reconnectDelaySeconds * 2, self.maxReconnectDelaySeconds)
                        */
                    }
                }
                
                // Continue listening
                self.listen()
            }
        }
    }

    private func send(json: [String: Any]) {
        if self.verbose { print("[GeminiLiveClient] Sending JSON: \(json)") }
        guard let data = try? JSONSerialization.data(withJSONObject: json) else {
            print("Failed to encode JSON")
            return
        }
        
        if let jsonString = String(data: data, encoding: .utf8) {
            socket?.send(.string(jsonString)) { error in
                if let error = error {
                    print("❌ Error sending message: \(error)")
                } else {
                    if self.verbose {
                        print("✅ Sent: \(jsonString)")
                    }
                }
            }
        }
    }
    
    var functionDeclarations: [Any] = []
    
    public func addFunctionDeclarations(_ f:[String: Any] = [
        "name": "schedule_meeting",
        "description": "Schedules a meeting with specified attendees at a given time and date.",
        "parameters": [
          "type": "object",
          "properties": [
            "attendees": [
              "type": "array",
              "items": ["type": "string"],
              "description": "List of people attending the meeting."
            ],
            "date": [
              "type": "string",
              "description": "Date of the meeting (e.g., '2024-07-29')"
            ],
            "time": [
              "type": "string",
              "description": "Time of the meeting (e.g., '15:00')"
            ],
            "topic": [
              "type": "string",
              "description": "The subject or topic of the meeting."
            ]
          ],
          "required": ["attendees", "date", "time", "topic"]
        ]
    ]) {
        functionDeclarations.append(f)
    }

    private func sendSetup() {
        let setup: [String: Any] = [
            "model": "models/\(model)",
            "generationConfig": [
                "candidateCount": candidateCount,
                "maxOutputTokens": maxOutputTokens,
                "temperature": temperature,
                "topP": topP,
                "topK": topK,
                "response_modalities": response_modalities,
                "speech_config": [
                    "voice_config": [
                        "prebuilt_voice_config": ["voice_name": voice.rawValue]
                    ],
                    "language_code": language.rawValue
                ],
                "enable_affective_dialog": enable_affective_dialog ? true : nil
            ].compactMapValues { $0 },
            
            "systemInstruction": [
                "parts": [["text": systemPrompt]]
            ],

            "realtime_input_config": [
                "automaticActivityDetection": [
                    "disabled": automaticActivityDetection,
                    "start_of_speech_sensitivity": "START_SENSITIVITY_HIGH",
                    "end_of_speech_sensitivity": "END_SENSITIVITY_HIGH",
                    "prefix_padding_ms": 20,
                    "silence_duration_ms": 100,
                ]
            ],

            "tools": [
                "functionDeclarations": functionDeclarations,
                "google_search": enableGoogleSearch ? [:] : nil
            ].compactMapValues { $0 },

            "proactivity": proactive_audio ? ["proactive_audio": true] : nil,
            "output_audio_transcription": output_audio_transcription ? [:] : nil,
            "input_audio_transcription": input_audio_transcription ? [:] : nil
        ].compactMapValues { $0 }

        send(json: ["setup": setup])
    }

    public func sendTextPrompt(_ prompt: String, endOfTurn:Bool = true) {
        var clientContent: [String: Any] = [
            "turns": [
                [
                    "role": "user",
                    "parts": [["text": prompt]]
                ]
            ]
        ]
        
        if endOfTurn {
            clientContent["turnComplete"] = endOfTurn
        }
        
        send(json: ["clientContent":clientContent])
    }

    /// Explicitly signals that the user's turn is complete (useful for audio streaming).
    /// Call this after you stop sending mic audio so the model can respond without waiting.
    public func sendTurnComplete() {
        let clientContent: [String: Any] = [
            "turnComplete": true
        ]
        send(json: ["clientContent": clientContent])
    }
    
    public func sendFunctionResponse(_ id: String, response: [String: Any]) {
        let toolResponse: [String: Any] = [
            "functionResponses": [[
                "id": id,
                "response": response
            ]]
        ]
        
        send(json: ["toolResponse":toolResponse])
    }
    
    public func sendAudio(base64:String) {
        if mute { return }
        
        let message: [String: Any] = [
            "realtimeInput": [
                "mediaChunks": [
                    [
                        "data": base64,
                        "mimeType": "audio/pcm;rate=16000"
                    ]
                ]
            ]
        ]
        
        Task {
            if await self.setup.didComplete() {
                self.send(json: message)
            }
        }
    }
    
    public func sendAudio(data: Data, sampleRate: Int = 24000, bitDepth: Int = 16, channels: Int = 1, silenceSeconds: Int = 1) {
        if mute { return }
        
//        let base64 = data.base64EncodedString()
        let bytesPerSample = bitDepth / 8
        let silenceByteCount = sampleRate * bytesPerSample * channels * silenceSeconds
        let silenceData = Data(repeating: 0, count: silenceByteCount)
        let dataWithSilence = data + silenceData
        let base64 = dataWithSilence.base64EncodedString()
        
        let message: [String: Any] = [
            "realtimeInput": [
                "mediaChunks": [
                    [
                        "data": base64,
                        "mimeType": "audio/pcm"
                    ]
                ]
            ]
        ]
        
        Task {
            if await self.setup.didComplete() {
                self.send(json: message)
            }
        }
    }
    
    func sendImage(_ base64: String, mimeType: String = "image/jpeg") {
        let message: [String: Any] = [
            "realtimeInput": [
                "mediaChunks": [
                    [
                        "mimeType": mimeType,
                        "data": base64
                    ]
                ]
            ]
        ]

        Task {
            if await self.setup.didComplete() {
                self.send(json: message)
            }
        }
    }
    
    public func stopPlayback() {
        audioPlayer.stop()
    }
}

public actor Setup {
    private var setupComplete: Bool = false
    
    func yes() {
        self.setupComplete = true
    }
    
    func no() {
        self.setupComplete = false
    }
    
    func didComplete() -> Bool {
        return self.setupComplete
    }
}

