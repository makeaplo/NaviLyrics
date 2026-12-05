import ActivityKit
import Foundation
import SwiftUI
import UIKit

/// Shared ActivityKit attributes compiled into both NaviLyrics and NaviLyricsWidgets.
/// A single Live Activity stays alive across track switches by updating `ContentState`.
nonisolated struct NaviLyricsLiveActivityAttributes: ActivityAttributes, Sendable {
    nonisolated struct ContentState: Codable, Hashable, Sendable {
        let songID: String
        let title: String
        let artist: String
        let album: String
        let currentLyric: String?
        let secondaryLyric: String?
        let isPlaying: Bool
        let progress: TimeInterval
        let duration: TimeInterval
        /// Present only while playing with a known duration so the system can
        /// animate ProgressView(timerInterval:) smoothly with zero extra pushes.
        let playbackStartDate: Date?
        let playbackEndDate: Date?
        let artworkFileName: String?
        let accentHue: Double
    }

    let sessionID: String
}

/// Optional App Group container for sharing downsampled cover thumbnails with the
/// Widget Extension. When no App Group entitlement is provisioned (e.g. Personal Team
/// or LiveContainer ad-hoc builds), callers gracefully fall back to a tinted emblem.
nonisolated enum NaviLyricsLiveActivityArtworkStore {
    private static let defaultAppGroupIdentifier = "group.com.makeapp.NaviLyrics"
    private static let artworkDirectoryName = "LiveActivityArtwork"
    private static let maximumArtworkEdge: CGFloat = 144

    nonisolated static var containerURL: URL? {
        let configuredGroup = Bundle.main.object(
            forInfoDictionaryKey: "NaviLyricsAppGroupID"
        ) as? String
        let groupID = (configuredGroup?.isEmpty == false ? configuredGroup : nil)
            ?? defaultAppGroupIdentifier
        return FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: groupID
        )?.appendingPathComponent(artworkDirectoryName, isDirectory: true)
    }

    /// Saves a compact JPEG thumbnail for the current song and returns its filename.
    /// Runs off the main actor when called from a background task.
    nonisolated static func saveThumbnail(
        from image: UIImage,
        songID: String
    ) -> String? {
        guard let directory = containerURL else { return nil }
        let safeID = songID.unicodeScalars
            .filter(CharacterSet.alphanumerics.contains)
            .prefix(40)
            .map(String.init)
            .joined()
        let fileName = "cover-\(safeID.isEmpty ? "current" : safeID).jpg"
        let destination = directory.appendingPathComponent(fileName)

        let rendered = resizedImage(image, maxEdge: maximumArtworkEdge)
        guard let data = rendered.jpegData(compressionQuality: 0.78) else {
            return nil
        }
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
            // Keep only the active cover so the shared container stays tiny.
            if let existing = try? FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil
            ) {
                for url in existing where url.lastPathComponent != fileName {
                    try? FileManager.default.removeItem(at: url)
                }
            }
            try data.write(to: destination, options: .atomic)
            return fileName
        } catch {
            return nil
        }
    }

    nonisolated static func loadThumbnail(fileName: String?) -> UIImage? {
        guard let fileName, !fileName.isEmpty,
              let directory = containerURL else {
            return nil
        }
        let url = directory.appendingPathComponent(fileName)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return UIImage(data: data)
    }

    nonisolated static func clearAll() {
        guard let directory = containerURL else { return }
        try? FileManager.default.removeItem(at: directory)
    }

    private nonisolated static func resizedImage(
        _ image: UIImage,
        maxEdge: CGFloat
    ) -> UIImage {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return image }
        let longest = max(size.width, size.height)
        let scale = min(maxEdge / longest, 1)
        let targetSize = CGSize(
            width: max(round(size.width * scale), 1),
            height: max(round(size.height * scale), 1)
        )
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: targetSize, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
    }
}

/// Shared visual/state helpers used by both the main app builder and the widget UI.
nonisolated enum NaviLyricsLiveActivityFormatting {
    static let deepLinkURL = URL(string: "navilyrics://now-playing")!

    static func truncated(_ text: String, maxLength: Int) -> String {
        let cleaned = text
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.count > maxLength, maxLength > 1 else {
            return cleaned
        }
        return String(cleaned.prefix(maxLength - 1)) + "…"
    }

    /// Deterministic 0...1 hue derived from album/title so each track gets a cohesive accent.
    static func accentHue(seed: String) -> Double {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in seed.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return Double(hash % 360) / 360.0
    }

    static func accentColor(hue: Double) -> Color {
        Color(hue: hue, saturation: 0.68, brightness: 0.94)
    }

    static func timeString(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds)
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}
