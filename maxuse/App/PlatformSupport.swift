import SwiftUI
#if os(macOS)
import AppKit
@preconcurrency import VLCKit
import IOKit.pwr_mgt
typealias CinemaImage = NSImage
typealias CinemaVideoView = VLCVideoView
#else
import UIKit
typealias CinemaImage = UIImage
typealias CinemaVideoView = UIView
#endif

extension Image {
    init(cinemaImage: CinemaImage) {
        #if os(macOS)
        self.init(nsImage: cinemaImage)
        #else
        self.init(uiImage: cinemaImage)
        #endif
    }
}

extension View {
    @ViewBuilder func cinemaInlineTitle() -> some View {
        #if os(iOS)
        navigationBarTitleDisplayMode(.inline)
        #else
        self
        #endif
    }
    @ViewBuilder func cinemaTextInput() -> some View {
        #if os(iOS)
        textInputAutocapitalization(.never).autocorrectionDisabled()
        #else
        autocorrectionDisabled()
        #endif
    }
    @ViewBuilder func cinemaURLInput() -> some View {
        #if os(iOS)
        keyboardType(.URL).cinemaTextInput()
        #else
        cinemaTextInput()
        #endif
    }
    @ViewBuilder func cinemaForm() -> some View {
        #if os(macOS)
        formStyle(.grouped)
        #else
        self
        #endif
    }
    @ViewBuilder func cinemaSheetSize() -> some View {
        #if os(macOS)
        frame(minWidth: 560, idealWidth: 640, minHeight: 420, idealHeight: 600)
        #else
        self
        #endif
    }
}

#if os(iOS)
extension View {
    /// Presents a full-screen modal cover that slides horizontally from the trailing edge
    /// instead of sliding vertically from the bottom.
    func horizontalFullScreenCover<Item: Identifiable, Content: View>(
        item: Binding<Item?>,
        onDismiss: (() -> Void)? = nil,
        @ViewBuilder content: @escaping (Item) -> Content
    ) -> some View {
        background(
            HorizontalFullScreenCoverPresenter(item: item, onDismiss: onDismiss, content: content)
                .frame(width: 0, height: 0)
        )
    }
}

private struct HorizontalFullScreenCoverPresenter<Item: Identifiable, CoverContent: View>: UIViewControllerRepresentable {
    @Binding var item: Item?
    var onDismiss: (() -> Void)?
    var content: (Item) -> CoverContent

    func makeCoordinator() -> Coordinator {
        Coordinator(item: $item, onDismiss: onDismiss, content: content)
    }

    func makeUIViewController(context: Context) -> AnchorViewController {
        let controller = AnchorViewController()
        controller.coordinator = context.coordinator
        context.coordinator.anchorController = controller
        return controller
    }

    func updateUIViewController(_ uiViewController: AnchorViewController, context: Context) {
        context.coordinator.item = $item
        context.coordinator.onDismiss = onDismiss
        context.coordinator.content = content
        context.coordinator.syncPresentation()
    }

    final class AnchorViewController: UIViewController {
        weak var coordinator: Coordinator?
        override func loadView() {
            let container = UIView()
            container.isHidden = true
            container.isUserInteractionEnabled = false
            view = container
        }
        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            coordinator?.syncPresentation()
        }
        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            coordinator?.syncPresentation()
        }
    }

    @MainActor final class Coordinator {
        var item: Binding<Item?>
        var onDismiss: (() -> Void)?
        var content: (Item) -> CoverContent
        weak var anchorController: AnchorViewController?
        weak var presentedController: HorizontalCoverHostingController<AnyView>?
        var presentedItemID: AnyHashable?
        private var retryScheduled = false
        private var retryCount = 0

        init(item: Binding<Item?>, onDismiss: (() -> Void)?, content: @escaping (Item) -> CoverContent) {
            self.item = item
            self.onDismiss = onDismiss
            self.content = content
        }

        func syncPresentation() {
            guard let anchor = anchorController else { return }
            var presenter: UIViewController = anchor
            while let parent = presenter.parent { presenter = parent }

            if let value = item.wrappedValue {
                let id = AnyHashable(value.id)
                if let vc = presentedController, !vc.isBeingDismissed {
                    if presentedItemID != id {
                        presentedItemID = id
                        vc.representedItemID = id
                        vc.rootView = AnyView(content(value))
                    }
                    retryCount = 0
                    return
                }

                if let vc = presentedController, vc.isBeingDismissed {
                    if vc.dismissRequestedByBinding || vc.representedItemID != id {
                        vc.shouldClearBindingOnDismiss = false
                    }
                    scheduleRetryIfNeeded(waitingOn: vc, presenter: presenter)
                    return
                }

                if let blocking = activeBlockingPresentation(from: anchor, upTo: presenter) {
                    scheduleRetryIfNeeded(waitingOn: blocking, presenter: presenter)
                    return
                }

                guard anchor.view.window != nil else { return }

                retryCount = 0
                let itemBinding = item
                let dismissAction = onDismiss
                let vc = HorizontalCoverHostingController(rootView: AnyView(content(value)), representedItemID: id)
                vc.onDidDismiss = { [weak self, weak vc] in
                    guard let vc else {
                        dismissAction?()
                        return
                    }
                    if let self, self.presentedController === vc {
                        self.presentedController = nil
                        self.presentedItemID = nil
                        if vc.shouldClearBindingOnDismiss,
                           itemBinding.wrappedValue.map({ AnyHashable($0.id) }) == vc.representedItemID {
                            itemBinding.wrappedValue = nil
                        }
                    } else if self == nil,
                              vc.shouldClearBindingOnDismiss,
                              itemBinding.wrappedValue.map({ AnyHashable($0.id) }) == vc.representedItemID {
                        itemBinding.wrappedValue = nil
                    }
                    dismissAction?()
                    if let self, itemBinding.wrappedValue != nil {
                        DispatchQueue.main.async { self.syncPresentation() }
                    }
                }
                presentedController = vc
                presentedItemID = id
                presenter.present(vc, animated: true)
            } else if let vc = presentedController {
                vc.dismissRequestedByBinding = true
                guard !vc.isBeingDismissed else { return }
                if vc.isBeingPresented {
                    scheduleRetryIfNeeded(waitingOn: vc, presenter: presenter)
                    return
                }
                vc.dismiss(animated: true)
            }
        }

        private func activeBlockingPresentation(from anchor: UIViewController, upTo root: UIViewController) -> UIViewController? {
            var current: UIViewController? = anchor
            while let vc = current {
                if let presented = vc.presentedViewController,
                   presented !== presentedController || presented.isBeingDismissed {
                    return presented
                }
                if vc === root { break }
                current = vc.parent
            }
            return nil
        }

        private func scheduleRetryIfNeeded(waitingOn blocking: UIViewController, presenter: UIViewController) {
            guard !retryScheduled, retryCount < 40 else { return }
            retryScheduled = true
            retryCount += 1
            let resume = { [weak self] in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.retryScheduled = false
                    self.syncPresentation()
                }
            }
            if let transition = blocking.transitionCoordinator ?? presenter.transitionCoordinator {
                transition.animate(alongsideTransition: nil) { _ in resume() }
            } else if blocking.isBeingDismissed || blocking.isBeingPresented {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { resume() }
            } else if item.wrappedValue != nil && retryCount < 20 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { resume() }
            } else {
                retryScheduled = false
            }
        }
    }
}

private final class HorizontalCoverHostingController<Content: View>: UIHostingController<Content> {
    let transitionController = HorizontalSwipeTransitionController()
    var representedItemID: AnyHashable
    var dismissRequestedByBinding = false
    var shouldClearBindingOnDismiss = true
    var onDidDismiss: (() -> Void)?
    private var notifiedDismiss = false

    init(rootView: Content, representedItemID: AnyHashable) {
        self.representedItemID = representedItemID
        super.init(rootView: rootView)
        modalPresentationStyle = .overFullScreen
        modalPresentationCapturesStatusBarAppearance = true
        transitioningDelegate = transitionController
    }

    @available(*, unavailable)
    required init?(coder aDecoder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        view.accessibilityViewIsModal = true
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if !notifiedDismiss && (isBeingDismissed || presentingViewController == nil) {
            notifiedDismiss = true
            onDidDismiss?()
        }
    }
}
#endif

@MainActor enum CinemaPlatform {
    private static var sleepAssertionOwners: Set<UUID> = []
    private static let legacySleepOwner = UUID()
    #if os(macOS)
    static let minimumSystem = "macOS 15.0"
    static let decoderName = "VLCKit"
    static let decoderVersion = "3.7.3"
    private static var sleepAssertion: IOPMAssertionID = 0
    #else
    static let minimumSystem = "iOS 18.0"
    static let decoderName = "MobileVLCKit"
    static let decoderVersion = "3.7.4"
    #endif
    static func videoView(frame: CGRect = .zero) -> CinemaVideoView {
        #if os(macOS)
        let view = CinemaVideoView()
        view.frame = frame
        view.backColor = .black
        return view
        #else
        let view = CinemaVideoView(frame: frame)
        view.backgroundColor = .black
        return view
        #endif
    }
    static func copy(_ text: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #else
        UIPasteboard.general.string = text
        #endif
    }
    static func preventSleep(_ enabled: Bool, owner: UUID) {
        if enabled {
            sleepAssertionOwners.insert(owner)
        } else {
            sleepAssertionOwners.remove(owner)
        }
        applyPreventSleep(!sleepAssertionOwners.isEmpty)
    }
    static func preventSleep(_ enabled: Bool) {
        preventSleep(enabled, owner: legacySleepOwner)
    }
    #if DEBUG
    static var isPreventingSleep: Bool { !sleepAssertionOwners.isEmpty }
    #endif
    private static func applyPreventSleep(_ enabled: Bool) {
        #if os(macOS)
        if enabled, sleepAssertion == 0 {
            IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn), "DriveCinema 播放视频" as CFString, &sleepAssertion)
        } else if !enabled, sleepAssertion != 0 {
            IOPMAssertionRelease(sleepAssertion); sleepAssertion = 0
        }
        #else
        UIApplication.shared.isIdleTimerDisabled = enabled
        #endif
    }
    static func toggleFullScreen() {
        #if os(macOS)
        NSApp.keyWindow?.toggleFullScreen(nil)
        #endif
    }
}
