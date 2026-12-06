//! Décodeur PNG minimal, pour les images de référence de dmg-acid2 et
//! cgb-acid2.
//!
//! Gère seulement ce dont on a besoin, sans entrelacement :
//!   - niveaux de gris sur 1, 2, 4 ou 8 bits (dmg-acid2 : 2 bits) ;
//!   - couleurs indexées sur 1, 2, 4 ou 8 bits (cgb-acid2 : 4 bits) : chaque
//!     pixel est un numéro de couleur dans le chunk PLTE ;
//!   - RGB sur 8 bits.
//! Le résultat est un triplet R, G, B par pixel.
//!
//! Un PNG est une signature de 8 octets suivie de chunks
//! (longueur, type, données, CRC). IHDR donne la taille et le format, les
//! IDAT mis bout à bout forment un flux zlib, IEND termine. Le flux
//! décompressé contient, pour chaque ligne, un octet de filtre puis les
//! pixels : chaque octet y est stocké comme une différence avec ses
//! voisins (gauche, haut, haut gauche), qu'il faut annuler.

const std = @import("std");

pub const Image = struct {
    width: u32,
    height: u32,
    /// `width × height` pixels, ligne par ligne.
    rgb: [][3]u8,

    pub fn deinit(self: Image, allocator: std.mem.Allocator) void {
        allocator.free(self.rgb);
    }
};

pub const Error = error{
    NotPng,
    BadChunk,
    BadCrc,
    UnsupportedFormat,
    BadFilter,
    BadImageData,
    /// Image indexée sans PLTE, ou pixel hors de la palette.
    BadPalette,
} || std.mem.Allocator.Error;

const signature = "\x89PNG\r\n\x1a\n";

pub fn decode(allocator: std.mem.Allocator, data: []const u8) Error!Image {
    if (!std.mem.startsWith(u8, data, signature)) return error.NotPng;

    var idat: std.ArrayList(u8) = .empty;
    defer idat.deinit(allocator);
    var width: u32 = 0;
    var height: u32 = 0;
    var channels: usize = 0;
    var depth: u8 = 0;
    var indexed = false;
    var palette: [256][3]u8 = undefined;
    var palette_len: usize = 0;

    var pos: usize = signature.len;
    while (true) {
        if (data.len - pos < 12) return error.BadChunk;
        const len = std.mem.readInt(u32, data[pos..][0..4], .big);
        if (data.len - pos - 12 < len) return error.BadChunk;
        const kind = data[pos + 4 ..][0..4];
        const body = data[pos + 8 ..][0..len];
        const crc = std.mem.readInt(u32, data[pos + 8 + len ..][0..4], .big);
        // Le CRC couvre le type et les données.
        if (std.hash.Crc32.hash(data[pos + 4 .. pos + 8 + len]) != crc) return error.BadCrc;
        pos += 12 + len;

        if (std.mem.eql(u8, kind, "IHDR")) {
            if (len != 13) return error.BadChunk;
            width = std.mem.readInt(u32, body[0..4], .big);
            height = std.mem.readInt(u32, body[4..8], .big);
            depth = body[8];
            indexed = body[9] == 3;
            channels = switch (body[9]) {
                0, 3 => switch (depth) {
                    1, 2, 4, 8 => 1,
                    else => return error.UnsupportedFormat,
                },
                2 => if (depth == 8) 3 else return error.UnsupportedFormat,
                else => return error.UnsupportedFormat,
            };
            // Compression, filtrage et entrelacement : seule la méthode 0
            // des deux premiers existe, et on refuse l'entrelacement (Adam7).
            if (body[10] != 0 or body[11] != 0 or body[12] != 0) return error.UnsupportedFormat;
            if (width == 0 or height == 0) return error.UnsupportedFormat;
        } else if (std.mem.eql(u8, kind, "PLTE")) {
            // Jusqu'à 256 couleurs de 3 octets.
            if (len % 3 != 0 or len / 3 > 256) return error.BadChunk;
            palette_len = len / 3;
            for (palette[0..palette_len], 0..) |*color, i| color.* = body[i * 3 ..][0..3].*;
        } else if (std.mem.eql(u8, kind, "IDAT")) {
            try idat.appendSlice(allocator, body);
        } else if (std.mem.eql(u8, kind, "IEND")) {
            break;
        }
        // Les autres chunks (gAMA, cHRM...) n'influent pas sur les octets.
    }
    if (channels == 0) return error.BadChunk;
    if (indexed and palette_len == 0) return error.BadPalette;

    // Octets par ligne (sous 8 bits, plusieurs pixels par octet, bit de
    // poids fort en premier). Les filtres travaillent par octet, avec
    // pour « voisin de gauche » l'octet un pixel plus tôt, au moins 1.
    const stride = (width * channels * depth + 7) / 8;
    const bpp = @max(1, channels * depth / 8);
    const raw = try allocator.alloc(u8, height * (1 + stride));
    defer allocator.free(raw);
    var input: std.Io.Reader = .fixed(idat.items);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var zlib: std.compress.flate.Decompress = .init(&input, .zlib, &window);
    zlib.reader.readSliceAll(raw) catch return error.BadImageData;

    // Annule les filtres, ligne par ligne, sur place : chaque ligne est
    // décodée à partir de la précédente, déjà décodée.
    for (0..height) |y| {
        const line = raw[y * (1 + stride) ..][0 .. 1 + stride];
        const filter = line[0];
        const cur = line[1..];
        const prev: ?[]const u8 = if (y == 0) null else raw[(y - 1) * (1 + stride) + 1 ..][0..stride];
        for (cur, 0..) |*byte, i| {
            const a: u8 = if (i >= bpp) cur[i - bpp] else 0;
            const b: u8 = if (prev) |p| p[i] else 0;
            const c: u8 = if (prev != null and i >= bpp) prev.?[i - bpp] else 0;
            byte.* +%= switch (filter) {
                0 => 0,
                1 => a,
                2 => b,
                3 => @intCast((@as(u16, a) + b) / 2),
                4 => paeth(a, b, c),
                else => return error.BadFilter,
            };
        }
    }

    const rgb = try allocator.alloc([3]u8, width * height);
    errdefer allocator.free(rgb);
    const max = (@as(u16, 1) << @intCast(depth)) - 1;
    for (0..height) |y| {
        const pixels = raw[y * (1 + stride) + 1 ..][0..stride];
        for (rgb[y * width ..][0..width], 0..) |*out, x| {
            if (channels == 3) {
                out.* = pixels[x * 3 ..][0..3].*;
                continue;
            }
            // Un seul échantillon : le pixel x occupe `depth` bits à
            // partir du bit x × depth (sous 8 bits, plusieurs par octet).
            const bit = x * depth;
            const shift: u3 = @intCast(8 - depth - bit % 8);
            const value = (pixels[bit / 8] >> shift) & max;
            if (indexed) {
                if (value >= palette_len) return error.BadPalette;
                out.* = palette[value];
            } else {
                // Gris de 0 à 2^depth - 1, ramené sur 0..255.
                out.* = @splat(@intCast(value * 255 / max));
            }
        }
    }
    return .{ .width = width, .height = height, .rgb = rgb };
}

/// Prédicteur de Paeth : celui des voisins gauche, haut et haut gauche le
/// plus proche de `a + b - c`.
fn paeth(a: u8, b: u8, c: u8) u8 {
    const p = @as(i16, a) + b - c;
    const pa = @abs(p - a);
    const pb = @abs(p - b);
    const pc = @abs(p - c);
    if (pa <= pb and pa <= pc) return a;
    if (pb <= pc) return b;
    return c;
}

test "paeth : le voisin le plus proche de a + b - c" {
    // (a, b, c) -> p, puis les distances pa, pb, pc.
    try std.testing.expectEqual(@as(u8, 10), paeth(10, 20, 20)); // p = 10 : 0, 10, 10
    try std.testing.expectEqual(@as(u8, 20), paeth(10, 20, 10)); // p = 20 : 10, 0, 10
    try std.testing.expectEqual(@as(u8, 10), paeth(20, 0, 10)); // p = 10 : 10, 10, 0
    // Égalités : a avant b, b avant c.
    try std.testing.expectEqual(@as(u8, 2), paeth(2, 5, 4)); // p = 3 : 1, 2, 1
    try std.testing.expectEqual(@as(u8, 2), paeth(5, 2, 4)); // p = 3 : 2, 1, 1
}

/// Assemble dans `buf` un PNG `width` × `height` dont le flux décompressé
/// est `raw`, en un seul bloc zlib « stored » (non compressé).
/// `plte` : le chunk PLTE, écrit s'il n'est pas vide.
fn buildPng(buf: []u8, width: u8, height: u8, depth: u8, color_type: u8, plte: []const u8, raw: []const u8) ![]u8 {
    var w: std.Io.Writer = .fixed(buf);
    try w.writeAll(signature);
    try writeChunk(&w, "IHDR", &.{ 0, 0, 0, width, 0, 0, 0, height, depth, color_type, 0, 0, 0 });
    if (plte.len > 0) try writeChunk(&w, "PLTE", plte);
    var zlib: [64]u8 = undefined;
    const len: u8 = @intCast(raw.len);
    zlib[0..7].* = .{ 0x78, 0x01, 1, len, 0, ~len, 0xFF };
    @memcpy(zlib[7..][0..len], raw);
    std.mem.writeInt(u32, zlib[7 + len ..][0..4], std.hash.Adler32.hash(raw), .big);
    try writeChunk(&w, "IDAT", zlib[0 .. 7 + len + 4]);
    try writeChunk(&w, "IEND", "");
    return w.buffered();
}

test "decode : gris 8 bits, filtres None et Sub" {
    // Ligne 0 : None, 0x00 0xFF. Ligne 1 : Sub, 0x55 puis +0x55 = 0xAA.
    var buf: [128]u8 = undefined;
    const data = try buildPng(&buf, 2, 2, 8, 0, "", &.{ 0, 0x00, 0xFF, 1, 0x55, 0x55 });
    const image = try decode(std.testing.allocator, data);
    defer image.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 2), image.width);
    try expectGray(&.{ 0x00, 0xFF, 0x55, 0xAA }, image);

    // Un octet corrompu : le CRC le détecte.
    data[signature.len + 8] ^= 1;
    try std.testing.expectError(error.BadCrc, decode(std.testing.allocator, data));
}

test "decode : gris 2 bits, filtre Up, ligne incomplète" {
    // 5 pixels de 2 bits : 00 01 10 11 | 01 (+ 6 bits de bourrage).
    // Ligne 1 : Up avec des différences nulles, donc la même.
    var buf: [128]u8 = undefined;
    const data = try buildPng(&buf, 5, 2, 2, 0, "", &.{ 0, 0x1B, 0x40, 2, 0, 0 });
    const image = try decode(std.testing.allocator, data);
    defer image.deinit(std.testing.allocator);
    try expectGray(&.{ 0x00, 0x55, 0xAA, 0xFF, 0x55, 0x00, 0x55, 0xAA, 0xFF, 0x55 }, image);
}

/// Chaque pixel de `image` est le gris de `expected` (R = G = B).
fn expectGray(expected: []const u8, image: Image) !void {
    try std.testing.expectEqual(expected.len, image.rgb.len);
    for (expected, image.rgb) |gray, rgb| try std.testing.expectEqual([3]u8{ gray, gray, gray }, rgb);
}

test "decode : RGB 8 bits" {
    var buf: [128]u8 = undefined;
    const image = try decode(std.testing.allocator, try buildPng(&buf, 2, 1, 8, 2, "", &.{ 0, 1, 2, 3, 4, 5, 6 }));
    defer image.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices([3]u8, &.{ .{ 1, 2, 3 }, .{ 4, 5, 6 } }, image.rgb);
}

test "decode : couleurs indexées sur 4 bits, PLTE" {
    // 3 pixels de 4 bits : 1, 0, 2 (+ 4 bits de bourrage).
    var buf: [128]u8 = undefined;
    const plte = [_]u8{ 0xFF, 0, 0, 0, 0xFF, 0, 0, 0, 0xFF };
    const image = try decode(std.testing.allocator, try buildPng(&buf, 3, 1, 4, 3, &plte, &.{ 0, 0x10, 0x20 }));
    defer image.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices([3]u8, &.{ .{ 0, 0xFF, 0 }, .{ 0xFF, 0, 0 }, .{ 0, 0, 0xFF } }, image.rgb);

    // Numéro 3 : hors d'une palette de 3 couleurs. Sans PLTE : refusé.
    try std.testing.expectError(error.BadPalette, decode(std.testing.allocator, try buildPng(&buf, 1, 1, 4, 3, &plte, &.{ 0, 0x30 })));
    try std.testing.expectError(error.BadPalette, decode(std.testing.allocator, try buildPng(&buf, 1, 1, 4, 3, "", &.{ 0, 0x00 })));
}

fn writeChunk(w: *std.Io.Writer, kind: *const [4]u8, body: []const u8) !void {
    try w.writeInt(u32, @intCast(body.len), .big);
    try w.writeAll(kind);
    try w.writeAll(body);
    var crc: std.hash.Crc32 = .init();
    crc.update(kind);
    crc.update(body);
    try w.writeInt(u32, crc.final(), .big);
}
