import ImageIO
import SwiftUI

/// Whether to ask which pictures of a post to save. Kept in the shared keychain too, for the Share button.
enum Choosing {
    private static let key = "choose-pictures"
    static var isOn: Bool {
        get { SharedKeychain.read(key) != Data("off".utf8) }
        set { SharedKeychain.write(newValue ? nil : Data("off".utf8), key) }
    }
}

/// An open question: which of these to save? The download waits for the answer.
@MainActor
final class Choice: ObservableObject {
    let previews: [Preview]
    @Published var picked: Set<Int>
    private var answer: CheckedContinuation<Set<Int>, Error>?

    init(_ previews: [Preview]) {
        self.previews = previews
        picked = Set(previews.indices)
    }

    func wait() async throws -> Set<Int> {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                if Task.isCancelled { c.resume(throwing: CancellationError()) } else { answer = c }
            }
        } onCancel: {
            Task { @MainActor in self.end(.failure(CancellationError())) }
        }
    }

    func save() { end(.success(picked)) }

    func toggle(_ n: Int) { if picked.remove(n) == nil { picked.insert(n) } }

    private func end(_ result: Result<Set<Int>, Error>) {
        answer?.resume(with: result)
        answer = nil
    }
}

struct PicturePicker: View {
    @ObservedObject var choice: Choice

    private var all: Int { choice.previews.count }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Choose what to save").font(.subheadline.weight(.semibold))
                Spacer()
                Button(choice.picked.count == all ? "Select none" : "Select all") {
                    choice.picked = choice.picked.count == all ? [] : Set(choice.previews.indices)
                }
                .font(.subheadline)
                .buttonStyle(.borderless)
            }
            Button { choice.save() } label: {
                Text(choice.picked.count == all ? "Save all \(all)" : "Save \(choice.picked.count) of \(all)").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(choice.picked.isEmpty)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 90), spacing: 8)], spacing: 8) {
                ForEach(choice.previews.indices, id: \.self) { n in
                    Button { choice.toggle(n) } label: { PictureTile(preview: choice.previews[n], isPicked: choice.picked.contains(n)) }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(choice.previews[n].isVideo ? "Video" : "Picture") \(n + 1)")
                        .accessibilityAddTraits(choice.picked.contains(n) ? .isSelected : [])
                }
            }
        }
        .padding(.vertical, 4)
    }
}

private struct PictureTile: View {
    let preview: Preview
    let isPicked: Bool
    @State private var image: CGImage?
    @State private var failed = false

    var body: some View {
        Color.clear
            .aspectRatio(3 / 4, contentMode: .fit)
            .overlay {
                if let image {
                    Image(decorative: image, scale: 1).resizable().scaledToFill()
                } else if failed {
                    Image(systemName: preview.isVideo ? "video" : "photo").foregroundStyle(.secondary)
                } else {
                    ProgressView()
                }
            }
            .background(.quaternary)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .contentShape(RoundedRectangle(cornerRadius: 8))
            .opacity(isPicked ? 1 : 0.45)
            .overlay(alignment: .bottomTrailing) {
                Image(systemName: isPicked ? "checkmark.circle.fill" : "circle")
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, isPicked ? Color.accentColor : .white)
                    .font(.title3).shadow(radius: 2).padding(5)
            }
            .overlay(alignment: .topTrailing) {
                if preview.isVideo { Image(systemName: "video.fill").font(.caption).foregroundStyle(.white).shadow(radius: 2).padding(6) }
            }
            .task {
                guard image == nil else { return }
                image = await Self.load(preview.file)
                failed = image == nil
            }
    }

    /// Loaded small, so a long post doesn't fill the memory.
    private static func load(_ file: RemoteFile?) async -> CGImage? {
        for url in file?.urls ?? [] {
            guard let saved = try? await FileDownload({ _, _ in }).run(Net.request(url, headers: file?.headers ?? [:])) else { continue }
            defer { try? FileManager.default.removeItem(at: saved) }
            let small: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                          kCGImageSourceShouldCacheImmediately: true, kCGImageSourceThumbnailMaxPixelSize: 480]
            if let source = CGImageSourceCreateWithURL(saved as CFURL, nil),
               let image = CGImageSourceCreateThumbnailAtIndex(source, 0, small as CFDictionary) { return image }
        }
        return nil
    }
}
