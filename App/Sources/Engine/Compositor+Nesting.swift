import AVFoundation
import CoreImage
import EditorCore

// Adjustment layers and compound clips in the compositor (`Compositor.draw`):
// - An adjustment layer's picture is the frame drawn so far under it (on its timeline: inside a compound clip, only
//   that clip's content under it). Its effects, colour, masks and transform run on that picture, which is then
//   mixed back over it by the layer's opacity, fades and blend mode, as any layer is.
// - A compound clip's content (`FrameLayer.Source.nested`, from `RenderSegment.Layer.nested`) is drawn on its own
//   over nothing, the frame's size; the compound clip's own effects, colour, masks, transform, opacity and blend
//   mode then apply to that picture as a whole.

extension FrameLayer {
    /// The composition tracks this layer reads frames from, its nested layers' included.
    var trackIDs: [CMPersistentTrackID] {
        var ids: [CMPersistentTrackID] = []
        switch source {
        case .track(let id, _): ids.append(id)
        case .nested(let inner): ids += inner.flatMap(\.trackIDs)
        default: break
        }
        if let blend { ids.append(blend.track) }
        if let previous { ids.append(previous.track) }
        return ids
    }
}
