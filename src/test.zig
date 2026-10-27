//! `zig build test`. The BZZ vector is ours (encoded with DjVuLibre's `bzz -e`); the book tests run when
//! FOLIO_BOOK names the Antonin "Размышления" DjVu (260 pages), and check against values from `ddjvu`.
const std = @import("std");
const djvu = @import("djvu.zig");
const testing = std.testing;

fn chunk(out: *std.ArrayList(u8), name: *const [4]u8, data: []const u8) !void {
    try out.appendSlice(testing.allocator, name);
    var size: [4]u8 = undefined;
    std.mem.writeInt(u32, &size, @intCast(data.len), .big);
    try out.appendSlice(testing.allocator, &size);
    try out.appendSlice(testing.allocator, data);
    if (data.len % 2 != 0) try out.append(testing.allocator, 0);
}

fn singlePage(info: ?[]const u8) ![]u8 {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    try body.appendSlice(testing.allocator, "DJVU");
    if (info) |data| try chunk(&body, "INFO", data);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(testing.allocator);
    try out.appendSlice(testing.allocator, "AT&T");
    try chunk(&out, "FORM", body.items);
    return out.toOwnedSlice(testing.allocator);
}

test "IFF rejects a truncated chunk instead of decoding its partial payload" {
    var it = djvu.ChunkIter{ .buf = "INFO\x00\x00\x00\x0a\x00\x64\x00\x64" };
    try testing.expectEqual(null, it.next());
}

test "document rejects missing, incomplete, and zero-sized INFO" {
    const invalid = [_]?[]const u8{ null, "\x00\x64", "\x00\x00\x00\x64\x18\x00\x2c\x01\x16\x01", "\x00\x64\x00\x00\x18\x00\x2c\x01\x16\x01" };
    for (invalid) |info| {
        const bytes = try singlePage(info);
        defer testing.allocator.free(bytes);
        const result = djvu.Document.open(testing.allocator, bytes);
        if (result) |doc| {
            doc.deinit();
            return error.TestExpectedError;
        } else |err| try testing.expectEqual(error.Corrupt, err);
    }
}

test "version-zero DIRM checks the uncompressed component sizes" {
    // Two entries need 14 bytes of offsets and sizes, not just 8 bytes of offsets.
    const bytes = "AT&TFORM\x00\x00\x00\x18DJVMDIRM\x00\x00\x00\x0b\x80\x00\x02\x00\x00\x00\x00\x00\x00\x00\x00\x00";
    try testing.expectError(error.Corrupt, djvu.Document.open(testing.allocator, bytes));
}

fn bzzAllocationFailure(a: std.mem.Allocator) !void {
    const out = try djvu.bzz(a, @embedFile("meditations.bzz"));
    defer a.free(out);
}

test "BZZ allocation failures do not double-free its work buffers" {
    try testing.checkAllAllocationFailures(testing.allocator, bzzAllocationFailure, .{});
}

test "mask reduction counts overlapping JB2 ink only once" {
    var ink = [_]u8{1};
    const shapes = [_]djvu.Bitmap{.{ .w = 1, .h = 1, .data = &ink }};
    const blits = [_]djvu.Blit{ .{ .left = 0, .bottom = 0, .shapeno = 0 }, .{ .left = 0, .bottom = 0, .shapeno = 0 } };
    const page = djvu.Page{
        .arena = undefined,
        .info = .{ .form = undefined, .width = 2, .height = 1 },
        .mask = .{ .width = 2, .height = 1, .shapes = @constCast(&shapes), .blits = @constCast(&blits) },
    };
    var out: [1]u8 = undefined;
    try djvu.render(testing.allocator, &page, 1, 1, 1, &out);
    try testing.expectEqual(128, out[0]);
}

test "mask reduction keeps solid ink below one pixel at extreme zoom out" {
    var ink: [512 * 512]u8 = @splat(1);
    const shapes = [_]djvu.Bitmap{.{ .w = 512, .h = 512, .data = &ink }};
    const blits = [_]djvu.Blit{.{ .left = 0, .bottom = 0, .shapeno = 0 }};
    const page = djvu.Page{
        .arena = undefined,
        .info = .{ .form = undefined, .width = 512, .height = 512 },
        .mask = .{ .width = 512, .height = 512, .shapes = @constCast(&shapes), .blits = @constCast(&blits) },
    };
    var out: [1]u8 = undefined;
    try djvu.render(testing.allocator, &page, 1, 1, 1, &out);
    try testing.expectEqual(0, out[0]);
}

test "palette reduction averages the colors of all covered source pixels" {
    var ink = [_]u8{1};
    const shapes = [_]djvu.Bitmap{.{ .w = 1, .h = 1, .data = &ink }};
    const blits = [_]djvu.Blit{ .{ .left = 0, .bottom = 0, .shapeno = 0 }, .{ .left = 1, .bottom = 0, .shapeno = 0 } };
    var colors = [_][3]u8{ .{ 255, 0, 0 }, .{ 0, 0, 255 } };
    var indices = [_]u16{ 0, 1 };
    const page = djvu.Page{
        .arena = undefined,
        .info = .{ .form = undefined, .width = 2, .height = 1 },
        .mask = .{ .width = 2, .height = 1, .shapes = @constCast(&shapes), .blits = @constCast(&blits) },
        .palette = .{ .colors = &colors, .indices = &indices },
    };
    var out: [3]u8 = undefined;
    try djvu.render(testing.allocator, &page, 1, 1, 3, &out);
    try testing.expectEqualSlices(u8, &.{ 128, 0, 128 }, &out);
}

test "BZZ decodes DjVuLibre's encoder output" {
    const out = try djvu.bzz(testing.allocator, @embedFile("meditations.bzz"));
    defer testing.allocator.free(out);
    try testing.expectEqualStrings(@embedFile("meditations.txt"), out);
}

const Book = struct {
    bytes: []u8,
    doc: *djvu.Document,

    fn open() !Book {
        const path = testing.environ.getPosix("FOLIO_BOOK") orelse return error.SkipZigTest;
        const bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, testing.allocator, .limited(1 << 30));
        errdefer testing.allocator.free(bytes);
        return .{ .bytes = bytes, .doc = try djvu.Document.open(testing.allocator, bytes) };
    }

    fn close(b: Book) void {
        b.doc.deinit();
        testing.allocator.free(b.bytes);
    }
};

test "book: directory, outline, page sizes" {
    const b = try Book.open();
    defer b.close();
    const doc = b.doc;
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
    const b = try Book.open();
    defer b.close();
    const doc = b.doc;
    try testing.expectEqual(208969, try maskPixels(doc, 1)); // shapes of its own
    try testing.expectEqual(1361814, try maskPixels(doc, 2)); // shapes from the shared Djbz
}

test "book: IW44 colour background matches ddjvu -mode=background" {
    const b = try Book.open();
    defer b.close();
    const doc = b.doc;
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
    const b = try Book.open();
    defer b.close();
    const doc = b.doc;
    for (0..doc.pages.len) |i| {
        var page = try djvu.decodePage(testing.allocator, doc, i, null);
        page.deinit();
    }
}

test "scanline composite matches a full raster for clipping, overlaps, and all reductions" {
    var first = [_]u8{ 0, 1, 0, 1, 0, 0, 1, 1, 0, 1, 1, 0, 0 };
    var second = [_]u8{ 0, 1, 1, 0, 0, 1, 0, 1, 0, 1, 0, 1, 0 };
    const shapes = [_]djvu.Bitmap{
        .{ .w = 3, .h = 3, .border = 1, .data = &first },
        .{ .w = 3, .h = 3, .border = 1, .data = &second },
    };
    const blits = [_]djvu.Blit{
        .{ .left = -1, .bottom = -1, .shapeno = 0 },
        .{ .left = 3, .bottom = 3, .shapeno = 1 },
        .{ .left = 3, .bottom = 2, .shapeno = 0 },
        .{ .left = 8, .bottom = 6, .shapeno = 1 },
        .{ .left = -5, .bottom = 2, .shapeno = 0 },
        .{ .left = 0, .bottom = 0, .shapeno = 99 },
    };
    var colors = [_][3]u8{ .{ 255, 0, 0 }, .{ 0, 255, 0 }, .{ 0, 0, 255 } };
    var indices = [_]u16{ 0, 1, 2, 1, 0, 0 };
    for ([_]bool{ false, true }) |color| {
        const page = djvu.Page{
            .arena = undefined,
            .info = .{ .form = undefined, .width = 9, .height = 7 },
            .mask = .{ .width = 9, .height = 7, .shapes = @constCast(&shapes), .blits = @constCast(&blits) },
            .palette = if (color) .{ .colors = &colors, .indices = &indices } else null,
        };
        // Independent, deliberately simple full-resolution reference, top-down.
        var reference: [7][9][3]u8 = undefined;
        for (&reference) |*row| for (row) |*pixel| {
            pixel.* = .{ 255, 255, 255 };
        };
        for (blits, 0..) |b, bi| {
            if (b.shapeno >= shapes.len) continue;
            const shape = shapes[b.shapeno];
            for (0..shape.h) |sy| for (0..shape.w) |sx| {
                if (shape.data[shape.border + sy * shape.stride() + sx] == 0) continue;
                const x = b.left + @as(i32, @intCast(sx));
                const y = b.bottom + @as(i32, @intCast(sy));
                if (x >= 0 and x < 9 and y >= 0 and y < 7)
                    reference[@intCast(6 - y)][@intCast(x)] = if (color) colors[indices[bi]] else .{ 0, 0, 0 };
            };
        }
        const px: u32 = if (color) 3 else 1;
        for (1..10) |width| for (1..8) |height| {
            var out: [9 * 7 * 3]u8 = undefined;
            try djvu.render(testing.allocator, &page, @intCast(width), @intCast(height), px, &out);
            for (0..height) |oy| for (0..width) |ox| {
                var sum: [3]u32 = .{ 0, 0, 0 };
                var area: u32 = 0;
                for (reference, 0..) |row, y| for (row, 0..) |pixel, x| {
                    if (x * width / 9 != ox or y * height / 7 != oy) continue;
                    area += 1;
                    for (0..px) |k| sum[k] += pixel[k];
                };
                for (0..px) |k| try testing.expectEqual((sum[k] + area / 2) / area, out[(oy * width + ox) * px + k]);
            };
        };
    }
}

test "valid legacy INFO and corrupt trailing page chunks" {
    const bytes = try singlePage("\x00\x64\x00\xc8\x18");
    defer testing.allocator.free(bytes);
    const doc = try djvu.Document.open(testing.allocator, bytes);
    defer doc.deinit();
    try testing.expectEqual(100, doc.pages[0].width);
    try testing.expectEqual(200, doc.pages[0].height);
    try testing.expectEqual(300, doc.pages[0].dpi);

    var corrupt: std.ArrayList(u8) = .empty;
    defer corrupt.deinit(testing.allocator);
    try corrupt.appendSlice(testing.allocator, bytes);
    try corrupt.appendSlice(testing.allocator, "Sjbz\x00\x00\x00\x08\x00\x00");
    std.mem.writeInt(u32, corrupt.items[8..12], @intCast(corrupt.items.len - 12), .big);
    try testing.expectError(error.Corrupt, djvu.Document.open(testing.allocator, corrupt.items));
}
