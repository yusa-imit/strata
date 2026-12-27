//! strata.store — pages that change in transactions, with any number of readers beside one writer.
//!
//! For a consumer with data structures of its own, such as the B+Trees and other indexes of an SQL
//! database: it asks for pages by their id and changes them in transactions, and need not know of
//! logs, versions or crashes. A reader sees one commit from beginning to end and never waits; a
//! transaction that is rolled back has never happened; a commit is there after a power cut. On the
//! disk a closed store is one file. See ADR-0006.

pub const store = @import("store/store.zig");
pub const Store = store.Store;
pub const Snapshot = store.Snapshot;
pub const Counts = store.Counts;
pub const View = store.View;
pub const Options = store.Options;
pub const Error = store.Error;
pub const transaction = @import("store/transaction.zig");
pub const Transaction = transaction.Transaction;
pub const Edit = transaction.Edit;

pub const Note = store.Note;

pub const page_header_size = store.page_header_size;
pub const page_id_first = store.page_id_first;
pub const page_type_min = store.page_type_min;

test {
    _ = @import("store/changes.zig");
    _ = @import("store/delta.zig");
    _ = @import("store/errors.zig");
    _ = @import("store/frames.zig");
    _ = @import("store/meta.zig");
    _ = @import("store/shard.zig");
    _ = @import("store/snapshots.zig");
    _ = @import("store/stream.zig");
    _ = @import("store/versions.zig");
    _ = store;
    _ = transaction;
}
