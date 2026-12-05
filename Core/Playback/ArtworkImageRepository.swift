import Foundation
import ImageIO
import UIKit

/// Bounded cover cache shared by library rows, the player and lock-screen artwork.
@MainActor
final class ArtworkImageRepository {
    typealias Loader = @Sendable (URL) async -> UIImage?
    static let shared = ArtworkImageRepository()

    private struct Request {
        let id = UUID()
        var consumers: [UUID: CheckedContinuation<UIImage?, Never>] = [:]
        var task: Task<Void, Never>?
    }

    private let cache = NSCache<NSURL, UIImage>()
    private let loader: Loader
    private let maximumConcurrentRequests: Int
    private var pending: [URL: Request] = [:]
    private var queued: [URL] = []
    private(set) var activeRequestCount = 0
    var pendingRequestCount: Int { pending.count }

    init(
        session: URLSession = .shared,
        maximumConcurrentRequests: Int = 4,
        loader: Loader? = nil
    ) {
        self.maximumConcurrentRequests = max(1, maximumConcurrentRequests)
        self.loader = loader ?? { url in await Self.download(url, using: session) }
        cache.countLimit = 96
        cache.totalCostLimit = 64 * 1_024 * 1_024
    }

    func cachedImage(for url: URL) -> UIImage? {
        cache.object(forKey: url as NSURL)
    }

    func image(for url: URL) async -> UIImage? {
        guard !Task.isCancelled else { return nil }
        if let image = cachedImage(for: url) { return image }
        let consumerID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(returning: nil)
                    return
                }
                if pending[url] == nil {
                    pending[url] = Request()
                    queued.append(url)
                }
                pending[url]?.consumers[consumerID] = continuation
                startQueuedRequests()
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelConsumer(consumerID, for: url)
            }
        }
    }

    func removeAll() {
        let requests = pending.values
        pending = [:]
        queued = []
        cache.removeAllObjects()
        for request in requests {
            request.task?.cancel()
            request.consumers.values.forEach { $0.resume(returning: nil) }
        }
        // Running tasks still own a slot until their completion is delivered.
    }

    private func cancelConsumer(_ consumerID: UUID, for url: URL) {
        guard var request = pending[url],
              let continuation = request.consumers.removeValue(forKey: consumerID) else { return }
        if request.consumers.isEmpty {
            pending[url] = nil
            queued.removeAll { $0 == url }
            request.task?.cancel()
        } else {
            pending[url] = request
        }
        continuation.resume(returning: nil)
    }

    private func startQueuedRequests() {
        while activeRequestCount < maximumConcurrentRequests, !queued.isEmpty {
            let url = queued.removeFirst()
            guard let request = pending[url], request.task == nil else { continue }
            let requestID = request.id
            activeRequestCount += 1
            pending[url]?.task = Task { @MainActor [weak self, loader] in
                let image = await loader(url)
                self?.finish(url, requestID: requestID, image: Task.isCancelled ? nil : image)
            }
        }
    }

    private func finish(_ url: URL, requestID: UUID, image: UIImage?) {
        activeRequestCount -= 1
        if let request = pending[url], request.id == requestID {
            pending[url] = nil
            if let image {
                let cost = image.cgImage.map { $0.bytesPerRow * $0.height } ?? 0
                cache.setObject(image, forKey: url as NSURL, cost: cost)
            }
            request.consumers.values.forEach { $0.resume(returning: image) }
        }
        startQueuedRequests()
    }

    @concurrent
    private static func download(_ url: URL, using session: URLSession) async -> UIImage? {
        do {
            let request = URLRequest(url: url, timeoutInterval: 20)
            let (data, response) = try await session.data(for: request)
            try Task.checkCancellation()
            guard let response = response as? HTTPURLResponse,
                  200..<300 ~= response.statusCode,
                  data.count <= 12 * 1_024 * 1_024 else { return nil }
            return downsample(data)
        } catch {
            return nil
        }
    }

    nonisolated static func downsample(_ data: Data, maximumPixelSize: Int = 1_024) -> UIImage? {
        guard maximumPixelSize > 0,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: maximumPixelSize,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
              ] as CFDictionary) else { return nil }
        return UIImage(cgImage: image)
    }
}
