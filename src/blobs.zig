const std = @import("std");
const db_mod = @import("db.zig");
const Db = db_mod.Db;
const util = @import("util.zig");

pub const blobs_root = "data/blobs";
pub const max_blob_bytes: usize = 100 * 1024 * 1024; // 100 MB upload cap
pub const max_text_scan_bytes: usize = 16 * 1024 * 1024; // 16 MB for line-ranged text inspection
pub const max_text_output_bytes: usize = 30 * 1024; // 30 KB per read_text call

pub fn validateBlobId(blob_id: []const u8) !void {
    if (blob_id.len != 64) return error.InvalidBlobId;
    for (blob_id) |ch| {
        const is_hex = (ch >= '0' and ch <= '9') or (ch >= 'a' and ch <= 'f');
        if (!is_hex) return error.InvalidBlobId;
    }
}

pub fn diskPath(blob_id: []const u8, arena: std.mem.Allocator) ![]u8 {
    try validateBlobId(blob_id);
    return try std.fmt.allocPrint(arena, "{s}/{s}", .{ blobs_root, blob_id });
}

pub fn sanitizeName(raw: []const u8, arena: std.mem.Allocator) ![]u8 {
    var trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return try arena.dupe(u8, "file");
    // Strip any path separators
    if (std.mem.lastIndexOfAny(u8, trimmed, "/\\")) |idx| {
        trimmed = trimmed[idx + 1 ..];
    }
    if (trimmed.len == 0) return try arena.dupe(u8, "file");

    var out: std.ArrayList(u8) = .empty;
    for (trimmed) |ch| {
        if (ch < 0x20 or ch == 0x7f or ch == '"' or ch == '\n' or ch == '\r') continue;
        try out.append(arena, ch);
        if (out.items.len >= 180) break;
    }
    if (out.items.len == 0) return try arena.dupe(u8, "file");
    return try out.toOwnedSlice(arena);
}

pub fn guessMime(name: []const u8, provided: []const u8) []const u8 {
    const cleaned = std.mem.trim(u8, provided, " \t\r\n");
    const semi = std.mem.findScalar(u8, cleaned, ';');
    const base_mime = if (semi) |i| std.mem.trim(u8, cleaned[0..i], " \t") else cleaned;
    if (base_mime.len > 0 and !std.ascii.eqlIgnoreCase(base_mime, "application/octet-stream")) {
        return base_mime;
    }

    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return "application/octet-stream";
    const ext = name[dot + 1 ..];

    if (std.ascii.eqlIgnoreCase(ext, "png")) return "image/png";
    if (std.ascii.eqlIgnoreCase(ext, "jpg") or std.ascii.eqlIgnoreCase(ext, "jpeg")) return "image/jpeg";
    if (std.ascii.eqlIgnoreCase(ext, "webp")) return "image/webp";
    if (std.ascii.eqlIgnoreCase(ext, "gif")) return "image/gif";
    if (std.ascii.eqlIgnoreCase(ext, "svg")) return "image/svg+xml";
    if (std.ascii.eqlIgnoreCase(ext, "heic")) return "image/heic";
    if (std.ascii.eqlIgnoreCase(ext, "heif")) return "image/heif";
    if (std.ascii.eqlIgnoreCase(ext, "pdf")) return "application/pdf";
    if (std.ascii.eqlIgnoreCase(ext, "txt")) return "text/plain";
    if (std.ascii.eqlIgnoreCase(ext, "md") or std.ascii.eqlIgnoreCase(ext, "markdown")) return "text/markdown";
    if (std.ascii.eqlIgnoreCase(ext, "csv")) return "text/csv";
    if (std.ascii.eqlIgnoreCase(ext, "tsv")) return "text/tab-separated-values";
    if (std.ascii.eqlIgnoreCase(ext, "json")) return "application/json";
    if (std.ascii.eqlIgnoreCase(ext, "jsonl")) return "application/x-ndjson";
    if (std.ascii.eqlIgnoreCase(ext, "xml")) return "application/xml";
    if (std.ascii.eqlIgnoreCase(ext, "html") or std.ascii.eqlIgnoreCase(ext, "htm")) return "text/html";
    if (std.ascii.eqlIgnoreCase(ext, "css")) return "text/css";
    if (std.ascii.eqlIgnoreCase(ext, "js") or std.ascii.eqlIgnoreCase(ext, "mjs")) return "text/javascript";
    if (std.ascii.eqlIgnoreCase(ext, "ts") or std.ascii.eqlIgnoreCase(ext, "tsx")) return "text/typescript";
    if (std.ascii.eqlIgnoreCase(ext, "py")) return "text/x-python";
    if (std.ascii.eqlIgnoreCase(ext, "zig")) return "text/plain";
    if (std.ascii.eqlIgnoreCase(ext, "lua")) return "text/plain";
    if (std.ascii.eqlIgnoreCase(ext, "yaml") or std.ascii.eqlIgnoreCase(ext, "yml")) return "text/yaml";
    if (std.ascii.eqlIgnoreCase(ext, "log")) return "text/plain";
    if (std.ascii.eqlIgnoreCase(ext, "mp3")) return "audio/mpeg";
    if (std.ascii.eqlIgnoreCase(ext, "wav")) return "audio/wav";
    if (std.ascii.eqlIgnoreCase(ext, "ogg")) return "audio/ogg";
    if (std.ascii.eqlIgnoreCase(ext, "m4a")) return "audio/mp4";
    if (std.ascii.eqlIgnoreCase(ext, "flac")) return "audio/flac";
    if (std.ascii.eqlIgnoreCase(ext, "mp4")) return "video/mp4";
    if (std.ascii.eqlIgnoreCase(ext, "mov")) return "video/quicktime";
    if (std.ascii.eqlIgnoreCase(ext, "webm")) return "video/webm";
    if (std.ascii.eqlIgnoreCase(ext, "docx")) return "application/vnd.openxmlformats-officedocument.wordprocessingml.document";
    if (std.ascii.eqlIgnoreCase(ext, "xlsx")) return "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet";
    if (std.ascii.eqlIgnoreCase(ext, "pptx")) return "application/vnd.openxmlformats-officedocument.presentationml.presentation";
    if (std.ascii.eqlIgnoreCase(ext, "odt")) return "application/vnd.oasis.opendocument.text";
    if (std.ascii.eqlIgnoreCase(ext, "ods")) return "application/vnd.oasis.opendocument.spreadsheet";
    if (std.ascii.eqlIgnoreCase(ext, "odp")) return "application/vnd.oasis.opendocument.presentation";
    if (std.ascii.eqlIgnoreCase(ext, "zip")) return "application/zip";
    if (std.ascii.eqlIgnoreCase(ext, "gz")) return "application/gzip";
    if (std.ascii.eqlIgnoreCase(ext, "tar")) return "application/x-tar";
    return "application/octet-stream";
}

/// Maps a MIME type to the Gemini Interactions API `Content` type (`image` | `audio` | `video` | `document`),
/// or `null` if the file is not a natively supported Gemini media/document type.
pub fn geminiContentType(mime: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, mime, "image/")) {
        // SVG is XML text, not raster image for Gemini vision
        if (std.mem.eql(u8, mime, "image/svg+xml")) return null;
        return "image";
    }
    if (std.mem.startsWith(u8, mime, "audio/")) return "audio";
    if (std.mem.startsWith(u8, mime, "video/")) return "video";
    if (std.mem.eql(u8, mime, "application/pdf") or
        std.mem.startsWith(u8, mime, "application/vnd.openxmlformats-officedocument.") or
        std.mem.startsWith(u8, mime, "application/vnd.oasis.opendocument.") or
        std.mem.eql(u8, mime, "application/msword") or
        std.mem.eql(u8, mime, "application/vnd.ms-excel") or
        std.mem.eql(u8, mime, "application/vnd.ms-powerpoint"))
    {
        return "document";
    }
    return null;
}

pub const formatSize = util.formatSize;

/// Stores `data` content-addressed under `data/blobs/<sha256>` and records metadata in SQLite.
pub fn store(
    db: *Db,
    io: std.Io,
    data: []const u8,
    raw_name: []const u8,
    raw_mime: []const u8,
    arena: std.mem.Allocator,
) !db_mod.BlobRow {
    if (data.len == 0) return error.EmptyBlob;
    if (data.len > max_blob_bytes) return error.BlobTooLarge;

    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    const hex_arr = std.fmt.bytesToHex(digest, .lower);
    const blob_id = try arena.dupe(u8, &hex_arr);

    const name = try sanitizeName(raw_name, arena);
    const mime = try arena.dupe(u8, guessMime(name, raw_mime));

    const path = try diskPath(blob_id, arena);
    try std.Io.Dir.cwd().createDirPath(io, blobs_root);

    // Content-addressed: skip disk write if identical SHA-256 already exists on disk.
    const exists = blk: {
        if (std.Io.Dir.cwd().statFile(io, path, .{})) |_| {
            break :blk true;
        } else |_| {
            break :blk false;
        }
    };
    if (!exists) {
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
    }

    const size: i64 = @intCast(data.len);
    try db.upsertBlob(blob_id, name, mime, size);
    return (try db.getBlob(blob_id, arena)) orelse .{
        .blob_id = blob_id,
        .name = name,
        .mime = mime,
        .size = size,
        .created_at = 0,
    };
}

pub fn readBytes(io: std.Io, blob_id: []const u8, max_bytes: usize, arena: std.mem.Allocator) ![]u8 {
    const path = try diskPath(blob_id, arena);
    return try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_bytes));
}

/// Reads a UTF-8 text blob with 1-based line range and hard output cap (30 KB),
/// rejecting binary files cleanly instead of dumping garbage into LLM context.
pub fn readText(
    db: *Db,
    io: std.Io,
    blob_id: []const u8,
    start_line: usize,
    end_line: usize,
    arena: std.mem.Allocator,
) ![]u8 {
    const meta = (try db.getBlob(blob_id, arena)) orelse return error.BlobNotFound;
    if (meta.size > max_text_scan_bytes) return error.TextBlobTooLargeForDirectScan;

    const raw = try readBytes(io, blob_id, max_text_scan_bytes, arena);

    // Quick binary check on the first 8 KB (NUL byte or invalid UTF-8)
    const sample_len = @min(raw.len, 8192);
    if (std.mem.findScalar(u8, raw[0..sample_len], 0) != null) {
        return error.BinaryBlob;
    }
    if (!std.unicode.utf8ValidateSlice(raw)) {
        return error.BinaryBlob;
    }

    const total_lines = std.mem.count(u8, raw, "\n") + 1;
    const clamped_start = @max(@as(usize, 1), start_line);
    const clamped_end = @min(@max(clamped_start, end_line), total_lines);

    var body: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, raw, '\n');
    var line_no: usize = 0;
    var last_emitted: usize = clamped_start - 1;
    var truncated_by_bytes = false;

    while (it.next()) |line| {
        line_no += 1;
        if (line_no < clamped_start) continue;
        if (line_no > clamped_end) break;

        const clean_line = std.mem.trimEnd(u8, line, "\r");
        const formatted = try std.fmt.allocPrint(arena, "{d}| {s}\n", .{ line_no, clean_line });
        if (body.items.len + formatted.len > max_text_output_bytes) {
            if (body.items.len == 0) {
                // Single giant line (e.g., minified JSON) — emit capped prefix cleanly
                try body.appendSlice(arena, util.trimUtf8(formatted, max_text_output_bytes));
                try body.appendSlice(arena, "\n... [line truncated at 30 KB]\n");
                last_emitted = line_no;
            }
            truncated_by_bytes = true;
            break;
        }
        try body.appendSlice(arena, formatted);
        last_emitted = line_no;
    }

    const size_str = try formatSize(meta.size, arena);
    var out: std.ArrayList(u8) = .empty;
    const header = try std.fmt.allocPrint(
        arena,
        "[{s} | {s} | {s} | lines {d}-{d} of {d}{s}]\n",
        .{
            meta.name,
            meta.mime,
            size_str,
            clamped_start,
            @max(clamped_start, last_emitted),
            total_lines,
            if (truncated_by_bytes) " (capped at 30 KB; pass start_line/end_line to continue)" else "",
        },
    );
    try out.appendSlice(arena, header);
    try out.appendSlice(arena, body.items);
    return try out.toOwnedSlice(arena);
}

test "blob validation and mime detection" {
    try validateBlobId("0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef");
    try std.testing.expectError(error.InvalidBlobId, validateBlobId("../etc/passwd"));
    try std.testing.expectError(error.InvalidBlobId, validateBlobId("ABCDEF"));

    try std.testing.expectEqualStrings("image/png", guessMime("shot.PNG", ""));
    try std.testing.expectEqualStrings("application/pdf", guessMime("doc.pdf", "application/octet-stream"));
    try std.testing.expectEqualStrings("image", geminiContentType("image/png").?);
    try std.testing.expectEqualStrings("document", geminiContentType("application/pdf").?);
    try std.testing.expectEqual(@as(?[]const u8, null), geminiContentType("application/zip"));
}
