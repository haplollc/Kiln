import SwiftUI

/// A gesture is local to the interpreted view. Closures capture that view's
/// environment so two instances never share drag or press state.
struct KGesture {
    enum Kind: String {
        case drag = "DragGesture", tap = "TapGesture", spatial = "SpatialTapGesture"
        case hold = "LongPressGesture", magnify = "MagnificationGesture", pinch = "MagnifyGesture"
        case rotation = "RotationGesture", rotate = "RotateGesture"
    }
    let kind: Kind
    let distance: Double
    let duration: Double
    let count: Int
    let global: Bool
    var changed: KFunction?
    var ended: KFunction?

    init?(_ name: String, _ args: [KV], _ labels: [String?]) {
        guard let kind = Kind(rawValue: name) else { return nil }
        self.kind = kind
        func value(_ key: String) -> KV? { labels.firstIndex(of: key).map { args[$0] } }
        func bound(_ key: String, _ fallback: Double, to range: ClosedRange<Double>) -> Double {
            guard let n = value(key)?.asDouble, n.isFinite else { return fallback }
            return min(range.upperBound, max(range.lowerBound, n))
        }
        distance = bound(kind == .hold ? "maximumDistance" : "minimumDistance", 10, to: 0...4096)
        duration = bound("minimumDuration", 0.5, to: 0.05...60)
        count = Int(bound("count", 1, to: 1...10))
        if case .native(.implicit("global", _))? = value("coordinateSpace") { global = true }
        else { global = false }
    }

    var value: KV { .native(.object("Gesture", KRef(KGestureValue(self)))) }

    func adding(_ callback: KFunction, for method: String) -> KV? {
        var copy = self
        switch method {
        case "onChanged": copy.changed = callback
        case "onEnded": copy.ended = callback
        default: return nil
        }
        return copy.value
    }

    static func drag(location: CGPoint, start: CGPoint, translation: CGSize,
                     end: CGPoint, prediction: CGSize, time: Date) -> KV {
        .tuple([.native(.point(location.x, location.y)), .native(.point(start.x, start.y)),
                .native(.size(translation.width, translation.height)), .native(.point(end.x, end.y)),
                .native(.size(prediction.width, prediction.height)), .native(.date(time))],
               ["location", "startLocation", "translation", "predictedEndLocation", "predictedEndTranslation", "time"])
    }

    @MainActor private func gesture() -> AnyGesture<KV> {
        let space: CoordinateSpace = global ? .global : .local
        switch kind {
        case .drag:
            return AnyGesture(DragGesture(minimumDistance: distance, coordinateSpace: space).map { value in
                Self.drag(location: value.location, start: value.startLocation, translation: value.translation,
                          end: value.predictedEndLocation, prediction: value.predictedEndTranslation, time: value.time)
            })
        case .tap:
            return AnyGesture(TapGesture(count: count).map { _ in KV.void })
        case .spatial:
            return AnyGesture(SpatialTapGesture(count: count, coordinateSpace: space).map { tap in
                KV.tuple([.native(.point(tap.location.x, tap.location.y))], ["location"])
            })
        case .hold:
            return AnyGesture(LongPressGesture(minimumDuration: duration, maximumDistance: distance).map { KV.bool($0) })
        case .magnify:
            return AnyGesture(MagnificationGesture().map { KV.double($0) })
        case .pinch:
            return AnyGesture(MagnifyGesture().map { v in
                KV.tuple([.double(v.magnification), .double(v.velocity),
                          .native(.point(v.startLocation.x, v.startLocation.y))], ["magnification", "velocity", "startLocation"])
            })
        case .rotation:
            return AnyGesture(RotationGesture().map { KV.native(.angle($0.degrees)) })
        case .rotate:
            return AnyGesture(RotateGesture().map { v in
                KV.tuple([.native(.angle(v.rotation.degrees)), .native(.angle(v.velocity.degrees))], ["rotation", "velocity"])
            })
        }
    }

    @MainActor func applying(to view: AnyView, method: String, interpreter: KInterpreter) -> AnyView {
        let active = gesture().onChanged { v in
            if !interpreter.network.stopped { interpreter.perform(changed, [v]) }
        }.onEnded { v in
            if !interpreter.network.stopped { interpreter.perform(ended, [v]) }
        }
        switch method {
        case "simultaneousGesture": return AnyView(view.simultaneousGesture(active))
        case "highPriorityGesture": return AnyView(view.highPriorityGesture(active))
        default: return AnyView(view.gesture(active))
        }
    }
}

final class KGestureValue {
    let gesture: KGesture
    init(_ gesture: KGesture) { self.gesture = gesture }
}
