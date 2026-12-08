import SwiftUI
import PhotosUI
import CoreTransferable
import UniformTypeIdentifiers
import VoiceStudioKit

extension AppModel {
    func batviaText(_ turkish: String, _ english: String) -> String {
        language.lowercased().hasPrefix("tr") ? turkish : english
    }
    func batviaLanguageName(_ code: String?, fallback: String) -> String {
        guard let code else { return fallback }
        return Locale(identifier: language.isEmpty ? Locale.current.identifier : language)
            .localizedString(forLanguageCode: code)?.capitalized ?? fallback
    }
}

/// Import through Apple's private photo picker. Copy the ephemeral received URL
/// to an app-owned file; never load the entire movie as Data.
struct BatviaGalleryMovie: Transferable, Sendable {
    let url: URL
    let name: String
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { received in
            let fm = FileManager.default
            let folder = fm.temporaryDirectory.appendingPathComponent("BatviaGallery", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let original = received.file.lastPathComponent
            let name = received.file.pathExtension.isEmpty ? original + ".mov" : original
            let destination = folder.appendingPathComponent(name)
            do { try fm.copyItem(at: received.file, to: destination) }
            catch { try? fm.removeItem(at: folder); throw error }
            return Self(url: destination, name: name)
        }
    }
}

private struct BatviaMediaSource: ViewModifier {
    @Environment(AppModel.self) private var model
    @Binding var presented: Bool
    @Binding var loading: Bool
    let multiple: Bool
    let openFiles: () -> Void
    let picked: ([SelectedMedia]) -> Void
    @State private var photos = false
    @State private var items: [PhotosPickerItem] = []
    func body(content: Content) -> some View {
        content
            .confirmationDialog(model.batviaText("Medya seç", "Choose media"), isPresented: $presented, titleVisibility: .visible) {
                Button(model.batviaText("Galeriden video seç", "Choose video from Photos"), systemImage: "photo.on.rectangle") { photos = true }
                Button(model.batviaText("Dosyalardan seç", "Choose from Files"), systemImage: "folder") { openFiles() }
                Button(model.t("common.cancel"), role: .cancel) {}
            }
            .photosPicker(isPresented: $photos, selection: $items, maxSelectionCount: multiple ? 20 : 1,
                          matching: .videos, preferredItemEncoding: .current)
            .onChange(of: items) { _, selected in
                guard !selected.isEmpty, !loading else { return }
                loading = true
                Task { @MainActor in
                    defer { items = []; loading = false }
                    var result: [SelectedMedia] = []
                    var failed = false
                    for item in selected {
                        do {
                            guard let movie = try await item.loadTransferable(type: BatviaGalleryMovie.self) else {
                                failed = true; continue
                            }
                            result.append(SelectedMedia(url: movie.url, name: movie.name))
                        } catch { failed = true }
                    }
                    if !result.isEmpty { picked(result) }
                    if failed { model.error = ClientError("mobile.simple.media_failed") }
                }
            }
    }
}
extension View {
    func batviaMediaSource(presented: Binding<Bool>, loading: Binding<Bool>, multiple: Bool = false,
                           openFiles: @escaping () -> Void, picked: @escaping ([SelectedMedia]) -> Void) -> some View {
        modifier(BatviaMediaSource(presented: presented, loading: loading, multiple: multiple, openFiles: openFiles, picked: picked))
    }
}
