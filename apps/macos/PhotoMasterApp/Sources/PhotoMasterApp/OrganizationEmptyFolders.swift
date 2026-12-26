import Foundation
import Darwin
import PhotoMasterLocalization

struct OrganizationFolderCleanup:Codable,Sendable {
    enum State:String,Codable { case planned, captured, skipped, trashed, failed, recovered }
    let root:Int
    let path:String
    let identity:OrganizationRootID
    let capturePath:String
    var state:State = .planned
    var trashURL:URL?
    var error:String?
}

/// Only ancestors of selected copies, never arbitrary empty folders or O/T.
enum OrganizationEmptyFolders {
    static func candidates(duplicates:[OrganizationFile],roots:[OrganizationRoot]) throws -> [OrganizationFolderCleanup] {
        var seen=Set<String>(),result:[OrganizationFolderCleanup]=[]
        for file in duplicates {
            var parts=file.path.split(separator:"/").map(String.init)
            parts.removeLast()
            while !parts.isEmpty {
                try Task.checkCancellation()
                let path=parts.joined(separator:"/"),key="\(file.root):\(path)"
                if seen.insert(key).inserted {
                    let root=roots[file.root],(parent,name)=try root.parent(path)
                    defer { close(parent) }
                    let fd=openat(parent,name,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC)
                    guard fd >= 0 else { throw OrganizationRoot.failure() }
                    defer { close(fd) }
                    var info=stat()
                    guard fstat(fd,&info) == 0,info.st_dev == root.identity.device else { throw OrganizationRoot.failure() }
                    result.append(.init(root:file.root,path:path,identity:.init(device:info.st_dev,inode:info.st_ino),capturePath:".photomaster-empty-"+UUID().uuidString+"/"+name))
                }
                parts.removeLast()
            }
        }
        return result.sorted { a,b in
            let ad=a.path.split(separator:"/").count,bd=b.path.split(separator:"/").count
            return ad != bd ? ad > bd : "\(a.root):\(a.path)" < "\(b.root):\(b.path)"
        }
    }
    private static func matches(_ fd:Int32,_ expected:OrganizationRootID) -> Bool {
        var info=stat()
        return fstat(fd,&info) == 0 && info.st_mode & S_IFMT == S_IFDIR && info.st_dev == expected.device && info.st_ino == expected.inode
    }
    private static func empty(_ fd:Int32) throws -> Bool {
        let copy=openat(fd,".",O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC)
        guard copy >= 0 else { throw OrganizationRoot.failure() }
        guard let directory=fdopendir(copy) else { close(copy); throw OrganizationRoot.failure() }
        defer { closedir(directory) }
        errno=0
        while let entry=readdir(directory) {
            let name=withUnsafePointer(to:entry.pointee.d_name) { $0.withMemoryRebound(to:CChar.self,capacity:Int(MAXNAMLEN)+1) { String(cString:$0) } }
            if name != "." && name != ".." { return false }
            errno=0
        }
        guard errno == 0 else { throw OrganizationRoot.failure() }
        return true
    }
    static func trash(_ candidate:OrganizationFolderCleanup,root:OrganizationRoot,trash:(URL)throws->URL?) throws -> URL? {
        try Task.checkCancellation(); try root.check()
        let (parent,name)=try root.parent(candidate.path,forWrite:true)
        defer { close(parent) }
        let directory=openat(parent,name,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC)
        guard directory >= 0 else { throw OrganizationRoot.failure() }
        defer { close(directory) }
        try root.checkWritableDirectory(directory)
        guard matches(directory,candidate.identity) else { throw OrganizationRoot.failure() }
        guard try empty(directory) else { return nil }
        let captureParts=candidate.capturePath.split(separator:"/").map(String.init)
        guard captureParts.count == 2,captureParts[0].hasPrefix(".photomaster-empty-"),captureParts[1] == name,
              mkdirat(root.fd,captureParts[0],0o700) == 0 else { throw OrganizationRoot.failure() }
        let (captureParent,captureName)=try root.parent(candidate.capturePath,forWrite:true)
        defer { close(captureParent); _=unlinkat(root.fd,captureParts[0],AT_REMOVEDIR) }
        var info=stat()
        guard fstatat(parent,name,&info,AT_SYMLINK_NOFOLLOW) == 0,
              info.st_dev == candidate.identity.device,info.st_ino == candidate.identity.inode,
              renameatx_np(parent,name,captureParent,captureName,UInt32(RENAME_EXCL)) == 0 else { throw OrganizationRoot.failure() }
        do {
            let captured=openat(captureParent,captureName,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC)
            guard captured >= 0 else { throw OrganizationRoot.failure() }
            defer { close(captured) }
            guard matches(captured,candidate.identity),try empty(captured) else { throw OrganizationRoot.failure() }
            try Task.checkCancellation(); try root.check()
            guard let destination=try trash(root.url.appendingPathComponent(candidate.capturePath)) else {
                throw OrganizationError.message(AppL10n.text("review.folderTrashFailed", source:"빈 폴더를 휴지통으로 보내지 못했습니다. 폴더는 보존됩니다."))
            }
            return destination
        } catch {
            let held=openat(captureParent,captureName,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC)
            if held >= 0 {
                if matches(held,candidate.identity) { _=renameatx_np(captureParent,captureName,parent,name,UInt32(RENAME_EXCL)) }
                close(held)
            }
            throw error
        }
    }
    static func recover(_ candidate:OrganizationFolderCleanup,root:OrganizationRoot) throws {
        try root.check()
        let parts=candidate.capturePath.split(separator:"/").map(String.init)
        guard parts.count == 2,parts[0].hasPrefix(".photomaster-empty-"),parts[1] == (candidate.path as NSString).lastPathComponent else { throw OrganizationRoot.failure() }
        var staging=stat()
        if fstatat(root.fd,parts[0],&staging,AT_SYMLINK_NOFOLLOW) != 0 { if errno == ENOENT { return }; throw OrganizationRoot.failure() }
        let (captureParent,name)=try root.parent(candidate.capturePath,forWrite:true)
        defer { close(captureParent); _=unlinkat(root.fd,parts[0],AT_REMOVEDIR) }
        let held=openat(captureParent,name,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC)
        if held < 0 { if errno == ENOENT { return }; throw OrganizationRoot.failure() }
        defer { close(held) }
        try root.checkWritableDirectory(held)
        guard matches(held,candidate.identity) else { throw OrganizationRoot.failure() }
        let (parent,originalName)=try root.parent(candidate.path,create:true)
        defer { close(parent) }
        guard renameatx_np(captureParent,name,parent,originalName,UInt32(RENAME_EXCL)) == 0 else { throw OrganizationRoot.failure() }
    }
}
