import SwiftUI
#if canImport(NoikosSearchKit)
import NoikosSearchKit
#endif

@main
struct NoikosApp: App {
    @UIApplicationDelegateAdaptor(NoikosAppDelegate.self) private var appDelegate
    var body: some Scene {
        WindowGroup {
            #if DEBUG
            // Hosted tests own their engines and terminate the host at the end of the run.
            if NSClassFromString("XCTestCase") != nil {
                ContentUnavailableView("Идёт проверка Noikos", systemImage: "testtube.2",
                                       description: Text("После проверки приложение закроется автоматически."))
                    .onAppear { print("Noikos: XCTest host active") }
            } else {
                ChatWindow()
            }
            #else
            ChatWindow()
            #endif
        }
    }
}

private struct ChatWindow: View {
    @StateObject private var chats = PhoneChats(catalog: ModelCatalog(), skills: SkillLibrary(), hub: ToolHub())
    @State private var showingChats = false
    @State private var reminderSheet = false
    @State private var reading = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @Environment(\.scenePhase) private var scenePhase
    @State private var progress: CGFloat = 0
    @State private var sidebarMounted = false

    var body: some View {
        GeometryReader { proxy in
            let width = min(360, max(1, proxy.size.width - 56))
            let motion = reduceMotion ? 0 : progress
            let insets = proxy.safeAreaInsets
            let card = RoundedRectangle(cornerRadius: 38 * motion, style: .continuous)
            ZStack(alignment: .trailing) {
                if sidebarMounted {
                    ConversationsView(chats: chats) { settle(false) }
                        .frame(width: width)
                        .background { if reduceMotion { ConversationBackdrop().ignoresSafeArea() } }
                        .offset(x: reduceMotion ? 0 : width * 0.22 * (1 - progress))
                        .opacity(reduceMotion ? progress : 1)
                        .allowsHitTesting(showingChats)
                        .accessibilityHidden(!showingChats)
                        .zIndex(reduceMotion ? 1 : 0)
                        .transition(.identity)
                }
                ChatView(chat: chats.chat, catalog: chats.chat.catalog,
                         showingChats: Binding(get: { showingChats }, set: settle), reading: $reading, chats: chats)
                    .id(ObjectIdentifier(chats.chat))
                    .environment(\.artifactStateScope, .chat(chats.activeID))
                    .environment(\.artifactStateStore, chats.artifactStateStore)
                    .disabled(chats.changing)
                    .allowsHitTesting(!showingChats)
                    .accessibilityHidden(showingChats)
                    // Extend the moving card through the safe areas even after it leaves the screen edge.
                    .padding(.top, insets.top)
                    .padding(.bottom, insets.bottom)
                    .background(scheme == .dark ? Color(red: 0.065, green: 0.064, blue: 0.092)
                                                : Color(red: 0.966, green: 0.966, blue: 0.986))
                    .overlay {
                        Color.black.opacity(0.16 * progress)
                            .onTapGesture { if !chats.changing { settle(false) } }
                            .allowsHitTesting(showingChats)
                            .accessibilityHidden(true)
                    }
                    .blur(radius: 2.5 * motion)
                    .clipShape(card)
                    .background { card.fill(.black.opacity(0.24 * motion)).shadow(radius: 16, x: 5) }
                    .scaleEffect(1 - 0.075 * motion, anchor: .trailing)
                    .offset(x: -width * motion)
                    .padding(.top, -insets.top)
                    .padding(.bottom, -insets.bottom)
            }
            .background { ConversationBackdrop().ignoresSafeArea() }
            .gesture(SidebarPan(open: showingChats, width: width, available: {
                !chats.changing && !chats.chat.busy && !reading
            }, drag: { fraction in
                sidebarMounted = true
                progress = fraction
            }, settle: settle))
        }
        .task {
            await chats.loadInitialHistory()
            let store = chats.chat.hub.reminders
            store.onOpen = { [weak chats = self.chats] id in
                Task { @MainActor in
                    guard let chats else { return }
                    if showingChats { settle(false) }
                    if let id {
                        if id != chats.activeID { await chats.select(id) }
                        if id == chats.activeID { return }
                    }
                    chats.chat.hub.reminders.showsReminders = true
                    reminderSheet = true
                }
            }
            store.connectNotifications()
            store.notifications?.setActive(scenePhase == .active)
        }
        .onDisappear { chats.chat.hub.reminders.onOpen = nil }
        .sheet(isPresented: $reminderSheet) {
            NavigationStack {
                PersonalFactsView(hub: chats.chat.hub)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Готово") { reminderSheet = false }
                        }
                    }
            }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            chats.reminderConversation.setActive(phase == .active)
            chats.chat.hub.reminders.notifications?.setActive(phase == .active)
            ProfileInbox.shared.setActive(phase == .active, chats: chats)
            KiwixStore.shared.setUSBActive(phase == .active)
#if canImport(NoikosSearchKit)
            NoikosNews.setActive(phase == .active, database: PublicTools.indexURL)
#endif
        }
        .tint(.indigo)
        .environment(\.locale, Locale(identifier: "ru_RU"))
    }

    private func settle(_ open: Bool) {
        showingChats = open
        if open { sidebarMounted = true }
        let animation: Animation = reduceMotion ? .easeOut(duration: 0.16) : .spring(duration: 0.4, bounce: 0.09)
        // Keep the list in place under the chat until even a cancelled swipe has settled.
        withAnimation(animation, completionCriteria: .removed) {
            progress = open ? 1 : 0
        } completion: {
            if !showingChats && progress == 0 { sidebarMounted = false }
        }
    }
}

// Recognize only the horizontal drawer gesture and cancel the original touch.
// Otherwise a button that moves along with the finger can also receive a tap.
private struct SidebarPan: UIGestureRecognizerRepresentable {
    let open: Bool
    let width: CGFloat
    let available: () -> Bool
    let drag: (CGFloat) -> Void
    let settle: (Bool) -> Void

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var pan: SidebarPan

        init(_ pan: SidebarPan) { self.pan = pan }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let gesture = gestureRecognizer as? UIPanGestureRecognizer,
                  let view = gesture.view, pan.available() else { return false }
            let velocity = gesture.velocity(in: view)
            guard abs(velocity.x) > abs(velocity.y) * 1.25 else { return false }
            if pan.open { return velocity.x > 0 }
            let start = gesture.location(in: view).x - gesture.translation(in: view).x
            return velocity.x < 0 && start >= view.bounds.maxX - 44
        }
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator(self) }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let gesture = UIPanGestureRecognizer()
        gesture.maximumNumberOfTouches = 1
        gesture.delegate = context.coordinator
        return gesture
    }

    func updateUIGestureRecognizer(_ gesture: UIPanGestureRecognizer, context: Context) {
        context.coordinator.pan = self
    }

    func handleUIGestureRecognizerAction(_ gesture: UIPanGestureRecognizer, context: Context) {
        let dx = gesture.translation(in: gesture.view).x
        switch gesture.state {
        case .began, .changed:
            drag(min(1, max(0, (open ? 1 : 0) - dx / width)))
        case .ended:
            let projected = dx + gesture.velocity(in: gesture.view).x * 0.18
            let toggle = available() && (open ? projected : -projected) > width * 0.4
            settle(toggle ? !open : open)
        case .cancelled, .failed:
            settle(open)
        default: break
        }
    }
}
