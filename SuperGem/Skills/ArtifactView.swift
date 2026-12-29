import SwiftUI
import WebKit

struct ArtifactView: View {
    let artifact: Artifact
    var photo: Attachment? = nil
    let viewportHeight: CGFloat
    let expanded: Bool
    let toggleExpansion: (() -> Void)?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.artifactPageStore) private var sharedPages
    @State private var localPages = ArtifactPageStore()
    @State private var unavailable = false

    var body: some View {
        if let seed = artifact.qr {
            QRCard(seed: seed, photo: photo)
                .clipShape(.rect(cornerRadius: 22))
        } else {
            VStack(spacing: 0) {
                if !unavailable, let toggleExpansion {
                    HStack {
                        Button(action: toggleExpansion) {
                            Label(expanded ? "Вернуться к чату" : "Развернуть карточку",
                                  systemImage: expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                                .font(.subheadline.weight(.medium))
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                                .frame(height: 44)
                                .padding(.horizontal, 12)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityValue(artifact.title)
                        .accessibilityIdentifier(expanded ? "collapseArtifact" : "expandArtifact")
                        Spacer(minLength: 0)
                    }
                }
                Group {
                    if unavailable {
                        ContentUnavailableView("Карточка недоступна", systemImage: "doc.text")
                    } else {
                        LocalArtifactPage(artifact: artifact, store: sharedPages ?? localPages,
                                          colorScheme: colorScheme, scrolls: expanded) {
                            unavailable = true
                            if expanded { toggleExpansion?() }
                        }
                    }
                }
                .frame(height: pageHeight)
                .frame(maxWidth: .infinity)
                .clipShape(.rect(cornerRadius: 22))
                .accessibilityLabel(artifact.title)
            }
        }
    }

    private var pageHeight: CGFloat {
        let preferred = CGFloat(artifact.height)
        guard viewportHeight > 0 else { return preferred }
        if toggleExpansion == nil { return viewportHeight }
        let available = max(1, viewportHeight - 44 - (expanded ? 12 : 0))
        return expanded ? available : min(preferred, available)
    }
}

private struct ArtifactPageStoreKey: EnvironmentKey {
    static let defaultValue: ArtifactPageStore? = nil
}

extension EnvironmentValues {
    var artifactPageStore: ArtifactPageStore? {
        get { self[ArtifactPageStoreKey.self] }
        set { self[ArtifactPageStoreKey.self] = newValue }
    }
}

@MainActor
final class ArtifactPageStore {
    private struct SavedActions {
        var actions: [[String: Any]] = []
        var bytes = 0

        mutating func record(_ action: [String: Any]) {
            guard let data = try? JSONSerialization.data(withJSONObject: action), data.count <= 8_192 else { return }
            if action["type"] as? String == "input", let previous = actions.last,
               previous["type"] as? String == "input", previous["path"] as? [Int] == action["path"] as? [Int],
               let old = try? JSONSerialization.data(withJSONObject: previous) {
                guard bytes - old.count + data.count <= 131_072 else { return }
                actions[actions.count - 1] = action
                bytes += data.count - old.count
            } else if actions.count < 512, bytes + data.count <= 131_072 {
                actions.append(action)
                bytes += data.count
            }
        }
    }

    private let limit: Int
    private var pages: [UUID: ArtifactPage] = [:]
    private var recent: [UUID] = []
    private var saved: [UUID: SavedActions] = [:]
    private var savedOrder: [UUID] = []

    init(limit: Int = 4) { self.limit = max(1, limit) }

    var activeCount: Int { pages.count }

    func releaseDetachedPages() {
        for id in recent where pages[id]?.view.superview == nil {
            pages.removeValue(forKey: id)?.close()
        }
        recent.removeAll { pages[$0] == nil }
    }

    func page(for artifact: Artifact, onError: @escaping () -> Void = {}) -> WKWebView {
        let id = artifact.id
        recent.removeAll { $0 == id }
        if let page = pages[id] {
            recent.append(id)
            page.onError = onError
            return page.view
        }
        if pages.count == limit {
            let victim = recent.first { pages[$0]?.view.superview == nil } ?? recent[0]
            recent.removeAll { $0 == victim }
            pages.removeValue(forKey: victim)?.close()
        }
        let token = UUID()
        let page = ArtifactPage(artifact: artifact, token: token, actions: saved[id]?.actions ?? [], onError: onError) { [weak self] action in
            guard let self, pages[id]?.token == token else { return }
            record(action, for: id)
        }
        pages[id] = page
        recent.append(id)
        return page.view
    }

    func reset() {
        for page in pages.values { page.close() }
        pages.removeAll()
        recent.removeAll()
        saved.removeAll()
        savedOrder.removeAll()
    }

    private func record(_ action: [String: Any], for id: UUID) {
        guard pages[id] != nil else { return }
        saved[id, default: SavedActions()].record(action)
        savedOrder.removeAll { $0 == id }
        savedOrder.append(id)
        if savedOrder.count > 64 { saved.removeValue(forKey: savedOrder.removeFirst()) }
    }
}

private struct LocalArtifactPage: UIViewRepresentable {
    let artifact: Artifact
    let store: ArtifactPageStore
    let colorScheme: ColorScheme
    let scrolls: Bool
    let onError: () -> Void

    func makeUIView(context: Context) -> ArtifactPageHost { ArtifactPageHost() }

    func updateUIView(_ host: ArtifactPageHost, context: Context) {
        host.update(artifact, store: store, style: colorScheme == .dark ? .dark : .light, scrolls: scrolls, onError: onError)
    }

    static func dismantleUIView(_ host: ArtifactPageHost, coordinator: ()) { host.disconnect() }
}

@MainActor
private final class ArtifactPageHost: UIView {
    private var id: UUID?
    private weak var store: ArtifactPageStore?
    private weak var page: WKWebView?
    private var connect: (() -> Void)?
    private var onError: (() -> Void)?
    private var style = UIUserInterfaceStyle.unspecified
    private var scrolls = false
    private let reopen = UIButton(type: .system)

    init() {
        super.init(frame: .zero)
        reopen.setTitle("Открыть карточку", for: .normal)
        reopen.addAction(UIAction { [weak self] _ in self?.connect?() }, for: .touchUpInside)
        addSubview(reopen)
    }

    required init?(coder: NSCoder) { nil }

    func update(_ artifact: Artifact, store: ArtifactPageStore, style: UIUserInterfaceStyle,
                scrolls: Bool, onError: @escaping () -> Void) {
        let changed = id != artifact.id || self.store !== store
        if changed { disconnect() }
        id = artifact.id
        self.store = store
        self.style = style
        self.scrolls = scrolls
        self.onError = onError
        connect = { [weak self, weak store] in
            guard let self, let store else { return }
            let webView = store.page(for: artifact) { [weak self] in
                if self?.id == artifact.id { self?.onError?() }
            }
            if let former = webView.superview as? ArtifactPageHost, former !== self {
                former.detach(webView)
            }
            self.page = webView
            if webView.superview !== self { self.addSubview(webView) }
            self.reopen.isHidden = true
            self.configure()
            self.setNeedsLayout()
        }
        if changed, window != nil { connect?() }
        configure()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { connect?() }
        else if let page { detach(page) }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        page?.frame = bounds
        reopen.frame = bounds
    }

    func detach(_ webView: WKWebView) {
        guard page === webView else { return }
        webView.endEditing(true)
        webView.removeFromSuperview()
        page = nil
        reopen.isHidden = false
    }

    func disconnect() {
        if let page { detach(page) }
        connect = nil
        onError = nil
    }

    private func configure() {
        guard let page else { return }
        page.overrideUserInterfaceStyle = style
        if page.scrollView.isScrollEnabled && !scrolls { page.endEditing(true) }
        page.scrollView.isScrollEnabled = scrolls
    }
}

@MainActor
private final class ArtifactActionReceiver: NSObject, WKScriptMessageHandler {
    let save: ([String: Any]) -> Void

    init(_ save: @escaping ([String: Any]) -> Void) { self.save = save }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let action = message.body as? [String: Any] else { return }
        save(action)
    }
}

@MainActor
private final class ArtifactPage: NSObject, WKNavigationDelegate {
    let view: WKWebView
    let token: UUID
    var onError: () -> Void
    private var authorizedLoad: WKNavigation?
    private var expectsDocument = false
    private var loading: Task<Void, Never>?
    private var actions: [[String: Any]]
    private static let stateWorld = WKContentWorld.world(name: "SuperGemArtifactState")

    private static let resourceRule = """
    [
        {"trigger":{"url-filter":".*"},"action":{"type":"block"}},
        {"trigger":{"url-filter":"^about:blank$"},"action":{"type":"ignore-previous-rules"}},
        {"trigger":{"url-filter":"^data:"},"action":{"type":"ignore-previous-rules"}}
    ]
    """

    private static let ruleList = Task<WKContentRuleList, Error> {
        guard let list = try await WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "supergem-local-artifact-v1", encodedContentRuleList: resourceRule
        ) else { throw SuperGemError("Не удалось изолировать карточку.") }
        return list
    }

    init(artifact: Artifact, token: UUID, actions: [[String: Any]], onError: @escaping () -> Void, save: @escaping ([String: Any]) -> Void) {
        self.token = token
        self.onError = onError
        self.actions = actions
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.dataDetectorTypes = []
        // Peer connections can bypass the page's subresource loader.
        let disablePeerConnections = """
        for (const name of ['RTCPeerConnection', 'webkitRTCPeerConnection']) {
            Object.defineProperty(window, name, { value: undefined, configurable: false, writable: false });
        }
        """
        config.userContentController.addUserScript(WKUserScript(
            source: disablePeerConnections, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page
        ))
        // Replay interactive cards from the same random starting state.
        let seed = UInt32(artifact.id.uuidString.prefix(8), radix: 16) ?? 0
        config.userContentController.addUserScript(WKUserScript(source: """
            (() => {
                let state = \(seed);
                Math.random = () => {
                    state = (state + 0x6D2B79F5) | 0;
                    let value = Math.imul(state ^ state >>> 15, 1 | state);
                    value ^= value + Math.imul(value ^ value >>> 7, 61 | value);
                    return ((value ^ value >>> 14) >>> 0) / 4294967296;
                };
            })();
            """, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
        config.userContentController.add(ArtifactActionReceiver(save), contentWorld: Self.stateWorld, name: "actions")
        config.userContentController.addUserScript(WKUserScript(
            source: Self.actionScript, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: Self.stateWorld
        ))

        view = WKWebView(frame: .zero, configuration: config)
        super.init()
        view.navigationDelegate = self
        view.isOpaque = false
        view.backgroundColor = .clear
        view.underPageBackgroundColor = .clear
        view.scrollView.backgroundColor = .clear
        view.scrollView.bounces = false
        view.scrollView.keyboardDismissMode = .interactive
        view.scrollView.contentInsetAdjustmentBehavior = .never
        view.allowsLinkPreview = false
        view.isUserInteractionEnabled = actions.isEmpty
        loading = Task { [weak self] in
            do {
                let rules = try await Self.ruleList.value
                guard !Task.isCancelled, let self else { return }
                view.configuration.userContentController.add(rules)
                expectsDocument = true
                authorizedLoad = view.loadHTMLString(artifact.html, baseURL: nil)
            } catch {
                if !Task.isCancelled { self?.onError() }
            }
        }
    }

    func close() {
        loading?.cancel()
        view.stopLoading()
        view.navigationDelegate = nil
        view.configuration.userContentController.removeScriptMessageHandler(forName: "actions", contentWorld: Self.stateWorld)
        if let host = view.superview as? ArtifactPageHost { host.detach(view) }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard expectsDocument, action.targetFrame?.isMainFrame == true,
              action.navigationType == .other, action.request.url?.absoluteString == "about:blank" else { return .cancel }
        expectsDocument = false
        return .allow
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard navigation === authorizedLoad, !actions.isEmpty else { return }
        let saved = actions
        actions.removeAll()
        loading = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            _ = try? await view.callAsyncJavaScript("globalThis.restoreCardActions(actions)", arguments: ["actions": saved],
                                                    in: nil, contentWorld: Self.stateWorld)
            if !Task.isCancelled { view.isUserInteractionEnabled = true }
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        if navigation === authorizedLoad { onError() }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        if navigation === authorizedLoad { onError() }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { onError() }

    private static let actionScript = """
    (() => {
        function path(element) {
            const result = [];
            while (element && element !== document.body && result.length < 48) {
                const parent = element.parentElement;
                if (!parent) return null;
                result.unshift(Array.prototype.indexOf.call(parent.children, element));
                element = parent;
            }
            return element === document.body ? result : null;
        }
        for (const type of ['click', 'input', 'change', 'keydown']) {
            document.addEventListener(type, event => {
                if (!event.isTrusted || !(event.target instanceof Element)) return;
                const target = event.target;
                if (target.matches('input[type=password],input[type=file]')) return;
                const control = type === 'click' ? target.closest('label')?.control : null;
                if (control && target !== control && !target.closest('button,a')) return;
                if (type === 'input' || type === 'change') {
                    if (!target.matches('input:not([type=file]):not([type=checkbox]):not([type=radio]),select,textarea')
                        || (type === 'change') !== target.matches('select')) return;
                }
                if (type === 'keydown' && !['Enter', 'Escape', 'ArrowUp', 'ArrowDown', 'ArrowLeft', 'ArrowRight'].includes(event.key)) return;
                const route = path(target);
                if (!route) return;
                const record = value => {
                    if (value.length > 2048) return;
                    window.webkit.messageHandlers.actions.postMessage({type, path: route, value, key: event.key || ''});
                };
                // Capture paths before a click can replace the DOM. A draw button
                // additionally supplies its outcome after its click handler runs.
                if (type === 'click' && target.hasAttribute('data-card-result')) {
                    target.addEventListener('click', () => record(target.dataset.cardResult || ''), {once: true});
                } else record(type === 'input' || type === 'change' ? target.value : '');
            }, true);
        }
        globalThis.restoreCardActions = actions => {
            for (const action of actions) {
                const target = action.path.reduce((element, index) => element?.children[index], document.body);
                if (!target) continue;
                if (action.type === 'click') {
                    if (action.value) target.dataset.cardReplay = action.value;
                    target.click?.();
                    if (action.value) delete target.dataset.cardReplay;
                }
                else if (action.type === 'keydown') target.dispatchEvent(new KeyboardEvent('keydown', {bubbles: true, key: action.key}));
                else {
                    target.value = action.value;
                    target.dispatchEvent(new Event(action.type, {bubbles: true}));
                }
            }
        };
    })();
    """
}
