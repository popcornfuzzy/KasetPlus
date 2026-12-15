import CoreGraphics
import Foundation
import ImageIO

/// The frames and timing of an animated image (GIF, APNG or animated WebP).
///
/// AppKit's built-in image animation does not play animated WebP, which is the form YouTube sends
/// GIF comments in. ImageIO decodes every frame, and `AnimatedImagePlayer` shows them in turn.
struct AnimatedImage {
    struct Frame {
        let image: CGImage
        let duration: TimeInterval
    }

    let frames: [Frame]

    /// Decodes every frame in `data`.
    static func decode(_ data: Data) -> AnimatedImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return nil
        }
        let count = CGImageSourceGetCount(source)
        guard count > 0 else { return nil }

        var frames: [Frame] = []
        frames.reserveCapacity(count)
        for index in 0..<count {
            guard let image = CGImageSourceCreateImageAtIndex(source, index, nil) else { continue }
            let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [String: Any]
            frames.append(Frame(image: image, duration: Self.duration(from: properties)))
        }
        guard !frames.isEmpty else { return nil }
        return AnimatedImage(frames: frames)
    }

    /// The delay of a frame in seconds, from the GIF, APNG or WebP property dictionary.
    private static func duration(from properties: [String: Any]?) -> TimeInterval {
        guard let properties else { return Self.defaultFrameDuration }
        var duration: TimeInterval?
        for value in properties.values {
            guard let dictionary = value as? [String: Any] else { continue }
            if let unclamped = dictionary["UnclampedDelayTime"] as? Double, unclamped > 0 {
                duration = unclamped
                break
            }
            if let clamped = dictionary["DelayTime"] as? Double, clamped > 0 {
                duration = clamped
            }
        }
        return max(duration ?? Self.defaultFrameDuration, Self.minimumFrameDuration)
    }

    private static let defaultFrameDuration: TimeInterval = 0.1
    /// Keeps a zero or tiny delay from spinning the animation loop.
    private static let minimumFrameDuration: TimeInterval = 0.02
}

/// Shows an `AnimatedImage`'s frames one at a time on the main actor.
@MainActor
final class AnimatedImagePlayer {
    private let onFrame: @MainActor (CGImage) -> Void
    private var frames: [AnimatedImage.Frame] = []
    private var task: Task<Void, Never>?

    init(onFrame: @escaping @MainActor (CGImage) -> Void) {
        self.onFrame = onFrame
    }

    /// Shows the first frame at once, then the rest after each frame's delay, until `stop()`.
    func play(_ image: AnimatedImage) {
        self.stop()
        self.frames = image.frames
        guard let first = self.frames.first else { return }
        self.onFrame(first.image)
        guard self.frames.count > 1 else { return }

        self.task = Task { [weak self] in
            var index = 0
            while !Task.isCancelled {
                guard let self else { return }
                let duration = self.frames[index].duration
                do {
                    try await Task.sleep(for: .seconds(duration))
                } catch {
                    return
                }
                guard !Task.isCancelled, !self.frames.isEmpty else { return }
                index = (index + 1) % self.frames.count
                self.onFrame(self.frames[index].image)
            }
        }
    }

    /// Stops the playback and releases the frames. The current frame stays on screen.
    func stop() {
        self.task?.cancel()
        self.task = nil
        self.frames = []
    }
}
