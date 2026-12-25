import SwiftUI

@main
struct FrigateApp: App {
    @State private var model = AppModel()
    /// Tab and Shift-Tab between text fields on the Mac.
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    private let network = NetworkStatus.shared

    init() {
        TextViewSafety.install()
        AppAudio.start()
        _ = AppLock.shared  // locks before the first window shows, when it is on
        // "Open camera" from Shortcuts, Siri, the Action button or the Control Center control.
        CameraOpener.open = { PushManager.shared.pendingURL = $0 }
        let tab = UITabBarAppearance()
        tab.configureWithOpaqueBackground()
        tab.backgroundColor = UIColor {
            $0.userInterfaceStyle == .light ? UIColor(hex: 0xF8F9FA, alpha: 0.96) : UIColor(hex: 0x101215, alpha: 0.96)
        }
        tab.shadowColor = UIColor(Theme.cardBorder)
        UITabBar.appearance().standardAppearance = tab
        UITabBar.appearance().scrollEdgeAppearance = tab

        let nav = UINavigationBarAppearance()
        nav.configureWithTransparentBackground()
        nav.backgroundColor = UIColor(Theme.background)
        nav.titleTextAttributes = [.foregroundColor: UIColor(Theme.text)]
        nav.largeTitleTextAttributes = [.foregroundColor: UIColor(Theme.text)]
        UINavigationBar.appearance().standardAppearance = nav
        UINavigationBar.appearance().scrollEdgeAppearance = nav
        UINavigationBar.appearance().compactAppearance = nav
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                // The biggest iPhones report a regular width in landscape; the iPad and Mac
                // layouts are not meant for that little height.
                .modifier(CompactWhenShort())
                // On the Mac a toggle is a checkbox by default and hugs its label; this keeps every
                // settings row the same as on the iPhone: label on the left, switch on the right.
                .toggleStyle(RowSwitchStyle())
                .environment(model)
                // Every new window (a second one on the iPad or Mac) gets the chosen look.
                .onAppear { model.appearance.apply() }
                .tint(Theme.accent)
                // Menus draw their own chips and buttons; on the Mac they would otherwise get a
                // bezel and extra arrows around them.
                .menuIndicator(.hidden)
                .menuStyle(PlainMenuStyle())
                .modifier(BorderlessButtonsOnMac())
        }
        .commands {
            // On the Mac, settings live in the app menu (⌘,) instead of the sidebar.
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") { model.tab = .settings }
                    .keyboardShortcut(",", modifiers: .command)
            }
        }
    }
}

/// Brings the shrunken tab bar back from a scroll. The system does that only at the top of a
/// scroll view, which the timeline never reaches: a scroll up asks for it anywhere.
/// It asks the tab bar controller itself: through SwiftUI's state it costs frames in mid-scroll.
@MainActor
final class TabBarReturn {
    static let shared = TabBarReturn()
    /// The bar may have shrunk since it last came back. Asking for a full bar again costs a frame.
    private var mayBeSmall = true
    private weak var controller: UITabBarController?

    /// The content went down, or another screen came up: the system may have shrunk the bar.
    func mayHaveShrunk() { mayBeSmall = true }

    func show() {
        guard #available(iOS 26.0, *), mayBeSmall, let bar = tabBarController() else { return }
        mayBeSmall = false
        bar.tabBarMinimizeBehavior = .never
        // Straight back to the system's own behaviour, so the next scroll down shrinks the bar.
        // The bar stays full until then.
        bar.tabBarMinimizeBehavior = .onScrollDown
    }

    private func tabBarController() -> UITabBarController? {
        if let controller, controller.viewIfLoaded?.window != nil { return controller }
        func find(_ vc: UIViewController?) -> UITabBarController? {
            guard let vc else { return nil }
            if let tab = vc as? UITabBarController { return tab }
            return vc.children.lazy.compactMap(find).first
        }
        controller = UIApplication.shared.connectedScenes.lazy
            .compactMap { ($0 as? UIWindowScene)?.keyWindow?.rootViewController }
            .compactMap(find).first
        return controller
    }
}

extension View {
    /// On a scroll view under the tab bar: a scroll up brings the shrunken tab bar back,
    /// a slow one leaves it small, scrolling down shrinks it again.
    func tabBarReturnsOnQuickScrollUp() -> some View { modifier(QuickScrollUpReturnsTabBar()) }
}

private struct QuickScrollUpReturnsTabBar: ViewModifier {
    @State private var tracker = ScrollSpeedTracker()

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content
                .onScrollGeometryChange(for: ScrollSpeedTracker.Sample.self, of: {
                    ScrollSpeedTracker.Sample(
                        y: $0.contentOffset.y + $0.contentInsets.top,
                        end: $0.contentSize.height + $0.contentInsets.top + $0.contentInsets.bottom - $0.containerSize.height)
                }) { _, sample in
                    tracker.moved(sample)
                }
                .onScrollPhaseChange { _, phase in
                    // Not a scroll set from code, such as a jump to an item.
                    tracker.dragging = phase == .interacting
                }
                .onDisappear { TabBarReturn.shared.mayHaveShrunk() }
        } else {
            content
        }
    }
}

/// Follows a scroll view's offset to tell a quick scroll up from a slow one.
@MainActor
final class ScrollSpeedTracker {
    struct Sample: Equatable {
        /// Points scrolled down from the top.
        var y: CGFloat
        /// The offset at the bottom of the content.
        var end: CGFloat
    }

    /// The bar comes back when the finger lifts, not under it: the system decides once per touch
    /// whether to shrink it, so a bar that came back in mid-drag stayed when the finger turned down.
    var dragging = false {
        didSet {
            guard !dragging else { return }
            if wentUp { TabBarReturn.shared.show() }
            wentUp = false
            anchor = nil
        }
    }
    /// This drag went up at an ordinary speed and has not turned down since.
    private var wentUp = false
    private var anchor: (y: CGFloat, time: TimeInterval)?

    /// Points per second up before the bar returns: an ordinary scroll up, not a finger reading
    /// back a few rows.
    private static let quick: CGFloat = 350
    /// The speed is taken over at least this long; single frames are too uneven.
    private static let window: TimeInterval = 0.08
    /// Points down in that time that count as turning, so a finger lifting does not.
    private static let turned: CGFloat = 4

    func moved(_ sample: Sample) {
        // The bounce at either end is not the finger's speed; at the top the system shows the bar.
        guard dragging, sample.y > 0, sample.y < sample.end else { anchor = nil; return }
        let now = ProcessInfo.processInfo.systemUptime
        guard let from = anchor else { anchor = (sample.y, now); return }
        guard now - from.time >= Self.window else { return }
        let moved = sample.y - from.y
        if moved > 0 { TabBarReturn.shared.mayHaveShrunk() }
        if moved > Self.turned {
            wentUp = false
        } else if moved / (now - from.time) <= -Self.quick {
            wentUp = true
        }
        anchor = (sample.y, now)
    }
}

/// iOS 26 and later: the tab bar shrinks to the open tab's icon while scrolling down, and comes
/// back at the top of the list, on a scroll up or on a tap, so a list of cameras or events
/// has more of the screen.
private struct MinimizingTabBar: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.tabBarMinimizeBehavior(.onScrollDown)
        } else {
            content
        }
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    /// iPad and Mac have the rail on wide screens. A phone keeps its tab bar at every size: opening
    /// and closing an iPhone Duo must not swap the container, or every screen in it starts over
    /// (the video, the scroll position, an open sheet). The system moves the bar to the side there.
    private var usesRail: Bool {
        horizontalSizeClass == .regular && UIDevice.current.userInterfaceIdiom != .phone
    }

    var body: some View {
        @Bindable var model = model
        Group {
            if model.servers.isEmpty {
                NavigationStack { ConnectView(isOnboarding: true) }
            } else if usesRail {
                SidebarRoot()
            } else {
                TabView(selection: $model.tab) {
                    LiveView()
                        .tabItem { Label("Live", systemImage: "square.grid.2x2") }
                        .tag(AppModel.Tab.live)
                    ReviewView()
                        .tabItem { Label("Review", systemImage: "eye") }
                        .tag(AppModel.Tab.review)
                        .badge(model.unreviewedAlerts)
                    ExploreView()
                        .tabItem { Label("Explore", systemImage: "magnifyingglass") }
                        .tag(AppModel.Tab.explore)
                    // Exports, chat and settings: one tab, so the bar keeps four.
                    MoreView()
                        .tabItem { Label("More", systemImage: "ellipsis") }
                        .tag(AppModel.Tab.more)
                }
                .modifier(MinimizingTabBar())
                // Links and menus may ask for one of those directly: open it inside More.
                .onChange(of: model.tab, initial: true) { _, tab in
                    let route: MoreRoute? = switch tab {
                    case .exports: .exports
                    case .classification: .classification
                    case .faces: .faces
                    case .chat: .chat
                    case .settings: .settings
                    default: nil
                    }
                    guard let route else { return }
                    model.tab = .more
                    model.morePath = NavigationPath([route])
                }
            }
        }
        .background(Theme.background)
        .sheet(isPresented: $model.showAddServer) {
            NavigationStack { ConnectView() }.largeSheetOnWideScreens()
        }
        .task {
            await model.connectAll()
            // Screenshots: `-ScreenshotRoute camera/carport` opens a screen without a URL prompt.
            if let route = UserDefaults.standard.string(forKey: "ScreenshotRoute"), let url = URL(string: "frigate://" + route) {
                try? await Task.sleep(for: .seconds(1))
                await model.handle(url)
            }
        }
        .onOpenURL { url in
            // A widget's review item needs its server connected, as a notification's does.
            if url.host == "event" { PushManager.shared.pendingURL = url } else { Task { await model.handle(url) } }
        }
        // A tapped notification or widget: its review item, once a server is connected.
        // Cleared only afterwards: clearing it changes the task's id, which cancels the task and with
        // it the loading of the review item.
        .task(id: PushManager.shared.pendingURL) {
            guard let url = PushManager.shared.pendingURL else { return }
            // The notification's server (away from home its remote address can take a moment), else any.
            let name = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "server" }?.value
            @MainActor func ready() -> Bool {
                if let name, let conn = model.orderedConnections.first(where: {
                    $0.server.id.uuidString == name || $0.server.name.caseInsensitiveCompare(name) == .orderedSame
                }) {
                    return conn.client != nil
                }
                return model.orderedConnections.contains { $0.status == .online }
            }
            for _ in 0..<60 where !ready() {
                try? await Task.sleep(for: .milliseconds(250))
            }
            await model.handle(url)
            PushManager.shared.pendingURL = nil
        }
        .task(id: model.servers) {
            await PushManager.shared.sync(model)
            WidgetSync.update(model)
        }
        .onChange(of: NetworkStatus.shared.changes) { _, _ in model.networkChanged() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                HLSProxy.shared.wake()
                Task {
                    await model.refreshAll(reloadConfig: true)
                    await PushManager.shared.sync(model)
                    WidgetSync.update(model)
                }
            }
            // The activity feed reopens on the next refresh.
            if phase == .background {
                model.orderedConnections.forEach { $0.stopActivityFeed() }
                // A proxy may have renewed its sign-in cookies; keep the new ones past a restart.
                ProxyLogin.saveAll(model.servers)
                WidgetSync.update(model)
            }
        }
        // The Mac stays active behind other windows: the same once its window has been out of
        // sight for a minute, where each motion and object update would redraw Live for nobody.
        // A shorter absence (a switch to another Space and back) keeps the feed and its data.
        .onChange(of: AppVisibility.shared.hiddenLong) { _, hidden in
            if hidden {
                model.orderedConnections.forEach { $0.stopActivityFeed() }
            } else {
                Task { await model.refreshAll() }
            }
        }
    }
}

/// Menus show their label as drawn (chips, icons) without a button bezel around it, which
/// the Mac adds by default; only the menu's own buttons are plain, not the rest of the app.
private struct PlainMenuStyle: MenuStyle {
    func makeBody(configuration: Configuration) -> some View {
        Menu(configuration)
            .menuStyle(.button)
            .buttonStyle(.plain)
    }
}

/// The Mac draws a bezel around buttons by default; text buttons here are plain accent text.
private struct BorderlessButtonsOnMac: ViewModifier {
    func body(content: Content) -> some View {
        #if targetEnvironment(macCatalyst)
        content.buttonStyle(.borderless)
        #else
        content
        #endif
    }
}

/// Where the height is compact (a phone held sideways) the width counts as compact too. Regular in
/// both (iPad, Mac, an unfolded iPhone Duo) keeps the wide layouts. Always sets the value (no
/// branch), so folding does not rebuild the app's views.
/// A sheet does not inherit this: SwiftUI gives it the window's own size classes, so on a Pro Max
/// in landscape a sheet reads a regular width (checked in the simulator). No sheet's content looks
/// at the size class today; one that does should apply this modifier itself.
private struct CompactWhenShort: ViewModifier {
    @Environment(\.horizontalSizeClass) private var horizontal
    @Environment(\.verticalSizeClass) private var vertical

    func body(content: Content) -> some View {
        content.environment(\.horizontalSizeClass, vertical == .compact ? .compact : horizontal)
    }
}
