import Foundation
import CoreGraphics
import CUACore

/// Public CoreGraphics capture is available on Monterey. On the target Intel
/// Mac, SCStream started successfully but yielded no complete frame.
/// Keep this fallback strictly below macOS 14 (the API is obsolete in 15).
enum LegacyScreenCapture {
    static func image(rect: CGRect, windowID: UInt32?) throws -> CGImage {
        if #available(macOS 14.0, *) {
            throw CUAError(code: .unsupported, message: "Use ScreenCaptureKit on macOS 14 or later")
        } else {
            guard CGPreflightScreenCaptureAccess() else {
                throw CUAError.permissionMissing("ScreenRecording")
            }
            let image: CGImage?
            if let windowID {
                image = CGWindowListCreateImage(.null, .optionIncludingWindow, windowID,
                                                [.boundsIgnoreFraming, .bestResolution])
            } else {
                image = CGWindowListCreateImage(rect, .optionOnScreenOnly, kCGNullWindowID,
                                                .bestResolution)
            }
            guard let image else {
                throw CUAError(code: .captureFailed, message: "CoreGraphics could not capture the requested desktop/window")
            }
            return image
        }
    }
}
