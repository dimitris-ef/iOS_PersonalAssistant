import AssistantAI
import AssistantDomain
import AssistantPersistence
import AssistantPlatform
import AssistantTools
import ExecutiveSupport
import Foundation
import PersonalMemory

/// Everything one turn produced.
/// What a Quick Task did. No conversation: nothing was kept but the
/// reminders, tasks or events it created.
public struct QuickActionResult: Sendable {
    /// The sentence to show: what happened, or why nothing did.
    public let text: String
    public let results: [ToolResult]
    public let status: AgentTurnStatus
    /// Actions that need the person's approval before they run — moving or
    /// deleting an event, cancelling an alarm. Run with
    /// `perform(_:approvedByUser:)` when they tap Approve.
    public let awaitingApproval: [ToolRequest]

    public init(
        text: String,
        results: [ToolResult],
        status: AgentTurnStatus,
        awaitingApproval: [ToolRequest] = []
    ) {
        self.text = text
        self.results = results
        self.status = status
        self.awaitingApproval = awaitingApproval
    }

    /// The requests in `plan` whose results say they are waiting for approval.
    static func awaitingApproval(
        in plan: AssistantActionPlan, results: [ToolResult]
    ) -> [ToolRequest] {
        let waiting = Set(results.filter { $0.outcome == .awaitingConfirmation }.map(\.actionID))
        return plan.actions.filter { waiting.contains($0.id) }.map(\.request)
    }
}

public struct AssistantTurnResult: Sendable {
    public let conversation: Conversation
    public let assistantMessage: Message
    public let plan: AssistantActionPlan
    public let results: [ToolResult]
    public let providerID: AIProviderIdentifier
    /// What the turn amounted to, read off the results rather than off intent.
    ///
    /// `partialSuccess` is the one that earns its keep: a compound request where
    /// the calendar was refused and the task was created is neither a success
    /// nor a failure, and the UI needs to be able to say so.
    public let status: AgentTurnStatus
    /// Set when the assistant asked something instead of acting. The question is
    /// also the assistant message, so a UI that ignores this still shows it.
    public let clarification: ClarificationRequest?
    /// Rounds, tool names, statuses, retries. No arguments and no prose — see
    /// ``AgentDiagnostics``.
    public let diagnostics: AgentDiagnostics

    public init(
        conversation: Conversation,
        assistantMessage: Message,
        plan: AssistantActionPlan,
        results: [ToolResult],
        providerID: AIProviderIdentifier,
        status: AgentTurnStatus = .success,
        clarification: ClarificationRequest? = nil,
        diagnostics: AgentDiagnostics = AgentDiagnostics()
    ) {
        self.conversation = conversation
        self.assistantMessage = assistantMessage
        self.plan = plan
        self.results = results
        self.providerID = providerID
        self.status = status
        self.clarification = clarification
        self.diagnostics = diagnostics
    }
}

public enum AssistantEngineError: Error, Sendable {
    case conversationNotFound(Conversation.ID)
}

/// Orchestrates a turn: assemble context, ask a provider, decode what it asked
/// for, plan, execute, record.
///
/// The engine owns no state of its own — everything lives in the repositories —
/// which is what makes provider swapping safe and the whole pipeline testable
/// with a scripted provider and mock platform services.
public final class AssistantEngine: Sendable {
    private let providers: AIProviderRegistry
    private let router: ModelRouter
    /// The dedicated action path, when this build has one.
    ///
    /// Optional so a composition without it — the dev harness, most tests —
    /// behaves exactly as the app did before actions were separated: every
    /// message goes to the selected chat provider.
    private let actions: MetisActionSystem?
    private let repositories: AssistantRepositories
    private let services: PlatformServices
    private let planner: any ActionPlanner
    private let executor: any ToolExecutor
    private let contextAssembler: ContextAssembler
    private let promptBuilder: SystemPromptBuilder
    private let decoder: ToolRequestDecoder
    private let dateProvider: any DateProvider
    /// The bounds on one turn: rounds, tool calls, retries, repetition.
    private let limits: AgentLimits
    /// What has already been executed, and the reason it cannot happen twice.
    /// Owned by the engine rather than made per turn, so a confirmation
    /// answered just after the turn that proposed it still finds its entry.
    private let ledger: ToolExecutionLedger
    private let summarizer = TurnSummarizer()
    private let logger: any AgentLogger

    /// The support lifecycle: what happens after a reminder is shown.
    ///
    /// Exposed so the UI and the tool layer share one route into it. Nothing
    /// else in the app is allowed to change a task's status directly.
    public let followUp: FollowUpService

    /// Recurring responsibilities: generating occurrences, recovering the late
    /// ones, expiring the ones whose window closed.
    ///
    /// Exposed for the same reason `followUp` is. The app calls `reconcileAll()`
    /// on foreground beside `followUp.reconcile()`, and both are deterministic
    /// and offline — a cold launch in a tunnel still knows what today owes.
    public let routines: RoutineService

    /// "Help me start", shared by the Today screen, Siri and the tool layer.
    public let startSupport: StartSupportService

    /// Vectors, consolidation and aging.
    ///
    /// Exposed for the same reason `followUp` is: the app runs a pass on
    /// foreground, and there must be exactly one route into it. Nothing here is
    /// required for correctness — retrieval works with no vectors at all — so a
    /// composition that never calls it still has a working assistant, just a
    /// blunter one.
    public let memoryMaintenance: MemoryMaintenanceService

    /// Works out what happened while the app was not running.
    ///
    /// Exposed here for the same reason the others are: there must be exactly
    /// one route into a pass, and the app's lifecycle coordinator needs it. It
    /// is an actor, and single-flighted, so several callers asking at once is
    /// one pass rather than a race (sections 83 and 84).
    ///
    /// Note what it is *not* given: the provider registry. Section 44 is a hard
    /// requirement, and the way to keep it is to make it structurally
    /// impossible rather than a rule someone has to remember.
    public let reconciliation: SupportReconciliationService

    public init(
        providers: AIProviderRegistry,
        repositories: AssistantRepositories,
        services: PlatformServices,
        dateProvider: any DateProvider = SystemDateProvider(),
        router: ModelRouter = ModelRouter(),
        /// The dedicated action path. Omit it and every message is chat, which
        /// is exactly the app's behaviour before actions were separated.
        actions: MetisActionSystem? = nil,
        planner: (any ActionPlanner)? = nil,
        executor: (any ToolExecutor)? = nil,
        promptBuilder: SystemPromptBuilder = SystemPromptBuilder(),
        timing: FollowUpTiming = .default,
        limits: AgentLimits = .default,
        /// Bounds on catch-up after a long absence: the grace period, how many
        /// historical stages are applied individually, how far escalation may
        /// climb in one pass, and the scheduling horizon.
        catchUpPolicy: SupportCatchUpPolicy = .default,
        /// The memory encoder, if this build has one.
        ///
        /// Deliberately a parameter of the engine rather than something read
        /// from settings or derived from the selected provider. Which model
        /// answers the user has nothing to do with how their memories are
        /// indexed, and wiring the two together would mean switching to the
        /// remote provider changed what the assistant could recall.
        semanticEncoder: (any SemanticEncoder)? = nil,
        logger: any AgentLogger = SilentAgentLogger(),
        reconciliationLogger: (any ReconciliationLogger)? = nil
    ) {
        self.providers = providers
        self.repositories = repositories
        self.services = services
        self.dateProvider = dateProvider
        self.router = router
        self.actions = actions
        self.limits = limits
        self.logger = logger
        self.ledger = ToolExecutionLedger()
        self.planner = planner ?? DefaultActionPlanner()
        let followUp = FollowUpService(
            repositories: repositories,
            services: services,
            dateProvider: dateProvider,
            timing: timing
        )
        self.followUp = followUp
        self.routines = RoutineService(
            repositories: repositories,
            services: services,
            dateProvider: dateProvider
        )
        self.startSupport = StartSupportService(
            repositories: repositories,
            followUp: followUp,
            dateProvider: dateProvider
        )
        self.memoryMaintenance = MemoryMaintenanceService(
            repositories: repositories,
            encoder: semanticEncoder,
            dateProvider: dateProvider
        )
        self.reconciliation = SupportReconciliationService(
            repositories: repositories,
            services: services,
            routines: self.routines,
            dateProvider: dateProvider,
            policy: catchUpPolicy,
            timing: timing,
            logger: reconciliationLogger
        )
        self.executor = executor
            ?? DefaultToolExecutor(
                services: services,
                repositories: repositories,
                followUp: followUp,
                semanticEncoder: semanticEncoder,
                dateProvider: dateProvider
            )
        self.promptBuilder = promptBuilder
        self.decoder = ToolRequestDecoder(dateProvider: dateProvider)
        self.contextAssembler = ContextAssembler(
            repositories: repositories,
            dateProvider: dateProvider,
            semanticEncoder: semanticEncoder
        )
    }

    /// Starts a new conversation and persists it.
    public func startConversation(title: String? = nil) async throws -> Conversation {
        let conversation = Conversation(title: title, createdAt: dateProvider.now)
        try await repositories.conversations.save(conversation)
        return conversation
    }

    /// One sentence straight to the action model, kept out of every chat.
    ///
    /// Quick Task: "remind me at 6 to call mum" should not need a chat to live
    /// in, and should not fill one up. The request runs through the same
    /// action system, validation, authorization and execution as a chat
    /// turn — only the transcript is thrown away. The reminder, task or event
    /// it creates is saved exactly as from a chat.
    ///
    /// A sentence the router would have sent to chat still goes to the action
    /// model: choosing Quick Task already says this is an action.
    public func performQuickAction(_ text: String) async throws -> QuickActionResult {
        let now = dateProvider.now
        // Exists only for this call. The context assembler and the agent loop
        // take a conversation; nothing ever saves this one.
        var scratch = Conversation(createdAt: now)
        scratch.append(Message(role: .user, text: text, createdAt: now))

        let schedule = await upcomingEvents()
        let context = try await contextAssembler.assemble(
            conversation: scratch,
            query: text,
            calendarEvents: schedule.events,
            calendarIsReadable: schedule.isReadable
        )

        if let cloud = await chatModelThatActs(settings: context.settings) {
            let turn = try await agentRunner().run(
                provider: cloud, context: context, conversationID: scratch.id
            )
            try await linkReminderPlans(turn.reminderPlans)
            return QuickActionResult(
                text: turn.text, results: turn.results, status: turn.status,
                awaitingApproval: QuickActionResult.awaitingApproval(in: turn.plan, results: turn.results)
            )
        }

        let decision = await routeDecision(for: text)
        let metadata: ActionRouteMetadata
        if case .action(let routed) = decision {
            metadata = routed
        } else {
            metadata = ActionRouteMetadata(category: .other, evidence: .taskCreation)
        }
        guard let provider = await actionProvider(for: metadata) else {
            return QuickActionResult(
                text: MetisActionSystem.unavailableMessage, results: [], status: .failed
            )
        }

        let turn = try await agentRunner().run(
            provider: provider,
            context: context,
            conversationID: scratch.id
        )
        try await linkReminderPlans(turn.reminderPlans)
        return QuickActionResult(
            text: turn.text, results: turn.results, status: turn.status,
            awaitingApproval: QuickActionResult.awaitingApproval(in: turn.plan, results: turn.results)
        )
    }

    public func send(_ text: String, in conversationID: Conversation.ID) async throws -> AssistantTurnResult {
        guard let conversation = try await repositories.conversations.conversation(id: conversationID) else {
            throw AssistantEngineError.conversationNotFound(conversationID)
        }
        return try await runTurn(text, in: conversation, persists: true)
    }

    /// A turn in a temporary chat: everything a normal turn does — context,
    /// memories, routing, actions, reminders — except that the conversation
    /// and its action history are never written anywhere (owner's request,
    /// build 29). The caller holds the conversation and passes it back in on
    /// the next message; the returned result carries it.
    public func sendTemporary(
        _ text: String, in conversation: Conversation
    ) async throws -> AssistantTurnResult {
        try await runTurn(text, in: conversation, persists: false)
    }

    private func runTurn(
        _ text: String, in existing: Conversation, persists: Bool
    ) async throws -> AssistantTurnResult {
        var conversation = existing
        let now = dateProvider.now
        conversation.append(Message(role: .user, text: text, createdAt: now))
        if persists { try await repositories.conversations.save(conversation) }

        // 1. What is relevant right now.
        //
        // The calendar read is deliberately not `try`. Once these services
        // became real Apple ones this line acquired a failure mode it never had
        // against mocks: a user who has not granted calendar access, or granted
        // add-only access, makes `events(in:)` throw — and propagating that
        // would mean the assistant refused to answer *anything*, including the
        // many questions that have nothing to do with a calendar. Losing the
        // schedule degrades an answer; losing the turn ends the conversation.
        //
        // What is not done here is pretending the calendar was empty. The
        // context records that it could not be read, and the prompt says so.
        let schedule = await upcomingEvents()
        let context = try await contextAssembler.assemble(
            conversation: conversation,
            query: text,
            calendarEvents: schedule.events,
            calendarIsReadable: schedule.isReadable
        )

        // 2. Decide who answers: the model the user chose to talk to, or the
        //    dedicated action system.
        //
        // This is the fork the whole "dedicated action model" work is about.
        // Until now the selected chat model was also the thing that had to be
        // able to operate the phone, so choosing a small local model or a
        // chat-only one quietly decided that reminders did not work. The router
        // takes that decision away from the model picker: a clear request to do
        // something goes to the action system whatever the user is chatting to.
        //
        // Everything after this line is identical for both paths.
        //
        // One exception comes first: a cloud model the person chose, set up and
        // available, does its own actions with the app's tools. It is capable
        // enough to, and it is how the app is tested independently of how well
        // a small on-device model understands (owner's plan, 2026-11-11).
        let provider: any AIProvider
        if let cloud = await chatModelThatActs(settings: context.settings) {
            provider = cloud
        } else {
            switch await routeDecision(for: text) {
            case .chat:
                provider = try await router.selectProvider(
                    from: providers, settings: context.settings
                )
            case .action(let metadata):
                guard let actionProvider = await actionProvider(for: metadata) else {
                    // Section 15 and 16, the hard requirement: the request was
                    // plainly an action and the action system cannot run it, so
                    // the user is told. It is *not* passed to the chat model,
                    // which would answer it in fluent sentences describing a
                    // reminder that does not exist.
                    return try await record(
                        plainReply: MetisActionSystem.unavailableMessage,
                        in: &conversation,
                        providerID: ActionTurnProvider.providerID,
                        status: .failed,
                        persists: persists
                    )
                }
                provider = actionProvider
            }
        }

        let turn = try await agentRunner().run(
            provider: provider,
            context: context,
            conversationID: conversation.id
        )

        // 3. Record the turn.
        let assistantMessage = Message(
            role: .assistant,
            text: turn.text,
            createdAt: dateProvider.now,
            actionPlanID: turn.plan.id
        )
        conversation.append(assistantMessage)
        if persists {
            try await repositories.conversations.save(conversation)

            // The message carries the plan's id; store the plan itself so that
            // pointer still resolves after a relaunch and the reply keeps the
            // cards beneath it. Saved after the conversation because the plan
            // is attached to it. A temporary chat keeps neither.
            try await repositories.actionPlans.save(
                ActionPlanRecord(
                    plan: turn.plan,
                    results: turn.results,
                    conversationID: conversation.id
                )
            )
        }

        try await linkReminderPlans(turn.reminderPlans)

        return AssistantTurnResult(
            conversation: conversation,
            assistantMessage: assistantMessage,
            plan: turn.plan,
            results: turn.results,
            providerID: turn.providerID,
            status: turn.status,
            clarification: turn.clarification,
            diagnostics: turn.diagnostics
        )
    }

    // MARK: Routing

    /// Which path this message takes.
    ///
    /// A build with no action system routes everything to chat, which is the
    /// behaviour that existed before this fork and the reason every existing
    /// composition keeps working untouched.
    private func routeDecision(for text: String) async -> ActionRoutingDecision {
        guard let actions else { return .chat }
        let decision = await actions.router.route(ActionRoutingInput(text: text))
        // Section 22: the decision, the family and the evidence. Not the
        // message — there is no case in the event type that could carry it.
        actions.diagnostics.record(
            .routerDecision(
                decision: decision.symbol,
                category: decision.metadata?.category.rawValue ?? LocalActionCategory.other.rawValue,
                evidence: decision.metadata?.evidence.rawValue
            )
        )
        return decision
    }

    /// The chosen chat model, when it should do actions itself.
    ///
    /// Only a cloud model (remote API) the person selected, and only while it
    /// is set up and available. Every on-device model keeps the dedicated
    /// action path: they are not reliable with nineteen tools, and Apple's
    /// cannot even fit them. A cloud model that is not set up is not used,
    /// so actions still work through the action model.
    private func chatModelThatActs(settings: AssistantSettings) async -> (any AIProvider)? {
        guard let id = settings.preferredProviderID,
            let provider = await providers.provider(for: id),
            provider.metadata.kind == .remoteAPI
        else { return nil }
        let availability = await provider.availability()
        return availability.isAvailable ? provider : nil
    }

    /// The action system, wrapped as the one interface the agent loop takes.
    ///
    /// Nil when no backend is ready — which the caller must treat as a safe
    /// failure rather than as a reason to fall back to the chat model.
    private func actionProvider(
        for metadata: ActionRouteMetadata
    ) async -> (any AIProvider)? {
        guard let actions else { return nil }
        switch await actions.registry.selectBackend() {
        case .selected(let backend):
            actions.diagnostics.record(
                .actionBackend(
                    backendID: backend.id,
                    availability: ActionModelAvailability.available.symbol,
                    reason: nil
                )
            )
            return ActionTurnProvider(
                backend: backend,
                resolver: actions.resolver,
                dateProvider: dateProvider,
                category: metadata.category,
                diagnostics: actions.diagnostics
            )
        case .unavailable(let reason):
            actions.diagnostics.record(
                .actionBackend(backendID: "none", availability: "unavailable", reason: reason)
            )
            return nil
        }
    }

    /// Persists an assistant reply that no model and no tool produced.
    ///
    /// Section 20: an action that could not run is still a turn in the
    /// conversation, recorded through the same conversation store and the same
    /// message shape as everything else. There is no second transcript.
    private func record(
        plainReply text: String,
        in conversation: inout Conversation,
        providerID: AIProviderIdentifier,
        status: AgentTurnStatus,
        persists: Bool = true
    ) async throws -> AssistantTurnResult {
        let plan = AssistantActionPlan(actions: [], createdAt: dateProvider.now)
        let message = Message(
            role: .assistant,
            text: text,
            createdAt: dateProvider.now,
            actionPlanID: plan.id
        )
        conversation.append(message)
        if persists { try await repositories.conversations.save(conversation) }
        return AssistantTurnResult(
            conversation: conversation,
            assistantMessage: message,
            plan: plan,
            results: [],
            providerID: providerID,
            status: status
        )
    }

    /// The loop, built from the pieces the engine already owns.
    ///
    /// Made per turn and thrown away; the one thing it does not own is the
    /// ledger, which outlives the turn so that a repeated call cannot be a
    /// duplicate to one runner and a novelty to the next.
    private func agentRunner() -> AgentRunner {
        AgentRunner(
            repositories: repositories,
            planner: planner,
            executor: executor,
            promptBuilder: promptBuilder,
            decoder: decoder,
            dateProvider: dateProvider,
            ledger: ledger,
            limits: limits,
            summarizer: summarizer,
            logger: logger
        )
    }

    /// Runs one tool request the app already decided on, with no model involved.
    ///
    /// ## Why this exists
    ///
    /// Some requests arrive already structured. A Shortcuts action called
    /// "Add a Task" with a title and a due date has nothing left to interpret,
    /// and sending it to a language model to be turned back into the
    /// `createTask` call it already is would cost latency, money and accuracy
    /// for no gain.
    ///
    /// What it must **not** skip is everything after interpretation. This runs
    /// the engine's own planner and executor — the same instances `send`
    /// uses — so authorization, support expansion, reminder-plan generation,
    /// persistence and platform routing all happen exactly as they would for a
    /// call the model made. The only thing missing is the model.
    ///
    /// `origin` records who asked. A structured request from a person is
    /// `.user`, which is what distinguishes it in the action history from
    /// something a model proposed.
    ///
    /// `idempotencyKey` makes the call safe to deliver twice. A confirmation tap
    /// that reaches the app twice, a Shortcut that fires on a double press, an
    /// intent the system replays — all of them arrive as a second call with the
    /// same key, and all of them should produce one calendar event. Given a key,
    /// the request goes through the same execution ledger the agent loop uses:
    /// the first call runs, and a repeat returns a `.duplicate` result without
    /// executing anything. Callers that genuinely want a second copy simply pass
    /// no key, which is the default.
    @discardableResult
    public func perform(
        _ request: ToolRequest,
        origin: ActionOrigin = .user,
        idempotencyKey: String? = nil,
        approvedByUser: Bool = false
    ) async throws -> (plan: AssistantActionPlan, results: [ToolResult]) {
        let callID = ToolCallID()

        if let idempotencyKey {
            let claim = await ledger.claim(
                callID: callID,
                toolName: request.kind.rawValue,
                fingerprint: ToolFingerprint(scope: idempotencyKey, request: request),
                scope: idempotencyKey,
                now: dateProvider.now
            )
            if case .granted = claim {
                // Ours to run.
            } else {
                // Somebody already has it. Report that truthfully rather than
                // doing it a second time — the plan says what was asked for and
                // the result says it had already happened.
                let action = AssistantAction(
                    request: request,
                    origin: origin,
                    authorization: .allowed,
                    sourceCallID: callID
                )
                return (
                    AssistantActionPlan(actions: [action], createdAt: dateProvider.now),
                    [
                        ToolResult(
                            actionID: action.id,
                            kind: request.kind,
                            outcome: .failed(reason: "already performed"),
                            message: "Already done — this request had been carried out already.",
                            producedAt: dateProvider.now,
                            failure: .duplicate
                        ),
                    ]
                )
            }
        }

        let calendar = await upcomingEvents()
        var context = try await contextAssembler.assemble(
            conversation: Conversation(createdAt: dateProvider.now),
            // No query text: nothing here is being interpreted, so there is
            // nothing for memory retrieval to be relevant *to*. Structured
            // actions do not need remembered context to be carried out.
            query: "",
            calendarEvents: calendar.events,
            calendarIsReadable: calendar.isReadable
        )

        // The person tapped Approve on exactly this request. For this one call
        // its kind is allowed; a kind the settings *deny* stays denied, because
        // Approve answers "ask me first", not "never".
        if approvedByUser,
            context.settings.authorization(for: request.kind) == .requiresConfirmation
        {
            context.settings.toolAuthorizations[request.kind] = .allowed
        }

        let decoded = ToolDecodingOutcome(
            accepted: [DecodedToolCall(callID: callID, request: request)]
        )
        let planning = planner.makePlan(from: decoded, context: context)

        // Reminder plans are persisted before execution, exactly as in `send`:
        // the plan is what the follow-up ladder reads, and a crash between the
        // two should leave support in place rather than an action with no
        // support behind it.
        for reminderPlan in planning.reminderPlans {
            try await repositories.reminderPlans.save(reminderPlan)
        }

        var plan = planning.plan
        plan.actions = plan.actions.map { action in
            var action = action
            action.origin = origin
            return action
        }

        let results = await executor.execute(plan, context: context)

        // Linked **after** execution, and the order is not cosmetic.
        // `linkReminderPlans` writes the plan's id onto the task, so the task
        // has to exist first — and the task is created by the executor. Doing
        // this before, as an earlier version did, silently left
        // `reminderPlanID` nil: the plan was saved, the task was saved, and
        // nothing joined them, so the follow-up ladder had no plan to read and
        // a task created from Shortcuts was never chased. `send` has always
        // linked after its turn for the same reason.
        try await linkReminderPlans(planning.reminderPlans)

        if idempotencyKey != nil,
           let action = plan.actions.first(where: { $0.sourceCallID == callID }),
           let result = results.first(where: { $0.actionID == action.id }) {
            await ledger.finish(
                callID: callID,
                status: result.outcome.didChangeAnything ? .succeeded : .failed,
                result: AgentRunner.toolResult(
                    for: action,
                    result: result,
                    callID: callID,
                    supportActions: 0,
                    timeZone: dateProvider.calendar.timeZone
                ),
                now: dateProvider.now
            )
        }

        return (plan, results)
    }

    /// The user's calendar, through the platform layer the engine already
    /// holds.
    ///
    /// Exposed so `AssistantCommandService` can build a Today briefing without
    /// being handed a second reference to `PlatformServices` — one composition
    /// owns the platform layer, and everything else asks it.
    public func calendarEvents(in window: TimeWindow) async throws -> [CalendarItem] {
        try await services.calendar.events(in: window)
    }

    /// The next fortnight, and whether it could be read at all.
    ///
    /// The distinction is the whole reason this returns a pair rather than an
    /// array. "No events" and "no access" both produce an empty list, and only
    /// one of them means the user is free.
    private func upcomingEvents() async -> (events: [CalendarItem], isReadable: Bool) {
        do {
            return (try await services.calendar.events(in: contextAssembler.window), true)
        } catch {
            // Not logged with the error's description: a platform error can
            // quote calendar or account state.
            return ([], false)
        }
    }

    /// One text in, one text out. No conversation, no tools, no memory.
    ///
    /// ## Why this exists separately from `send`
    ///
    /// The keyboard's Improve, Shorten and Fix Grammar are transformations of a
    /// sentence the user is in the middle of typing in somebody else's app.
    /// Routing them through `send` would do two things that are wrong for that:
    ///
    ///  - **Persist them.** Section 94 of the system-surfaces work is explicit
    ///    that keyboard input is discarded unless the user turns it into a
    ///    conversation deliberately. Half-written messages to a colleague
    ///    appearing in the assistant's history is not something anybody asked
    ///    for.
    ///  - **Offer tools.** "Shorten this" cannot legitimately create a calendar
    ///    event, and the safest way to guarantee that is to hand the model no
    ///    tools at all rather than to validate away what it proposes.
    ///
    /// What it keeps is everything that matters about routing: the provider is
    /// chosen by `ModelRouter` from the user's own settings, exactly as a turn
    /// is. The caller does not know — and cannot find out — whether the answer
    /// came from the remote provider, Apple's on-device model or llama.cpp.
    ///
    /// Memory is deliberately not assembled. A rewrite needs the sentence and
    /// nothing else, and section 7 of the same work is about not sending the
    /// user's private context anywhere it is not needed.
    public func transformText(instruction: String, text: String) async throws -> String {
        let settings = try await repositories.settings.settings()
        let provider = try await router.selectProvider(from: providers, settings: settings)

        let response = try await provider.respond(
            to: AIRequest(
                model: settings.preferredModelID,
                systemPrompt: Self.transformSystemPrompt,
                messages: [
                    AIMessage(role: .user, content: "\(instruction)\n\n\(text)"),
                ],
                // Empty, and that is the point.
                tools: []
            )
        )

        let answer = response.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !answer.isEmpty else {
            throw AssistantCommandError.providerUnavailable(
                reason: "The assistant had nothing to suggest."
            )
        }
        return answer
    }

    /// Tight, because the output is inserted into somebody's message.
    ///
    /// A model that answers "Sure! Here's a better version:" produces a
    /// keyboard that pastes that sentence into the user's text.
    private static let transformSystemPrompt = """
        You rewrite short pieces of text for a keyboard. Reply with the rewritten \
        text and nothing else: no preamble, no explanation, no quotation marks \
        around it, and no commentary. Preserve the writer's meaning and their \
        language. If the text is already fine, reply with it unchanged.
        """

    /// Applies an engagement event (notification dismissed, snoozed, confirmed)
    /// to a task.
    ///
    /// This is the entry point the notification handlers on iOS will call, and
    /// it is where "dismissed is not done" is enforced for real.
    ///
    /// It now runs the full support lifecycle rather than only the status
    /// change: the reminder's own outcome is recorded, and — unless the task
    /// has been resolved — the planner schedules the next intervention. Before,
    /// this method updated a status and stopped, which is precisely how support
    /// ended at the first dismissal.
    ///
    /// `stageID` names the reminder the event came from, when there is one.
    @discardableResult
    public func record(
        _ event: EngagementEvent,
        for taskID: TaskItem.ID,
        stageID: ReminderStage.ID? = nil
    ) async throws -> TaskItem {
        guard let outcome = ReminderOutcome(event) else {
            // An event with no reminder-lifecycle meaning — `deferred`,
            // `anchorPassed`. Handled by the status machine alone, as before.
            return try await applyStatusOnly(event, for: taskID)
        }
        return try await followUp.handle(
            outcome: outcome,
            forTask: taskID,
            stageID: stageID
        ).task
    }

    private func applyStatusOnly(
        _ event: EngagementEvent,
        for taskID: TaskItem.ID,
        statusMachine: TaskStatusMachine = TaskStatusMachine()
    ) async throws -> TaskItem {
        guard let task = try await repositories.tasks.task(id: taskID) else {
            throw RepositoryError.notFound(taskID.description)
        }
        var plan: ReminderPlan?
        if let planID = task.reminderPlanID {
            plan = try await repositories.reminderPlans.plan(id: planID)
        }
        let transition = statusMachine.apply(event, to: task, plan: plan)
        let updated = statusMachine.updated(task, with: transition, at: dateProvider.now)
        try await repositories.tasks.save(updated)
        return updated
    }

    /// Points newly created tasks at the reminder plan generated for them, so
    /// follow-up logic can later consult the policies that were in force.
    private func linkReminderPlans(_ reminderPlans: [ReminderPlan]) async throws {
        for reminderPlan in reminderPlans {
            guard case .task(let taskID) = reminderPlan.subject.reference else { continue }
            guard var task = try await repositories.tasks.task(id: taskID) else { continue }
            guard task.reminderPlanID == nil else { continue }
            task.reminderPlanID = reminderPlan.id
            try await repositories.tasks.save(task)
        }
    }
}
