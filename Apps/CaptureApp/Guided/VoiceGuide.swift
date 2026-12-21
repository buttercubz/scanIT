import AVFoundation

/// Voz de la captura: en la pasada TrueDepth la pantalla mira a la pieza y no se puede leer nada.
@MainActor
final class VoiceGuide {
    private let synthesizer = AVSpeechSynthesizer()
    private let voice = AVSpeechSynthesisVoice(language: Locale.preferredLanguages.first { $0.hasPrefix("es") } ?? "es-ES")
    private var last: (text: String, time: Date)?
    private var ready = false

    static var isEnabled: Bool { UserDefaults.standard.object(forKey: "voiceGuide") as? Bool ?? true }
    var enabled = VoiceGuide.isEnabled {
        didSet {
            UserDefaults.standard.set(enabled, forKey: "voiceGuide")
            if !enabled { stop() }
        }
    }

    /// Dice `text`. Lo mismo no se repite hasta pasados `every` segundos; `now` corta lo que se esté diciendo.
    func say(_ text: String, every: TimeInterval = 8, now: Bool = false) {
        guard enabled else { return }
        if let last, last.text == text, Date().timeIntervalSince(last.time) < every { return }
        if synthesizer.isSpeaking {
            guard now else { return }
            synthesizer.stopSpeaking(at: .word)
        }
        if !ready {
            // Se oye aunque el iPhone esté en silencio, y baja la música en vez de cortarla.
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
