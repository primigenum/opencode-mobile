import ComposableArchitecture
import Foundation
import Testing
import UIKit
@testable import OpenCode

/// Session Media's live refresh (`SessionMediaLiveRefresh`, the sheet's
/// `loadedRowsUpdated`), the stable month keys, tile cache and bounded
/// prefetch range.
@MainActor
struct SessionMediaLiveTests {
  private let server = OpenCodeServer(url: "http://127.0.0.1:9", username: "opencode", password: "pw")
  private let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
  private let hash = String(repeating: "a", count: 64)

  private func mediaState(
    loaded: [OpenCodeTranscriptItem] = [],
    hasEarlierHistory: Bool = false,
    directory: String? = nil
  ) -> SessionMediaFeature.State {
    SessionMediaFeature.State(
      server: server, sessionID: "ses_live", directory: directory, loaded: loaded, revertMessageID: nil,
      hasEarlierHistory: hasEarlierHistory
    )
  }

  private func session() -> OpenCodeSession {
    OpenCodeSession(
      id: "ses_live", title: "Live", projectID: "prj", directory: "/work/app", updatedAt: Date(timeIntervalSince1970: 100)
    )
  }

  // MARK: Live refresh

  @Test
  func liveRefreshCoalescesAndKeepsOnePassPending() {
    var refresh = SessionMediaLiveRefresh()
    #expect(!refresh.due(0))
    refresh.request()
    #expect(refresh.generation == 1 && refresh.isScheduled && !refresh.isInFlight)
    // A newer trigger reschedules: the earlier generation is stale.
    refresh.request()
    #expect(refresh.generation == 2 && refresh.isScheduled)
    #expect(!refresh.due(1))
    #expect(refresh.due(2))
    #expect(!refresh.isScheduled && refresh.isInFlight)
    // While a pass is in flight, triggers queue one pass instead of restarting.
    refresh.request()
    refresh.request()
    #expect(refresh.isPending && !refresh.isScheduled)
    #expect(refresh.finish())
    #expect(!refresh.isInFlight && refresh.isScheduled && !refresh.isPending)
    #expect(refresh.generation == 3)
    #expect(refresh.due(3))
    #expect(!refresh.finish())
    #expect(!refresh.isScheduled && !refresh.isInFlight && !refresh.isPending)
  }

  @Test
  func liveTriggersDebounceToOnePassAndIgnoreStaleGenerations() async {
    let clock = TestClock()
    let store = TestStore(initialState: mediaState(loaded: [])) { SessionMediaFeature() } withDependencies: {
      $0.continuousClock = clock
    }
    await store.send(.liveRefreshRequested)
    await Task.yield()
    await store.send(.liveRefreshRequested)
    await Task.yield()
    await clock.advance(by: .milliseconds(399))
    await clock.advance(by: .milliseconds(1))
    await store.receive(.liveRefreshDue(generation: 2))
    // A pass is in flight: the old generation is ignored, a new trigger queues.
    await store.send(.liveRefreshDue(generation: 1))
    await store.send(.liveRefreshRequested)
    let next: [OpenCodeTranscriptItem] = [.userText(id: "msg_live", text: "New https://example.com/live")]
    await store.send(.loadedRowsUpdated(next)) {
      $0.loaded = next
      $0.reindex()
    }
    await Task.yield()
    await clock.advance(by: .milliseconds(400))
    await store.receive(.liveRefreshDue(generation: 3))
  }

  @Test
  func liveUpdateKeepsEarlierHistoryFilterAndLayoutWithoutDuplicates() async {
    let earlier: [OpenCodeTranscriptItem] = [
      .userText(id: "msg_old", text: "Old https://example.com/old"),
    ]
    let loaded: [OpenCodeTranscriptItem] = [
      .userText(id: "msg_mid", text: "Mid https://example.com/mid"),
    ]
    var initial = mediaState(loaded: loaded, hasEarlierHistory: true, directory: "/work/app")
    initial.earlier = earlier
    initial.history = .truncated
    initial.reindex()
    initial.filter = .links
    initial.mediaLayout = .list
    let rows: [OpenCodeTranscriptItem] = [
      .userText(id: "msg_old", text: "Old https://example.com/old"),
      .userText(id: "msg_mid", text: "Mid https://example.com/mid"),
      .userText(id: "msg_new", text: "New https://example.com/new"),
    ]
    let store = TestStore(initialState: initial) { SessionMediaFeature() }
    await store.send(.loadedRowsUpdated(rows)) {
      $0.loaded = rows
      $0.reindex()
    }
    #expect(store.state.loaded == rows)
    #expect(store.state.earlier == earlier)
    #expect(store.state.history == .truncated)
    #expect(store.state.filter == .links)
    #expect(store.state.mediaLayout == .list)
    #expect(store.state.items.map(\.id) == [
      "link:https://example.com/new", "link:https://example.com/mid", "link:https://example.com/old",
    ])
  }

  @Test
  func sessionHandsItsCurrentRowsToAnOpenSheet() async {
    let clock = TestClock()
    let oldRows: [OpenCodeTranscriptItem] = [.userText(id: "msg_1", text: "Old https://example.com/old")]
    let newRows = oldRows + [.userText(id: "msg_2", text: "New https://example.com/new")]
    var state = SessionFeature.State(server: server, session: session(), cachedItems: newRows)
    state.activePicker = .media
    state.sessionMedia = SessionMediaFeature.State(
      server: server, sessionID: "ses_live", directory: nil, loaded: oldRows, revertMessageID: nil, hasEarlierHistory: false
    )
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = clock
    }
    await store.send(.sessionMedia(.presented(.liveRefreshRequested)))
    await Task.yield()
    await clock.advance(by: .milliseconds(400))
    await store.receive(.sessionMedia(.presented(.liveRefreshDue(generation: 1))))
    await store.receive(.sessionMedia(.presented(.loadedRowsUpdated(newRows)))) {
      $0.sessionMedia?.loaded = newRows
      $0.sessionMedia?.reindex()
    }
    #expect(store.state.sessionMedia?.items.map(\.id) == [
      "link:https://example.com/new", "link:https://example.com/old",
    ])
  }

  @Test
  func closedSheetIsNotScheduledAndLateActionsDrop() async {
    let clock = TestClock()
    var state = SessionFeature.State(server: server, session: session())
    state.activePicker = .media
    state.sessionMedia = SessionMediaFeature.State(
      server: server, sessionID: "ses_live", directory: nil, loaded: [], revertMessageID: nil, hasEarlierHistory: false
    )
    // The picker moved on: the sheet is closing, not open.
    state.activePicker = nil
    let family = AsyncStream<OpenCodeSessionFamily>.makeStream()
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.openCodeClient.sessionFamily = { _, _ throws(OpenCodeClientError) in
        for await value in family.stream { return value }
        throw OpenCodeClientError(message: "Closed")
      }
    }
    await store.send(.familyRefreshRequested)
    await store.skipInFlightEffects()
    #expect(store.state.sessionMedia?.liveRefresh.isScheduled == false)

    // Once cleared, an action that was already on its way is dropped.
    var cleared = state
    cleared.sessionMedia = nil
    let clearedStore = TestStore(initialState: cleared) { SessionFeature() } withDependencies: {
      $0.continuousClock = clock
    }
    await clearedStore.send(.sessionMedia(.presented(.liveRefreshDue(generation: 1))))
    await clearedStore.send(.sessionMedia(.presented(.liveRefreshRequested)))
  }

  @Test
  func openSheetSchedulesFromFamilyRefresh() async {
    let clock = TestClock()
    var state = SessionFeature.State(server: server, session: session())
    state.activePicker = .media
    state.sessionMedia = SessionMediaFeature.State(
      server: server, sessionID: "ses_live", directory: nil, loaded: [], revertMessageID: nil, hasEarlierHistory: false
    )
    let family = AsyncStream<OpenCodeSessionFamily>.makeStream()
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.openCodeClient.sessionFamily = { _, _ throws(OpenCodeClientError) in
        for await value in family.stream { return value }
        throw OpenCodeClientError(message: "Closed")
      }
    }
    await store.send(.familyRefreshRequested)
    await store.receive(.sessionMedia(.presented(.liveRefreshRequested)))
    #expect(store.state.sessionMedia?.liveRefresh.isScheduled == true)
    await store.skipInFlightEffects()
  }

  @Test
  func refreshReasonsThatMeanContentChangedTriggerMedia() {
    #expect(SessionFeature.RefreshReason.invalidation.triggersSessionMediaLive)
    #expect(SessionFeature.RefreshReason.settlement(messageID: "msg_1").triggersSessionMediaLive)
    #expect(SessionFeature.RefreshReason.runState.triggersSessionMediaLive)
    #expect(SessionFeature.RefreshReason.reconnect.triggersSessionMediaLive)
    #expect(SessionFeature.RefreshReason.resume.triggersSessionMediaLive)
    #expect(SessionFeature.RefreshReason.open.triggersSessionMediaLive)
    #expect(!SessionFeature.RefreshReason.watchdog.triggersSessionMediaLive)
    #expect(!SessionFeature.RefreshReason.snapshot.triggersSessionMediaLive)
  }

  // MARK: Month keys

  private var calendar: Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    calendar.locale = Locale(identifier: "en_US")
    return calendar
  }

  private func messageID(_ date: Date, _ counter: Int = 1) -> String {
    let value = (UInt64(date.timeIntervalSince1970 * 1000) * 0x1000 + UInt64(counter)) & 0xFFFF_FFFF_FFFF
    return "msg_" + String(format: "%012llx", value) + "LabMessagesFix"
  }

  private func pictureItem(_ id: String, row: String) -> SessionMediaItem {
    SessionMediaItem(id: id, content: .image(OpenCodeImageAttachment(id: id, data: png)), origin: .user, rowID: row)
  }

  @Test
  func monthKeysStayStableWhenRowsPrepend() {
    let now = calendar.date(from: DateComponents(year: 2026, month: 11, day: 17, hour: 12))!
    let october = calendar.date(from: DateComponents(year: 2026, month: 10, day: 8))!
    let lastYear = calendar.date(from: DateComponents(year: 2025, month: 12, day: 3))!
    let base = [
      pictureItem("october", row: messageID(october)),
      pictureItem("last-year", row: messageID(lastYear)),
    ]
    let before = SessionMediaMonth.group(base, now: now, calendar: calendar)
    #expect(before.map(\.id) == ["month-2026-10", "month-2025-12"])

    let prepended = [pictureItem("today", row: messageID(now) + "-images")] + base
    let after = SessionMediaMonth.group(prepended, now: now, calendar: calendar)
    #expect(after.map(\.id) == ["month-2026-11", "month-2026-10", "month-2025-12"])
    // The sections already there keep their ids.
    #expect(after.suffix(before.count).map(\.id) == before.map(\.id))
  }

  @Test
  func repeatedMonthRunsGetUniqueSuffixes() {
    let now = calendar.date(from: DateComponents(year: 2026, month: 11, day: 17, hour: 12))!
    let october = calendar.date(from: DateComponents(year: 2026, month: 10, day: 8))!
    let items = [
      pictureItem("nov-1", row: messageID(now)),
      pictureItem("oct", row: messageID(october)),
      pictureItem("nov-2", row: messageID(now, 2)),
      pictureItem("nov-3", row: messageID(now, 3)),
      pictureItem("undated", row: "call_local"),
    ]
    let months = SessionMediaMonth.group(items, now: now, calendar: calendar)
    #expect(months.map(\.id) == ["month-2026-11", "month-2026-10", "month-2026-11-2"])
    #expect(months.map { $0.items.map(\.id) } == [["nov-1"], ["oct"], ["nov-2", "nov-3", "undated"]])
    #expect(Set(months.map(\.id)).count == months.count)
    // A leading row with no time of its own gets the stable undated key.
    let undated = SessionMediaMonth.group([pictureItem("local", row: "call_local")], now: now, calendar: calendar)
    #expect(undated.map(\.id) == ["month-undated"])
  }

  // MARK: Prefetch and cache

  private func prefetchItems(_ count: Int) -> [SessionMediaItem] {
    (0..<count).map { index in
      SessionMediaItem(
        id: "image:prefetch-\(index)",
        content: .image(OpenCodeImageAttachment(id: "prefetch-\(index)", mediaHash: hash, mime: "image/png")),
        origin: .agent,
        rowID: "row-\(index)"
      )
    }
  }

  @Test
  func prefetchRangeIsBoundedToVisibleItemsAndMargin() {
    let shown = prefetchItems(75)
    let ids = shown.map(\.id)
    let top = sessionMediaPrefetchRange(items: shown, visibleKeys: ["month-2026-11", ids[0], ids[11], "window-footer"])
    #expect(top.count == SessionMediaPrefetch.maximum)
    #expect(top.map(\.id) == Array(ids.prefix(SessionMediaPrefetch.maximum)))
    #expect(!top.contains { $0.id == ids.last! })

    let wide = prefetchItems(125)
    let wideIDs = wide.map(\.id)
    let wideTop = sessionMediaPrefetchRange(items: wide, visibleKeys: Array(wideIDs.prefix(12)))
    #expect(wideTop.map(\.id) == Array(wideIDs.prefix(SessionMediaPrefetch.maximum)))

    let scrolled = sessionMediaPrefetchRange(items: shown, visibleKeys: Array(ids[40..<52]))
    // 40 - behind(6) = 34, through 51 + ahead(12) = 63, capped at the ceiling.
    #expect(scrolled.map(\.id) == Array(ids[34..<(34 + SessionMediaPrefetch.maximum)]))

    let short = prefetchItems(8)
    let shortIDs = short.map(\.id)
    #expect(sessionMediaPrefetchRange(items: short, visibleKeys: [shortIDs[1]]).map(\.id) == shortIDs)
    #expect(sessionMediaPrefetchRange(items: short, visibleKeys: ["month-2026-11", "window-footer"]).isEmpty)
    #expect(sessionMediaPrefetchRange(items: [], visibleKeys: [shortIDs[0]]).isEmpty)
    #expect(sessionMediaPrefetchRange(items: short, visibleKeys: [shortIDs[2]], ahead: 2, behind: 1).map(\.id)
      == Array(shortIDs[1...4]))
  }

  @Test
  func tileCacheBudgetsPinsAndPurges() {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    let picture = UIGraphicsImageRenderer(size: CGSize(width: 100, height: 100), format: format).image { _ in }
    let cost = DecodedImageCache.pixelBytes(picture)
    let center = NotificationCenter()
    let cache = SessionMediaTileCache(byteLimit: cost * 20, maxCount: 256, notificationCenter: center)
    let preview = SessionMediaTilePreview(image: picture, duration: nil)

    let keys = (0..<1_000).map { "tile:\($0)" }
    for key in keys { cache.insert(preview, forKey: key) }
    #expect(cache.retainedBytes <= cost * 20)
    #expect(keys.count { cache.has($0) } == 20)
    #expect(cache.preview(forKey: keys.last!)?.image === picture, "The latest are the ones kept")

    // A visible tile pinned before its picture arrives survives the budget.
    cache.pin("tile:screen")
    cache.insert(preview, forKey: "tile:screen")
    #expect(cache.pinnedCount == 1)
    for index in 0..<40 { cache.insert(preview, forKey: "tile:more-\(index)") }
    #expect(cache.has("tile:screen"))
    #expect(cache.retainedBytes <= cost * 20)

    // A memory warning drops evictable pictures, never the pinned one.
    cache.insert(preview, forKey: "tile:evictable")
    center.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
    #expect(cache.has("tile:screen"))
    #expect(cache.retainedBytes == cost)

    // Once off screen its picture becomes evictable again.
    cache.unpin("tile:screen")
    for index in 0..<40 { cache.insert(preview, forKey: "tile:after-\(index)") }
    #expect(!cache.has("tile:screen"))
    #expect(cache.pinnedCount == 0)
  }

  @Test
  func tileKeysSeparateImagesByServerAndFilesByPath() {
    let withHash = OpenCodeImageAttachment(id: "img_1", mediaHash: hash, mime: "image/png")
    let withID = OpenCodeImageAttachment(id: "img_2", data: png)
    #expect(SessionMediaTileCache.imageKey(withHash, server: server) == "tile-image:\(server.persistenceID)|\(hash)")
    #expect(SessionMediaTileCache.imageKey(withID, server: server) == "tile-image:\(server.persistenceID)|img_2")

    let reference = AgentFileReference(path: "renders/a.png")
    let fileKey = SessionMediaTileCache.fileKey(reference, server: server, directory: "/work/app")
    #expect(fileKey == "tile:" + SessionMediaTileLoader.key(reference, server: server, directory: "/work/app"))
    #expect(fileKey != SessionMediaTileCache.fileKey(reference, server: server, directory: "/work/other"))

    let imageItem = SessionMediaItem(
      id: "image:img_1", content: .image(withHash), origin: .agent, rowID: "row"
    )
    #expect(SessionMediaTileCache.key(for: imageItem, server: server, directory: nil)
      == SessionMediaTileCache.imageKey(withHash, server: server))
  }
}
