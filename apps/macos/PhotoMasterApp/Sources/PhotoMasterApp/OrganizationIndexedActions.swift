import Foundation
import PhotoMasterLocalization

/// A transient graph over the authoritative file snapshots. Malformed/incomplete
/// plans use the existing dictionary algorithm instead of trusting this graph.
struct OrganizationActionIndex: Sendable {
    let ids:[String]
    let members:[Int]
    let offsets:[Int]
    let fileGroups:[Int]
    let ranks:[Int]
    let candidateIDs:[String]
    let candidateFiles:[(Int,Int)]
    init?(plan:PhotoOrganizationPlan,positions:[String:Int],ids:[String],priority:[Int],candidateIDs:[String]) throws {
        guard positions.count == plan.files.count else { return nil }
        var members:[Int]=[],offsets=[0],groups=Array(repeating:-1,count:plan.files.count),digests=Set<String>()
        members.reserveCapacity(plan.files.count);offsets.reserveCapacity(plan.groups.count+1)
        var steps=0
        func check() throws { steps+=1;if steps & 255 == 0 { try Task.checkCancellation() } }
        for (i,group) in plan.groups.enumerated() {
            try check()
            guard !group.files.isEmpty,digests.insert(group.id).inserted else { return nil }
            for file in group.files {
                try check()
                guard file.digest == group.id,let position=positions[file.id],groups[position] == -1,
                      plan.files[position] == file else { return nil }
                groups[position]=i;members.append(position)
            }
            offsets.append(members.count)
        }
        guard members.count == plan.files.count else { return nil }
        var pairs:[(Int,Int)]=[]
        pairs.reserveCapacity(plan.candidates.count)
        for pair in plan.candidates {
            try check()
            guard let first=positions[pair.keeper.id],let second=positions[pair.duplicate.id],
                  plan.files[first] == pair.keeper,plan.files[second] == pair.duplicate else { return nil }
            pairs.append((first,second))
        }
        var ranks=Array(repeating:0,count:plan.files.count)
        for (rank,position) in priority.enumerated() { try check();ranks[position]=rank }
        self.ids=ids;self.members=members;self.offsets=offsets;fileGroups=groups;self.ranks=ranks
        self.candidateIDs=candidateIDs;candidateFiles=pairs
        try Task.checkCancellation()
    }
}

extension PhotoOrganizationPlan {
    /// A keeper-only edit over the controller's current generation. Exact
    /// members share bytes, but the retained file changes every duplicate's
    /// witness. Visual approvals still use the full graph.
    func updatingExactKeeper(_ id:String,from oldID:String,review:OrganizationReviewState,
                             previous:OrganizationActions,index:OrganizationResultIndex) throws -> OrganizationActions? {
        try Task.checkCancellation()
        guard index.actionIndex != nil,review.selectedCandidates.isEmpty,
              let position=index.groupPositions[id] else { return nil }
        let group=groups[position]
        guard (2...16).contains(group.files.count),
              let old=group.files.first(where:{ $0.id == oldID }),
              let keeper=group.files.first(where:{ $0.id == review.keepers[id] }),old.id != keeper.id else { return nil }
        guard review.selectedGroups.contains(id) else {
            guard group.files.allSatisfy({ !previous.duplicateIDs.contains($0.id) && previous.witnesses[$0.id] == nil }) else { return nil }
            OrganizationPerformance.recorder.record("actions.keeper.incremental",items:0,force:true)
            return previous
        }
        guard let updated=previous.replacingKeeper(in:group,from:old,to:keeper) else { return nil }
        try Task.checkCancellation()
        OrganizationPerformance.recorder.record("actions.keeper.incremental",items:group.files.count,force:true)
        return updated
    }

    /// Called only for the controller's single-group membership edit over a
    /// current cached plan. No other review field changes in that operation.
    /// Approved visual edges, large groups and unavailable indexes use the full
    /// validated graph instead.
    func updatingExactGroup(_ id:String,selected:Bool,review:OrganizationReviewState,
                            previous:OrganizationActions,index:OrganizationResultIndex) throws -> OrganizationActions? {
        guard index.actionIndex != nil,review.selectedCandidates.isEmpty,
              let position=index.groupPositions[id] else { return nil }
        let group=groups[position]
        guard (2...16).contains(group.files.count) else { return nil }
        let keeper=group.files.first { $0.id == review.keepers[id] } ?? group.keeper
        let changed=group.files.filter { $0.id != keeper.id }
        guard changed.allSatisfy({ selected ? !previous.duplicateIDs.contains($0.id)
                  : previous.duplicateIDs.contains($0.id) && previous.witnesses[$0.id] == keeper }) else { return nil }
        try Task.checkCancellation()
        var steps=0
        func removeGroup(_ source:[OrganizationFile],keepingKeeper:Bool) throws -> [OrganizationFile] {
            try source.filter { file in
                steps+=1;if steps & 255 == 0 { try Task.checkCancellation() }
                return file.digest != id || (keepingKeeper && file.id == keeper.id)
            }
        }
        func insert(_ file:OrganizationFile,into array:inout [OrganizationFile]) {
            var low=0,high=array.count
            while low < high { let mid=(low+high)/2;if Self.preferred(array[mid],file) { low=mid+1 } else { high=mid } }
            array.insert(file,at:low)
        }
        var survivors=previous.survivors,copies=previous.duplicates
        if selected { survivors=try removeGroup(previous.survivors,keepingKeeper:true) }
        else { copies=try removeGroup(previous.duplicates,keepingKeeper:false) }
        var witnesses=previous.witnesses,copyIDs=previous.duplicateIDs,bytes=previous.duplicateBytes
        for file in changed {
            try Task.checkCancellation()
            if selected {
                insert(file,into:&copies);witnesses[file.id]=keeper;copyIDs.insert(file.id);bytes+=file.size
            } else {
                insert(file,into:&survivors);witnesses.removeValue(forKey:file.id);copyIDs.remove(file.id);bytes-=file.size
            }
        }
        try Task.checkCancellation()
        OrganizationPerformance.recorder.record("actions.incremental",items:changed.count,force:true)
        return .init(indexedSurvivors:survivors,duplicates:copies,witnesses:witnesses,
                     duplicateBytes:bytes,duplicateIDs:copyIDs)
    }

    func indexedActions(keepers:[String:String],selectedGroups:Set<String>,selectedCandidates:Set<String>,
                        candidateKeepers:[String:String],index:OrganizationResultIndex,graph:OrganizationActionIndex) throws -> OrganizationActions {
        var status=Array(repeating:UInt8(0),count:files.count),witness=Array(repeating:-1,count:files.count)
        var chosen=Array(repeating:-1,count:groups.count),steps=0
        func check() throws { steps+=1;if steps & 255 == 0 { try Task.checkCancellation() } }
        for (i,group) in groups.enumerated() {
            try check()
            let range=graph.offsets[i]..<graph.offsets[i+1]
            var keeper=graph.members[range.lowerBound]
            if let requested=keepers[group.id],let position=index.filePositions[requested],graph.fileGroups[position] == i { keeper=position }
            chosen[i]=keeper
            let selected=selectedGroups.contains(group.id)
            for member in graph.members[range] {
                try check()
                if member != keeper,selected { status[member]=2;witness[member]=keeper }
                else { status[member]=1 }
            }
        }
        var approved:[Int:Int]=[:]
        for (i,candidate) in candidates.enumerated() {
            try check()
            let id=graph.candidateIDs[i]
            guard selectedCandidates.contains(id) else { continue }
            let pair=graph.candidateFiles[i],reverse=candidateKeepers[id] == graph.ids[pair.1]
            let keeper=chosen[graph.fileGroups[reverse ? pair.1 : pair.0]]
            let duplicate=chosen[graph.fileGroups[reverse ? pair.0 : pair.1]]
            guard status[keeper] == 1,status[duplicate] == 1,approved[duplicate] == nil else {
                throw OrganizationError.message(AppL10n.text("p340e187a2a7e", source:"선택이 겹치는 후보: \(candidate.keeper.label) ↔ \(candidate.duplicate.label). 남길 파일을 다시 확인하세요."))
            }
            approved[duplicate]=keeper
        }
        for keeper in approved.values {
            try check()
            if approved[keeper] != nil {
                let conflicting=files[keeper]
                throw OrganizationError.message(AppL10n.text("pc97eb80d4dfd", source:"\(conflicting.label)이 사본이면서 다른 사진의 남길 원본으로 선택되어 있습니다. 해당 후보를 다시 확인하세요."))
            }
        }
        for (duplicate,keeper) in approved {
            try check();status[duplicate]=2;witness[duplicate]=keeper
            let group=graph.fileGroups[duplicate]
            for member in graph.members[graph.offsets[group]..<graph.offsets[group+1]] {
                try check();if witness[member] == duplicate { witness[member]=keeper }
            }
        }
        let copyCount=status.reduce(0) { $0+($1 == 2 ? 1:0) }
        var survivors:[OrganizationFile]=[],copies:[OrganizationFile]=[]
        var witnesses:[String:OrganizationFile]=[:],copyIDs=Set<String>()
        survivors.reserveCapacity(files.count-copyCount);copies.reserveCapacity(copyCount)
        witnesses.reserveCapacity(copyCount);copyIDs.reserveCapacity(copyCount)
        var bytes:Int64=0
        for member in index.priority {
            try check()
            let file=files[member],id=graph.ids[member]
            if status[member] == 1 { survivors.append(file) }
            if status[member] == 2 {
                guard witness[member] >= 0 else {
                    return try actions(keepers:keepers,selectedGroups:selectedGroups,selectedCandidates:selectedCandidates,candidateKeepers:candidateKeepers)
                }
                copies.append(file);bytes+=file.size;copyIDs.insert(id);witnesses[id]=files[witness[member]]
            }
        }
        try Task.checkCancellation()
        return .init(indexedSurvivors:survivors,duplicates:copies,witnesses:witnesses,
                     duplicateBytes:bytes,duplicateIDs:copyIDs)
    }
}
