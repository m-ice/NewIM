import AVFAudio
import XCTest
import NewIMIOS

final class AudioSessionTests: XCTestCase {
    @MainActor
    func testPlaybackAndRecordingConfigureOnlyTheSystemAudioSession() throws {
        let session = AVAudioSession.sharedInstance()
        let original = (session.category, session.mode, session.categoryOptions)
        defer { try? session.setCategory(original.0, mode: original.1, options: original.2) }

        try NewIMAudioSession.configure(.playback)
        XCTAssertEqual(session.category, .playback)
        XCTAssertEqual(session.mode, .spokenAudio)

        try NewIMAudioSession.configure(.recording)
        XCTAssertEqual(session.category, .playAndRecord)
        XCTAssertTrue(session.categoryOptions.contains(.defaultToSpeaker))
    }
}
