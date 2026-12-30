import GameController
import SwiftUI

// Steering a PTZ camera: a round pad to pan and tilt, buttons to zoom and focus, the presets, and
// the keys Frigate's web view uses. Frigate moves a camera in one of four directions at one speed,
// from the command until STOP, so everything here comes down to "start this" and "stop". A camera
// that can also turn to a point in its picture gets Frigate's click to move and drag to zoom
// (`PTZPointer`).

/// Steers one camera: what it can do, and the command that runs now.
@MainActor @Observable final class PTZSteering {
    enum Command: String {
        case up = "MOVE_UP", down = "MOVE_DOWN", left = "MOVE_LEFT", right = "MOVE_RIGHT"
        case zoomIn = "ZOOM_IN", zoomOut = "ZOOM_OUT", focusIn = "FOCUS_IN", focusOut = "FOCUS_OUT"

        var title: String {
            switch self {
            case .up: L("Move up")
            case .down: L("Move down")
            case .left: L("Move left")
            case .right: L("Move right")
            case .zoomIn: L("Zoom in")
            case .zoomOut: L("Zoom out")
            case .focusIn: L("Focus in")
            case .focusOut: L("Focus out")
            }
        }
    }

    struct Info: Decodable {
        var features: [String]?
        var presets: [String]?
    }

    let conn: ServerConnection
    let camera: String
    private(set) var running: Command?
    private var info: Info?
    /// Taps and drags on the picture steer the camera (`PTZPointer`).
    var pointing = false
    @ObservationIgnored private var stopTimer: Task<Void, Never>?

    init(conn: ServerConnection, camera: String) {
        self.conn = conn
        self.camera = camera
    }

    // Unknown capabilities: show everything but focus, which few cameras have.
    var canMove: Bool { info?.features.map { $0.contains("pt") } ?? true }
    var canZoom: Bool { info?.features.map { $0.contains("zoom") } ?? true }
    var canFocus: Bool { info?.features?.contains("focus") ?? false }
    var presets: [String] { info?.presets ?? [] }
    /// Frigate has said that the camera pans and tilts: its arrows steer without opening PTZ.
    var isKnownToMove: Bool { info?.features?.contains("pt") ?? false }
    /// The camera can turn to a point in its picture.
    var canPoint: Bool { info?.features?.contains("pt-r-fov") ?? false }
    /// It can zoom in on a part of its picture as well. Frigate takes that since 0.18.
    var canPointAndZoom: Bool {
        canPoint && info?.features?.contains("zoom-r") == true && conn.client?.servesPTZDragZoom == true
    }

    func can(_ command: Command) -> Bool {
        switch command {
        case .up, .down, .left, .right: canMove
        case .zoomIn, .zoomOut: canZoom
        case .focusIn, .focusOut: canFocus
        }
    }

    func loadInfo() async {
        guard info == nil, let client = conn.client else { return }
        if let i = try? await client.get(Info.self, "api/\(camera)/ptz/info"), i.features != nil { info = i }
    }

    /// Runs until `stop`.
    func start(_ command: Command) {
        stopTimer?.cancel()
        guard command != running, can(command) else { return }
        if running != nil { send("STOP") }
        running = command
        send(command.rawValue)
    }

    func stop() {
        stopTimer?.cancel()
        guard running != nil else { return }
        running = nil
        send("STOP")
    }

    /// A short move, for what has no "let go": VoiceOver, or a menu command. With `unless` true by
    /// then it goes on until `stop`.
    func step(_ command: Command, unless held: @escaping @MainActor () -> Bool = { false }) {
        start(command)
        stopTimer = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled, !held() else { return }
            self?.stop()
        }
    }

    func go(to preset: String) {
        stop()
        send("preset_\(preset)")
    }

    /// Turns the camera so that this point of the picture (0...1 from its top left) is in the middle.
    func point(at point: CGPoint) {
        stop()
        let (pan, tilt) = Self.panTilt(to: point)
        send("move_relative_\(Self.number(pan))_\(Self.number(tilt))")
    }

    /// Turns the camera to the middle of a box drawn on the picture (0...1), and zooms: a smaller box
    /// zooms further. As in Frigate, a box drawn from its top left to its bottom right zooms in,
    /// one drawn any other way zooms out.
    func point(from start: CGPoint, to end: CGPoint) {
        stop()
        let (pan, tilt) = Self.panTilt(to: CGPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2))
        // The box in the picture's own shape: as large as its longer side asks for.
        let size = min(max(abs(end.x - start.x), abs(end.y - start.y), 0.01), 1)
        let zoom = Self.zoomsIn(from: start, to: end) ? size : -size
        send("move_relative_\(Self.number(pan))_\(Self.number(tilt))_\(Self.number(zoom))")
    }

    static func zoomsIn(from start: CGPoint, to end: CGPoint) -> Bool { end.x > start.x && end.y > start.y }

    /// -1...1 from the middle of the picture, right and up being positive.
    private static func panTilt(to point: CGPoint) -> (Double, Double) { ((point.x - 0.5) * 2, (0.5 - point.y) * 2) }
    private static func number(_ value: Double) -> String { String(format: "%.4f", locale: Locale(identifier: "en_US_POSIX"), value) }

    private func send(_ command: String) { conn.command("\(camera)/ptz", command) }
}

// MARK: - Keys

/// The keyboard on the live view of a camera that pans and tilts, as in Frigate's web view, whether
/// PTZ is open or not: the arrows pan and tilt, + and - zoom (with Shift they focus, on a camera
/// that can) and 1 to 9 go to the presets. While PTZ is closed the arrows need ⌘: on their own they
/// go to the other cameras, on every camera, and must not turn one that happens to be next.
///
/// The keys go down as menu commands (`AppDelegate.buildMenu`), as all keys of the app do: those
/// follow the keyboard's layout and keep the system from taking the arrows. A menu command does not
/// say when the key is let go; the keyboard itself (GameController) does.
@MainActor enum PTZKeys {
    private(set) static weak var steering: PTZSteering?
    /// The controls are not in a sheet of their own: any sheet then takes the keys away.
    private static var onPicture = false
    /// The controls are open (or the arrows do not switch cameras, `AppModel.arrowsSwitchCameras`):
    /// the arrows steer on their own.
    private(set) static var isOpen = false
    /// ⌘ was let go before the arrow, which then repeats on its own: when it last did.
    private static var leftOver: Date?
    private static var held: Set<GCKeyCode> = []
    private static var lastDown: GCKeyCode?
    private static var observers: [NSObjectProtocol] = []

    static func attach(_ steering: PTZSteering, onPicture: Bool, open: Bool) {
        self.onPicture = onPicture
        let changed = isOpen != open
        isOpen = open
        guard self.steering !== steering else {
            if changed { UIMenuSystem.main.setNeedsRebuild() }
            return
        }
        self.steering = steering
        held = []
        lastDown = nil
        listen()
        if observers.isEmpty {
            let center = NotificationCenter.default
            observers = [
                center.addObserver(forName: .GCKeyboardDidConnect, object: nil, queue: .main) { _ in
                    MainActor.assumeIsolated { listen() }
                },
                // The key is let go in another app: that never gets here.
                center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { _ in
                    MainActor.assumeIsolated { held = []; self.steering?.stop() }
                },
            ]
        }
        UIMenuSystem.main.setNeedsRebuild()
    }

    static func detach(_ steering: PTZSteering) {
        guard self.steering === steering else { return }
        steering.stop()
        self.steering = nil
        GCKeyboard.coalesced?.keyboardInput?.keyChangedHandler = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        UIMenuSystem.main.setNeedsRebuild()
    }

    /// The keys steer now: nothing but PTZ's own sheet lies over the picture.
    static var active: PTZSteering? { onPicture && ScreenKeys.isCovered ? nil : steering }

    /// This arrow is one that steered with ⌘ and is still down: no wish for another camera. Judged by
    /// its repeats, as the Mac may not say that a key is let go while ⌘ is down.
    static func isArrowLeftOver() -> Bool {
        guard let last = leftOver, Date().timeIntervalSince(last) < 0.6 else { leftOver = nil; return false }
        leftOver = Date()
        return true
    }

    /// The key of a command went down, or repeats.
    static func press(_ command: PTZSteering.Command) {
        active?.step(command, unless: { isHeld })
    }

    static func goToPreset(_ number: Int) {
        guard let steering = active, steering.presets.indices.contains(number - 1) else { return }
        steering.go(to: steering.presets[number - 1])
    }

    /// Asks the keyboard too: a key it no longer reports as down must not keep the camera moving.
    private static var isHeld: Bool {
        guard let keyboard = GCKeyboard.coalesced?.keyboardInput else { return false }
        return held.contains { keyboard.button(forKeyCode: $0)?.isPressed == true }
    }

    private static let modifiers: Set<GCKeyCode> = [.leftShift, .rightShift, .leftControl, .rightControl, .leftAlt, .rightAlt,
                                                    .leftGUI, .rightGUI, .capsLock]

    private static func listen() {
        GCKeyboard.coalesced?.keyboardInput?.keyChangedHandler = { _, _, key, pressed in
            MainActor.assumeIsolated {
                // ⌘ let go stops the camera too: it is what made the arrow steer.
                if !pressed, !isOpen, key == .leftGUI || key == .rightGUI, steering?.running != nil {
                    leftOver = Date()
                    steering?.stop()
                }
                guard !modifiers.contains(key) else { return }
                if pressed {
                    held.insert(key)
                    lastDown = key
                } else {
                    held.remove(key)
                    leftOver = nil
                    if key == lastDown || held.isEmpty { steering?.stop() }
                }
            }
        }
    }
}

// MARK: - Controls

/// On a phone held upright: a sheet under the video.
struct PTZSheet: View {
    let steering: PTZSteering
    @Environment(\.dismiss) private var dismiss
    /// As tall as its content, which grows when the camera has presets.
    @State private var height: CGFloat = 250

    var body: some View {
        PTZControls(steering: steering, overlay: false)
            .padding(.bottom, 12)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .overlay(alignment: .topTrailing) {
                Button { closePresented(dismiss) } label: {
                    Image(systemName: "xmark").font(.system(size: 12, weight: .bold)).foregroundStyle(Theme.textSecondary)
                        .frame(width: 30, height: 30).background(Theme.control, in: Circle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("Close")
                .padding(12)
            }
            .background(Theme.card)
            .presentationBackground(Theme.card)
            .presentationDetents([.height(height)])
            // Keep the video undimmed and usable while steering the camera.
            .presentationBackgroundInteraction(.enabled)
            .presentationDragIndicator(.visible)
    }
}

/// The pad, zoom, focus and presets. Shows only what the camera supports (from
/// /api/<camera>/ptz/info). `overlay` is the compact style drawn in a corner of the video.
struct PTZControls: View {
    @Bindable var steering: PTZSteering
    var overlay: Bool

    var body: some View {
        VStack(alignment: overlay ? .leading : .center, spacing: overlay ? 10 : 16) {
            if !overlay {
                Text(steering.canMove ? "Pan, tilt and zoom" : "Zoom").font(.headline).padding(.top, 20)
            }
            if !clearsPicture || (steering.canZoom && !steering.canPointAndZoom) {
                HStack(alignment: .center, spacing: overlay ? 14 : 28) {
                    if steering.canMove && !clearsPicture { PTZPad(steering: steering, size: overlay ? 136 : 172, overlay: overlay) }
                    if steering.canZoom {
                        column(("plus.magnifyingglass", .zoomIn), ("minus.magnifyingglass", .zoomOut))
                    }
                    if steering.canFocus && !clearsPicture {
                        column(("dot.viewfinder", .focusIn), ("viewfinder", .focusOut))
                    }
                }
            }
            if !steering.presets.isEmpty && !clearsPicture {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(steering.presets, id: \.self) { preset in
                            Button { steering.go(to: preset) } label: {
                                Chip(title: preset.capitalizedFirst, systemImage: "scope")
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, overlay ? 0 : 16)
                }
                .frame(maxWidth: overlay ? 320 : .infinity)
            }
            // Last, so it stays in place when the rest makes room for the picture.
            if steering.canPoint {
                Button { withAnimation(.easeOut(duration: 0.2)) { steering.pointing.toggle() } } label: {
                    Chip(title: pointTitle, selected: steering.pointing, systemImage: Self.isMac ? "cursorarrow.rays" : "hand.tap")
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(steering.pointing ? .isSelected : [])
            }
        }
        .sensoryFeedback(trigger: steering.running) { _, now in now == nil ? nil : .selection }
        .task { await steering.loadInfo() }
        .onDisappear {
            steering.stop()
        }
    }

    /// While pointing, every spot of the picture should be within reach: over it, only what a tap or
    /// a drag cannot do stays.
    private var clearsPicture: Bool { overlay && steering.pointing }

    private static let isMac = ProcessInfo.processInfo.isMacCatalystApp

    private var pointTitle: String {
        if steering.canPointAndZoom { return Self.isMac ? L("Click to move, drag to zoom") : L("Tap to move, drag to zoom") }
        return Self.isMac ? L("Click to move") : L("Tap to move")
    }

    private func column(_ first: (icon: String, command: PTZSteering.Command),
                        _ second: (icon: String, command: PTZSteering.Command)) -> some View {
        VStack(spacing: overlay ? 10 : 14) {
            hold(first.icon, first.command)
            hold(second.icon, second.command)
        }
    }

    /// Runs while it is held.
    private func hold(_ icon: String, _ command: PTZSteering.Command) -> some View {
        let size: CGFloat = overlay ? 46 : 56
        return Image(systemName: icon)
            .font(.system(size: overlay ? 18 : 20, weight: .semibold))
            .foregroundStyle(steering.running == command ? Theme.accent : overlay ? .white : Theme.text)
            .frame(width: size, height: size)
            .background(overlay ? AnyShapeStyle(.black.opacity(0.55)) : AnyShapeStyle(Theme.control), in: Circle())
            .overlay(Circle().stroke(overlay ? Color.white.opacity(0.15) : Theme.controlBorder, lineWidth: 1))
            .contentShape(Circle())
            .onLongPressGesture(minimumDuration: 0, maximumDistance: 40, pressing: { down in
                if down { steering.start(command) } else { steering.stop() }
            }, perform: {})
            .help(command.title)
            .accessibilityLabel(command.title)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { steering.step(command) }
    }
}

/// A round pad to pan and tilt. The camera moves while it is held, in the direction of the finger
/// from the middle, and changes direction as the finger slides around, without letting go.
struct PTZPad: View {
    let steering: PTZSteering
    let size: CGFloat
    let overlay: Bool
    /// Where the finger is, from the middle. It resets by itself when the system takes the touch
    /// away, so the camera always stops.
    @GestureState private var finger: CGSize?

    var body: some View {
        ZStack {
            Circle()
                .fill(overlay ? AnyShapeStyle(.black.opacity(0.55)) : AnyShapeStyle(Theme.control))
                .overlay(Circle().stroke(overlay ? Color.white.opacity(0.15) : Theme.controlBorder, lineWidth: 1))
            Circle()
                .fill(overlay ? Color.white.opacity(finger == nil ? 0.25 : 0.45) : Theme.textSecondary.opacity(finger == nil ? 0.3 : 0.55))
                .frame(width: size * 0.34, height: size * 0.34)
                .offset(knob)
                .animation(.spring(duration: 0.2), value: finger == nil)
            arrow("chevron.up", .up, x: 0, y: -1)
            arrow("chevron.down", .down, x: 0, y: 1)
            arrow("chevron.left", .left, x: -1, y: 0)
            arrow("chevron.right", .right, x: 1, y: 0)
        }
        .frame(width: size, height: size)
        .contentShape(Circle())
        .gesture(DragGesture(minimumDistance: 0).updating($finger) { value, state, _ in
            state = CGSize(width: value.location.x - size / 2, height: value.location.y - size / 2)
        })
        .onChange(of: finger) { _, finger in
            if let finger, let command = Self.direction(of: finger, deadZone: size * 0.13, current: steering.running) {
                steering.start(command)
            } else {
                steering.stop()
            }
        }
        .accessibilityElement()
        .accessibilityLabel("Pan and tilt")
        .accessibilityAction(named: Text("Move up")) { steering.step(.up) }
        .accessibilityAction(named: Text("Move down")) { steering.step(.down) }
        .accessibilityAction(named: Text("Move left")) { steering.step(.left) }
        .accessibilityAction(named: Text("Move right")) { steering.step(.right) }
    }

    /// The knob follows the finger, up to near the edge.
    private var knob: CGSize {
        guard let finger else { return .zero }
        let distance = hypot(finger.width, finger.height), most = size * 0.24
        guard distance > most else { return finger }
        return CGSize(width: finger.width / distance * most, height: finger.height / distance * most)
    }

    private func arrow(_ icon: String, _ command: PTZSteering.Command, x: CGFloat, y: CGFloat) -> some View {
        Image(systemName: icon)
            .font(.system(size: overlay ? 17 : 20, weight: .semibold))
            .foregroundStyle(steering.running == command ? Theme.accent : overlay ? .white : Theme.text)
            .offset(x: x * size * 0.37, y: y * size * 0.37)
    }

    /// The nearest of the four directions Frigate knows; none in the middle. Near a diagonal the
    /// direction that runs goes on, so an unsteady finger does not switch back and forth.
    static func direction(of finger: CGSize, deadZone: CGFloat, current: PTZSteering.Command?) -> PTZSteering.Command? {
        let x = abs(finger.width), y = abs(finger.height)
        guard hypot(x, y) > deadZone else { return nil }
        let sideways: Bool = switch current {
        case .left, .right: x * 1.3 >= y
        case .up, .down: x > y * 1.3
        default: x >= y
        }
        if sideways { return finger.width < 0 ? .left : .right }
        return finger.height < 0 ? .up : .down
    }
}

// MARK: - Pointing

/// Over the picture while "Tap to move" is on, as in Frigate's web view: a tap turns the camera so
/// that the tapped spot comes in the middle; a box drawn from top left to bottom right zooms in on
/// what is in it, and one drawn the other way zooms out.
struct PTZPointer: View {
    let steering: PTZSteering
    /// The picture's shape: it is fitted in this view, with black bars around it.
    let aspect: CGFloat
    @GestureState private var drag: Drag?
    /// Shows for a moment where the camera is going: it takes a while to get there.
    @State private var target: CGPoint?
    @State private var targetToken = 0

    private struct Drag: Equatable { var start: CGPoint, end: CGPoint }

    /// Less than this is a tap, as in Frigate.
    private static let dragDistance: CGFloat = 15

    var body: some View {
        GeometryReader { geo in
            let picture = Self.picture(in: geo.size, aspect: aspect)
            ZStack(alignment: .topLeading) {
                Color.clear.contentShape(Rectangle())
                if let drag, steering.canPointAndZoom, Self.isDrag(drag.start, drag.end) {
                    box(drag, in: picture)
                }
                if let target {
                    Circle().stroke(Theme.accent, lineWidth: 2)
                        .frame(width: 36, height: 36)
                        .overlay(Circle().fill(Theme.accent).frame(width: 6, height: 6))
                        .position(target)
                        .transition(.opacity)
                }
            }
            .gesture(DragGesture(minimumDistance: 0)
                .updating($drag) { value, state, _ in state = Drag(start: value.startLocation, end: value.location) }
                .onEnded { finish($0.startLocation, $0.location, in: picture) })
        }
        .sensoryFeedback(.selection, trigger: targetToken)
        .task(id: targetToken) {
            guard target != nil else { return }
            try? await Task.sleep(for: .milliseconds(700))
            if !Task.isCancelled { withAnimation(.easeOut(duration: 0.25)) { target = nil } }
        }
        // The pad and VoiceOver's actions on it do the same without seeing the picture.
        .accessibilityHidden(true)
    }

    private func box(_ drag: Drag, in picture: CGRect) -> some View {
        let start = Self.clamp(drag.start, to: picture), end = Self.clamp(drag.end, to: picture)
        let rect = CGRect(x: min(start.x, end.x), y: min(start.y, end.y), width: abs(end.x - start.x), height: abs(end.y - start.y))
        return Rectangle().fill(Theme.accent.opacity(0.15))
            .overlay(Rectangle().stroke(Theme.accent, lineWidth: 2))
            // Which way it goes, as that depends on how the box is drawn.
            .overlay {
                Image(systemName: PTZSteering.zoomsIn(from: start, to: end) ? "plus.magnifyingglass" : "minus.magnifyingglass")
                    .font(.system(size: 20, weight: .semibold)).foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.6), radius: 3)
            }
            .frame(width: rect.width, height: rect.height)
            .offset(x: rect.minX, y: rect.minY)
    }

    private func finish(_ start: CGPoint, _ end: CGPoint, in picture: CGRect) {
        guard picture.width > 0, picture.height > 0 else { return }
        let from = Self.clamp(start, to: picture), to = Self.clamp(end, to: picture)
        if steering.canPointAndZoom, Self.isDrag(start, end) {
            steering.point(from: Self.unit(from, in: picture), to: Self.unit(to, in: picture))
            target = CGPoint(x: (from.x + to.x) / 2, y: (from.y + to.y) / 2)
        } else {
            // On a black bar there is nothing to go to.
            guard picture.contains(end) else { return }
            steering.point(at: Self.unit(to, in: picture))
            target = to
        }
        targetToken += 1
    }

    private static func isDrag(_ a: CGPoint, _ b: CGPoint) -> Bool { abs(a.x - b.x) >= dragDistance || abs(a.y - b.y) >= dragDistance }

    private static func picture(in size: CGSize, aspect: CGFloat) -> CGRect {
        guard size.width > 0, size.height > 0, aspect > 0 else { return .zero }
        let width = min(size.width, size.height * aspect), height = width / aspect
        return CGRect(x: (size.width - width) / 2, y: (size.height - height) / 2, width: width, height: height)
    }

    private static func clamp(_ point: CGPoint, to rect: CGRect) -> CGPoint {
        CGPoint(x: min(max(point.x, rect.minX), rect.maxX), y: min(max(point.y, rect.minY), rect.maxY))
    }

    private static func unit(_ point: CGPoint, in rect: CGRect) -> CGPoint {
        CGPoint(x: (point.x - rect.minX) / rect.width, y: (point.y - rect.minY) / rect.height)
    }
}
