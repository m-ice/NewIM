import AVFAudio

/// Audio availability belongs to the app's audio session and does not change SDK transport.
@MainActor
public enum NewIMAudioSession {
    public enum Use: Sendable {
        case playback
        case recording
    }

    public static func configure(_ use: Use) throws {
        let session = AVAudioSession.sharedInstance()
        switch use {
        case .playback:
            try session.setCategory(.playback, mode: .spokenAudio)
        case .recording:
            try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
        }
    }

    public static func activate() throws {
        try AVAudioSession.sharedInstance().setActive(true)
    }

    public static func deactivate() throws {
        try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
