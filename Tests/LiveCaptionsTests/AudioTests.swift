import Foundation
import Testing
@testable import LiveCaptions

struct AudioTests {
    @Test func boundedRingWrapAndClose() throws {
        let ring = AudioRing(capacity: 5)
        var frame: [Float] = [0, 0, 0]
        [Float(1), 2, 3, 4].withUnsafeBufferPointer(ring.write)
        #expect(try ring.read(into: &frame) == 1)
        #expect(frame == [1, 2, 3])
        [Float(5), 6].withUnsafeBufferPointer(ring.write)
        #expect(try ring.read(into: &frame) == 0)
        #expect(frame == [4, 5, 6])
        [Float](repeating: 0, count: 6).withUnsafeBufferPointer(ring.write)
        #expect(throws: CaptionError.overloaded) { try ring.read(into: &frame) }
        ring.close()
        [Float(7), 8, 9].withUnsafeBufferPointer(ring.write)
        #expect(try ring.read(into: &frame) == nil)
    }

    @Test func minuteOfSilenceDoesNotFeedTheRecognizer() {
        var activity = AudioActivity(), quiet = 0, sent = 0
        let silence = [Float](repeating: 0, count: 960)
        for _ in 0..<3000 {
            activity.observe(silence) { if case .quiet = $0 { quiet += 1 } }
            if activity.feed || activity.flush { sent += 1 }
        }
        #expect(quiet == 1 && sent == 0)
    }

    @Test func energyAndEndpoint() {
        var activity = AudioActivity(), events: [String] = []
        func observe(_ sample: Float) {
            activity.observe([sample]) {
                switch $0 {
                case .sound: events.append("sound")
                case .quiet: events.append("quiet")
                case .fade: events.append("fade")
                default: break
                }
            }
        }
        observe(0)
        #expect(!activity.feed)
        observe(0.25)
        #expect(activity.feed)
        for _ in 0..<31 { observe(0); #expect(!activity.flush) }
        observe(0)
        #expect(activity.flush)
        for _ in 32..<250 { observe(0); #expect(!activity.feed) }
        observe(0.02)
        #expect(events == ["quiet", "fade", "sound"])
    }

    @Test func cancellationBeforeAuthorization() {
        let capture = SystemAudio()
        capture.cancel()
        capture.stop()
        #expect(capture.ring == nil)
    }

    @Test func permissionAndMissingModel() {
        #expect(throws: CaptionError.permission) { try SystemAudio.check(-54) }
        #expect(throws: CaptionError.disconnected) { try SystemAudio.check(-1) }
        let missing = URL(fileURLWithPath: "/missing-captions")
        let runtime = LocalInference(paths: ModelPaths(lab: missing, helper: missing))
        #expect(throws: CaptionError.models) { try runtime.prepare(.english) }
        runtime.stop()
        runtime.stop()
        #expect(runtime.stopped)
        #expect(!runtime.running)
    }
}
