import PhotosUI
import SwiftUI

/// 「导入图片」 (设置 → 水印): picks a picture from Photos and keeps it as a 我的水印, which 样式 → 水印 then offers
/// with the others. Transparent PNGs work best.
struct MarkImportButton: View {
    @EnvironmentObject private var store: Store
    var label = "导入图片"
    var onImported: (SavedMark) -> Void = { _ in }
    @State private var item: PhotosPickerItem?
    @State private var working = false
    @State private var failed = false

    var body: some View {
        // `.current` hands over the original file, so a transparent PNG is not turned into a JPEG.
        PhotosPicker(selection: $item, matching: .images, preferredItemEncoding: .current) {
            HStack {
                Label(label, systemImage: "photo.badge.plus")
                if working {
                    Spacer()
                    ProgressView()
                }
            }
        }
        .disabled(working)
        .accessibilityIdentifier("mark-import")
        .onChange(of: item) { _, picked in
            guard let picked else { return }
            Task { await load(picked) }
        }
        .alert("无法读取该图片", isPresented: $failed) {
            Button("好", role: .cancel) {}
        } message: {
            Text("请确认文件未损坏且已从 iCloud 下载。")
        }
    }

    private func load(_ picked: PhotosPickerItem) async {
        working = true
        defer {
            working = false
            item = nil
        }
        guard let name = await MarkImport.load(picked) else {
            failed = true
            return
        }
        let marks = store.settings.savedMarks ?? []
        let taken = Set(marks.map(\.name))
        let title = taken.contains("图片水印") ? ((2...99).lazy.map { "图片水印 \($0)" }.first { !taken.contains($0) } ?? "图片水印") : "图片水印"
        let saved = SavedMark(name: title, mark: .image(name))
        store.settings.savedMarks = [saved] + marks
        onImported(saved)
    }
}
