import Foundation
import SwiftData

/// Rooms, clusters and the order of bookcases within them.
@MainActor
enum LibraryLayout {
    /// Makes sure every bookcase belongs to a cluster in a room.
    ///
    /// A new library gets a single room with a single cluster. A library from before rooms existed
    /// gets one room per room name already typed on its bookcases (each with one cluster), so
    /// nothing entered earlier is lost; bookcases without a room name go to the first room.
    static func ensureDefault(_ context: ModelContext) {
        let rooms = (try? context.fetch(FetchDescriptor<Room>(sortBy: [SortDescriptor(\.sortOrder)]))) ?? []
        let cases = (try? context.fetch(FetchDescriptor<Bookcase>(sortBy: [SortDescriptor(\.sortOrder)]))) ?? []
        let homeless = cases.filter { $0.cluster == nil }
        var changed = false

        var byName: [String: Cluster] = [:]
        for r in rooms { if let c = r.orderedClusters.first { byName[r.name.lowercased()] = c } }

        if rooms.isEmpty {
            var names: [String] = []
            for bc in homeless {
                let n = bc.room.trimmingCharacters(in: .whitespaces)
                if !n.isEmpty && !names.contains(where: { $0.caseInsensitiveCompare(n) == .orderedSame }) { names.append(n) }
            }
            for (i, name) in (names.isEmpty ? ["Library"] : names).enumerated() {
                let (_, cluster) = addRoom(name: name, sortOrder: i, context: context)
                byName[name.lowercased()] = cluster
            }
            changed = true
        }
        // Every room needs at least one cluster.
        for r in (try? context.fetch(FetchDescriptor<Room>())) ?? [] where r.clusters.isEmpty {
            let c = Cluster(sortOrder: 0); c.room = r; context.insert(c); changed = true
            byName[r.name.lowercased()] = c
        }
        let fallback = firstCluster(context)
        for bc in homeless {
            let target = byName[bc.room.lowercased()] ?? fallback
            if let target { assign(bc, to: target); changed = true }
        }
        if changed { try? context.save() }
    }

    @discardableResult
    static func addRoom(name: String, sortOrder: Int, context: ModelContext) -> (Room, Cluster) {
        let room = Room(name: name, sortOrder: sortOrder)
        context.insert(room)
        let cluster = Cluster(sortOrder: 0)
        cluster.room = room
        context.insert(cluster)
        return (room, cluster)
    }

    static func addCluster(to room: Room, name: String = "", context: ModelContext) -> Cluster {
        let c = Cluster(name: name, sortOrder: (room.clusters.map(\.sortOrder).max() ?? -1) + 1)
        c.room = room
        context.insert(c)
        return c
    }

    /// Moves a bookcase to the end of a cluster and keeps the legacy room name in step.
    static func assign(_ bookcase: Bookcase, to cluster: Cluster) {
        if bookcase.cluster !== cluster {
            bookcase.sortOrder = (cluster.bookcases.filter { $0 !== bookcase }.map(\.sortOrder).max() ?? -1) + 1
        }
        bookcase.cluster = cluster
        bookcase.room = cluster.room?.name ?? bookcase.room
    }

    static func firstCluster(_ context: ModelContext) -> Cluster? {
        let rooms = (try? context.fetch(FetchDescriptor<Room>(sortBy: [SortDescriptor(\.sortOrder)]))) ?? []
        return rooms.first?.orderedClusters.first
    }

    /// Every bookcase in walking order: room by room, cluster by cluster.
    static func orderedBookcases(_ rooms: [Room], all: [Bookcase]) -> [Bookcase] {
        let placed = rooms.sorted { $0.sortOrder < $1.sortOrder }.flatMap(\.bookcases)
        let rest = all.filter { bc in !placed.contains { $0 === bc } }.sorted { $0.sortOrder < $1.sortOrder }
        return placed + rest
    }

    /// Renames a room and updates the room name stored on its bookcases.
    static func rename(_ room: Room, to name: String) {
        room.name = name
        for bc in room.bookcases { bc.room = name }
    }

    /// Deletes a cluster, moving its bookcases to `destination` first.
    static func delete(_ cluster: Cluster, movingTo destination: Cluster, context: ModelContext) {
        for bc in cluster.orderedBookcases { assign(bc, to: destination) }
        context.delete(cluster)
    }

    /// Deletes a room, moving all its bookcases to `destination` first.
    static func delete(_ room: Room, movingTo destination: Cluster, context: ModelContext) {
        for bc in room.bookcases { assign(bc, to: destination) }
        context.delete(room)
    }
}
