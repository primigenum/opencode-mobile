import ComposableArchitecture
import Foundation

/// Session Media: every attachment, file and web link a session shared, as
/// cards under Media / Files / Links filters. It starts from the
/// rows the session screen already holds and, when the session goes back
/// further, reads older history pages itself (never into the transcript),
/// at most `maxHistoryPages` of them.
/// Media's two layouts: the same items, in the same order, either way.
nonisolated enum SessionMediaLayout: String, CaseIterable, Equatable, Sendable {
  case tiles, list

  var title: String {
    switch self {
    case .tiles: "Tiles"
    case .list: "List"
    }
  }

  var symbol: String {
    switch self {
    case .tiles: "square.grid.3x3"
    case .list: "list.bullet"
    }
  }
}

/// Bookkeeping for re-reading `loaded` while the sheet is open: one debounced
/// pass at a time and at most one queued behind it. Effect state, so tests
/// compare it as always equal and assert the actions it produces instead.
nonisolated struct SessionMediaLiveRefresh: Equatable, Sendable {
  private(set) var generation = 0
  private(set) var isScheduled = false
  private(set) var isInFlight = false
  private(set) var isPending = false

  static func == (lhs: SessionMediaLiveRefresh, rhs: SessionMediaLiveRefresh) -> Bool { true }

  /// A new request: schedules a fresh generation, or queues one behind the
  /// pass in flight without disturbing it.
  mutating func request() {
    guard !isInFlight else {
      isPending = true
      return
    }
    generation += 1
    isScheduled = true
  }

  /// The timer for `generation` fired: whether it is still the scheduled one.
  /// Marking the pass in flight lets the parent hand it the current rows.
  mutating func due(_ generation: Int) -> Bool {
    guard isScheduled, self.generation == generation else { return false }
    isScheduled = false
    isInFlight = true
    return true
  }

  /// The pass finished: whether a queued request now schedules the next one.
  mutating func finish() -> Bool {
    isInFlight = false
    guard isPending else { return false }
    isPending = false
    generation += 1
    isScheduled = true
    return true
  }
}

@Reducer
struct SessionMediaFeature {
  @ObservableState
  struct State: Equatable {
    var server: OpenCodeServer
    var sessionID: String
    /// The session's folder, which relative paths are read from.
    var directory: String?
    /// The session's staged undo: its rows stay out, as on screen.
    var revertMessageID: String?
    /// The session screen's rows when the list opened, oldest first.
    var loaded: [OpenCodeTranscriptItem]
    /// Rows from older history pages, oldest first.
    var earlier: [OpenCodeTranscriptItem] = []
    var history: History
    var filter: SessionMediaFilter = .media
    /// How Media lays its items out: tiles by month, or a list of cards. It
    /// lives as long as the sheet, so it holds across the viewer and the
    /// other tabs. Files and Links are always lists.
    var mediaLayout: SessionMediaLayout = .tiles
    /// When the list opened: the Media grid's months read relative to it
    /// (“This Month”).
    var now: Date
    /// Files the session named, checked by the path it named them by: a missing one stays out, and a bare name found in a
    /// subfolder opens there.
    var fileChecks: [String: AgentFileCheck] = [:]
    /// Paths whose check has started: each is checked once a sheet.
    var requestedChecks: Set<String> = []
    /// Live re-reads of `loaded` while the sheet is open (effect bookkeeping).
    @ObservationStateIgnored var liveRefresh = SessionMediaLiveRefresh()
    /// Everything shared, newest first.
    private(set) var items: [SessionMediaItem] = []

    init(
      server: OpenCodeServer,
      sessionID: String,
      directory: String? = nil,
      loaded: [OpenCodeTranscriptItem],
      revertMessageID: String?,
      hasEarlierHistory: Bool,
      now: Date = .distantPast
    ) {
      self.now = now
      self.server = server
      self.sessionID = sessionID
      self.directory = directory
      self.loaded = loaded
      self.revertMessageID = revertMessageID
      history = hasEarlierHistory ? .pending : .complete
      reindex()
    }

    var shownItems: [SessionMediaItem] { items.filter(filter.includes) }

    /// What the full-screen gallery swipes through: the images, video and
    /// audio, newest first, as the Media filter lists them.
    var mediaItems: [SessionMediaItem] { items.filter(SessionMediaFilter.media.includes) }

    /// The Media grid's months, newest first.
    var mediaMonths: [SessionMediaMonth] { SessionMediaMonth.group(mediaItems, now: now) }

    /// How many items each filter shows.
    var counts: [SessionMediaFilter: Int] {
      Dictionary(uniqueKeysWithValues: SessionMediaFilter.allCases.map { filter in (filter, items.count { filter.includes($0) }) })
    }

    mutating func reindex() {
      let (fileChecks, directory) = (fileChecks, directory)
      var seenFiles = Set<String>()
      items = SessionMediaIndex.items(
        in: SessionMediaIndex.merged(earlier: earlier, loaded: loaded),
        revertMessageID: revertMessageID,
        directory: directory
      ).compactMap { item in
        if case let .attachedFile(file) = item.content, let path = file.path {
          return seenFiles.insert(SessionMediaIndex.absolute(path, in: directory)).inserted ? item : nil
        }
        guard case let .agentFile(reference) = item.content else { return item }
        var item = item
        switch fileChecks[reference.path] {
        case .missing:
          return nil
        case let .found(resolved) where resolved.path != reference.path:
          // Its own id, so its tile reads the file it now opens.
          item.id = "path:\(resolved.path)"
          item.content = .agentFile(resolved)
        default:
          break
        }
        // `clip.mov` found at `renders/clip.mov` is the same file as `renders/clip.mov`,
        // named or sent.
        guard case let .agentFile(shown) = item.content,
              seenFiles.insert(SessionMediaIndex.absolute(shown.path, in: directory)).inserted
        else { return nil }
        return item
      }
    }
  }

  enum History: Equatable, Sendable {
    /// Older history exists and hasn't been read yet.
    case pending
    case loading(pagesRead: Int)
    /// A page failed; Try Again reads it again.
    case failed(pagesRead: Int, cursor: String?)
    /// Stopped at `maxHistoryPages`: the oldest messages weren't read.
    case truncated
    case complete
  }

  /// 8 pages of 80 messages (`OpenCodeClient.historyPageLimit`).
  static let maxHistoryPages = 8
  /// How long live triggers settle before one re-read of the session's rows.
  static let liveRefreshDelay: Duration = .milliseconds(400)

  enum Action: BindableAction, Equatable {
    case binding(BindingAction<State>)
    case task
    case historyResponse(cursor: String?, Result<OpenCodeTranscriptPage, OpenCodeClientError>)
    case retryTapped
    case filesChecked([String: AgentFileCheck])
    /// The session's current rows, replacing `loaded` while keeping `earlier`.
    case loadedRowsUpdated([OpenCodeTranscriptItem])
    case liveRefreshRequested
    case liveRefreshDue(generation: Int)
    case linkTapped(URL)
    case delegate(Delegate)

    @CasePathable
    enum Delegate: Equatable {
      /// Opened the way a reply's link opens, once the list is out of the way.
      case openLink(URL)
    }
  }

  nonisolated enum CancelID: Hashable, Sendable { case history, liveRefresh }

  @Dependency(\.openCodeClient) var openCodeClient
  @Dependency(\.agentFileCheck) var agentFileCheck
  @Dependency(\.mediaAvailability) var mediaAvailability
  @Dependency(\.haptics) var haptics
  @Dependency(\.continuousClock) var clock

  var body: some Reducer<State, Action> {
    BindingReducer()
    Reduce { state, action in
      switch action {
      case .binding(\.filter), .binding(\.mediaLayout):
        haptics.play(.selection)
        return .none

      case .binding, .delegate:
        return .none

      case .task:
        let checks = checkFiles(&state)
        guard state.history == .pending else { return checks }
        return .merge(checks, readPage(cursor: nil, pagesRead: 0, &state))

      case let .historyResponse(cursor, .success(page)):
        guard case let .loading(pagesRead) = state.history else { return .none }
        let read = pagesRead + 1
        // Each page is older than the last, its rows oldest first.
        state.earlier = page.items + state.earlier
        state.reindex()
        let checks = checkFiles(&state)
        guard let next = page.next, next != cursor, !page.items.isEmpty else {
          state.history = .complete
          return checks
        }
        guard read < Self.maxHistoryPages else {
          state.history = .truncated
          return checks
        }
        return .merge(checks, readPage(cursor: next, pagesRead: read, &state))

      case let .historyResponse(cursor, .failure):
        guard case let .loading(pagesRead) = state.history else { return .none }
        state.history = .failed(pagesRead: pagesRead, cursor: cursor)
        return .none

      case .retryTapped:
        guard case let .failed(pagesRead, cursor) = state.history else { return .none }
        haptics.play(.tap)
        return readPage(cursor: cursor, pagesRead: pagesRead, &state)

      case let .filesChecked(results):
        state.fileChecks.merge(results) { _, new in new }
        // A bare name found in a subfolder was just read there.
        for case let .found(resolved) in results.values {
          state.requestedChecks.insert(resolved.path)
        }
        state.reindex()
        return .none

      case let .loadedRowsUpdated(rows):
        state.loaded = rows
        state.reindex()
        let checks = checkFiles(&state)
        guard state.liveRefresh.finish() else { return checks }
        return .merge(checks, scheduleLiveRefresh(state))

      case .liveRefreshRequested:
        state.liveRefresh.request()
        return scheduleLiveRefresh(state)

      case let .liveRefreshDue(generation):
        guard state.liveRefresh.due(generation) else { return .none }
        // The parent hands over the session's current rows next.
        return .none

      case let .linkTapped(url):
        return .send(.delegate(.openLink(url)))
      }
    }
  }

  /// Checks the files listed that haven't been: a file the agent named but
  /// never wrote, or moved since, would open as "File Not Found". What the
  /// transcript already found missing leaves at once; the rest are asked about
  /// at most four at a time, one outside the session's folder by its own
  /// folder's listing.
  private func checkFiles(_ state: inout State) -> Effect<Action> {
    guard let directory = state.directory else { return .none }
    var unchecked: [AgentFileReference] = []
    var knowsMissing = false
    for item in state.items {
      guard case let .agentFile(reference) = item.content,
            AgentFileCheckClient.checks(reference, directory: directory),
            state.requestedChecks.insert(reference.path).inserted
      else { continue }
      if mediaAvailability.isKnownMissing(reference, server: state.server, directory: directory) {
        state.fileChecks[reference.path] = .missing
        knowsMissing = true
      } else {
        unchecked.append(reference)
      }
    }
    if knowsMissing { state.reindex() }
    let references = unchecked
    guard !references.isEmpty else { return .none }
    let server = state.server
    let check = agentFileCheck.check
    return .run { send in
      let results = await withTaskGroup(of: (String, AgentFileCheck).self) { group in
        var queue = references.makeIterator()
        for _ in 0..<AgentFileCheckClient.concurrentChecks {
          guard let reference = queue.next() else { break }
          group.addTask { (reference.path, await check(server, directory, reference)) }
        }
        var results: [String: AgentFileCheck] = [:]
        while let checked = await group.next() {
          results[checked.0] = checked.1
          if let reference = queue.next() {
            group.addTask { (reference.path, await check(server, directory, reference)) }
          }
        }
        return results
      }
      await send(.filesChecked(results))
    }
  }

  /// Schedules the next live pass `liveRefreshDelay` from now, replacing any
  /// timer already waiting.
  private func scheduleLiveRefresh(_ state: State) -> Effect<Action> {
    guard state.liveRefresh.isScheduled else { return .none }
    let generation = state.liveRefresh.generation
    return .run { send in
      try await clock.sleep(for: Self.liveRefreshDelay)
      await send(.liveRefreshDue(generation: generation))
    }
    .cancellable(id: CancelID.liveRefresh, cancelInFlight: true)
  }

  private func readPage(cursor: String?, pagesRead: Int, _ state: inout State) -> Effect<Action> {
    state.history = .loading(pagesRead: pagesRead)
    let (server, sessionID) = (state.server, state.sessionID)
    return .run { send in
      do throws(OpenCodeClientError) {
        let page = try await openCodeClient.historyPage(server, sessionID, cursor)
        await send(.historyResponse(cursor: cursor, .success(page)))
      } catch {
        await send(.historyResponse(cursor: cursor, .failure(error)))
      }
    }
    .cancellable(id: CancelID.history, cancelInFlight: true)
  }
}
