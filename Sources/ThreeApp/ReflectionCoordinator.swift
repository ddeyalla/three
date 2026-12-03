import AppKit
import Observation
import ThreeCore

/// The reflection prompt: when it opens, what it shows, and when the panel closes because the block changed.
/// It reads and writes nothing in the Store; AppModel does the writes and the reloads.
@MainActor
@Observable
final class ReflectionCoordinator {
    private(set) var presentation: ReflectionPresentation?

    /// The block (session + planned length) whose end already opened the panel.
    /// Extending changes the length, which re-arms it, whoever extended.
    @ObservationIgnored private var reflectedBlock: String?
    @ObservationIgnored private var suspendedReflectionID: String?
    /// The note typed so far, saved with a prompt that times out.
    @ObservationIgnored private(set) var note = ""
    @ObservationIgnored private let recovery: SleepRecoveryController
    @ObservationIgnored private let clock: () -> RecoveryInstant
    @ObservationIgnored private let runsSystemEffects: Bool
    @ObservationIgnored let panel: ReflectionPanelController

    init(recovery: SleepRecoveryController, clock: @escaping () -> RecoveryInstant, runsSystemEffects: Bool) {
        self.recovery = recovery
        self.clock = clock
        self.runsSystemEffects = runsSystemEffects
        panel = ReflectionPanelController()
    }

    /// Lets the end of `running` prompt again, as when sleep recovery changed it or a paused block's prompt closed.
    func rearm() { reflectedBlock = nil }

    /// Opens the prompt at the end of a focus block, once per block, with the chime.
    func promptIfBlockEnded(running: Session?, task: TaskRow?, now: Date) {
        guard let running, running.kind == .focus, !running.isPaused, !recovery.suspendsReconciliation(for: running),
              running.remaining(at: now) <= 0, reflectedBlock != blockKey(running), presentation == nil else { return }
        reflectedBlock = blockKey(running)
        if runsSystemEffects, UserDefaults.standard.object(forKey: "chime") as? Bool ?? true { NSSound(named: "Glass")?.play() }
        show(.live(ReflectionPrompt(session: running, openedAt: now), task: task))
    }

    /// The live prompt that has gone unanswered past its deadline, for AppModel to save as a deferred reflection.
    func expiredPrompt(running: Session?, now: Date) -> ReflectionPrompt? {
        guard case .live(let prompt, _) = presentation?.content, !recovery.suspendsReconciliation(for: running),
              now >= prompt.deadline else { return nil }
        return prompt
    }

    /// Finish early: brings an open panel forward, or opens the prompt for the running focus block.
    func openEarly(running: Session?, task: TaskRow?) {
        if presentation != nil {
            if runsSystemEffects { panel.activate() }
            return
        }
        guard let running, running.kind == .focus else { return }
        reflectedBlock = blockKey(running)
        show(.live(ReflectionPrompt(session: running, openedAt: clock().date), task: task), takeFocus: true)
    }

    func review(_ saved: DeferredReflection) {
        guard presentation == nil else { return }
        show(.saved(saved))
    }

    /// Typing or choosing keeps a live prompt open: its deadline restarts from now.
    func activity(note: String) {
        guard case .live(let prompt, let task) = presentation?.content else { return }
        self.note = note
        presentation?.content = .live(ReflectionPrompt(session: prompt.session, openedAt: clock().date), task: task)
    }

    /// Closing a prompt opened before the planned end keeps the timer as it is, so the end still prompts.
    func closeLive(running: Session?) {
        if let running, running.remaining(at: clock().date) > 0 { reflectedBlock = nil }
        hide()
    }

    func hide() {
        presentation = nil
        suspendedReflectionID = nil
        if runsSystemEffects { panel.hide() }
    }

    private func show(_ presentation: ReflectionPresentation, takeFocus: Bool = false) {
        self.presentation = presentation
        note = presentation.session.note ?? ""
        if runsSystemEffects { panel.show(presentation, takeFocus: takeFocus || presentation.isSaved) }
    }

    /// Follows the running block and the saved reflections after a reload: a recovery trim updates the prompt,
    /// and a prompt whose block or saved reflection is gone closes.
    func reconcile(running: Session?, task: TaskRow?, deferred: [DeferredReflection], now: Date) {
        if case .live(let prompt, _) = presentation?.content, let running {
            var expected = prompt.session
            expected.recoveryTrimSeconds = running.recoveryTrimSeconds
            let sameBlock = ReflectionPrompt(session: expected, openedAt: prompt.openedAt).matches(running)
            if sameBlock {
                if recovery.suspendsReconciliation(for: running) {
                    suspendedReflectionID = running.id
                    if prompt.session.recoveryTrimSeconds != running.recoveryTrimSeconds {
                        presentation?.content = .live(ReflectionPrompt(session: running, openedAt: prompt.openedAt), task: task)
                    }
                } else if suspendedReflectionID == running.id || prompt.session.recoveryTrimSeconds != running.recoveryTrimSeconds {
                    presentation?.content = .live(ReflectionPrompt(session: running, openedAt: now), task: task)
                    suspendedReflectionID = nil
                    reflectedBlock = blockKey(running)
                }
            }
        }
        switch presentation?.content {
        case .live(let prompt, _) where !prompt.matches(running):
            hide()
            if running?.isPaused == true { reflectedBlock = nil }
        case .saved(let saved):
            if let current = deferred.first(where: { $0.id == saved.id }) {
                if current.session != saved.session { presentation?.content = .saved(current) }
            } else {
                hide()
            }
        default:
            break
        }
    }

    private func blockKey(_ s: Session) -> String { "\(s.id)/\(s.plannedSeconds)/\(s.plannedEnd.timeIntervalSince1970)" }
}

@MainActor @Observable
final class ReflectionPresentation {
    enum Content {
        case live(ReflectionPrompt, task: TaskRow?)
        case saved(DeferredReflection)
    }

    var content: Content

    private init(_ content: Content) { self.content = content }

    static func live(_ prompt: ReflectionPrompt, task: TaskRow?) -> ReflectionPresentation {
        ReflectionPresentation(.live(prompt, task: task))
    }

    static func saved(_ reflection: DeferredReflection) -> ReflectionPresentation {
        ReflectionPresentation(.saved(reflection))
    }

    var session: Session {
        switch content {
        case .live(let prompt, _): prompt.session
        case .saved(let saved): saved.session
        }
    }

    var task: TaskRow? {
        switch content {
        case .live(_, let task): task
        case .saved(let saved): saved.task
        }
    }

    var isSaved: Bool {
        if case .saved = content { return true }
        return false
    }
}
