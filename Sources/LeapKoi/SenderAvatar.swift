import AppKit
import ImageIO
import SwiftUI

private final class AvatarRedirectGuard: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        // Avatars are static resources. A redirect can only move the request
        // to a host outside the allowlist, so stop at the original response.
        completionHandler(nil)
    }
}

@MainActor
final class AvatarImageCache {
    static let shared = AvatarImageCache()
    static let allowedHostSuffixes = ["dingtalk.com", "alicdn.com"]
    static let maximumBytes = 2 * 1024 * 1024
    private let images = NSCache<NSURL, NSImage>()
    private var requests: [URL: Task<NSImage?, Never>] = [:]
    private let session: URLSession

    init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let configuration = URLSessionConfiguration.default
            configuration.requestCachePolicy = .returnCacheDataElseLoad
            self.session = URLSession(configuration: configuration,
                                      delegate: AvatarRedirectGuard(),
                                      delegateQueue: nil)
        }
        images.countLimit = 256
        images.totalCostLimit = 16 * 1024 * 1024
    }

    static func isAllowed(_ url: URL, gitlabHost: String = "") -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              url.user == nil, url.password == nil,
              url.port == nil || url.port == 443 else { return false }
        if allowedHostSuffixes.contains(where: { host == $0 || host.hasSuffix("." + $0) }) {
            return true
        }
        // GitLab avatars are either uploaded to the configured GitLab host or
        // served by Gravatar. Both are only allowed when the engine produced
        // the URL through that host; the host itself is user-configured.
        let trusted = gitlabHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trusted.isEmpty else { return false }
        return host == trusted || host == "gravatar.com" || host.hasSuffix(".gravatar.com")
    }

    private nonisolated static func thumbnail(from data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 128
        ] as CFDictionary)
    }

    func image(for url: URL, gitlabHost: String = "") async -> NSImage? {
        guard Self.isAllowed(url, gitlabHost: gitlabHost) else { return nil }
        if let image = images.object(forKey: url as NSURL) { return image }
        if let pending = requests[url] { return await pending.value }
        let session = self.session
        let byteLimit = Self.maximumBytes
        let pending = Task.detached(priority: .utility) { () -> NSImage? in
            do {
                let request = URLRequest(url: url, cachePolicy: .useProtocolCachePolicy, timeoutInterval: 10)
                let (bytes, response) = try await session.bytes(for: request)
                guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                      http.expectedContentLength <= Int64(byteLimit) || http.expectedContentLength < 0 else {
                    return nil
                }
                // Collect in bounded chunks: the previous data(for:) buffered
                // the whole body before the size check, so one oversized
                // response could balloon memory on every avatar load.
                var data = Data()
                if http.expectedContentLength > 0 {
                    data.reserveCapacity(min(byteLimit, Int(http.expectedContentLength)))
                }
                for try await byte in bytes {
                    data.append(byte)
                    if data.count > byteLimit { return nil }
                }
                guard let bitmap = Self.thumbnail(from: data) else { return nil }
                return NSImage(
                    cgImage: bitmap,
                    size: NSSize(width: bitmap.width, height: bitmap.height)
                )
            } catch { return nil }
        }
        requests[url] = pending
        let image = await pending.value
        requests[url] = nil
        if let image { images.setObject(image, forKey: url as NSURL, cost: 128 * 128 * 4) }
        return image
    }
}

struct SenderAvatar: View {
    let name: String
    let url: String
    var size: CGFloat = 32
    var gitlabHost: String = ""
    var circular = false
    @State private var image: NSImage?
    @State private var loadedURL = ""

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * (circular ? 0.5 : 0.3), style: .continuous)
        ZStack {
            if loadedURL == url, let image {
                Image(nsImage: image).resizable().scaledToFill()
            } else {
                Text(String(name.prefix(1))).font(Koi.sans(size * 0.42, weight: .medium))
                    .foregroundStyle(Koi.ink2)
            }
        }
        .frame(width: size, height: size)
        .background(Koi.paper2)
        .clipShape(shape)
        .overlay(shape.strokeBorder(Koi.line, lineWidth: 0.6))
        .accessibilityHidden(true)
        .task(id: "\(url)|\(gitlabHost)") {
            guard let target = URL(string: url), AvatarImageCache.isAllowed(target, gitlabHost: gitlabHost) else {
                image = nil; loadedURL = url; return
            }
            let result = await AvatarImageCache.shared.image(for: target, gitlabHost: gitlabHost)
            guard !Task.isCancelled else { return }
            image = result; loadedURL = url
        }
    }
}
