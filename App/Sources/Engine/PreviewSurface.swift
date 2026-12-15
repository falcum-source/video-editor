import AVFoundation
import SwiftUI
import UIKit

/// The preview picture: what the player plays, fitted inside the space it is given, with no controls of its own.
/// It lives on the engine's side so the screens never touch AVFoundation; they get it from `model.editorPreview`.
struct PreviewSurface: UIViewRepresentable {
    let player: AVPlayer
    /// Told the view's size in pixels whenever it changes, for `PreviewQuality.auto`.
    var onPixelSize: ((CGSize) -> Void)? = nil

    func makeUIView(context: Context) -> LayerView {
        let view = LayerView()
        view.onPixelSize = onPixelSize
        view.backgroundColor = .black
        view.playerLayer?.videoGravity = .resizeAspect
        view.playerLayer?.player = player
        return view
    }

    func updateUIView(_ view: LayerView, context: Context) {
        if view.playerLayer?.player !== player { view.playerLayer?.player = player }
        view.onPixelSize = onPixelSize
    }

    /// A view whose own layer is the player's layer, so the picture always has the view's size.
    final class LayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer? { layer as? AVPlayerLayer }
        var onPixelSize: ((CGSize) -> Void)?

        override func layoutSubviews() {
            super.layoutSubviews()
            let scale = traitCollection.displayScale > 0 ? traitCollection.displayScale : contentScaleFactor
            onPixelSize?(CGSize(width: bounds.width * scale, height: bounds.height * scale))
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            setNeedsLayout()
        }
    }
}
