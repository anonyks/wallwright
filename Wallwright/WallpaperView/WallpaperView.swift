//
//  WallpaperView.swift
//  Wallwright
//
//  Created by Haren on 2023/6/5.
//

import Cocoa
import SwiftUI

struct WallpaperView: View {
    @ObservedObject var viewModel: WallpaperViewModel
    let screenId: String

    /// Normally one. Two for a moment when a video gives way to an image or the other way round:
    /// the new one lies on top, unseen until it has a picture, then fades in over the old one,
    /// which stays as it was until then. Swapping one view for the other showed black meanwhile.
    /// (Between two videos or two images, the one view stays and does its own dissolve.)
    @State private var layers: [WallpaperLayer]

    init(viewModel: WallpaperViewModel, screenId: String) {
        self.viewModel = viewModel
        self.screenId = screenId
        _layers = State(initialValue: [WallpaperLayer(id: 0, type: viewModel.wallpaper(for: screenId).project.type.lowercased())])
    }

    var body: some View {
        let type = viewModel.wallpaper(for: screenId).project.type.lowercased()
        ZStack {
            ForEach(layers) { layer in
                // Only the newest follows the wallpaper. An older one keeps what it has.
                content(of: layer, isCurrent: layer.id == layers.last?.id && layer.type == type)
            }
        }
        .onChange(of: type) { _, newType in
            guard let newest = layers.last, newest.type != newType else { return }
            layers.append(WallpaperLayer(id: newest.id + 1, type: newType))
        }
    }

    @ViewBuilder
    private func content(of layer: WallpaperLayer, isCurrent: Bool) -> some View {
        // The first layer is simply there: the window has its own fade in.
        let entrance = LayerEntrance(fadesIn: layer.id > 0) {
            layers.removeAll { $0.id < layer.id }
        }
        switch layer.type {
        case "video":
            // Explicit fill is required here: unlike a plain NSView, AVPlayerView (inside
            // VideoWallpaperView) reports an intrinsic content size tied to the video's own
            // dimensions — without this, SwiftUI sizes it to the video's native aspect ratio and
            // centers it, leaving a margin on all four sides that shows whatever's behind the window.
            VideoWallpaperView(wallpaperViewModel: viewModel, screenId: screenId, isCurrent: isCurrent, entrance: entrance)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case "image":
            StaticImageWallpaperView(wallpaperViewModel: viewModel, screenId: screenId, isCurrent: isCurrent, entrance: entrance)
        default:
            // Nothing to wait for.
            Color.clear.onAppear { entrance.onShown() }
        }
    }
}

struct WallpaperLayer: Identifiable, Equatable {
    let id: Int
    let type: String
}

/// How a wallpaper layer comes into view.
struct LayerEntrance {
    let fadesIn: Bool
    /// Called once the layer covers what's under it.
    let onShown: () -> Void
}

/// Keeps a new layer's view unseen until it has a picture, then fades it in. Main thread only.
final class LayerReveal {
    /// For a layer whose picture never arrives (an unreadable file): it shows anyway, so the old
    /// wallpaper doesn't stay on top of the choice.
    static let longestWait: TimeInterval = 2.5

    private weak var view: NSView?
    private var onShown: (() -> Void)?

    func begin(_ view: NSView, _ entrance: LayerEntrance) {
        guard entrance.fadesIn else { return }
        self.view = view
        onShown = entrance.onShown
        view.alphaValue = 0
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.longestWait) { [weak self] in self?.show() }
    }

    /// The view has its picture. Only the first call after `begin` does anything.
    func show() {
        guard let view, let onShown else { return }
        self.onShown = nil
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = VideoSwitchFade.duration
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            view.animator().alphaValue = 1
        }, completionHandler: onShown)
    }
}
