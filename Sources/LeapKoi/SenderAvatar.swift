import AppKit
import ImageIO
import SwiftUI

private final class BoundedAvatarLoader: NSObject, URLSessionDataDelegate {
    private let lock = NSLock()
    private var buffers: [Int: Data] = [:]
    private var continuations: [Int: CheckedContinuation<Data?, Never>] = [:]
    private var hosts: [Int: String] = [:]
    private let byteLimit: Int

    init(byteLimit: Int) {
        self.byteLimit = byteLimit
    }

    func fetch(url: URL, gitlabHost: String, session: URLSession) async -> Data? {
        await withCheckedContinuation { continuation in
            var request = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 10)
            request.httpShouldHandleCookies = false
            let task = session.dataTask(with: request)
            lock.withLock {
                buffers[task.taskIdentifier] = Data()
                continuations[task.taskIdentifier] = continuation
                hosts[task.taskIdentifier] = gitlabHost
            }
            task.resume()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        let host = lock.withLock { hosts[task.taskIdentifier] ?? "" }
        if let destination = request.url,
           AvatarImageCache.isAllowed(destination, gitlabHost: host) {
            completionHandler(request)
        } else {
            completionHandler(nil)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse,
              http.statusCode == 200,
              http.expectedContentLength <= Int64(byteLimit) || http.expectedContentLength < 0 else {
            completionHandler(.cancel)
            return
        }
        if http.expectedContentLength > 0 {
            lock.withLock {
                buffers[dataTask.taskIdentifier]?.reserveCapacity(min(byteLimit, Int(http.expectedContentLength)))
            }
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        var exceeded = false
        lock.withLock {
            let id = dataTask.taskIdentifier
            guard var current = buffers[id] else { return }
            if current.count + data.count > byteLimit {
                buffers[id] = nil
                exceeded = true
            } else {
                current.append(data)
                buffers[id] = current
            }
        }
        if exceeded {
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let (continuation, payload): (CheckedContinuation<Data?, Never>?, Data?) = lock.withLock {
            let id = task.taskIdentifier
            hosts.removeValue(forKey: id)
            let cont = continuations.removeValue(forKey: id)
            let data = buffers.removeValue(forKey: id)
            return (cont, error == nil ? data : nil)
        }
        continuation?.resume(returning: payload)
    }
}

@MainActor
final class AvatarImageCache {
    static let shared = AvatarImageCache()
    nonisolated static let allowedHostSuffixes = ["dingtalk.com", "alicdn.com"]
    static let maximumBytes = 2 * 1024 * 1024
    static let failureTTL: TimeInterval = 60
    private let images = NSCache<NSURL, NSImage>()
    private var failedUntil: [URL: Date] = [:]
    private var requests: [URL: Task<NSImage?, Never>] = [:]
    private let session: URLSession
    private let loader: BoundedAvatarLoader?
    private let ownsSession: Bool

    init(session: URLSession? = nil) {
        if let session {
            self.session = session
            self.loader = nil
            self.ownsSession = false
        } else {
            let delegate = BoundedAvatarLoader(byteLimit: Self.maximumBytes)
            let configuration = URLSessionConfiguration.default
            configuration.requestCachePolicy = .returnCacheDataElseLoad
            self.loader = delegate
            self.session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
            self.ownsSession = true
        }
        images.countLimit = 256
        images.totalCostLimit = 16 * 1024 * 1024
    }

    deinit {
        if ownsSession {
            session.invalidateAndCancel()
        }
    }

    nonisolated static func isAllowed(_ url: URL, gitlabHost: String = "") -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              url.user == nil, url.password == nil,
              url.port == nil || url.port == 443 else { return false }
        if allowedHostSuffixes.contains(where: { host == $0 || host.hasSuffix("." + $0) }) {
            return true
        }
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
        if let expiry = failedUntil[url], expiry > Date() { return nil }
        if let pending = requests[url] { return await pending.value }
        let session = self.session
        let loader = self.loader
        let byteLimit = Self.maximumBytes
        let pending = Task.detached(priority: .utility) { () -> NSImage? in
            let data: Data?
            if let loader {
                data = await loader.fetch(url: url, gitlabHost: gitlabHost, session: session)
            } else {
                // Injected test URLSession path (e.g. URLProtocol mocks).
                do {
                    let request = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 10)
                    let (body, response) = try await session.data(for: request)
                    guard let http = response as? HTTPURLResponse,
                          http.statusCode == 200,
                          body.count <= byteLimit else { return nil }
                    data = body
                } catch { return nil }
            }
            guard let data, !data.isEmpty, let bitmap = Self.thumbnail(from: data) else { return nil }
            return NSImage(
                cgImage: bitmap,
                size: NSSize(width: bitmap.width, height: bitmap.height)
            )
        }
        requests[url] = pending
        let image = await pending.value
        requests[url] = nil
        if let image {
            failedUntil.removeValue(forKey: url)
            images.setObject(image, forKey: url as NSURL, cost: 128 * 128 * 4)
        } else {
            if failedUntil.count > 256 { failedUntil.removeAll() }
            failedUntil[url] = Date().addingTimeInterval(Self.failureTTL)
        }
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
