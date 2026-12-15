import Foundation

/// A short, synchronous exercise against a fresh in-memory document. The
/// program receives no host values and all requests are declined. Unsupported
/// controls are inconclusive. A run never mounts a second view on screen.
public enum KilnInteraction {
    public enum Step: Sendable {
        case press(String)
        /// Select a particular row only when the test knows its visible order.
        case pressItem(String, occurrence: Int)
        /// A value in the displayed range, snapped to the slider's step.
        case moveSlider(Double, index: Int)
        /// Select the visible row in a picker with explicit SwiftUI tags.
        case choose(Int, picker: Int)
        case toggle(Int)
        case type(String, field: Int)
        case reopen
        case expect(String)
        case absent(String)
        case number(Double)
    }

    public enum Problem: Error, Equatable, Sendable {
        case noView, missingControl, ambiguousControl, disabledControl, mismatch, limit, runtime, unsupported
    }

    public struct Result: Sendable {
        public internal(set) var passed = 0
        public internal(set) var problem: Problem?
        public internal(set) var text: [String] = []
        public internal(set) var buttons: [String] = []
        /// A tap on a visible, disabled button leaves the view unchanged.
        /// Follow a press with a state assertion to check its intended effect.
        public internal(set) var ignoredPresses = 0
        public internal(set) var disabledButtons: [String] = []
        public internal(set) var fields: Int = 0
        public internal(set) var savedFields: Int = 0
        public internal(set) var fullyObserved = true
    }

    // Accept a signed decimal, fractional result, or a displayed amount
    // with conventional thousands separators. Don't let "3,4", "Level5"
    // or "2e10" masquerade as 34, 5 or 10 respectively. Restrict roundoff
    // tolerance to a few units in the last place.
    private static let numericLabel = try? NSRegularExpression(
        pattern: #"(?<![\w.+−-])(?<!\d,)[+−-]?(?:(?:\d{1,3}(?:,\d{3})+|\d+)(?:\.\d+)?|\.\d+)(?:[eE][+-]?\d+)?(?!\w|[.,]\d)"#
    )

    private static func displays(_ expected: Double, in label: String) -> Bool {
        guard let numericLabel else { return false }
        let text = label as NSString
        return numericLabel.matches(in: label, range: NSRange(location: 0, length: text.length)).contains { match in
            let raw = text.substring(with: match.range).replacingOccurrences(of: ",", with: "")
                .replacingOccurrences(of: "−", with: "-")
            guard let actual = Double(raw), actual.isFinite else { return false }
            return actual == expected || abs(actual - expected) <= 4 * max(actual.ulp, expected.ulp)
        }
    }

    @MainActor
    public static func run(_ source: String, steps: [Step]) -> Result {
        var result = Result()
        guard !source.isEmpty, source.utf8.count <= 32_768, steps.count <= 32 else {
            result.problem = .limit
            return result
        }
        guard Kiln.engine != .legacy, !KilnEngine.isLegacyDialect(source) else {
            result.problem = .unsupported
            return result
        }
        let state = Snapshot()
        do {
            var scene = try Scene(code: source, state: state)
            defer { scene.network.cancel() }
            try scene.open()
            func observe() throws {
                if state.overflow { throw Problem.limit }
                if !scene.interpreter.errors.isEmpty { throw Problem.runtime }
                result.text = scene.texts
                result.fields = scene.fields.count
                result.buttons = scene.titles
                result.disabledButtons = scene.disabledTitles
                result.savedFields = state.data.values.count
                result.fullyObserved = result.fullyObserved && scene.complete
            }
            try observe()
            for step in steps {
                guard !Task.isCancelled else { throw Problem.limit }
                switch step {
                case .reopen:
                    scene.network.cancel()
                    scene = try Scene(code: source, state: state)
                    try scene.open()
                case .press(let label), .pressItem(let label, _):
                    let name = label.lowercased()
                    guard name.utf8.count <= 256 else { throw Problem.limit }
                    guard let actions = scene.buttons[name] else { throw Problem.missingControl }
                    let index: Int
                    if case .pressItem(_, let n) = step { index = n }
                    else {
                        guard actions.count == 1 else { throw Problem.ambiguousControl }
                        index = 0
                    }
                    guard actions.indices.contains(index) else { throw Problem.missingControl }
                    let control = actions[index]
                    guard control.enabled else {
                        result.ignoredPresses += 1
                        break
                    }
                    let action = control.action
                    let interpreter = scene.interpreter
                    _ = try interpreter.entry { try interpreter.call(action, [], []) }
                    try scene.render()
                case .choose(let row, let index):
                    guard scene.pickers.indices.contains(index) else { throw Problem.missingControl }
                    let control = scene.pickers[index]
                    guard control.enabled else { throw Problem.disabledControl }
                    guard let tags = control.tags else { throw Problem.unsupported }
                    guard tags.indices.contains(row) else { throw Problem.missingControl }
                    control.binding.set(tags[row])
                    try scene.render()
                case .toggle(let index):
                    guard scene.toggles.indices.contains(index) else { throw Problem.missingControl }
                    let control = scene.toggles[index]
                    guard control.enabled else { throw Problem.disabledControl }
                    guard case .bool(let old) = control.binding.get() else { throw Problem.unsupported }
                    control.binding.set(.bool(!old))
                    try scene.render()
                case .moveSlider(let position, let index):
                    guard scene.sliders.indices.contains(index) else { throw Problem.missingControl }
                    let control = scene.sliders[index]
                    guard control.enabled else { throw Problem.disabledControl }
                    guard let value = control.slider.moved(to: position, binding: control.binding) else {
                        throw Problem.unsupported
                    }
                    control.binding.set(value)
                    try scene.render()
                case .type(let value, let index):
                    guard value.utf8.count <= 512 else { throw Problem.limit }
                    guard scene.fields.indices.contains(index) else { throw Problem.missingControl }
                    guard scene.fields[index].enabled else { throw Problem.disabledControl }
                    scene.fields[index].binding.set(.string(value))
                    try scene.render()
                case .expect(let value), .absent(let value):
                    guard !value.isEmpty && value.utf8.count <= 256 else { throw Problem.limit }
                    // A word boundary after a trailing question mark (or
                    // before a leading symbol) can never match the end of a
                    // label. Require only that adjoining text is not a word.
                    let pattern = #"(?<!\w)"# + NSRegularExpression.escapedPattern(for: value) + #"(?!\w)"#
                    let present = result.text.contains { $0.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil }
                    if case .expect = step {
                        if !present { throw result.fullyObserved ? Problem.mismatch : Problem.unsupported }
                    } else {
                        if present { throw Problem.mismatch }
                        if !result.fullyObserved { throw Problem.unsupported }
                    }
                case .number(let value):
                    guard value.isFinite else { throw Problem.limit }
                    let found = result.text.contains { displays(value, in: $0) }
                    if !found { throw result.fullyObserved ? Problem.mismatch : Problem.unsupported }
                }
                try observe()
                result.passed += 1
            }
        } catch let problem as Problem {
            result.problem = problem
        } catch {
            result.problem = .runtime
        }
        return result
    }
}

private extension KilnInteraction {
    @MainActor
    final class Snapshot {
        var data = KilnSessionData()
        var overflow = false
    }

    @MainActor
    final class Scene {
        let interpreter: KInterpreter
        let instance: KStructValue
        let storage = KViewStorage()
        let network: KilnNetworkSession
        var texts: [String] = []
        var buttons: [String: [(action: KFunction, enabled: Bool)]] = [:]
        var disabledTitles: [String] = []
        var titles: [String] = []
        var pickers: [(binding: KBinding, enabled: Bool, tags: [KV]?)] = []
        var toggles: [(binding: KBinding, enabled: Bool)] = []
        var sliders: [(binding: KBinding, enabled: Bool, slider: KSliderRange)] = []
        var fields: [(binding: KBinding, enabled: Bool)] = []
        var complete = true
        private var visits = 0
        private var baseVisits = 0

        init(code: String, state: Snapshot) throws {
            let client = KilnNetworkSession(data: state.data, onChange: { state.data = $0 },
                onStorageLimit: { state.overflow = true }, approve: { _ in false })
            do {
                let compiled = try KilnEngine.compile(code, network: client)
                let interp = compiled.interp
                interp.budget = 40_000
                guard case .view(let t) = compiled.root,
                      case .structV(let s) = try interp.entry({ try interp.instantiate(t, args: [], labels: [], line: 0) })
                else { throw Problem.noView }
                network = client
                interpreter = interp
                instance = s
                storage.prepare(s, interp)
            } catch {
                client.cancel()
                throw error
            }
        }

        private var appearance: KFunction?

        /// Match the initial view and one synchronous root onAppear, both
        /// at launch and on reopen. Nested and conditional lifecycles depend
        /// on SwiftUI's view identity, so leave those runs inconclusive.
        func open() throws {
            try render()
            guard complete, let action = appearance else { return }
            _ = try interpreter.entry { try interpreter.call(action, [], []) }
            try render()
        }

        func render() throws {
            appearance = nil
            texts.removeAll(keepingCapacity: true)
            buttons.removeAll(keepingCapacity: true)
            titles.removeAll(keepingCapacity: true)
            disabledTitles.removeAll(keepingCapacity: true)
            fields.removeAll(keepingCapacity: true)
            toggles.removeAll(keepingCapacity: true)
            pickers.removeAll(keepingCapacity: true)
            sliders.removeAll(keepingCapacity: true)
            visits = 0
            baseVisits = 0
            let ctx = KSelfContext(type: instance.type, location: .box(KBox(.structV(instance))), storage: storage)
            let env = KEnv(parent: interpreter.globalEnv, selfContext: ctx)
            guard let body = instance.type.computed["body"] else { throw Problem.noView }
            let v = try interpreter.entry { try interpreter.runAccessor(body.getter ?? [], env: env, returns: body.type) }
            let views = KBuiltins.asViews(v, interpreter)
            for view in views { try walk(view, depth: 0, root: views.count == 1) }
            if !interpreter.errors.isEmpty { throw Problem.runtime }
        }

        func walk(_ view: KView, depth: Int, root: Bool = false, enabled: Bool = true) throws {
            visits += 1
            // Each font, accessibility identifier and other modifier also
            // appears as a node. Keep the limit on actual views while
            // bounding the entire traversal, including their modifiers.
            guard depth < 40, visits <= 320 else { throw Problem.limit }
            if case .modified = view.kind {
                // Its base is counted when walked below.
            } else {
                baseVisits += 1
                guard baseVisits <= 180 else { throw Problem.limit }
            }
            switch view.kind {
            case .primitive("Text", let args, _, _):
                guard texts.count < 80 else { throw Problem.limit }
                let text = args.first.map { interpreter.describe($0) } ?? ""
                guard text.utf8.count <= 1024 else { throw Problem.limit }
                texts.append(text)
            case .primitive("Label", let args, let labels, _):
                let a = KArgs(args: args, labels: labels)
                guard case .string(let title)? = a.first,
                      case .string? = a["systemImage"] ?? a["image"] else { complete = false; return }
                guard title.utf8.count <= 1024, texts.count < 80 else { throw Problem.limit }
                texts.append(title)
            case .primitive("Button", let args, let labels, _):
                guard args.count == labels.count else { throw Problem.unsupported }
                var title = ""
                if let first = args.first, labels[0] == nil, case .string(let text) = first {
                    title = text
                }
                // Match KRenderer.button. The first trailing closure can
                // be the action even when no string argument precedes it.
                let explicit = labels.firstIndex(where: { $0 == "action" })
                let unlabeled = args.indices.filter { i in
                    if case .function = args[i] { return labels[i] == nil }
                    return false
                }
                let actionIndex = explicit ?? unlabeled.first
                var action: KFunction?
                if let i = actionIndex, case .function(let fn) = args[i] { action = fn }
                if title.isEmpty, let i = labels.firstIndex(where: { $0 == "label" })
                    ?? unlabeled.first(where: { $0 != actionIndex }), case .function(let label) = args[i] {
                    let count = texts.count
                    let nested = try interpreter.entry { try interpreter.callBuilder(label, []) }
                    for view in nested { try walk(view, depth: depth + 1, enabled: enabled) }
                    title = texts.dropFirst(count).first ?? ""
                    texts.removeLast(texts.count - count)
                }
                if let action, !title.isEmpty, title.utf8.count <= 256 {
                    titles.append(title)
                    if !enabled { disabledTitles.append(title) }
                    buttons[title.lowercased(), default: []].append((action, enabled))
                } else {
                    complete = false
                }
            case .primitive("ForEach", let args, let labels, _):
                let a = KArgs(args: args, labels: labels)
                guard let data = a.first, case .function(let row)? = a.lastFunction else {
                    complete = false
                    return
                }
                // Do not run arbitrary unbounded row builders. A binding
                // collection also needs identity-preserving writes that
                // only the native renderer can currently provide.
                if case .binding = data { complete = false; return }
                let items = try interpreter.sequence(data)
                guard items.count <= 24 else { complete = false; return }
                for item in items {
                    guard !Task.isCancelled else { throw Problem.limit }
                    let children = try interpreter.entry { try interpreter.callBuilder(row, [item]) }
                    for child in children { try walk(child, depth: depth + 1, enabled: enabled) }
                }
            case .primitive("Picker", let args, let labels, _):
                let a = KArgs(args: args, labels: labels)
                // Never flatten the options as visible screen content. A
                // conditional page has to render after a real binding write.
                complete = false
                guard case .binding(let binding)? = a["selection"] else { return }
                pickers.append((binding, enabled, nil))
                guard case .function(let build)? = a.lastFunction ?? a["content"] else { return }
                let rows = try interpreter.entry { try interpreter.callBuilder(build, []) }.flatMap(\.flattened)
                guard (1...24).contains(rows.count) else { return }
                let selected = binding.get()
                var tags: [KV] = []
                for row in rows {
                    guard let value = row.modifier("tag")?.first,
                          row.modifier("disabled") == nil, row.modifier("hidden") == nil,
                          row.modifier("allowsHitTesting") == nil,
                          !tags.contains(value) else { return }
                    switch (selected, value) {
                    case (.string, .string), (.int, .int), (.bool, .bool): tags.append(value)
                    default: return
                    }
                }
                pickers[pickers.count - 1].tags = tags
            case .primitive("Toggle", let args, let labels, _):
                let a = KArgs(args: args, labels: labels)
                guard case .binding(let b)? = a["isOn"] else { complete = false; return }
                toggles.append((b, enabled))
                // KRenderer shows the literal title beside a regular switch.
                // Unknown builder labels remain inconclusive for absence tests.
                guard case .string(let title)? = a.first else { complete = false; return }
                guard texts.count < 80, title.utf8.count <= 1024 else { throw Problem.limit }
                texts.append(title)
            case .primitive("Slider", let args, let labels, _):
                let a = KArgs(args: args, labels: labels)
                if case .binding(let b)? = a["value"], let slider = KSliderRange(a) {
                    // The supported native slider renders the bound track
                    // alone. Invalid ranges and custom closures cannot be
                    // exercised as plain controls.
                    sliders.append((b, enabled, slider))
                    if a.lastFunction != nil { complete = false }
                } else { complete = false }
            case .primitive("TextField", let args, _, _), .primitive("TextEditor", let args, _, _):
                for case .binding(let b) in args { fields.append((b, enabled)) }
            case .primitive(let name, let args, _, _):
                // These primitives draw, but cannot contribute text or
                // controls by themselves. A gesture or overlay around a
                // shape is still handled by the modified-view branch.
                if ["Spacer", "Divider", "EmptyView", "Image", "Color", "Circle", "Ellipse",
                    "Rectangle", "RoundedRectangle", "UnevenRoundedRectangle", "Capsule",
                    "ContainerRelativeShape", "LinearGradient", "RadialGradient",
                    "AngularGradient", "EllipticalGradient"].contains(name) { return }
                guard ["VStack", "HStack", "ZStack", "ScrollView", "Group", "Form", "Section", "NavigationStack",
                       "NavigationView", "List", "LazyVStack", "LazyHStack", "LazyVGrid", "LazyHGrid",
                       "Grid", "GridRow", "GroupBox"].contains(name) else { complete = false; return }
                for case .function(let f) in args {
                    let children = try interpreter.entry { try interpreter.callBuilder(f, []) }
                    for child in children { try walk(child, depth: depth + 1, enabled: enabled) }
                }
            case .modified(let base, let modifier):
                // An ancestor can disable every descendant. A child cannot
                // opt back in. Resolve the expression anew after each event.
                var acceptsInput = enabled
                if modifier.name == "disabled" || modifier.name == "allowsHitTesting" {
                    let value = modifier.first.map { interpreter.truthy($0) } ?? true
                    acceptsInput = enabled && (modifier.name == "disabled" ? !value : value)
                } else if modifier.name == "onAppear", root, appearance == nil,
                   case .function(let fn)? = modifier.arg("perform") ?? modifier.args.last {
                    appearance = fn
                } else if modifier.name == "background", modifier.args.contains(where: {
                    if case .function = $0 { return true }
                    return false
                }) {
                    complete = false
                } else if KProbe.actionModifiers.contains(modifier.name) ||
                    ["hidden", "sheet", "alert", "overlay", "fullScreenCover", "onDisappear"].contains(modifier.name) {
                    complete = false
                }
                try walk(base, depth: depth + 1, root: root, enabled: acceptsInput)
            case .group(let children), .conditional(_, let children), .switchBranch(_, let children):
                for child in children { try walk(child, depth: depth + 1, enabled: enabled) }
            default: complete = false
            }
        }
    }
}
