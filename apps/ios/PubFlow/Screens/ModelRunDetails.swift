import SwiftUI
import UIKit

struct ModelRunDetails: View {
    let job: String
    let platform: String
    @State private var open = false
    @State private var zoomed: ZoomedStep?

    private struct Step: Identifiable {
        let id: URL
        let text: String
        let photo: UIImage?
    }

    private struct ZoomedStep: Identifiable {
        let id = UUID()
        let image: UIImage
        let text: String
    }

    private var steps: [Step] {
        guard job.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }), ["xhs", "mo"].contains(platform) else { return [] }
        let dir = RunRecord.documents.appending(path: "publisher-runs").appending(path: job)
            .appending(path: platform).appending(path: "model")
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.lastPathComponent.hasSuffix("-reason.txt") }.sorted { $0.path < $1.path }.suffix(3).map { step in
            let photo = step.deletingLastPathComponent().appendingPathComponent(String(step.lastPathComponent.prefix(2)) + ".jpg")
            return Step(id: step, text: (try? String(contentsOf: step, encoding: .utf8)) ?? "", photo: UIImage(contentsOfFile: photo.path))
        }
    }

    var body: some View {
        let steps = steps
        if !steps.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Button {
                    withAnimation(.snappy) { open.toggle() }
                } label: {
                    HStack(spacing: 4) {
                        Text("查看最近 \(steps.count) 步经过")
                        Image(systemName: "chevron.down").font(.caption.weight(.semibold))
                            .rotationEffect(.degrees(open ? 180 : 0))
                    }
                    .font(.footnote)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("model-steps-toggle")
                if open {
                    ForEach(steps) { step in
                        HStack(alignment: .top, spacing: 10) {
                            if let image = step.photo {
                                Button {
                                    zoomed = ZoomedStep(image: image, text: step.text)
                                } label: {
                                    Image(uiImage: image).resizable().scaledToFill().frame(width: 48, height: 64)
                                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("放大截图")
                            }
                            Text(step.text).font(.footnote).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            .fullScreenCover(item: $zoomed) { z in
                ZStack(alignment: .topLeading) {
                    Color.black.ignoresSafeArea()
                    VStack(spacing: 12) {
                        Image(uiImage: z.image).resizable().scaledToFit()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        Text(z.text).font(.footnote).foregroundStyle(.white.opacity(0.7))
                            .padding(.horizontal, 20)
                    }
                    .padding(.vertical, 56)
                    Button {
                        zoomed = nil
                    } label: {
                        Image(systemName: "xmark").font(.headline).frame(width: 44, height: 44)
                    }
                    .glassButton()
                    .padding(16)
                    .accessibilityLabel("关闭")
                }
                .onTapGesture { zoomed = nil }
            }
        }
    }
}
