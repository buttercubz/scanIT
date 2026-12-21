import AVFoundation

/// Capture voice: during the TrueDepth pass the screen faces the part and nothing on it can be read.
@MainActor
final class VoiceGuide {
    private let synthesizer = AVSpeechSynthesizer()
    private let voice = AVSpeechSynthesisVoice(language: Locale.preferredLanguages.first { $0.hasPrefix("en") } ?? "en-US")
    private var last: (text: String, time: Date)?
    private var ready = false

    static var isEnabled: Bool { UserDefaults.standard.object(forKey: "voiceGuide") as? Bool ?? true }
    var enabled = VoiceGuide.isEnabled {
        didSet {
            UserDefaults.standard.set(enabled, forKey: "voiceGuide")
            if !enabled { stop() }
        }
    }

    /// Says `text`. The same thing is not repeated until `every` seconds have passed; `now` cuts off whatever is being
    /// said.
    func say(_ text: String, every: TimeInterval = 8, now: Bool = false) {
        guard enabled else { return }
        if let last, last.text == text, Date().timeIntervalSince(last.time) < every { return }
        if synthesizer.isSpeaking {
            guard now else { return }
            synthesizer.stopSpeaking(at: .word)
        }
        if !ready {
            // It is heard even if the iPhone is muted, and it lowers the music instead of stopping it.
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .voicePrompt, options: [.duckOthers, .mixWithOthers])
            ready = true
        }
        last = (text, Date())
        let u = AVSpeechUtterance(string: text)
        u.voice = voice
        u.rate = AVSpeechUtteranceDefaultSpeechRate * 1.05
        synthesizer.speak(u)
    }

    func stop() {
        synthesizer.stopSpeaking(at: .immediate)
        last = nil
        if ready { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
    }
}
