import AVFoundation
import ImageIO
import Photos
import UniformTypeIdentifiers

/// Cleans files (no original dates, location, tags or comments) and adds them to Photos dated now,
/// so they show up at the end of the library.
enum Saver {
    static func ensureAccess() async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            throw AppError("SaveMax isn't allowed to add to Photos. Turn it on in Settings → SaveMax → Photos.")
        }
    }

    private static func temp(_ ext: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
    }

    /// Copies picture (and sound) into a fresh file without re-encoding, so quality stays exactly the same.
    static func cleanVideo(video: URL, audio: URL?) async throws -> URL {
        let comp = AVMutableComposition()
        let vAsset = AVURLAsset(url: video)
        guard let vTrack = try await vAsset.loadTracks(withMediaType: .video).first,
              let cv = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw AppError("The download has no video in it")
        }
        let vRange = try await vTrack.load(.timeRange)
        try cv.insertTimeRange(vRange, of: vTrack, at: .zero)
        cv.preferredTransform = try await vTrack.load(.preferredTransform)

        let aAsset = audio.map { AVURLAsset(url: $0) } ?? vAsset
        if let aTrack = try await aAsset.loadTracks(withMediaType: .audio).first,
           let ca = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
            let aRange = try await aTrack.load(.timeRange)
            let length = CMTimeMinimum(aRange.duration, vRange.duration)
            try ca.insertTimeRange(CMTimeRange(start: aRange.start, duration: length), of: aTrack, at: .zero)
        }

        var lastError: Error = AppError("Couldn't finish the video file")
        for type in [AVFileType.mp4, AVFileType.mov] {
            guard let export = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetPassthrough) else { continue }
            let out = temp(type == .mp4 ? "mp4" : "mov")
            export.outputURL = out
            export.outputFileType = type
            export.metadata = []
            export.shouldOptimizeForNetworkUse = true
            await export.export()
            if export.status == .completed { return out }
            if let e = export.error { lastError = e }
            try? FileManager.default.removeItem(at: out)
        }
        throw lastError
    }

    /// JPEG/PNG: metadata removed without touching the pixels. Other kinds (WebP…) become top-quality JPEG.
    static func cleanPhoto(_ url: URL) throws -> URL {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil), let type = CGImageSourceGetType(src) else {
            throw AppError("That picture couldn't be read")
        }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let orientation = props?[kCGImagePropertyOrientation]

        if [UTType.jpeg.identifier, UTType.png.identifier].contains(type as String) {
            let out = temp(UTType(type as String)?.preferredFilenameExtension ?? "jpg")
            if let dest = CGImageDestinationCreateWithURL(out as CFURL, type, 1, nil) {
                var opts: [CFString: Any] = [
                    kCGImageDestinationMetadata: CGImageMetadataCreateMutable(),
                    kCGImageDestinationMergeMetadata: false,
                    kCGImageMetadataShouldExcludeXMP: true,
                    kCGImageMetadataShouldExcludeGPS: true,
                ]
                if let o = orientation { opts[kCGImageDestinationOrientation] = o }
                if CGImageDestinationCopyImageSource(dest, src, opts as CFDictionary, nil) { return out }
            }
            try? FileManager.default.removeItem(at: out)
        }

        guard let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else { throw AppError("That picture couldn't be read") }
        let out = temp("jpg")
        guard let dest = CGImageDestinationCreateWithURL(out as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw AppError("Couldn't make the picture file")
        }
        var p: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 1.0]
        if let o = orientation { p[kCGImagePropertyOrientation] = o }
        CGImageDestinationAddImage(dest, image, p as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw AppError("Couldn't make the picture file") }
        return out
    }

    static func add(_ file: URL, isVideo: Bool, date: Date) async throws {
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            request.creationDate = date
            let options = PHAssetResourceCreationOptions()
            options.shouldMoveFile = true
            request.addResource(with: isVideo ? .video : .photo, fileURL: file, options: options)
        }
    }
}
