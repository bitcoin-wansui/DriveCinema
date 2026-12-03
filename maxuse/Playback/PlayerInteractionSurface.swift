import SwiftUI
#if os(macOS)
import AppKit

struct PlayerInteractionSurface: NSViewRepresentable {
    var onTap: () -> Void
    var onBack: () -> Void
    var onLongPress: (Bool) -> Void = { _ in }
    var onPrepareInteractiveBack: () -> Void = {}
    func makeNSView(context: Context) -> PlayerInteractionControl {
        PlayerInteractionControl(onTap: onTap, onBack: onBack, onLongPress: onLongPress)
    }
    func updateNSView(_ view: PlayerInteractionControl, context: Context) {
        view.onTap = onTap; view.onBack = onBack; view.onLongPress = onLongPress
    }
}
final class PlayerInteractionControl: NSView {
    var onTap: () -> Void
    var onBack: () -> Void
    var onLongPress: (Bool) -> Void
    private var holdWork: DispatchWorkItem?
    private(set) var isLongPressing = false
    init(onTap: @escaping () -> Void, onBack: @escaping () -> Void, onLongPress: @escaping (Bool) -> Void = { _ in }) {
        self.onTap = onTap; self.onBack = onBack; self.onLongPress = onLongPress
        super.init(frame: .zero)
        setAccessibilityLabel("显示或隐藏播放控制")
        setAccessibilityRole(.button)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func mouseDown(with event: NSEvent) {
        holdWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.beginLongPress() }
        holdWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }
    override func mouseUp(with event: NSEvent) {
        holdWork?.cancel(); holdWork = nil
        if isLongPressing { endLongPress() }
        else { onTap() }
    }
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil { endLongPress() }
    }
    func beginLongPress() {
        holdWork?.cancel(); holdWork = nil
        guard !isLongPressing else { return }
        isLongPressing = true
        onLongPress(true)
    }
    func endLongPress() {
        holdWork?.cancel(); holdWork = nil
        guard isLongPressing else { return }
        isLongPressing = false
        onLongPress(false)
    }
    override func accessibilityPerformPress() -> Bool { onTap(); return true }
}
#else
import UIKit
import ObjectiveC

// Keep touch handling separate from the UIView into which VLC inserts its renderer.
// This surface sits below the controls; buttons and the slider keep their own touches.
struct PlayerInteractionSurface: UIViewRepresentable {
    var onTap: () -> Void
    var onBack: () -> Void
    var onLongPress: (Bool) -> Void = { _ in }
    var onPrepareInteractiveBack: () -> Void = {}
    func makeUIView(context: Context) -> PlayerInteractionControl {
        PlayerInteractionControl(onTap: onTap, onBack: onBack, onLongPress: onLongPress, onPrepareInteractiveBack: onPrepareInteractiveBack)
    }
    func updateUIView(_ view: PlayerInteractionControl, context: Context) {
        view.onTap = onTap
        view.onBack = onBack
        view.onLongPress = onLongPress
        view.onPrepareInteractiveBack = onPrepareInteractiveBack
    }
}

final class PlayerInteractionControl: UIControl {
    var onTap: () -> Void
    var onBack: () -> Void
    var onLongPress: (Bool) -> Void
    var onPrepareInteractiveBack: () -> Void
    private(set) var isLongPressing = false
    init(onTap: @escaping () -> Void, onBack: @escaping () -> Void, onLongPress: @escaping (Bool) -> Void = { _ in }, onPrepareInteractiveBack: @escaping () -> Void = {}) {
        self.onTap = onTap
        self.onBack = onBack
        self.onLongPress = onLongPress
        self.onPrepareInteractiveBack = onPrepareInteractiveBack
        super.init(frame: .zero)
        backgroundColor = .clear
        accessibilityLabel = "显示或隐藏播放控制"
        accessibilityTraits = .button
        isAccessibilityElement = true
        addAction(UIAction { [weak self] _ in
            guard let self, !self.isLongPressing else { return }
            self.onTap()
        }, for: .touchUpInside)
        let back = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(edgeBack(_:)))
        back.edges = .left
        addGestureRecognizer(back)
        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(longPressed(_:)))
        longPress.minimumPressDuration = 0.35
        longPress.allowableMovement = 24
        longPress.require(toFail: back)
        addGestureRecognizer(longPress)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func accessibilityActivate() -> Bool { onTap(); return true }
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil, let presentedVC = owningPresentedViewController() {
            HorizontalSwipeTransitionController.attachIfNeeded(to: presentedVC)
        }
    }
    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil, isLongPressing { endLongPress() }
    }
    func beginLongPress() {
        guard !isLongPressing else { return }
        isLongPressing = true
        onLongPress(true)
    }
    func endLongPress() {
        guard isLongPressing else { return }
        isLongPressing = false
        onLongPress(false)
    }
    @objc private func longPressed(_ gesture: UILongPressGestureRecognizer) {
        switch gesture.state {
        case .began:
            beginLongPress()
        case .ended, .cancelled, .failed:
            endLongPress()
        default:
            break
        }
    }
    @objc private func edgeBack(_ gesture: UIScreenEdgePanGestureRecognizer) {
        let referenceView = owningPresentedViewController()?.view.window ?? window ?? self
        let translationX = gesture.translation(in: referenceView).x
        let velocityX = gesture.velocity(in: referenceView).x
        handleEdgeBack(state: gesture.state, translationX: translationX, velocityX: velocityX)
    }

    func handleEdgeBack(state: UIGestureRecognizer.State, translationX: CGFloat, velocityX: CGFloat) {
        guard let presentedVC = owningPresentedViewController() else {
            guard state == .ended else { return }
            if translationX > 70 || (translationX > 20 && velocityX > 500) { onBack() }
            return
        }
        let controller = HorizontalSwipeTransitionController.attachIfNeeded(to: presentedVC)
        let width = max(presentedVC.view.bounds.width, 1)
        let clampedX = max(0, translationX)
        let progress = min(max(clampedX / width, 0), 1)

        switch state {
        case .began:
            endLongPress()
            guard !presentedVC.isBeingDismissed,
                  !presentedVC.isBeingPresented,
                  presentedVC.presentedViewController == nil,
                  presentedVC.transitionCoordinator == nil else { return }
            let interaction = UIPercentDrivenInteractiveTransition()
            interaction.completionCurve = .easeOut
            controller.beginInteractive(interaction)
            presentedVC.dismiss(animated: true)
        case .changed:
            controller.interactiveTransition?.update(progress)
        case .ended:
            guard let interaction = controller.interactiveTransition else { return }
            let shouldDismiss = velocityX > -300 && (progress > 0.35 || (clampedX > 24 && velocityX > 500))
            if shouldDismiss {
                onPrepareInteractiveBack()
                interaction.finish()
                controller.clearInteractive()
            } else {
                interaction.cancel()
                controller.clearInteractive()
            }
        case .cancelled, .failed:
            guard let interaction = controller.interactiveTransition else { return }
            interaction.cancel()
            controller.clearInteractive()
        default:
            break
        }
    }

    private func owningPresentedViewController() -> UIViewController? {
        var responder: UIResponder? = next
        while let current = responder {
            if let vc = current as? UIViewController,
               let presenter = vc.presentingViewController,
               presenter.presentedViewController === vc {
                return vc
            }
            responder = current.next
        }
        return nil
    }
}

@MainActor final class HorizontalSwipeTransitionController: NSObject, UIViewControllerTransitioningDelegate {
    private static var associatedKey: UInt8 = 0
    private(set) var interactiveTransition: UIPercentDrivenInteractiveTransition?

    static func existing(on viewController: UIViewController) -> HorizontalSwipeTransitionController? {
        if let delegate = viewController.transitioningDelegate as? HorizontalSwipeTransitionController {
            return delegate
        }
        return objc_getAssociatedObject(viewController, &associatedKey) as? HorizontalSwipeTransitionController
    }

    @discardableResult
    static func attachIfNeeded(to viewController: UIViewController) -> HorizontalSwipeTransitionController {
        if let existing = existing(on: viewController) {
            if viewController.transitioningDelegate !== existing {
                viewController.transitioningDelegate = existing
            }
            return existing
        }
        let controller = HorizontalSwipeTransitionController()
        objc_setAssociatedObject(viewController, &associatedKey, controller, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        viewController.transitioningDelegate = controller
        return controller
    }

    func beginInteractive(_ interaction: UIPercentDrivenInteractiveTransition) {
        interactiveTransition = interaction
    }

    func clearInteractive() {
        interactiveTransition = nil
    }

    func animationController(forPresented presented: UIViewController, presenting: UIViewController, source: UIViewController) -> (any UIViewControllerAnimatedTransitioning)? {
        HorizontalSlideAnimator(isPresenting: true)
    }

    func animationController(forDismissed dismissed: UIViewController) -> (any UIViewControllerAnimatedTransitioning)? {
        HorizontalSlideAnimator(isPresenting: false)
    }

    func interactionControllerForDismissal(using animator: any UIViewControllerAnimatedTransitioning) -> (any UIViewControllerInteractiveTransitioning)? {
        interactiveTransition
    }
}

final class HorizontalSlideAnimator: NSObject, UIViewControllerAnimatedTransitioning {
    let isPresenting: Bool
    /// One animator per transition. A property animator lets an interactive dismissal hand its
    /// remaining run to Core Animation when the finger lifts, so main-thread work cannot stall it.
    private var animator: UIViewPropertyAnimator?
    init(isPresenting: Bool) { self.isPresenting = isPresenting }

    func transitionDuration(using transitionContext: (any UIViewControllerContextTransitioning)?) -> TimeInterval {
        0.32
    }

    func animateTransition(using transitionContext: any UIViewControllerContextTransitioning) {
        interruptibleAnimator(using: transitionContext).startAnimation()
    }

    func interruptibleAnimator(using transitionContext: any UIViewControllerContextTransitioning) -> any UIViewImplicitlyAnimating {
        if let animator { return animator }
        let animator = isPresenting ? presentation(transitionContext) : dismissal(transitionContext)
        self.animator = animator
        return animator
    }

    func animationEnded(_ transitionCompleted: Bool) { animator = nil }

    private static func dropShadow(on view: UIView) {
        view.layer.shadowColor = UIColor.black.cgColor
        view.layer.shadowOpacity = 0.35
        view.layer.shadowRadius = 12
        view.layer.shadowOffset = CGSize(width: -4, height: 0)
        // Without a path the shadow of this full-screen view is rendered offscreen every frame.
        view.layer.shadowPath = UIBezierPath(rect: view.bounds).cgPath
    }

    private static func clearShadow(on view: UIView) {
        view.layer.shadowOpacity = 0
        view.layer.shadowPath = nil
    }

    private func presentation(_ transitionContext: any UIViewControllerContextTransitioning) -> UIViewPropertyAnimator {
        let duration = transitionDuration(using: transitionContext)
        guard let toVC = transitionContext.viewController(forKey: .to),
              let toView = transitionContext.view(forKey: .to) else {
            let animator = UIViewPropertyAnimator(duration: duration, curve: .linear)
            animator.addCompletion { _ in transitionContext.completeTransition(false) }
            return animator
        }
        let container = transitionContext.containerView
        let fromViewInContext = transitionContext.view(forKey: .from)
        let parallaxView = fromViewInContext ?? transitionContext.viewController(forKey: .from)?.view
        let resolvedFrame = transitionContext.finalFrame(for: toVC)
        let finalFrame = resolvedFrame.isEmpty ? container.bounds : resolvedFrame
        let width = max(finalFrame.width, container.bounds.width, 1)

        let dimmer = UIView(frame: container.bounds)
        dimmer.backgroundColor = .black
        dimmer.alpha = 0
        dimmer.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        if let fromViewInContext { container.insertSubview(dimmer, aboveSubview: fromViewInContext) }
        else { container.addSubview(dimmer) }

        toView.frame = finalFrame
        toView.layoutIfNeeded()
        toView.transform = CGAffineTransform(translationX: width, y: 0)
        Self.dropShadow(on: toView)
        container.addSubview(toView)

        let animator = UIViewPropertyAnimator(duration: duration, dampingRatio: 1.0) {
            toView.transform = .identity
            parallaxView?.transform = CGAffineTransform(translationX: -width * 0.25, y: 0)
            dimmer.alpha = 0.32
        }
        animator.isUserInteractionEnabled = true
        animator.addCompletion { _ in
            parallaxView?.transform = .identity
            toView.transform = .identity
            Self.clearShadow(on: toView)
            dimmer.removeFromSuperview()
            let completed = !transitionContext.transitionWasCancelled
            if !completed { toView.removeFromSuperview() }
            transitionContext.completeTransition(completed)
        }
        return animator
    }

    private func dismissal(_ transitionContext: any UIViewControllerContextTransitioning) -> UIViewPropertyAnimator {
        let duration = transitionDuration(using: transitionContext)
        guard let fromVC = transitionContext.viewController(forKey: .from),
              let fromView = transitionContext.view(forKey: .from) else {
            let animator = UIViewPropertyAnimator(duration: duration, curve: .linear)
            animator.addCompletion { _ in transitionContext.completeTransition(false) }
            return animator
        }
        let container = transitionContext.containerView
        let toVC = transitionContext.viewController(forKey: .to)
        let toViewInContext = transitionContext.view(forKey: .to)
        let parallaxView = toViewInContext ?? toVC?.view
        let initialFrame = transitionContext.initialFrame(for: fromVC)
        let width = max(initialFrame.width, container.bounds.width, 1)

        if let toViewInContext {
            let resolvedFrame = toVC.map { transitionContext.finalFrame(for: $0) } ?? .zero
            toViewInContext.frame = resolvedFrame.isEmpty ? container.bounds : resolvedFrame
            toViewInContext.layoutIfNeeded()
            container.insertSubview(toViewInContext, belowSubview: fromView)
        }
        parallaxView?.transform = CGAffineTransform(translationX: -width * 0.25, y: 0)

        let dimmer = UIView(frame: container.bounds)
        dimmer.backgroundColor = .black
        dimmer.alpha = 0.32
        dimmer.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.insertSubview(dimmer, belowSubview: fromView)
        Self.dropShadow(on: fromView)

        let animator = UIViewPropertyAnimator(duration: duration, curve: transitionContext.isInteractive ? .linear : .easeOut) {
            fromView.transform = CGAffineTransform(translationX: width, y: 0)
            parallaxView?.transform = .identity
            dimmer.alpha = 0
        }
        animator.addCompletion { _ in
            parallaxView?.transform = .identity
            fromView.transform = .identity
            Self.clearShadow(on: fromView)
            dimmer.removeFromSuperview()
            let completed = !transitionContext.transitionWasCancelled
            if completed { fromView.removeFromSuperview() }
            else { toViewInContext?.removeFromSuperview() }
            transitionContext.completeTransition(completed)
        }
        return animator
    }
}

#endif
