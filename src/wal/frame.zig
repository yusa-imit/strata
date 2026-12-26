//! WAL frame codec (ADR-0003 WAL format v1, sections 3 to 7): the 17-byte frame header, the
//! position-seeded CRC32C, the frame types and the decode order a log reader relies on.
//!
//! Invariants: all integers are little-endian via `codec.fixed`; a frame is `len` (u32),
//! `crc` (u32), `lsn` (u64), `type` (u8), then `len` payload bytes, with no padding, and is at
//! most `frame_bytes_max` bytes; the checksum covers the whole frame with the stored `crc`
//! bytes read as zero and is seeded with the LSN the frame's position implies, so an intact
//! frame read at another position never verifies; the stored `lsn` is trusted only after the
//! checksum, and is compared with the expected one to make rejection certain, not merely
//! probable; encoding is canonical, so one logical frame has one byte image.
//! Allocation: none. Every function is pure over caller-owned slices, takes no `io`
//! (ADR-0001), and never mutates its input unless it is `encode`. A decoded `Frame.payload`
//! borrows from the image passed to `decode`.
//! Errors: bad bytes on disk are typed `DecodeError`s. `encode` takes values a writer controls,
//! so an out-of-range LSN, an oversize payload or a payload the frame type forbids is a caller
//! contract violation and is asserted. A well-checksummed frame with an unknown type or a
//! malformed payload is `Corrupted`, never `TornWrite`: it is not a crash artifact.

const std = @import("std");
const assert = std.debug.assert;
const codec = @import("../codec.zig");
const page_header = @import("../page/header.zig");

/// Log sequence number: the byte position of a frame in the frame stream. 0 means none.
pub const Lsn = u64;
pub const lsn_first: Lsn = 1;
/// Exclusive upper bound of every LSN (ADR-0003 section 5): 2^63.
pub const lsn_limit: Lsn = 1 << 63;
pub const frame_header_size: u32 = 17;
/// Largest legal frame, header included; a format constant, not an option.
pub const frame_bytes_max: u32 = 1 << 20;
pub const payload_bytes_max: u32 = frame_bytes_max - frame_header_size;

/// Frame type byte. 0 is never valid, 7..15 and 17..127 are reserved (4 is `commit`, ADR-0005
/// section 8; 16 is `page_images`, ADR-0004 section 9), 128..255 belong to consumers.
pub const Type = enum(u8) {
    record = 1,
    page_image = 2,
    checkpoint = 3,
    commit = 4,
    synced = 5,
    part = 6,
    page_images = 16,
    _,
};

/// `payload` borrows from the decoded image; valid until the caller's buffer is reused.
pub const Frame = struct { lsn: Lsn, frame_type: Type, payload: []const u8 };

pub const DecodeError = error{ TornWrite, ChecksumMismatch, Corrupted };

const offset_len: u32 = 0;
const offset_crc: u32 = 4;
const offset_lsn: u32 = 8;
pub const offset_type: u32 = 16;
const page_id_size: u32 = 4;
const checkpoint_payload_size: u32 = 8;
const commit_payload_size: u32 = 8;
const synced_payload_size: u32 = 8;
/// Bytes of a whole `synced` frame.
pub const synced_size: u32 = frame_header_size + synced_payload_size;
/// Bytes of a whole `commit` or `checkpoint` frame.
pub const commit_point_size: u32 = frame_header_size + commit_payload_size;
/// `part` payload prefix: `record_type u8`, `total u64`, `offset u64`.
pub const part_prefix_size: u32 = 17;
/// Most bytes of a record that one `part` frame can hold.
pub const part_bytes_max: u32 = payload_bytes_max - part_prefix_size;
/// `page_images` payload prefix: `count u32` then `page_size u32`.
pub const images_prefix_size: u32 = 8;
/// Most images a `page_images` payload can hold: the smallest page size fills the frame.
pub const images_count_max: u32 =
    (payload_bytes_max - images_prefix_size) / (page_id_size + page_header.page_size_min);

comptime {
    assert(frame_header_size == offset_type + 1);
    assert(offset_crc == offset_len + 4);
    assert(offset_lsn == offset_crc + 4);
    assert(offset_type == offset_lsn + 8);
    assert(frame_bytes_max == payload_bytes_max + frame_header_size);
    assert(payload_bytes_max == 1048559);
    assert(lsn_limit == std.math.maxInt(i64) + 1);
    // A page image (id plus the largest page) must fit in one frame, many times over.
    assert(page_id_size + page_header.page_size_max <= payload_bytes_max);
    assert(images_count_max == 2032);
    assert(checkpoint_payload_size == commit_payload_size);
    assert(commit_point_size == 25);
}

fn get(comptime T: type, bytes: []const u8, offset: u32) T {
    assert(offset + codec.fixed.size_of(T) <= bytes.len);
    const value = codec.fixed.read(T, bytes[offset..]) catch |err| switch (err) {
        // The assertion above proves `bytes[offset..]` holds `size_of(T)` bytes.
        error.BufferTooSmall => unreachable,
    };
    assert(offset < bytes.len);
    return value;
}

fn put(comptime T: type, bytes: []u8, offset: u32, value: T) void {
    assert(offset + codec.fixed.size_of(T) <= bytes.len);
    codec.fixed.write(T, bytes[offset..], value) catch |err| switch (err) {
        // The assertion above proves `bytes[offset..]` holds `size_of(T)` bytes.
        error.BufferTooSmall => unreachable,
    };
    assert(offset < bytes.len);
}

/// True when `payload` is legal for `type_byte` in a frame at `lsn` (ADR-0003 section 6):
/// record and consumer types (128..255) take any payload; `page_image` is a page id then a
/// valid page size; `checkpoint` is a `redo_lsn` in `[1, lsn]`; `commit` is a `first_lsn` in
/// `[1, lsn)`; `synced` is the LSN of an earlier frame; `part` is some of a longer record;
/// `page_images` is the layout of `page_images_valid`; 0 and the other reserved types 7..127
/// never.
pub fn payload_valid(type_byte: u8, lsn: Lsn, payload: []const u8) bool {
    assert(payload.len <= payload_bytes_max);
    assert(lsn < lsn_limit);
    const record: u8 = @backingInt(Type.record);
    const page_image: u8 = @backingInt(Type.page_image);
    const checkpoint: u8 = @backingInt(Type.checkpoint);
    const commit: u8 = @backingInt(Type.commit);
    const synced: u8 = @backingInt(Type.synced);
    const part: u8 = @backingInt(Type.part);
    const page_images: u8 = @backingInt(Type.page_images);
    return switch (type_byte) {
        0 => false,
        record => true,
        page_image => page_image_valid(payload),
        checkpoint => checkpoint_valid(lsn, payload),
        commit => commit_valid(lsn, payload),
        synced => synced_valid(lsn, payload),
        part => part_valid(payload),
        7...15 => false,
        page_images => page_images_valid(payload),
        17...127 => false,
        128...255 => true,
    };
}

fn page_image_valid(payload: []const u8) bool {
    assert(payload.len <= payload_bytes_max);
    assert(page_header.page_size_max <= payload_bytes_max);
    if (payload.len < page_id_size) return false;
    const page_len: u32 = @intCast(payload.len - page_id_size);
    return page_header.page_size_valid(page_len);
}

/// ADR-0004 section 9: `count u32` (at least 1), `page_size u32` (a valid page size), then
/// `count` entries of `page_id u32` (strictly ascending, so at least 1) and `page_size` bytes
/// that start with the page magic under a type byte legal at that id. The length is exactly
/// `8 + count * (4 + page_size)`, computed in `u64` so a hostile `count` cannot overflow.
fn page_images_valid(payload: []const u8) bool {
    assert(payload.len <= payload_bytes_max);
    assert(images_count_max <= payload_bytes_max);
    if (payload.len < images_prefix_size) return false;
    const count = get(u32, payload, 0);
    const page_size = get(u32, payload, 4);
    if (count < 1) return false;
    if (!page_header.page_size_valid(page_size)) return false;
    const entry_size: u64 = @as(u64, page_id_size) + page_size;
    if (payload.len != images_prefix_size + @as(u64, count) * entry_size) return false;
    assert(count <= images_count_max); // The exact length fits the frame, so the count does.
    var id_previous: u32 = 0; // Page 0 is never an image, so 0 also rejects a first id of 0.
    var offset: u32 = images_prefix_size;
    for (0..count) |_| {
        const id = get(u32, payload, offset);
        if (id <= id_previous) return false;
        const page = payload[offset + page_id_size ..][0..page_size];
        if (!std.mem.eql(u8, page[0..page_header.magic.len], &page_header.magic)) return false;
        const page_type = page_header.peek(page).page_type;
        if (!page_header.type_valid(@fromBackingInt(id), @backingInt(page_type))) return false;
        id_previous = id;
        offset += @intCast(entry_size);
    }
    assert(offset == payload.len);
    return true;
}

fn checkpoint_valid(lsn: Lsn, payload: []const u8) bool {
    assert(payload.len <= payload_bytes_max);
    assert(lsn >= lsn_first);
    if (payload.len != checkpoint_payload_size) return false;
    const redo_lsn = get(u64, payload, 0);
    return redo_lsn >= lsn_first and redo_lsn <= lsn;
}

fn commit_valid(lsn: Lsn, payload: []const u8) bool {
    assert(payload.len <= payload_bytes_max);
    assert(lsn >= lsn_first);
    if (payload.len != commit_payload_size) return false;
    const first_lsn = get(u64, payload, 0);
    return first_lsn >= lsn_first and first_lsn < lsn;
}

fn synced_valid(lsn: Lsn, payload: []const u8) bool {
    assert(payload.len <= payload_bytes_max);
    assert(lsn >= lsn_first);
    if (payload.len != synced_payload_size) return false;
    const durable_lsn = get(u64, payload, 0);
    return durable_lsn >= lsn_first and durable_lsn < lsn;
}

/// True for the types whose payload belongs to the consumer: `record` and 128..255. Only a record
/// of these can be in parts.
pub fn is_record(frame_type: Type) bool {
    const type_byte: u8 = @backingInt(frame_type);
    assert(@backingInt(Type.record) < 128);
    return frame_type == .record or type_byte >= 128;
}

fn part_valid(payload: []const u8) bool {
    assert(payload.len <= payload_bytes_max);
    assert(part_prefix_size <= payload_bytes_max);
    if (payload.len <= part_prefix_size) return false; // At least one byte of the record.
    if (!is_record(@fromBackingInt(payload[0]))) return false;
    const total = get(u64, payload, 1);
    const offset = get(u64, payload, 9);
    const len = payload.len - part_prefix_size;
    if (total >= lsn_limit) return false;
    if (len >= total) return false; // A record that fits one frame is no `part`.
    return offset <= total - len;
}

/// Some of the bytes of a record: `data` is what it has from `offset` on.
pub const Part = struct { record_type: Type, total: u64, offset: u64, data: []const u8 };

/// The start of the payload of a `part` frame (ADR-0003 section 6); the bytes of the record
/// follow it.
pub fn part_prefix(record_type: Type, total: u64, offset: u64) [part_prefix_size]u8 {
    assert(is_record(record_type));
    assert(offset < total);
    assert(total < lsn_limit);
    var bytes: [part_prefix_size]u8 = undefined;
    bytes[0] = @backingInt(record_type);
    put(u64, &bytes, 1, total);
    put(u64, &bytes, 9, offset);
    return bytes;
}

/// The fields of a decoded `part` frame's payload; `data` borrows from it. Precondition: the
/// payload came from a decoded `part` frame.
pub fn part_of(payload: []const u8) Part {
    assert(part_valid(payload));
    const part: Part = .{
        .record_type = @fromBackingInt(payload[0]),
        .total = get(u64, payload, 1),
        .offset = get(u64, payload, 9),
        .data = payload[part_prefix_size..],
    };
    assert(part.data.len >= 1);
    return part;
}

/// The 8-byte payload of a `synced` frame (ADR-0003 section 6): `durable_lsn`, the LSN of a frame
/// that was durable, like every one before it, when this one was written. `encode` requires it
/// to be below the LSN of the frame it goes into.
pub fn synced_payload(durable_lsn: Lsn) [synced_payload_size]u8 {
    assert(durable_lsn >= lsn_first);
    assert(durable_lsn < lsn_limit);
    var bytes: [synced_payload_size]u8 = undefined;
    put(u64, &bytes, 0, durable_lsn);
    return bytes;
}

/// The `durable_lsn` of a decoded `synced` frame's payload. Precondition: the payload came from a
/// decoded `synced` frame (exactly 8 bytes).
pub fn synced_lsn(payload: []const u8) Lsn {
    assert(payload.len == synced_payload_size);
    const durable_lsn = get(u64, payload, 0);
    assert(durable_lsn >= lsn_first);
    return durable_lsn;
}

/// The 8-byte payload of a `checkpoint` frame: `redo_lsn`, where a replay starts, which `encode`
/// requires to be at most the LSN of the frame it goes into.
pub fn checkpoint_payload(redo_lsn: Lsn) [checkpoint_payload_size]u8 {
    assert(redo_lsn >= lsn_first);
    assert(redo_lsn < lsn_limit);
    var bytes: [checkpoint_payload_size]u8 = undefined;
    put(u64, &bytes, 0, redo_lsn);
    return bytes;
}

/// The `redo_lsn` of a decoded `checkpoint` frame's payload. Precondition: the payload came from
/// a decoded `checkpoint` frame (exactly 8 bytes).
pub fn checkpoint_redo_lsn(payload: []const u8) Lsn {
    assert(payload.len == checkpoint_payload_size);
    const redo_lsn = get(u64, payload, 0);
    assert(redo_lsn >= lsn_first);
    return redo_lsn;
}

/// The 8-byte payload of a `commit` frame (ADR-0005 section 8): the group's `first_lsn`, which
/// `encode` requires to lie in `[lsn_first, lsn)` of the frame it goes into.
pub fn commit_payload(first_lsn: Lsn) [commit_payload_size]u8 {
    assert(first_lsn >= lsn_first);
    assert(first_lsn < lsn_limit);
    var bytes: [commit_payload_size]u8 = undefined;
    put(u64, &bytes, 0, first_lsn);
    return bytes;
}

/// The `first_lsn` of a decoded `commit` frame's payload. Precondition: the payload came from a
/// decoded `commit` frame (exactly 8 bytes).
pub fn commit_first_lsn(payload: []const u8) Lsn {
    assert(payload.len == commit_payload_size);
    const first_lsn = get(u64, payload, 0);
    assert(first_lsn >= lsn_first);
    return first_lsn;
}

/// Seeded CRC32C of `frame_bytes` under `lsn_expected` (ADR-0003 section 4): the LSN as eight
/// little-endian bytes, then the frame with the stored crc field read as zero. Preconditions:
/// `frame_bytes` is exactly one frame (its `len` field matches the slice) and `lsn_expected`
/// is a legal LSN.
pub fn checksum(frame_bytes: []const u8, lsn_expected: Lsn) u32 {
    assert(frame_bytes.len >= frame_header_size);
    assert(frame_bytes.len <= frame_bytes_max);
    assert(frame_bytes.len == frame_header_size + get(u32, frame_bytes, offset_len));
    assert(lsn_expected >= lsn_first);
    assert(lsn_expected < lsn_limit);
    var seed: [8]u8 = undefined;
    put(u64, &seed, 0, lsn_expected);
    var hasher = codec.crc32c.Hasher.init();
    hasher.update(&seed);
    hasher.update(frame_bytes[offset_len..offset_crc]);
    hasher.update(&.{ 0, 0, 0, 0 }); // the crc field, as zero
    hasher.update(frame_bytes[offset_lsn..]); // lsn, type, payload
    return hasher.final();
}

/// Writes one frame at the start of `out` and returns the bytes used (`17 + payload.len`);
/// nothing past them is touched. Preconditions: `lsn` in `[lsn_first, lsn_limit)`; the payload
/// is legal for `frame_type` (section 6) and at most `payload_bytes_max`; `out` is large enough
/// and does not overlap `payload`.
pub fn encode(out: []u8, lsn: Lsn, frame_type: Type, payload: []const u8) u32 {
    assert(payload.len <= payload_bytes_max);
    assert(out.len >= frame_header_size + payload.len);
    @memcpy(out[frame_header_size..][0..payload.len], payload);
    return seal(out, lsn, frame_type, @intCast(payload.len));
}

/// `encode` for a payload already in place at `out[frame_header_size..][0..payload_len]` (a
/// writer that gathers its parts straight into the frame buffer): writes the header and the
/// checksum around it and returns the bytes used. Same preconditions as `encode`.
pub fn seal(out: []u8, lsn: Lsn, frame_type: Type, payload_len: u32) u32 {
    assert(payload_len <= payload_bytes_max);
    assert(lsn >= lsn_first);
    assert(lsn < lsn_limit);
    const total: u32 = frame_header_size + payload_len;
    assert(out.len >= total);
    assert(payload_valid(@backingInt(frame_type), lsn, out[frame_header_size..total]));
    put(u32, out, offset_len, payload_len);
    put(u32, out, offset_crc, 0);
    put(u64, out, offset_lsn, lsn);
    out[offset_type] = @backingInt(frame_type);
    const sum = checksum(out[0..total], lsn);
    put(u32, out, offset_crc, sum);
    assert(get(u32, out, offset_crc) == sum);
    return total;
}

/// Steps 1 to 4 of ADR-0003 section 7: header present, `len` in range, whole frame present,
/// checksum matches. Returns the frame's total byte count. Precondition: `image.len` is at most
/// `frame_bytes_max` and `lsn_expected` is a legal LSN.
fn locate(image: []const u8, lsn_expected: Lsn) DecodeError!u32 {
    assert(image.len <= frame_bytes_max);
    assert(lsn_expected >= lsn_first);
    assert(lsn_expected < lsn_limit);
    if (image.len < frame_header_size) return error.TornWrite;
    const len = get(u32, image, offset_len);
    if (len > payload_bytes_max) return error.Corrupted; // Before any read sized by `len`.
    const total: u32 = frame_header_size + len;
    assert(total <= frame_bytes_max);
    if (image.len < total) return error.TornWrite;
    const stored = get(u32, image, offset_crc);
    if (stored != checksum(image[0..total], lsn_expected)) return error.ChecksumMismatch;
    return total;
}

/// Validates the frame at the start of `image` as the frame at `lsn_expected`, in ADR-0003
/// section 7 order: short header, over-long `len`, short frame (`TornWrite`/`Corrupted`),
/// checksum (`ChecksumMismatch`), stored LSN, then the type and payload rules (`Corrupted`).
/// Consumes exactly `17 + len` bytes; later bytes of `image` are ignored. Never mutates `image`.
/// Preconditions: `image.len <= frame_bytes_max`; `lsn_expected` in `[lsn_first, lsn_limit)`.
/// A segment header is disk data, so a reader range-checks its first LSN (typed `Corrupted`)
/// before deriving `lsn_expected` from it; this function asserts the range, it does not return.
pub fn decode(image: []const u8, lsn_expected: Lsn) DecodeError!Frame {
    assert(image.len <= frame_bytes_max);
    assert(lsn_expected >= lsn_first);
    const total = try locate(image, lsn_expected);
    assert(total >= frame_header_size);
    if (get(u64, image, offset_lsn) != lsn_expected) return error.Corrupted;
    const payload = image[frame_header_size..total];
    const type_byte = image[offset_type];
    if (!payload_valid(type_byte, lsn_expected, payload)) return error.Corrupted;
    return .{ .lsn = lsn_expected, .frame_type = @fromBackingInt(type_byte), .payload = payload };
}

/// True iff steps 1 to 4 of `decode` pass: the bytes are exactly what some writer wrote at this
/// position. An intact frame that `decode` rejects is never a crash artifact (ADR-0003 section
/// 7). Same preconditions as `decode`.
pub fn intact(image: []const u8, lsn_expected: Lsn) bool {
    assert(image.len <= frame_bytes_max);
    assert(lsn_expected >= lsn_first);
    if (locate(image, lsn_expected)) |total| {
        assert(total <= image.len);
        return true;
    } else |err| switch (err) {
        error.TornWrite, error.ChecksumMismatch, error.Corrupted => return false,
    }
}

/// True when the frame at the start of `image`, which is not intact, was a `commit` or
/// `checkpoint` frame at `lsn_expected` before it was damaged: at least two of its length, LSN
/// and type still say so. Bytes that a power cut left in the place of another frame do not.
pub fn was_commit_point(image: []const u8, lsn_expected: Lsn) bool {
    assert(image.len <= frame_bytes_max);
    assert(lsn_expected >= lsn_first);
    if (image.len < commit_point_size) return false;
    var votes: u32 = 0;
    if (get(u32, image, offset_len) == commit_payload_size) votes += 1;
    if (get(u64, image, offset_lsn) == lsn_expected) votes += 1;
    const frame_type: Type = @fromBackingInt(image[offset_type]);
    if (frame_type == .commit or frame_type == .checkpoint) votes += 1;
    return votes >= 2;
}

test {
    _ = @import("frame_test.zig"); // Contract tests live in their own files (800-line limit).
    _ = @import("frame_images_test.zig");
    _ = @import("frame_commit_test.zig");
    _ = @import("frame_synced_test.zig");
    _ = @import("frame_part_test.zig");
}
