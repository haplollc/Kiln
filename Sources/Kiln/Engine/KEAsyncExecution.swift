import Foundation

/// A synchronous call site can hand its resolved arguments to the task
/// interpreter. Evaluation resumes with the result, never by running earlier
/// statements or evaluating the arguments a second time.
@MainActor
final class KPendingCall: Error {
    let resume: @MainActor () async throws -> KV
    init(_ resume: @escaping @MainActor () async throws -> KV) { self.resume = resume }
}

extension KInterpreter {
    func performAsync(_ function: KFunction?, _ args: [KV] = []) async {
        guard let function, !network.stopped else { return }
        do { _ = try await KAsyncExecution(self).call(function, args) }
        catch is CancellationError { return }
        catch { report(error) }
    }
}

/// Each .task and Task closure owns its own scope, fuel and call depth.
/// Shared interpreter state is installed only during synchronous work, so
/// overlapping task invocations cannot borrow a suspended call's locals.
@MainActor
final class KAsyncExecution {
    private let engine: KInterpreter
    private var depth = 0
    private var fuel: Int
    private var returns: KETypeRef?

    init(_ engine: KInterpreter) {
        self.engine = engine
        self.fuel = engine.budget
    }

    private func check() throws {
        try Task.checkCancellation()
        if engine.network.stopped { throw CancellationError() }
    }

    private func evaluate<T>(_ work: () throws -> T) throws -> T {
        try check()
        let previous = (engine.fuel, engine.currentReturnType)
        (engine.fuel, engine.currentReturnType) = (fuel, returns)
        defer {
            fuel = engine.fuel
            (engine.fuel, engine.currentReturnType) = previous
        }
        try engine.tick()
        return try work()
    }

    func call(_ function: KFunction, _ args: [KV]) async throws -> KV {
        switch function.kind {
        case .closure(let closure, let parent):
            let scope = KEnv(parent: parent)
            engine.bindClosureParams(closure, args, scope)
            if closure.body.count == 1, case .expr(let e) = closure.body[0] { return try await value(e, scope) }
            if case .ret(let result) = try await execute(closure.body, scope) { return result }
            return .void
        case .user(let declaration, let parent, let context):
            return try await invoke(declaration, args: args, labels: args.map { _ in nil }, selfContext: context, parent: parent)
        case .native:
            return try evaluate { try engine.call(function, args, args.map { _ in nil }) }
        }
    }

    func invoke(_ decl: KEFuncDecl, args: [KV], labels: [String?], selfContext: KSelfContext?, parent: KEnv) async throws -> KV {
        guard depth < engine.maxCallDepth else { throw engine.fail("Too much recursion: \(decl.name)() kept calling itself.") }
        let scope = KEnv(parent: parent, selfContext: selfContext)
        try evaluate { try engine.bindParameters(decl.params, args: args, labels: labels, into: scope, name: decl.name) }
        let previous = returns
        returns = decl.returnType
        depth += 1
        defer { returns = previous; depth -= 1 }
        if decl.body.count == 1, case .expr(let e) = decl.body[0], decl.returnType != nil {
            return engine.coerce(try await value(e, scope, decl.returnType), to: decl.returnType)
        }
        if case .ret(let v) = try await execute(decl.body, scope) { return engine.coerce(v, to: decl.returnType) }
        return .void
    }

    private func value(_ expr: KEExpr, _ env: KEnv, _ expected: KETypeRef? = nil, awaited: Bool = false) async throws -> KV {
        switch expr {
        case .tryExpr(let kind, let inner):
            do { return try await value(inner, env, expected, awaited: awaited) }
            catch is CancellationError { throw CancellationError() }
            catch let error as KERuntimeError where error.message.hasPrefix("This code ran too long") { throw error }
            catch { if kind == "try?" { return .nilValue }; throw error }
        case .awaitExpr(let inner):
            return try await value(inner, env, expected, awaited: true)
        case .member(let base, let name, let line) where base.isAwaited || (awaited && base.containsCall):
            let source = try await value(base, env, awaited: awaited)
            return try evaluate { try engine.member(source, name, line: line) }
        case .call(let callee, let args, let line):
            // Bind nested awaits to private values. Ordinary arguments retain
            // the synchronous evaluator's contextual typing and inout behavior.
            let scope = KEnv(parent: env)
            var target = callee
            if case .member(let receiver, let name, let position) = callee,
               receiver.isAwaited || (awaited && receiver.containsCall) {
                scope.declare("$receiver", try await value(receiver, env, awaited: awaited))
                target = .member(.ident("$receiver", line: position), name, line: position)
            }
            var bound = args
            if let last = args.lastIndex(where: { $0.value.isAwaited || (awaited && $0.value.containsCall) }) {
                for i in 0...last {
                    let key = "$argument\(i)"
                    scope.declare(key, try await value(args[i].value, env, awaited: awaited))
                    bound[i].value = .ident(key, line: line)
                }
            }
            return try await resolved(.call(target, bound, line: line), scope, expected, awaited)
        case .binary(let op, let left, let right, let line) where awaited || expr.isAwaited:
            let a = try await value(left, env, expected, awaited: awaited)
            if op == "??", !a.isNil { return a }
            if op == "&&", !engine.truthy(a) { return .bool(false) }
            if op == "||", engine.truthy(a) { return .bool(true) }
            let b = try await value(right, env, engine.typeRef(of: a) ?? expected, awaited: awaited)
            let scope = KEnv(parent: env)
            scope.declare("$left", a)
            scope.declare("$right", b)
            return try evaluate { try engine.binary(op, .ident("$left", line: line), .ident("$right", line: line), scope, line, expected) }
        case .ternary(let test, let yes, let no) where awaited || expr.isAwaited:
            let chosen = engine.truthy(try await value(test, env, awaited: awaited)) ? yes : no
            return try await value(chosen, env, expected, awaited: awaited)
        case .postfix(let op, let item) where awaited || item.isAwaited:
            let scope = KEnv(parent: env)
            scope.declare("$value", try await value(item, env, expected, awaited: awaited))
            return try evaluate { try engine.eval(.postfix(op, .ident("$value", line: item.line)), scope, expected) }
        case .prefix(let op, let item) where (awaited || item.isAwaited) && op != "&":
            let scope = KEnv(parent: env)
            scope.declare("$value", try await value(item, env, expected, awaited: awaited))
            return try evaluate { try engine.eval(.prefix(op, .ident("$value", line: item.line)), scope, expected) }
        case .array(let items) where expr.isAwaited:
            var result: [KV] = []
            for item in items { result.append(try await value(item, env)) }
            return .array(result)
        case .tuple(let items) where expr.isAwaited:
            var result: [KV] = []
            for item in items { result.append(try await value(item.1, env)) }
            return .tuple(result, items.map(\.0))
        default: break
        }
        return try await resolved(expr, env, expected, awaited)
    }

    private func resolved(_ expr: KEExpr, _ env: KEnv, _ expected: KETypeRef?, _ awaited: Bool) async throws -> KV {
        do {
            return try evaluate {
                let previous = engine.asyncFrame
                engine.asyncFrame = awaited ? self : nil
                defer { engine.asyncFrame = previous }
                return try engine.eval(expr, env, expected)
            }
        } catch let pending as KPendingCall {
            let result = try await pending.resume()
            try check()
            return result
        }
    }

    private func conditions(_ conditions: [KECondition], _ env: KEnv) async throws -> Bool {
        for condition in conditions {
            switch condition {
            case .expr(let expr):
                if !engine.truthy(try await value(expr, env)) { return false }
            case .optionalBinding(let pattern, let expr):
                let v = try await value(expr, env)
                if v.isNil { return false }
                try evaluate { try engine.bindPattern(pattern, v, in: env, isLet: true, type: nil) }
            case .casePattern(let pattern, let expr):
                let v = try await value(expr, env)
                if try !evaluate({ try engine.match(pattern, v, env, binding: false) }) { return false }
            case .available: break
            }
        }
        return true
    }

    private var iterations = 0

    private func loopStep() async throws {
        iterations &+= 1
        if iterations % 128 == 0 { await Task.yield() }
        try evaluate {}
    }

    private func execute(_ statements: [KEStmt], _ env: KEnv) async throws -> KFlow {
        var deferred: [[KEStmt]] = []
        defer {
            for body in deferred.reversed() { _ = try? evaluate { try engine.exec(body, KEnv(parent: env)) } }
        }
        for statement in statements {
            try evaluate {}
            if case .deferStmt(let body) = statement { deferred.append(body); continue }
            let flow = try await execute(statement, env)
            if case .normal = flow { continue }
            return flow
        }
        return .normal
    }

    private func execute(_ statement: KEStmt, _ env: KEnv) async throws -> KFlow {
        switch statement {
        case .expr(let expr):
            _ = try await value(expr, env)
        case .variable(let decl) where !decl.isComputed:
            let bound: KV
            if let initial = decl.initial { bound = try await value(initial, env, decl.type) } else { bound = .nilValue }
            try evaluate { try engine.bindPattern(decl.pattern, bound, in: env, isLet: decl.isLet, type: decl.type) }
        case .assign(let op, let target, let expr, let line) where expr.isAwaited:
            let result = try await value(expr, env)
            let scope = KEnv(parent: env)
            scope.declare("$awaitedResult", result)
            try evaluate { try engine.assign(op, target, .ident("$awaitedResult", line: line), scope, line) }
        case .returnStmt(let expr, _):
            guard let expr else { return .ret(.void) }
            return .ret(try await value(expr, env, returns))
        case .ifStmt(let tests, let yes, let alternate):
            let scope = KEnv(parent: env)
            if try await conditions(tests, scope) { return try await execute(yes, scope) }
            switch alternate {
            case .block(let body)?: return try await execute(body, KEnv(parent: env))
            case .elseIf(let next)?: return try await execute(next, env)
            case nil: break
            }
        case .guardStmt(let tests, let failure):
            if try await !conditions(tests, env) { return try await execute(failure, KEnv(parent: env)) }
        case .doCatch(let body, let handlers):
            do { return try await execute(body, KEnv(parent: env)) }
            catch is CancellationError { throw CancellationError() }
            catch {
                guard let handler = handlers.first else { throw error }
                let scope = KEnv(parent: env)
                let errorValue: KV
                if let thrown = error as? KEThrown { errorValue = thrown.value }
                else if let failure = error as? KERuntimeError, !failure.message.hasPrefix("This code ran too long") {
                    errorValue = KBuiltins.errorValue(failure.message)
                } else { throw error }
                if case .binding(let name, _)? = handler.pattern { scope.declare(name, errorValue) }
                else { scope.declare("error", errorValue) }
                return try await execute(handler.body, scope)
            }
        case .switchStmt(let subject, let cases):
            let subjectValue = try await value(subject, env)
            var falling = false
            for c in cases {
                let scope = KEnv(parent: env)
                var hit = falling || c.isDefault
                if !hit {
                    for (pattern, condition) in c.patterns {
                        let trial = KEnv(parent: env)
                        if try !evaluate({ try engine.match(pattern, subjectValue, trial, binding: false) }) { continue }
                        if let condition, !engine.truthy(try await value(condition, trial)) { continue }
                        scope.vars = trial.vars
                        hit = true
                        break
                    }
                }
                guard hit else { continue }
                switch try await execute(c.body, scope) {
                case .fall: falling = true
                case .brk(nil): return .normal
                case let result: return result
                }
            }
        case .whileStmt(let tests, let body, let label):
            while true {
                try await loopStep()
                let scope = KEnv(parent: env)
                guard try await conditions(tests, scope) else { break }
                switch try await execute(body, scope) {
                case .brk(let key) where key == nil || key == label: return .normal
                case .cont(let key) where key == nil || key == label: continue
                case .normal: continue
                case let other: return other
                }
            }
        case .repeatWhile(let body, let test, let label):
            repeat {
                try await loopStep()
                switch try await execute(body, KEnv(parent: env)) {
                case .brk(let key) where key == nil || key == label: return .normal
                case .cont(let key) where key == nil || key == label: break
                case .normal: break
                case let other: return other
                }
            } while engine.truthy(try await value(test, env))
        case .forIn(let pattern, let expression, let filter, let body, let label):
            let collection = try await value(expression, env)
            for item in try evaluate({ try engine.sequence(collection) }) {
                try await loopStep()
                let scope = KEnv(parent: env)
                guard try evaluate({ try engine.match(pattern, item, scope, binding: true) }) else { continue }
                if let filter, !engine.truthy(try await value(filter, scope)) { continue }
                switch try await execute(body, scope) {
                case .brk(let key) where key == nil || key == label: return .normal
                case .cont(let key) where key == nil || key == label: continue
                case .normal: continue
                case let other: return other
                }
            }
        default:
            return try evaluate { try engine.exec1(statement, env) }
        }
        return .normal
    }
}

private extension KEExpr {
    var containsCall: Bool {
        switch self {
        case .call: return true
        case .member(let base, _, _), .postfix(_, let base), .optionalChain(let base): return base.containsCall
        default: return false
        }
    }

    var isAwaited: Bool {
        switch self {
        case .awaitExpr: return true
        case .tryExpr(_, let inner), .postfix(_, let inner), .prefix(_, let inner),
             .member(let inner, _, _), .optionalChain(let inner): return inner.isAwaited
        case .call(let callee, let args, _): return callee.isAwaited || args.contains { $0.value.isAwaited }
        case .binary(_, let a, let b, _): return a.isAwaited || b.isAwaited
        case .ternary(let condition, let a, let b): return condition.isAwaited || a.isAwaited || b.isAwaited
        case .array(let items): return items.contains { $0.isAwaited }
        case .tuple(let items): return items.contains { $0.1.isAwaited }
        default: return false
        }
    }
}
