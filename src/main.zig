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
extern "objc" fn objc_allocateClassPair(superclass: Class, name: [*:0]const u8, extra_bytes: usize) Class;
extern "objc" fn objc_registerClassPair(cls: Class) void;
extern "objc" fn class_addMethod(cls: Class, name: SEL, imp: IMP, types: [*:0]const u8) bool;

const NSRect = extern struct { x: f64, y: f64, w: f64, h: f64 };
const NSPoint = extern struct { x: f64, y: f64 };
const NSSize = extern struct { w: f64, h: f64 };

/// Send `selector` to `target`. `Fn` is the C signature of the method, receiver and selector included.
fn send(comptime Fn: type, target: id, selector: [*:0]const u8, args: anytype) @typeInfo(Fn).@"fn".return_type.? {
    const f: *const Fn = @ptrCast(&objc_msgSend);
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
extern fn CGImageGetBytesPerRow(img: CFTypeRef) usize;
extern fn CGImageGetBitsPerPixel(img: CFTypeRef) usize;
extern fn CGImageGetDataProvider(img: CFTypeRef) CFTypeRef;
extern fn CGDataProviderCopyData(p: CFTypeRef) CFTypeRef;
extern fn CFDataGetBytePtr(d: CFTypeRef) [*]const u8;
extern fn CFDataGetLength(d: CFTypeRef) isize;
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
extern fn dispatch_after_f(when: u64, queue: *anyopaque, context: ?*anyopaque, work: *const fn (?*anyopaque) callconv(.c) void) void;
extern fn dispatch_time(when: u64, delta: i64) u64;
const qos_user_initiated: isize = 0x19;

fn ms(from: Io.Clock.Timestamp, to: Io.Clock.Timestamp) f64 {
    const ns: f64 = @floatFromInt(from.durationTo(to).raw.nanoseconds);
    return ns / std.time.ns_per_ms;
}

const gpa = std.heap.smp_allocator;

// ------------------------------------------------------------------- images

/// ImageIO decodes the JPEG layers (BGjp/FGjp): RGB, rows top-down.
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
    for (0..w * h) |i| @memcpy(rgb[i * 3 ..][0..3], rgbx[i * 4 ..][0..3]);
    return .{ .w = @intCast(w), .h = @intCast(h), .gray = false, .data = rgb };
}

fn freePixels(_: ?*anyopaque, data: ?*const anyopaque, size: usize) callconv(.c) void {
    const p: [*]u8 = @ptrCast(@constCast(data.?));
    gpa.free(p[0..size]);
}

/// The page composited at tw x th, as a CGImage that owns its pixels: 8-bit gray when every layer
/// is gray, RGBX otherwise.
fn renderImage(page: *const djvu.Page, tw: u32, th: u32) !CFTypeRef {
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

fn renderSize(info: djvu.PageInfo, want_w: u32) [2]u32 {
    const tw = std.math.clamp(want_w, 1, info.width);
    const th: u32 = @max(1, @as(u32, @intFromFloat(@round(@as(f64, @floatFromInt(tw)) * @as(f64, @floatFromInt(info.height)) / @as(f64, @floatFromInt(info.width))))));
    return .{ tw, th };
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

// ----------------------------------------------------------------------- viewer

const gap: f64 = 12; // points between pages and around them
const Fit = enum { width, page, free };

const Slot = struct {
    layer: id = null,
    rendered_w: u32 = 0, // width in pixels of the image the layer shows
    pending_w: u32 = 0, // width of the job in flight, 0 if none
};

const Viewer = struct {
    io: Io,
    doc: *djvu.Document,
    path: [:0]const u8 = "",
    name: []const u8 = "",
    window: id = null,
    view: id = null,
    root: id = null, // the view's layer: AppKit owns its geometry
    content: id = null, // ours, top-left origin, holds the page layers
    slots: []Slot = &.{},
    /// The render width each page should get; workers drop jobs that no longer match.
    want: []std.atomic.Value(u32) = &.{},
    page_w: []f64 = &.{}, // page size in points at zoom 1 (72 dpi)
    page_h: []f64 = &.{},
    tops: []f64 = &.{}, // page tops in document points at the current zoom
    typical_w: f64 = 1, // median page size in points at zoom 1
    typical_h: f64 = 1,
    doc_w: f64 = 0,
    doc_h: f64 = 0,
    zoom: f64 = 1,
    fit: Fit = .width,
    scroll_x: f64 = 0,
    scroll_y: f64 = 0,
    view_w: f64 = 0, // points
    view_h: f64 = 0,
    scale: f64 = 2, // backing pixels per point
    settle_at: ?i96 = null, // zoom changed recently: re-render once this has passed
    typed: u32 = 0, // page number being typed
    current: usize = 0,
    bookmark_pages: []usize = &.{},

    fn pageCount(v: *const Viewer) usize {
        return v.doc.pages.len;
    }

    fn maxPageW(v: *const Viewer) f64 {
        var m: f64 = 1;
        for (v.page_w) |w| m = @max(m, w);
        return m;
    }

    /// Fit the typical page, not the widest: a cover spread three pages wide should not shrink the text.
    fn fitZoom(v: *const Viewer, f: Fit) f64 {
        const zw = @max(50, v.view_w - 2 * gap) / v.typical_w;
        if (f != .page) return zw;
        return @min(zw, @max(50, v.view_h - 2 * gap) / v.typical_h);
    }

    fn layout(v: *Viewer) void {
        var y: f64 = gap;
        for (v.tops, 0..) |*t, i| {
            t.* = y;
            y += v.page_h[i] * v.zoom + gap;
        }
        v.doc_h = y;
        v.doc_w = v.maxPageW() * v.zoom + 2 * gap;
    }

    /// scroll_x is measured from the centred position, so pages narrower than the widest stay centred.
    fn clamp(v: *Viewer) void {
        v.scroll_y = std.math.clamp(v.scroll_y, 0, @max(0, v.doc_h - v.view_h));
        const slack = @max(0, (v.doc_w - v.view_w) / 2);
        v.scroll_x = std.math.clamp(v.scroll_x, -slack, slack);
    }

    /// The last page whose top is at or above document y.
    fn pageAt(v: *const Viewer, y: f64) usize {
        var lo: usize = 0;
        var hi: usize = v.tops.len;
        while (hi - lo > 1) {
            const mid = (lo + hi) / 2;
            if (v.tops[mid] <= y) lo = mid else hi = mid;
        }
        return lo;
    }

    /// Where page i's frame sits in view points, top-left origin.
    fn frame(v: *const Viewer, i: usize) NSRect {
        const w = v.page_w[i] * v.zoom;
        const x = (v.view_w - w) / 2 - v.scroll_x;
        return .{ .x = x, .y = v.tops[i] - v.scroll_y, .w = w, .h = v.page_h[i] * v.zoom };
    }

    fn wantWidth(v: *const Viewer, i: usize) u32 {
        return renderSize(v.doc.pages[i], @intFromFloat(@round(v.page_w[i] * v.zoom * v.scale)))[0];
    }

    /// Keep layers for the visible pages and their neighbours, place them, and ask for renders.
    /// `settled`: the zoom is not changing, so pages showing a stale resolution are re-rendered.
    fn update(v: *Viewer, settled: bool) void {
        const n = v.pageCount();
        const first = v.pageAt(v.scroll_y);
        var last = first;
        while (last + 1 < n and v.tops[last + 1] < v.scroll_y + v.view_h) last += 1;
        const keep_lo = first -| 2;
        const keep_hi = @min(n - 1, last + 2);

        send(fn (id, SEL) callconv(.c) void, class("CATransaction"), "begin", .{});
        send(fn (id, SEL, bool) callconv(.c) void, class("CATransaction"), "setDisableActions:", .{true});
        send(fn (id, SEL, NSRect) callconv(.c) void, v.content, "setFrame:", .{NSRect{ .x = 0, .y = 0, .w = v.view_w, .h = v.view_h }});
        for (v.slots, 0..) |*s, i| {
            if (i >= keep_lo and i <= keep_hi) {
                if (s.layer == null) s.layer = v.newPageLayer();
                send(fn (id, SEL, NSRect) callconv(.c) void, s.layer, "setFrame:", .{v.frame(i)});
            } else if (s.layer != null) {
                send(fn (id, SEL) callconv(.c) void, s.layer, "removeFromSuperlayer", .{});
                send(fn (id, SEL) callconv(.c) void, s.layer, "release", .{});
                s.* = .{};
                v.want[i].store(0, .release);
            }
        }
        send(fn (id, SEL) callconv(.c) void, class("CATransaction"), "commit", .{});

        // visible pages first, then the neighbours
        for (first..last + 1) |i| v.request(i, settled);
        for (keep_lo..keep_hi + 1) |i| if (i < first or i > last) v.request(i, settled);

        const mid = v.pageAt(v.scroll_y + v.view_h / 3);
        if (mid != v.current or v.typed != 0) {
            v.current = mid;
            v.updateTitle();
            v.savePosition();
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
        send(fn (id, SEL, id) callconv(.c) void, v.content, "addSublayer:", .{l});
        return l;
    }

    fn request(v: *Viewer, i: usize, settled: bool) void {
        const s = &v.slots[i];
        const w = v.wantWidth(i);
        if (s.rendered_w == w or s.pending_w == w) return;
        if (!settled and s.rendered_w != 0) return; // mid-zoom: the stretched image will do
        s.pending_w = w;
        v.want[i].store(w, .release);
        const job = gpa.create(Job) catch return;
        job.* = .{ .page = @intCast(i), .tw = w };
        dispatch_async_f(dispatch_get_global_queue(qos_user_initiated, 0), job, &Job.work);
    }

    fn zoomTo(v: *Viewer, z: f64, px: f64, py: f64) void {
        const nz = std.math.clamp(z, 0.05, 8);
        // keep the document point under (px, py) in place
        const dx = (px - v.view_w / 2 + v.scroll_x) / v.zoom;
        const dy = (v.scroll_y + py) / v.zoom;
        v.zoom = nz;
        v.layout();
        v.scroll_x = dx * nz - (px - v.view_w / 2);
        v.scroll_y = dy * nz - py;
        v.clamp();
        v.settleLater();
        v.update(false);
    }

    fn zoomFree(v: *Viewer, z: f64, px: f64, py: f64) void {
        v.fit = .free;
        v.zoomTo(z, px, py);
    }

    fn setFit(v: *Viewer, f: Fit) void {
        const top = v.current;
        const frac = (v.scroll_y - v.tops[top]) / (v.page_h[top] * v.zoom);
        v.fit = f;
        if (f != .free) v.zoom = v.fitZoom(f);
        v.layout();
        v.scroll_y = v.tops[top] + frac * v.page_h[top] * v.zoom;
        if (f == .page) v.scroll_y = v.tops[top] - gap;
        v.clamp();
        v.settleLater();
        v.update(false);
    }

    fn settleLater(v: *Viewer) void {
        v.settle_at = Io.Timestamp.now(v.io, .awake).nanoseconds + 180 * std.time.ns_per_ms;
        dispatch_after_f(dispatch_time(0, 200 * std.time.ns_per_ms), &_dispatch_main_q, null, &settle);
    }

    fn goTo(v: *Viewer, page: usize) void {
        const p = @min(page, v.pageCount() - 1);
        v.scroll_y = v.tops[p] - gap;
        v.clamp();
        v.update(true); // sets `current`, retitles and saves the position
    }

    fn scrollBy(v: *Viewer, dx: f64, dy: f64) void {
        v.scroll_x += dx;
        v.scroll_y += dy;
        v.clamp();
        v.update(v.settle_at == null);
    }

    fn updateTitle(v: *Viewer) void {
        var buf: [1024]u8 = undefined;
        const t = if (v.typed != 0)
            std.fmt.bufPrintSentinel(&buf, "{s} — go to {d}…", .{ v.name, v.typed }, 0) catch return
        else
            std.fmt.bufPrintSentinel(&buf, "{s} — {d} / {d}", .{ v.name, v.current + 1, v.pageCount() }, 0) catch return;
        send(fn (id, SEL, id) callconv(.c) void, v.window, "setTitle:", .{nsString(t.ptr)});
    }

    fn defaultsKey(v: *const Viewer, buf: []u8) id {
        const k = std.fmt.bufPrintSentinel(buf, "position:{s}", .{v.path}, 0) catch return nsString("position");
        return nsString(k.ptr);
    }

    fn savePosition(v: *Viewer) void {
        if (v.tops.len == 0) return;
        const p = v.pageAt(v.scroll_y);
        const pos = @as(f64, @floatFromInt(p)) + (v.scroll_y - v.tops[p]) / (v.page_h[p] * v.zoom);
        var buf: [std.fs.max_path_bytes + 16]u8 = undefined;
        const defaults = msg0(class("NSUserDefaults"), "standardUserDefaults");
        send(fn (id, SEL, f64, id) callconv(.c) void, defaults, "setDouble:forKey:", .{ pos, v.defaultsKey(&buf) });
        _ = send(fn (id, SEL) callconv(.c) bool, defaults, "synchronize", .{}); // survive a kill
    }

    fn restorePosition(v: *Viewer) void {
        var buf: [std.fs.max_path_bytes + 16]u8 = undefined;
        const defaults = msg0(class("NSUserDefaults"), "standardUserDefaults");
        const pos = send(fn (id, SEL, id) callconv(.c) f64, defaults, "doubleForKey:", .{v.defaultsKey(&buf)});
        if (pos <= 0) return;
        const p: usize = @min(v.pageCount() - 1, @as(usize, @intFromFloat(pos)));
        v.scroll_y = v.tops[p] + (pos - @as(f64, @floatFromInt(p))) * v.page_h[p] * v.zoom;
        v.clamp();
    }
};
var viewer: Viewer = undefined;

/// One page render, run on a GCD worker; the result is handed to the main thread.
const Job = struct {
    page: u32,
    tw: u32,
    image: CFTypeRef = null,

    fn work(ctx: ?*anyopaque) callconv(.c) void {
        const job: *Job = @ptrCast(@alignCast(ctx.?));
        const v = &viewer;
        if (v.want[job.page].load(.acquire) == job.tw) {
            const t0 = Io.Clock.Timestamp.now(v.io, .awake);
            if (djvu.decodePage(gpa, v.doc, job.page, &decodeJpeg)) |page_const| {
                var page = page_const;
                defer page.deinit();
                const t1 = Io.Clock.Timestamp.now(v.io, .awake);
                const sz = renderSize(page.info, job.tw);
                job.image = renderImage(&page, sz[0], sz[1]) catch null;
                const t2 = Io.Clock.Timestamp.now(v.io, .awake);
                std.debug.print("page {d}: decode {d:.1} ms, render {d}x{d} {d:.1} ms\n", .{ job.page + 1, ms(t0, t1), sz[0], sz[1], ms(t1, t2) });
            } else |err| std.debug.print("page {d}: {s}\n", .{ job.page + 1, @errorName(err) });
        }
        dispatch_async_f(&_dispatch_main_q, job, &done);
    }

    fn done(ctx: ?*anyopaque) callconv(.c) void {
        const job: *Job = @ptrCast(@alignCast(ctx.?));
        defer gpa.destroy(job);
        const v = &viewer;
        const s = &v.slots[job.page];
        if (s.pending_w == job.tw) s.pending_w = 0;
        const img = job.image orelse return;
        defer CGImageRelease(img);
        if (s.layer == null or v.want[job.page].load(.acquire) != job.tw) return;
        send(fn (id, SEL) callconv(.c) void, class("CATransaction"), "begin", .{});
        send(fn (id, SEL, bool) callconv(.c) void, class("CATransaction"), "setDisableActions:", .{true});
        send(fn (id, SEL, CFTypeRef) callconv(.c) void, s.layer, "setContents:", .{img});
        send(fn (id, SEL) callconv(.c) void, class("CATransaction"), "commit", .{});
        s.rendered_w = job.tw;
    }
};

fn settle(_: ?*anyopaque) callconv(.c) void {
    const v = &viewer;
    const at = v.settle_at orelse return;
    if (Io.Timestamp.now(v.io, .awake).nanoseconds < at) return; // a later settle is queued
    v.settle_at = null;
    v.update(true);
}

// ------------------------------------------------------------------- events

fn acceptsFirstResponder(_: id, _: SEL) callconv(.c) bool {
    return true;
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

fn cursor(v: *Viewer, event: id) NSPoint {
    const p = send(fn (id, SEL) callconv(.c) NSPoint, event, "locationInWindow", .{});
    return .{ .x = p.x, .y = v.view_h - p.y };
}

fn magnifyWithEvent(_: id, _: SEL, event: id) callconv(.c) void {
    const v = &viewer;
    const m = send(fn (id, SEL) callconv(.c) f64, event, "magnification", .{});
    const p = cursor(v, event);
    v.zoomFree(v.zoom * (1 + m), p.x, p.y);
}

fn mouseDragged(_: id, _: SEL, event: id) callconv(.c) void {
    const v = &viewer;
    const dx = send(fn (id, SEL) callconv(.c) f64, event, "deltaX", .{});
    const dy = send(fn (id, SEL) callconv(.c) f64, event, "deltaY", .{});
    v.scrollBy(-dx, -dy);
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
        if (code == 36 or code == 76 or utf8[0] == 'g') return v.goTo(n -| 1); // Return, Enter
        v.updateTitle();
        if (code == 53) return; // Escape cancels the number
    }
    switch (code) {
        125 => return v.scrollBy(0, 60), // down
        126 => return v.scrollBy(0, -60), // up
        123 => return if (v.page_w[v.current] * v.zoom > v.view_w) v.scrollBy(-60, 0) else v.goTo(v.current -| 1), // left
        124 => return if (v.page_w[v.current] * v.zoom > v.view_w) v.scrollBy(60, 0) else v.goTo(v.current + 1), // right
        121 => return v.scrollBy(0, screen), // page down
        116 => return v.scrollBy(0, -screen), // page up
        115 => return v.goTo(0), // home
        119 => return v.goTo(v.pageCount() - 1), // end
        49 => return v.scrollBy(0, if (shift) -screen else screen), // space
        53 => return send(fn (id, SEL) callconv(.c) void, v.window, "close", .{}), // escape
        else => {},
    }
    switch (utf8[0]) {
        'j' => v.scrollBy(0, 60),
        'k' => v.scrollBy(0, -60),
        'n' => v.goTo(v.current + 1),
        'p' => v.goTo(v.current -| 1),
        'g' => v.goTo(0),
        'G' => v.goTo(v.pageCount() - 1),
        'w' => v.setFit(.width),
        'f' => v.setFit(.page),
        '0' => v.setFit(.width),
        '+', '=' => v.zoomFree(v.zoom * 1.25, v.view_w / 2, v.view_h / 2),
        '-' => v.zoomFree(v.zoom / 1.25, v.view_w / 2, v.view_h / 2),
        else => {},
    }
}

fn windowDidResize(_: id, _: SEL, _: id) callconv(.c) void {
    const v = &viewer;
    if (v.root == null or v.tops.len == 0) return;
    const bounds = send(fn (id, SEL) callconv(.c) NSRect, v.view, "bounds", .{});
    const top = v.pageAt(v.scroll_y);
    const frac = (v.scroll_y - v.tops[top]) / (v.page_h[top] * v.zoom);
    v.view_w = bounds.w;
    v.view_h = bounds.h;
    if (v.fit != .free) v.zoom = v.fitZoom(v.fit);
    v.layout();
    v.scroll_y = v.tops[top] + frac * v.page_h[top] * v.zoom;
    v.clamp();
    v.settleLater();
    v.update(false);
}

fn windowDidChangeBackingProperties(_: id, _: SEL, _: id) callconv(.c) void {
    const v = &viewer;
    if (v.root == null or v.tops.len == 0) return;
    v.scale = send(fn (id, SEL) callconv(.c) f64, v.window, "backingScaleFactor", .{});
    v.update(true);
}

fn windowWillClose(_: id, _: SEL, _: id) callconv(.c) void {
    viewer.savePosition();
}

fn shouldTerminateAfterLastWindowClosed(_: id, _: SEL, _: id) callconv(.c) bool {
    return true;
}

fn applicationWillTerminate(_: id, _: SEL, _: id) callconv(.c) void {
    if (viewer.window != null) viewer.savePosition();
}

fn applicationDidFinishLaunching(_: id, _: SEL, _: id) callconv(.c) void {
    // Finder delivers files via application:openFile: before this; if none came, there is nothing to show.
    if (viewer.window == null) send(fn (id, SEL, id) callconv(.c) void, msg0(class("NSApplication"), "sharedApplication"), "terminate:", .{null});
}

/// Finder / `open -a Folio x.djvu`. The first file takes this process; each further one gets its own.
fn applicationOpenFile(_: id, _: SEL, _: id, filename: id) callconv(.c) bool {
    const utf8 = send(fn (id, SEL) callconv(.c) ?[*:0]const u8, filename, "UTF8String", .{}) orelse return false;
    const path = std.mem.span(utf8);
    if (viewer.window == null) {
        openDocument(gpa.dupeSentinel(u8, path, 0) catch return false) catch |err| {
            std.debug.print("open {s} failed: {s}\n", .{ path, @errorName(err) });
            return false;
        };
        return true;
    }
    if (std.mem.eql(u8, path, viewer.path)) return true; // AppKit echoes argv paths back to us
    const exe = msg0(msg0(class("NSBundle"), "mainBundle"), "executablePath");
    const argv = send(fn (id, SEL, id) callconv(.c) id, class("NSArray"), "arrayWithObject:", .{filename});
    _ = send(fn (id, SEL, id, id) callconv(.c) id, class("NSTask"), "launchedTaskWithLaunchPath:arguments:", .{ exe, argv });
    return true;
}

fn menuAction(comptime f: fn (*Viewer) void) fn (id, SEL, id) callconv(.c) void {
    return struct {
        fn act(_: id, _: SEL, _: id) callconv(.c) void {
            f(&viewer);
        }
    }.act;
}

fn goBookmark(_: id, _: SEL, sender: id) callconv(.c) void {
    const tag = send(fn (id, SEL) callconv(.c) isize, sender, "tag", .{});
    viewer.goTo(@intCast(tag));
}

// --------------------------------------------------------------------- menus

fn menuItem(menu: id, title: []const u8, action: ?[*:0]const u8, key: [*:0]const u8, target: id) id {
    const item = send(fn (id, SEL, id, SEL, id) callconv(.c) id, msg0(class("NSMenuItem"), "alloc"), "initWithTitle:action:keyEquivalent:", .{ nsStringN(title), if (action) |a| sel_registerName(a) else null, nsString(key) });
    if (target != null) send(fn (id, SEL, id) callconv(.c) void, item, "setTarget:", .{target});
    send(fn (id, SEL, id) callconv(.c) void, menu, "addItem:", .{item});
    return item;
}

fn submenu(bar: id, title: [*:0]const u8) id {
    const m = send(fn (id, SEL, id) callconv(.c) id, msg0(class("NSMenu"), "alloc"), "initWithTitle:", .{nsString(title)});
    const holder = menuItem(bar, std.mem.span(title), null, "", null);
    send(fn (id, SEL, id) callconv(.c) void, holder, "setSubmenu:", .{m});
    return m;
}

fn buildMenus(delegate: id) void {
    const v = &viewer;
    const app = msg0(class("NSApplication"), "sharedApplication");
    const bar = msg0(msg0(class("NSMenu"), "alloc"), "init");
    const app_menu = submenu(bar, "Folio");
    _ = menuItem(app_menu, "Quit Folio", "terminate:", "q", null);
    const file = submenu(bar, "File");
    _ = menuItem(file, "Close", "performClose:", "w", null);
    const view = submenu(bar, "View");
    _ = menuItem(view, "Fit Width", "fitWidth:", "0", delegate);
    _ = menuItem(view, "Fit Page", "fitPage:", "9", delegate);
    _ = menuItem(view, "Zoom In", "zoomIn:", "+", delegate);
    _ = menuItem(view, "Zoom Out", "zoomOut:", "-", delegate);
    const go = submenu(bar, "Go");
    _ = menuItem(go, "Next Page", "nextPage:", "]", delegate);
    _ = menuItem(go, "Previous Page", "prevPage:", "[", delegate);
    _ = menuItem(go, "First Page", "firstPage:", "", delegate);
    _ = menuItem(go, "Last Page", "lastPage:", "", delegate);
    if (v.doc.bookmarks.len > 0) {
        const contents = submenu(bar, "Contents");
        for (v.doc.bookmarks, v.bookmark_pages) |b, page| {
            const item = menuItem(contents, b.title, "goBookmark:", "", delegate);
            send(fn (id, SEL, isize) callconv(.c) void, item, "setTag:", .{@as(isize, @intCast(page))});
            send(fn (id, SEL, isize) callconv(.c) void, item, "setIndentationLevel:", .{@as(isize, @intCast(@min(b.depth, 15)))});
        }
    }
    send(fn (id, SEL, id) callconv(.c) void, app, "setMainMenu:", .{bar});
}

/// "#12" is page 12, "#p0012.djvu" (or without '#') a component id.
fn bookmarkPage(doc: *const djvu.Document, url: []const u8) usize {
    const s = if (url.len > 0 and url[0] == '#') url[1..] else url;
    if (std.fmt.parseInt(usize, s, 10)) |n| return std.math.clamp(n, 1, doc.pages.len) - 1 else |_| {}
    var page: usize = 0;
    for (doc.components) |c| {
        if (std.mem.eql(u8, c.id, s)) return @min(page, doc.pages.len - 1);
        if (c.kind() == 1) page += 1;
    }
    return 0;
}

// ----------------------------------------------------------------------- main

fn openDocument(given: [:0]const u8) !void {
    const v = &viewer;
    const io = v.io;
    // absolute: the saved position is keyed by it, and AppKit echoes argv back absolutised
    const path = Io.Dir.cwd().realPathFileAlloc(io, given, gpa) catch given;
    const t0 = Io.Clock.Timestamp.now(io, .awake);
    const bytes = try Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 31));
    const doc = try djvu.Document.open(gpa, bytes);
    if (doc.pages.len == 0) return error.NoPages;
    v.doc = doc;
    v.path = path;
    v.name = std.fs.path.basename(path);
    const n = doc.pages.len;
    v.slots = try gpa.alloc(Slot, n);
    @memset(v.slots, .{});
    v.want = try gpa.alloc(std.atomic.Value(u32), n);
    for (v.want) |*w| w.* = .init(0);
    v.page_w = try gpa.alloc(f64, n);
    v.page_h = try gpa.alloc(f64, n);
    v.tops = try gpa.alloc(f64, n);
    for (doc.pages, 0..) |p, i| {
        const k = 72 / @as(f64, @floatFromInt(p.dpi));
        v.page_w[i] = @as(f64, @floatFromInt(@max(p.width, 1))) * k;
        v.page_h[i] = @as(f64, @floatFromInt(@max(p.height, 1))) * k;
    }
    const sorted = try gpa.alloc(f64, n);
    defer gpa.free(sorted);
    @memcpy(sorted, v.page_w);
    std.mem.sort(f64, sorted, {}, std.sort.asc(f64));
    v.typical_w = sorted[n / 2];
    @memcpy(sorted, v.page_h);
    std.mem.sort(f64, sorted, {}, std.sort.asc(f64));
    v.typical_h = sorted[n / 2];
    v.bookmark_pages = try gpa.alloc(usize, doc.bookmarks.len);
    for (doc.bookmarks, v.bookmark_pages) |b, *p| p.* = bookmarkPage(doc, b.url);

    const app = msg0(class("NSApplication"), "sharedApplication");
    const delegate = msg0(app, "delegate");
    buildMenus(delegate);

    const screen = msg0(class("NSScreen"), "mainScreen");
    const vis = send(fn (id, SEL) callconv(.c) NSRect, screen, "visibleFrame", .{});
    v.scale = send(fn (id, SEL) callconv(.c) f64, screen, "backingScaleFactor", .{});
    const content = NSRect{ .x = 0, .y = 0, .w = @min(900, vis.w), .h = vis.h - 40 };
    v.window = send(fn (id, SEL, NSRect, u64, u64, bool) callconv(.c) id, msg0(class("NSWindow"), "alloc"), "initWithContentRect:styleMask:backing:defer:", .{ content, 1 | 2 | 4 | 8, 2, false });
    send(fn (id, SEL, bool) callconv(.c) void, v.window, "setReleasedWhenClosed:", .{false});
    send(fn (id, SEL) callconv(.c) void, v.window, "center", .{});
    send(fn (id, SEL, id) callconv(.c) void, v.window, "setDelegate:", .{delegate});

    v.root = msg0(class("CALayer"), "layer");
    // AppKit resets geometryFlipped on a view's own layer, so the flip lives on a sublayer it leaves alone.
    v.content = msg0(class("CALayer"), "layer");
    send(fn (id, SEL, bool) callconv(.c) void, v.content, "setGeometryFlipped:", .{true});
    send(fn (id, SEL, id) callconv(.c) void, v.root, "addSublayer:", .{v.content});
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
    v.zoom = v.fitZoom(.width);
    v.layout();
    v.restorePosition();
    // only now: restoring a saved frame resizes the window, and windowDidResize: needs the layout
    send(fn (id, SEL, id) callconv(.c) void, v.window, "setFrameAutosaveName:", .{nsString("FolioWindow")});
    v.update(true);
    v.updateTitle();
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
    addMethod(Delegate, "fitWidth:", &menuAction(struct {
        fn f(v: *Viewer) void {
            v.setFit(.width);
        }
    }.f), "v@:@");
    addMethod(Delegate, "fitPage:", &menuAction(struct {
        fn f(v: *Viewer) void {
            v.setFit(.page);
        }
    }.f), "v@:@");
    addMethod(Delegate, "zoomIn:", &menuAction(struct {
        fn f(v: *Viewer) void {
            v.zoomFree(v.zoom * 1.25, v.view_w / 2, v.view_h / 2);
        }
    }.f), "v@:@");
    addMethod(Delegate, "zoomOut:", &menuAction(struct {
        fn f(v: *Viewer) void {
            v.zoomFree(v.zoom / 1.25, v.view_w / 2, v.view_h / 2);
        }
    }.f), "v@:@");
    addMethod(Delegate, "nextPage:", &menuAction(struct {
        fn f(v: *Viewer) void {
            v.goTo(v.current + 1);
        }
    }.f), "v@:@");
    addMethod(Delegate, "prevPage:", &menuAction(struct {
        fn f(v: *Viewer) void {
            v.goTo(v.current -| 1);
        }
    }.f), "v@:@");
    addMethod(Delegate, "firstPage:", &menuAction(struct {
        fn f(v: *Viewer) void {
            v.goTo(0);
        }
    }.f), "v@:@");
    addMethod(Delegate, "lastPage:", &menuAction(struct {
        fn f(v: *Viewer) void {
            v.goTo(v.pageCount() - 1);
        }
    }.f), "v@:@");
    addMethod(Delegate, "goBookmark:", &goBookmark, "v@:@");
    objc_registerClassPair(Delegate);
    const delegate = msg0(msg0(Delegate, "alloc"), "init");
    send(fn (id, SEL, id) callconv(.c) void, app, "setDelegate:", .{delegate});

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

fn cli(io: Io, args: []const [:0]const u8) !void {
    const bytes = try Io.Dir.cwd().readFileAlloc(io, args[1], gpa, .limited(1 << 31));
    const doc = try djvu.Document.open(gpa, bytes);
    const mode = args[2];
    const pageArg = struct {
        fn get(a: []const [:0]const u8, d: *const djvu.Document) !usize {
            if (a.len < 4) return usage();
            const n = try std.fmt.parseInt(usize, a[3], 10);
            if (n < 1 or n > d.pages.len) return error.NoSuchPage;
            return n - 1;
        }
    }.get;

    if (std.mem.eql(u8, mode, "--info")) {
        std.debug.print("{d} pages, {d} components, {d} bookmarks\n", .{ doc.pages.len, doc.components.len, doc.bookmarks.len });
        for (doc.pages, 0..) |p, i| std.debug.print("page {d}: {d}x{d} at {d} dpi, version {d}\n", .{ i + 1, p.width, p.height, p.dpi, p.version });
        for (doc.bookmarks) |b| {
            for (0..b.depth) |_| std.debug.print("  ", .{});
            std.debug.print("{s} -> {s} (page {d})\n", .{ b.title, b.url, bookmarkPage(doc, b.url) + 1 });
        }
        return;
    }
    if (std.mem.eql(u8, mode, "--bench")) {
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
            const sz = renderSize(page.info, w);
            const img = try renderImage(&page, sz[0], sz[1]);
            CGImageRelease(img);
            const t = ms(p0, Io.Clock.Timestamp.now(io, .awake));
            if (t > worst) {
                worst = t;
                worst_page = i + 1;
            }
        }
        const total = ms(t0, Io.Clock.Timestamp.now(io, .awake));
        std.debug.print("{d} pages at {d} px wide, {d} failed: {d:.0} ms total, {d:.1} ms per page, slowest page {d} ({d:.1} ms)\n", .{ doc.pages.len, w, failed, total, total / @as(f64, @floatFromInt(doc.pages.len)), worst_page, worst });
        return;
    }

    const index = try pageArg(args, doc);
    const t0 = Io.Clock.Timestamp.now(io, .awake);
    var page = try djvu.decodePage(gpa, doc, index, &decodeJpeg);
    defer page.deinit();
    const t1 = Io.Clock.Timestamp.now(io, .awake);
    std.debug.print("page {d}: {d}x{d}, decoded in {d:.1} ms (mask {any}, palette {any}, bg {any}, fg {any})\n", .{ index + 1, page.info.width, page.info.height, ms(t0, t1), page.mask != null, page.palette != null, page.bg != null, page.fg != null });

    if (std.mem.eql(u8, mode, "--text")) {
        // TXTa/TXTz: 24-bit length, UTF-8 text, then the zone tree
        if (page.text.len < 3) return;
        const n = std.mem.readInt(u24, page.text[0..3], .big);
        std.debug.print("{s}\n", .{page.text[3..][0..@min(n, page.text.len - 3)]});
        return;
    }
    if (args.len < 5) return usage();
    var out: std.ArrayList(u8) = .empty;
    if (std.mem.eql(u8, mode, "--png") or std.mem.eql(u8, mode, "--ppm")) {
        const w: u32 = if (args.len > 5) try std.fmt.parseInt(u32, args[5], 10) else page.info.width;
        const sz = renderSize(page.info, w);
        const img = try renderImage(&page, sz[0], sz[1]);
        defer CGImageRelease(img);
        std.debug.print("rendered {d}x{d} in {d:.1} ms\n", .{ sz[0], sz[1], ms(t1, Io.Clock.Timestamp.now(io, .awake)) });
        if (std.mem.eql(u8, mode, "--png")) return writePng(img, args[4]);
        const data = CGDataProviderCopyData(CGImageGetDataProvider(img));
        defer CFRelease(data);
        const px = CFDataGetBytePtr(data);
        const bpp = CGImageGetBitsPerPixel(img) / 8;
        try out.print(gpa, "P6\n{d} {d}\n255\n", .{ sz[0], sz[1] });
        for (0..sz[0] * sz[1]) |i| {
            if (bpp == 1) try out.appendSlice(gpa, &.{ px[i], px[i], px[i] }) else try out.appendSlice(gpa, px[i * bpp ..][0..3]);
        }
    } else if (std.mem.eql(u8, mode, "--mask")) {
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
    } else if (std.mem.eql(u8, mode, "--bg")) {
        const bg = page.bg orelse return error.NoBackground;
        try out.print(gpa, "P6\n{d} {d}\n255\n", .{ bg.w, bg.h });
        for (0..bg.h) |rr| {
            const r = bg.h - 1 - rr;
            for (0..bg.w) |c| {
                if (bg.gray) {
                    const x = bg.data[r * bg.w + c];
                    try out.appendSlice(gpa, &.{ x, x, x });
                } else try out.appendSlice(gpa, bg.data[(r * bg.w + c) * 3 ..][0..3]);
            }
        }
    } else return usage();
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = args[4], .data = out.items });
}
