import UniformTypeIdentifiers
import XCTest
@testable import SpeechRuntimeApp

/// pbs offers a service for a Finder selection only when the selected files' UTIs
/// conform to NSSendFileTypes. `NSSendTypes = public.file-url` is registered but never
/// applicable, which is why the item was missing in 0.4.14-0.4.15.
final class FinderServiceDeclarationTests: XCTestCase {
    private func service() throws -> [String: Any] {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/Info.plist")
        let data = try Data(contentsOf: url)
        let plist = try XCTUnwrap(try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any])
        let services = try XCTUnwrap(plist["NSServices"] as? [[String: Any]])
        XCTAssertEqual(services.count, 1)
        return try XCTUnwrap(services.first)
    }

    func testServiceMatchesSelectedFilesByTypeAndOnlyInFinder() throws {
        let service = try service()
        XCTAssertEqual((service["NSMenuItem"] as? [String: Any])?["default"] as? String, "Transcribe with Speech Runtime")
        XCTAssertEqual(service["NSMessage"] as? String, "transcribeFiles")
        XCTAssertEqual(service["NSPortName"] as? String, "SpeechRuntimeFinderService")
        XCTAssertNil(service["NSSendTypes"], "pasteboard send types are never matched for a Finder selection")
        XCTAssertEqual(service["NSSendFileTypes"] as? [String], ["public.audio", "public.movie"])
        XCTAssertEqual((service["NSRequiredContext"] as? [String: Any])?["NSApplicationIdentifier"] as? String, "com.apple.finder")
    }

    func testSupportedMediaConformsToDeclaredFileTypes() throws {
        let declared = ((try service())["NSSendFileTypes"] as? [String] ?? []).compactMap { UTType($0) }
        for type in declared {
            XCTAssertTrue(type.conforms(to: .audiovisualContent), type.identifier)
        }
        // Every container of the tested decoder matrix must be typed by macOS as audio or video.
        for ext in ["mp3", "m4a", "wav", "flac", "aac", "ogg", "opus", "aiff", "caf", "mp4", "m4v", "mov", "avi", "webm"] {
            let type = try XCTUnwrap(UTType(filenameExtension: ext), "no system UTI for .\(ext)")
            XCTAssertTrue(declared.contains { type.conforms(to: $0) }, ".\(ext) is \(type.identifier)")
        }
    }

    @MainActor
    func testProviderAnswersDeclaredServiceMessage() {
        XCTAssertTrue(FinderServiceProvider.instancesRespond(to: NSSelectorFromString("transcribeFiles:userData:error:")))
    }
}
