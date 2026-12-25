import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// 全屏图片查看器弹出载体（Identifiable，可直接绑定 `.fullScreenCover(item:)` / `.sheet(item:)`）。
struct ImageLightboxItem: Identifiable, Hashable {
    let id = UUID()
    let urls: [URL]
    let initialIndex: Int

    init(urls: [URL], initialIndex: Int = 0) {
        self.urls = urls
        self.initialIndex = min(max(initialIndex, 0), max(urls.count - 1, 0))
    }
}

/// 100% 原生全屏图片缩放查看器：支持双指捏合缩放、双击放大、多图左右翻页与一键保存到相册。
struct ImageLightboxView: View {
    let item: ImageLightboxItem
    @Environment(\.dismiss) private var dismiss
    @State private var currentIndex: Int
    @State private var saveToast: String?
    @State private var isSaving = false
    @State private var dismissDragOffset: CGFloat = 0

    init(item: ImageLightboxItem) {
        self.item = item
        _currentIndex = State(initialValue: item.initialIndex)
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            #if os(iOS)
            TabView(selection: $currentIndex) {
                ForEach(Array(item.urls.enumerated()), id: \.offset) { idx, url in
                    ZoomableRemoteImage(url: url)
                        .tag(idx)
                        .ignoresSafeArea()
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .offset(y: dismissDragOffset)
            .simultaneousGesture(
                DragGesture(minimumDistance: 24)
                    .onChanged { value in
                        guard value.translation.height > 0,
                              abs(value.translation.height) > abs(value.translation.width) * 1.4 else { return }
                        dismissDragOffset = value.translation.height
                    }
                    .onEnded { value in
                        if dismissDragOffset > 120 || value.predictedEndTranslation.height > 260 {
                            dismiss()
                        } else {
                            withAnimation(.snappy(duration: 0.22)) {
                                dismissDragOffset = 0
                            }
                        }
                    }
            )
            .ignoresSafeArea()
            #else
            if item.urls.indices.contains(currentIndex) {
                MacLightboxCanvas(url: item.urls[currentIndex])
            }
            #endif

            // 顶部液态玻璃操作栏：关闭 / 页码 / 保存到相册
            VStack {
                HStack(spacing: 12) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 38, height: 38)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityLabel("关闭图片查看器")

                    Spacer()

                    if item.urls.count > 1 {
                        Text("\(currentIndex + 1) / \(item.urls.count)")
                            .font(.caption.weight(.semibold))
                            .monospacedDigit()
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(.ultraThinMaterial, in: Capsule(style: .continuous))
                    }

                    Spacer()

                    Button {
                        Task { await saveCurrentImage() }
                    } label: {
                        Group {
                            if isSaving {
                                ProgressView().tint(.white).controlSize(.small)
                            } else {
                                Image(systemName: "square.and.arrow.down")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(.white)
                            }
                        }
                        .frame(width: 38, height: 38)
                        .background(.ultraThinMaterial, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isSaving)
                    .accessibilityLabel("保存图片到相册")
                }
                .padding(.horizontal, 18)
                .padding(.top, 14)

                Spacer()

                #if os(macOS)
                if item.urls.count > 1 {
                    HStack(spacing: 18) {
                        Button {
                            currentIndex = max(0, currentIndex - 1)
                        } label: {
                            Image(systemName: "chevron.left")
                                .font(.headline)
                                .foregroundStyle(.white)
                                .frame(width: 36, height: 36)
                                .background(.ultraThinMaterial, in: Circle())
                        }
                        .buttonStyle(.plain)
                        .keyboardShortcut(.leftArrow, modifiers: [])
                        .disabled(currentIndex == 0)

                        Button {
                            currentIndex = min(item.urls.count - 1, currentIndex + 1)
                        } label: {
                            Image(systemName: "chevron.right")
                                .font(.headline)
                                .foregroundStyle(.white)
                                .frame(width: 36, height: 36)
                                .background(.ultraThinMaterial, in: Circle())
                        }
                        .buttonStyle(.plain)
                        .keyboardShortcut(.rightArrow, modifiers: [])
                        .disabled(currentIndex >= item.urls.count - 1)
                    }
                    .padding(.bottom, 20)
                }
                #endif
            }

            if let saveToast {
                Text(saveToast)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)
                    .background(.ultraThinMaterial, in: Capsule(style: .continuous))
                    .transition(.opacity.combined(with: .scale(scale: 0.94)))
                    .allowsHitTesting(false)
            }
        }
        .environment(\.colorScheme, .dark)
        #if os(macOS)
        .frame(minWidth: 720, minHeight: 540)
        #endif
    }

    private func saveCurrentImage() async {
        guard item.urls.indices.contains(currentIndex), !isSaving else { return }
        isSaving = true
        defer { isSaving = false }
        let url = item.urls[currentIndex]
        guard let image = await BiliImages.loadImage(url: url, maxPixelSize: 2400) else {
            showToast("图片加载失败")
            return
        }
        #if os(iOS)
        let ok = await PhotoSaver.save(image)
        showToast(ok ? "已保存到相册" : "保存失败，请检查相册权限")
        if ok {
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        }
        #else
        let panel = NSSavePanel()
        let stem = url.deletingPathExtension().lastPathComponent
        panel.nameFieldStringValue = "\(stem.isEmpty ? "bilibili_image" : stem).jpg"
        panel.begin { response in
            guard response == .OK, let dest = panel.url,
                  let tiff = image.tiffRepresentation,
                  let rep = NSBitmapImageRep(data: tiff),
                  let data = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.92]) else {
                return
            }
            Task { @MainActor in
                do {
                    try data.write(to: dest)
                    showToast("已保存图片")
                } catch {
                    showToast("保存失败")
                }
            }
        }
        #endif
    }

    private func showToast(_ text: String) {
        withAnimation(.easeOut(duration: 0.16)) {
            saveToast = text
        }
        Task {
            try? await Task.sleep(for: .milliseconds(1400))
            withAnimation(.easeInOut(duration: 0.2)) {
                saveToast = nil
            }
        }
    }
}

#if os(iOS)
private final class PhotoSaver: NSObject {
    private var continuation: CheckedContinuation<Bool, Never>?
    private static var activeSavers: [PhotoSaver] = []

    @MainActor
    static func save(_ image: UIImage) async -> Bool {
        await withCheckedContinuation { cont in
            let saver = PhotoSaver()
            saver.continuation = cont
            activeSavers.append(saver)
            UIImageWriteToSavedPhotosAlbum(image, saver, #selector(done(_:didFinishSavingWithError:contextInfo:)), nil)
        }
    }

    @objc private func done(_ image: UIImage, didFinishSavingWithError error: Error?, contextInfo: UnsafeRawPointer?) {
        let ok = (error == nil)
        continuation?.resume(returning: ok)
        continuation = nil
        Task { @MainActor in
            Self.activeSavers.removeAll { $0 === self }
        }
    }
}

/// iOS 原生 `UIScrollView` 双指捏合缩放 + 双击定点放大 2.5×。
private struct ZoomableRemoteImage: View {
    let url: URL
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            if let image {
                ZoomableUIImageScrollView(image: image)
            } else {
                ProgressView().tint(.white)
            }
        }
        .task(id: url) {
            image = await BiliImages.loadImage(url: url, maxPixelSize: 2048)
        }
    }
}

private struct ZoomableUIImageScrollView: UIViewRepresentable {
    let image: UIImage

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIScrollView {
        let scroll = UIScrollView()
        scroll.backgroundColor = .clear
        scroll.minimumZoomScale = 1.0
        scroll.maximumZoomScale = 4.0
        scroll.showsHorizontalScrollIndicator = false
        scroll.showsVerticalScrollIndicator = false
        scroll.bouncesZoom = true
        scroll.delegate = context.coordinator

        let iv = UIImageView(image: image)
        iv.contentMode = .scaleAspectFit
        iv.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(iv)
        NSLayoutConstraint.activate([
            iv.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
            iv.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor),
            iv.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            iv.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            iv.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            iv.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
        ])
        context.coordinator.imageView = iv

        let doubleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        scroll.addGestureRecognizer(doubleTap)
        return scroll
    }

    func updateUIView(_ uiView: UIScrollView, context: Context) {
        if context.coordinator.imageView?.image !== image {
            context.coordinator.imageView?.image = image
            uiView.setZoomScale(1.0, animated: false)
        }
    }

    final class Coordinator: NSObject, UIScrollViewDelegate {
        weak var imageView: UIImageView?

        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            imageView
        }

        @objc func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
            guard let scrollView = gesture.view as? UIScrollView else { return }
            if scrollView.zoomScale > 1.05 {
                scrollView.setZoomScale(1.0, animated: true)
            } else {
                let point = gesture.location(in: imageView)
                let size = CGSize(width: scrollView.bounds.width / 2.5,
                                  height: scrollView.bounds.height / 2.5)
                let rect = CGRect(x: point.x - size.width / 2,
                                  y: point.y - size.height / 2,
                                  width: size.width,
                                  height: size.height)
                scrollView.zoom(to: rect, animated: true)
            }
        }
    }
}
#else
private struct MacLightboxCanvas: View {
    let url: URL
    @State private var image: NSImage?
    @State private var scale: CGFloat = 1.0
    @State private var offset: CGSize = .zero
    @State private var dragStartOffset: CGSize = .zero

    var body: some View {
        ZStack {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .scaleEffect(scale)
                    .offset(offset)
                    .gesture(
                        DragGesture()
                            .onChanged { value in
                                guard scale > 1.05 else { return }
                                offset = CGSize(
                                    width: dragStartOffset.width + value.translation.width,
                                    height: dragStartOffset.height + value.translation.height
                                )
                            }
                            .onEnded { _ in
                                dragStartOffset = offset
                            }
                    )
                    .onTapGesture(count: 2) {
                        withAnimation(.snappy(duration: 0.22)) {
                            if scale > 1.2 {
                                scale = 1.0
                                offset = .zero
                                dragStartOffset = .zero
                            } else {
                                scale = 2.2
                            }
                        }
                    }
                    .padding(44)
            } else {
                ProgressView()
            }
        }
        .task(id: url) {
            scale = 1.0
            offset = .zero
            dragStartOffset = .zero
            image = await BiliImages.loadImage(url: url, maxPixelSize: 2048)
        }
    }
}
#endif

extension View {
    /// 统一弹出原生全屏图片缩放查看器（iOS 用 `.fullScreenCover`，macOS 用 `.sheet`）。
    func imageLightbox(_ item: Binding<ImageLightboxItem?>) -> some View {
        #if os(iOS)
        fullScreenCover(item: item) { target in
            ImageLightboxView(item: target)
        }
        #else
        sheet(item: item) { target in
            ImageLightboxView(item: target)
        }
        #endif
    }
}
