import ImageIO
import SwiftUI

/// Reviewed programs must use the same request path for images and data.
/// Wait for an explicit tap so mounting a gallery doesn't request every URL.
@MainActor
struct KilnRemoteImage<Content: View>: View {
    let url: URL?
    let network: KilnNetworkSession?
    @ViewBuilder let content: (AsyncImagePhase) -> Content

    @ViewBuilder var body: some View {
        if let network, network.review != nil {
            if let url {
                ReviewedImage(url: url, network: network, content: content)
                    .id(url.absoluteString)
            } else {
                content(.empty)
            }
        } else {
            AsyncImage(url: url, content: content)
        }
    }
}

@MainActor
private struct ReviewedImage<Content: View>: View {
    let url: URL
    let network: KilnNetworkSession
    let content: (AsyncImagePhase) -> Content
    @State private var phase: AsyncImagePhase = .empty
    @State private var requested = false

    var body: some View {
        Group {
            if requested || phase.image != nil {
                content(phase)
            } else {
                Button {
                    requested = true
                } label: {
                    if phase.error == nil {
                        Label("Load image", systemImage: "photo.badge.plus")
                    } else {
                        Label("Retry image", systemImage: "arrow.clockwise")
                    }
                }
                .accessibilityHint("Review the address before downloading")
            }
        }
        .task(id: requested) {
            guard requested else { return }
            phase = .empty
            do {
                let (bytes, _) = try await network.data(for: URLRequest(url: url))
                let frame = try await KilnThumbnail.decode(bytes)
                guard !Task.isCancelled, !network.stopped else { return }
                phase = .success(Image(decorative: frame, scale: 1))
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, !network.stopped else { return }
                phase = .failure(error)
                requested = false
            }
        }
        .onDisappear { requested = false }
    }

}

private enum KilnThumbnail {
    nonisolated static func decode(_ bytes: Data) async throws -> CGImage {
        try Task.checkCancellation()
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1536,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int,
              let height = info[kCGImagePropertyPixelHeight] as? Int,
              (1...16_384).contains(width), (1...16_384).contains(height),
              width * height <= 48_000_000,
              let frame = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { throw URLError(.cannotDecodeContentData) }
        return frame
    }
}
