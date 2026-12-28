import Dependencies
import Foundation
import Synchronization
import UIKit

/// Decoded tile pictures for the Media grid: its own retained-pixel budget,
/// separate from the transcript cache, so a grid of thumbnails never evicts
/// transcript images. Tiles on screen are pinned and never evicted; the rest
/// go least-recently-used first. A hit answers synchronously, so a reconfigured
/// or reused cell paints its picture on the first frame instead of flashing a
/// spinner.
nonisolated final class SessionMediaTileCache: Sendable {
  static let defaultByteLimit = 96 * 1024 * 1024
  static let defaultMaxCount = 256

  private struct Entry: Sendable {
    let preview: SessionMediaTilePreview
    let bytes: Int
  }

  private struct State: Sendable {
    var entries = RecencyMap<String, Entry>()
    var pinned = RecencyMap<String, Entry>()
    /// Keys on screen now, whether or not their picture has arrived: a pin
    /// taken before the read finishes keeps the first insert out of eviction.
    var pins: Set<String> = []
    var bytes = 0
    var pinnedBytes = 0
  }

  let byteLimit: Int
  let maxCount: Int
  private let state = Mutex(State())
  private let memoryWarning = MemoryWarningObserver()

  init(
    byteLimit: Int = SessionMediaTileCache.defaultByteLimit,
    maxCount: Int = SessionMediaTileCache.defaultMaxCount,
    notificationCenter: NotificationCenter = .default
  ) {
    self.byteLimit = max(0, byteLimit)
    self.maxCount = max(1, maxCount)
    memoryWarning.start(center: notificationCenter) { [weak self] in self?.purgeUnpinned() }
  }

  /// Pixels held now, pinned and evictable together (tests).
  var retainedBytes: Int { state.withLock { $0.bytes + $0.pinnedBytes } }
  var pinnedCount: Int { state.withLock { $0.pinned.count } }

  /// Drops every evictable entry; what is on screen (pinned) stays.
  func purgeUnpinned() {
    state.withLock {
      $0.entries.removeAll()
      $0.bytes = 0
    }
  }

  /// The tile's preview, if held: pinned first, then the LRU.
  func preview(forKey key: String) -> SessionMediaTilePreview? {
    state.withLock { state -> SessionMediaTilePreview? in
      if let entry = state.pinned.value(forKey: key) { return entry.preview }
      return state.entries.value(forKey: key)?.preview
    }
  }

  func has(_ key: String) -> Bool {
    state.withLock { $0.pinned.peek(key) != nil || $0.entries.peek(key) != nil }
  }

  func insert(_ preview: SessionMediaTilePreview, forKey key: String) {
    let bytes = preview.image.map(DecodedImageCache.pixelBytes) ?? 0
    guard bytes >= 0, bytes <= byteLimit else { return }
    state.withLock { state in
      let isPinned = state.pins.contains(key)
      if let old = state.pinned.remove(key) { state.pinnedBytes -= old.bytes }
      if let old = state.entries.remove(key) { state.bytes -= old.bytes }
      let entry = Entry(preview: preview, bytes: bytes)
      if isPinned {
        state.pinned.set(entry, forKey: key)
        state.pinnedBytes += bytes
      } else {
        state.entries.set(entry, forKey: key)
        state.bytes += bytes
      }
      self.trimPinned(&state)
      self.trimEntries(&state)
    }
  }

  /// Keeps `key` out of eviction while its tile is on screen.
  func pin(_ key: String) {
    state.withLock { state in
      state.pins.insert(key)
      guard let entry = state.entries.remove(key) else {
        if state.pinned.peek(key) != nil { _ = state.pinned.value(forKey: key) }
        return
      }
      state.bytes -= entry.bytes
      if let old = state.pinned.remove(key) { state.pinnedBytes -= old.bytes }
      state.pinned.set(entry, forKey: key)
      state.pinnedBytes += entry.bytes
      self.trimPinned(&state)
      self.trimEntries(&state)
    }
  }

  /// The tile left the screen: its picture stays, now evictable.
  func unpin(_ key: String) {
    state.withLock { state in
      state.pins.remove(key)
      guard let entry = state.pinned.remove(key) else { return }
      state.pinnedBytes -= entry.bytes
      if let old = state.entries.remove(key) { state.bytes -= old.bytes }
      state.entries.set(entry, forKey: key)
      state.bytes += entry.bytes
      self.trimEntries(&state)
    }
  }

  func remove(forKey key: String) {
    state.withLock { state in
      if let old = state.pinned.remove(key) { state.pinnedBytes -= old.bytes }
      if let old = state.entries.remove(key) { state.bytes -= old.bytes }
    }
  }

  private func trimPinned(_ state: inout State) {
    while (state.pinnedBytes > byteLimit || state.pinned.count > maxCount),
          let oldest = state.pinned.removeOldest() {
      state.pinnedBytes -= oldest.value.bytes
    }
  }

  private func trimEntries(_ state: inout State) {
    let byteRoom = max(0, byteLimit - state.pinnedBytes)
    let countRoom = max(0, maxCount - state.pinned.count)
    while state.bytes > byteRoom || state.entries.count > countRoom,
          let oldest = state.entries.removeOldest() {
      state.bytes -= oldest.value.bytes
    }
  }
}

nonisolated extension SessionMediaTileCache {
  /// The key a tile's picture lives under: held images by their blob, files
  /// by the file itself (the same key the loader and disk cache use).
  static func key(for item: SessionMediaItem, server: OpenCodeServer, directory: String?) -> String? {
    switch item.mediaPage {
    case let .image(attachment): imageKey(attachment, server: server)
    case let .file(reference): fileKey(reference, server: server, directory: directory)
    case nil: nil
    }
  }

  static func imageKey(_ attachment: OpenCodeImageAttachment, server: OpenCodeServer) -> String {
    "tile-image:" + server.persistenceID + "|" + (attachment.mediaHash ?? attachment.id)
  }

  static func fileKey(_ reference: AgentFileReference, server: OpenCodeServer, directory: String?) -> String {
    "tile:" + SessionMediaTileLoader.key(reference, server: server, directory: directory)
  }
}

/// Bounds around the visible tiles for read-ahead, matching Android's grid:
/// newer items behind the viewport, older ahead of it, and a hard ceiling.
nonisolated enum SessionMediaPrefetch {
  static let behind = 6
  static let ahead = 12
  static let maximum = 24
}

/// The Media items that may be prefetched around `visibleKeys` in `items`
/// (newest first): the visible ones plus `behind` newer and `ahead` older,
/// never more than `maximum`. Keys that aren't item ids are ignored; no
/// visible item means no prefetch.
nonisolated func sessionMediaPrefetchRange(
  items: [SessionMediaItem],
  visibleKeys: [String],
  ahead: Int = SessionMediaPrefetch.ahead,
  behind: Int = SessionMediaPrefetch.behind,
  maximum: Int = SessionMediaPrefetch.maximum
) -> [SessionMediaItem] {
  guard !items.isEmpty, !visibleKeys.isEmpty, maximum > 0 else { return [] }
  var positions: [String: Int] = [:]
  positions.reserveCapacity(items.count)
  for (index, item) in items.enumerated() where positions[item.id] == nil {
    positions[item.id] = index
  }
  var first = Int.max
  var last = -1
  for key in visibleKeys {
    guard let index = positions[key] else { continue }
    if index < first { first = index }
    if index > last { last = index }
  }
  guard last >= 0 else { return [] }
  let start = max(0, first - max(0, behind))
  let end = min(items.count - 1, last + max(0, ahead))
  guard end >= start else { return [] }
  let count = min(end - start + 1, maximum)
  return (0..<count).map { offset in items[start + offset] }
}

nonisolated private enum SessionMediaTileCacheKey: DependencyKey {
  static let liveValue = SessionMediaTileCache()
  static var testValue: SessionMediaTileCache { SessionMediaTileCache() }
}

nonisolated extension DependencyValues {
  var sessionMediaTileCache: SessionMediaTileCache {
    get { self[SessionMediaTileCacheKey.self] }
    set { self[SessionMediaTileCacheKey.self] = newValue }
  }
}
