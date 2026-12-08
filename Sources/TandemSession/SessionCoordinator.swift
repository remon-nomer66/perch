import Foundation
import TandemCore

/// Establishes that a connected device is one this application may write to.
///
/// Separated behind a protocol because verification is a conversation with the
/// device, and the coordinator has to be exercisable without one.
public protocol DeviceVerifying: Sendable {
  func verify(over requests: SessionRequesting) async throws -> VerificationOutcome
}

/// The result of reading a device and comparing it with the verified profiles.
///
/// A device we cannot control is still worth describing. Discarding the fingerprint on
/// rejection would leave the interface unable to say which device it is refusing, or
/// to help the user ask for it to be supported.
public enum VerificationOutcome: Equatable, Sendable {
  case verified(TandemVerifiedDeviceProfile, TandemDeviceFingerprint)
  case unsupported(TandemDeviceFingerprint, reason: TandemDeviceVerificationFailure)

  public var fingerprint: TandemDeviceFingerprint {
    switch self {
    case .verified(_, let fingerprint), .unsupported(let fingerprint, _): fingerprint
    }
  }
}

/// What a verification or a feature needs from the session: send a frame, get one
/// back.
///
/// The frame is supplied by a builder rather than finished, because the alternating
/// sequence number belongs to the session, not to the caller.
public protocol SessionRequesting: Sendable {
  func request(
    _ build: @Sendable (UInt8) throws -> TandemFrame,
    matching: @Sendable @escaping (TandemFrame) -> Bool
  ) async throws -> TandemFrame

  /// Like `request`, but a no-answer is expected. On timeout it fails only this call
  /// and leaves the session running, where `request` rebuilds the session. Used by the
  /// diagnostic sweep, which asks about functions the device may not implement: one
  /// unanswered probe must not tear down a working connection. Defaults to `request`
  /// for conformers that do not distinguish the two.
  func probe(
    _ build: @Sendable (UInt8) throws -> TandemFrame,
    matching: @Sendable @escaping (TandemFrame) -> Bool
  ) async throws -> TandemFrame
}

extension SessionRequesting {
  public func probe(
    _ build: @Sendable (UInt8) throws -> TandemFrame,
    matching: @Sendable @escaping (TandemFrame) -> Bool
  ) async throws -> TandemFrame {
    try await request(build, matching: matching)
  }
}

public enum SessionRequestFailure: Error, Equatable, Sendable {
  case notReady
  case failed(RequestFailure)
  case channel(ChannelFailure)
}

/// The single place that owns session identity, runs the policy's effects, and moves
/// bytes between the channel and the rest of the session.
///
/// Numbering and effect execution live together deliberately. Split across two
/// actors, an invalidation could land after a request had already been admitted
/// against the state it invalidated.
public actor SessionCoordinator {

  private let policy: SessionPolicy
  private let opener: any TandemChannelOpening
  private let verifier: any DeviceVerifying
  private let timeouts: Timeouts
  private let router = TandemRouter()

  private var state = SessionState.released
  private var epoch = SessionEpoch(0)
  private var nextOperation = OperationID(0)

  private var channel: (any TandemChannel)?
  private var parser = FrameStreamParser()
  private var profile: TandemVerifiedDeviceProfile?
  private var fingerprint: TandemDeviceFingerprint?
  private var rejection: TandemDeviceVerificationFailure?
  private var latestReadings = DeviceReadings()
  private var settingRevisions = SettingRevisions()
  private var readingTask: Task<Void, Never>?
  private let reader = FeatureReader()

  /// The one request currently on the wire. Requests are strictly serialized: the
  /// shared acknowledgement and the alternating sequence number leave no way to
  /// attribute interleaved traffic, so a second request never starts until the
  /// current one has resolved.
  private var inFlight: PendingRequest?
  /// The turn identity survives suspension, so a late old write cannot release a
  /// successor's wire after invalidation.
  private var sendTurn: SendTurn?
  /// Senders waiting for the wire, resumed strictly in arrival order.
  private var sendWaiters: [(SendTurn, CheckedContinuation<Void, Never>)] = []
  /// Whether the caveated write path is open for a device that failed verification.
  /// Decided once per verification from the failure and the fingerprint: an unknown
  /// model or firmware that passes the experimental gate may be written to behind
  /// the caveat; a structural refusal keeps its reads but never becomes writable.
  private var unverifiedWritesPermitted = false
  /// Alternates 0 and 1 across everything we send on a channel.
  private var outgoingSequence: UInt8 = 0
  /// Serializes transport writes, including acknowledgements, with a finite deadline.
  private var writeChain = ChannelWriteChain()
  private var notifications: AsyncStream<TandemFrame>.Continuation?
  private var adoptedAttempt: ConnectionAttempt?
  private var closeTask: Task<Void, Never>?
  private var isShutdown = false
  /// Touch-panel gesture names heard over the session, added to the support report.
  /// They are announced, never readable, so the log is the only record of them.
  private var gestureLog = TandemGestureNotificationLog()

  private var openTask: Task<Void, Never>?
  private var inboundTask: Task<Void, Never>?
  private var graceTask: Task<Void, Never>?
  private var backoffTask: Task<Void, Never>?
  private var verificationTask: Task<Void, Never>?

  public init(
    policy: SessionPolicy = SessionPolicy(),
    opener: any TandemChannelOpening,
    verifier: any DeviceVerifying,
    timeouts: Timeouts = Timeouts()
  ) {
    self.policy = policy
    self.opener = opener
    self.verifier = verifier
    self.timeouts = timeouts
  }

  public var phase: SessionState.Phase { state.phase }
  /// The unverified phase admits writes only when verification chose the caveated
  /// experimental path; a device it refused stays readable but never writable.
  public var acceptsWrites: Bool {
    state.acceptsWrites && (state.phase != .unverified || unverifiedWritesPermitted)
  }
  public var verifiedProfile: TandemVerifiedDeviceProfile? { profile }
  /// Available whether or not the device turned out to be controllable.
  public var deviceFingerprint: TandemDeviceFingerprint? { fingerprint }
  public var unsupportedReason: TandemDeviceVerificationFailure? { rejection }
  public var readings: DeviceReadings { latestReadings }

  /// Everything a panel refresh needs, in one actor hop (see `Snapshot`).
  public var snapshot: Snapshot {
    Snapshot(
      epoch: epoch,
      phase: state.phase,
      fingerprint: fingerprint,
      unsupportedReason: rejection,
      acceptsWrites: acceptsWrites,
      readings: latestReadings
    )
  }

  public private(set) lazy var deviceNotifications: AsyncStream<TandemFrame> = {
    let (stream, continuation) = AsyncStream<TandemFrame>.makeStream(
      bufferingPolicy: .bufferingNewest(64)
    )
    notifications = continuation
    return stream
  }()

  // MARK: - Events

  public func handle(_ event: SessionEvent) async {
    guard !isShutdown else { return }
    transition(event)
    await closeTask?.value
  }

  /// Terminal for this coordinator. Late system events and open completions may
  /// not reopen it; ordinary manualRelease remains reusable.
  public func shutdown() async {
    if !isShutdown {
      isShutdown = true
      transition(.manualRelease)
    }
    await closeTask?.value
  }

  private func transition(_ event: SessionEvent) {
    let previous = state
    let (next, effects) = policy.reduce(state, event)
    SessionLog.transition(from: previous, to: next, on: event)
    state = next
    for effect in effects {
      run(effect)
    }
    reconcilePolling(from: previous.phase)
  }

  /// The suspended grace holds the channel but must not keep talking on it: the
  /// user is no longer listening here, so the poll pauses on the way in and resumes
  /// when the device becomes the output again. The session itself — epoch, channel,
  /// fingerprint, readings — is left intact, which is the whole point of the grace.
  private func reconcilePolling(from previous: SessionState.Phase) {
    let wasSuspended = previous.isSuspended
    let isSuspended = state.phase.isSuspended
    if isSuspended, !wasSuspended {
      readingTask?.cancel()
      readingTask = nil
    } else if wasSuspended, state.phase == .ready || state.phase == .unverified {
      startReading()
    }
  }

  // MARK: - Effects

  private func run(_ effect: SessionEffect) {
    switch effect {
    case .openChannel(let device, let attempt):
      startOpening(device, attempt: attempt)

    case .cancelOpen:
      openTask?.cancel()
      openTask = nil

    case .closeChannel:
      guard let closing = channel else { break }
      channel = nil
      adoptedAttempt = nil
      inboundTask?.cancel()
      inboundTask = nil
      let previousClose = closeTask
      closeTask = Task {
        await previousClose?.value
        await closing.close()
      }

    case .invalidateSession:
      invalidate()

    case .failPendingRequests:
      failPending(with: .sessionInvalidated)

    case .startVerification:
      startVerification()

    case .startGrace:
      graceTask?.cancel()
      graceTask = Task { [timeouts] in
        try? await Task.sleep(for: timeouts.grace)
        guard !Task.isCancelled else { return }
        await self.handle(.graceExpired)
      }

    case .cancelGrace:
      graceTask?.cancel()
      graceTask = nil

    case .scheduleBackoff(let attempt):
      armBackoff(after: timeouts.backoffUnit * Double(1 << min(attempt - 1, 5)))

    case .scheduleContentionRetry:
      armBackoff(after: timeouts.contentionRetry)

    case .cancelBackoff:
      backoffTask?.cancel()
      backoffTask = nil
    }
  }

  private func armBackoff(after delay: Duration) {
    backoffTask?.cancel()
    backoffTask = Task {
      try? await Task.sleep(for: delay)
      guard !Task.isCancelled else { return }
      await self.handle(.backoffExpired)
    }
  }

  private func invalidate() {
    failPending(with: .sessionInvalidated)
    sendTurn = nil
    let waiting = sendWaiters
    sendWaiters = []
    for (_, continuation) in waiting { continuation.resume() }
    readingTask?.cancel()
    readingTask = nil
    latestReadings = DeviceReadings()
    epoch = epoch.next
    parser = FrameStreamParser()
    profile = nil
    // The fingerprint describes the device on the other end of a live session. Once the
    // session is torn down (disconnect, contention, fault) there is no such device, so
    // it is cleared along with the readings; otherwise the panel keeps showing the last
    // device's name and battery after it is gone. The unverified phase does not invalidate,
    // so a connected-but-unverified device still keeps its fingerprint and caveat.
    fingerprint = nil
    rejection = nil
    unverifiedWritesPermitted = false
    outgoingSequence = 0
    writeChain = ChannelWriteChain()
    // The gestures heard belong to the device that announced them. Carrying the log
    // across an invalidation would mix the previous device's touch vocabulary into
    // the next device's support report.
    gestureLog = TandemGestureNotificationLog()
    inboundTask?.cancel()
    inboundTask = nil
    verificationTask?.cancel()
    verificationTask = nil
  }

  // MARK: - Channel

  private func startOpening(_ device: DeviceIdentity, attempt: ConnectionAttempt) {
    openTask?.cancel()
    let previousClose = closeTask
    openTask = Task {
      await previousClose?.value
      guard !Task.isCancelled, !isShutdown,
        state.phase == .connecting || state.phase == .contended, state.attempt == attempt
      else { return }
      do {
        let opened = try await opener.open(device)
        await self.channelOpened(opened, attempt: attempt)
      } catch ChannelFailure.openTimedOut {
        // The transport confirms the baseband connection before opening, so a
        // timeout means a reachable device let the open hang — which is how this
        // hardware behaves while another host holds its single control channel.
        // An unreachable or unpaired device fails fast with a different error and
        // stays on the ordinary retry path.
        SessionLog.openFailed(ChannelFailure.openTimedOut)
        await self.handle(.controlContended(attempt))
      } catch {
        SessionLog.openFailed(error)
        await self.handle(.channelFailed(attempt))
      }
    }
  }

  private func channelOpened(_ opened: OpenedChannel, attempt: ConnectionAttempt) async {
    // The policy's verification effect is the acceptance decision. Merely ending
    // in .verifying also happens when an older open lands during verification.
    let (next, effects) = policy.reduce(state, .channelOpened(attempt))
    SessionLog.transition(from: state, to: next, on: .channelOpened(attempt))
    guard !isShutdown, effects.contains(.startVerification) else {
      await opened.channel.close()
      return
    }

    channel = opened.channel
    adoptedAttempt = attempt
    epoch = epoch.next
    parser = FrameStreamParser()
    startReading(opened.inbound, attempt: attempt)
    state = next
    for effect in effects { run(effect) }
  }

  private func startReading(_ inbound: AsyncStream<Data>, attempt: ConnectionAttempt) {
    inboundTask?.cancel()
    inboundTask = Task {
      for await chunk in inbound {
        guard !Task.isCancelled else { break }
        await self.ingest(chunk, attempt: attempt)
      }
      await self.channelDidClose(attempt: attempt)
    }
  }

  private func channelDidClose(attempt: ConnectionAttempt) async {
    guard adoptedAttempt == attempt else { return }
    await handle(.channelClosedUnexpectedly(attempt))
  }

  private func ingest(_ chunk: Data, attempt: ConnectionAttempt) async {
    guard adoptedAttempt == attempt, let sourceChannel = channel else { return }
    let parsed = parser.append(chunk)
    if !parsed.discards.isEmpty {
      // Damaged input is survivable; a stream we can no longer interpret is not.
      for discard in parsed.discards where discard.isFatal {
        await handle(.sessionFault(.bufferOverflowed))
        return
      }
    }

    let routed = router.route(parsed.frames)
    // A stalled ACK must not stop inbound processing. Queue it on the originating
    // channel before delivering replies that may unblock the next request.
    for ack in routed.acknowledgements {
      _ = enqueueWrite(ack.encoded(), on: sourceChannel)
    }
    for event in routed.events {
      deliver(event)
    }
  }

  private func deliver(_ event: InboundEvent) {
    switch event {
    case .acknowledgement:
      // Requests are serialized, so an acknowledgement can only belong to the one
      // in flight — and only when that request was sent on this session.
      if inFlight?.epoch == epoch {
        inFlight?.lifecycle.handle(.acknowledgementReceived)
      }

    case .data(let frame):
      guard var request = inFlight, request.epoch == epoch, request.matches(frame) else {
        applyUnsolicited(frame)
        gestureLog = gestureLog.recording(frame.payload)
        notifications?.yield(frame)
        return
      }
      request.lifecycle.handle(.responseReceived(frame))
      inFlight = nil
      endSendTurn(request.turn)
      request.continuation.resume(returning: frame)
    }
  }

  /// A noise-control change made on the device itself is announced unsolicited;
  /// folding it in at once is what lets a touch on the headset reach the panel within
  /// a refresh tick (see `NoiseControlReading.applying(unsolicited:)`).
  private func applyUnsolicited(_ frame: TandemFrame) {
    guard let updated = latestReadings.noiseControl?.applying(unsolicited: frame) else { return }
    settle(.noiseControl, from: epoch) { $0.noiseControl = updated }
  }

  /// Stores a setting that changed outside the poll — a write's read-back or the
  /// device's own announcement — and marks it, so that a poll cycle already under way
  /// does not put back the value it read before the change. A write can outlive its
  /// session between the read-back's answer and this store; what it read then
  /// belongs to a device that is gone, so it is dropped like a stale poll cycle.
  private func settle(
    _ setting: DeviceReadings.Setting,
    from admittedEpoch: SessionEpoch,
    _ update: (inout DeviceReadings) -> Void
  ) {
    guard admittedEpoch == epoch else { return }
    update(&latestReadings)
    settingRevisions = settingRevisions.bumping(setting)
  }

  private func failPending(with failure: RequestFailure) {
    // Waiting senders are not failed here: each re-checks the session when its turn
    // comes and fails itself if the session has moved on underneath it.
    guard let request = inFlight else { return }
    inFlight = nil
    endSendTurn(request.turn)
    request.continuation.resume(throwing: SessionRequestFailure.failed(failure))
  }

  // MARK: - Verification

  private func startVerification() {
    verificationTask?.cancel()
    // The verifier is not obliged to notice cancellation, so a verification can
    // outlive the session it was started for. Both completions carry the epoch they
    // were admitted under and are dropped if the session has moved on: without the
    // guard, an old session's result would stamp its fingerprint on the new one, and
    // an old verification failing over — its requests die with `sessionInvalidated`
    // — would fail the new session's verification for it.
    let admittedEpoch = epoch
    verificationTask = Task {
      do {
        let outcome = try await self.verifier.verify(over: Requester(coordinator: self, expectedEpoch: admittedEpoch))
        await self.verificationFinished(outcome, from: admittedEpoch)
      } catch {
        // Failing to reach the device is worth retrying; an answer that does not
        // parse is not, because asking again gets the same answer. The task inherits
        // the coordinator's isolation, so the epoch read is a plain same-actor call.
        guard self.epoch == admittedEpoch else { return }
        let kind = VerificationFailureKind(error)
        SessionLog.verificationFailed(error, kind: kind)
        switch kind {
        case .transient: await self.handle(.verificationFailedTransient)
        case .deterministic: await self.handle(.verificationFailedPermanently)
        }
      }
    }
  }

  private func verificationFinished(
    _ outcome: VerificationOutcome,
    from admittedEpoch: SessionEpoch
  ) async {
    guard admittedEpoch == epoch else { return }
    fingerprint = outcome.fingerprint
    switch outcome {
    case .verified(let verified, _):
      profile = verified
      rejection = nil
      unverifiedWritesPermitted = false
      transition(.verificationSucceeded)
    case .unsupported(let rejectedFingerprint, let reason):
      profile = nil
      rejection = reason
      // Which side of the caveat the device lands on is decided here, once, from
      // the registry's contract: an unknown model or firmware may be driven
      // experimentally when the gate recognises it; a structural refusal may not.
      unverifiedWritesPermitted = TandemVerifiedDeviceRegistry.permitsUnverifiedWrites(
        for: rejectedFingerprint, rejectedWith: reason
      )
      SessionLog.verificationRejected(
        reason: reason,
        writeRefusal: TandemVerifiedDeviceRegistry.writeRefusal(
          for: rejectedFingerprint, rejectedWith: reason
        )
      )
      transition(.verificationRejected)
    }
    // Reads follow from what the device declared, so they run whether or not it is
    // one this application may write to.
    startReading()
  }

  /// Polls the values the device offered. A device that reports changes without being
  /// asked will make this redundant, but nothing may depend on notifications that a
  /// given model might never send.
  private func startReading() {
    readingTask?.cancel()
    guard let functions = fingerprint?.table1Functions else { return }
    let dialect = fingerprint?.dialect ?? .current
    // The older generation closes a control channel it has not heard from in about
    // fifteen seconds, so its poll doubles as a keepalive and runs well inside that.
    let interval: Duration =
      timeouts.readingIntervalOverride ?? (dialect == .legacy ? .seconds(8) : .seconds(20))
    let admittedEpoch = epoch
    readingTask = Task { [reader] in
      while !Task.isCancelled {
        let started = self.settingRevisions
        let readings = await reader.read(
          declaring: functions,
          dialect: dialect,
          over: Requester(coordinator: self, expectedEpoch: admittedEpoch)
        )
        // A cancelled cycle must not store: pausing for `suspended` cancels this
        // task without moving the epoch, and the partial result of the interrupted
        // cycle would erase fields the session still holds.
        guard !Task.isCancelled else { return }
        // The task inherits the coordinator's isolation, so the store is a same-actor
        // call; the reads above are where the suspensions happen.
        await self.store(readings, from: admittedEpoch, startedAt: started)
        try? await Task.sleep(for: interval)
      }
    }
  }

  private func store(
    _ readings: DeviceReadings,
    from readEpoch: SessionEpoch,
    startedAt started: SettingRevisions
  ) async {
    // A read can outlive the session it was started for: `FeatureReader` swallows
    // per-request failures, so a read interrupted by an invalidation still returns a
    // partial result afterwards. Storing that would resurrect the previous device's
    // values — and let a write against the next device pass `apply`'s guards with
    // the previous device's inquiry and field count.
    guard readEpoch == epoch else { return }
    // A setting written or announced while the cycle ran is newer than what it read.
    latestReadings = readings.keeping(
      settingRevisions.settingsChanged(since: started),
      from: latestReadings
    )
    SessionLog.readFinished(latestReadings)
    // A cycle that reached here survived every request it made, which is the proof of
    // a working session the policy waits for before restoring a spent budget.
    if state.failureCount > 0 { await handle(.sessionProvedStable) }
  }

  /// The raw read-only capability exchanges for a support report, gathered over the
  /// session's own request path, gated on the functions the device declared.
  /// What the gesture log holds right now. The report UI polls this during its
  /// listening window to show the user each touch as it is heard.
  public func gestureCaptures() -> [TandemRawCapture] {
    gestureLog.captures
  }

  public func supportCaptures() async -> [TandemRawCapture] {
    guard let functions = fingerprint?.table1Functions else { return [] }
    let admittedEpoch = epoch
    let read = await DeviceDiagnostics().rawCaptures(
      declaring: functions,
      over: Requester(coordinator: self, expectedEpoch: admittedEpoch)
    )
    // The gesture names heard so far ride along: they show the touch vocabulary the
    // report cannot ask the device for.
    guard admittedEpoch == epoch else { return [] }
    return read + gestureLog.captures
  }

  // MARK: - Writing

  /// Sends a noise-control change and reads it back.
  ///
  /// The read-back is the only check there is on an unverified model: the encoding
  /// came from a different device, so what the headset did with it has to be observed
  /// rather than assumed.
  /// `isFinal` is false for the intermediate values of a drag. Those are sent so the
  /// listener hears the change as they move, but they are not read back: verifying
  /// every step would flood the channel and lag behind the finger. The read-back
  /// happens once, on the value the drag settles on.
  public func apply(
    noiseControl target: TandemNoiseControlState, isFinal: Bool = true,
    expectedEpoch: SessionEpoch? = nil
  ) async throws {
    do {
      let admittedEpoch = expectedEpoch ?? epoch
      try checkEpoch(admittedEpoch)
      try Task.checkCancellation()
      guard acceptsWrites else { throw WriteFailure.notPermitted }
      guard let reading = latestReadings.noiseControl else {
        throw WriteFailure.unsupported
      }
      let inquiry = reading.inquiry
      let fieldCount = reading.valueFieldCount
      let windKind = reading.legacyWindKind

      // Intermediate drag values are fired without waiting, so a step the device does
      // not acknowledge cannot time out and fault the session.
      guard isFinal else {
        try await writeWithoutReply(expectedEpoch: admittedEpoch) {
          try TandemNoiseControlProtocol.setParameterRequest(
            sequence: $0,
            inquiry: inquiry,
            state: target,
            isFinal: false,
            valueFieldCount: fieldCount,
            legacyWindKind: windKind
          )
        }
        return
      }

      do {
        _ = try await send(
          {
            try TandemNoiseControlProtocol.setParameterRequest(
              sequence: $0,
              inquiry: inquiry,
              state: target,
              isFinal: true,
              valueFieldCount: fieldCount,
              legacyWindKind: windKind
            )
          },
          // The headset answers a change with a notification rather than a reply.
          matching: { frame in
            let bytes = [UInt8](frame.payload)
            return bytes.count >= 2 && (bytes[0] == 0x69 || bytes[0] == 0x67) && bytes[1] == inquiry
          },
          expectedEpoch: admittedEpoch
        )
      } catch let failure as SessionRequestFailure {
        throw WriteFailure.failed(failure)
      }

      let confirmed = try await readNoiseControlNow(inquiry, expectedEpoch: admittedEpoch)
      try checkEpoch(admittedEpoch)
      settle(.noiseControl, from: admittedEpoch) { $0.noiseControl = confirmed }
      guard confirmed.state == target else {
        throw WriteFailure.notApplied(confirmed.state)
      }

    } catch let failure as SessionRequestFailure {
      throw WriteFailure.failed(failure)
    }
  }

  /// Selects a listening mode and reads it back.
  ///
  /// Each feature is set with a fire-and-forget write, so a model that does not answer
  /// a set cannot time out and fault the session; the read-back that follows is a plain
  /// parameter request, which every model answers. The features are only ever those the
  /// device declared, so a device without listening modes is never written to here.
  public func apply(
    listeningSelection target: TandemListeningSelection, expectedEpoch: SessionEpoch? = nil
  ) async throws {
    do {
      let admittedEpoch = expectedEpoch ?? epoch
      try checkEpoch(admittedEpoch)
      try Task.checkCancellation()
      guard acceptsWrites else { throw WriteFailure.notPermitted }
      guard let reading = latestReadings.listeningMode, !reading.features.isEmpty else {
        throw WriteFailure.unsupported
      }

      let room: TandemListeningRoom
      if case .backgroundMusic(let selected) = target { room = selected } else { room = reading.savedRoom }

      // Turn off the modes that should be off before turning the target on, so the device
      // is never briefly asked to hold two at once.
      let ordered = reading.features.filter { !shouldBeOn($0, in: target) }
        + reading.features.filter { shouldBeOn($0, in: target) }
      for feature in ordered {
        let on = shouldBeOn(feature, in: target)
        try await writeWithoutReply(expectedEpoch: admittedEpoch) {
          try TandemListeningModeProtocol.setRequest(
            sequence: $0, feature: feature, on: on, room: room
          )
        }
      }

      let confirmed = try await readListeningNow(features: reading.features, expectedEpoch: admittedEpoch)
      try checkEpoch(admittedEpoch)
      settle(.listeningMode, from: admittedEpoch) { $0.listeningMode = confirmed }
      guard confirmed.selection == target else {
        throw WriteFailure.notAppliedListening(confirmed.selection)
      }

    } catch let failure as SessionRequestFailure {
      throw WriteFailure.failed(failure)
    }
  }

  private func shouldBeOn(_ feature: TandemListeningFeature, in target: TandemListeningSelection) -> Bool {
    switch (feature.kind, target) {
    case (.backgroundMusic, .backgroundMusic): true
    case (.cinema, .cinema): true
    default: false
    }
  }

  private func readListeningNow(
    features: [TandemListeningFeature], expectedEpoch: SessionEpoch
  ) async throws -> TandemListeningReading {
    try checkEpoch(expectedEpoch)
    var states: [UInt8: TandemListeningFeatureState] = [:]
    for feature in features {
      let frame = try await send(
        { try TandemListeningModeProtocol.parameterRequest(sequence: $0, inquiry: feature.inquiry) },
        matching: { candidate in
          let bytes = [UInt8](candidate.payload)
          return bytes.count >= 2 && bytes[0] == 0xE7 && bytes[1] == feature.inquiry
        },
        expectedEpoch: expectedEpoch
      )
      try checkEpoch(expectedEpoch)
      states[feature.inquiry] = try TandemListeningModeProtocol.parseParameterResponse(
        frame, feature: feature
      )
    }
    return TandemListeningReading.resolve(features: features, states: states)
  }

  /// Selects an equaliser preset or writes custom band levels, then reads back what the
  /// device holds and reports a value that did not take. `isFinal` is false for the
  /// intermediate steps of a band drag, which are fired without a read-back so the sound
  /// follows the finger without flooding the channel. Only ever reached for a device that
  /// declared the equaliser.
  public func apply(
    equalizerPreset presetIdentifier: UInt8,
    bandSteps: [UInt8],
    isFinal: Bool = true,
    expectedEpoch: SessionEpoch? = nil
  ) async throws {
    do {
      let admittedEpoch = expectedEpoch ?? epoch
      try checkEpoch(admittedEpoch)
      try Task.checkCancellation()
      guard acceptsWrites else { throw WriteFailure.notPermitted }
      guard let reading = latestReadings.equalizer else { throw WriteFailure.unsupported }
      guard reading.presets.contains(where: { $0.identifier == presetIdentifier }) else {
        throw WriteFailure.undeclaredEqualizerPreset(presetIdentifier)
      }
      let capability = equalizerCapability(reading)
      let inquiry = TandemReadOnlyEqualizer.inquiry(for: fingerprint?.dialect ?? .current)
      // The older generation writes band levels against "the current preset" (0xFF)
      // rather than a named one; the preset itself was selected by an earlier write.
      let presetByte: UInt8 =
        inquiry == TandemReadOnlyEqualizer.legacyInquiry && !bandSteps.isEmpty
        ? 0xFF : presetIdentifier

      // Validate before joining the wire queue, preserving the device's declared
      // shape and the precise validation failure even for intermediate drag writes.
      do {
        _ = try TandemReadOnlyEqualizer.setParameterRequest(
          sequence: 0, presetIdentifier: presetByte, bandSteps: bandSteps,
          inquiry: inquiry, capability: capability
        )
      } catch let failure as TandemEqualizerError {
        throw WriteFailure.invalidEqualizer(failure)
      }

      // The set is fire-and-forget like the listening writes: a model that answers a
      // set only with a notification must not time the session out. What the device
      // actually did is established by the read-back below.
      try await writeWithoutReply(expectedEpoch: admittedEpoch) {
        try TandemReadOnlyEqualizer.setParameterRequest(
          sequence: $0,
          presetIdentifier: presetByte,
          bandSteps: bandSteps,
          inquiry: inquiry,
          capability: capability
        )
      }
      guard isFinal else { return }

      let confirmed = try await readEqualizerParameterNow(reading, expectedEpoch: admittedEpoch)
      try checkEpoch(admittedEpoch)
      settle(.equalizer, from: admittedEpoch) { $0.equalizer = confirmed }
      // A preset selection is judged on the preset; a band write on the bands. The
      // preset byte of a legacy band write is an addressing detail ("the current
      // preset"), so the bands are the requested value there.
      let applied =
        bandSteps.isEmpty
        ? confirmed.selectedPreset == presetIdentifier
        : confirmed.bandSteps == bandSteps.map(Int.init)
      guard applied else {
        throw WriteFailure.notAppliedEqualizer(
          selectedPreset: confirmed.selectedPreset,
          bandSteps: confirmed.bandSteps
        )
      }

    } catch let failure as SessionRequestFailure {
      throw WriteFailure.failed(failure)
    }
  }

  /// Turns speak-to-chat on or off, preserving the device's unverified second field,
  /// then reads back what it holds and reports a value that did not take. Only reached
  /// for a device that declared the feature. The set is fire-and-forget for the same
  /// reason as the listening writes; the read-back is the check.
  public func apply(
    speakToChatEnabled isEnabled: Bool, expectedEpoch: SessionEpoch? = nil
  ) async throws {
    do {
      let admittedEpoch = expectedEpoch ?? epoch
      try checkEpoch(admittedEpoch)
      try Task.checkCancellation()
      guard acceptsWrites else { throw WriteFailure.notPermitted }
      guard let reading = latestReadings.speakToChat else { throw WriteFailure.unsupported }
      try await writeWithoutReply(expectedEpoch: admittedEpoch) {
        try TandemSpeakToChatProtocol.setEnabledRequest(
          sequence: $0,
          inquiry: reading.inquiry,
          isEnabled: isEnabled,
          secondarySettingEnabled: reading.secondarySettingEnabled
        )
      }
      let confirmed = try await readSpeakToChatNow(reading, expectedEpoch: admittedEpoch)
      try checkEpoch(admittedEpoch)
      settle(.speakToChat, from: admittedEpoch) { $0.speakToChat = confirmed }
      guard confirmed.isEnabled == isEnabled else {
        throw WriteFailure.notAppliedSpeakToChat(confirmed)
      }

    } catch let failure as SessionRequestFailure {
      throw WriteFailure.failed(failure)
    }
  }

  public func apply(
    speakToChatSensitivity sensitivity: TandemSpeakToChatSensitivity,
    timeout: TandemSpeakToChatTimeout,
    expectedEpoch: SessionEpoch? = nil
  ) async throws {
    do {
      let admittedEpoch = expectedEpoch ?? epoch
      try checkEpoch(admittedEpoch)
      try Task.checkCancellation()
      guard acceptsWrites else { throw WriteFailure.notPermitted }
      guard let reading = latestReadings.speakToChat else { throw WriteFailure.unsupported }
      try await writeWithoutReply(expectedEpoch: admittedEpoch) {
        try TandemSpeakToChatProtocol.setDetailRequest(
          sequence: $0,
          inquiry: reading.inquiry,
          sensitivity: sensitivity,
          timeout: timeout
        )
      }
      let confirmed = try await readSpeakToChatNow(reading, expectedEpoch: admittedEpoch)
      try checkEpoch(admittedEpoch)
      settle(.speakToChat, from: admittedEpoch) { $0.speakToChat = confirmed }
      guard confirmed.sensitivity == sensitivity, confirmed.timeout == timeout else {
        throw WriteFailure.notAppliedSpeakToChat(confirmed)
      }

    } catch let failure as SessionRequestFailure {
      throw WriteFailure.failed(failure)
    }
  }

  /// Turns call-time sidetone on or off, then reads back what the device holds and
  /// reports a value that did not take. Only ever reached for a device whose declared
  /// general-setting slot named sidetone — the slot itself came from the reading, so
  /// no slot number is assumed here. The set is fire-and-forget for the same reason
  /// as the listening writes; the read-back is the check.
  public func apply(
    sidetoneEnabled isEnabled: Bool, expectedEpoch: SessionEpoch? = nil
  ) async throws {
    do {
      let admittedEpoch = expectedEpoch ?? epoch
      try checkEpoch(admittedEpoch)
      try Task.checkCancellation()
      guard acceptsWrites else { throw WriteFailure.notPermitted }
      guard let reading = latestReadings.sidetone, reading.isEnabled != nil else {
        throw WriteFailure.unsupported
      }
      try await writeWithoutReply(expectedEpoch: admittedEpoch) {
        try TandemGeneralSettingProtocol.setParameterRequest(
          sequence: $0,
          slot: reading.slot,
          value: .boolean(isEnabled)
        )
      }
      let confirmed = try await readSidetoneNow(reading, expectedEpoch: admittedEpoch)
      try checkEpoch(admittedEpoch)
      settle(.sidetone, from: admittedEpoch) { $0.sidetone = confirmed }
      guard confirmed.isEnabled == isEnabled else {
        throw WriteFailure.notAppliedSidetone(confirmed)
      }

    } catch let failure as SessionRequestFailure {
      throw WriteFailure.failed(failure)
    }
  }

  private func readSidetoneNow(_ reading: SidetoneReading, expectedEpoch: SessionEpoch) async throws -> SidetoneReading {
    try checkEpoch(expectedEpoch)
    let slot = reading.slot
    let frame = try await send(
      { try TandemGeneralSettingProtocol.parameterRequest(sequence: $0, slot: slot) },
      matching: { candidate in
        let bytes = [UInt8](candidate.payload)
        return bytes.count >= 2 && bytes[0] == 0xD7 && bytes[1] == slot.rawValue
      },
      expectedEpoch: expectedEpoch
    )
    try checkEpoch(expectedEpoch)
    let value = try TandemGeneralSettingProtocol.parseParameterResponse(
      frame, capability: reading.snapshot.capability
    )
    return SidetoneReading(
      slot: slot,
      snapshot: TandemGeneralSettingSnapshot(
        capability: reading.snapshot.capability,
        isControlEnabled: reading.snapshot.isControlEnabled,
        value: value
      )
    )
  }

  private func readSpeakToChatNow(_ reading: SpeakToChatReading, expectedEpoch: SessionEpoch) async throws -> SpeakToChatReading {
    try checkEpoch(expectedEpoch)
    let inquiry = reading.inquiry
    let parameterFrame = try await send(
      { try TandemSpeakToChatProtocol.parameterRequest(sequence: $0, inquiry: inquiry) },
      matching: { candidate in
        let bytes = [UInt8](candidate.payload)
        return bytes.count >= 2 && bytes[0] == 0xF7 && bytes[1] == inquiry
      },
      expectedEpoch: expectedEpoch
    )
    try checkEpoch(expectedEpoch)
    let parameters = try TandemSpeakToChatProtocol.parseParameterResponse(parameterFrame, inquiry: inquiry)

    let detailFrame = try await send(
      { try TandemSpeakToChatProtocol.extendedParameterRequest(sequence: $0, inquiry: inquiry) },
      matching: { candidate in
        let bytes = [UInt8](candidate.payload)
        return bytes.count >= 2 && bytes[0] == 0xFB && bytes[1] == inquiry
      },
      expectedEpoch: expectedEpoch
    )
    try checkEpoch(expectedEpoch)
    let detail = try TandemSpeakToChatProtocol.parseExtendedParameterResponse(detailFrame, inquiry: inquiry)

    return SpeakToChatReading(
      inquiry: inquiry,
      capability: reading.capability,
      isEnabled: parameters.isEnabled,
      secondarySettingEnabled: parameters.secondarySettingEnabled,
      sensitivity: detail.sensitivity,
      timeout: detail.timeout
    )
  }

  private func equalizerCapability(_ reading: EqualizerReading) -> TandemEqualizerCapability {
    TandemEqualizerCapability(
      bandCount: reading.bandCount,
      levelStepCount: reading.levelStepCount,
      presets: reading.presets.map { TandemEqualizerPreset(identifier: $0.identifier, name: $0.name ?? "") }
    )
  }

  private func readEqualizerParameterNow(_ reading: EqualizerReading, expectedEpoch: SessionEpoch) async throws -> EqualizerReading {
    try checkEpoch(expectedEpoch)
    let capability = equalizerCapability(reading)
    let inquiry = TandemReadOnlyEqualizer.inquiry(for: fingerprint?.dialect ?? .current)
    let frame = try await send(
      { try TandemReadOnlyEqualizer.parameterRequest(sequence: $0, inquiry: inquiry) },
      matching: { candidate in
        let bytes = [UInt8](candidate.payload)
        return bytes.count >= 2 && bytes[0] == 0x57 && bytes[1] == inquiry
      },
      expectedEpoch: expectedEpoch
    )
    try checkEpoch(expectedEpoch)
    let params = try TandemReadOnlyEqualizer.parseParameterResponse(
      frame, capability: capability, inquiry: inquiry
    )
    return EqualizerReading(
      presets: reading.presets,
      selectedPreset: params.presetIdentifier,
      bandFrequencies: reading.bandFrequencies,
      bandSteps: params.bandSteps.map(Int.init),
      stepRange: reading.stepRange,
      flatStep: reading.flatStep
    )
  }

  private func readNoiseControlNow(_ inquiry: UInt8, expectedEpoch: SessionEpoch) async throws -> NoiseControlReading {
    try checkEpoch(expectedEpoch)
    let frame = try await send(
      { try TandemNoiseControlProtocol.parameterRequest(sequence: $0, inquiry: inquiry) },
      matching: { candidate in
        let bytes = [UInt8](candidate.payload)
        return bytes.count >= 2 && bytes[0] == 0x67 && bytes[1] == inquiry
      },
      expectedEpoch: expectedEpoch
    )
    try checkEpoch(expectedEpoch)
    let confirmed = try TandemNoiseControlProtocol.parseParameterResponse(frame, inquiry: inquiry)
    let existing = latestReadings.noiseControl
    let bytes = [UInt8](frame.payload)
    return NoiseControlReading(
      inquiry: inquiry,
      modes: existing?.modes ?? [],
      state: confirmed,
      valueFieldCount: max(frame.payload.count - 2, existing?.valueFieldCount ?? 0),
      legacyWindKind: inquiry == TandemNoiseControlProtocol.legacyInquiry && bytes.count > 3
        ? bytes[3]
        : (existing?.legacyWindKind ?? 0)
    )
  }

  // MARK: - Requests

  /// Writes a frame and returns without waiting for anything back.
  ///
  /// For the intermediate values of a drag: the device may answer only the final
  /// change, so waiting for a reply on each step would time out, and a timeout is read
  /// as a session fault that tears the session down. The listener still hears the
  /// change; the settled value is what gets confirmed.
  func writeWithoutReply(
    expectedEpoch: SessionEpoch? = nil,
    _ build: @Sendable (UInt8) throws -> TandemFrame
  ) async throws {
    let admittedEpoch = expectedEpoch ?? epoch
    try checkEpoch(admittedEpoch)
    _ = try checkRequestAdmission()
    let turn = await claimSendTurn(epoch: admittedEpoch)
    defer { endSendTurn(turn) }
    try checkEpoch(admittedEpoch)
    try Task.checkCancellation()
    let channel = try checkRequestAdmission()
    let frame = try build(outgoingSequence)
    outgoingSequence ^= 1
    let result = await enqueueWrite(frame.encoded(), on: channel).value
    if case .failure(let failure) = result {
      throw SessionRequestFailure.channel(failure)
    }
    try checkEpoch(admittedEpoch)
    try Task.checkCancellation()
  }

  /// Queues a write on the session's chain. A write that overruns its bound means the
  /// remote stopped granting flow control, which does not clear by itself — and every
  /// later write would queue behind it — so the session it belonged to is rebuilt.
  private func enqueueWrite(
    _ data: Data,
    on channel: any TandemChannel
  ) -> ChannelWriteChain.Outcome {
    let (chain, outcome) = writeChain.appending(data, to: channel, within: timeouts.write)
    writeChain = chain
    let admittedEpoch = epoch
    Task {
      guard case .failure(let failure) = await outcome.value, epoch == admittedEpoch else { return }
      switch failure {
      case .writeTimedOut:
        SessionLog.writeStalled()
        await handle(.sessionFault(.writeStalled))
      case .closed:
        SessionLog.writeFailed(failure)
        await handle(.sessionFault(.channelWriteFailed))
      default:
        break
      }
    }
    return outcome
  }

  /// Internal so serialization can be exercised without a real device.
  func send(
    _ build: @Sendable (UInt8) throws -> TandemFrame,
    matching: @Sendable @escaping (TandemFrame) -> Bool,
    faultsOnTimeout: Bool = true,
    expectedEpoch: SessionEpoch? = nil
  ) async throws -> TandemFrame {
    let admittedEpoch = expectedEpoch ?? epoch
    try checkEpoch(admittedEpoch)
    _ = try checkRequestAdmission()
    let turn = await claimSendTurn(epoch: admittedEpoch)
    defer { endSendTurn(turn) }
    try checkEpoch(admittedEpoch)
    try Task.checkCancellation()
    let channel = try checkRequestAdmission()
    let frame = try build(outgoingSequence)
    outgoingSequence ^= 1

    let result: TandemFrame = try await withCheckedThrowingContinuation { continuation in
      inFlight = PendingRequest(
        lifecycle: RequestLifecycle(id: turn.id),
        epoch: admittedEpoch,
        turn: turn,
        matches: matching,
        continuation: continuation,
        faultsOnTimeout: faultsOnTimeout,
        label: SessionLog.label(ofRequest: frame.payload)
      )
      scheduleResponseTimeout(turn.id)
      let written = enqueueWrite(frame.encoded(), on: channel)
      Task {
        guard case .failure(let failure) = await written.value else { return }
        await self.finish(turn.id, with: failure)
      }
    }
    try checkEpoch(admittedEpoch)
    try Task.checkCancellation()
    return result
  }

  private func checkEpoch(_ expected: SessionEpoch) throws {
    guard expected == epoch else {
      throw SessionRequestFailure.failed(.sessionInvalidated)
    }
  }

  /// Verification may request before ready; a suspended channel stays quiet.
  private func checkRequestAdmission() throws -> any TandemChannel {
    switch state.phase {
    case .verifying, .ready, .unverified:
      break
    default:
      throw SessionRequestFailure.notReady
    }
    guard !isShutdown, let channel else { throw SessionRequestFailure.channel(.closed) }
    return channel
  }

  private struct SendTurn: Equatable {
    let id: OperationID
    let epoch: SessionEpoch
  }

  private func claimSendTurn(epoch: SessionEpoch) async -> SendTurn {
    let turn = SendTurn(id: nextOperation, epoch: epoch)
    nextOperation = nextOperation.next
    guard sendTurn != nil else {
      sendTurn = turn
      return turn
    }
    await withCheckedContinuation { sendWaiters.append((turn, $0)) }
    return turn
  }

  /// A completion owns only its original turn, even if teardown let a successor
  /// progress while the transport was still returning from the old write.
  private func endSendTurn(_ turn: SendTurn) {
    guard sendTurn == turn else { return }
    guard sendWaiters.isEmpty else {
      let (next, continuation) = sendWaiters.removeFirst()
      sendTurn = next
      continuation.resume()
      return
    }
    sendTurn = nil
  }

  /// Whether the request currently on the wire has been acknowledged. Exposed for
  /// tests: acknowledgement handling has no other observable surface.
  var inFlightAcknowledged: Bool? { inFlight?.lifecycle.isAcknowledged }
  var queuedSendCount: Int { sendWaiters.count }
  var failureCount: Int { state.failureCount }

  private func scheduleResponseTimeout(_ id: OperationID) {
    Task { [timeouts] in
      try? await Task.sleep(for: timeouts.response)
      await self.responseTimedOut(id)
    }
  }

  private func responseTimedOut(_ id: OperationID) async {
    guard var request = inFlight, request.lifecycle.id == id else { return }
    inFlight = nil
    endSendTurn(request.turn)
    request.lifecycle.handle(.responseTimedOut)
    guard case .failed(let failure) = request.lifecycle.outcome else { return }
    request.continuation.resume(throwing: SessionRequestFailure.failed(failure))
    let faultsSession = request.faultsOnTimeout && request.epoch == epoch
    SessionLog.unanswered(request.label, faultsSession: faultsSession)
    guard faultsSession else { return }
    await handle(.sessionFault(.responseTimedOut))
  }

  private func finish(_ id: OperationID, with failure: ChannelFailure) async {
    guard let request = inFlight, request.lifecycle.id == id else { return }
    inFlight = nil
    endSendTurn(request.turn)
    request.continuation.resume(throwing: SessionRequestFailure.channel(failure))
    // A rejected required exchange (including the battery poll) needs a fresh link.
    // Optional reads and individual setting writes can fail on a working channel.
    if case .writeRejected = failure, request.faultsOnTimeout, request.epoch == epoch {
      SessionLog.writeFailed(failure)
      await handle(.sessionFault(.channelWriteFailed))
    }
  }

  private struct PendingRequest {
    var lifecycle: RequestLifecycle
    var epoch: SessionEpoch
    let turn: SendTurn
    let matches: @Sendable (TandemFrame) -> Bool
    let continuation: CheckedContinuation<TandemFrame, Error>
    /// False for a probe, whose timeout fails only itself; true for a request, whose
    /// timeout rebuilds the session.
    let faultsOnTimeout: Bool
    let label: String

    func matches(_ frame: TandemFrame) -> Bool { matches(frame) }
  }

  private struct Requester: SessionRequesting {
    let coordinator: SessionCoordinator
    let expectedEpoch: SessionEpoch

    func request(
      _ build: @Sendable (UInt8) throws -> TandemFrame,
      matching: @Sendable @escaping (TandemFrame) -> Bool
    ) async throws -> TandemFrame {
      try await coordinator.send(build, matching: matching, expectedEpoch: expectedEpoch)
    }

    func probe(
      _ build: @Sendable (UInt8) throws -> TandemFrame,
      matching: @Sendable @escaping (TandemFrame) -> Bool
    ) async throws -> TandemFrame {
      try await coordinator.send(build, matching: matching, faultsOnTimeout: false, expectedEpoch: expectedEpoch)
    }
  }
}

extension SessionState.Phase {
  fileprivate var isSuspended: Bool {
    if case .suspended = self { return true }
    return false
  }
}

extension FrameStreamParser.Discard {
  /// Losing a whole oversized body means the stream position is no longer trusted.
  fileprivate var isFatal: Bool {
    if case .oversized = self { return true }
    return false
  }
}
