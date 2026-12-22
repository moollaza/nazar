import XCTest
import SwiftUI
import AppKit
@testable import StatusMonitor

@MainActor
final class BeforeShotsTests: XCTestCase {
    private final class HiDPIWindow: NSWindow {
        override var backingScaleFactor: CGFloat { 2 }
    }

    private func setScale(_ layer: CALayer?) {
        guard let layer else { return }
        let old = layer.contents
        layer.contentsScale = 2
        layer.setNeedsDisplay()
        layer.displayIfNeeded()
        if layer.contents == nil { layer.contents = old }
        layer.sublayers?.forEach(setScale)
    }

    private func render<V: View>(_ view: V, _ name: String, to dir: URL) throws {
        UserDefaults.standard.set("WhenScrolling", forKey: "AppleShowScrollBars")
        for (mode, appearance) in [("light", NSAppearance.Name.aqua), ("dark", NSAppearance.Name.darkAqua)] {
            let size = NSSize(width: 420, height: 520)
            let window = HiDPIWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless,
                                     backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: appearance)
            window.backgroundColor = .windowBackgroundColor
            let host = NSHostingView(rootView: view)
            host.frame = NSRect(origin: .zero, size: size)
            window.contentView = host
            window.orderFrontRegardless()
            RunLoop.main.run(until: Date().addingTimeInterval(1))
            host.layoutSubtreeIfNeeded()
            setScale(host.layer)
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            let rep = try XCTUnwrap(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 840, pixelsHigh: 1040, bitsPerSample: 8, samplesPerPixel: 4,
                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            rep.size = size
            host.cacheDisplay(in: host.bounds, to: rep)
            let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            try png.write(to: dir.appendingPathComponent("\(name)-\(mode).png"))
            window.close()
        }
    }


    func testPair() throws {
        guard let path = ProcessInfo.processInfo.environment["SHOTS_DIR"] else { throw XCTSkip("SHOTS_DIR not set") }
        let dir = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let now = Date()

        let central = IncidentSnapshot(id: "c", name: "Service disruption: Increased Error Rates", impact: .partialOutage, status: "Partial Outage",
            latestUpdate: "We are unable to restore access to some resources in the Middle East (UAE) Region. Customers should use other Regions.", updatedAt: now.addingTimeInterval(-95 * 86400))
        let south = IncidentSnapshot(id: "s", name: "Service disruption: Increased Error Rates", impact: .partialOutage, status: "Partial Outage",
            latestUpdate: "The Middle East (Bahrain) Region is unavailable.", updatedAt: now.addingTimeInterval(-95.01 * 86400))
        let snapshot = ProviderSnapshot(id: UUID(), name: "Amazon Web Services", overallStatus: .partialOutage, components: [],
            activeIncidents: [central, south], lastUpdated: now, error: nil)

        let view = ServiceDetailView(snapshot: snapshot, catalogId: "aws", statusPageURL: URL(string: "https://health.aws.amazon.com/health/status"), onBack: {})
            .frame(width: 420, height: 520).background(Color(nsColor: .windowBackgroundColor))
        try render(view, "before", to: dir)
    }
}
