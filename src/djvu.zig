//! DjVu decoding, ported from DjVuLibre 3.5.30 (ZPCodec, BSByteStream, JB2Image, IW44Image, DjVmDir,
//! DjVuPalette, DjVuInfo). Container: IFF85 with the "AT&T" prefix, bundled DJVM or single-page DJVU.
//! Bitmaps and pixmaps are stored the DjVu way, row 0 at the bottom; `render` flips to top-down.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{ Corrupt, Unsupported, OutOfMemory };

// ------------------------------------------------------------------------------------------- ZP coder

/// The ZP binary adaptive arithmetic decoder, DjVu-compatible table.
pub const Zp = struct {
    src: []const u8,
    pos: usize = 0,
    a: u32 = 0,
    code: u32 = 0,
    fence: u32 = 0,
    buffer: u32 = 0,
    scount: u32 = 0,

    pub fn init(src: []const u8) Zp {
        var z = Zp{ .src = src };
        z.code = @as(u32, z.byte()) << 8;
        z.code |= z.byte();
        z.preload();
        z.fence = if (z.code >= 0x8000) 0x7fff else z.code;
        return z;
    }

    inline fn byte(z: *Zp) u8 {
        if (z.pos < z.src.len) {
            z.pos += 1;
            return z.src[z.pos - 1];
        }
        return 0xff; // past the end; DjVuLibre throws after 25 such bytes, we keep going
    }

    fn preload(z: *Zp) void {
        while (z.scount <= 24) {
            z.buffer = (z.buffer << 8) | z.byte();
            z.scount += 8;
        }
    }

    /// Leading one bits of the low 16 bits.
    inline fn ffz(x: u32) u5 {
        return @intCast(@clz(~@as(u16, @truncate(x))));
    }

    pub inline fn decode(z: *Zp, ctx: *u8) u1 {
        const t = &zp_table[ctx.*];
        const zz = z.a + t[0];
        if (zz <= z.fence) {
            z.a = zz;
            return @truncate(ctx.*);
        }
        return z.decodeSub(ctx, zz);
    }

    fn decodeSub(z: *Zp, ctx: *u8, z_in: u32) u1 {
        const bit: u1 = @truncate(ctx.*);
        var zz = z_in;
        const d = 0x6000 + ((zz + z.a) >> 2);
        if (zz > d) zz = d;
        if (zz > z.code) {
            zz = 0x10000 - zz;
            z.a += zz;
            z.code += zz;
            ctx.* = @intCast(zp_table[ctx.*][3]);
            z.renormLps();
            return bit ^ 1;
        }
        if (z.a >= zp_table[ctx.*][1]) ctx.* = @intCast(zp_table[ctx.*][2]);
        z.renormMps(zz);
        return bit;
    }

    inline fn renormLps(z: *Zp) void {
        const shift = ffz(z.a);
        z.scount -= shift;
        z.a = (z.a << shift) & 0xffff;
        const mask = (@as(u32, 1) << shift) - 1;
        z.code = ((z.code << shift) & 0xffff) | ((z.buffer >> @intCast(z.scount)) & mask);
        if (z.scount < 16) z.preload();
        z.fence = if (z.code >= 0x8000) 0x7fff else z.code;
    }

    inline fn renormMps(z: *Zp, zz: u32) void {
        z.scount -= 1;
        z.a = (zz << 1) & 0xffff;
        z.code = ((z.code << 1) & 0xffff) | ((z.buffer >> @intCast(z.scount)) & 1);
        if (z.scount < 16) z.preload();
        z.fence = if (z.code >= 0x8000) 0x7fff else z.code;
    }

    fn decodeSimple(z: *Zp, mps: u1, zz_in: u32) u1 {
        var zz = zz_in;
        if (zz > z.code) {
            zz = 0x10000 - zz;
            z.a += zz;
            z.code += zz;
            z.renormLps();
            return mps ^ 1;
        }
        z.renormMps(zz);
        return mps;
    }

    /// Pass-through bit, probability one half.
    pub fn decodeRaw(z: *Zp) u1 {
        return z.decodeSimple(0, 0x8000 + (z.a >> 1));
    }

    /// IW44's pass-through bit, probability about 3/8.
    pub fn decodeIw(z: *Zp) u1 {
        return z.decodeSimple(0, 0x8000 + ((z.a + z.a + z.a) >> 3));
    }
};

// ------------------------------------------------------------------------------------------------ BZZ

/// Decode a whole BZZ stream (ZP-coded Burrows-Wheeler blocks with a quasi-MTF).
pub fn bzz(gpa: Allocator, src: []const u8) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var zp = Zp.init(src);
    var ctx = @as([300]u8, @splat(0));
    var data: []u8 = &.{};
    defer gpa.free(data);
    var posn: []u32 = &.{};
    defer gpa.free(posn);
    while (true) {
        // block size: 24 raw bits
        var n: u32 = 1;
        while (n < (1 << 24)) n = (n << 1) | zp.decodeRaw();
        const size = n - (1 << 24);
        if (size == 0) break;
        if (size > 4096 * 1024) return error.Corrupt;
        if (data.len < size) {
            gpa.free(data);
            data = try gpa.alloc(u8, size);
            gpa.free(posn);
            posn = try gpa.alloc(u32, size);
        }
        var fshift: u5 = 0;
        if (zp.decodeRaw() == 1) {
            fshift += 1;
            if (zp.decodeRaw() == 1) fshift += 1;
        }
        var mtf: [256]u8 = undefined;
        for (&mtf, 0..) |*m, i| m.* = @intCast(i);
        var freq = @as([4]u32, @splat(0));
        var fadd: u32 = 4;
        var mtfno: u32 = 3;
        var markerpos: ?u32 = null;
        var i: u32 = 0;
        while (i < size) : (i += 1) {
            const ctxid: usize = @min(2, mtfno);
            found: {
                if (zp.decode(&ctx[ctxid]) == 1) {
                    mtfno = 0;
                    break :found;
                }
                if (zp.decode(&ctx[3 + ctxid]) == 1) {
                    mtfno = 1;
                    break :found;
                }
                var cx: usize = 6;
                var k: u4 = 1;
                while (k <= 7) : (k += 1) {
                    if (zp.decode(&ctx[cx]) == 1) {
                        var v: u32 = 1;
                        const m = @as(u32, 1) << k;
                        while (v < m) v = (v << 1) | zp.decode(&ctx[cx + v]);
                        mtfno = m + (v - m);
                        break :found;
                    }
                    cx += @as(usize, 1) << k;
                }
                mtfno = 256;
                data[i] = 0;
                markerpos = i;
                continue;
            }
            data[i] = mtf[mtfno];
            fadd = fadd + (fadd >> fshift);
            if (fadd > 0x10000000) {
                fadd >>= 24;
                for (&freq) |*f| f.* >>= 24;
            }
            var fc = fadd;
            if (mtfno < 4) fc += freq[mtfno];
            var k: u32 = mtfno;
            while (k >= 4) : (k -= 1) mtf[k] = mtf[k - 1];
            while (k > 0 and fc >= freq[k - 1]) : (k -= 1) {
                mtf[k] = mtf[k - 1];
                freq[k] = freq[k - 1];
            }
            mtf[k] = data[i];
            freq[k] = fc;
        }
        const mp = markerpos orelse return error.Corrupt;
        if (mp < 1 or mp >= size) return error.Corrupt;
        var count = @as([256]u32, @splat(0));
        for (0..size) |j| {
            if (j == mp) {
                posn[j] = 0;
                continue;
            }
            const c = data[j];
            posn[j] = (@as(u32, c) << 24) | (count[c] & 0xffffff);
            count[c] += 1;
        }
        var last: u32 = 1;
        for (&count) |*c| {
            const tmp = c.*;
            c.* = last;
            last += tmp;
        }
        const base = out.items.len;
        try out.resize(gpa, base + size - 1);
        const dst = out.items[base..];
        var j: u32 = 0;
        last = size - 1;
        while (last > 0) {
            const p = posn[j];
            const c: u8 = @intCast(p >> 24);
            last -= 1;
            dst[last] = c;
            j = count[c] + (p & 0xffffff);
            if (j >= size) return error.Corrupt;
        }
        if (j != mp) return error.Corrupt;
    }
    return out.toOwnedSlice(gpa);
}

// ------------------------------------------------------------------------------------------------ IFF

pub const Chunk = struct {
    id: [4]u8,
    data: []const u8,

    pub fn is(c: Chunk, id: *const [4]u8) bool {
        return std.mem.eql(u8, &c.id, id);
    }
    /// For FORM chunks: the form type and the chunks inside.
    pub fn formType(c: Chunk) [4]u8 {
        return if (c.data.len >= 4) c.data[0..4].* else "????".*;
    }
    pub fn children(c: Chunk) ChunkIter {
        return .{ .buf = if (c.data.len >= 4) c.data[4..] else &.{} };
    }
};

pub const ChunkIter = struct {
    buf: []const u8,
    pos: usize = 0,
    corrupt: bool = false,

    pub fn next(it: *ChunkIter) ?Chunk {
        if (it.pos >= it.buf.len) return null;
        if (it.buf.len - it.pos < 8) {
            it.corrupt = true;
            return null;
        }
        const id = it.buf[it.pos..][0..4].*;
        const size = std.mem.readInt(u32, it.buf[it.pos + 4 ..][0..4], .big);
        const start = it.pos + 8;
        if (size > it.buf.len - start) {
            it.corrupt = true;
            return null;
        }
        const end = start + size;
        it.pos = start + size + (size & 1);
        return .{ .id = id, .data = it.buf[start..end] };
    }
};

fn chunkAt(bytes: []const u8, off: usize) ?Chunk {
    var it = ChunkIter{ .buf = bytes, .pos = off };
    return it.next();
}

// ------------------------------------------------------------------------------------------- Document

pub const Component = struct {
    id: []const u8,
    flags: u8,
    form: ?Chunk,

    pub fn kind(c: Component) u8 {
        return c.flags & 0x3f; // 0 include, 1 page, 2 thumbnails, 3 shared annotations
    }
};

pub const PageInfo = struct {
    form: Chunk,
    width: u32 = 0,
    height: u32 = 0,
    dpi: u32 = 300,
    version: u32 = 24,
};

pub const Bookmark = struct { title: []const u8, url: []const u8, depth: u32 };

pub const Document = struct {
    arena_state: std.heap.ArenaAllocator,
    components: []Component = &.{},
    pages: []PageInfo = &.{},
    bookmarks: []Bookmark = &.{},
    dict_lock: std.c.pthread_mutex_t = .{},
    dicts: []?*Dict = &.{}, // per component, shared JB2 dictionaries decoded on first use

    pub fn deinit(d: *Document) void {
        var arena = d.arena_state; // `d` lives in the arena
        arena.deinit();
    }

    pub fn open(gpa: Allocator, bytes: []const u8) Error!*Document {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        errdefer arena_state.deinit();
        const arena = arena_state.allocator();
        const d = try arena.create(Document);
        d.* = .{ .arena_state = undefined };
        const body = if (bytes.len >= 4 and std.mem.eql(u8, bytes[0..4], "AT&T")) bytes[4..] else bytes;
        const top = chunkAt(body, 0) orelse return error.Corrupt;
        if (!top.is("FORM")) return error.Corrupt;
        const ft = top.formType();
        var pages: std.ArrayList(PageInfo) = .empty;
        if (std.mem.eql(u8, &ft, "DJVU")) {
            try pages.append(arena, try pageInfo(top));
        } else if (std.mem.eql(u8, &ft, "DJVM")) {
            var it = top.children();
            var dirm: ?Chunk = null;
            var navm: ?Chunk = null;
            while (it.next()) |c| {
                if (c.is("DIRM")) dirm = c;
                if (c.is("NAVM")) navm = c;
            }
            if (it.corrupt) return error.Corrupt;
            d.components = try decodeDirm(arena, bytes, dirm orelse return error.Corrupt);
            for (d.components) |c| {
                if (c.kind() == 1) try pages.append(arena, try pageInfo(c.form orelse return error.Unsupported));
            }
            if (navm) |n| d.bookmarks = decodeNavm(arena, n.data) catch &.{};
        } else return error.Unsupported;
        if (pages.items.len == 0) return error.Corrupt;
        d.pages = pages.items;
        d.dicts = try arena.alloc(?*Dict, d.components.len);
        @memset(d.dicts, null);
        d.arena_state = arena_state;
        return d;
    }

    pub fn findComponent(d: *const Document, id: []const u8) ?usize {
        for (d.components, 0..) |c, i| if (std.mem.eql(u8, c.id, id)) return i;
        return null;
    }

    /// The shared shape dictionary in component `index` (a FORM:DJVI with a Djbz), decoded once;
    /// null if the component has none.
    pub fn dict(d: *Document, index: usize) Error!?*Dict {
        _ = std.c.pthread_mutex_lock(&d.dict_lock);
        defer _ = std.c.pthread_mutex_unlock(&d.dict_lock);
        return d.dictLocked(index, 0);
    }

    fn dictLocked(d: *Document, index: usize, depth: u32) Error!?*Dict {
        if (d.dicts[index]) |x| return x;
        if (depth > 8) return error.Corrupt; // an INCL cycle
        const form = d.components[index].form orelse return null;
        var it = form.children();
        var inherited: ?*const Dict = null;
        while (it.next()) |c| {
            if (c.is("INCL")) {
                const sub = d.findComponent(trim(c.data)) orelse return error.Corrupt;
                inherited = try d.dictLocked(sub, depth + 1);
            } else if (c.is("Djbz")) {
                const arena = d.arena_state.allocator();
                const x = try arena.create(Dict);
                x.* = try decodeJb2Dict(arena, c.data, inherited);
                d.dicts[index] = x;
                return x;
            }
        }
        return null;
    }

    /// Decode every shared dictionary now (on a worker), so the first pages do not wait for them.
    pub fn prewarm(d: *Document) void {
        for (d.components, 0..) |c, i| if (c.kind() == 0) {
            _ = d.dict(i) catch {};
        };
    }
};

fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n\x00");
}

fn pageInfo(form: Chunk) Error!PageInfo {
    if (!form.is("FORM") or !std.mem.eql(u8, &form.formType(), "DJVU")) return error.Corrupt;
    var p = PageInfo{ .form = form };
    var found = false;
    var it = form.children();
    while (it.next()) |c| {
        if (!c.is("INFO")) continue;
        const b = c.data;
        if (found or b.len < 5) return error.Corrupt;
        found = true;
        p.width = std.mem.readInt(u16, b[0..2], .big);
        p.height = std.mem.readInt(u16, b[2..4], .big);
        if (b.len >= 5) p.version = b[4];
        if (b.len >= 6 and b[5] != 0xff) p.version = std.mem.readInt(u16, b[4..6], .little);
        if (b.len >= 8 and b[7] != 0xff) p.dpi = std.mem.readInt(u16, b[6..8], .little);
        if (p.dpi < 25 or p.dpi > 6000) p.dpi = 300;
    }
    if (it.corrupt or !found or p.width == 0 or p.height == 0) return error.Corrupt;
    return p;
}

fn decodeDirm(arena: Allocator, bytes: []const u8, dirm: Chunk) Error![]Component {
    const b = dirm.data;
    if (b.len < 3) return error.Corrupt;
    const bundled = b[0] & 0x80 != 0;
    const ver = b[0] & 0x7f;
    if (!bundled) return error.Unsupported; // indirect documents: pages live in separate files
    if (ver > 1) return error.Unsupported;
    const n: usize = std.mem.readInt(u16, b[1..3], .big);
    if (b.len < 3 + (if (ver == 0) @as(usize, 7) else 4) * n) return error.Corrupt;
    const comps = try arena.alloc(Component, n);
    var pos: usize = 3;
    for (comps) |*c| {
        const off = std.mem.readInt(u32, b[pos..][0..4], .big);
        pos += 4;
        if (ver == 0) pos += 3;
        c.* = .{ .id = "", .flags = 0, .form = chunkAt(bytes, off) };
        if (c.form) |f| if (!f.is("FORM")) {
            c.form = null;
        };
    }
    const rest = try bzz(arena, b[pos..]);
    var r: usize = 0;
    if (ver > 0) r += 3 * n; // sizes, redundant with the chunk headers
    if (rest.len < r + n) return error.Corrupt;
    for (comps) |*c| {
        c.flags = rest[r];
        r += 1;
        if (ver == 0) c.flags = (if (c.flags & 1 != 0) @as(u8, 1) else 0) | (if (c.flags & 2 != 0) @as(u8, 0x80) else 0) | (if (c.flags & 4 != 0) @as(u8, 0x40) else 0);
    }
    for (comps) |*c| {
        c.id = cstr(rest, &r);
        if (c.flags & 0x80 != 0) _ = cstr(rest, &r);
        if (c.flags & 0x40 != 0) _ = cstr(rest, &r);
    }
    return comps;
}

fn cstr(b: []const u8, pos: *usize) []const u8 {
    const start = @min(pos.*, b.len);
    const end = std.mem.indexOfScalarPos(u8, b, start, 0) orelse b.len;
    pos.* = @min(b.len, end + 1);
    return b[start..end];
}

/// NAVM: BZZ of a 16-bit count, then per bookmark 8-bit child count, 24-bit title length, title,
/// 24-bit URL length, URL, in pre-order.
fn decodeNavm(arena: Allocator, data: []const u8) Error![]Bookmark {
    const b = try bzz(arena, data);
    if (b.len < 2) return error.Corrupt;
    const total: usize = std.mem.readInt(u16, b[0..2], .big);
    var out: std.ArrayList(Bookmark) = .empty;
    var pos: usize = 2;
    var stack: std.ArrayList(u32) = .empty; // children still to read at each open level
    while (out.items.len < total) {
        if (pos + 4 > b.len) return error.Corrupt;
        const kids = b[pos];
        const tlen = std.mem.readInt(u24, b[pos + 1 ..][0..3], .big);
        pos += 4;
        if (pos + tlen + 3 > b.len) return error.Corrupt;
        const title = b[pos..][0..tlen];
        pos += tlen;
        const ulen = std.mem.readInt(u24, b[pos..][0..3], .big);
        pos += 3;
        if (pos + ulen > b.len) return error.Corrupt;
        const url = b[pos..][0..ulen];
        pos += ulen;
        try out.append(arena, .{ .title = title, .url = url, .depth = @intCast(stack.items.len) });
        if (stack.items.len > 0) stack.items[stack.items.len - 1] -= 1;
        if (kids > 0) try stack.append(arena, kids);
        while (stack.items.len > 0 and stack.items[stack.items.len - 1] == 0) _ = stack.pop();
    }
    return out.items;
}

// ------------------------------------------------------------------------------------------------ JB2

/// A bilevel bitmap, one byte per pixel, rows bottom-up. Like GBitmap, `border` zero bytes follow each
/// row and precede the first, so a row can be read `border` pixels to either side.
pub const Bitmap = struct {
    w: u32 = 0,
    h: u32 = 0,
    border: u32 = 0,
    data: []u8 = &.{},

    fn init(a: Allocator, h: u32, w: u32, border: u32) Error!Bitmap {
        const data = try a.alloc(u8, h * (w + border) + border);
        @memset(data, 0);
        return .{ .w = w, .h = h, .border = border, .data = data };
    }

    pub inline fn stride(b: Bitmap) u32 {
        return b.w + b.border;
    }

    pub inline fn row(b: Bitmap, r: i32, zeros: [*]u8) [*]u8 {
        if (r < 0 or r >= b.h) return zeros;
        return b.data.ptr + b.border + @as(usize, @intCast(r)) * b.stride();
    }

    fn withBorder(b: Bitmap, a: Allocator, border: u32) Error!Bitmap {
        var n = try Bitmap.init(a, b.h, b.w, border);
        for (0..b.h) |r| @memcpy(n.data[n.border + r * n.stride() ..][0..b.w], b.data[b.border + r * b.stride() ..][0..b.w]);
        return n;
    }
};

const LibRect = struct { left: i32, right: i32, top: i32, bottom: i32 };

fn boundingBox(bm: Bitmap) LibRect {
    const w: i32 = @intCast(bm.w);
    const h: i32 = @intCast(bm.h);
    const s = bm.stride();
    const px = bm.data[bm.border..];
    var r = LibRect{ .left = 0, .right = w - 1, .top = h - 1, .bottom = 0 };
    while (r.right >= 0) : (r.right -= 1) {
        var y: usize = 0;
        while (y < bm.h and px[y * s + @as(usize, @intCast(r.right))] == 0) y += 1;
        if (y < bm.h) break;
    }
    while (r.top >= 0) : (r.top -= 1) {
        if (std.mem.indexOfNone(u8, px[@as(usize, @intCast(r.top)) * s ..][0..bm.w], &.{0}) != null) break;
    }
    while (r.left <= r.right) : (r.left += 1) {
        var y: usize = 0;
        while (y < bm.h and px[y * s + @as(usize, @intCast(r.left))] == 0) y += 1;
        if (y < bm.h) break;
    }
    while (r.bottom <= r.top) : (r.bottom += 1) {
        if (std.mem.indexOfNone(u8, px[@as(usize, @intCast(r.bottom)) * s ..][0..bm.w], &.{0}) != null) break;
    }
    return r;
}

pub const Blit = struct { left: i32, bottom: i32, shapeno: u32 };

/// Shared shapes (Djbz). `shapes` includes those inherited from a further dictionary.
pub const Dict = struct { shapes: []Bitmap, boxes: []LibRect };

/// A page's mask (Sjbz). `shapes` starts with the inherited dictionary's.
pub const Jb2 = struct { width: u32, height: u32, shapes: []Bitmap, blits: []Blit };

const big_positive: i32 = 262142;
const big_negative: i32 = -262143;

const Rec = enum(u8) {
    start_of_data = 0,
    new_mark = 1,
    new_mark_library_only = 2,
    new_mark_image_only = 3,
    matched_refine = 4,
    matched_refine_library_only = 5,
    matched_refine_image_only = 6,
    matched_copy = 7,
    non_mark_data = 8,
    required_dict_or_reset = 9,
    preserved_comment = 10,
    end_of_data = 11,
};

/// The roots of JB2's number-coding trees; REQUIRED_DICT_OR_RESET zeroes them all.
const NumCtx = struct {
    dist_comment_byte: u32 = 0,
    dist_comment_length: u32 = 0,
    dist_record_type: u32 = 0,
    dist_match_index: u32 = 0,
    abs_loc_x: u32 = 0,
    abs_loc_y: u32 = 0,
    abs_size_x: u32 = 0,
    abs_size_y: u32 = 0,
    image_size_dist: u32 = 0,
    inherited_shape_count_dist: u32 = 0,
    rel_loc_x_current: u32 = 0,
    rel_loc_x_last: u32 = 0,
    rel_loc_y_current: u32 = 0,
    rel_loc_y_last: u32 = 0,
    rel_size_x: u32 = 0,
    rel_size_y: u32 = 0,
};

const Jb2Decoder = struct {
    a: Allocator,
    zp: Zp,
    is_dict: bool,
    old_bug: bool = false,
    inherited: ?*const Dict,
    bitcells: std.ArrayList(u8) = .empty,
    leftcell: std.ArrayList(u32) = .empty,
    rightcell: std.ArrayList(u32) = .empty,
    num: NumCtx = .{},
    dist_refinement_flag: u8 = 0,
    offset_type_dist: u8 = 0,
    bitdist: [1024]u8 = @splat(0),
    cbitdist: [2048]u8 = @splat(0),
    gotstart: bool = false,
    last_bottom: i32 = 0,
    last_left: i32 = 0,
    last_right: i32 = 0,
    last_row_bottom: i32 = 0,
    last_row_left: i32 = 0,
    image_columns: i32 = 0,
    image_rows: i32 = 0,
    short_list: [3]i32 = .{ 0, 0, 0 },
    short_list_pos: u32 = 0,
    shapes: std.ArrayList(Bitmap) = .empty,
    lib2shape: std.ArrayList(u32) = .empty,
    libinfo: std.ArrayList(LibRect) = .empty,
    blits: std.ArrayList(Blit) = .empty,
    zeros: []u8 = &.{},

    const zero_pad = 64;

    fn initCells(j: *Jb2Decoder) Error!void {
        j.bitcells.clearRetainingCapacity();
        j.leftcell.clearRetainingCapacity();
        j.rightcell.clearRetainingCapacity();
        try j.bitcells.append(j.a, 0);
        try j.leftcell.append(j.a, 0);
        try j.rightcell.append(j.a, 0);
    }

    const Ref = union(enum) { root: *u32, left: u32, right: u32 };

    fn codeNum(j: *Jb2Decoder, low_in: i32, high_in: i32, root: *u32) Error!i32 {
        var low = low_in;
        var high = high_in;
        var negative = false;
        var cutoff: i32 = 0;
        var phase: u8 = 1;
        var range: i64 = -1;
        var ref: Ref = .{ .root = root };
        if (root.* >= j.bitcells.items.len) return error.Corrupt;
        while (range != 1) {
            var cell: u32 = switch (ref) {
                .root => |p| p.*,
                .left => |i| j.leftcell.items[i],
                .right => |i| j.rightcell.items[i],
            };
            if (cell == 0) {
                cell = @intCast(j.bitcells.items.len);
                try j.bitcells.append(j.a, 0);
                try j.leftcell.append(j.a, 0);
                try j.rightcell.append(j.a, 0);
                switch (ref) {
                    .root => |p| p.* = cell,
                    .left => |i| j.leftcell.items[i] = cell,
                    .right => |i| j.rightcell.items[i] = cell,
                }
            }
            const decision = low >= cutoff or (high >= cutoff and j.zp.decode(&j.bitcells.items[cell]) == 1);
            ref = if (decision) .{ .right = cell } else .{ .left = cell };
            switch (phase) {
                1 => {
                    negative = !decision;
                    if (negative) {
                        const temp = -low - 1;
                        low = -high - 1;
                        high = temp;
                    }
                    phase = 2;
                    cutoff = 1;
                },
                2 => {
                    if (!decision) {
                        phase = 3;
                        range = @divTrunc(cutoff + 1, 2);
                        if (range == 1) cutoff = 0 else cutoff -= @intCast(@divTrunc(range, 2));
                    } else {
                        cutoff += cutoff + 1;
                        if (cutoff > big_positive * 2) return error.Corrupt;
                    }
                },
                else => {
                    range = @divTrunc(range, 2);
                    if (range != 1) {
                        if (!decision) cutoff -= @intCast(@divTrunc(range, 2)) else cutoff += @intCast(@divTrunc(range, 2));
                    } else if (!decision) cutoff -= 1;
                },
            }
        }
        return if (negative) -cutoff - 1 else cutoff;
    }

    fn resetNumcoder(j: *Jb2Decoder) Error!void {
        j.num = .{};
        try j.initCells();
    }

    fn fillShortList(j: *Jb2Decoder, v: i32) void {
        j.short_list = .{ v, v, v };
        j.short_list_pos = 0;
    }

    fn updateShortList(j: *Jb2Decoder, v: i32) i32 {
        j.short_list_pos += 1;
        if (j.short_list_pos == 3) j.short_list_pos = 0;
        j.short_list[j.short_list_pos] = v;
        const s = j.short_list;
        return if (s[0] >= s[1])
            (if (s[0] > s[2]) (if (s[1] >= s[2]) s[1] else s[2]) else s[0])
        else
            (if (s[0] < s[2]) (if (s[1] >= s[2]) s[2] else s[1]) else s[0]);
    }

    fn zerosFor(j: *Jb2Decoder, w: u32) Error![*]u8 {
        const need = w + 2 * zero_pad;
        if (j.zeros.len < need) {
            j.zeros = try j.a.alloc(u8, need * 2);
            @memset(j.zeros, 0);
        }
        return j.zeros.ptr + zero_pad;
    }

    fn markSize(j: *Jb2Decoder, cw: i32, ch: i32, relative: bool, border: u32) Error!Bitmap {
        const w = if (relative) cw + try j.codeNum(big_negative, big_positive, &j.num.rel_size_x) else try j.codeNum(0, big_positive, &j.num.abs_size_x);
        const h = if (relative) ch + try j.codeNum(big_negative, big_positive, &j.num.rel_size_y) else try j.codeNum(0, big_positive, &j.num.abs_size_y);
        if (w < 0 or w > 0xffff or h < 0 or h > 0xffff) return error.Corrupt;
        return Bitmap.init(j.a, @intCast(h), @intCast(w), border);
    }

    fn bitmapDirectly(j: *Jb2Decoder, bm: Bitmap) Error!void {
        const zeros = try j.zerosFor(bm.w);
        const dw = bm.w;
        var dy: i32 = @as(i32, @intCast(bm.h)) - 1;
        var up2 = bm.row(dy + 2, zeros);
        var up1 = bm.row(dy + 1, zeros);
        var up0 = bm.row(dy, zeros);
        while (dy >= 0) {
            var ctx: u32 = (@as(u32, (up2 - 1)[0]) << 9) | (@as(u32, up2[0]) << 8) | (@as(u32, up2[1]) << 7) |
                (@as(u32, (up1 - 2)[0]) << 6) | (@as(u32, (up1 - 1)[0]) << 5) | (@as(u32, up1[0]) << 4) |
                (@as(u32, up1[1]) << 3) | (@as(u32, up1[2]) << 2) | (@as(u32, (up0 - 2)[0]) << 1) | @as(u32, (up0 - 1)[0]);
            var dx: u32 = 0;
            while (dx < dw) {
                const n = j.zp.decode(&j.bitdist[ctx]);
                up0[dx] = n;
                dx += 1;
                ctx = ((ctx << 1) & 0x37a) | (@as(u32, up1[dx + 2]) << 2) | (@as(u32, up2[dx + 1]) << 7) | n;
            }
            dy -= 1;
            up2 = up1;
            up1 = up0;
            up0 = bm.row(dy, zeros);
        }
    }

    fn bitmapByCrossCoding(j: *Jb2Decoder, bm: Bitmap, cbm_in: Bitmap, libno: u32) Error!void {
        const l = j.libinfo.items[libno];
        const dw: i32 = @intCast(bm.w);
        const dh: i32 = @intCast(bm.h);
        const cw: i32 = @intCast(cbm_in.w);
        const xd2c = (@divTrunc(dw, 2) - dw + 1) - (@divTrunc(l.right - l.left + 1, 2) - l.right);
        const yd2c = (@divTrunc(dh, 2) - dh + 1) - (@divTrunc(l.top - l.bottom + 1, 2) - l.top);
        if (xd2c < -15 or xd2c > 15 or yd2c < -15 or yd2c > 15) return error.Corrupt;
        const need: i32 = @max(2 - xd2c, 2 + dw + xd2c - cw, 0);
        const cbm = if (cbm_in.border < need) try cbm_in.withBorder(j.a, @intCast(need)) else cbm_in;
        const zeros = try j.zerosFor(@max(bm.w, cbm.w));
        var dy = dh - 1;
        var cy = dy + yd2c;
        var up1 = bm.row(dy + 1, zeros);
        var up0 = bm.row(dy, zeros);
        var xup1 = offset(cbm.row(cy + 1, zeros), xd2c);
        var xup0 = offset(cbm.row(cy, zeros), xd2c);
        var xdn1 = offset(cbm.row(cy - 1, zeros), xd2c);
        while (dy >= 0) {
            var ctx: u32 = (@as(u32, (up1 - 1)[0]) << 10) | (@as(u32, up1[0]) << 9) | (@as(u32, up1[1]) << 8) |
                (@as(u32, (up0 - 1)[0]) << 7) | (@as(u32, xup1[0]) << 6) | (@as(u32, (xup0 - 1)[0]) << 5) |
                (@as(u32, xup0[0]) << 4) | (@as(u32, xup0[1]) << 3) | (@as(u32, (xdn1 - 1)[0]) << 2) |
                (@as(u32, xdn1[0]) << 1) | @as(u32, xdn1[1]);
            var dx: usize = 0;
            while (dx < bm.w) {
                const n = j.zp.decode(&j.cbitdist[ctx]);
                up0[dx] = n;
                dx += 1;
                ctx = ((ctx << 1) & 0x636) | (@as(u32, up1[dx + 1]) << 8) | (@as(u32, xup1[dx]) << 6) |
                    (@as(u32, xup0[dx + 1]) << 3) | @as(u32, xdn1[dx + 1]) | (@as(u32, n) << 7);
            }
            up1 = up0;
            dy -= 1;
            up0 = bm.row(dy, zeros);
            xup1 = xup0;
            xup0 = xdn1;
            cy -= 1;
            xdn1 = offset(cbm.row(cy - 1, zeros), xd2c);
        }
    }

    fn relativeLocation(j: *Jb2Decoder, blit: *Blit, rows: i32, columns: i32) Error!void {
        if (!j.gotstart) return error.Corrupt;
        var left: i32 = undefined;
        var bottom: i32 = undefined;
        if (j.zp.decode(&j.offset_type_dist) == 1) {
            const x_diff = try j.codeNum(big_negative, big_positive, &j.num.rel_loc_x_last);
            const y_diff = try j.codeNum(big_negative, big_positive, &j.num.rel_loc_y_last);
            left = j.last_row_left + x_diff;
            const top = j.last_row_bottom + y_diff;
            bottom = top - rows + 1;
            j.last_left = left;
            j.last_row_left = left;
            j.last_right = left + columns - 1;
            j.last_bottom = bottom;
            j.last_row_bottom = bottom;
            j.fillShortList(bottom);
        } else {
            const x_diff = try j.codeNum(big_negative, big_positive, &j.num.rel_loc_x_current);
            const y_diff = try j.codeNum(big_negative, big_positive, &j.num.rel_loc_y_current);
            left = j.last_right + x_diff;
            bottom = j.last_bottom + y_diff;
            j.last_left = left;
            j.last_right = left + columns - 1;
            j.last_bottom = j.updateShortList(bottom);
        }
        blit.bottom = bottom - 1;
        blit.left = left - 1;
    }

    fn matchIndex(j: *Jb2Decoder) Error!struct { lib: u32, shape: u32 } {
        if (j.lib2shape.items.len == 0) return error.Corrupt;
        const m = try j.codeNum(0, @as(i32, @intCast(j.lib2shape.items.len)) - 1, &j.num.dist_match_index);
        if (m < 0 or m >= j.lib2shape.items.len) return error.Corrupt;
        const lib: u32 = @intCast(m);
        return .{ .lib = lib, .shape = j.lib2shape.items[lib] };
    }

    fn addLibrary(j: *Jb2Decoder, shapeno: u32) Error!void {
        try j.lib2shape.append(j.a, shapeno);
        try j.libinfo.append(j.a, boundingBox(j.shapes.items[shapeno]));
    }

    /// One record. Returns false after END_OF_DATA.
    fn record(j: *Jb2Decoder) Error!bool {
        const rt = try j.codeNum(@backingInt(Rec.start_of_data), @backingInt(Rec.end_of_data), &j.num.dist_record_type);
        const rec: Rec = @fromBackingInt(@intCast(@as(u8, @intCast(rt))));
        if (j.is_dict) switch (rec) {
            .start_of_data, .new_mark_library_only, .matched_refine_library_only, .preserved_comment, .required_dict_or_reset, .end_of_data => {},
            else => return error.Corrupt,
        };
        var blit = Blit{ .left = 0, .bottom = 0, .shapeno = 0 };
        var bm: ?Bitmap = null;
        switch (rec) {
            .start_of_data => {
                const w = try j.codeNum(0, big_positive, &j.num.image_size_dist);
                const h = try j.codeNum(0, big_positive, &j.num.image_size_dist);
                if (j.is_dict) {
                    if (w != 0 or h != 0) return error.Corrupt;
                    j.last_left = 1;
                    j.last_row_bottom = 0;
                } else {
                    if (w == 0 or h == 0) return error.Corrupt;
                    j.image_columns = w;
                    j.image_rows = h;
                    j.last_left = 1 + w;
                    j.last_row_bottom = h;
                }
                j.last_row_left = 0;
                j.last_right = 0;
                j.fillShortList(j.last_row_bottom);
                j.gotstart = true;
                _ = j.zp.decode(&j.dist_refinement_flag);
                // init_library: the inherited shapes are the first library entries
                j.lib2shape.clearRetainingCapacity();
                j.libinfo.clearRetainingCapacity();
                if (j.inherited) |d| for (d.boxes, 0..) |b, i| {
                    try j.lib2shape.append(j.a, @intCast(i));
                    try j.libinfo.append(j.a, b);
                };
            },
            .new_mark, .new_mark_library_only, .new_mark_image_only => {
                const b = try j.markSize(0, 0, false, if (rec == .new_mark_image_only) 3 else 4);
                try j.bitmapDirectly(b);
                if (rec != .new_mark_library_only) try j.relativeLocation(&blit, @intCast(b.h), @intCast(b.w));
                bm = b;
            },
            .matched_refine, .matched_refine_library_only, .matched_refine_image_only => {
                const m = try j.matchIndex();
                const l = j.libinfo.items[m.lib];
                const b = try j.markSize(l.right - l.left + 1, l.top - l.bottom + 1, true, 4);
                // In an image, DjVuLibre's shared encoder/decoder record code writes no refinement bits for
                // MATCHED_REFINE_LIBRARY_ONLY; in a dictionary it does.
                if (rec != .matched_refine_library_only or j.is_dict) try j.bitmapByCrossCoding(b, j.shapes.items[m.shape], m.lib);
                if (rec != .matched_refine_library_only) try j.relativeLocation(&blit, @intCast(b.h), @intCast(b.w));
                bm = b;
            },
            .matched_copy => {
                const m = try j.matchIndex();
                blit.shapeno = m.shape;
                const l = j.libinfo.items[m.lib];
                const s = j.shapes.items[m.shape];
                if (j.old_bug)
                    try j.relativeLocation(&blit, @intCast(s.h), @intCast(s.w))
                else
                    try j.relativeLocation(&blit, l.top - l.bottom + 1, l.right - l.left + 1);
                blit.left -= l.left;
                blit.bottom -= l.bottom;
            },
            .non_mark_data => {
                const b = try j.markSize(0, 0, false, 3);
                try j.bitmapDirectly(b);
                const left = try j.codeNum(1, j.image_columns, &j.num.abs_loc_x);
                const top = try j.codeNum(1, j.image_rows, &j.num.abs_loc_y);
                blit.bottom = top - @as(i32, @intCast(b.h));
                blit.left = left - 1;
                bm = b;
            },
            .preserved_comment => {
                const size = try j.codeNum(0, big_positive, &j.num.dist_comment_length);
                for (0..@intCast(size)) |_| _ = try j.codeNum(0, 255, &j.num.dist_comment_byte);
            },
            .required_dict_or_reset => {
                if (!j.gotstart) {
                    const size = try j.codeNum(0, big_positive, &j.num.inherited_shape_count_dist);
                    if (size > 0) {
                        const d = j.inherited orelse return error.Corrupt;
                        if (d.shapes.len != size) return error.Corrupt;
                        try j.shapes.appendSlice(j.a, d.shapes);
                    }
                } else try j.resetNumcoder();
            },
            .end_of_data => return false,
        }
        if (bm) |b| {
            const shapeno: u32 = @intCast(j.shapes.items.len);
            try j.shapes.append(j.a, b);
            switch (rec) {
                .new_mark, .new_mark_library_only, .matched_refine, .matched_refine_library_only => try j.addLibrary(shapeno),
                else => {},
            }
            switch (rec) {
                .new_mark, .new_mark_image_only, .matched_refine, .matched_refine_image_only, .non_mark_data => blit.shapeno = shapeno,
                else => {},
            }
        }
        switch (rec) {
            .new_mark, .new_mark_image_only, .matched_refine, .matched_refine_image_only, .non_mark_data, .matched_copy => try j.blits.append(j.a, blit),
            else => {},
        }
        return true;
    }

    fn run(j: *Jb2Decoder) Error!void {
        try j.initCells();
        while (try j.record()) {}
        if (!j.gotstart) return error.Corrupt;
    }
};

inline fn offset(p: [*]u8, d: i32) [*]u8 {
    return if (d >= 0) p + @as(usize, @intCast(d)) else p - @as(usize, @intCast(-d));
}

pub fn decodeJb2Dict(a: Allocator, data: []const u8, inherited: ?*const Dict) Error!Dict {
    var j = Jb2Decoder{ .a = a, .zp = Zp.init(data), .is_dict = true, .inherited = inherited };
    try j.run();
    return .{ .shapes = j.shapes.items, .boxes = j.libinfo.items };
}

pub fn decodeJb2(a: Allocator, data: []const u8, inherited: ?*const Dict, version: u32) Error!Jb2 {
    var j = Jb2Decoder{ .a = a, .zp = Zp.init(data), .is_dict = false, .inherited = inherited, .old_bug = version <= 18 };
    try j.run();
    return .{ .width = @intCast(j.image_columns), .height = @intCast(j.image_rows), .shapes = j.shapes.items, .blits = j.blits.items };
}

// ----------------------------------------------------------------------------------------------- IW44

const iw_quant = [16]i32{ 0x004000, 0x008000, 0x008000, 0x010000, 0x010000, 0x010000, 0x020000, 0x020000, 0x020000, 0x040000, 0x040000, 0x040000, 0x080000, 0x040000, 0x040000, 0x080000 };
const band_buckets = [10][2]u32{ .{ 0, 1 }, .{ 1, 1 }, .{ 2, 1 }, .{ 3, 1 }, .{ 4, 4 }, .{ 8, 4 }, .{ 12, 4 }, .{ 16, 16 }, .{ 32, 16 }, .{ 48, 16 } };

/// Coefficient n of a block (bucket n/16, slot n%16) sits at liftblock position zigzag[n].
const zigzag: [1024]u16 = blk: {
    @setEvalBranchQuota(100000);
    var t: [1024]u16 = undefined;
    for (0..1024) |i| {
        var n = i;
        var x: u16 = 0;
        var y: u16 = 0;
        for (0..5) |_| {
            x = (x << 1) | @as(u16, @intCast(n & 1));
            n >>= 1;
            y = (y << 1) | @as(u16, @intCast(n & 1));
            n >>= 1;
        }
        t[i] = y * 32 + x;
    }
    break :blk t;
};

const IwMap = struct {
    iw: u32,
    ih: u32,
    bw: u32,
    bh: u32,
    coeff: []i16, // 1024 per 32x32 block, bucket order
    present: []u64, // allocated buckets per block

    fn init(a: Allocator, w: u32, h: u32) Error!IwMap {
        const bw = (w + 31) & ~@as(u32, 31);
        const bh = (h + 31) & ~@as(u32, 31);
        const nb = bw * bh / 1024;
        const coeff = try a.alloc(i16, nb * 1024);
        @memset(coeff, 0);
        const present = try a.alloc(u64, nb);
        @memset(present, 0);
        return .{ .iw = w, .ih = h, .bw = bw, .bh = bh, .coeff = coeff, .present = present };
    }

    inline fn bucket(m: *const IwMap, blk: usize, n: u32) ?[]i16 {
        if (m.present[blk] & (@as(u64, 1) << @intCast(n)) == 0) return null;
        return m.coeff[blk * 1024 + n * 16 ..][0..16];
    }

    /// Inverse transform into signed 8-bit samples, rows bottom-up, `pixsep` apart.
    fn image(m: *const IwMap, a: Allocator, out: []i8, pixsep: usize, fast: bool) Error!void {
        const data = try a.alloc(i16, m.bw * m.bh);
        defer a.free(data);
        const nbw = m.bw / 32;
        for (0..m.present.len) |b| {
            const bx = (b % nbw) * 32;
            const by = (b / nbw) * 32;
            const src = m.coeff[b * 1024 ..][0..1024];
            var lift: [1024]i16 = undefined;
            for (0..1024) |n| lift[zigzag[n]] = src[n];
            for (0..32) |r| @memcpy(data[(by + r) * m.bw + bx ..][0..32], lift[r * 32 ..][0..32]);
        }
        if (fast) {
            backward(data, m.iw, m.ih, m.bw, 32, 2);
            var i: usize = 0;
            while (i < m.bh) : (i += 2) {
                var jj: usize = 0;
                while (jj < m.bw) : (jj += 2) {
                    const p = i * m.bw + jj;
                    data[p + 1] = data[p];
                    data[p + m.bw] = data[p];
                    data[p + m.bw + 1] = data[p];
                }
            }
        } else backward(data, m.iw, m.ih, m.bw, 32, 1);
        for (0..m.ih) |i| for (0..m.iw) |jj| {
            const x = (@as(i32, data[i * m.bw + jj]) + 32) >> 6;
            out[(i * m.iw + jj) * pixsep] = @intCast(std.math.clamp(x, -128, 127));
        };
    }
};

const ZERO: u8 = 1;
const ACTIVE: u8 = 2;
const NEW: u8 = 4;
const UNK: u8 = 8;

const IwCodec = struct {
    map: *IwMap,
    quant_lo: [16]i32,
    quant_hi: [10]i32,
    curband: u32 = 0,
    curbit: i32 = 1,
    ctx_start: [32]u8 = @splat(0),
    ctx_bucket: [10][8]u8 = @splat(@splat(0)),
    ctx_mant: u8 = 0,
    ctx_root: u8 = 0,
    coeffstate: [256]u8 = @splat(0),
    bucketstate: [16]u8 = @splat(0),

    fn init(map: *IwMap) IwCodec {
        var c = IwCodec{ .map = map, .quant_lo = undefined, .quant_hi = undefined };
        for (0..4) |i| c.quant_lo[i] = iw_quant[i];
        for (4..8) |i| c.quant_lo[i] = iw_quant[4];
        for (8..12) |i| c.quant_lo[i] = iw_quant[5];
        for (12..16) |i| c.quant_lo[i] = iw_quant[6];
        c.quant_hi[0] = 0;
        for (1..10) |i| c.quant_hi[i] = iw_quant[6 + i];
        return c;
    }

    fn isNullSlice(c: *IwCodec) bool {
        if (c.curband == 0) {
            var is_null = true;
            for (0..16) |i| {
                const t = c.quant_lo[i];
                c.coeffstate[i] = ZERO;
                if (t > 0 and t < 0x8000) {
                    c.coeffstate[i] = UNK;
                    is_null = false;
                }
            }
            return is_null;
        }
        const t = c.quant_hi[c.curband];
        return !(t > 0 and t < 0x8000);
    }

    /// One slice; false once every threshold is zero.
    fn slice(c: *IwCodec, zp: *Zp) bool {
        if (c.curbit < 0) return false;
        if (!c.isNullSlice()) {
            const fb = band_buckets[c.curband][0];
            const nb = band_buckets[c.curband][1];
            for (0..c.map.present.len) |b| c.buckets(zp, c.curband, b, fb, nb);
        }
        c.quant_hi[c.curband] >>= 1;
        if (c.curband == 0) for (&c.quant_lo) |*q| {
            q.* >>= 1;
        };
        c.curband += 1;
        if (c.curband >= band_buckets.len) {
            c.curband = 0;
            c.curbit += 1;
            if (c.quant_hi[band_buckets.len - 1] == 0) {
                c.curbit = -1;
                return false;
            }
        }
        return true;
    }

    fn prepare(c: *IwCodec, blk: usize, fbucket: u32, nbucket: u32) u8 {
        var bbstate: u8 = 0;
        if (fbucket != 0) {
            for (0..nbucket) |bn| {
                const cs = c.coeffstate[bn * 16 ..][0..16];
                var bstate: u8 = 0;
                if (c.map.bucket(blk, fbucket + @as(u32, @intCast(bn)))) |pc| {
                    for (0..16) |i| {
                        const s: u8 = if (pc[i] != 0) ACTIVE else UNK;
                        cs[i] = s;
                        bstate |= s;
                    }
                } else bstate = UNK;
                c.bucketstate[bn] = bstate;
                bbstate |= bstate;
            }
        } else {
            if (c.map.bucket(blk, 0)) |pc| {
                for (0..16) |i| {
                    var s = c.coeffstate[i];
                    if (s != ZERO) s = if (pc[i] != 0) ACTIVE else UNK;
                    c.coeffstate[i] = s;
                    bbstate |= s;
                }
            } else bbstate = UNK;
            c.bucketstate[0] = bbstate;
        }
        return bbstate;
    }

    fn buckets(c: *IwCodec, zp: *Zp, band: u32, blk: usize, fbucket: u32, nbucket: u32) void {
        var bbstate = c.prepare(blk, fbucket, nbucket);
        if (nbucket < 16 or bbstate & ACTIVE != 0) {
            bbstate |= NEW;
        } else if (bbstate & UNK != 0) {
            if (zp.decode(&c.ctx_root) == 1) bbstate |= NEW;
        }
        if (bbstate & NEW == 0) return;
        for (0..nbucket) |bn| {
            if (c.bucketstate[bn] & UNK == 0) continue;
            var ctx: u32 = 0;
            if (band > 0) {
                const k = (fbucket + @as(u32, @intCast(bn))) << 2;
                if (c.map.bucket(blk, k >> 4)) |b| {
                    const kk = k & 0xf;
                    if (b[kk] != 0) ctx += 1;
                    if (b[kk + 1] != 0) ctx += 1;
                    if (b[kk + 2] != 0) ctx += 1;
                    if (ctx < 3 and b[kk + 3] != 0) ctx += 1;
                }
            }
            if (bbstate & ACTIVE != 0) ctx |= 4;
            if (zp.decode(&c.ctx_bucket[band][ctx]) == 1) c.bucketstate[bn] |= NEW;
        }
        // new coefficients and their signs
        var thres = c.quant_hi[band];
        for (0..nbucket) |bn| {
            if (c.bucketstate[bn] & NEW == 0) continue;
            const cs = c.coeffstate[bn * 16 ..][0..16];
            const n = fbucket + @as(u32, @intCast(bn));
            const pc = c.map.bucket(blk, n) orelse fresh: {
                c.map.present[blk] |= @as(u64, 1) << @intCast(n);
                if (fbucket == 0) {
                    for (cs) |*s| if (s.* != ZERO) {
                        s.* = UNK;
                    };
                } else @memset(cs, UNK);
                break :fresh c.map.bucket(blk, n).?;
            };
            var gotcha: u32 = 0;
            for (cs) |s| if (s & UNK != 0) {
                gotcha += 1;
            };
            for (0..16) |i| {
                if (cs[i] & UNK == 0) continue;
                if (band == 0) thres = c.quant_lo[i];
                var ctx: u32 = @min(gotcha, 7);
                if (c.bucketstate[bn] & ACTIVE != 0) ctx |= 8;
                if (zp.decode(&c.ctx_start[ctx]) == 1) {
                    cs[i] |= NEW;
                    const half = thres >> 1;
                    const coeff = thres + half - (half >> 2);
                    pc[i] = @truncate(if (zp.decodeIw() == 1) -coeff else coeff);
                }
                if (cs[i] & NEW != 0) gotcha = 0 else if (gotcha > 0) gotcha -= 1;
            }
        }
        if (bbstate & ACTIVE == 0) return;
        // mantissa bits
        thres = c.quant_hi[band];
        for (0..nbucket) |bn| {
            if (c.bucketstate[bn] & ACTIVE == 0) continue;
            const cs = c.coeffstate[bn * 16 ..][0..16];
            const pc = c.map.bucket(blk, fbucket + @as(u32, @intCast(bn))).?;
            for (0..16) |i| {
                if (cs[i] & ACTIVE == 0) continue;
                var coeff: i32 = @intCast(@abs(@as(i32, pc[i])));
                if (band == 0) thres = c.quant_lo[i];
                if (coeff <= 3 * thres) {
                    coeff += thres >> 2;
                    if (zp.decode(&c.ctx_mant) == 1) coeff += thres >> 1 else coeff = coeff - thres + (thres >> 1);
                } else {
                    if (zp.decodeIw() == 1) coeff += thres >> 1 else coeff = coeff - thres + (thres >> 1);
                }
                pc[i] = @truncate(if (pc[i] > 0) coeff else -coeff);
            }
        }
    }
};

fn backward(p: []i16, w: u32, h: u32, rowsize: u32, begin: u32, end: u32) void {
    var scale = begin >> 1;
    while (scale >= end) : (scale >>= 1) {
        filterBv(p, @intCast(w), @intCast(h), @intCast(rowsize), @intCast(scale));
        filterBh(p, @intCast(w), @intCast(h), @intCast(rowsize), @intCast(scale));
    }
}

inline fn at(p: []i16, i: isize) i32 {
    return p[@intCast(i)];
}
inline fn put(p: []i16, i: isize, v: i32) void {
    p[@intCast(i)] = @truncate(v);
}

fn filterBv(p: []i16, w: isize, h_in: isize, rowsize: isize, scale: isize) void {
    var y: isize = 0;
    const s = scale * rowsize;
    const s3 = s + s + s;
    const h = @divTrunc(h_in - 1, scale) + 1;
    var pi: isize = 0;
    while (y - 3 < h) {
        // lifting
        {
            var q = pi;
            const e = q + w;
            if (y >= 3 and y + 3 < h) {
                while (q < e) : (q += scale) {
                    const a = at(p, q - s) + at(p, q + s);
                    const b = at(p, q - s3) + at(p, q + s3);
                    put(p, q, at(p, q) - (((a << 3) + a - b + 16) >> 5));
                }
            } else if (y < h) {
                const has1 = y + 1 < h;
                const has3 = y + 3 < h;
                while (q < e) : (q += scale) {
                    const v1 = if (has1) at(p, q + s) else 0;
                    const v3 = if (has3) at(p, q + s3) else 0;
                    const a = (if (y >= 1) at(p, q - s) else 0) + v1;
                    const b = (if (y >= 3) at(p, q - s3) else 0) + v3;
                    put(p, q, at(p, q) - (((a << 3) + a - b + 16) >> 5));
                }
            }
        }
        // interpolation
        {
            var q = pi - s3;
            const e = q + w;
            if (y >= 6 and y < h) {
                while (q < e) : (q += scale) {
                    const a = at(p, q - s) + at(p, q + s);
                    const b = at(p, q - s3) + at(p, q + s3);
                    put(p, q, at(p, q) + (((a << 3) + a - b + 8) >> 4));
                }
            } else if (y >= 3) {
                const d1 = if (y - 2 < h) s else -s;
                while (q < e) : (q += scale) {
                    const a = at(p, q - s) + at(p, q + d1);
                    put(p, q, at(p, q) + ((a + 1) >> 1));
                }
            }
        }
        y += 2;
        pi += s + s;
    }
}

fn filterBh(p: []i16, w: isize, h: isize, rowsize_in: isize, scale: isize) void {
    var y: isize = 0;
    const s = scale;
    const s3 = s + s + s;
    const rowsize = rowsize_in * scale;
    var pi: isize = 0;
    while (y < h) {
        var q = pi;
        const e = pi + w;
        var a0: i32 = 0;
        var a1: i32 = 0;
        var a2: i32 = 0;
        var a3: i32 = 0;
        var b0: i32 = 0;
        var b1: i32 = 0;
        var b2: i32 = 0;
        var b3: i32 = 0;
        if (q < e) {
            if (q + s < e) a2 = at(p, q + s);
            if (q + s3 < e) a3 = at(p, q + s3);
            b3 = at(p, q) - ((((a1 + a2) << 3) + (a1 + a2) - a0 - a3 + 16) >> 5);
            b2 = b3;
            put(p, q, b3);
            q += s + s;
        }
        if (q < e) {
            a0 = a1;
            a1 = a2;
            a2 = a3;
            if (q + s3 < e) a3 = at(p, q + s3);
            b3 = at(p, q) - ((((a1 + a2) << 3) + (a1 + a2) - a0 - a3 + 16) >> 5);
            put(p, q, b3);
            q += s + s;
        }
        if (q < e) {
            b1 = b2;
            b2 = b3;
            a0 = a1;
            a1 = a2;
            a2 = a3;
            if (q + s3 < e) a3 = at(p, q + s3);
            b3 = at(p, q) - ((((a1 + a2) << 3) + (a1 + a2) - a0 - a3 + 16) >> 5);
            put(p, q, b3);
            put(p, q - s3, at(p, q - s3) + ((b1 + b2 + 1) >> 1));
            q += s + s;
        }
        while (q + s3 < e) : (q += s + s) {
            a0 = a1;
            a1 = a2;
            a2 = a3;
            a3 = at(p, q + s3);
            b0 = b1;
            b1 = b2;
            b2 = b3;
            b3 = at(p, q) - ((((a1 + a2) << 3) + (a1 + a2) - a0 - a3 + 16) >> 5);
            put(p, q, b3);
            put(p, q - s3, at(p, q - s3) + ((((b1 + b2) << 3) + (b1 + b2) - b0 - b3 + 8) >> 4));
        }
        while (q < e) : (q += s + s) {
            a0 = a1;
            a1 = a2;
            a2 = a3;
            a3 = 0;
            b0 = b1;
            b1 = b2;
            b2 = b3;
            b3 = at(p, q) - ((((a1 + a2) << 3) + (a1 + a2) - a0 - a3 + 16) >> 5);
            put(p, q, b3);
            put(p, q - s3, at(p, q - s3) + ((((b1 + b2) << 3) + (b1 + b2) - b0 - b3 + 8) >> 4));
        }
        while (q - s3 < e) : (q += s + s) {
            b0 = b1;
            b1 = b2;
            b2 = b3;
            if (q - s3 >= pi) put(p, q - s3, at(p, q - s3) + ((b1 + b2 + 1) >> 1));
        }
        y += scale;
        pi += rowsize;
    }
}

/// An 8-bit gray or RGB image, rows bottom-up.
pub const Pixmap = struct {
    w: u32,
    h: u32,
    gray: bool,
    data: []u8, // w*h (gray) or w*h*3 (RGB)
};

/// State shared by the BG44 (or FG44) chunks of one page: each refines the same coefficients.
const Iw44 = struct {
    y: IwMap = undefined,
    cb: IwMap = undefined,
    cr: IwMap = undefined,
    yc: IwCodec = undefined,
    cbc: IwCodec = undefined,
    crc: IwCodec = undefined,
    started: bool = false,
    color: bool = false,
    crcb_delay: i32 = 0,
    crcb_half: bool = false,
    cslice: i32 = 0,
    cserial: u32 = 0,

    fn chunk(s: *Iw44, a: Allocator, data: []const u8) Error!void {
        if (data.len < 2) return error.Corrupt;
        const serial = data[0];
        const slices = data[1];
        if (serial != s.cserial) return error.Corrupt;
        var pos: usize = 2;
        if (serial == 0) {
            if (data.len < 9) return error.Corrupt;
            const major = data[2];
            const minor = data[3];
            if (major & 0x7f != 1 or minor > 2) return error.Unsupported;
            const w: u32 = std.mem.readInt(u16, data[4..6], .big);
            const h: u32 = std.mem.readInt(u16, data[6..8], .big);
            pos = 8;
            var delay: u8 = 0;
            if (minor >= 2) {
                delay = data[8];
                pos = 9;
            }
            if (w == 0 or h == 0) return error.Corrupt;
            s.crcb_delay = if (minor >= 2) delay & 0x7f else 0;
            s.crcb_half = minor >= 2 and delay & 0x80 == 0;
            s.color = major & 0x80 == 0;
            s.y = try IwMap.init(a, w, h);
            s.yc = IwCodec.init(&s.y);
            if (s.color) {
                s.cb = try IwMap.init(a, w, h);
                s.cr = try IwMap.init(a, w, h);
                s.cbc = IwCodec.init(&s.cb);
                s.crc = IwCodec.init(&s.cr);
            }
            s.started = true;
        }
        if (!s.started) return error.Corrupt;
        var zp = Zp.init(data[pos..]);
        const nslices = s.cslice + slices;
        var flag = true;
        while (flag and s.cslice < nslices) : (s.cslice += 1) {
            flag = s.yc.slice(&zp);
            if (s.color and s.crcb_delay <= s.cslice) {
                flag = s.cbc.slice(&zp) or flag;
                flag = s.crc.slice(&zp) or flag;
            }
        }
        s.cserial += 1;
    }

    /// The decoded image in `a`; reconstruction buffers come from `scratch`.
    fn pixmap(s: *Iw44, a: Allocator, scratch: Allocator) Error!Pixmap {
        const w = s.y.iw;
        const h = s.y.ih;
        const n = w * h;
        const out = try a.alloc(u8, if (s.color) n * 3 else n);
        const signed = std.mem.bytesAsSlice(i8, out);
        if (!s.color) {
            try s.y.image(scratch, signed, 1, false);
            for (out, signed) |*v, x| v.* = @intCast(127 - @as(i32, x));
            return .{ .w = w, .h = h, .gray = true, .data = out };
        }
        // Y, Cb, Cr interleaved in `out`, then converted in place
        try s.y.image(scratch, signed, 3, false);
        try s.cb.image(scratch, signed[1..], 3, s.crcb_half);
        try s.cr.image(scratch, signed[2..], 3, s.crcb_half);
        for (0..n) |i| {
            const y: i32 = signed[i * 3];
            const b: i32 = signed[i * 3 + 1];
            const r: i32 = signed[i * 3 + 2];
            const t1 = b >> 2;
            const t2 = r + (r >> 1);
            const t3 = y + 128 - t1;
            out[i * 3] = @intCast(std.math.clamp(y + 128 + t2, 0, 255));
            out[i * 3 + 1] = @intCast(std.math.clamp(t3 - (t2 >> 1), 0, 255));
            out[i * 3 + 2] = @intCast(std.math.clamp(t3 + (b << 1), 0, 255));
        }
        return .{ .w = w, .h = h, .gray = false, .data = out };
    }
};

// ----------------------------------------------------------------------------------------------- Page

pub const Palette = struct {
    colors: [][3]u8, // RGB
    indices: []u16, // per blit, may be empty
};

fn decodePalette(a: Allocator, data: []const u8) Error!Palette {
    if (data.len < 3) return error.Corrupt;
    const version = data[0];
    if (version & 0x7f != 0) return error.Unsupported;
    const n: usize = std.mem.readInt(u16, data[1..3], .big);
    if (data.len < 3 + n * 3) return error.Corrupt;
    const colors = try a.alloc([3]u8, n);
    for (colors, 0..) |*c, i| {
        const p = data[3 + i * 3 ..][0..3]; // stored B, G, R
        c.* = .{ p[2], p[1], p[0] };
    }
    var indices: []u16 = &.{};
    if (version & 0x80 != 0) {
        const pos = 3 + n * 3;
        if (data.len < pos + 3) return error.Corrupt;
        const count = std.mem.readInt(u24, data[pos..][0..3], .big);
        const raw = try bzz(a, data[pos + 3 ..]);
        if (raw.len < count * 2) return error.Corrupt;
        indices = try a.alloc(u16, count);
        for (indices, 0..) |*x, i| {
            x.* = std.mem.readInt(u16, raw[i * 2 ..][0..2], .big);
            if (x.* >= n) return error.Corrupt;
        }
    }
    return .{ .colors = colors, .indices = indices };
}

/// JPEG decoding is the platform's business (ImageIO): RGB, w*h*3 bytes, rows bottom-up like every Pixmap.
pub const JpegFn = *const fn (a: Allocator, data: []const u8) ?Pixmap;

pub const Page = struct {
    arena: std.heap.ArenaAllocator,
    info: PageInfo,
    mask: ?Jb2 = null,
    palette: ?Palette = null,
    bg: ?Pixmap = null,
    fg: ?Pixmap = null,
    text: ?Chunk = null, // TXTa, or TXTz still compressed: see `pageText`

    pub fn deinit(p: *Page) void {
        p.arena.deinit();
    }

    /// True when every layer is gray, so a one-channel render loses nothing.
    pub fn isGray(p: *const Page) bool {
        if (p.bg) |b| if (!b.gray) return false;
        if (p.fg) |f| if (!f.gray) return false;
        if (p.palette) |pal| for (pal.colors) |c| if (c[0] != c[1] or c[1] != c[2]) return false;
        return true;
    }
};

pub fn decodePage(gpa: Allocator, doc: *Document, index: usize, jpeg: ?JpegFn) Error!Page {
    const info = doc.pages[index];
    var page = Page{ .arena = std.heap.ArenaAllocator.init(gpa), .info = info };
    errdefer page.deinit();
    const a = page.arena.allocator();
    // IW44 coefficients and reconstruction buffers: freed on return, only the pixmaps stay
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const sa = scratch.allocator();
    var inherited: ?*const Dict = null;
    var bg = Iw44{};
    var fg = Iw44{};
    var it = info.form.children();
    while (it.next()) |c| {
        if (c.is("INCL")) {
            const ci = doc.findComponent(trim(c.data)) orelse continue;
            if (try doc.dict(ci)) |d| inherited = d;
        } else if (c.is("Djbz")) {
            const d = try a.create(Dict);
            d.* = try decodeJb2Dict(a, c.data, inherited);
            inherited = d;
        } else if (c.is("Sjbz")) {
            page.mask = try decodeJb2(a, c.data, inherited, info.version);
        } else if (c.is("Smmr")) {
            return error.Unsupported;
        } else if (c.is("FGbz")) {
            page.palette = try decodePalette(a, c.data);
        } else if (c.is("BG44")) {
            try bg.chunk(sa, c.data);
        } else if (c.is("FG44")) {
            try fg.chunk(sa, c.data);
        } else if (c.is("BGjp") or c.is("FGjp")) {
            if (jpeg) |f| if (f(a, c.data)) |pm| {
                if (c.is("BGjp")) page.bg = pm else page.fg = pm;
            };
        } else if (c.is("TXTa") or c.is("TXTz")) {
            page.text = c;
        }
    }
    if (bg.started) page.bg = try bg.pixmap(a, sa);
    if (fg.started) page.fg = try fg.pixmap(a, sa);
    return page;
}

/// The hidden text layer: 24-bit length, UTF-8 text, then the zone tree.
pub fn pageText(a: Allocator, page: *const Page) Error![]const u8 {
    const c = page.text orelse return "";
    const raw = if (c.is("TXTz")) try bzz(a, c.data) else c.data;
    if (raw.len < 3) return "";
    const n = std.mem.readInt(u24, raw[0..3], .big);
    return raw[3..][0..@min(n, raw.len - 3)];
}

// --------------------------------------------------------------------------------------------- Render

/// The integer reduction of a layer: the `r` with ceil(page / r) == layer size, else the nearest ratio.
fn reduction(page_w: u32, page_h: u32, w: u32, h: u32) f64 {
    var r: u32 = 1;
    while (r <= 12) : (r += 1) {
        if ((page_w + r - 1) / r == w and (page_h + r - 1) / r == h) return @floatFromInt(r);
    }
    return @as(f64, @floatFromInt(page_w)) / @as(f64, @floatFromInt(@max(w, 1)));
}

/// Precomputed bilinear source positions for one axis of a layer resampled to `tw` output pixels.
const Axis = struct {
    i0: []u32,
    i1: []u32,
    t: []u8, // weight of i1, 0..256 scaled to 0..255

    fn init(a: Allocator, out_n: u32, page_n: u32, layer_n: u32, red: f64) Error!Axis {
        const ax = Axis{ .i0 = try a.alloc(u32, out_n), .i1 = try a.alloc(u32, out_n), .t = try a.alloc(u8, out_n) };
        const k = @as(f64, @floatFromInt(page_n)) / @as(f64, @floatFromInt(out_n));
        const maxf: f64 = @floatFromInt(layer_n - 1);
        for (0..out_n) |o| {
            const pos = std.math.clamp(((@as(f64, @floatFromInt(o)) + 0.5) * k) / red - 0.5, 0, maxf);
            const p0: u32 = @intFromFloat(pos);
            ax.i0[o] = p0;
            ax.i1[o] = @min(p0 + 1, layer_n - 1);
            ax.t[o] = @intFromFloat((pos - @as(f64, @floatFromInt(p0))) * 255 + 0.5);
        }
        return ax;
    }
};

/// Resample a layer to tw x th, top-down, `px` bytes per pixel: 1 gray, 3 RGB, 4 RGBX.
fn resampleLayer(a: Allocator, pm: *const Pixmap, page_w: u32, page_h: u32, tw: u32, th: u32, px: u32, out: []u8) Error!void {
    const red = reduction(page_w, page_h, pm.w, pm.h);
    const ax = try Axis.init(a, tw, page_w, pm.w, red);
    const ay = try Axis.init(a, th, page_h, pm.h, red);
    const sch: u32 = if (pm.gray) 1 else 3;
    const nc: u32 = @min(px, 3);
    for (0..th) |oy| {
        // output rows count from the top, layer rows from the bottom
        const fy = th - 1 - oy;
        const ty: u32 = ay.t[fy];
        const row0 = pm.data[ay.i0[fy] * pm.w * sch ..];
        const row1 = pm.data[ay.i1[fy] * pm.w * sch ..];
        const dst = out[oy * tw * px ..];
        for (0..tw) |ox| {
            const x0 = ax.i0[ox] * sch;
            const x1 = ax.i1[ox] * sch;
            const tx: u32 = ax.t[ox];
            var k: u32 = 0;
            while (k < nc) : (k += 1) {
                const kk = if (sch == 1) 0 else k;
                const top = @as(u32, row0[x0 + kk]) * (255 - tx) + @as(u32, row0[x1 + kk]) * tx;
                const bot = @as(u32, row1[x0 + kk]) * (255 - tx) + @as(u32, row1[x1 + kk]) * tx;
                dst[ox * px + k] = @intCast((top * (255 - ty) + bot * ty + 255 * 255 / 2) / (255 * 255));
            }
            if (px == 4) dst[ox * px + 3] = 255;
        }
    }
}

/// Composite the page at tw x th pixels (tw <= page width), rows top-down, `px` bytes per pixel:
/// 1 gray (only if `page.isGray()`), 3 RGB, 4 RGBX. The mask is area-averaged, so text keeps its
/// weight at any reduction.
pub fn render(gpa: Allocator, page: *const Page, tw: u32, th: u32, px: u32, out: []u8) Error!void {
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const pw = page.info.width;
    const ph = page.info.height;
    const nc: u32 = @min(px, 3);
    std.debug.assert(out.len >= tw * th * px);
    std.debug.assert(px != 1 or page.isGray());

    if (page.bg) |*bg| {
        try resampleLayer(a, bg, pw, ph, tw, th, px, out);
    } else @memset(out[0 .. tw * th * px], 255);

    const mask = page.mask orelse return;
    if (mask.width != pw or mask.height != ph) return;

    // coverage: black source pixels per output pixel
    const xmap = try a.alloc(u32, pw);
    const ymap = try a.alloc(u32, ph); // source row (bottom-up) -> output row (top-down)
    const cntx = try a.alloc(u32, tw);
    const cnty = try a.alloc(u32, th);
    @memset(cntx, 0);
    @memset(cnty, 0);
    for (xmap, 0..) |*m, x| {
        m.* = @intCast(@as(u64, x) * tw / pw);
        cntx[m.*] += 1;
    }
    for (ymap, 0..) |*m, y| {
        m.* = @intCast(@as(u64, ph - 1 - y) * th / ph);
        cnty[m.*] += 1;
    }
    // Sweep source scanlines. A generation per x prevents overlapping blits from counting
    // the same source pixel twice, without allocating a full-resolution bitmap.
    const cov = try a.alloc(u32, tw);
    @memset(cov, 0);
    const multi = if (page.palette) |p| p.colors.len > 1 and p.indices.len == mask.blits.len and page.fg == null else false;
    const sums: [][3]u64 = if (multi) try a.alloc([3]u64, tw) else &.{};
    @memset(sums, .{ 0, 0, 0 });
    const seen = try a.alloc(u32, pw);
    @memset(seen, 0);
    const colors: []u16 = if (multi) try a.alloc(u16, pw) else &.{};
    const order = try a.alloc(usize, mask.blits.len);
    for (order, 0..) |*index, i| index.* = i;
    const ByBottom = struct {
        fn less(blits: []const Blit, lhs: usize, rhs: usize) bool {
            return blits[lhs].bottom < blits[rhs].bottom;
        }
    };
    std.mem.sort(usize, order, mask.blits, ByBottom.less);
    var active: std.ArrayList(usize) = .empty;
    var next: usize = 0;
    var fg: []u8 = &.{};
    if (page.fg) |*f| {
        fg = try a.alloc(u8, @as(usize, tw) * th * px);
        try resampleLayer(a, f, pw, ph, tw, th, px, fg);
    }
    const default: [3]u8 = if (page.palette) |p| (if (p.colors.len > 0) p.colors[0] else .{ 0, 0, 0 }) else .{ 0, 0, 0 };
    for (0..ph) |y| {
        var count: usize = 0;
        for (active.items) |bi| {
            const b = mask.blits[bi];
            if (@as(i64, b.bottom) + mask.shapes[b.shapeno].h > y) {
                active.items[count] = bi;
                count += 1;
            }
        }
        active.shrinkRetainingCapacity(count);
        var added = false;
        while (next < order.len and mask.blits[order[next]].bottom <= @as(i64, @intCast(y))) : (next += 1) {
            const bi = order[next];
            const b = mask.blits[bi];
            if (b.shapeno >= mask.shapes.len or @as(i64, b.bottom) + mask.shapes[b.shapeno].h <= y) continue;
            try active.append(a, bi);
            added = true;
        }
        // Preserve JB2 painting order when differently colored shapes overlap.
        if (multi and added) std.mem.sort(usize, active.items, {}, std.sort.asc(usize));
        const oy = ymap[y];
        for (active.items) |bi| {
            const b = mask.blits[bi];
            const shape = mask.shapes[b.shapeno];
            const c_lo: usize = @intCast(@max(0, -@as(i64, b.left)));
            const c_hi: usize = @intCast(std.math.clamp(@as(i64, pw) - b.left, 0, shape.w));
            if (c_lo >= c_hi) continue;
            const r: usize = @intCast(@as(i64, @intCast(y)) - b.bottom);
            const src = shape.data[shape.border + r * shape.stride() ..][c_lo..c_hi];
            for (src, c_lo..) |ink, c| {
                if (ink == 0) continue;
                const x: usize = @intCast(@as(i64, b.left) + @as(i64, @intCast(c)));
                const ox = xmap[x];
                if (seen[x] != y + 1) {
                    seen[x] = @intCast(y + 1);
                    cov[ox] += 1;
                } else if (multi) {
                    const old = page.palette.?.colors[colors[x]];
                    for (0..3) |k| sums[ox][k] -= old[k];
                }
                if (multi) {
                    colors[x] = page.palette.?.indices[bi];
                    const color = page.palette.?.colors[colors[x]];
                    for (0..3) |k| sums[ox][k] += color[k];
                }
            }
        }
        if (y + 1 < ph and ymap[y + 1] == oy) continue;
        for (0..tw) |ox| {
            const c = cov[ox];
            if (c == 0) continue;
            const area: u64 = @as(u64, cntx[ox]) * cnty[oy];
            const o = (@as(usize, oy) * tw + ox) * px;
            for (0..nc) |k| {
                const ink: u64 = if (multi) sums[ox][k] else @as(u64, if (fg.len > 0) fg[o + k] else default[k]) * c;
                out[o + k] = @intCast((@as(u64, out[o + k]) * (area - c) + ink + area / 2) / area);
            }
        }
        @memset(cov, 0);
        @memset(sums, .{ 0, 0, 0 });
    }
}

/// The mask alone at full resolution, rows top-down, 1 = black. For checking against `ddjvu -mode=mask`.
pub fn renderMask(a: Allocator, page: *const Page) Error![]u8 {
    const pw = page.info.width;
    const ph = page.info.height;
    const out = try a.alloc(u8, pw * ph);
    @memset(out, 0);
    const mask = page.mask orelse return out;
    for (mask.blits) |b| {
        if (b.shapeno >= mask.shapes.len) continue;
        const s = mask.shapes[b.shapeno];
        for (0..s.h) |r| {
            const y = b.bottom + @as(i32, @intCast(r));
            if (y < 0 or y >= ph) continue;
            const row = out[(ph - 1 - @as(u32, @intCast(y))) * pw ..][0..pw];
            const src = s.data[s.border + r * s.stride() ..][0..s.w];
            for (src, 0..) |v, c| {
                const x = b.left + @as(i32, @intCast(c));
                if (v != 0 and x >= 0 and x < pw) row[@intCast(x)] = 1;
            }
        }
    }
    return out;
}

// ------------------------------------------------------------------------------------------------ tables

const zp_table = [256][4]u16{
    .{ 0x8000, 0x0000, 84, 145 },
    .{ 0x8000, 0x0000, 3, 4 },
    .{ 0x8000, 0x0000, 4, 3 },
    .{ 0x6bbd, 0x10a5, 5, 1 },
    .{ 0x6bbd, 0x10a5, 6, 2 },
    .{ 0x5d45, 0x1f28, 7, 3 },
    .{ 0x5d45, 0x1f28, 8, 4 },
    .{ 0x51b9, 0x2bd3, 9, 5 },
    .{ 0x51b9, 0x2bd3, 10, 6 },
    .{ 0x4813, 0x36e3, 11, 7 },
    .{ 0x4813, 0x36e3, 12, 8 },
    .{ 0x3fd5, 0x408c, 13, 9 },
    .{ 0x3fd5, 0x408c, 14, 10 },
    .{ 0x38b1, 0x48fd, 15, 11 },
    .{ 0x38b1, 0x48fd, 16, 12 },
    .{ 0x3275, 0x505d, 17, 13 },
    .{ 0x3275, 0x505d, 18, 14 },
    .{ 0x2cfd, 0x56d0, 19, 15 },
    .{ 0x2cfd, 0x56d0, 20, 16 },
    .{ 0x2825, 0x5c71, 21, 17 },
    .{ 0x2825, 0x5c71, 22, 18 },
    .{ 0x23ab, 0x615b, 23, 19 },
    .{ 0x23ab, 0x615b, 24, 20 },
    .{ 0x1f87, 0x65a5, 25, 21 },
    .{ 0x1f87, 0x65a5, 26, 22 },
    .{ 0x1bbb, 0x6962, 27, 23 },
    .{ 0x1bbb, 0x6962, 28, 24 },
    .{ 0x1845, 0x6ca2, 29, 25 },
    .{ 0x1845, 0x6ca2, 30, 26 },
    .{ 0x1523, 0x6f74, 31, 27 },
    .{ 0x1523, 0x6f74, 32, 28 },
    .{ 0x1253, 0x71e6, 33, 29 },
    .{ 0x1253, 0x71e6, 34, 30 },
    .{ 0x0fcf, 0x7404, 35, 31 },
    .{ 0x0fcf, 0x7404, 36, 32 },
    .{ 0x0d95, 0x75d6, 37, 33 },
    .{ 0x0d95, 0x75d6, 38, 34 },
    .{ 0x0b9d, 0x7768, 39, 35 },
    .{ 0x0b9d, 0x7768, 40, 36 },
    .{ 0x09e3, 0x78c2, 41, 37 },
    .{ 0x09e3, 0x78c2, 42, 38 },
    .{ 0x0861, 0x79ea, 43, 39 },
    .{ 0x0861, 0x79ea, 44, 40 },
    .{ 0x0711, 0x7ae7, 45, 41 },
    .{ 0x0711, 0x7ae7, 46, 42 },
    .{ 0x05f1, 0x7bbe, 47, 43 },
    .{ 0x05f1, 0x7bbe, 48, 44 },
    .{ 0x04f9, 0x7c75, 49, 45 },
    .{ 0x04f9, 0x7c75, 50, 46 },
    .{ 0x0425, 0x7d0f, 51, 47 },
    .{ 0x0425, 0x7d0f, 52, 48 },
    .{ 0x0371, 0x7d91, 53, 49 },
    .{ 0x0371, 0x7d91, 54, 50 },
    .{ 0x02d9, 0x7dfe, 55, 51 },
    .{ 0x02d9, 0x7dfe, 56, 52 },
    .{ 0x0259, 0x7e5a, 57, 53 },
    .{ 0x0259, 0x7e5a, 58, 54 },
    .{ 0x01ed, 0x7ea6, 59, 55 },
    .{ 0x01ed, 0x7ea6, 60, 56 },
    .{ 0x0193, 0x7ee6, 61, 57 },
    .{ 0x0193, 0x7ee6, 62, 58 },
    .{ 0x0149, 0x7f1a, 63, 59 },
    .{ 0x0149, 0x7f1a, 64, 60 },
    .{ 0x010b, 0x7f45, 65, 61 },
    .{ 0x010b, 0x7f45, 66, 62 },
    .{ 0x00d5, 0x7f6b, 67, 63 },
    .{ 0x00d5, 0x7f6b, 68, 64 },
    .{ 0x00a5, 0x7f8d, 69, 65 },
    .{ 0x00a5, 0x7f8d, 70, 66 },
    .{ 0x007b, 0x7faa, 71, 67 },
    .{ 0x007b, 0x7faa, 72, 68 },
    .{ 0x0057, 0x7fc3, 73, 69 },
    .{ 0x0057, 0x7fc3, 74, 70 },
    .{ 0x003b, 0x7fd7, 75, 71 },
    .{ 0x003b, 0x7fd7, 76, 72 },
    .{ 0x0023, 0x7fe7, 77, 73 },
    .{ 0x0023, 0x7fe7, 78, 74 },
    .{ 0x0013, 0x7ff2, 79, 75 },
    .{ 0x0013, 0x7ff2, 80, 76 },
    .{ 0x0007, 0x7ffa, 81, 77 },
    .{ 0x0007, 0x7ffa, 82, 78 },
    .{ 0x0001, 0x7fff, 81, 79 },
    .{ 0x0001, 0x7fff, 82, 80 },
    .{ 0x5695, 0x0000, 9, 85 },
    .{ 0x24ee, 0x0000, 86, 226 },
    .{ 0x8000, 0x0000, 5, 6 },
    .{ 0x0d30, 0x0000, 88, 176 },
    .{ 0x481a, 0x0000, 89, 143 },
    .{ 0x0481, 0x0000, 90, 138 },
    .{ 0x3579, 0x0000, 91, 141 },
    .{ 0x017a, 0x0000, 92, 112 },
    .{ 0x24ef, 0x0000, 93, 135 },
    .{ 0x007b, 0x0000, 94, 104 },
    .{ 0x1978, 0x0000, 95, 133 },
    .{ 0x0028, 0x0000, 96, 100 },
    .{ 0x10ca, 0x0000, 97, 129 },
    .{ 0x000d, 0x0000, 82, 98 },
    .{ 0x0b5d, 0x0000, 99, 127 },
    .{ 0x0034, 0x0000, 76, 72 },
    .{ 0x078a, 0x0000, 101, 125 },
    .{ 0x00a0, 0x0000, 70, 102 },
    .{ 0x050f, 0x0000, 103, 123 },
    .{ 0x0117, 0x0000, 66, 60 },
    .{ 0x0358, 0x0000, 105, 121 },
    .{ 0x01ea, 0x0000, 106, 110 },
    .{ 0x0234, 0x0000, 107, 119 },
    .{ 0x0144, 0x0000, 66, 108 },
    .{ 0x0173, 0x0000, 109, 117 },
    .{ 0x0234, 0x0000, 60, 54 },
    .{ 0x00f5, 0x0000, 111, 115 },
    .{ 0x0353, 0x0000, 56, 48 },
    .{ 0x00a1, 0x0000, 69, 113 },
    .{ 0x05c5, 0x0000, 114, 134 },
    .{ 0x011a, 0x0000, 65, 59 },
    .{ 0x03cf, 0x0000, 116, 132 },
    .{ 0x01aa, 0x0000, 61, 55 },
    .{ 0x0285, 0x0000, 118, 130 },
    .{ 0x0286, 0x0000, 57, 51 },
    .{ 0x01ab, 0x0000, 120, 128 },
    .{ 0x03d3, 0x0000, 53, 47 },
    .{ 0x011a, 0x0000, 122, 126 },
    .{ 0x05c5, 0x0000, 49, 41 },
    .{ 0x00ba, 0x0000, 124, 62 },
    .{ 0x08ad, 0x0000, 43, 37 },
    .{ 0x007a, 0x0000, 72, 66 },
    .{ 0x0ccc, 0x0000, 39, 31 },
    .{ 0x01eb, 0x0000, 60, 54 },
    .{ 0x1302, 0x0000, 33, 25 },
    .{ 0x02e6, 0x0000, 56, 50 },
    .{ 0x1b81, 0x0000, 29, 131 },
    .{ 0x045e, 0x0000, 52, 46 },
    .{ 0x24ef, 0x0000, 23, 17 },
    .{ 0x0690, 0x0000, 48, 40 },
    .{ 0x2865, 0x0000, 23, 15 },
    .{ 0x09de, 0x0000, 42, 136 },
    .{ 0x3987, 0x0000, 137, 7 },
    .{ 0x0dc8, 0x0000, 38, 32 },
    .{ 0x2c99, 0x0000, 21, 139 },
    .{ 0x10ca, 0x0000, 140, 172 },
    .{ 0x3b5f, 0x0000, 15, 9 },
    .{ 0x0b5d, 0x0000, 142, 170 },
    .{ 0x5695, 0x0000, 9, 85 },
    .{ 0x078a, 0x0000, 144, 168 },
    .{ 0x8000, 0x0000, 141, 248 },
    .{ 0x050f, 0x0000, 146, 166 },
    .{ 0x24ee, 0x0000, 147, 247 },
    .{ 0x0358, 0x0000, 148, 164 },
    .{ 0x0d30, 0x0000, 149, 197 },
    .{ 0x0234, 0x0000, 150, 162 },
    .{ 0x0481, 0x0000, 151, 95 },
    .{ 0x0173, 0x0000, 152, 160 },
    .{ 0x017a, 0x0000, 153, 173 },
    .{ 0x00f5, 0x0000, 154, 158 },
    .{ 0x007b, 0x0000, 155, 165 },
    .{ 0x00a1, 0x0000, 70, 156 },
    .{ 0x0028, 0x0000, 157, 161 },
    .{ 0x011a, 0x0000, 66, 60 },
    .{ 0x000d, 0x0000, 81, 159 },
    .{ 0x01aa, 0x0000, 62, 56 },
    .{ 0x0034, 0x0000, 75, 71 },
    .{ 0x0286, 0x0000, 58, 52 },
    .{ 0x00a0, 0x0000, 69, 163 },
    .{ 0x03d3, 0x0000, 54, 48 },
    .{ 0x0117, 0x0000, 65, 59 },
    .{ 0x05c5, 0x0000, 50, 42 },
    .{ 0x01ea, 0x0000, 167, 171 },
    .{ 0x08ad, 0x0000, 44, 38 },
    .{ 0x0144, 0x0000, 65, 169 },
    .{ 0x0ccc, 0x0000, 40, 32 },
    .{ 0x0234, 0x0000, 59, 53 },
    .{ 0x1302, 0x0000, 34, 26 },
    .{ 0x0353, 0x0000, 55, 47 },
    .{ 0x1b81, 0x0000, 30, 174 },
    .{ 0x05c5, 0x0000, 175, 193 },
    .{ 0x24ef, 0x0000, 24, 18 },
    .{ 0x03cf, 0x0000, 177, 191 },
    .{ 0x2b74, 0x0000, 178, 222 },
    .{ 0x0285, 0x0000, 179, 189 },
    .{ 0x201d, 0x0000, 180, 218 },
    .{ 0x01ab, 0x0000, 181, 187 },
    .{ 0x1715, 0x0000, 182, 216 },
    .{ 0x011a, 0x0000, 183, 185 },
    .{ 0x0fb7, 0x0000, 184, 214 },
    .{ 0x00ba, 0x0000, 69, 61 },
    .{ 0x0a67, 0x0000, 186, 212 },
    .{ 0x01eb, 0x0000, 59, 53 },
    .{ 0x06e7, 0x0000, 188, 210 },
    .{ 0x02e6, 0x0000, 55, 49 },
    .{ 0x0496, 0x0000, 190, 208 },
    .{ 0x045e, 0x0000, 51, 45 },
    .{ 0x030d, 0x0000, 192, 206 },
    .{ 0x0690, 0x0000, 47, 39 },
    .{ 0x0206, 0x0000, 194, 204 },
    .{ 0x09de, 0x0000, 41, 195 },
    .{ 0x0155, 0x0000, 196, 202 },
    .{ 0x0dc8, 0x0000, 37, 31 },
    .{ 0x00e1, 0x0000, 198, 200 },
    .{ 0x2b74, 0x0000, 199, 243 },
    .{ 0x0094, 0x0000, 72, 64 },
    .{ 0x201d, 0x0000, 201, 239 },
    .{ 0x0188, 0x0000, 62, 56 },
    .{ 0x1715, 0x0000, 203, 237 },
    .{ 0x0252, 0x0000, 58, 52 },
    .{ 0x0fb7, 0x0000, 205, 235 },
    .{ 0x0383, 0x0000, 54, 48 },
    .{ 0x0a67, 0x0000, 207, 233 },
    .{ 0x0547, 0x0000, 50, 44 },
    .{ 0x06e7, 0x0000, 209, 231 },
    .{ 0x07e2, 0x0000, 46, 38 },
    .{ 0x0496, 0x0000, 211, 229 },
    .{ 0x0bc0, 0x0000, 40, 34 },
    .{ 0x030d, 0x0000, 213, 227 },
    .{ 0x1178, 0x0000, 36, 28 },
    .{ 0x0206, 0x0000, 215, 225 },
    .{ 0x19da, 0x0000, 30, 22 },
    .{ 0x0155, 0x0000, 217, 223 },
    .{ 0x24ef, 0x0000, 26, 16 },
    .{ 0x00e1, 0x0000, 219, 221 },
    .{ 0x320e, 0x0000, 20, 220 },
    .{ 0x0094, 0x0000, 71, 63 },
    .{ 0x432a, 0x0000, 14, 8 },
    .{ 0x0188, 0x0000, 61, 55 },
    .{ 0x447d, 0x0000, 14, 224 },
    .{ 0x0252, 0x0000, 57, 51 },
    .{ 0x5ece, 0x0000, 8, 2 },
    .{ 0x0383, 0x0000, 53, 47 },
    .{ 0x8000, 0x0000, 228, 87 },
    .{ 0x0547, 0x0000, 49, 43 },
    .{ 0x481a, 0x0000, 230, 246 },
    .{ 0x07e2, 0x0000, 45, 37 },
    .{ 0x3579, 0x0000, 232, 244 },
    .{ 0x0bc0, 0x0000, 39, 33 },
    .{ 0x24ef, 0x0000, 234, 238 },
    .{ 0x1178, 0x0000, 35, 27 },
    .{ 0x1978, 0x0000, 138, 236 },
    .{ 0x19da, 0x0000, 29, 21 },
    .{ 0x2865, 0x0000, 24, 16 },
    .{ 0x24ef, 0x0000, 25, 15 },
    .{ 0x3987, 0x0000, 240, 8 },
    .{ 0x320e, 0x0000, 19, 241 },
    .{ 0x2c99, 0x0000, 22, 242 },
    .{ 0x432a, 0x0000, 13, 7 },
    .{ 0x3b5f, 0x0000, 16, 10 },
    .{ 0x447d, 0x0000, 13, 245 },
    .{ 0x5695, 0x0000, 10, 2 },
    .{ 0x5ece, 0x0000, 7, 1 },
    .{ 0x8000, 0x0000, 244, 83 },
    .{ 0x8000, 0x0000, 249, 250 },
    .{ 0x5695, 0x0000, 10, 2 },
    .{ 0x481a, 0x0000, 89, 143 },
    .{ 0x481a, 0x0000, 230, 246 },
    .{ 0, 0, 0, 0 },
    .{ 0, 0, 0, 0 },
    .{ 0, 0, 0, 0 },
    .{ 0, 0, 0, 0 },
    .{ 0, 0, 0, 0 },
};
