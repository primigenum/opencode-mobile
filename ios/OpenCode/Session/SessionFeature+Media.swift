import ComposableArchitecture
import Foundation

extension SessionFeature {
  /// Session Media: opening its sheet from the Session sheet or the `…`
  /// menu, and the links it hands back.
  func reduceSessionMedia(_ state: inout State, _ action: Action, _ passes: inout Bool) -> Effect<Action> {
    switch action {
    case .sessionMediaTapped:
      guard let session = state.session else { return .none }
      if state.sessionMedia?.sessionID != session.id || state.activePicker != .media {
        // What the transcript shows: no failed send's bubble, and the rows
        // a staged undo hides stay out (`SessionMediaIndex`).
        state.sessionMedia = SessionMediaFeature.State(
          server: state.server,
          sessionID: session.id,
          directory: session.directory,
          loaded: state.itemsWithoutFailedSends,
          revertMessageID: session.revertMessageID,
          hasEarlierHistory: state.hasEarlierItems,
          now: date.now
        )
      }
      // From the Session sheet this replaces it, as Model does.
      state.activePicker = .media
      return .none

    case let .sessionMedia(.presented(.delegate(.openLink(url)))):
      // The in-app browser opens under the sheet, so the sheet goes first.
      if state.activePicker == .media { state.activePicker = nil }
      return .send(.linkTapped(url))

    case let .sessionMedia(.presented(.liveRefreshDue(generation))):
      // The sheet marked this pass in flight; hand it the rows the session
      // shows now, unless the screen moved to another session meanwhile.
      guard let media = state.sessionMedia,
            media.sessionID == state.session?.id,
            media.liveRefresh.isInFlight,
            media.liveRefresh.generation == generation
      else { return .none }
      return .send(.sessionMedia(.presented(.loadedRowsUpdated(state.itemsWithoutFailedSends))))

    case .sessionMedia:
      return .none

    default:
      passes = true
      return .none
    }
  }

  /// Asks an open Session Media sheet to re-read the rows the session shows.
  /// The sheet debounces and queues at most one pass behind the one in flight;
  /// nothing is scheduled while the sheet is closed.
  func requestSessionMediaLiveRefresh(_ state: State) -> Effect<Action> {
    guard state.activePicker == .media,
          let media = state.sessionMedia,
          media.sessionID == state.session?.id
    else { return .none }
    return .send(.sessionMedia(.presented(.liveRefreshRequested)))
  }
}

nonisolated extension SessionFeature.RefreshReason {
  /// Reasons the transcript's rows may have changed: Session Media re-reads
  /// them. Watchdog and snapshot reads only confirm what a content event
  /// already brought, so they don't churn the sheet.
  var triggersSessionMediaLive: Bool {
    switch self {
    case .invalidation, .settlement, .runState, .reconnect, .resume, .open: true
    case .watchdog, .snapshot: false
    }
  }
}
