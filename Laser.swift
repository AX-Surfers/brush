import Cocoa
import CoreImage
import Network
import Security

// 휴대폰을 레이저포인터로 쓰기.
// 맥이 작은 웹페이지(phone.html)를 열어 두고, 휴대폰이 같은 와이파이에서 그 페이지로 움직임을 보낸다.
// 휴대폰에 앱을 깔 필요가 없고 인터넷도 거치지 않는다.

// MARK: - 휴대폰이 보내는 말

struct PhoneMessage: Equatable {
    enum Kind: String { case ping, move, aim, off, color, screen, prev, next, click, freeze, pad }
    let client: String
    let kind: Kind
    let x: CGFloat  // 화면 폭을 1로 본 값. 오른쪽이 +
    let y: CGFloat  // 화면 폭을 1로 본 값. 아래쪽이 +
    let time: Double         // 휴대폰 시각 (밀리초)
    let samples: [AimSample] // 가리키기는 여러 위치를 한 번에 보낸다
    let why: String          // 손을 뗀 까닭 (기록용)
    let pad: PadPacket?      // 트랙패드 동작
    let holding: Bool        // 트랙패드로 마우스를 누르고 있는 중

    init?(json: Data) {
        guard let o = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let c = o["c"] as? String, (8...64).contains(c.utf8.count),
              let k = (o["k"] as? String).flatMap(Kind.init(rawValue:)),
              let x = (o["x"] as? NSNumber)?.doubleValue, let y = (o["y"] as? NSNumber)?.doubleValue,
              x.isFinite, y.isFinite else { return nil }
        client = c
        kind = k
        self.x = CGFloat(max(-10, min(10, x)))
        self.y = CGFloat(max(-10, min(10, y)))
        time = (o["t"] as? NSNumber)?.doubleValue ?? 0
        holding = (o["h"] as? NSNumber)?.intValue == 1
        if k == .pad {
            guard let session = o["i"] as? String, (1...40).contains(session.utf8.count),
                  let q = o["q"] as? NSNumber, q.doubleValue >= 0, q.doubleValue < 1e9,
                  let list = o["e"] as? [[Any]], list.count <= 256 else { return nil }
            pad = PadPacket(session: session, number: q.intValue, ops: list.compactMap(PadOp.init))
        } else { pad = nil }
        why = String(((o["why"] as? String) ?? "").filter { $0.isASCII && $0.isLetter }.prefix(20))
        samples = ((o["s"] as? [[NSNumber]]) ?? []).prefix(64).compactMap { v in
            guard v.count == 3, v.allSatisfy({ $0.doubleValue.isFinite }) else { return nil }
            return AimSample(t: v[0].doubleValue, x: max(-10, min(10, v[1].doubleValue)), y: max(-10, min(10, v[2].doubleValue)))
        }
    }
}

struct AimSample: Equatable {
    let t: Double  // 휴대폰 시각 (밀리초)
    let x: Double
    let y: Double
}

// MARK: - 들쭉날쭉 도착하는 위치를 고른 속도로 이어 그리기
// 와이파이는 위치를 한꺼번에 몰아서 전하거나 늦게 전한다. 도착하는 대로 그리면 점이 멈췄다 튄다.
// 그래서 휴대폰이 붙인 시각을 따라 아주 조금 늦게 그린다. 얼마나 늦출지는 와이파이 상태에 맞춘다.

struct AimPlayback {
    private(set) var samples: [AimSample] = []
    private(set) var delay = 40.0
    private(set) var worstLate = 0.0  // 기록용
    private(set) var worstGap = 0.0   // 기록용 — 휴대폰이 위치를 안 만든 가장 긴 시간
    private(set) var count = 0
    private var offset = Double.infinity  // 맥 시각 - 휴대폰 시각 (가장 빨리 도착한 것 기준)
    private var peak = 0.0
    private var endedAt = -Double.infinity
    private var endedSeen = 0.0

    /// 손을 뗌. 그 전에 보낸 것이 늦게 도착해도 점이 되살아나지 않게 한다.
    mutating func end(at t: Double, now: Double) {
        endedSeen = now
        endedAt = max(endedAt, t, samples.last?.t ?? t)
        samples = []
        offset = .infinity
        worstLate = 0; worstGap = 0; count = 0
    }

    /// 하나라도 받아들였으면 true
    mutating func add(_ new: [AimSample], now: Double) -> Bool {
        var accepted = false
        if now - endedSeen > 3000 { endedAt = -.infinity }  // 시계가 다른 휴대폰으로 바꿔도 쓸 수 있게
        for s in new where s.t > endedAt {
            if !samples.contains(where: { $0.t == s.t }) {
                accepted = true
                count += 1
                offset = min(offset, now - s.t)
                let late = now - s.t - offset
                worstLate = max(worstLate, late)
                peak = max(late, peak * 0.995)
                if let l = samples.last, s.t > l.t { worstGap = max(worstGap, s.t - l.t) }
                let i = samples.lastIndex { $0.t < s.t }.map { $0 + 1 } ?? 0
                samples.insert(s, at: i)
            }
        }
        if samples.count > 120 { samples.removeFirst(samples.count - 120) }
        return accepted
    }

    mutating func position(now: Double) -> (x: Double, y: Double)? {
        delay += (max(30, min(200, peak + 16)) - delay) * 0.03
        return value(at: now - offset - delay)
    }

    /// 휴대폰 시각 t에 가리키던 곳
    func value(at t: Double) -> (x: Double, y: Double)? {
        guard let first = samples.first, let last = samples.last else { return nil }
        if t <= first.t { return (first.x, first.y) }
        if t >= last.t { return (last.x, last.y) }
        let i = samples.firstIndex { $0.t > t }!
        let a = samples[i - 1], b = samples[i], k = (t - a.t) / (b.t - a.t)
        return (a.x + (b.x - a.x) * k, a.y + (b.y - a.y) * k)
    }
}

// MARK: - 점의 위치 계산 (화면과 분리 — 셀프테스트용)

struct LaserMotion {
    var size: NSSize
    var target: NSPoint
    private(set) var isOn = false

    init(size: NSSize) {
        self.size = size
        target = NSPoint(x: size.width / 2, y: size.height / 2)
    }

    mutating func resize(to s: NSSize) {
        size = s
        target = NSPoint(x: s.width / 2, y: s.height / 2)
    }

    mutating func apply(_ m: PhoneMessage) {
        switch m.kind {
        case .move:  // 손가락으로 밀기 — 마지막 자리에서 이어서 움직인다
            isOn = true
            set(target.x + m.x * size.width, target.y - m.y * size.width)
        case .aim:   // 휴대폰으로 가리키기 — 위치는 aim(x:y:)가 정한다
            isOn = true
        case .off:
            isOn = false
        case .ping, .color, .screen, .prev, .next, .click, .freeze, .pad:
            break
        }
    }

    mutating func hide() { isOn = false }

    /// 화면 한가운데 기준
    mutating func aim(x: Double, y: Double) {
        set(size.width / 2 + CGFloat(x) * size.width, size.height / 2 - CGFloat(y) * size.width)
    }

    private mutating func set(_ x: CGFloat, _ y: CGFloat) {
        target = NSPoint(x: max(0, min(size.width, x)), y: max(0, min(size.height, y)))
    }
}

// MARK: - 화면 위의 점

final class LaserOverlay {
    private let window: NSWindow
    private let dot = CALayer()
    private let glow = CAGradientLayer()
    private let ring = CALayer()       // 멈춰 있는 동안(=누르면 클릭) 두르는 테두리
    private var frozenUntil: Double?   // 손을 뗀 뒤 점이 멈춰 있는 시간
    private let freezeTime = 3300.0    // 휴대폰이 세는 3초보다 조금 길게
    private var timer: Timer?
    private var position = NSPoint.zero
    private var wasOn = false
    private var playback = AimPlayback()
    private var lastTick = 0.0
    private var started = 0.0
    private var releasedAt = -Double.infinity
    private static func now() -> Double { ProcessInfo.processInfo.systemUptime * 1000 }
    private var lastMessage = Date.distantPast
    private var motion: LaserMotion
    private var displayID: CGDirectDisplayID
    private(set) var isGreen = false

    init() {
        let screen = LaserOverlay.defaultScreen()
        displayID = screen.displayID
        motion = LaserMotion(size: screen.frame.size)
        window = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)  // 브러시 그림보다 위
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        let view = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
        view.wantsLayer = true
        window.contentView = view

        glow.type = .radial
        glow.startPoint = CGPoint(x: 0.5, y: 0.5)
        glow.endPoint = CGPoint(x: 1, y: 1)
        dot.addSublayer(glow)
        ring.borderWidth = 3
        ring.isHidden = true
        dot.addSublayer(ring)
        dot.opacity = 0
        view.layer?.addSublayer(dot)
        fit()
        paint()
        window.orderFrontRegardless()
    }

    // 강의 때는 보통 노트북에 빔프로젝터를 꽂으므로 외부 화면이 있으면 그쪽이 기본
    private static func defaultScreen() -> NSScreen {
        NSScreen.screens.first { CGDisplayIsBuiltin($0.displayID) == 0 } ?? NSScreen.main ?? NSScreen.screens[0]
    }

    private func fit() {
        // 뒷자리에서도 보이게 화면 크기에 맞춰 키운다 (빛 번짐까지 포함한 지름)
        let side = max(56, motion.size.height * 0.065)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dot.bounds = CGRect(x: 0, y: 0, width: side, height: side)
        glow.frame = dot.bounds
        ring.frame = dot.bounds.insetBy(dx: side * 0.12, dy: side * 0.12)
        ring.cornerRadius = ring.frame.width / 2
        CATransaction.commit()
        position = motion.target
    }

    private func paint() {
        let c = isGreen ? NSColor(srgbRed: 0.05, green: 0.88, blue: 0.3, alpha: 1) : NSColor(srgbRed: 1, green: 0.08, blue: 0.08, alpha: 1)
        // 가운데 또렷한 점 + 둘레로 번지는 빛
        glow.colors = [NSColor.white.withAlphaComponent(0.95).cgColor, c.cgColor, c.cgColor,
                       c.withAlphaComponent(0.4).cgColor, c.withAlphaComponent(0).cgColor]
        ring.borderColor = c.cgColor
        glow.locations = [0, 0.12, 0.26, 0.34, 0.7]
    }

    func handle(_ m: PhoneMessage) {
        lastMessage = Date()
        switch m.kind {
        case .color:
            isGreen.toggle()
            paint()
        case .screen:
            let all = NSScreen.screens
            let i = all.firstIndex { $0.displayID == displayID } ?? -1
            show(on: all[(i + 1) % all.count])
        case .aim:
            guard playback.add(m.samples, now: LaserOverlay.now()) else { return }
            motion.apply(m)
            unfreeze()
            if !wasOn {
                placeAim()
                appear()
            }
        case .freeze:  // 손을 뗐다 — 점을 그 자리에 잠깐 세워 두어 한 손으로 클릭할 수 있게
            guard wasOn else { return }
            log(m.why)
            // 손을 떼는 순간 휴대폰이 흔들리므로 그 직전에 가리키던 곳에 세운다
            if let p = playback.value(at: m.time - 120) { motion.aim(x: p.x, y: p.y) }
            playback.end(at: m.time, now: LaserOverlay.now())
            frozenUntil = LaserOverlay.now() + freezeTime
            setRing(true)
        default:
            if m.kind == .move { unfreeze() }
            if m.kind == .move || m.kind == .off {
                if m.kind == .off { log(m.why) }
                playback.end(at: m.kind == .off ? m.time : -.infinity, now: LaserOverlay.now())
            }
            motion.apply(m)
            if motion.isOn && !wasOn { appear() }
            if !motion.isOn && wasOn { disappear() }
        }
    }

    private func unfreeze() {
        guard frozenUntil != nil else { return }
        frozenUntil = nil
        started = LaserOverlay.now()
        setRing(false)
    }

    private func setRing(_ shown: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ring.isHidden = !shown
        CATransaction.commit()
    }

    /// 클릭할 자리 (맥 전체 좌표). 점이 보이거나 막 사라졌을 때만 — 어디를 누르는지 모르는 채 눌리면 안 된다.
    func clickPoint() -> CGPoint? {
        guard wasOn || LaserOverlay.now() - releasedAt < 700 else { return nil }
        if frozenUntil != nil { frozenUntil = LaserOverlay.now() + freezeTime }  // 이어서 또 누를 수 있게
        return clickLocation(dot: frozenUntil != nil ? motion.target : position, screen: window.frame, primaryTop: NSScreen.screens[0].frame.maxY)
    }

    /// 어디가 눌렸는지 보이게 동그라미가 퍼진다
    func showClick() {
        let ring = CAShapeLayer()
        ring.path = CGPath(ellipseIn: CGRect(x: -26, y: -26, width: 52, height: 52), transform: nil)
        ring.position = position
        ring.fillColor = nil
        ring.strokeColor = (isGreen ? NSColor.systemGreen : NSColor.systemRed).cgColor
        ring.lineWidth = 5
        ring.opacity = 0
        window.contentView?.layer?.addSublayer(ring)
        window.orderFrontRegardless()
        let grow = CABasicAnimation(keyPath: "transform.scale"), fade = CABasicAnimation(keyPath: "opacity")
        (grow.fromValue, grow.toValue) = (0.3, 1.2)
        (fade.fromValue, fade.toValue) = (1, 0)
        let both = CAAnimationGroup()
        both.animations = [grow, fade]
        both.duration = 0.45
        ring.add(both, forKey: nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { ring.removeFromSuperlayer() }
    }

    /// 모니터를 꽂거나 뺐을 때
    func screensChanged() {
        show(on: NSScreen.screens.first { $0.displayID == displayID } ?? LaserOverlay.defaultScreen())
    }

    private func show(on screen: NSScreen) {
        displayID = screen.displayID
        window.setFrame(screen.frame, display: true)
        motion.resize(to: screen.frame.size)
        if frozenUntil != nil {
            motion.hide()
            disappear()
        }
        releasedAt = -.infinity
        fit()
        place()
    }

    private func appear() {
        wasOn = true
        started = LaserOverlay.now()
        lastTick = started
        position = motion.target  // 이전 자리에서 날아오지 않게
        place()
        window.orderFrontRegardless()
        dot.opacity = 1
        guard timer == nil else { return }
        let t = Timer(timeInterval: 1 / 120, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)  // 메뉴가 열려 있어도 움직이게
        timer = t
    }

    private func disappear() {
        wasOn = false
        frozenUntil = nil
        setRing(false)
        releasedAt = LaserOverlay.now()
        dot.opacity = 0  // 기본 애니메이션(0.25초)으로 흐려진다
        timer?.invalidate()
        timer = nil
    }

    private func tick() {
        // 휴대폰이 꺼지거나 와이파이가 끊기면 점이 화면에 남지 않게
        let lost = Date().timeIntervalSince(lastMessage) > 2
        if lost || frozenUntil.map({ LaserOverlay.now() > $0 }) == true {
            if lost { log("lost") }
            playback.end(at: -.infinity, now: LaserOverlay.now())
            motion.hide()
            disappear()
            return
        }
        let now = LaserOverlay.now()
        let k = 1 - exp(-(now - lastTick) / (playback.samples.isEmpty ? 28 : 10))  // 가리키기는 이미 고르므로 살짝만
        lastTick = now
        placeAim()
        position.x += (motion.target.x - position.x) * k
        position.y += (motion.target.y - position.y) * k
        place()
    }

    private func placeAim() {
        if let p = playback.position(now: LaserOverlay.now()) { motion.aim(x: p.x, y: p.y) }
    }

    /// 끊김의 원인을 나중에 확인할 수 있게 가리키기 한 번마다 한 줄 남긴다 (개인정보 없음)
    private func log(_ why: String) {
        guard wasOn, playback.count > 0 else { return }
        let seconds = max(0.001, (LaserOverlay.now() - started) / 1000)
        LaserOverlay.write(String(format: "%.1f초  초당 %.0f개  가장 늦은 도착 %.0fms  가장 긴 빈틈 %.0fms  늦춤 %.0fms  끝: %@",
                          seconds, Double(playback.count) / seconds,
                          playback.worstLate, playback.worstGap, playback.delay, why.isEmpty ? "-" : why))
    }

    static func write(_ text: String) {
        let line = ISO8601DateFormatter().string(from: Date()) + "  " + text + "\n"
        guard let dir = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first?.appendingPathComponent("Logs") else { return }
        let file = dir.appendingPathComponent("Brush-laser.log")
        if let size = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? Int, size > 200_000 { return }
        if let h = try? FileHandle(forWritingTo: file) {
            h.seekToEndOfFile()
            h.write(Data(line.utf8))
            try? h.close()
        } else { try? Data(line.utf8).write(to: file) }
    }

    private func place() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dot.position = position
        CATransaction.commit()
    }

    func close() {
        timer?.invalidate()
        timer = nil
        window.orderOut(nil)
    }
}

/// 점의 자리(왼쪽 아래가 0)를 마우스 좌표(첫 번째 화면의 왼쪽 위가 0)로
func clickLocation(dot: NSPoint, screen: NSRect, primaryTop: CGFloat) -> CGPoint {
    let x = min(max(screen.minX + dot.x, screen.minX), screen.maxX - 1)
    let y = min(max(primaryTop - (screen.minY + dot.y), primaryTop - screen.maxY), primaryTop - screen.minY - 1)
    return CGPoint(x: x, y: y)
}

extension NSScreen {
    var displayID: CGDirectDisplayID {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }
}

// MARK: - 클릭

enum PhoneClick {
    static func click(at p: CGPoint) {
        let source = CGEventSource(stateID: .hidSystemState)
        func post(_ type: CGEventType) {
            guard let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: .left) else { return }
            e.flags = []  // 맥에서 ⌘ 등을 누르고 있어도 섞이지 않게
            if type != .mouseMoved { e.setIntegerValueField(.mouseEventClickState, value: 1) }
            e.post(tap: .cghidEventTap)
        }
        post(.mouseMoved)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
            post(.leftMouseDown)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) { post(.leftMouseUp) }
        }
    }
}

// MARK: - 장표 넘기기

/// ← → 키를 대신 눌러 준다. 키노트·파워포인트·구글 슬라이드·PDF가 모두 이 키로 넘어간다.
/// 여기서는 이 두 키만 보낸다. (트랙패드가 보내는 키는 Trackpad.swift 에 정해 둔 것뿐이다)
final class SlideKeys {
    private var lastApp: NSRunningApplication?  // 브러시 말고 마지막으로 쓰던 앱 (= 장표)
    private var observer: NSObjectProtocol?
    private var waiting: [() -> Void] = []

    init() {
        remember(NSWorkspace.shared.frontmostApplication)
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            self?.remember(n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)
        }
    }

    deinit { if let observer { NSWorkspace.shared.notificationCenter.removeObserver(observer) } }

    private func remember(_ app: NSRunningApplication?) {
        if let app, app.processIdentifier != getpid() { lastApp = app }
    }

    static var isAllowed: Bool { AXIsProcessTrusted() }

    /// 맥의 허용 창과 설정 화면을 연다
    static func askPermission() {
        _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") { NSWorkspace.shared.open(url) }
    }

    func turn(next: Bool) {
        guard SlideKeys.isAllowed else { return }
        whenFront { [weak self] in self?.press(next) }
    }

    /// QR 창을 닫은 뒤, 쓰던 앱을 다시 앞으로
    func giveBack() { whenFront {} }

    /// 쓰던 앱이 앞에 있을 때 실행한다
    func whenFront(_ action: @escaping () -> Void) {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid(), let app = lastApp, !app.isTerminated else {
            action()
            return
        }
        // 브러시로 그리는 중이거나 QR 창을 막 닫았으면 키가 브러시로 온다 → 장표 앱을 앞으로 보낸 뒤 누른다
        waiting.append(action)
        guard waiting.count == 1 else { return }
        if #available(macOS 14, *) {
            NSApp.yieldActivation(to: app)
            app.activate(from: .current, options: [])
        } else {
            app.activate(options: .activateIgnoringOtherApps)
        }
        flush(to: app, tries: 40)
    }

    private func flush(to app: NSRunningApplication, tries: Int) {
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier {
            let todo = waiting
            waiting = []
            for f in todo { f() }
        } else if tries > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { [weak self] in self?.flush(to: app, tries: tries - 1) }
        } else {
            waiting = []
        }
    }

    private func press(_ next: Bool) {
        let source = CGEventSource(stateID: .hidSystemState)
        for down in [true, false] {
            guard let e = CGEvent(keyboardEventSource: source, virtualKey: next ? 124 : 123, keyDown: down) else { break }
            e.flags = [.maskNumericPad, .maskSecondaryFn]  // 진짜 화살표 키와 같게. 맥에서 ⌥ 등을 누르고 있어도 섞이지 않는다
            e.post(tap: .cghidEventTap)
        }
        SystemPadOutput.clearModifiers()
    }
}

// MARK: - 아주 작은 웹서버 (GET 페이지 하나 + POST 움직임 하나)

struct HTTPRequest {
    let method: String
    let path: String
    let body: Data

    enum Parse { case needMore, bad, done(HTTPRequest, rest: Data) }

    static func parse(_ buffer: Data) -> Parse {
        guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else { return buffer.count > 16_384 ? .bad : .needMore }
        guard let head = String(data: buffer[buffer.startIndex..<end.lowerBound], encoding: .utf8) else { return .bad }
        let lines = head.components(separatedBy: "\r\n")
        let first = lines[0].split(separator: " ")
        guard first.count == 3, first[2].hasPrefix("HTTP/1.") else { return .bad }
        var length = 0
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { return .bad }
            let name = line[..<colon].lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if name == "transfer-encoding" { return .bad }
            if name == "content-length" {
                guard let n = Int(value), (0...4096).contains(n) else { return .bad }
                length = n
            }
        }
        guard buffer.endIndex - end.upperBound >= length else { return .needMore }
        let bodyEnd = end.upperBound + length
        let path = first[1].split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? "/"
        return .done(HTTPRequest(method: String(first[0]), path: path, body: Data(buffer[end.upperBound..<bodyEnd])),
                     rest: Data(buffer[bodyEnd...]))
    }
}

final class HTTPLink {
    private let connection: NWConnection
    private var buffer = Data()
    private let respond: (HTTPRequest) -> (status: String, type: String, body: Data)
    private let onClose: (HTTPLink) -> Void

    init(_ c: NWConnection, respond: @escaping (HTTPRequest) -> (status: String, type: String, body: Data),
         onClose: @escaping (HTTPLink) -> Void) {
        connection = c
        self.respond = respond
        self.onClose = onClose
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] s in
            guard let self else { return }
            switch s {
            case .failed, .cancelled: self.onClose(self)
            default: break
            }
        }
        connection.start(queue: .main)
        read()
    }

    func cancel() { connection.cancel() }

    private func read() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, finished, error in
            guard let self else { return }
            if let data { self.buffer.append(data) }
            while true {
                switch HTTPRequest.parse(self.buffer) {
                case .needMore:
                    if finished || error != nil { self.cancel() } else { self.read() }
                    return
                case .bad:
                    self.cancel()
                    return
                case let .done(request, rest):
                    self.buffer = rest
                    self.write(self.respond(request))
                }
            }
        }
    }

    private func write(_ r: (status: String, type: String, body: Data)) {
        var out = Data(("HTTP/1.1 \(r.status)\r\nContent-Type: \(r.type)\r\nContent-Length: \(r.body.count)\r\n"
            + "Cache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nConnection: keep-alive\r\n\r\n").utf8)
        out.append(r.body)
        connection.send(content: out, completion: .contentProcessed { [weak self] e in if e != nil { self?.cancel() } })
    }
}

// MARK: - 누가 조작할 수 있나

/// QR이 강의 화면에 비쳐 수강생이 찍더라도 먼저 연결한 한 대만 조작하게 한다
struct PhoneGate {
    let token: String
    private(set) var owner: String?

    init() {
        let letters = Array("abcdefghjkmnpqrstuvwxyz23456789")
        token = String((0..<14).map { _ in letters.randomElement()! })  // 시스템 난수
    }

    /// 페이지를 열기만 한 것으로는 자리를 차지하지 않는다. 브라우저가 페이지를 미리 열어보는 일이 있어,
    /// 실제로 화면을 누른 휴대폰이 주인이 된다.
    mutating func admit(_ m: PhoneMessage) -> Bool {
        if owner == nil && m.kind != .ping && m.kind != .off { owner = m.client }
        return owner == nil || owner == m.client
    }
}

// MARK: - 서버

final class PhoneServer {
    private(set) var gate = PhoneGate()
    private(set) var port: UInt16 = 0
    private(set) var lastSeen = Date.distantPast
    private var listeners: [NWListener] = []
    private var links: [ObjectIdentifier: HTTPLink] = [:]
    private let page: Data

    var onMessage: ((PhoneMessage) -> Bool)?  // 시킨 일을 했으면 true
    var onReady: (() -> Void)?
    var onFailure: ((String) -> Void)?
    var extraState: (() -> (screens: Int, color: String))?

    init(page: Data) { self.page = page }

    func start() {
        // 휴대폰이 맥을 클릭할 수 있으므로 암호화된 연결만 연다 — 같은 와이파이에서 엿봐도 주소를 알 수 없다.
        // 휴대폰이 움직임 센서를 내주는 것도 암호화된 연결뿐이다.
        guard let identity = SelfSignedIdentity.load(), let sec = sec_identity_create(identity) else {
            onFailure?("암호화된 연결을 만들지 못했습니다. 앱을 다시 켜 주세요.")
            return
        }
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, sec)
        sec_protocol_options_add_tls_application_protocol(tls.securityProtocolOptions, "http/1.1")
        // 번호를 고정해 두면 다음 강의 때 휴대폰이 보안 경고를 다시 띄우지 않는다. 이미 쓰는 중이면 아무 번호나.
        listen(parameters: NWParameters(tls: tls), preferred: 47101) { [weak self] p in
            guard let self else { return }
            guard let p else { self.onFailure?("연결을 열지 못했습니다. 맥의 네트워크 상태를 확인해 주세요."); return }
            self.port = p
            self.onReady?()
        }
    }

    private func listen(parameters: NWParameters, preferred: UInt16?, ready: @escaping (UInt16?) -> Void) {
        (parameters.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options)?.noDelay = true
        parameters.allowLocalEndpointReuse = true
        let wanted = preferred.flatMap(NWEndpoint.Port.init(rawValue:)) ?? .any
        guard let l = try? NWListener(using: parameters, on: wanted) else { ready(nil); return }
        l.newConnectionHandler = { [weak self] in self?.accept($0) }
        l.stateUpdateHandler = { [weak self, weak l] s in
            switch s {
            case .ready: ready(l?.port?.rawValue)
            case .failed:
                l?.cancel()
                if preferred != nil { self?.listen(parameters: parameters, preferred: nil, ready: ready) } else { ready(nil) }
            default: break
            }
        }
        listeners.append(l)
        l.start(queue: .main)
    }

    private func accept(_ c: NWConnection) {
        guard links.count < 48 else { c.cancel(); return }
        let link = HTTPLink(c, respond: { [weak self] in self?.respond($0) ?? ("404 Not Found", "text/plain", Data()) },
                            onClose: { [weak self] in self?.links[ObjectIdentifier($0)] = nil })
        links[ObjectIdentifier(link)] = link
        link.start()
    }

    func respond(_ r: HTTPRequest) -> (status: String, type: String, body: Data) {
        switch (r.method, r.path) {
        case ("GET", "/\(gate.token)/"):
            return ("200 OK", "text/html; charset=utf-8", page)
        case ("POST", "/\(gate.token)/s"):
            guard let m = PhoneMessage(json: r.body) else { return ("400 Bad Request", "text/plain", Data()) }
            guard gate.admit(m) else { return ("409 Conflict", "text/plain", Data()) }
            lastSeen = Date()
            let done = onMessage?(m) ?? false
            let s = extraState?() ?? (screens: 1, color: "red")
            return ("200 OK", "application/json",
                    Data(#"{"done":\#(done),"screens":\#(s.screens),"color":"\#(s.color)","mine":\#(gate.owner == m.client),"keys":\#(SlideKeys.isAllowed)}"#.utf8))
        default:
            return ("404 Not Found", "text/plain", Data())
        }
    }

    /// 새 QR을 만들고 이전 휴대폰은 끊는다
    func reset() {
        gate = PhoneGate()
        lastSeen = .distantPast
        for l in links.values { l.cancel() }
    }

    func stop() {
        for l in listeners { l.cancel() }
        for l in links.values { l.cancel() }
        listeners = []
        links = [:]
    }

    /// 휴대폰이 찾아올 수 있는 이 맥의 주소들 (와이파이·유선). 지금 인터넷에 쓰는 것이 맨 앞.
    static func addresses() -> [String] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return [] }
        defer { freeifaddrs(first) }
        var found: [(name: String, ip: String)] = []
        for p in sequence(first: first, next: { $0?.pointee.ifa_next }) {
            guard let i = p?.pointee, let a = i.ifa_addr, a.pointee.sa_family == UInt8(AF_INET),
                  Int32(i.ifa_flags) & (IFF_UP | IFF_RUNNING) == (IFF_UP | IFF_RUNNING) else { continue }
            let name = String(cString: i.ifa_name)
            guard name.hasPrefix("en") || name.hasPrefix("bridge") else { continue }  // VPN·가상 장치 제외
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(a, socklen_t(a.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: host)
            if !ip.hasPrefix("169.254.") { found.append((name, ip)) }
        }
        return found.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }.map(\.ip)
    }
}

// MARK: - 보안 연결용 인증서
// 휴대폰이 모르는 인증서라 첫 접속 때 경고가 한 번 뜬다. 같은 것을 계속 써야 매번 뜨지 않으므로 파일로 남긴다.

@_silgen_name("SecIdentityCreate")
private func SecIdentityCreate(_ a: CFAllocator?, _ c: SecCertificate, _ k: SecKey) -> Unmanaged<SecIdentity>?

enum SelfSignedIdentity {
    static func load() -> SecIdentity? {
        guard let support = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        else { return make()?.identity }
        let dir = support.appendingPathComponent("Brush", isDirectory: true)
        let keyFile = dir.appendingPathComponent("laser.key"), certFile = dir.appendingPathComponent("laser.cer")
        if let made = (try? FileManager.default.attributesOfItem(atPath: certFile.path))?[.modificationDate] as? Date,
           Date().timeIntervalSince(made) < 330 * 86400,
           let k = try? Data(contentsOf: keyFile), let c = try? Data(contentsOf: certFile),
           let key = importKey(k), let cert = SecCertificateCreateWithData(nil, c as CFData),
           let id = SecIdentityCreate(nil, cert, key)?.takeRetainedValue() { return id }

        guard let new = make() else { return nil }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        FileManager.default.createFile(atPath: keyFile.path, contents: new.key, attributes: [.posixPermissions: 0o600])
        try? new.cert.write(to: certFile)
        return new.identity
    }

    private static let keyType: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits: 256]

    private static func importKey(_ d: Data) -> SecKey? {
        var a = keyType
        a[kSecAttrKeyClass] = kSecAttrKeyClassPrivate
        return SecKeyCreateWithData(d as CFData, a as CFDictionary, nil)
    }

    static func make() -> (identity: SecIdentity, key: Data, cert: Data)? {
        guard let key = SecKeyCreateRandomKey(keyType as CFDictionary, nil),
              let raw = SecKeyCopyExternalRepresentation(key, nil) as Data?,
              let pub = SecKeyCopyPublicKey(key).flatMap({ SecKeyCopyExternalRepresentation($0, nil) as Data? })
        else { return nil }

        func tlv(_ tag: UInt8, _ body: [UInt8]) -> [UInt8] {
            let n = body.count
            let len: [UInt8] = n < 128 ? [UInt8(n)] : n < 256 ? [0x81, UInt8(n)] : [0x82, UInt8(n >> 8), UInt8(n & 255)]
            return [tag] + len + body
        }
        func seq(_ parts: [UInt8]...) -> [UInt8] { tlv(0x30, parts.flatMap { $0 }) }
        func time(_ d: Date) -> [UInt8] {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.timeZone = TimeZone(identifier: "UTC")
            f.dateFormat = "yyMMddHHmmss'Z'"
            return tlv(0x17, Array(f.string(from: d).utf8))
        }
        let ecdsaSHA256 = seq([0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x02])
        let name = seq(tlv(0x31, seq([0x06, 0x03, 0x55, 0x04, 0x03], tlv(0x0c, Array("Brush Laser".utf8)))))
        let publicKey = seq(seq([0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01],
                                [0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07]), tlv(0x03, [0] + pub))
        let extensions = tlv(0xa3, seq(
            seq([0x06, 0x03, 0x55, 0x1d, 0x11], tlv(0x04, seq(tlv(0x82, Array("brush.local".utf8))))),               // 이름
            seq([0x06, 0x03, 0x55, 0x1d, 0x25], tlv(0x04, seq([0x06, 0x08, 0x2b, 6, 1, 5, 5, 7, 3, 1])))))           // 웹서버용
        let serial = tlv(0x02, [0x01] + (0..<8).map { _ in UInt8.random(in: 0...255) })
        let body = seq(tlv(0xa0, [0x02, 0x01, 0x02]), serial, ecdsaSHA256, name,
                       seq(time(Date(timeIntervalSinceNow: -86400)), time(Date(timeIntervalSinceNow: 390 * 86400))),
                       name, publicKey, extensions)
        guard let sig = SecKeyCreateSignature(key, .ecdsaSignatureMessageX962SHA256, Data(body) as CFData, nil) as Data? else { return nil }
        let der = Data(seq(body, ecdsaSHA256, tlv(0x03, [0] + sig)))
        guard let cert = SecCertificateCreateWithData(nil, der as CFData),
              let id = SecIdentityCreate(nil, cert, key)?.takeRetainedValue() else { return nil }
        return (id, raw, der)
    }
}

// MARK: - 연결 안내 창 (QR)

func qrImage(_ text: String, side: CGFloat) -> NSImage? {
    guard let f = CIFilter(name: "CIQRCodeGenerator") else { return nil }
    f.setValue(Data(text.utf8), forKey: "inputMessage")
    f.setValue("M", forKey: "inputCorrectionLevel")
    guard let small = f.outputImage else { return nil }
    let k = (side / small.extent.width).rounded(.down)
    let big = small.transformed(by: CGAffineTransform(scaleX: k, y: k))
    guard let cg = CIContext().createCGImage(big, from: big.extent) else { return nil }
    return NSImage(cgImage: cg, size: big.extent.size)
}

final class ConnectPanel: NSObject, NSWindowDelegate {
    private let window: NSWindow
    private let qr = NSImageView()
    private let message = NSTextField(wrappingLabelWithString: "")
    private let picker = NSPopUpButton()
    private let allow = NSButton(title: "장표 넘기기·클릭 허용하기…", target: nil, action: nil)
    private let allowNote = NSTextField(wrappingLabelWithString: "휴대폰으로 장표를 넘기거나 클릭하려면 허용이 필요합니다.\n허용하지 않아도 레이저포인터는 쓸 수 있습니다.")
    private var urlFor: (String) -> String = { $0 }

    override init() {
        window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 360, height: 480),
                         styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init()
        window.title = "휴대폰 레이저포인터"
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let title = NSTextField(labelWithString: "휴대폰 카메라로 QR을 찍으세요")
        title.font = .systemFont(ofSize: 17, weight: .semibold)
        qr.wantsLayer = true
        qr.layer?.backgroundColor = .white  // 다크 모드에서도 QR이 읽히게
        qr.layer?.cornerRadius = 10
        qr.imageScaling = .scaleNone
        message.alignment = .center
        message.textColor = .secondaryLabelColor
        message.font = .systemFont(ofSize: 13)
        picker.target = self
        picker.action = #selector(pick)

        allow.target = self
        allow.action = #selector(allowTapped)
        allowNote.alignment = .center
        allowNote.textColor = .secondaryLabelColor
        allowNote.font = .systemFont(ofSize: 12)

        let stack = NSStackView(views: [title, qr, picker, message, allowNote, allow])
        stack.orientation = .vertical
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        let root = NSView()
        root.addSubview(stack)
        window.contentView = root
        NSLayoutConstraint.activate([
            qr.widthAnchor.constraint(equalToConstant: 264), qr.heightAnchor.constraint(equalToConstant: 264),
            message.widthAnchor.constraint(equalToConstant: 312),
            allowNote.widthAnchor.constraint(equalToConstant: 312),
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 22),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -22),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -24),
        ])
    }

    var isVisible: Bool { window.isVisible }

    func show(addresses: [String], urlFor: @escaping (String) -> String) {
        self.urlFor = urlFor
        picker.removeAllItems()
        picker.addItems(withTitles: addresses)
        picker.isHidden = addresses.count < 2
        allow.isHidden = SlideKeys.isAllowed
        allowNote.isHidden = SlideKeys.isAllowed
        window.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 2)  // 브러시가 켜져 있어도 보이게
        pick()
        if let root = window.contentView { window.setContentSize(root.fittingSize) }  // 주소 고르는 칸이 있을 때와 없을 때 높이가 다르다
        if !window.isVisible { window.center() }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }

    @objc private func pick() {
        guard let ip = picker.titleOfSelectedItem else {
            qr.image = nil
            message.stringValue = "맥이 와이파이에 연결되어 있지 않습니다.\n와이파이를 연결하거나 휴대폰 핫스팟에 연결한 뒤 다시 열어 주세요."
            return
        }
        let url = urlFor(ip)
        qr.image = qrImage(url, side: 240)
        message.stringValue = "휴대폰에 경고가 나오면 이렇게 넘기세요.\n아이폰: 세부사항 보기 → 이 웹 사이트 방문\n안드로이드: 고급 → 안전하지 않음으로 이동\n\n휴대폰과 맥이 같은 와이파이에 있어야 합니다.\n연결이 안 되면 맥을 휴대폰 핫스팟에 연결해 보세요."
            + (picker.numberOfItems > 1 ? "\n그래도 안 되면 위에서 다른 주소를 고르세요." : "")
    }

    @objc private func allowTapped() {
        window.level = .normal  // 맥의 허용 창을 가리지 않게
        SlideKeys.askPermission()
    }

    func hide() { window.orderOut(nil) }
}

// MARK: - 전체를 묶는 곳 (메뉴바가 이것만 부른다)

final class PhoneLaser {
    private var server: PhoneServer?
    private var overlay: LaserOverlay?
    private var panel: ConnectPanel?
    private let slides = SlideKeys()
    private lazy var trackpad = Trackpad(whenFront: { [weak self] in self?.slides.whenFront($0) })
    private var activity: NSObjectProtocol?
    private var screenObserver: NSObjectProtocol?

    let toggleItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    let reconnectItem = NSMenuItem(title: "휴대폰 새로 연결 (QR 보기)", action: nil, keyEquivalent: "")

    let allowItem = NSMenuItem(title: "장표 넘기기·클릭 허용하기…", action: nil, keyEquivalent: "")

    /// 클릭하는 동안 브러시 창이 클릭을 가로채지 않게 잠깐 비켜 달라고 앱에 부탁한다
    var setBrushClickThrough: ((Bool) -> Void)?
    var brushIsOn: (() -> Bool)?

    var isOn: Bool { server != nil }

    init() {
        toggleItem.target = self
        toggleItem.action = #selector(toggle)
        reconnectItem.target = self
        reconnectItem.action = #selector(reconnect)
        allowItem.target = self
        allowItem.action = #selector(allowSlides)
        refreshMenu()
    }

    @objc private func toggle() { isOn ? turnOff() : turnOn() }

    func turnOn() {
        guard !isOn, let url = Bundle.main.url(forResource: "phone", withExtension: "html"), let page = try? Data(contentsOf: url) else {
            if !isOn { alert("휴대폰용 화면 파일(phone.html)이 없습니다. ./build.sh 로 다시 만들어 주세요.") }
            return
        }
        let s = PhoneServer(page: page)
        let o = LaserOverlay()
        server = s
        overlay = o
        s.onMessage = { [weak self] m in
            guard let self else { return false }
            self.overlay?.handle(m)
            // 휴대폰이 정해졌으면 QR을 바로 치운다 — 강의 화면에 계속 떠 있으면 안 된다
            if self.server?.gate.owner != nil, self.panel?.isVisible == true {
                self.panel?.hide()
                if self.brushIsOn?() != true { self.slides.giveBack() }
            }
            if m.client == self.server?.gate.owner { self.trackpad.phoneSays(holding: m.holding) }
            switch m.kind {
            case .next, .prev: self.slides.turn(next: m.kind == .next)
            case .click: return self.click()
            case .pad:
                guard SlideKeys.isAllowed, let p = m.pad else { return false }
                self.trackpad.receive(p)
            default: break
            }
            return true
        }
        s.extraState = { [weak self] in (NSScreen.screens.count, self?.overlay?.isGreen == true ? "green" : "red") }
        s.onReady = { [weak self, weak s] in
            self?.showPanel()
            // 개발할 때 --laser 로 켜면 QR 대신 주소를 바로 볼 수 있게
            if CommandLine.arguments.contains("--laser"), let s { print("https://127.0.0.1:\(s.port)/\(s.gate.token)/"); fflush(stdout) }
        }
        s.onFailure = { [weak self] text in
            self?.turnOff()
            self?.alert(text)
        }
        // 맥이 '안 쓰는 앱'으로 보고 느리게 돌리면 점이 끊긴다
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical], reason: "phone laser")
        screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) {
            [weak self] _ in self?.overlay?.screensChanged()
        }
        Trackpad.cleanStart()
        s.start()
        refreshMenu()
    }

    private func click() -> Bool {
        let allowed = SlideKeys.isAllowed, point = overlay?.clickPoint()
        LaserOverlay.write("클릭  허용 \(allowed ? "됨" : "안 됨")  점 \(point == nil ? "없음" : "있음")")
        guard allowed, let p = point else { return false }
        overlay?.showClick()
        setBrushClickThrough?(true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { PhoneClick.click(at: p) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.setBrushClickThrough?(false) }
        return true
    }

    func turnOff() {
        trackpad.stop()
        server?.stop()
        overlay?.close()
        panel?.hide()
        server = nil
        overlay = nil
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        activity = nil
        screenObserver = nil
        refreshMenu()
    }

    @objc private func allowSlides() { SlideKeys.askPermission() }

    @objc private func reconnect() {
        guard let server else { return }
        trackpad.stop()
        server.reset()
        showPanel()
    }

    private func showPanel() {
        guard let server else { return }
        let p = panel ?? ConnectPanel()
        panel = p
        let port = server.port, token = server.gate.token
        p.show(addresses: PhoneServer.addresses()) { "https://\($0):\(port)/\(token)/" }
    }

    /// 메뉴를 열 때마다 부른다
    func refreshMenu() {
        let live = server.map { Date().timeIntervalSince($0.lastSeen) < 3 } ?? false
        toggleItem.title = !isOn ? "휴대폰 레이저포인터 켜기" : "휴대폰 레이저포인터 끄기" + (live ? "  (연결됨)" : "  (휴대폰 기다리는 중)")
        reconnectItem.isHidden = !isOn
        allowItem.isHidden = !isOn || SlideKeys.isAllowed
    }

    private func alert(_ text: String) {
        let a = NSAlert()
        a.messageText = "휴대폰 레이저포인터"
        a.informativeText = text
        NSApp.activate(ignoringOtherApps: true)
        a.runModal()
    }
}
