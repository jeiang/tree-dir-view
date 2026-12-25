//! Every limit and threshold.
const std = @import("std");
const assert = std.debug.assert;

/// Folders and large files in one tree. Address space is reserved for all of
/// them and memory is used only for those a disk has.
pub const nodes_max = 1 << 23;
pub const names_bytes_max = 1 << 28;
/// How deep a folder may be. Longer chains only come from a folder that moved
/// while it was being scanned.
pub const depth_max = 2048;

/// More than any folder is short of.
pub const entries_missing_max = 1 << 30;

/// What is shown one by one. Smaller files and folders are counted in the
/// folder that holds them, and listed when that folder is opened.
pub const detail_bytes_min = 1 << 20;

pub const volumes_max = 16;
pub const mounts_max = 128;
pub const firmlinks_max = 64;
/// APFS allows 255 UTF-16 units, which are up to three bytes each in UTF-8.
pub const name_bytes_max = 3 * 255;
pub const path_bytes_max = 4096;

/// More threads than this wait for each other in the kernel: on an M3 Pro a
/// volume swept by eight took longer than by four, at three times the CPU.
pub const sweep_workers = 4;
/// Listing folders waits for the disk instead, so more threads do help.
pub const recount_workers = 8;
pub const worker_stack_bytes = 1 << 20;
/// Objects asked for in one searchfs call. A thread that gives half its work
/// away throws away at most this many.
pub const sweep_matches_max = 2048;
pub const sweep_buffer_bytes = 1 << 20;
pub const listing_buffer_bytes = 1 << 18;

/// Seconds between looks at a scan at work.
pub const refresh_s = 0.25;

/// Entries shown of one folder, and the bytes of their names.
pub const contents_max = 1 << 17;
pub const contents_names_max = 1 << 23;
/// Suggestions smaller than this are left out.
pub const suggestion_bytes_min = 10_000_000;

/// Things deleted at once, and the bytes of their paths.
pub const targets_max = 1 << 12;
pub const target_paths_max = 1 << 24;
/// Things handed to Finder at once: they share a command line of a megabyte.
pub const finder_max = 200;

/// A volume with less left than this is not worth another thread.
pub const sweep_items_split_min = 4 * sweep_matches_max;

/// Folders with less than this directly inside are not asked which of their
/// files are clones. On a disk with 40 GB of clones they held 3% of it.
pub const clones_folder_bytes_min = 1 << 16;
/// A volume whose fullest folders, this many, turn out to hold clones for less
/// than one part in `clones_part_min` of their bytes is not asked further.
pub const clones_folders_sample = 1000;
pub const clones_part_min = 256;

comptime {
    assert(nodes_max < std.math.maxInt(u32));
    assert(names_bytes_max < std.math.maxInt(u32));
    assert(clones_folder_bytes_min < detail_bytes_min);
    // Both phases divide the same memory among their threads.
    assert(sweep_workers * sweep_buffer_bytes >= recount_workers * listing_buffer_bytes);
    assert(finder_max * path_bytes_max < 1 << 20);
    // The longest record: a full name and its attributes.
    assert(name_bytes_max + 256 < listing_buffer_bytes);
}
