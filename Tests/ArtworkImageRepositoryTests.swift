import UIKit
import XCTest
@testable import NaviLyrics

private actor ArtworkLoaderProbe {
    private var requests: [URL] = []
    private var waiters: [URL: [CheckedContinuation<UIImage?, Never>]] = [:]

    func load(_ url: URL) async -> UIImage? {
        requests.append(url)
        return await withCheckedContinuation { waiters[url, default: []].append($0) }
    }

    func count() -> Int { requests.count }

    func release(_ url: URL, image: UIImage?) {
        guard var consumers = waiters[url], !consumers.isEmpty else { return }
        let consumer = consumers.removeFirst()
        waiters[url] = consumers.isEmpty ? nil : consumers
        consumer.resume(returning: image)
    }

    func releaseAll() {
        let continuations = waiters.values.flatMap { $0 }
        waiters = [:]
        continuations.forEach { $0.resume(returning: nil) }
    }
}

final class ArtworkImageRepositoryTests: XCTestCase {
    @MainActor
    func testSharedConsumersAndCacheUseOneRequest() async throws {
        let probe = ArtworkLoaderProbe()
        let repository = ArtworkImageRepository(loader: { await probe.load($0) })
        defer { repository.removeAll(); Task { await probe.releaseAll() } }
        let url = URL(string: "https://music.example/cover")!
        let first = Task { await repository.image(for: url) }
        let second = Task { await repository.image(for: url) }
        try await waitForRequests(1, probe: probe)
        let image = makeImage(.red)
        await probe.release(url, image: image)
        let firstImage = await first.value
        let secondImage = await second.value
        XCTAssertTrue(firstImage === image)
        XCTAssertTrue(secondImage === image)
        let cached = await repository.image(for: url)
        XCTAssertTrue(cached === image)
        let requests = await probe.count()
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(repository.activeRequestCount, 0)
        XCTAssertEqual(repository.pendingRequestCount, 0)
    }

    @MainActor
    func testCancellingOneConsumerKeepsOtherConsumerAlive() async throws {
        let probe = ArtworkLoaderProbe()
        let repository = ArtworkImageRepository(loader: { await probe.load($0) })
        defer { repository.removeAll(); Task { await probe.releaseAll() } }
        let url = URL(string: "https://music.example/shared")!
        let first = Task { await repository.image(for: url) }
        let second = Task { await repository.image(for: url) }
        try await waitForRequests(1, probe: probe)
        // Let both consumers register before cancelling either one.
        for _ in 0..<10 { await Task.yield() }
        first.cancel()
        let cancelledImage = await first.value
        XCTAssertNil(cancelledImage)
        XCTAssertEqual(repository.pendingRequestCount, 1)
        let image = makeImage(.blue)
        await probe.release(url, image: image)
        let remainingImage = await second.value
        XCTAssertTrue(remainingImage === image)
    }

    @MainActor
    func testLastConsumerCancellationCannotCacheStaleResponseOrClearNewRequest() async throws {
        let probe = ArtworkLoaderProbe()
        let repository = ArtworkImageRepository(maximumConcurrentRequests: 1, loader: { await probe.load($0) })
        defer { repository.removeAll(); Task { await probe.releaseAll() } }
        let url = URL(string: "https://music.example/reused")!
        let old = Task { await repository.image(for: url) }
        try await waitForRequests(1, probe: probe)
        old.cancel()
        let cancelledImage = await old.value
        XCTAssertNil(cancelledImage)
        XCTAssertEqual(repository.pendingRequestCount, 0)
        let fresh = Task { await repository.image(for: url) }
        for _ in 0..<10 { await Task.yield() }
        await probe.release(url, image: makeImage(.red))
        try await waitForRequests(2, probe: probe)
        XCTAssertNil(repository.cachedImage(for: url))
        let image = makeImage(.green)
        await probe.release(url, image: image)
        let freshImage = await fresh.value
        XCTAssertTrue(freshImage === image)
        XCTAssertTrue(repository.cachedImage(for: url) === image)
    }

    @MainActor
    func testConcurrencyIsBoundedAndCancelledQueuedRequestNeverStarts() async throws {
        let probe = ArtworkLoaderProbe()
        let repository = ArtworkImageRepository(loader: { await probe.load($0) })
        defer { repository.removeAll(); Task { await probe.releaseAll() } }
        let urls = (0..<8).map { URL(string: "https://music.example/cover/\($0)")! }
        var tasks: [Task<UIImage?, Never>] = []
        // Register in order so the cancelled URL is deterministically queued.
        for (index, url) in urls.enumerated() {
            tasks.append(Task { await repository.image(for: url) })
            for _ in 0..<10_000 where repository.pendingRequestCount != index + 1 { await Task.yield() }
        }
        try await waitForRequests(4, probe: probe)
        XCTAssertEqual(repository.activeRequestCount, 4)
        tasks[6].cancel()
        let cancelledImage = await tasks[6].value
        XCTAssertNil(cancelledImage)
        for url in urls.prefix(4) { await probe.release(url, image: nil) }
        try await waitForRequests(7, probe: probe)
        XCTAssertLessThanOrEqual(repository.activeRequestCount, 4)
        await probe.releaseAll()
        for task in tasks { _ = await task.value }
        let requests = await probe.count()
        XCTAssertEqual(requests, 7)
        XCTAssertEqual(repository.activeRequestCount, 0)
    }

    @MainActor
    func testRemoveAllCancelsConsumersAndPreventsLateCacheWrites() async throws {
        let probe = ArtworkLoaderProbe()
        let repository = ArtworkImageRepository(loader: { await probe.load($0) })
        defer { repository.removeAll(); Task { await probe.releaseAll() } }
        let url = URL(string: "https://music.example/logout")!
        let task = Task { await repository.image(for: url) }
        try await waitForRequests(1, probe: probe)
        repository.removeAll()
        let result = await task.value
        XCTAssertNil(result)
        XCTAssertEqual(repository.pendingRequestCount, 0)
        await probe.release(url, image: makeImage(.red))
        for _ in 0..<10_000 where repository.activeRequestCount != 0 { await Task.yield() }
        XCTAssertNil(repository.cachedImage(for: url))
        XCTAssertEqual(repository.activeRequestCount, 0)
    }

    @MainActor
    func testLargeArtworkIsDownsampledAndInvalidDataIsRejected() throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let original = UIGraphicsImageRenderer(size: CGSize(width: 2_400, height: 1_200), format: format).image {
            UIColor.red.setFill()
            $0.fill(CGRect(x: 0, y: 0, width: 2_400, height: 1_200))
        }
        let data = try XCTUnwrap(original.jpegData(compressionQuality: 0.8))
        let thumbnail = try XCTUnwrap(ArtworkImageRepository.downsample(data, maximumPixelSize: 600))
        XCTAssertEqual(thumbnail.cgImage?.width, 600)
        XCTAssertEqual(thumbnail.cgImage?.height, 300)
        XCTAssertNil(ArtworkImageRepository.downsample(Data("invalid".utf8)))
    }

    @MainActor private func waitForRequests(_ expected: Int, probe: ArtworkLoaderProbe) async throws {
        for _ in 0..<10_000 {
            if await probe.count() == expected { return }
            await Task.yield()
        }
        XCTFail("Expected \(expected) artwork requests to start")
        throw URLError(.timedOut)
    }

    @MainActor private func makeImage(_ color: UIColor) -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image {
            color.setFill()
            $0.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
    }
}
