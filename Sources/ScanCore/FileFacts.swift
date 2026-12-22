import Darwin
import Foundation

/// One file's attributes from a single `getattrlist`, by the same definitions as its directory's listing
/// (`DirReader.parseEntry`). For the few files an update asks about on their own: the recorded large files, the original
/// of a new clone family, a file that lost a hard link. Never for the files of a listing.
struct FileFacts {
    var isRegular = false
    /// Seconds since 1970.
    var modified: Int64 = 0
    var fileID: UInt64 = 0
    var links: UInt32 = 1
    /// Nil when the volume does not report it.
    var alloc: Int64?
    var logical: Int64 = 0
    var cloneID: UInt64 = 0
    var sharesAllBlocks = false
    /// `ATTR_CMNEXT_CLONE_REFCNT`: the files, this one included, that share all of its blocks. A deleted one no longer
    /// counts.
    var cloneRefs: UInt32 = 0

    /// Nil when `path` cannot be examined. A symlink is not followed, a cloud placeholder not downloaded.
    static func read(_ path: UnsafePointer<CChar>) -> FileFacts? {
        var al = attrlist()
        al.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        al.commonattr =
            attrgroup_t(ATTR_CMN_RETURNED_ATTRS) | attrgroup_t(ATTR_CMN_OBJTYPE) | attrgroup_t(ATTR_CMN_MODTIME)
            | attrgroup_t(ATTR_CMN_FILEID)
        al.fileattr =
            attrgroup_t(ATTR_FILE_LINKCOUNT) | attrgroup_t(ATTR_FILE_ALLOCSIZE) | attrgroup_t(ATTR_FILE_DATALENGTH)
        al.forkattr =
            attrgroup_t(ATTR_CMNEXT_CLONEID) | attrgroup_t(ATTR_CMNEXT_EXT_FLAGS)
            | attrgroup_t(ATTR_CMNEXT_CLONE_REFCNT)
        // The length and every field above: 92 bytes.
        return withUnsafeTemporaryAllocation(byteCount: 128, alignment: 8) { raw -> FileFacts? in
            guard
                getattrlist(
                    path, &al, raw.baseAddress!, raw.count,
                    UInt32(FSOPT_NOFOLLOW) | UInt32(FSOPT_ATTR_CMN_EXTENDED)) == 0
            else { return nil }
            var f = UnsafeRawPointer(raw.baseAddress!) + 4
            func next<T: BitwiseCopyable>(_: T.Type, size: Int = MemoryLayout<T>.size) -> T {
                defer { f += size }
                return f.loadUnaligned(as: T.self)
            }
            let returned = next(attribute_set_t.self)
            func has(_ group: attrgroup_t, _ bit: some BinaryInteger) -> Bool { group & attrgroup_t(bit) != 0 }
            var out = FileFacts()
            // Packed in `sys/attr.h` bit order: common, file, fork.
            if has(returned.commonattr, ATTR_CMN_OBJTYPE) { out.isRegular = next(UInt32.self) == UInt32(VREG.rawValue) }
            if has(returned.commonattr, ATTR_CMN_MODTIME) {
                out.modified = next(Int64.self, size: MemoryLayout<timespec>.size)
            }
            if has(returned.commonattr, ATTR_CMN_FILEID) { out.fileID = next(UInt64.self) }
            if has(returned.fileattr, ATTR_FILE_LINKCOUNT) { out.links = next(UInt32.self) }
            if has(returned.fileattr, ATTR_FILE_ALLOCSIZE) { out.alloc = next(Int64.self) }
            if has(returned.fileattr, ATTR_FILE_DATALENGTH) { out.logical = next(Int64.self) }
            if has(returned.forkattr, ATTR_CMNEXT_CLONEID) { out.cloneID = next(UInt64.self) }
            if has(returned.forkattr, ATTR_CMNEXT_EXT_FLAGS) {
                out.sharesAllBlocks = next(UInt64.self) & UInt64(EF_SHARES_ALL_BLOCKS) != 0
            }
            if has(returned.forkattr, ATTR_CMNEXT_CLONE_REFCNT) { out.cloneRefs = next(UInt32.self) }
            return out
        }
    }

    /// The file with id `fileID` on the volume `fsid`, wherever it is now, with its path (one of them, when it has
    /// several links). Two syscalls. Nil when it no longer exists.
    static func read(fileID: UInt64, on fsid: fsid_t) -> (facts: FileFacts, path: String)? {
        var fsid = fsid
        return withUnsafeTemporaryAllocation(of: CChar.self, capacity: Int(MAXPATHLEN)) { buf in
            guard fsgetpath(buf.baseAddress!, buf.count, &fsid, fileID) > 0, let facts = read(buf.baseAddress!),
                facts.fileID == fileID
            else { return nil }
            return (facts, String(cString: buf.baseAddress!))
        }
    }

    /// The large-file record `f` still says what a listing would. The access time is not compared: reading is no change.
    func matches(_ f: LargeFile) -> Bool {
        isRegular && fileID == f.fileID && logical == f.logical && (alloc ?? f.alloc) == f.alloc
            && modified == f.modified && links == f.links && cloneID == f.cloneID
            && sharesAllBlocks == f.sharesAllBlocks
    }
}
