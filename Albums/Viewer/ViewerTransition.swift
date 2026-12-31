import UIKit
import AVFoundation

/// Keep the grid in place, including while the user pulls a page down and changes
/// their mind. UIKit owns presentation and dismissal, including status bar changes.
private final class ViewerPresentation: UIPresentationController {
    override var shouldRemovePresentersView: Bool { false }
    override var frameOfPresentedViewInContainerView: CGRect { containerView?.bounds ?? .zero }

    override func containerViewWillLayoutSubviews() {
        super.containerViewWillLayoutSubviews()
        presentedView?.frame = frameOfPresentedViewInContainerView
    }
}

extension MediaViewerController: UIViewControllerTransitioningDelegate {
    func presentationController(forPresented presented: UIViewController, presenting: UIViewController?,
                                source: UIViewController) -> UIPresentationController? {
        ViewerPresentation(presentedViewController: presented, presenting: presenting)
    }

    func animationController(forPresented presented: UIViewController, presenting: UIViewController,
                             source: UIViewController) -> UIViewControllerAnimatedTransitioning? {
        ViewerTransition(opening: true)
    }

    func animationController(forDismissed dismissed: UIViewController) -> UIViewControllerAnimatedTransitioning? {
        ViewerTransition(opening: false)
    }
}

private final class ViewerTransition: NSObject, UIViewControllerAnimatedTransitioning {
    let opening: Bool
    init(opening: Bool) { self.opening = opening; super.init() }

    func transitionDuration(using transitionContext: UIViewControllerContextTransitioning?) -> TimeInterval {
        UIAccessibility.isReduceMotionEnabled ? 0.15 : (opening ? 0.32 : 0.27)
    }

    func animateTransition(using context: UIViewControllerContextTransitioning) {
        let host = context.containerView
        guard let viewer = context.viewController(forKey: opening ? .to : .from) as? MediaViewerController,
              let layer = context.view(forKey: opening ? .to : .from) ?? viewer.view else {
            context.completeTransition(false)
            return
        }
        if opening {
            layer.frame = context.finalFrame(for: viewer)
            host.addSubview(layer)
            layer.layoutIfNeeded()
        }
        let page = viewer.currentPage
        let source = viewer.thumbnailAt?(viewer.index)
        let bitmap = page?.preview ?? source?.image
        let duration = transitionDuration(using: context)
        layer.alpha = opening ? 0 : 1

        // A different thumbnail is never substituted if the current one disappeared.
        guard !UIAccessibility.isReduceMotionEnabled, let source, source.window === host.window,
              source.window != nil, !source.isHidden, let bitmap, let page, !page.isMagnified,
              source.bounds.width > 0, source.bounds.height > 0,
              host.bounds.intersects(source.convert(source.bounds, to: host)) else {
            UIView.animate(withDuration: min(0.19, duration), animations: {
                layer.alpha = self.opening ? 1 : 0
            }, completion: { _ in
                let cancelled = context.transitionWasCancelled
                if cancelled { layer.alpha = 1 }
                context.completeTransition(!cancelled)
            })
            return
        }
        let small = source.convert(source.bounds, to: host)
        let large = page.preview == nil
            ? AVMakeRect(aspectRatio: bitmap.size, insideRect: layer.convert(layer.bounds, to: host))
            : page.imageRect(in: host)
        let snapshot = UIImageView(image: bitmap)
        snapshot.contentMode = .scaleAspectFill
        snapshot.clipsToBounds = true
        snapshot.frame = opening ? small : large
        snapshot.layer.cornerCurve = .continuous
        snapshot.layer.cornerRadius = opening ? source.layer.cornerRadius : 0
        snapshot.isAccessibilityElement = false
        host.addSubview(snapshot)
        let initialAlpha = source.alpha
        source.alpha = 0
        viewer.pager.alpha = 0

        UIView.animateKeyframes(withDuration: duration, delay: 0, options: [.calculationModeCubic], animations: {
            UIView.addKeyframe(withRelativeStartTime: 0, relativeDuration: 1) {
                snapshot.frame = self.opening ? large : small
                snapshot.layer.cornerRadius = self.opening ? 0 : source.layer.cornerRadius
                layer.alpha = self.opening ? 1 : 0
            }
            if self.opening {
                UIView.addKeyframe(withRelativeStartTime: 0.65, relativeDuration: 0.35) {
                    viewer.pager.alpha = 1
                    snapshot.alpha = 0
                }
            }
        }, completion: { _ in
            let cancelled = context.transitionWasCancelled
            snapshot.removeFromSuperview()
            viewer.pager.alpha = 1
            source.alpha = initialAlpha
            if cancelled { layer.alpha = 1 }
            context.completeTransition(!cancelled)
        })
    }
}
