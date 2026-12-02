#if os(macOS)
import AppKit
import AVFoundation
import CoreGraphics

/// Permission state for the audio sources the live window can use. Kept apart
/// from SystemAudioCapture: these checks run before any capture starts, so the
/// setup wizard can pre-request access instead of failing on the first capture.
enum AudioPermissions {
    enum Status: Equatable, Sendable {
        case granted
        case denied
        case notDetermined
    }

    static func microphone() -> Status {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return .granted
        case .denied, .restricted: return .denied
        case .notDetermined: return .notDetermined
        @unknown default: return .denied
        }
    }

    /// Async overlay of AVCaptureDevice.requestAccess(for:).
    static func requestMicrophone() async -> Bool {
        await AVCaptureDevice.requestAccess(for: .audio)
    }

    /// System audio is gated by the Screen Recording permission: macOS treats
    /// SCStream audio capture as screen capture. Preflight cannot tell "denied"
    /// apart from "never asked", so both surface as notDetermined.
    static func systemAudio() -> Status {
        CGPreflightScreenCaptureAccess() ? .granted : .notDetermined
    }

    /// Shows the system prompt. The C API is synchronous and returns after the
    /// user answers, mirroring Apple's documented usage from a button action.
    /// A grant only takes effect after the app is relaunched.
    @discardableResult
    static func requestSystemAudio() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    /// Deep-links into Privacy & Security ("Privacy_Microphone", "Privacy_ScreenCapture").
    static func openPrivacySettings(_ pane: String) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") else { return }
        NSWorkspace.shared.open(url)
    }
}
#endif
