import SwiftUI

struct BulkView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var bulk: BulkModel
    @EnvironmentObject var accounts: Accounts
    @FocusState private var typing: UUID?

    private var hasProfiles: Bool { BulkInput.hasProfiles(bulk.platform) }

    private func text(_ line: BulkModel.Line) -> Binding<String> {
        Binding(get: { bulk.fields.first { $0.id == line.id }?.text ?? "" }, set: { bulk.setText($0, of: line.id) })
    }

    private func isWrong(_ line: BulkModel.Line) -> Bool {
        typing != line.id && !line.isEmpty && !BulkInput.parse(line.text, bulk.platform).unknown.isEmpty
    }

    private func addField() {
        let id = bulk.addField()
        DispatchQueue.main.async { typing = id }   // the field has to be on the screen first
    }

    var body: some View {
        let entries = bulk.input.entries
        NavigationStack {
            List {
                Section {
                    Picker("Site", selection: $bulk.platform) {
                        Text("YouTube").tag(Platform.youtube)
                        Text("TikTok").tag(Platform.tiktok)
                        Text("Instagram").tag(Platform.instagram)
                        Text("X").tag(Platform.twitter)
                    }
                    .pickerStyle(.segmented)
                }

                Section {
                    ForEach(bulk.fields) { line in
                        HStack {
                            TextField(hasProfiles ? "Username, profile link or post link" : "Link", text: text(line))
                                .autocorrectionDisabled()
                                .textInputAutocapitalization(.never)
                                .keyboardType(hasProfiles ? .asciiCapable : .URL)
                                .submitLabel(.next)
                                .focused($typing, equals: line.id)
                                .onSubmit(addField)
                                .foregroundStyle(isWrong(line) ? .red : .primary)
                            if !line.isEmpty {
                                Button { bulk.remove(line.id) } label: { Image(systemName: "xmark.circle.fill") }
                                    .buttonStyle(.borderless)
                                    .foregroundStyle(.secondary)
                                    .accessibilityLabel("Remove")
                            }
                        }
                    }
                    HStack {
                        Button(action: addField) { Label("Add", systemImage: "plus") }
                            .buttonStyle(.borderless)
                        Spacer()
                        PasteButton(payloadType: String.self) { strings in
                            Task { @MainActor in
                                for s in strings { bulk.add(s) }
                            }
                        }
                        .buttonBorderShape(.capsule)
                    }
                } footer: {
                    if bulk.fields.contains(where: isWrong) {
                        Text("The red ones aren't \(hasProfiles ? "profiles or posts" : "video or post links") of \(bulk.platform.rawValue), so they're skipped.")
                    }
                }

                Section {
                    if hasProfiles {
                        Picker("From each profile", selection: $bulk.limit) {
                            ForEach(BulkModel.Limit.allCases) { Text($0.label).tag($0) }
                        }
                    }
                    Picker("Quality", selection: $model.quality) {
                        ForEach(Quality.allCases) { Text($0.label).tag($0) }
                    }
                    if WebLogin.of(bulk.platform) != nil && !accounts.signedIn.contains(bulk.platform) {
                        SignInButton(platform: bulk.platform)
                    }
                } footer: {
                    if WebLogin.of(bulk.platform) != nil && !accounts.signedIn.contains(bulk.platform) {
                        Text("Only needed for private accounts you follow.")
                    }
                }

                Section {
                    if bulk.isRunning {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(bulk.status ?? "").font(.subheadline)
                            if let p = bulk.progress { ProgressView(value: p) } else { ProgressView() }
                            Text("Keep SaveMax open until it's done.").font(.caption).foregroundStyle(.secondary)
                        }
                        Button("Stop", role: .destructive) { bulk.stop() }
                    } else {
                        Button {
                            typing = nil
                            bulk.saveAll(model.quality)
                        } label: {
                            Label(saveLabel(entries), systemImage: "square.and.arrow.down.on.square")
                                .frame(maxWidth: .infinity)
                        }
                        .disabled(entries.isEmpty)
                    }
                }

                if !bulk.items.isEmpty || !bulk.notes.isEmpty {
                    Section {
                        ForEach(bulk.notes, id: \.self) { Text($0).font(.footnote).foregroundStyle(.secondary) }
                        if !bulk.isRunning && bulk.done < bulk.items.count {
                            Button("Try the other \(bulk.items.count - bulk.done) again") { bulk.retryFailed(model.quality) }
                        }
                        ForEach(bulk.items) { BulkRow(item: $0) }
                    } header: {
                        Text("\(bulk.done) of \(bulk.items.count) saved" + (bulk.failed > 0 ? ", \(bulk.failed) failed" : ""))
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("Bulk download")
        }
    }

    private func saveLabel(_ entries: [BulkInput.Entry]) -> String {
        let profiles = entries.filter { if case .profile = $0 { return true } else { return false } }.count
        let posts = entries.count - profiles
        var parts: [String] = []
        if profiles > 0 { parts.append(profiles == 1 ? "1 profile" : "\(profiles) profiles") }
        if posts > 0 { parts.append(posts == 1 ? "1 post" : "\(posts) posts") }
        return parts.isEmpty ? "Save all" : "Save " + parts.joined(separator: " and ")
    }
}

private struct BulkRow: View {
    let item: BulkModel.Item

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            switch item.state {
            case .waiting: Image(systemName: "clock").foregroundStyle(.secondary)
            case .working: ProgressView().controlSize(.small)
            case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            case .failed: Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(item.link.absoluteString).font(.caption).lineLimit(1).truncationMode(.middle)
                Text(item.detail).font(.caption2).foregroundStyle(item.state == .failed ? .red : .secondary)
                if let method = item.method { Text(method).font(.caption2).foregroundStyle(.secondary) }
            }
        }
    }
}
