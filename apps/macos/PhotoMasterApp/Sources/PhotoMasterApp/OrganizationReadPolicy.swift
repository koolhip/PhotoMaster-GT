import Foundation

/// Experiment scope is task-local; shipped serial reads retain the proven 1MiB default.
enum OrganizationReadPolicy {
    @TaskLocal static var chunkBytes=1024*1024
    static var boundedChunkBytes:Int { min(4*1024*1024,max(256*1024,chunkBytes)) }
}
