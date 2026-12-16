import Foundation
import ScanCore

extension RuleContext {
    /// A file candidate from the scan's large-file table (chapter 04 §12.2): `makeFile` with the record's path, its
    /// `alloc` as the size and its identity on the tree's device. Every check of `makeFile` applies (regular file, one
    /// link, same inode, inside home, not claimed, not excluded, not in use).
    func makeFile(rule: String, largeFile f: LargeFile, safety: Safety, note: CandidateNote? = nil) -> Candidate? {
        let dir = tree.path(of: Int(f.dir))
        return makeFile(
            rule: rule, path: (dir == "/" ? "" : dir) + "/" + f.name, bytes: f.alloc,
            fileID: FileID(dev: tree.rootDev, ino: f.fileID), safety: safety, note: note)
    }
}
