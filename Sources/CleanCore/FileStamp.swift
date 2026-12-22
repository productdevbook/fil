import Darwin
import Foundation
import ScanCore

/// What must not change between the compare of two files and the move of one of them (chapter 04 §12.10): the
/// identity, the size, the modification time and the file system's write counter (`ATTR_CMN_GEN_COUNT`). The counter
/// changes with every write, also when the same bytes are written or the modification time is put back; attributes,
/// reads and new clones leave it alone.
public struct FileStamp: Sendable, Equatable {
    public let id: FileID
    public let size: Int64
    public let modifiedSeconds: Int64
    public let modifiedNanoseconds: Int64
    /// 0 is invalid: the volume counts no writes, or the file is mapped for writing right now.
    public let generation: UInt32

    /// Whether both stamps show the same unchanged file. A stamp without a valid write counter proves nothing.
    func proves(_ other: FileStamp) -> Bool { generation != 0 && self == other }
}

/// What the re-check right before a duplicate's move needs (chapter 04 §12.10): the stamps both files had when their
/// contents were compared.
public struct DuplicateProof: Sendable, Equatable {
    /// The candidate itself.
    public let stamp: FileStamp
    /// The copy that stays.
    public let keptPath: String
    public let keptStamp: FileStamp
    /// The move must still free at least this much.
    let minBytes: Int64
}

/// The attributes of one regular file the duplicates feature uses, read with one `getattrlistat` or `fgetattrlist`.
struct FileFacts: Sendable {
    let stamp: FileStamp
    let links: UInt32
    let flags: UInt32
    let alloc: Int64
    let privateSize: Int64
    let cloneID: UInt64
    let extFlags: UInt64

    /// A cloud placeholder: its contents are not on this Mac.
    var isDataless: Bool { flags & UInt32(SF_DATALESS) != 0 }
    /// A clone that shares every block; files with an equal clone id then have equal contents.
    var sharesAllBlocks: Bool { extFlags & UInt64(EF_SHARES_ALL_BLOCKS) != 0 }

    /// What deleting the file frees. `ATTR_CMNEXT_PRIVATESIZE` is 0 for a compressed file (its data is in the
    /// resource fork), so it counts only when the file may share blocks with another one.
    var frees: Int64 {
        extFlags & UInt64(EF_MAY_SHARE_BLOCKS | EF_SHARES_ALL_BLOCKS) != 0 ? privateSize : alloc
    }

    enum ReadError: Error {
        /// Not a regular file (a folder, a symlink, a FIFO).
        case notRegular
        case errno(Int32)
    }

    /// Never follows a symlink in the last component of `path`, which is relative to `dir` unless it is absolute.
    static func read(path: String, in dir: Int32 = AT_FDCWD) throws(ReadError) -> FileFacts {
        try read { list, buffer, options in
            getattrlistat(dir, path, list, buffer.baseAddress!, buffer.count, UInt(options))
        }
    }

    static func read(fd: Int32) throws(ReadError) -> FileFacts {
        try read { list, buffer, options in
            fgetattrlist(fd, list, buffer.baseAddress!, buffer.count, options)
        }
    }

    private static func read(
        _ call: (UnsafeMutablePointer<attrlist>, UnsafeMutableRawBufferPointer, UInt32) -> Int32
    ) throws(ReadError) -> FileFacts {
        var list = attrlist()
        list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        let common =
            attrgroup_t(ATTR_CMN_DEVID) | attrgroup_t(ATTR_CMN_OBJTYPE) | attrgroup_t(ATTR_CMN_MODTIME)
            | attrgroup_t(ATTR_CMN_FLAGS) | attrgroup_t(ATTR_CMN_FILEID)
        list.commonattr = common | attrgroup_t(ATTR_CMN_RETURNED_ATTRS) | attrgroup_t(ATTR_CMN_GEN_COUNT)
        list.fileattr =
            attrgroup_t(ATTR_FILE_LINKCOUNT) | attrgroup_t(ATTR_FILE_ALLOCSIZE) | attrgroup_t(ATTR_FILE_DATALENGTH)
        list.forkattr =
            attrgroup_t(ATTR_CMNEXT_PRIVATESIZE) | attrgroup_t(ATTR_CMNEXT_CLONEID)
            | attrgroup_t(ATTR_CMNEXT_EXT_FLAGS)
        var bytes = [UInt8](repeating: 0, count: 256)
        let options = UInt32(FSOPT_NOFOLLOW) | UInt32(FSOPT_ATTR_CMN_EXTENDED)
        guard bytes.withUnsafeMutableBytes({ call(&list, $0, options) }) == 0 else { throw .errno(Darwin.errno) }

        // The length, the set of returned attributes, then each returned one in the bit order of sys/attr.h.
        var offset = MemoryLayout<UInt32>.size
        func next<T: BitwiseCopyable>(_ type: T.Type) -> T {
            defer { offset += MemoryLayout<T>.size }
            return bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: T.self) }
        }
        let returned = next(attribute_set_t.self)
        guard returned.commonattr & common == common else { throw .errno(ENOTSUP) }
        let dev = next(dev_t.self)
        guard next(fsobj_type_t.self) == VREG.rawValue else { throw .notRegular }
        guard returned.fileattr == list.fileattr else { throw .errno(ENOTSUP) }
        let modified = next(timespec.self)
        let flags = next(UInt32.self)
        let generation = returned.commonattr & attrgroup_t(ATTR_CMN_GEN_COUNT) != 0 ? next(UInt32.self) : 0
        let ino = next(UInt64.self)
        let links = next(UInt32.self)
        let alloc = next(Int64.self)
        let size = next(Int64.self)
        func fork<T: BitwiseCopyable & ExpressibleByIntegerLiteral>(_ bit: Int32, _ type: T.Type) -> T {
            returned.forkattr & attrgroup_t(bit) != 0 ? next(T.self) : 0
        }
        let privateSize = fork(ATTR_CMNEXT_PRIVATESIZE, Int64.self)
        let cloneID = fork(ATTR_CMNEXT_CLONEID, UInt64.self)
        let extFlags = fork(ATTR_CMNEXT_EXT_FLAGS, UInt64.self)
        return FileFacts(
            stamp: FileStamp(
                id: FileID(dev: dev, ino: ino), size: size, modifiedSeconds: Int64(modified.tv_sec),
                modifiedNanoseconds: Int64(modified.tv_nsec), generation: generation),
            links: links, flags: flags, alloc: alloc, privateSize: privateSize, cloneID: cloneID, extFlags: extFlags)
    }
}
