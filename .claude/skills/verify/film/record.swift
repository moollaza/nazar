// record <out.mp4>: films the main display with the pointer and clicks until SIGINT.
import AppKit
import ScreenCaptureKit

setvbuf(stdout, nil, _IOLBF, 0)
final class Recorder: NSObject, SCRecordingOutputDelegate, SCStreamDelegate {
    func recordingOutputDidStartRecording(_ o: SCRecordingOutput) { print("START \(Date().timeIntervalSince1970)") }
    func recordingOutputDidFinishRecording(_ o: SCRecordingOutput) { print("DONE"); exit(0) }
    func recordingOutput(_ o: SCRecordingOutput, didFailWithError e: Error) { print("FAIL \(e)"); exit(1) }
    func stream(_ s: SCStream, didStopWithError e: Error) { print("STOPPED \(e)"); exit(1) }
}
let recorder = Recorder()
var stream: SCStream?
signal(SIGINT, SIG_IGN)
let sig = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
sig.setEventHandler { Task { try? await stream?.stopCapture() } }
sig.resume()
Task {
    do {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) else { print("FAIL no display"); exit(1) }
        let c = SCStreamConfiguration()
        let mode = CGDisplayCopyDisplayMode(display.displayID)
        c.width = mode?.pixelWidth ?? display.width * 2
        c.height = mode?.pixelHeight ?? display.height * 2
        c.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        c.showsCursor = true
        c.showMouseClicks = true
        let s = SCStream(filter: SCContentFilter(display: display, excludingWindows: []), configuration: c, delegate: recorder)
        let r = SCRecordingOutputConfiguration()
        r.outputURL = URL(fileURLWithPath: CommandLine.arguments[1])
        r.outputFileType = .mp4
        r.videoCodecType = .h264
        try s.addRecordingOutput(SCRecordingOutput(configuration: r, delegate: recorder))
        try await s.startCapture()
        stream = s
        print("SIZE \(c.width)x\(c.height)")
    } catch { print("FAIL \(error)"); exit(1) }
}
// ScreenCaptureKit makes a status item, which needs a running app on the main thread.
NSApplication.shared.setActivationPolicy(.accessory)
NSApplication.shared.run()
