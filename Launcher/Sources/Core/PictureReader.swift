import Foundation
import Vision

/// Reads the words in a picture, for a description that points at one ("who is fixing this").
nonisolated public protocol PictureReader: Sendable {
    /// The text in the picture, or nil when it isn't one or couldn't be read.
    func text(in file: URL) async -> String?
}

/// Vision, on this Mac: a screenshot can show anyone's messages, so neither it nor its text goes to a model.
nonisolated public struct VisionReader: PictureReader {
    public init() {}

    @concurrent public func text(in file: URL) async -> String? {
        let request = VNRecognizeTextRequest()
        // Fast reads a screenshot's words well enough in about a second. Accurate can take far longer on a busy Mac.
        request.recognitionLevel = .fast
        guard (try? VNImageRequestHandler(url: file).perform([request])) != nil else { return nil }
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    }
}
