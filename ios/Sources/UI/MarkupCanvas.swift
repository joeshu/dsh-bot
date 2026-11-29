// Ported and adapted from Fish Pocket (https://github.com/imsai-sh/fish-pocket)
// Original file: fish-pocket/app/DshIOS/Views/MarkupCanvas.swift
// Copyright (c) 2026 imsai-sh — MIT License
// Adapted for DS-Bot: replaced iOS 17-only `.onChange(of:initial:)` with iOS 16.4-compatible `.onAppear` + `.onChange`,
// guarded with `#if canImport(PencilKit) && canImport(UIKit)`, and exposed as `public struct MarkupCanvas`.

import SwiftUI
#if canImport(PencilKit) && canImport(UIKit)
import PencilKit
import UIKit

/// 标注（圈图改图）: drawing on a picture from the conversation or attachment preview with PencilKit
/// (finger or Apple Pencil). Tapping 完成 returns the flattened marked copy (clamped to 2048px on the long edge).
public struct MarkupCanvas: View {
    public let picture: UIImage
    public let done: (UIImage) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var canvas = PKCanvasView()
    @State private var drawn = false
    @State private var confirmingDiscard = false
    @State private var paper: CGSize = .zero
    @State private var result: UIImage?

    public init(picture: UIImage, done: @escaping (UIImage) -> Void) {
        self.picture = picture
        self.done = done
    }

    public var body: some View {
        NavigationStack {
            GeometryReader { proxy in
                let size = paper
                ZStack {
                    Image(uiImage: result ?? picture)
                        .resizable()
                        .frame(width: size.width, height: size.height)
                    if result == nil, size.width > 0 {
                        PencilCanvas(canvas: canvas) {
                            drawn = !canvas.drawing.strokes.isEmpty
                        }
                        .frame(width: size.width, height: size.height)
                    }
                }
                .frame(width: proxy.size.width, height: proxy.size.height)
                .onAppear {
                    updatePaper(for: proxy.size)
                }
                .onChange(of: proxy.size) { space in
                    updatePaper(for: space)
                }
            }
            .background(Color(uiColor: .secondarySystemBackground))
            .navigationTitle("圈图标注")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        if drawn { confirmingDiscard = true } else { dismiss() }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { finish() }
                        .disabled(!drawn)
                }
                ToolbarItemGroup(placement: .principal) {
                    HStack(spacing: 18) {
                        Button { canvas.undoManager?.undo() } label: { Image(systemName: "arrow.uturn.backward") }
                            .accessibilityLabel("撤销")
                        Button { canvas.undoManager?.redo() } label: { Image(systemName: "arrow.uturn.forward") }
                            .accessibilityLabel("重做")
                        Button {
                            canvas.drawing = PKDrawing()
                            drawn = false
                        } label: {
                            Image(systemName: "trash")
                        }
                        .accessibilityLabel("清空")
                        .disabled(!drawn)
                    }
                }
            }
            .confirmationDialog("放弃这次圈画的标注内容？", isPresented: $confirmingDiscard, titleVisibility: .visible) {
                Button("放弃", role: .destructive) { dismiss() }
            }
        }
        .interactiveDismissDisabled(drawn)
    }

    private func updatePaper(for space: CGSize) {
        guard result == nil, space.width > 100, space.height > 100 else { return }
        paper = paperSize(in: space)
    }

    private func paperSize(in space: CGSize) -> CGSize {
        let room = CGSize(width: max(1, space.width - 24), height: max(1, space.height - 24))
        guard picture.size.width > 0, picture.size.height > 0 else { return room }
        let scale = min(room.width / picture.size.width, room.height / picture.size.height)
        return CGSize(width: picture.size.width * scale, height: picture.size.height * scale)
    }

    private func finish() {
        let bounds = canvas.bounds
        guard bounds.width > 0, bounds.height > 0 else { return }
        let full = CGSize(width: picture.size.width * picture.scale, height: picture.size.height * picture.scale)
        let fit = min(1, 2048 / max(full.width, full.height, 1))
        let pixels = CGSize(width: (full.width * fit).rounded(), height: (full.height * fit).rounded())
        var marks = UIImage()
        UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
            marks = canvas.drawing.image(from: bounds, scale: pixels.width / bounds.width)
        }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let marked = UIGraphicsImageRenderer(size: pixels, format: format).image { _ in
            picture.draw(in: CGRect(origin: .zero, size: pixels))
            marks.draw(in: CGRect(origin: .zero, size: pixels))
        }
        result = marked
        done(marked)
        dismiss()
    }
}

private struct PencilCanvas: UIViewRepresentable {
    let canvas: PKCanvasView
    let changed: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(changed: changed) }

    func makeUIView(context: Context) -> PKCanvasView {
        canvas.drawingPolicy = .anyInput
        canvas.backgroundColor = .clear
        canvas.isOpaque = false
        canvas.overrideUserInterfaceStyle = .light
        canvas.tool = PKInkingTool(.pen, color: .systemRed, width: 8)
        canvas.delegate = context.coordinator
        let picker = context.coordinator.picker
        picker.overrideUserInterfaceStyle = .light
        picker.selectedTool = canvas.tool
        picker.setVisible(true, forFirstResponder: canvas)
        picker.addObserver(canvas)
        DispatchQueue.main.async { canvas.becomeFirstResponder() }
        return canvas
    }

    func updateUIView(_ uiView: PKCanvasView, context: Context) {}

    static func dismantleUIView(_ uiView: PKCanvasView, coordinator: Coordinator) {
        coordinator.picker.setVisible(false, forFirstResponder: uiView)
        coordinator.picker.removeObserver(uiView)
    }

    final class Coordinator: NSObject, PKCanvasViewDelegate {
        let picker = PKToolPicker()
        let changed: () -> Void
        init(changed: @escaping () -> Void) { self.changed = changed }
        func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) { changed() }
    }
}
#endif
