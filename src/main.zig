const std = @import("std");
const Io = std.Io;
const djvu = @import("djvu.zig");

// ---------------------------------------------------------------- objc bridge
const id = ?*anyopaque;
const Class = ?*anyopaque;
const SEL = ?*anyopaque;
const IMP = *const fn () callconv(.c) void;
const CFTypeRef = ?*anyopaque;

extern "objc" fn objc_getClass(name: [*:0]const u8) Class;
extern "objc" fn sel_registerName(name: [*:0]const u8) SEL;
extern "objc" fn objc_msgSend() void;
extern "objc" fn objc_msgSend_stret() void;
extern "objc" fn objc_allocateClassPair(superclass: Class, name: [*:0]const u8, extra_bytes: usize) Class;
extern "objc" fn objc_registerClassPair(cls: Class) void;
extern "objc" fn class_addMethod(cls: Class, name: SEL, imp: IMP, types: [*:0]const u8) bool;

const NSRect = extern struct { x: f64, y: f64, w: f64, h: f64 };
const NSPoint = extern struct { x: f64, y: f64 };

/// Send `selector` to `target`. `Fn` is the C signature of the method, receiver and selector included.
fn send(comptime Fn: type, target: id, selector: [*:0]const u8, args: anytype) @typeInfo(Fn).@"fn".return_type.? {
    const Return = @typeInfo(Fn).@"fn".return_type.?;
    // Intel passes large structure results through a hidden pointer; its ObjC dispatcher
    // needs the matching entry point. Apple Silicon uses objc_msgSend for every result.
    const stret = @import("builtin").cpu.arch == .x86_64 and switch (@typeInfo(Return)) {
        .@"struct" => @sizeOf(Return) > 16,
        else => false,
    };
    const f: *const Fn = @ptrCast(if (stret) &objc_msgSend_stret else &objc_msgSend);
    return @call(.auto, f, .{ target, sel_registerName(selector) } ++ args);
}

fn class(name: [*:0]const u8) id {
    return objc_getClass(name) orelse @panic("class not found");
}

fn nsString(utf8: [*:0]const u8) id {
    return send(fn (id, SEL, [*:0]const u8) callconv(.c) id, class("NSString"), "stringWithUTF8String:", .{utf8});
}

fn nsStringN(utf8: []const u8) id {
    const s = send(fn (id, SEL) callconv(.c) id, class("NSString"), "alloc", .{});
    const r = send(fn (id, SEL, [*]const u8, usize, u64) callconv(.c) id, s, "initWithBytes:length:encoding:", .{ utf8.ptr, utf8.len, 4 }); // NSUTF8StringEncoding
    return send(fn (id, SEL) callconv(.c) id, r, "autorelease", .{});
}

fn addMethod(cls: Class, selector: [*:0]const u8, imp: anytype, types: [*:0]const u8) void {
    if (!class_addMethod(cls, sel_registerName(selector), @ptrCast(imp), types)) @panic("class_addMethod failed");
}

fn msg0(target: id, selector: [*:0]const u8) id {
    return send(fn (id, SEL) callconv(.c) id, target, selector, .{});
}

// ------------------------------------------------------- Core Foundation / Graphics
extern const kCFAllocatorDefault: CFTypeRef;
extern const kCGColorSpaceSRGB: CFTypeRef;
extern fn CFRelease(t: CFTypeRef) void;
extern fn CFStringCreateWithBytes(alloc: CFTypeRef, bytes: [*]const u8, len: isize, encoding: u32, external: bool) CFTypeRef;
extern fn CFURLCreateFromFileSystemRepresentation(alloc: CFTypeRef, path: [*]const u8, len: isize, is_dir: bool) CFTypeRef;
extern fn CFDataCreateWithBytesNoCopy(alloc: CFTypeRef, bytes: [*]const u8, len: isize, dealloc: CFTypeRef) CFTypeRef;
extern const kCFAllocatorNull: CFTypeRef;
extern fn CGColorSpaceCreateWithName(name: CFTypeRef) CFTypeRef;
extern fn CGColorSpaceCreateDeviceGray() CFTypeRef;
extern fn CGColorSpaceRelease(s: CFTypeRef) void;
extern fn CGDataProviderCreateWithData(info: ?*anyopaque, data: ?*const anyopaque, size: usize, release: ?*const fn (?*anyopaque, ?*const anyopaque, usize) callconv(.c) void) CFTypeRef;
extern fn CGDataProviderRelease(p: CFTypeRef) void;
extern fn CGImageCreate(w: usize, h: usize, bpc: usize, bpp: usize, bpr: usize, space: CFTypeRef, info: u32, provider: CFTypeRef, decode: ?*const f64, interpolate: bool, intent: i32) CFTypeRef;
extern fn CGImageRelease(img: CFTypeRef) void;
extern fn CGImageGetWidth(img: CFTypeRef) usize;
extern fn CGImageGetHeight(img: CFTypeRef) usize;
extern fn CGColorCreateSRGB(r: f64, g: f64, b: f64, a: f64) CFTypeRef;
extern fn CGImageSourceCreateWithData(data: CFTypeRef, opts: CFTypeRef) CFTypeRef;
extern fn CGImageSourceCreateImageAtIndex(src: CFTypeRef, index: usize, opts: CFTypeRef) CFTypeRef;
extern fn CGBitmapContextCreate(data: ?*anyopaque, w: usize, h: usize, bits: usize, bytes_per_row: usize, space: CFTypeRef, info: u32) CFTypeRef;
extern fn CGContextDrawImage(ctx: CFTypeRef, rect: NSRect, image: CFTypeRef) void;
extern fn CGContextRelease(ctx: CFTypeRef) void;
extern fn CGImageDestinationCreateWithURL(url: CFTypeRef, type: CFTypeRef, count: usize, opts: CFTypeRef) CFTypeRef;
extern fn CGImageDestinationAddImage(dst: CFTypeRef, image: CFTypeRef, props: CFTypeRef) void;
extern fn CGImageDestinationFinalize(dst: CFTypeRef) bool;
const kCFStringEncodingUTF8: u32 = 0x08000100;
const kCGImageAlphaNone: u32 = 0;
const kCGImageAlphaNoneSkipLast: u32 = 5;

fn cfstr(utf8: []const u8) CFTypeRef {
    return CFStringCreateWithBytes(kCFAllocatorDefault, utf8.ptr, @intCast(utf8.len), kCFStringEncodingUTF8, false) orelse @panic("not UTF-8");
}

extern const kCAGravityResize: id;
extern const kCAFilterTrilinear: id;
extern const kCAFilterLinear: id;

// ----------------------------------------------------------------------- GCD
extern var _dispatch_main_q: anyopaque; // what dispatch_get_main_queue() expands to
extern fn dispatch_get_global_queue(identifier: isize, flags: usize) *anyopaque;
extern fn dispatch_async_f(queue: *anyopaque, context: ?*anyopaque, work: *const fn (?*anyopaque) callconv(.c) void) void;
extern fn dispatch_time(when: u64, delta: i64) u64;
extern var _dispatch_source_type_timer: anyopaque;
extern fn dispatch_source_create(kind: *anyopaque, handle: usize, mask: usize, queue: *anyopaque) ?*anyopaque;
extern fn dispatch_source_set_event_handler_f(source: ?*anyopaque, handler: *const fn (?*anyopaque) callconv(.c) void) void;
extern fn dispatch_source_set_timer(source: ?*anyopaque, start: u64, interval: u64, leeway: u64) void;
extern fn dispatch_resume(object: ?*anyopaque) void;
const qos_user_initiated: isize = 0x19;

fn ms(from: Io.Clock.Timestamp, to: Io.Clock.Timestamp) f64 {
    const ns: f64 = @floatFromInt(from.durationTo(to).raw.nanoseconds);
    return ns / std.time.ns_per_ms;
}

const gpa = std.heap.smp_allocator;

fn noAnimations() void {
    send(fn (id, SEL) callconv(.c) void, class("CATransaction"), "begin", .{});
    send(fn (id, SEL, bool) callconv(.c) void, class("CATransaction"), "setDisableActions:", .{true});
}

fn commitAnimations() void {
    send(fn (id, SEL) callconv(.c) void, class("CATransaction"), "commit", .{});
}

// ------------------------------------------------------------------- images

/// ImageIO decodes the JPEG layers (BGjp/FGjp): RGB, rows bottom-up as djvu.Pixmap wants them.
fn decodeJpeg(a: std.mem.Allocator, data: []const u8) ?djvu.Pixmap {
    const cfdata = CFDataCreateWithBytesNoCopy(kCFAllocatorDefault, data.ptr, @intCast(data.len), kCFAllocatorNull) orelse return null;
    defer CFRelease(cfdata);
    const src = CGImageSourceCreateWithData(cfdata, null) orelse return null;
    defer CFRelease(src);
    const img = CGImageSourceCreateImageAtIndex(src, 0, null) orelse return null;
    defer CGImageRelease(img);
    const w = CGImageGetWidth(img);
    const h = CGImageGetHeight(img);
    const rgbx = a.alloc(u8, w * h * 4) catch return null;
    defer a.free(rgbx);
    const space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    defer CGColorSpaceRelease(space);
    const ctx = CGBitmapContextCreate(rgbx.ptr, w, h, 8, w * 4, space, kCGImageAlphaNoneSkipLast) orelse return null;
    defer CGContextRelease(ctx);
    CGContextDrawImage(ctx, .{ .x = 0, .y = 0, .w = @floatFromInt(w), .h = @floatFromInt(h) }, img);
    const rgb = a.alloc(u8, w * h * 3) catch return null;
    for (0..h) |r| { // the context's memory starts with the top row
        const dst = rgb[(h - 1 - r) * w * 3 ..];
        const src_row = rgbx[r * w * 4 ..];
        for (0..w) |c| @memcpy(dst[c * 3 ..][0..3], src_row[c * 4 ..][0..3]);
    }
    return .{ .w = @intCast(w), .h = @intCast(h), .gray = false, .data = rgb };
}

fn freePixels(_: ?*anyopaque, data: ?*const anyopaque, size: usize) callconv(.c) void {
    const p: [*]u8 = @ptrCast(@constCast(data.?));
    gpa.free(p[0..size]);
}

fn renderSize(info: djvu.PageInfo, want_w: u32) [2]u32 {
    const tw = std.math.clamp(want_w, 1, info.width);
    const th: u32 = @max(1, @as(u32, @intFromFloat(@round(@as(f64, @floatFromInt(tw)) * @as(f64, @floatFromInt(info.height)) / @as(f64, @floatFromInt(info.width))))));
    return .{ tw, th };
}

/// The page composited `want_w` pixels wide (at most its own width), as a CGImage that owns its
/// pixels: 8-bit gray when every layer is gray, RGBX otherwise.
fn renderImage(page: *const djvu.Page, want_w: u32) !CFTypeRef {
    const tw, const th = renderSize(page.info, want_w);
    const px: u32 = if (page.isGray()) 1 else 4;
    const buf = try gpa.alloc(u8, tw * th * px);
    djvu.render(gpa, page, tw, th, px, buf) catch |err| {
        gpa.free(buf);
        return err;
    };
    const provider = CGDataProviderCreateWithData(null, buf.ptr, buf.len, &freePixels) orelse return error.ImageFailed;
    defer CGDataProviderRelease(provider);
    const space = if (px == 1) CGColorSpaceCreateDeviceGray() else CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    defer CGColorSpaceRelease(space);
    return CGImageCreate(tw, th, 8, px * 8, tw * px, space, if (px == 1) kCGImageAlphaNone else kCGImageAlphaNoneSkipLast, provider, null, true, 0) orelse error.ImageFailed;
}

fn writePng(image: CFTypeRef, out: []const u8) !void {
    const url = CFURLCreateFromFileSystemRepresentation(kCFAllocatorDefault, out.ptr, @intCast(out.len), false) orelse return error.BadPath;
    defer CFRelease(url);
    const png = cfstr("public.png");
    defer CFRelease(png);
    const dst = CGImageDestinationCreateWithURL(url, png, 1, null) orelse return error.BadPath;
    defer CFRelease(dst);
    CGImageDestinationAddImage(dst, image, null);
    if (!CGImageDestinationFinalize(dst)) return error.PngWrite;
}

// ------------------------------------------------------------------ page cache

/// Recently decoded pages, so a re-render after zoom or a scroll back skips the decode.
/// Entries in use by a worker are pinned; an entry evicted while pinned is freed on release.
const Cache = struct {
    const Entry = struct { index: usize, page: djvu.Page, refs: u32 = 1, used: u64 = 0, cached: bool = true };
    lock: std.c.pthread_mutex_t = .{},
    entries: [6]?*Entry = @splat(null),
    tick: u64 = 0,

    fn get(c: *Cache, doc: *djvu.Document, index: usize) !*Entry {
        if (c.find(index)) |e| return e;
        const fresh = try gpa.create(Entry);
        errdefer gpa.destroy(fresh);
        fresh.* = .{ .index = index, .page = try djvu.decodePage(gpa, doc, index, &decodeJpeg) };
        _ = std.c.pthread_mutex_lock(&c.lock);
        defer _ = std.c.pthread_mutex_unlock(&c.lock);
        var victim: ?usize = null;
        for (c.entries, 0..) |slot, i| {
            const e = slot orelse {
                victim = i;
                break;
            };
            if (e.refs == 0 and (victim == null or e.used < c.entries[victim.?].?.used)) victim = i;
        }
        c.tick += 1;
        fresh.used = c.tick;
        if (victim) |i| {
            if (c.entries[i]) |old| {
                old.page.deinit();
                gpa.destroy(old);
            }
            c.entries[i] = fresh;
        } else fresh.cached = false; // everything pinned: this one lives until released
        return fresh;
    }

    fn find(c: *Cache, index: usize) ?*Entry {
        _ = std.c.pthread_mutex_lock(&c.lock);
        defer _ = std.c.pthread_mutex_unlock(&c.lock);
        for (c.entries) |slot| if (slot) |e| if (e.index == index) {
            c.tick += 1;
            e.used = c.tick;
            e.refs += 1;
            return e;
        };
        return null;
    }

    fn release(c: *Cache, e: *Entry) void {
        _ = std.c.pthread_mutex_lock(&c.lock);
        e.refs -= 1;
        const orphan = !e.cached and e.refs == 0;
        _ = std.c.pthread_mutex_unlock(&c.lock);
        if (orphan) {
            e.page.deinit();
            gpa.destroy(e);
        }
    }
};
var cache: Cache = .{};

// ----------------------------------------------------------------------- viewer

const gap: f64 = 12; // points between pages and around them
const request_margin = 1; // pages beyond the visible ones that are rendered ahead
const keep_margin = 4; // pages beyond the visible ones that keep their layer and image
const Fit = enum { width, page, free };

const Slot = struct {
    layer: id = null,
    rendered_w: u32 = 0, // width in pixels of the image the layer shows
    busy: bool = false, // a job for this page is in flight
    failed_w: u32 = 0, // do not spin on a failed decode/render at this width
    /// The render width this page should get; a worker drops a job that no longer matches.
    want: std.atomic.Value(u32) = .init(0),
    w: f64 = 1, // page size in points at zoom 1 (72 dpi)
    h: f64 = 1,
    top: f64 = 0, // in document points at the current zoom
};

/// A position in the document that survives zoom: a page and how far down it, in page heights.
const Anchor = struct { page: usize, frac: f64 };

const Action = enum(isize) { fit_width, fit_page, zoom_in, zoom_out, next_page, prev_page, first_page, last_page };

const Viewer = struct {
    io: Io,
    doc: *djvu.Document,
    path: [:0]const u8 = "",
    name: []const u8 = "",
    window: id = null,
    view: id = null,
    root: id = null,
    idle: ?*anyopaque = null, // one-shot timer: settles a zoom and saves the position
    slots: []Slot = &.{},
    typical_w: f64 = 1, // median page size in points at zoom 1
    typical_h: f64 = 1,
    max_w: f64 = 1, // widest page in points at zoom 1
    doc_h: f64 = 0,
    zoom: f64 = 1,
    fit: Fit = .width,
    zooming: bool = false, // the zoom changed since the last idle: stretch, don't re-render
    scroll_x: f64 = 0, // from the centred position, so narrower pages stay centred
    scroll_y: f64 = 0,
    view_w: f64 = 0, // points
    view_h: f64 = 0,
    scale: f64 = 2, // backing pixels per point
    typed: u32 = 0, // page number being typed
    current: usize = 0,

    fn pageCount(v: *const Viewer) usize {
        return v.slots.len;
    }

    /// Fit the typical page, not the widest: a cover spread three pages wide should not shrink the text.
    fn fitZoom(v: *const Viewer, f: Fit) f64 {
        const zw = @max(50, v.view_w - 2 * gap) / v.typical_w;
        if (f != .page) return zw;
        return @min(zw, @max(50, v.view_h - 2 * gap) / v.typical_h);
    }

    fn layout(v: *Viewer) void {
        var y: f64 = gap;
        for (v.slots) |*s| {
            s.top = y;
            y += s.h * v.zoom + gap;
        }
        v.doc_h = y;
    }

    fn clamp(v: *Viewer) void {
        v.scroll_y = std.math.clamp(v.scroll_y, 0, @max(0, v.doc_h - v.view_h));
        const slack = @max(0, (v.max_w * v.zoom + 2 * gap - v.view_w) / 2);
        v.scroll_x = std.math.clamp(v.scroll_x, -slack, slack);
    }

    /// The last page whose top is at or above document y.
    fn pageAt(v: *const Viewer, y: f64) usize {
        var lo: usize = 0;
        var hi: usize = v.slots.len;
        while (hi - lo > 1) {
            const mid = (lo + hi) / 2;
            if (v.slots[mid].top <= y) lo = mid else hi = mid;
        }
        return lo;
    }

    /// What sits at view y (points from the top).
    fn anchorAt(v: *const Viewer, view_y: f64) Anchor {
        const y = v.scroll_y + view_y;
        const p = v.pageAt(y);
        return .{ .page = p, .frac = (y - v.slots[p].top) / (v.slots[p].h * v.zoom) };
    }

    /// Scroll so that `a` sits at view y.
    fn seek(v: *Viewer, a: Anchor, view_y: f64) void {
        const s = v.slots[a.page];
        v.scroll_y = s.top + a.frac * s.h * v.zoom - view_y;
        v.clamp();
    }

    /// Change the zoom keeping the document point under view (px, py) where it is.
    fn relayout(v: *Viewer, z: f64, px: f64, py: f64) void {
        const a = v.anchorAt(py);
        const dx = (px - v.view_w / 2 + v.scroll_x) / v.zoom;
        if (z != v.zoom) v.zooming = true;
        v.zoom = std.math.clamp(z, 0.05, 8);
        v.layout();
        v.scroll_x = dx * v.zoom - (px - v.view_w / 2);
        v.seek(a, py);
        v.moved();
    }

    /// Where page i's frame sits in the view's layer, whose origin is bottom-left.
    fn frame(v: *const Viewer, i: usize) NSRect {
        const s = v.slots[i];
        const w = s.w * v.zoom;
        const h = s.h * v.zoom;
        return .{ .x = (v.view_w - w) / 2 - v.scroll_x, .y = v.view_h - (s.top - v.scroll_y) - h, .w = w, .h = h };
    }

    fn wantWidth(v: *const Viewer, i: usize) u32 {
        return renderSize(v.doc.pages[i], @intFromFloat(@round(v.slots[i].w * v.zoom * v.scale)))[0];
    }

    /// The scroll or zoom changed: place the layers and re-arm the idle timer.
    fn moved(v: *Viewer) void {
        dispatch_source_set_timer(v.idle, dispatch_time(0, 200 * std.time.ns_per_ms), std.math.maxInt(u64), 20 * std.time.ns_per_ms);
        v.update();
    }

    /// Keep layers for the visible pages and their neighbours, place them, and ask for renders.
    fn update(v: *Viewer) void {
        const n = v.pageCount();
        const first = v.pageAt(v.scroll_y);
        var last = first;
        while (last + 1 < n and v.slots[last + 1].top < v.scroll_y + v.view_h) last += 1;

        noAnimations();
        for (v.slots, 0..) |*s, i| {
            if (i + keep_margin >= first and i <= last + keep_margin) {
                if (s.layer == null) s.layer = v.newPageLayer();
                send(fn (id, SEL, NSRect) callconv(.c) void, s.layer, "setFrame:", .{v.frame(i)});
            } else if (s.layer != null) {
                send(fn (id, SEL) callconv(.c) void, s.layer, "removeFromSuperlayer", .{});
                send(fn (id, SEL) callconv(.c) void, s.layer, "release", .{});
                s.layer = null;
                s.rendered_w = 0;
                s.want.store(0, .release);
            }
        }
        commitAnimations();

        // visible pages first, then the neighbours
        for (first..last + 1) |i| v.request(i);
        for (first -| request_margin..@min(n, last + 1 + request_margin)) |i| if (i < first or i > last) v.request(i);

        const mid = v.pageAt(v.scroll_y + v.view_h / 3);
        if (mid != v.current) {
            v.current = mid;
            v.updateTitle();
        }
    }

    fn newPageLayer(v: *Viewer) id {
        const l = send(fn (id, SEL) callconv(.c) id, msg0(class("CALayer"), "alloc"), "init", .{});
        const white = CGColorCreateSRGB(1, 1, 1, 1);
        defer CFRelease(white);
        send(fn (id, SEL, CFTypeRef) callconv(.c) void, l, "setBackgroundColor:", .{white});
        send(fn (id, SEL, id) callconv(.c) void, l, "setContentsGravity:", .{kCAGravityResize});
        send(fn (id, SEL, id) callconv(.c) void, l, "setMinificationFilter:", .{kCAFilterTrilinear});
        send(fn (id, SEL, id) callconv(.c) void, l, "setMagnificationFilter:", .{kCAFilterLinear});
        send(fn (id, SEL, id) callconv(.c) void, v.root, "addSublayer:", .{l});
        return l;
    }

    /// Render page i at the current zoom unless its image is close enough (the layer filters
    /// within 8% down and 25% up) or a zoom is in progress. One job per page: a busy page is
    /// re-requested when its job finishes.
    fn request(v: *Viewer, i: usize) void {
        const s = &v.slots[i];
        const w = v.wantWidth(i);
        if (s.failed_w == w) {
            s.want.store(0, .release);
            return;
        }
        if (s.rendered_w != 0 and (v.zooming or (s.rendered_w * 100 >= w * 92 and s.rendered_w * 100 <= w * 125))) {
            s.want.store(s.rendered_w, .release);
            return;
        }
        s.want.store(w, .release);
        if (s.busy) return;
        const job = gpa.create(Job) catch return;
        job.* = .{ .page = i, .tw = w };
        s.busy = true;
        dispatch_async_f(dispatch_get_global_queue(qos_user_initiated, 0), job, &Job.work);
    }

    fn zoomFree(v: *Viewer, z: f64, px: f64, py: f64) void {
        v.fit = .free;
        v.relayout(z, px, py);
    }

    fn setFit(v: *Viewer, f: Fit) void {
        v.fit = f;
        if (f == .free) return;
        v.relayout(v.fitZoom(f), v.view_w / 2, 0);
        if (f == .page) v.goTo(v.current);
    }

    fn goTo(v: *Viewer, page: usize) void {
        v.seek(.{ .page = @min(page, v.pageCount() - 1), .frac = 0 }, gap);
        v.moved();
    }

    fn scrollBy(v: *Viewer, dx: f64, dy: f64) void {
        v.scroll_x += dx;
        v.scroll_y += dy;
        v.clamp();
        v.moved();
    }

    fn perform(v: *Viewer, a: Action) void {
        switch (a) {
            .fit_width => v.setFit(.width),
            .fit_page => v.setFit(.page),
            .zoom_in => v.zoomFree(v.zoom * 1.25, v.view_w / 2, v.view_h / 2),
            .zoom_out => v.zoomFree(v.zoom / 1.25, v.view_w / 2, v.view_h / 2),
            .next_page => v.goTo(v.current + 1),
            .prev_page => v.goTo(v.current -| 1),
            .first_page => v.goTo(0),
            .last_page => v.goTo(v.pageCount() - 1),
        }
    }

    fn updateTitle(v: *Viewer) void {
        var buf: [1024]u8 = undefined;
        const t = if (v.typed != 0)
            std.fmt.bufPrint(&buf, "{s} — go to {d}…", .{ v.name, v.typed }) catch return
        else
            std.fmt.bufPrint(&buf, "{s} — {d} / {d}", .{ v.name, v.current + 1, v.pageCount() }) catch return;
        send(fn (id, SEL, id) callconv(.c) void, v.window, "setTitle:", .{nsStringN(t)});
    }

    fn defaultsKey(v: *const Viewer) id {
        var buf: [std.fs.max_path_bytes + 16]u8 = undefined;
        return nsStringN(std.fmt.bufPrint(&buf, "position:{s}", .{v.path}) catch "position");
    }

    /// Keep page and fraction separate: the fraction can exceed one in an inter-page gap.
    fn storedPosition(v: *const Viewer) [2]f64 {
        const a = v.anchorAt(0);
        return .{ @floatFromInt(a.page), a.frac };
    }

    fn seekPosition(v: *Viewer, pos: [2]f64) void {
        if (v.pageCount() == 0 or !std.math.isFinite(pos[0]) or !std.math.isFinite(pos[1]) or pos[0] < 0) return;
        const p: usize = @intFromFloat(@min(pos[0], @as(f64, @floatFromInt(v.pageCount() - 1))));
        v.seek(.{ .page = p, .frac = pos[1] }, 0);
    }

    fn savePosition(v: *Viewer) void {
        if (v.slots.len == 0) return;
        const defaults = msg0(class("NSUserDefaults"), "standardUserDefaults");
        const pos = v.storedPosition();
        const objects = [_]id{
            send(fn (id, SEL, f64) callconv(.c) id, class("NSNumber"), "numberWithDouble:", .{pos[0]}),
            send(fn (id, SEL, f64) callconv(.c) id, class("NSNumber"), "numberWithDouble:", .{pos[1]}),
        };
        const array = send(fn (id, SEL, [*]const id, usize) callconv(.c) id, class("NSArray"), "arrayWithObjects:count:", .{ &objects, objects.len });
        send(fn (id, SEL, id, id) callconv(.c) void, defaults, "setObject:forKey:", .{ array, v.defaultsKey() });
    }

    fn restorePosition(v: *Viewer) void {
        const defaults = msg0(class("NSUserDefaults"), "standardUserDefaults");
        const value = send(fn (id, SEL, id) callconv(.c) id, defaults, "objectForKey:", .{v.defaultsKey()}) orelse return;
        if (send(fn (id, SEL, id) callconv(.c) bool, value, "isKindOfClass:", .{class("NSArray")})) {
            if (send(fn (id, SEL) callconv(.c) usize, value, "count", .{}) != 2) return;
            var pos: [2]f64 = undefined;
            for (&pos, 0..) |*part, i| {
                const number = send(fn (id, SEL, usize) callconv(.c) id, value, "objectAtIndex:", .{i});
                if (!send(fn (id, SEL, id) callconv(.c) bool, number, "isKindOfClass:", .{class("NSNumber")})) return;
                part.* = send(fn (id, SEL) callconv(.c) f64, number, "doubleValue", .{});
            }
            v.seekPosition(pos);
        } else if (send(fn (id, SEL, id) callconv(.c) bool, value, "isKindOfClass:", .{class("NSNumber")})) {
            // Read positions saved by earlier releases.
            const pos = send(fn (id, SEL) callconv(.c) f64, value, "doubleValue", .{});
            if (std.math.isFinite(pos) and pos > 0) v.seekPosition(.{ @floor(pos), pos - @floor(pos) });
        }
    }
};
var viewer: Viewer = undefined;

/// After 200 ms without scrolling or zooming: render at the settled zoom, remember the position.
fn idle(_: ?*anyopaque) callconv(.c) void {
    const v = &viewer;
    if (v.zooming) {
        v.zooming = false;
        v.update();
    }
    v.savePosition();
}

/// One page render, run on a GCD worker; the result is handed to the main thread.
const Job = struct {
    page: usize,
    tw: u32,
    image: CFTypeRef = null,
    failed: bool = false,

    fn wanted(job: *const Job) bool {
        return viewer.slots[job.page].want.load(.acquire) == job.tw;
    }

    fn work(ctx: ?*anyopaque) callconv(.c) void {
        const job: *Job = @ptrCast(@alignCast(ctx.?));
        defer dispatch_async_f(&_dispatch_main_q, job, &done);
        if (!job.wanted()) return;
        const v = &viewer;
        const t0 = Io.Clock.Timestamp.now(v.io, .awake);
        const entry = cache.get(v.doc, job.page) catch |err| {
            job.failed = true;
            std.debug.print("page {d}: {s}\n", .{ job.page + 1, @errorName(err) });
            return;
        };
        defer cache.release(entry);
        if (!job.wanted()) return; // superseded while decoding; the page stays cached
        const t1 = Io.Clock.Timestamp.now(v.io, .awake);
        job.image = renderImage(&entry.page, job.tw) catch {
            job.failed = true;
            return;
        };
        std.debug.print("page {d}: decode {d:.1} ms, render {d} px wide {d:.1} ms\n", .{ job.page + 1, ms(t0, t1), job.tw, ms(t1, Io.Clock.Timestamp.now(v.io, .awake)) });
    }

    fn done(ctx: ?*anyopaque) callconv(.c) void {
        const job: *Job = @ptrCast(@alignCast(ctx.?));
        defer gpa.destroy(job);
        defer if (job.image) |img| CGImageRelease(img);
        if (job.finish(&viewer.slots[job.page])) viewer.request(job.page);
    }

    /// Apply a completion on the main thread and decide whether a replacement is needed.
    fn finish(job: *const Job, s: *Slot) bool {
        s.busy = false;
        const want = s.want.load(.acquire);
        if (want == job.tw and job.failed) s.failed_w = job.tw;
        if (job.image) |img| {
            if (s.layer != null and want == job.tw) {
                noAnimations();
                send(fn (id, SEL, CFTypeRef) callconv(.c) void, s.layer, "setContents:", .{img});
                commitAnimations();
                s.rendered_w = job.tw;
                s.failed_w = 0;
            }
        }
        return s.layer != null and want != 0 and want != s.rendered_w and want != s.failed_w;
    }
};

fn prewarm(ctx: ?*anyopaque) callconv(.c) void {
    const doc: *djvu.Document = @ptrCast(@alignCast(ctx.?));
    doc.prewarm();
}

// ------------------------------------------------------------------- events

fn acceptsFirstResponder(_: id, _: SEL) callconv(.c) bool {
    return true;
}

/// The event's position in view points, measured from the top.
fn cursor(v: *Viewer, event: id) NSPoint {
    const w = send(fn (id, SEL) callconv(.c) NSPoint, event, "locationInWindow", .{});
    const p = send(fn (id, SEL, NSPoint, id) callconv(.c) NSPoint, v.view, "convertPoint:fromView:", .{ w, null });
    return .{ .x = p.x, .y = v.view_h - p.y };
}

fn scrollWheel(_: id, _: SEL, event: id) callconv(.c) void {
    const v = &viewer;
    const dx = send(fn (id, SEL) callconv(.c) f64, event, "scrollingDeltaX", .{});
    const dy = send(fn (id, SEL) callconv(.c) f64, event, "scrollingDeltaY", .{});
    const precise = send(fn (id, SEL) callconv(.c) bool, event, "hasPreciseScrollingDeltas", .{});
    const flags = send(fn (id, SEL) callconv(.c) u64, event, "modifierFlags", .{});
    if (flags & (1 << 20) != 0) { // Command: zoom around the cursor
        const p = cursor(v, event);
        return v.zoomFree(v.zoom * std.math.exp(dy * 0.01), p.x, p.y);
    }
    const step: f64 = if (precise) 1 else 40;
    v.scrollBy(-dx * step, -dy * step);
}

fn magnifyWithEvent(_: id, _: SEL, event: id) callconv(.c) void {
    const v = &viewer;
    const m = send(fn (id, SEL) callconv(.c) f64, event, "magnification", .{});
    const p = cursor(v, event);
    v.zoomFree(v.zoom * (1 + m), p.x, p.y);
}

fn mouseDragged(_: id, _: SEL, event: id) callconv(.c) void {
    const dx = send(fn (id, SEL) callconv(.c) f64, event, "deltaX", .{});
    const dy = send(fn (id, SEL) callconv(.c) f64, event, "deltaY", .{});
    viewer.scrollBy(-dx, -dy);
}

fn keyDown(_: id, _: SEL, event: id) callconv(.c) void {
    const v = &viewer;
    const chars = msg0(event, "charactersIgnoringModifiers");
    const utf8 = send(fn (id, SEL) callconv(.c) [*:0]const u8, chars, "UTF8String", .{});
    const code = send(fn (id, SEL) callconv(.c) u16, event, "keyCode", .{});
    const flags = send(fn (id, SEL) callconv(.c) u64, event, "modifierFlags", .{});
    const shift = flags & (1 << 17) != 0;
    const screen = @max(40, v.view_h - 48);
    if (utf8[0] >= '0' and utf8[0] <= '9' and (v.typed != 0 or utf8[0] != '0')) {
        v.typed = @min(v.typed * 10 + (utf8[0] - '0'), 99999);
        return v.updateTitle();
    }
    if (v.typed != 0) {
        const n = v.typed;
        v.typed = 0;
        v.updateTitle();
        if (code == 36 or code == 76 or utf8[0] == 'g') return v.goTo(n -| 1); // Return, Enter
        if (code == 53) return; // Escape cancels the number
    }
    const wide = v.slots[v.current].w * v.zoom > v.view_w;
    switch (code) {
        125 => return v.scrollBy(0, 60), // down
        126 => return v.scrollBy(0, -60), // up
        123 => return if (wide) v.scrollBy(-60, 0) else v.perform(.prev_page), // left
        124 => return if (wide) v.scrollBy(60, 0) else v.perform(.next_page), // right
        121 => return v.scrollBy(0, screen), // page down
        116 => return v.scrollBy(0, -screen), // page up
        115 => return v.perform(.first_page), // home
        119 => return v.perform(.last_page), // end
        49 => return v.scrollBy(0, if (shift) -screen else screen), // space
        53 => return send(fn (id, SEL) callconv(.c) void, v.window, "close", .{}), // escape
        else => {},
    }
    switch (utf8[0]) {
        'j' => v.scrollBy(0, 60),
        'k' => v.scrollBy(0, -60),
        'n' => v.perform(.next_page),
        'p' => v.perform(.prev_page),
        'g' => v.perform(.first_page),
        'G' => v.perform(.last_page),
        'w', '0' => v.perform(.fit_width),
        'f' => v.perform(.fit_page),
        '+', '=' => v.perform(.zoom_in),
        '-' => v.perform(.zoom_out),
        else => {},
    }
}

fn windowDidResize(_: id, _: SEL, _: id) callconv(.c) void {
    const v = &viewer;
    const bounds = send(fn (id, SEL) callconv(.c) NSRect, v.view, "bounds", .{});
    v.view_w = bounds.w;
    v.view_h = bounds.h;
    v.relayout(if (v.fit != .free) v.fitZoom(v.fit) else v.zoom, v.view_w / 2, 0);
}

fn windowDidChangeBackingProperties(_: id, _: SEL, _: id) callconv(.c) void {
    const v = &viewer;
    v.scale = send(fn (id, SEL) callconv(.c) f64, v.window, "backingScaleFactor", .{});
    v.update();
}

fn windowWillClose(_: id, _: SEL, _: id) callconv(.c) void {
    viewer.savePosition();
}

fn shouldTerminateAfterLastWindowClosed(_: id, _: SEL, _: id) callconv(.c) bool {
    return true;
}

fn applicationWillTerminate(_: id, _: SEL, _: id) callconv(.c) void {
    viewer.savePosition();
}

fn applicationDidFinishLaunching(_: id, _: SEL, _: id) callconv(.c) void {
    // Finder delivers files via application:openFile: before this; if none came, there is nothing to show.
    if (viewer.window == null) send(fn (id, SEL, id) callconv(.c) void, msg0(class("NSApplication"), "sharedApplication"), "terminate:", .{null});
}

/// Finder / `open -a Folio x.djvu`. The first file takes this process; each further one gets its own.
fn applicationOpenFile(_: id, _: SEL, _: id, filename: id) callconv(.c) bool {
    const utf8 = send(fn (id, SEL) callconv(.c) ?[*:0]const u8, filename, "UTF8String", .{}) orelse return false;
    const given = std.mem.span(utf8);
    if (viewer.window == null) {
        openDocument(given) catch |err| {
            std.debug.print("open {s} failed: {s}\n", .{ given, @errorName(err) });
            return false;
        };
        return true;
    }
    // AppKit echoes argv paths back to us; compare canonical forms
    const path = Io.Dir.cwd().realPathFileAlloc(viewer.io, given, gpa) catch return false;
    defer gpa.free(path);
    if (std.mem.eql(u8, path, viewer.path)) return true;
    const exe = msg0(msg0(class("NSBundle"), "mainBundle"), "executablePath");
    const argv = send(fn (id, SEL, id) callconv(.c) id, class("NSArray"), "arrayWithObject:", .{filename});
    _ = send(fn (id, SEL, id, id) callconv(.c) id, class("NSTask"), "launchedTaskWithLaunchPath:arguments:", .{ exe, argv });
    return true;
}

/// View and Go menu items carry their `Action` in the tag; Contents items carry a page.
fn act(_: id, _: SEL, sender: id) callconv(.c) void {
    viewer.perform(@fromBackingInt(@intCast(send(fn (id, SEL) callconv(.c) isize, sender, "tag", .{}))));
}

fn goBookmark(_: id, _: SEL, sender: id) callconv(.c) void {
    viewer.goTo(@intCast(send(fn (id, SEL) callconv(.c) isize, sender, "tag", .{})));
}

// --------------------------------------------------------------------- menus

fn menuItem(menu: id, title: []const u8, action: ?[*:0]const u8, key: [*:0]const u8, target: id, tag: isize) id {
    const item = send(fn (id, SEL, id, SEL, id) callconv(.c) id, msg0(class("NSMenuItem"), "alloc"), "initWithTitle:action:keyEquivalent:", .{ nsStringN(title), if (action) |a| sel_registerName(a) else null, nsString(key) });
    if (target != null) send(fn (id, SEL, id) callconv(.c) void, item, "setTarget:", .{target});
    send(fn (id, SEL, isize) callconv(.c) void, item, "setTag:", .{tag});
    send(fn (id, SEL, id) callconv(.c) void, menu, "addItem:", .{item});
    return item;
}

fn submenu(bar: id, title: [*:0]const u8) id {
    const m = send(fn (id, SEL, id) callconv(.c) id, msg0(class("NSMenu"), "alloc"), "initWithTitle:", .{nsString(title)});
    const holder = menuItem(bar, std.mem.span(title), null, "", null, 0);
    send(fn (id, SEL, id) callconv(.c) void, holder, "setSubmenu:", .{m});
    return m;
}

fn buildMenus(delegate: id) void {
    const doc = viewer.doc;
    const bar = msg0(msg0(class("NSMenu"), "alloc"), "init");
    _ = menuItem(submenu(bar, "Folio"), "Quit Folio", "terminate:", "q", null, 0);
    _ = menuItem(submenu(bar, "File"), "Close", "performClose:", "w", null, 0);
    const items = [_]struct { menu: u1, title: []const u8, key: [*:0]const u8, action: Action }{
        .{ .menu = 0, .title = "Fit Width", .key = "0", .action = .fit_width },
        .{ .menu = 0, .title = "Fit Page", .key = "9", .action = .fit_page },
        .{ .menu = 0, .title = "Zoom In", .key = "+", .action = .zoom_in },
        .{ .menu = 0, .title = "Zoom Out", .key = "-", .action = .zoom_out },
        .{ .menu = 1, .title = "Next Page", .key = "]", .action = .next_page },
        .{ .menu = 1, .title = "Previous Page", .key = "[", .action = .prev_page },
        .{ .menu = 1, .title = "First Page", .key = "", .action = .first_page },
        .{ .menu = 1, .title = "Last Page", .key = "", .action = .last_page },
    };
    const menus = [2]id{ submenu(bar, "View"), submenu(bar, "Go") };
    for (items) |it| _ = menuItem(menus[it.menu], it.title, "act:", it.key, delegate, @backingInt(it.action));
    if (doc.bookmarks.len > 0) {
        const contents = submenu(bar, "Contents");
        for (doc.bookmarks) |b| {
            const item = menuItem(contents, b.title, "goBookmark:", "", delegate, @intCast(bookmarkPage(doc, b.url)));
            send(fn (id, SEL, isize) callconv(.c) void, item, "setIndentationLevel:", .{@as(isize, @intCast(@min(b.depth, 15)))});
        }
    }
    send(fn (id, SEL, id) callconv(.c) void, msg0(class("NSApplication"), "sharedApplication"), "setMainMenu:", .{bar});
}

/// "#12" is page 12, "#p0012.djvu" (or without '#') a component id.
fn bookmarkPage(doc: *const djvu.Document, url: []const u8) usize {
    const s = if (url.len > 0 and url[0] == '#') url[1..] else url;
    if (std.fmt.parseInt(usize, s, 10)) |n| return std.math.clamp(n, 1, doc.pages.len) - 1 else |_| {}
    const ci = doc.findComponent(s) orelse return 0;
    var page: usize = 0;
    for (doc.components[0..ci]) |c| page += @intFromBool(c.kind() == 1);
    return @min(page, doc.pages.len - 1);
}

// ----------------------------------------------------------------------- main

fn median(values: []f64) f64 {
    std.mem.sort(f64, values, {}, std.sort.asc(f64));
    return values[values.len / 2];
}

fn openDocument(given: []const u8) !void {
    const v = &viewer;
    const io = v.io;
    // absolute: the saved position is keyed by it
    const path = try Io.Dir.cwd().realPathFileAlloc(io, given, gpa);
    const t0 = Io.Clock.Timestamp.now(io, .awake);
    const bytes = try Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 31));
    const doc = try djvu.Document.open(gpa, bytes);
    if (doc.pages.len == 0) return error.NoPages;
    dispatch_async_f(dispatch_get_global_queue(qos_user_initiated, 0), doc, &prewarm);
    v.doc = doc;
    v.path = path;
    v.name = std.fs.path.basename(path);
    const n = doc.pages.len;
    v.slots = try gpa.alloc(Slot, n);
    const sizes = try gpa.alloc(f64, 2 * n);
    defer gpa.free(sizes);
    for (v.slots, doc.pages, 0..) |*s, p, i| {
        const k = 72 / @as(f64, @floatFromInt(p.dpi));
        s.* = .{ .w = @as(f64, @floatFromInt(@max(p.width, 1))) * k, .h = @as(f64, @floatFromInt(@max(p.height, 1))) * k };
        sizes[i] = s.w;
        sizes[n + i] = s.h;
        v.max_w = @max(v.max_w, s.w);
    }
    v.typical_w = median(sizes[0..n]);
    v.typical_h = median(sizes[n..]);

    const app = msg0(class("NSApplication"), "sharedApplication");
    const delegate = msg0(app, "delegate");
    buildMenus(delegate);
    v.idle = dispatch_source_create(&_dispatch_source_type_timer, 0, 0, &_dispatch_main_q);
    dispatch_source_set_event_handler_f(v.idle, &idle);
    dispatch_source_set_timer(v.idle, std.math.maxInt(u64), std.math.maxInt(u64), 0);
    dispatch_resume(v.idle);

    const vis = send(fn (id, SEL) callconv(.c) NSRect, msg0(class("NSScreen"), "mainScreen"), "visibleFrame", .{});
    const content = NSRect{ .x = 0, .y = 0, .w = @min(900, vis.w), .h = vis.h - 40 };
    v.window = send(fn (id, SEL, NSRect, u64, u64, bool) callconv(.c) id, msg0(class("NSWindow"), "alloc"), "initWithContentRect:styleMask:backing:defer:", .{ content, 1 | 2 | 4 | 8, 2, false });
    send(fn (id, SEL, bool) callconv(.c) void, v.window, "setReleasedWhenClosed:", .{false});
    send(fn (id, SEL) callconv(.c) void, v.window, "center", .{});
    send(fn (id, SEL, id) callconv(.c) void, v.window, "setFrameAutosaveName:", .{nsString("FolioWindow")}); // may restore a saved frame

    v.root = msg0(class("CALayer"), "layer");
    const backdrop = CGColorCreateSRGB(0.32, 0.32, 0.34, 1);
    defer CFRelease(backdrop);
    send(fn (id, SEL, CFTypeRef) callconv(.c) void, v.root, "setBackgroundColor:", .{backdrop});
    v.view = send(fn (id, SEL, NSRect) callconv(.c) id, msg0(class("FolioView"), "alloc"), "initWithFrame:", .{content});
    send(fn (id, SEL, id) callconv(.c) void, v.view, "setLayer:", .{v.root});
    send(fn (id, SEL, bool) callconv(.c) void, v.view, "setWantsLayer:", .{true});
    send(fn (id, SEL, id) callconv(.c) void, v.window, "setContentView:", .{v.view});
    _ = send(fn (id, SEL, id) callconv(.c) bool, v.window, "makeFirstResponder:", .{v.view});

    const bounds = send(fn (id, SEL) callconv(.c) NSRect, v.view, "bounds", .{});
    v.view_w = bounds.w;
    v.view_h = bounds.h;
    v.scale = send(fn (id, SEL) callconv(.c) f64, v.window, "backingScaleFactor", .{});
    v.zoom = v.fitZoom(.width);
    v.layout();
    v.restorePosition();
    v.update();
    v.updateTitle();
    send(fn (id, SEL, id) callconv(.c) void, v.window, "setDelegate:", .{delegate}); // last: from here on resizes relayout
    send(fn (id, SEL, id) callconv(.c) void, v.window, "makeKeyAndOrderFront:", .{null});
    send(fn (id, SEL) callconv(.c) void, app, "activate", .{});
    std.debug.print("{s}: {d} pages, window up in {d:.1} ms\n", .{ v.name, n, ms(t0, Io.Clock.Timestamp.now(io, .awake)) });
}

fn usage() error{Usage} {
    std.debug.print(
        \\usage: folio <file.djvu>                         open a window
        \\       folio <file.djvu> --info                  pages, components, bookmarks
        \\       folio <file.djvu> --png N out.png [W]     page N rendered W pixels wide (default: full)
        \\       folio <file.djvu> --ppm N out.ppm [W]     same, as binary PPM
        \\       folio <file.djvu> --mask N out.pbm        the JB2 mask at full resolution
        \\       folio <file.djvu> --bg N out.ppm          the background layer at its own resolution
        \\       folio <file.djvu> --text N                the hidden text of page N
        \\       folio <file.djvu> --bench [W]             decode and render every page
        \\
    , .{});
    return error.Usage;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    viewer = .{ .io = io, .doc = undefined };
    if (args.len >= 3) return cli(io, args);
    if (args.len == 2 and args[1][0] == '-') return usage();

    const app = msg0(class("NSApplication"), "sharedApplication");
    _ = send(fn (id, SEL, i64) callconv(.c) bool, app, "setActivationPolicy:", .{0}); // Regular

    const Delegate = objc_allocateClassPair(class("NSObject"), "FolioDelegate", 0);
    addMethod(Delegate, "applicationShouldTerminateAfterLastWindowClosed:", &shouldTerminateAfterLastWindowClosed, "B@:@");
    addMethod(Delegate, "applicationDidFinishLaunching:", &applicationDidFinishLaunching, "v@:@");
    addMethod(Delegate, "applicationWillTerminate:", &applicationWillTerminate, "v@:@");
    addMethod(Delegate, "application:openFile:", &applicationOpenFile, "B@:@@");
    addMethod(Delegate, "windowDidResize:", &windowDidResize, "v@:@");
    addMethod(Delegate, "windowDidChangeBackingProperties:", &windowDidChangeBackingProperties, "v@:@");
    addMethod(Delegate, "windowWillClose:", &windowWillClose, "v@:@");
    addMethod(Delegate, "act:", &act, "v@:@");
    addMethod(Delegate, "goBookmark:", &goBookmark, "v@:@");
    objc_registerClassPair(Delegate);
    send(fn (id, SEL, id) callconv(.c) void, app, "setDelegate:", .{msg0(msg0(Delegate, "alloc"), "init")});

    const View = objc_allocateClassPair(class("NSView"), "FolioView", 0);
    addMethod(View, "acceptsFirstResponder", &acceptsFirstResponder, "B@:");
    addMethod(View, "scrollWheel:", &scrollWheel, "v@:@");
    addMethod(View, "magnifyWithEvent:", &magnifyWithEvent, "v@:@");
    addMethod(View, "mouseDragged:", &mouseDragged, "v@:@");
    addMethod(View, "keyDown:", &keyDown, "v@:@");
    objc_registerClassPair(View);

    // No argument: started from Finder, the file arrives as an open-file event.
    if (args.len == 2) try openDocument(args[1]);
    send(fn (id, SEL) callconv(.c) void, app, "run", .{});
}

// ------------------------------------------------------------------------ CLI

const Mode = enum { @"--info", @"--bench", @"--text", @"--png", @"--ppm", @"--mask", @"--bg" };

/// Binary PPM of an RGB or gray image, `bottom_up` rows flipped on the way out.
fn writePpm(out: *std.ArrayList(u8), w: u32, h: u32, gray: bool, data: []const u8, bottom_up: bool) !void {
    try out.print(gpa, "P6\n{d} {d}\n255\n", .{ w, h });
    const ch: usize = if (gray) 1 else 3;
    for (0..h) |rr| {
        const r = if (bottom_up) h - 1 - rr else rr;
        const row = data[r * w * ch ..][0 .. w * ch];
        if (!gray) try out.appendSlice(gpa, row) else for (row) |x| try out.appendSlice(gpa, &.{ x, x, x });
    }
}

fn cli(io: Io, args: []const [:0]const u8) !void {
    const bytes = try Io.Dir.cwd().readFileAlloc(io, args[1], gpa, .limited(1 << 31));
    const doc = try djvu.Document.open(gpa, bytes);
    const mode = std.meta.stringToEnum(Mode, args[2]) orelse return usage();
    switch (mode) {
        .@"--info" => {
            std.debug.print("{d} pages, {d} components, {d} bookmarks\n", .{ doc.pages.len, doc.components.len, doc.bookmarks.len });
            for (doc.pages, 0..) |p, i| std.debug.print("page {d}: {d}x{d} at {d} dpi, version {d}\n", .{ i + 1, p.width, p.height, p.dpi, p.version });
            for (doc.bookmarks) |b| {
                for (0..b.depth) |_| std.debug.print("  ", .{});
                std.debug.print("{s} -> {s} (page {d})\n", .{ b.title, b.url, bookmarkPage(doc, b.url) + 1 });
            }
            return;
        },
        .@"--bench" => {
            const w: u32 = if (args.len > 3) try std.fmt.parseInt(u32, args[3], 10) else 1800;
            const t0 = Io.Clock.Timestamp.now(io, .awake);
            var worst: f64 = 0;
            var worst_page: usize = 0;
            var failed: usize = 0;
            for (0..doc.pages.len) |i| {
                const p0 = Io.Clock.Timestamp.now(io, .awake);
                var page = djvu.decodePage(gpa, doc, i, &decodeJpeg) catch |err| {
                    std.debug.print("page {d}: {s}\n", .{ i + 1, @errorName(err) });
                    failed += 1;
                    continue;
                };
                defer page.deinit();
                CGImageRelease(try renderImage(&page, w));
                const t = ms(p0, Io.Clock.Timestamp.now(io, .awake));
                if (t > worst) {
                    worst = t;
                    worst_page = i + 1;
                }
            }
            const total = ms(t0, Io.Clock.Timestamp.now(io, .awake));
            std.debug.print("{d} pages at {d} px wide, {d} failed: {d:.0} ms total, {d:.1} ms per page, slowest page {d} ({d:.1} ms)\n", .{ doc.pages.len, w, failed, total, total / @as(f64, @floatFromInt(doc.pages.len)), worst_page, worst });
            return;
        },
        else => {},
    }

    if (args.len < 4) return usage();
    const n = try std.fmt.parseInt(usize, args[3], 10);
    if (n < 1 or n > doc.pages.len) return error.NoSuchPage;
    const t0 = Io.Clock.Timestamp.now(io, .awake);
    var page = try djvu.decodePage(gpa, doc, n - 1, &decodeJpeg);
    defer page.deinit();
    const t1 = Io.Clock.Timestamp.now(io, .awake);
    std.debug.print("page {d}: {d}x{d}, decoded in {d:.1} ms (mask {any}, palette {any}, bg {any}, fg {any})\n", .{ n, page.info.width, page.info.height, ms(t0, t1), page.mask != null, page.palette != null, page.bg != null, page.fg != null });
    if (mode == .@"--text") return std.debug.print("{s}\n", .{try djvu.pageText(gpa, &page)});

    if (args.len < 5) return usage();
    const want_w: u32 = if (args.len > 5) try std.fmt.parseInt(u32, args[5], 10) else page.info.width;
    var out: std.ArrayList(u8) = .empty;
    switch (mode) {
        .@"--png" => {
            const img = try renderImage(&page, want_w);
            defer CGImageRelease(img);
            std.debug.print("rendered {d}x{d} in {d:.1} ms\n", .{ CGImageGetWidth(img), CGImageGetHeight(img), ms(t1, Io.Clock.Timestamp.now(io, .awake)) });
            return writePng(img, args[4]);
        },
        .@"--ppm" => {
            const tw, const th = renderSize(page.info, want_w);
            const buf = try gpa.alloc(u8, tw * th * 3);
            try djvu.render(gpa, &page, tw, th, 3, buf);
            std.debug.print("rendered {d}x{d} in {d:.1} ms\n", .{ tw, th, ms(t1, Io.Clock.Timestamp.now(io, .awake)) });
            try writePpm(&out, tw, th, false, buf, false);
        },
        .@"--mask" => {
            const m = try djvu.renderMask(gpa, &page);
            const w = page.info.width;
            try out.print(gpa, "P4\n{d} {d}\n", .{ w, page.info.height });
            for (0..page.info.height) |r| {
                var byte: u8 = 0;
                for (0..w) |c| {
                    byte = (byte << 1) | m[r * w + c];
                    if (c % 8 == 7) {
                        try out.append(gpa, byte);
                        byte = 0;
                    }
                }
                if (w % 8 != 0) try out.append(gpa, byte << @intCast(8 - w % 8));
            }
        },
        .@"--bg" => {
            const bg = page.bg orelse return error.NoBackground;
            try writePpm(&out, bg.w, bg.h, bg.gray, bg.data, true);
        },
        else => unreachable,
    }
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = args[4], .data = out.items });
}

// Native regression tests exercise the same geometry and render-completion code as AppKit.
test "failed page rendering does not immediately retry forever" {
    const pool = msg0(msg0(class("NSAutoreleasePool"), "alloc"), "init");
    defer _ = msg0(pool, "drain");
    var s = Slot{ .layer = msg0(class("CALayer"), "layer"), .busy = true, .want = .init(100) };
    const job = Job{ .page = 0, .tw = 100, .failed = true };
    try std.testing.expect(!job.finish(&s));
    try std.testing.expect(!s.busy);
}

test "cancelled render requests a replacement at the new width" {
    const pool = msg0(msg0(class("NSAutoreleasePool"), "alloc"), "init");
    defer _ = msg0(pool, "drain");
    var s = Slot{ .layer = msg0(class("CALayer"), "layer"), .busy = true, .want = .init(200) };
    const job = Job{ .page = 0, .tw = 100 };
    try std.testing.expect(job.finish(&s));
}

test "cancelled render retries when zoom returns to the original width" {
    const pool = msg0(msg0(class("NSAutoreleasePool"), "alloc"), "init");
    defer _ = msg0(pool, "drain");
    var s = Slot{ .layer = msg0(class("CALayer"), "layer"), .busy = true, .want = .init(100) };
    const job = Job{ .page = 0, .tw = 100 };
    try std.testing.expect(job.finish(&s));
    try std.testing.expectEqual(0, s.failed_w);
}

test "saved position round-trips in the gap between differently sized pages" {
    var slots = [_]Slot{ .{ .w = 100, .h = 100 }, .{ .w = 100, .h = 800 }, .{ .w = 100, .h = 1000 } };
    var v = Viewer{ .io = std.testing.io, .doc = undefined, .slots = &slots, .view_w = 100, .view_h = 100 };
    v.layout();
    v.scroll_y = slots[0].top + slots[0].h + gap / 2;
    const y = v.scroll_y;
    const pos = v.storedPosition();
    v.scroll_y = 0;
    v.seekPosition(pos);
    try std.testing.expectApproxEqAbs(y, v.scroll_y, 0.0001);
}

test "Objective-C bridge returns NSRect using the platform ABI" {
    const pool = msg0(msg0(class("NSAutoreleasePool"), "alloc"), "init");
    defer _ = msg0(pool, "drain");
    const expected = NSRect{ .x = 10, .y = 20, .w = 640, .h = 480 };
    const value = send(fn (id, SEL, NSRect) callconv(.c) id, class("NSValue"), "valueWithRect:", .{expected});
    const actual = send(fn (id, SEL) callconv(.c) NSRect, value, "rectValue", .{});
    try std.testing.expectEqual(expected, actual);
}

test "saved positions ignore non-finite preference values" {
    var slots = [_]Slot{.{ .w = 100, .h = 1000 }};
    var v = Viewer{ .io = std.testing.io, .doc = undefined, .slots = &slots, .view_w = 100, .view_h = 100, .scroll_y = 100 };
    v.layout();
    const invalid = [_][2]f64{ .{ std.math.nan(f64), 0 }, .{ std.math.inf(f64), 0 }, .{ 0, std.math.nan(f64) }, .{ 0, std.math.inf(f64) }, .{ -1, 0 } };
    for (invalid) |pos| {
        v.seekPosition(pos);
        try std.testing.expectEqual(100, v.scroll_y);
    }
}
