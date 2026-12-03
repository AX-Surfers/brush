import Cocoa

// 휴대폰을 트랙패드로 쓰기.
// 손가락 동작은 휴대폰(phone.html)이 가려내고, 여기서는 받은 일을 순서대로 마우스·스크롤·키로 바꾼다.

// MARK: - 휴대폰이 시키는 일

enum PadOp: Equatable {
    enum Swipe: String { case left, right, up, down }
    case touch                                  // 손가락을 댔다 (흐르던 스크롤을 멈춘다)
    case move(dx: Double, dy: Double)
    case down(right: Bool, fresh: Bool)         // fresh: 앞의 클릭과 이어 세지 않는다 (톡 치고 끌기)
    case up(right: Bool)
    case click(right: Bool)
    case middleClick
    case lookUp
    case scroll(dx: Double, dy: Double)
    case scrollEnd(vx: Double, vy: Double)      // 손을 뗄 때의 빠르기 (밀리초당)
    case zoom(bigger: Bool)
    case swipe(Swipe)

    init?(_ a: [Any]) {
        guard let name = a.first as? String else { return nil }
        func n(_ i: Int, _ limit: Double) -> Double? {
            guard a.indices.contains(i), let v = (a[i] as? NSNumber)?.doubleValue, v.isFinite else { return nil }
            return max(-limit, min(limit, v))
        }
        switch name {
        case "t": self = .touch
        case "m": guard let x = n(1, 4000), let y = n(2, 4000) else { return nil }; self = .move(dx: x, dy: y)
        case "d": guard let b = n(1, 1), let f = n(2, 1) else { return nil }; self = .down(right: b == 1, fresh: f == 1)
        case "u": guard let b = n(1, 1) else { return nil }; self = .up(right: b == 1)
        case "c": guard let b = n(1, 1) else { return nil }; self = .click(right: b == 1)
        case "M": self = .middleClick
        case "l": self = .lookUp
        case "s": guard let x = n(1, 4000), let y = n(2, 4000) else { return nil }; self = .scroll(dx: x, dy: y)
        case "S": guard let x = n(1, 12), let y = n(2, 12) else { return nil }; self = .scrollEnd(vx: x, vy: y)
        case "z": guard let v = n(1, 1), v != 0 else { return nil }; self = .zoom(bigger: v > 0)
        case "w": guard a.count > 1, let d = (a[1] as? String).flatMap(Swipe.init(rawValue:)) else { return nil }; self = .swipe(d)
        default: return nil
        }
    }
}

struct PadPacket: Equatable {
    let session: String  // 페이지를 새로 열 때마다 바뀐다
    let number: Int      // 0부터 하나씩
    let ops: [PadOp]
}

// MARK: - 순서 맞추기
// 빨리 보내려고 여러 묶음을 동시에 보내므로 순서가 뒤바뀌어 도착할 수 있다. 누름보다 뗌이 먼저 처리되면 안 된다.

struct PadOrder {
    private var session = ""
    private var expected = 0
    private var waiting: [Int: (at: Double, ops: [PadOp])] = [:]
    private let patience = 250.0  // 빠진 묶음을 이만큼 기다리고 포기한다

    var isWaiting: Bool { !waiting.isEmpty }

    mutating func add(_ p: PadPacket, now: Double) -> [PadOp] {
        if p.session != session { (session, expected, waiting) = (p.session, 0, [:]) }
        // 번호가 많이 건너뛰어도 받는다 — 손쉬운 사용을 허용하기 전에 보낸 묶음은 여기까지 오지 않는다. 빈 번호는 ready가 기다렸다 넘어간다.
        guard p.number >= expected, waiting.count < 500, waiting[p.number] == nil else { return ready(now: now) }
        waiting[p.number] = (now, p.ops)
        return ready(now: now)
    }

    /// 기다리던 것을 버린다. 버린 묶음이 다시 와도 실행하지 않는다.
    mutating func discard() {
        if let last = waiting.keys.max() { expected = last + 1 }
        waiting = [:]
    }

    mutating func ready(now: Double) -> [PadOp] {
        var out: [PadOp] = []
        while !waiting.isEmpty {
            if let next = waiting.removeValue(forKey: expected) {
                out += next.ops
                expected += 1
            } else if let oldest = waiting.values.map(\.at).min(), now - oldest > patience, let k = waiting.keys.min() {
                expected = k
            } else { break }
        }
        return out
    }
}

// MARK: - 맥에 내보내는 일 (셀프테스트에서는 기록만 한다)

protocol PadOutput: AnyObject {
    var cursor: CGPoint { get }
    var displays: [CGRect] { get }
    func mouse(_ type: CGEventType, at p: CGPoint, button: CGMouseButton, clicks: Int, dx: Int, dy: Int)
    func scroll(dx: Int, dy: Int, phase: Int, momentum: Int)
    func key(_ code: CGKeyCode, _ flags: CGEventFlags, toFrontApp: Bool)
}

// MARK: - 트랙패드

final class PadDriver {
    private weak var output: PadOutput?
    private var order = PadOrder()
    private var pending = CGVector.zero           // 아직 안 움직인 거리. 몇 번에 나눠 움직여 뚝뚝 끊기지 않게 한다
    private var position = CGPoint.zero
    private var movedAt = -Double.infinity
    private var held: Set<Int> = []               // 0 왼쪽, 1 오른쪽
    private var clicks = 1
    private var lastDown: (at: Double, p: CGPoint, right: Bool)?
    private var scrolling = false
    private var momentum: (vx: Double, vy: Double)?
    private var rest = CGVector.zero              // 1점보다 작은 스크롤 나머지
    private var lastTick = 0.0
    private(set) var lastPacket = -Double.infinity

    init(output: PadOutput) { self.output = output }

    var isBusy: Bool { pending != .zero || momentum != nil || order.isWaiting || !held.isEmpty }
    var isHolding: Bool { !held.isEmpty }

    func receive(_ p: PadPacket, now: Double) {
        if !isBusy { lastTick = now }
        lastPacket = now
        for op in order.add(p, now: now) { run(op, now: now) }
    }

    /// 1초에 120번
    func tick(now: Double) {
        for op in order.ready(now: now) { run(op, now: now) }
        let dt = max(0, min(50, now - lastTick))
        lastTick = now
        if pending != .zero {
            let k = 1 - exp(-dt / 14)
            let far = hypot(pending.dx, pending.dy) > 0.6
            step(far ? pending.dx * k : pending.dx, far ? pending.dy * k : pending.dy, now: now)
        }
        if let m = momentum {
            let decay = exp(-dt / 325)
            emitScroll(m.vx * dt, m.vy * dt, phase: 0, momentum: 2)
            momentum = (m.vx * decay, m.vy * decay)
            if hypot(m.vx, m.vy) < 0.03 { stopMomentum() }
        }
    }

    /// 휴대폰이 사라졌거나 끌 때 — 마우스가 눌린 채 남으면 안 된다
    func releaseAll(now: Double) {
        order.discard()
        pending = .zero
        for b in held.sorted() { button(up: true, right: b == 1, now: now) }
        stopMomentum()
        if scrolling { endScrollPhase() }
    }

    private func run(_ op: PadOp, now: Double) {
        guard let output else { return }
        switch op {
        case .touch:
            stopMomentum()
        case let .move(dx, dy):
            pending.dx += dx
            pending.dy += dy
        case let .down(right, fresh):
            flush(now: now)
            press(right: right, fresh: fresh, now: now)
        case let .up(right):
            flush(now: now)
            button(up: true, right: right, now: now)
        case let .click(right):
            flush(now: now)
            press(right: right, fresh: false, now: now)
            button(up: true, right: right, now: now)
        case .middleClick:
            flush(now: now)
            sync(now: now)
            output.mouse(.otherMouseDown, at: position, button: .center, clicks: 1, dx: 0, dy: 0)
            output.mouse(.otherMouseUp, at: position, button: .center, clicks: 1, dx: 0, dy: 0)
        case .lookUp:
            flush(now: now)
            output.key(2, [.maskControl, .maskCommand], toFrontApp: true)              // ⌃⌘D 찾아보기
        case let .scroll(dx, dy):
            flush(now: now)
            emitScroll(dx, dy, phase: scrolling ? 2 : 1, momentum: 0)
            scrolling = true
        case let .scrollEnd(vx, vy):
            if scrolling { endScrollPhase() }
            if hypot(vx, vy) > 0.15 {
                momentum = (vx, vy)
                lastTick = now
                output.scroll(dx: 0, dy: 0, phase: 0, momentum: 1)
            }
        case let .zoom(bigger):
            output.key(bigger ? 24 : 27, .maskCommand, toFrontApp: true)               // ⌘= / ⌘-
        case let .swipe(d):
            // 손가락을 왼쪽으로 밀면 오른쪽 화면이 온다 (맥 트랙패드와 같게)
            let code: CGKeyCode = [.left: 124, .right: 123, .up: 126, .down: 125][d]!
            output.key(code, [.maskControl, .maskNumericPad, .maskSecondaryFn], toFrontApp: false)
        }
    }

    // MARK: 마우스

    private func sync(now: Double) {
        // 실제 마우스를 만졌을 수 있으니 잠깐 쉬었으면 지금 자리를 다시 읽는다
        if now - movedAt > 200, let output { position = output.cursor }
        movedAt = now
    }

    private func flush(now: Double) { if pending != .zero { step(pending.dx, pending.dy, now: now) } }

    private func step(_ dx: Double, _ dy: Double, now: Double) {
        guard let output else { return }
        sync(now: now)
        pending.dx -= dx
        pending.dy -= dy
        if hypot(pending.dx, pending.dy) < 0.01 { pending = .zero }
        let before = position
        position = PadDriver.clamp(CGPoint(x: position.x + dx, y: position.y + dy), from: before, in: output.displays)
        let type: CGEventType = held.contains(0) ? .leftMouseDragged : held.contains(1) ? .rightMouseDragged : .mouseMoved
        output.mouse(type, at: position, button: held.contains(1) && !held.contains(0) ? .right : .left, clicks: held.isEmpty ? 0 : clicks,
                     dx: Int((position.x - before.x).rounded()), dy: Int((position.y - before.y).rounded()))
    }

    /// 화면이 여러 개면 옆 화면으로 넘어가고, 화면이 없는 곳으로는 못 나간다
    static func clamp(_ p: CGPoint, from old: CGPoint, in displays: [CGRect]) -> CGPoint {
        if displays.contains(where: { $0.contains(p) }) { return p }
        guard let home = displays.first(where: { $0.contains(old) }) ?? displays.first else { return old }
        return CGPoint(x: max(home.minX, min(home.maxX - 1, p.x)), y: max(home.minY, min(home.maxY - 1, p.y)))
    }

    private func press(right: Bool, fresh: Bool, now: Double) {
        guard let output, !held.contains(right ? 1 : 0) else { return }
        sync(now: now)
        if !fresh, let l = lastDown, l.right == right, now - l.at < 700, hypot(l.p.x - position.x, l.p.y - position.y) < 8, clicks < 3 {
            clicks += 1  // 두 번 클릭, 세 번 클릭
        } else { clicks = 1 }
        lastDown = (now, position, right)
        held.insert(right ? 1 : 0)
        output.mouse(right ? .rightMouseDown : .leftMouseDown, at: position, button: right ? .right : .left, clicks: clicks, dx: 0, dy: 0)
    }

    private func button(up: Bool, right: Bool, now: Double) {
        guard let output, held.remove(right ? 1 : 0) != nil else { return }
        sync(now: now)
        output.mouse(right ? .rightMouseUp : .leftMouseUp, at: position, button: right ? .right : .left, clicks: clicks, dx: 0, dy: 0)
    }

    // MARK: 스크롤

    private func emitScroll(_ dx: Double, _ dy: Double, phase: Int, momentum: Int) {
        rest.dx += dx
        rest.dy += dy
        let x = Int(rest.dx), y = Int(rest.dy)
        if x == 0 && y == 0 && phase != 1 { return }
        rest.dx -= Double(x)
        rest.dy -= Double(y)
        output?.scroll(dx: x, dy: y, phase: phase, momentum: momentum)
    }

    private func endScrollPhase() {
        scrolling = false
        rest = .zero
        output?.scroll(dx: 0, dy: 0, phase: 4, momentum: 0)
    }

    private func stopMomentum() {
        guard momentum != nil else { return }
        momentum = nil
        rest = .zero
        output?.scroll(dx: 0, dy: 0, phase: 0, momentum: 3)
    }
}

// MARK: - 진짜 맥에 내보내기

final class SystemPadOutput: PadOutput {
    private let source = CGEventSource(stateID: .hidSystemState)
    /// 브러시가 앞에 있으면 쓰던 앱을 먼저 앞으로 보낸다
    var whenFront: ((@escaping () -> Void) -> Void)?

    var cursor: CGPoint { CGEvent(source: nil)?.location ?? .zero }

    var displays: [CGRect] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16), n: UInt32 = 0
        CGGetActiveDisplayList(16, &ids, &n)
        return ids.prefix(Int(n)).map(CGDisplayBounds)
    }

    func mouse(_ type: CGEventType, at p: CGPoint, button: CGMouseButton, clicks: Int, dx: Int, dy: Int) {
        guard let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: button) else { return }
        e.flags = []  // ⌃가 섞이면 맥이 오른쪽 클릭으로 본다
        e.setIntegerValueField(.mouseEventClickState, value: Int64(clicks))
        e.setIntegerValueField(.mouseEventDeltaX, value: Int64(dx))
        e.setIntegerValueField(.mouseEventDeltaY, value: Int64(dy))
        e.post(tap: .cghidEventTap)
    }

    func scroll(dx: Int, dy: Int, phase: Int, momentum: Int) {
        guard let e = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: Int32(dy), wheel2: Int32(dx), wheel3: 0) else { return }
        e.flags = []
        e.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        e.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase))
        e.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(momentum))
        e.post(tap: .cghidEventTap)
    }

    /// 키를 보내고 나면 맥은 ⌃·⌘가 계속 눌린 것으로 안다. 그러면 다음 클릭이 오른쪽 클릭이 되므로 꼭 풀어 준다.
    static func clearModifiers() {
        guard let e = CGEvent(source: CGEventSource(stateID: .hidSystemState)) else { return }
        e.type = .flagsChanged
        e.flags = []
        e.post(tap: .cghidEventTap)
    }

    /// 정해진 몇 가지 키만 보낸다 (⌃화살표, ⌘+, ⌘-, ⌃⌘D). 휴대폰이 아무 키나 고를 수는 없다.
    func key(_ code: CGKeyCode, _ flags: CGEventFlags, toFrontApp: Bool) {
        let press = { [source] in
            for down in [true, false] {
                guard let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { break }
                e.flags = flags
                e.post(tap: .cghidEventTap)
            }
            SystemPadOutput.clearModifiers()
        }
        if toFrontApp, let whenFront { whenFront(press) } else { press() }
    }
}

// MARK: - 시계까지 묶은 것

final class Trackpad {
    private let output = SystemPadOutput()
    private let driver: PadDriver
    private var timer: Timer?
    private static func now() -> Double { ProcessInfo.processInfo.systemUptime * 1000 }

    init(whenFront: @escaping (@escaping () -> Void) -> Void) {
        driver = PadDriver(output: output)
        output.whenFront = whenFront
    }

    func receive(_ p: PadPacket) {
        driver.receive(p, now: Trackpad.now())
        run()
    }

    /// 휴대폰이 0.5초마다 '지금 누르고 있는지'를 알려 준다. 뗐다는 신호가 사라졌을 때를 위한 것.
    func phoneSays(holding: Bool) {
        if !holding, driver.isHolding, Trackpad.now() - driver.lastPacket > 600 { stop() }
        heard = Trackpad.now()
    }

    /// 켤 때 한 번 — 예전 버전이 남긴 키 상태를 푼다
    static func cleanStart() { if AXIsProcessTrusted() { SystemPadOutput.clearModifiers() } }

    func stop() { driver.releaseAll(now: Trackpad.now()) }

    private var heard = 0.0

    private func run() {
        heard = Trackpad.now()
        guard timer == nil, driver.isBusy else { return }
        let t = Timer(timeInterval: 1 / 120, repeats: true) { [weak self] _ in
            guard let self else { return }
            let now = Trackpad.now()
            if self.driver.isHolding && now - self.heard > 2000 { self.stop() }  // 휴대폰 연결이 끊겼다
            self.driver.tick(now: now)
            if !self.driver.isBusy {
                self.timer?.invalidate()
                self.timer = nil
            }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }
}
