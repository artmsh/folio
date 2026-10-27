//! `zig build test`. The BZZ vector is ours (encoded with DjVuLibre's `bzz -e`); the book tests run when
//! FOLIO_BOOK names the Antonin "Размышления" DjVu (260 pages), and check against values from `ddjvu`.
const std = @import("std");
const djvu = @import("djvu.zig");
const testing = std.testing;

test "BZZ decodes DjVuLibre's encoder output" {
    const out = try djvu.bzz(testing.allocator, @embedFile("meditations.bzz"));
    defer testing.allocator.free(out);
    try testing.expectEqualStrings(@embedFile("meditations.txt"), out);
}

fn book() !?[]u8 {
    const path = testing.environ.getPosix("FOLIO_BOOK") orelse return null;
    return try std.Io.Dir.cwd().readFileAlloc(testing.io, path, testing.allocator, .limited(1 << 30));
}

test "book: directory, outline, page sizes" {
    const bytes = try book() orelse return error.SkipZigTest;
    defer testing.allocator.free(bytes);
    const doc = try djvu.Document.open(testing.allocator, bytes);
    defer doc.deinit();
    try testing.expectEqual(261, doc.components.len);
    try testing.expectEqual(260, doc.pages.len);
    try testing.expectEqual(56, doc.bookmarks.len);
    try testing.expectEqualStrings("dict0257.iff", doc.components[0].id);
    try testing.expectEqualStrings("p0001.djvu", doc.components[1].id);
    try testing.expectEqual(4000, doc.pages[0].width);
    try testing.expectEqual(5100, doc.pages[0].height);
    try testing.expectEqual(600, doc.pages[0].dpi);
    try testing.expectEqual(6337, doc.pages[259].width);
}

fn maskPixels(doc: *djvu.Document, index: usize) !usize {
    var page = try djvu.decodePage(testing.allocator, doc, index, null);
    defer page.deinit();
    const m = try djvu.renderMask(testing.allocator, &page);
    defer testing.allocator.free(m);
    var n: usize = 0;
    for (m) |v| n += v;
    return n;
}

test "book: JB2 masks match ddjvu -mode=mask" {
    const bytes = try book() orelse return error.SkipZigTest;
    defer testing.allocator.free(bytes);
    const doc = try djvu.Document.open(testing.allocator, bytes);
    defer doc.deinit();
    try testing.expectEqual(208969, try maskPixels(doc, 1)); // shapes of its own
    try testing.expectEqual(1361814, try maskPixels(doc, 2)); // shapes from the shared Djbz
}

test "book: IW44 colour background matches ddjvu -mode=background" {
    const bytes = try book() orelse return error.SkipZigTest;
    defer testing.allocator.free(bytes);
    const doc = try djvu.Document.open(testing.allocator, bytes);
    defer doc.deinit();
    var page = try djvu.decodePage(testing.allocator, doc, 0, null);
    defer page.deinit();
    const bg = page.bg.?;
    try testing.expect(!bg.gray);
    try testing.expectEqual(1334, bg.w);
    try testing.expectEqual(1700, bg.h);
    var sum: u64 = 0;
    for (bg.data) |v| sum += v;
    try testing.expectEqual(1536587991, sum);
}

test "book: every page decodes" {
    const bytes = try book() orelse return error.SkipZigTest;
    defer testing.allocator.free(bytes);
    const doc = try djvu.Document.open(testing.allocator, bytes);
    defer doc.deinit();
    for (0..doc.pages.len) |i| {
        var page = try djvu.decodePage(testing.allocator, doc, i, null);
        page.deinit();
    }
}
