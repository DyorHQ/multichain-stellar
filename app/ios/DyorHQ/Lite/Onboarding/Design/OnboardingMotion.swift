// Onboarding's timing and movement (the approved "Trailhead" spec): every wait it makes, one cancellation-safe pause
// to make it with, the hand-off after the system's own sign-in UI, the transitions its screens and steps use, the
// entrance each item plays, the finger-down observer that holds auto-advance, and its VoiceOver announcements.
// Onboarding never waits with a sleep whose cancellation is ignored: a cancelled wait must stop what follows it.
// Springs come from `Motion` (Lite/Design/Motion.swift), unchanged. Internal builds only (STELLAR_LITE).
#if STELLAR_LITE
import SwiftUI
import UIKit

/// Every wait onboarding makes, and the one way to make it (`pause`).
enum OnboardingTiming {
    /// Between one item's entrance and the next, in seconds.
    static let stagger = 0.04
    /// A button label's crossfade, in seconds.
    static let labelCrossfade = 0.15
    /// The track's line and discs fade in this long after the step, in seconds.
    static let trackDelay = 0.12
    /// The dock enters this long after the step, in seconds.
    static let dockDelay = 0.3
    /// After the system's sign-in UI has gone, before the steps come on.
    static let handoff: Duration = .milliseconds(250)
    /// The launch screen shows its spinner only after this long.
    static let launchSpinner: Duration = .milliseconds(1200)
    /// A sign-in that hasn't answered by now says it is still working.
    static let slowSignIn: Duration = .seconds(3)
    /// The signed-in card comes up once the setup has settled (about 500 ms) and 400 ms more.
    static let cardDelay: Duration = .milliseconds(900)
    /// The signed-in card stays this long, then goes by itself (not under VoiceOver).
    static let cardHold: Duration = .seconds(4)
    /// The finished setup's last check shows this long before the screen moves on, and this long with Reduce Motion.
    static let advanceHold: Duration = .milliseconds(600)
    static let advanceHoldReduced: Duration = .milliseconds(150)
    /// A claim of test XLM that hasn't landed by now says it is still working.
    static let slowClaim: Duration = .seconds(8)
    /// A setup that is still running after this long says so.
    static let stall: Duration = .seconds(20)
    /// "Copied" shows this long.
    static let copied: Duration = .milliseconds(1500)
    /// Validation waits for typing to rest this long.
    static let validationDebounce: Duration = .milliseconds(150)
    /// An unknown word is pointed out only once typing has rested this long.
    static let wordErrorPause: Duration = .milliseconds(600)
    /// The email code's "sent" note shows this long.
    static let codeToast: Duration = .seconds(4)
    /// Focus moves this long after an announcement, so VoiceOver finishes it first.
    static let focusAfterAnnounce: Duration = .milliseconds(500)
    /// A new screen has finished its transition by now.
    static let screenSettled: Duration = .milliseconds(450)
    /// The traveller waits at most this long for the track's capsule to report where it is.
    static let flightTimeout: Duration = .milliseconds(300)
    /// Between two reads of the account while test XLM is on its way, and how many reads at most.
    static let claimPollInterval: Duration = .seconds(2)
    static let claimPolls = 15
    /// The email code can be sent again after this many seconds.
    static let resendSeconds = 30
    /// While the system's sign-in UI may still be up: how often it is checked, and how many times at most (3 s).
    static let systemUIPoll: Duration = .milliseconds(50)
    static let systemUIPolls = 60
    /// An entrance's item takes touches once it is past half its opacity: this long after its delay, in seconds, and
    /// this long with Reduce Motion. Reduce Motion's fade is a 0.2 s ease-out, the Bezier curve with control points
    /// (0, 0) and (0.58, 1): along it, opacity is 3s^2 - 2s^3, a half at s = 0.5, where the time is
    /// 3 * 0.5 * 0.5^2 * 0.58 + 0.5^3 = 0.3425 of the fade's, 0.0685 s, rounded up to 0.07 s.
    static let entranceLive = 0.12
    static let entranceLiveReduced = 0.07

    /// Waits `duration`. False when the task was cancelled before or during the wait: the caller returns, and nothing
    /// that was to follow the wait happens.
    static func pause(_ duration: Duration) async -> Bool {
        do {
            try await Task.sleep(for: duration)
            return !Task.isCancelled
        } catch {
            return false
        }
    }

    /// Waits until the system's own UI (a sign-in sheet, a passkey or Face ID prompt) has gone and the app is active
    /// again, for at most three seconds, then `handoff` more, so the steps never come on under a closing sheet. False
    /// when the task was cancelled.
    @MainActor
    static func afterSystemUI(isPrompting: @MainActor () -> Bool) async -> Bool {
        for _ in 0..<systemUIPolls {
            if UIApplication.shared.applicationState == .active && !isPrompting() && !BiometricGate.isPrompting { break }
            guard await pause(systemUIPoll) else { return false }
        }
        return await pause(handoff)
    }
}

/// Onboarding's animations: the spring everything settles with (`Motion.settle`) and a label's crossfade.
enum OnboardingMotion {
    /// Critically damped, no bounce; a short fade's timing with Reduce Motion (`Motion.settle(reduceMotion:)`).
    static func settle(_ reduceMotion: Bool) -> Animation {
        Motion.settle(reduceMotion: reduceMotion)
    }

    /// A label or figure changing in place.
    static let crossfade = Animation.easeInOut(duration: OnboardingTiming.labelCrossfade)
}

extension AnyTransition {
    /// A step's content as the step changes. It inserts as it is (each item plays its own entrance,
    /// `onboardingEntrance`, 24 pt from the side), and leaves 24 pt the way it is going: toward leading going forward,
    /// toward trailing going back. A fade with Reduce Motion.
    static func onboardingStep(forward: Bool, reduceMotion: Bool) -> AnyTransition {
        guard !reduceMotion else { return .opacity }
        let shift = OnboardingLayout.stepShift
        return .asymmetric(insertion: .identity, removal: .offset(x: forward ? -shift : shift).combined(with: .opacity))
    }

    /// A whole view entering and leaving from one side, 24 pt with a fade: Landing from leading after a sign-out, the
    /// Blocked screen from trailing. A fade with Reduce Motion.
    static func onboardingEnter(fromLeading: Bool, reduceMotion: Bool) -> AnyTransition {
        guard !reduceMotion else { return .opacity }
        let shift = OnboardingLayout.stepShift
        return .offset(x: fromLeading ? -shift : shift).combined(with: .opacity)
    }

    /// Rising `distance` into place with a fade (a card, an error); a fade with Reduce Motion.
    static func onboardingRise(_ distance: CGFloat, reduceMotion: Bool) -> AnyTransition {
        reduceMotion ? .opacity : .offset(y: distance).combined(with: .opacity)
    }
}

extension View {
    /// An item's entrance: hidden until `shown`, then in with `Motion.settle` after `delay` seconds, from `rise` points
    /// below and `dx` to the side (a fade with Reduce Motion). It takes touches only once it is past half its opacity,
    /// so nothing invisible can be tapped. `plays` false shows it as `shown` says, at once, and it is tappable at once.
    func onboardingEntrance(_ shown: Bool, plays: Bool = true, rise: CGFloat = 0, dx: CGFloat = 0, delay: Double = 0) -> some View {
        modifier(OnboardingEntrance(shown: shown, plays: plays, rise: rise, dx: dx, delay: delay))
    }

    /// Sets `isDown` while a finger is on this view, without taking the touch from anything under it (buttons,
    /// scrolling): auto-advance waits while the user is touching the screen.
    func onboardingTouches(_ isDown: Binding<Bool>) -> some View {
        gesture(OnboardingTouchRecognizer(isDown: isDown))
    }
}

/// `onboardingEntrance`: the item's opacity, offset and hit-testing as its entrance plays.
private struct OnboardingEntrance: ViewModifier {
    let shown: Bool
    let plays: Bool
    let rise: CGFloat
    let dx: CGFloat
    let delay: Double
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Whether it takes touches: at once when nothing plays, else once it is past half its opacity.
    @State private var live: Bool

    init(shown: Bool, plays: Bool, rise: CGFloat, dx: CGFloat, delay: Double) {
        self.shown = shown
        self.plays = plays
        self.rise = rise
        self.dx = dx
        self.delay = delay
        _live = State(initialValue: !plays)
    }

    func body(content: Content) -> some View {
        let still = shown || reduceMotion || !plays
        content
            .opacity(shown ? 1 : 0)
            .offset(x: still ? 0 : dx, y: still ? 0 : rise)
            .animation(plays ? OnboardingMotion.settle(reduceMotion).delay(reduceMotion ? 0 : delay) : nil, value: shown)
            .allowsHitTesting(live)
            .task(id: shown) {
                guard plays else {
                    live = shown
                    return
                }
                if shown {
                    let wait = reduceMotion ? OnboardingTiming.entranceLiveReduced : delay + OnboardingTiming.entranceLive
                    guard await OnboardingTiming.pause(.seconds(wait)) else { return }
                    live = true
                } else {
                    live = false
                }
            }
    }
}

/// A finger on the screen, seen without being taken: a long press that begins at once, never fails for moving, keeps
/// every touch for the views under it and recognizes alongside every other gesture (the scroll's pan, buttons).
private struct OnboardingTouchRecognizer: UIGestureRecognizerRepresentable {
    @Binding var isDown: Bool

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UILongPressGestureRecognizer {
        let recognizer = UILongPressGestureRecognizer()
        recognizer.minimumPressDuration = 0
        recognizer.allowableMovement = .greatestFiniteMagnitude
        recognizer.cancelsTouchesInView = false
        recognizer.delaysTouchesBegan = false
        recognizer.delaysTouchesEnded = false
        recognizer.delegate = context.coordinator
        return recognizer
    }

    func handleUIGestureRecognizerAction(_ recognizer: UILongPressGestureRecognizer, context: Context) {
        switch recognizer.state {
        case .began: isDown = true
        case .ended, .cancelled, .failed: isDown = false
        default: break
        }
    }

    /// Lets the observer recognize together with every other gesture, so it never blocks one.
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            true
        }
    }
}

/// What onboarding says to VoiceOver.
@MainActor
enum OnboardingAnnounce {
    /// Said after what VoiceOver is saying now.
    static func polite(_ text: String) {
        AccessibilityNotification.Announcement(politeAnnouncement(text)).post()
    }

    /// Said at once, ahead of anything queued (a pasted secret key wiped, an error that stops the step).
    static func urgent(_ text: String) {
        AccessibilityNotification.Announcement(urgentAnnouncement(text)).post()
    }

    /// What `polite` posts: at the low priority, the only one VoiceOver queues behind its current speech (the default
    /// interrupts it).
    static func politeAnnouncement(_ text: String) -> AttributedString {
        var announcement = AttributedString(text)
        announcement.accessibilitySpeechAnnouncementPriority = .low
        return announcement
    }

    /// What `urgent` posts: at the high priority, which cuts in ahead of anything queued.
    static func urgentAnnouncement(_ text: String) -> AttributedString {
        var announcement = AttributedString(text)
        announcement.accessibilitySpeechAnnouncementPriority = .high
        return announcement
    }

    /// The screen changed: VoiceOver moves to its first element.
    static func screenChanged() {
        AccessibilityNotification.ScreenChanged(nil).post()
    }
}
#endif
